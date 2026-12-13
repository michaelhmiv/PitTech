import Foundation
import Observation

@MainActor @Observable final class NativeTelemetryRuntime {
    var profiles: [NativeTelemetryProfile] = []
    var messages: [String: String] = [:]
    /// PL-05 (#172): attach/assign drafts + discovery bookkeeping, mirroring
    /// Android's TelemetryRuntime.
    var assignmentDrafts: [String: NativeTelemetryAssignmentDraft] = [:]
    var connectingProfiles: Set<String> = []
    var discoverySettledProfiles: Set<String> = []
    private let vault = NativeTelemetryTokenVault()
    private let configuration: URL
    private var connectors: [String: any NativeReadOnlyTelemetry] = [:]
    private var collection: Task<Void, Never>?
    private weak var store: CookStore?
    private var visible = false
    private let adapterFactory: ((NativeTelemetryProfile, String) throws -> any NativeReadOnlyTelemetry)?
    init(directory: URL? = nil, adapterFactory: ((NativeTelemetryProfile, String) throws -> any NativeReadOnlyTelemetry)? = nil) {
        self.adapterFactory = adapterFactory
        let folder = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        configuration = folder.appendingPathComponent("telemetry-connections-v1.json")
        profiles = (try? JSONDecoder().decode([NativeTelemetryProfile].self, from: Data(contentsOf: configuration))) ?? []
        // A persisted profile's discovery settled in a prior session.
        discoverySettledProfiles = Set(profiles.map(\.id))
    }
    func foreground(_ active: Bool, store: CookStore) {
        self.store = store; visible = active
        if !active { connectors.values.forEach { $0.disconnect() }; connectors.removeAll() }
        store.telemetryOnLog = { [weak self] cook in Task { await self?.onLog(cook) } }
        refreshLiveDevices()
        restart()
    }
    func persist() throws {
        try JSONEncoder().encode(profiles).write(to: configuration, options: .atomic)
        var values = URLResourceValues(); values.isExcludedFromBackup = true; var url = configuration; try url.setResourceValues(values)
        refreshLiveDevices()
        restart()
    }
    private func refreshLiveDevices() {
        guard let store else { return }
        store.telemetryLiveDevices = visible ? Set(profiles.filter { $0.monitoring }.flatMap { profile in
            profile.sources.filter { profile.selected.contains($0.id) && messages[profile.id + ":" + $0.id]?.hasPrefix("Connected") == true && store.library.cooks.first(where: { $0.id == profile.cookId })?.status == "active" }.map { NativeTelemetryIdentity.device(profile.cookId ?? "", $0) }
        }) : []
        let probes = visible ? Set(profiles.filter { $0.monitoring }.flatMap { profile in
            profile.sources.filter { profile.selected.contains($0.id) && store.telemetryLiveDevices.contains(NativeTelemetryIdentity.device(profile.cookId ?? "", $0)) }.flatMap { source in
                source.channels.filter { messages[profile.id + ":" + source.id + ":" + $0.id] == "Connected" }.map { NativeTelemetryIdentity.probe(profile.cookId ?? "", source, $0.id) }
            }
        }) : Set<String>()
        if store.telemetryLiveProbes != probes { store.telemetryLiveProbes = probes; store.save() }
    }
    private func publishBatch(_ profile: NativeTelemetryProfile, source: NativeTelemetrySource, batch: [NativeTelemetryObservation]) {
        for channel in source.channels {
            let sample = batch.filter { $0.channel == channel.id }.max { ($0.observedAt ?? $0.receivedAt) < ($1.observedAt ?? $1.receivedAt) }
            messages[profile.id + ":" + source.id + ":" + channel.id] = sample?.normalized != nil ? "Connected" : "Unavailable or stale"
        }
        refreshLiveDevices()
    }
    func connect(_ profile: NativeTelemetryProfile, user: String, secret: String) async throws {
        connectingProfiles.insert(profile.id)
        defer { connectingProfiles.remove(profile.id) }
        if profile.provider == .home_assistant { _ = try NativeTelemetryEndpoint.homeAssistant(profile.endpoint) }
        if profile.provider == .flame_boss { _ = try NativeFlameBossBroker(profile.endpoint) }
        if profile.provider == .fireboard && !profile.deviceHint.isEmpty && profile.deviceHint.range(of: "^[0-9]{1,18}$", options: .regularExpression) == nil { throw NativeTelemetryError.configuration }
        let token: String
        if profile.provider == .combustion { token = "" }
        else if secret.isEmpty { token = try vault.load(profile.id) ?? "" }
        else if profile.provider == .home_assistant || user.isEmpty { token = secret }
        else { token = try await NativeTelemetryHTTP().authenticate(profile.provider, user: user, password: secret) }
        let connector = try factory(profile, token: token)
        var seen = Set<String>()
        let discovered = try await connector.discover()
        let sources = discovered.filter { seen.insert($0.id).inserted }
        for existing in profiles where existing.id != profile.id && existing.provider == profile.provider {
            if profile.provider == .home_assistant && (try? NativeTelemetryEndpoint.homeAssistant(existing.endpoint)) != (try? NativeTelemetryEndpoint.homeAssistant(profile.endpoint)) { continue }
            if sources.contains(where: { fresh in existing.sources.contains { $0.id == fresh.id && $0.scope == fresh.scope } }) {
                connector.disconnect()
                throw DuplicateCookDevice()
            }
        }
        discoverySettledProfiles.insert(profile.id)
        if !token.isEmpty { try vault.save(profile.id, token) }
        connectors[profile.id]?.disconnect(); connectors[profile.id] = connector
        let old = profiles.first { $0.id == profile.id }
        let differentServer = profile.provider == .home_assistant && old != nil && (try? NativeTelemetryEndpoint.homeAssistant(old!.endpoint)) != (try? NativeTelemetryEndpoint.homeAssistant(profile.endpoint))
        if differentServer, let oldCook = old?.cookId, let store {
            for source in old!.sources where old!.selected.contains(source.id) { try store.detachTelemetry(source, cookId: oldCook) }
        }
        var saved = profile
        if differentServer { saved.cookId = nil; saved.selected = []; saved.monitoring = false }
        saved.sources = sources.map { source in
            guard !differentServer, let previous = profile.sources.first(where: { $0.id == source.id }) else { return source }
            var mapped = source; mapped.channels = source.channels.map { channel in var ch = channel; ch.kind = previous.channels.first { $0.id == ch.id }?.kind ?? ch.kind; return ch }; return mapped
        }
        if !differentServer { saved.sources += profile.sources.filter { previous in !sources.contains { $0.id == previous.id } } }
        if let cloud = connector as? NativeTelemetryCloudConnector { cloud.configure(saved) }
        profiles.removeAll { $0.id == profile.id }; profiles.append(saved); try persist(); messages[profile.id] = "Connected · read-only"
    }
    private func factory(_ profile: NativeTelemetryProfile, token: String) throws -> any NativeReadOnlyTelemetry {
        if let adapterFactory { return try adapterFactory(profile, token) }
        switch profile.provider {
        case .meater, .fireboard:
            guard !token.isEmpty else { throw NativeTelemetryError.authorization }
            return NativeTelemetryCloudConnector(profile: profile, token: token)
        case .home_assistant: return try NativeHomeAssistantConnector(profile: profile, credential: token)
        case .combustion: return NativeCombustionConnector()
        case .flame_boss: return try NativeFlameBossConnector(profile: profile, credential: token)
        }
    }
    private func connector(_ profile: NativeTelemetryProfile) throws -> any NativeReadOnlyTelemetry {
        if let current = connectors[profile.id] { return current }
        let current = try factory(profile, token: try vault.load(profile.id) ?? ""); connectors[profile.id] = current; return current
    }
    func attach(_ profile: NativeTelemetryProfile, source: NativeTelemetrySource, cook: String, assignments: [String: String?], store: CookStore) async throws {
        try store.attachTelemetry(source, cookId: cook, assignments: assignments)
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        if let oldCook = profiles[index].cookId, oldCook != cook {
            for oldSource in profiles[index].sources where profiles[index].selected.contains(oldSource.id) { try store.detachTelemetry(oldSource, cookId: oldCook) }
            profiles[index].selected = []
        }
        profiles[index].cookId = cook; profiles[index].monitoring = true
        profiles[index].sources.removeAll { $0.id == source.id }; profiles[index].sources.append(source)
        if !profiles[index].selected.contains(source.id) { profiles[index].selected.append(source.id) }
        try persist()
        assignmentDrafts[profile.id] = nil // PL-05: a successful attach consumes the draft.
        let saved = profiles[index]
        let adapter = try connector(saved)
        let readings = try await adapter.snapshot(source.id)
        guard profiles.contains(where: { $0 == saved }) else { return }
        try store.ingestTelemetry(source, cookId: cook, observations: readings, samplingInterval: saved.onLogOnly ? 0 : max(saved.interval, adapter.minimumInterval))
        messages[saved.id + ":" + source.id] = readings.contains { $0.normalized != nil } ? "Connected" : "Unavailable or stale"
        publishBatch(saved, source: source, batch: readings)
    }
    func remove(_ profile: NativeTelemetryProfile, store: CookStore) async throws {
        let adapter = try? connector(profile)
        if let cook = profile.cookId { for source in profile.sources where profile.selected.contains(source.id) { try store.detachTelemetry(source, cookId: cook) } }
        profiles.removeAll { $0.id == profile.id }; try persist(); connectors[profile.id] = nil
        defer { adapter?.disconnect(); vault.clear(profile.id) }
        // Recording is stopped locally before attempting best-effort server revocation.
        try? await adapter?.revoke()
    }
    func detach(_ profile: NativeTelemetryProfile, source: NativeTelemetrySource, store: CookStore) throws {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        if let cook = profiles[index].cookId { try store.detachTelemetry(source, cookId: cook) }
        profiles[index].selected.removeAll { $0 == source.id }; if profiles[index].selected.isEmpty { profiles[index].monitoring = false }
        messages[profile.id + ":" + source.id] = "Disconnected"; try persist()
    }
    /// PL-05 (#172): the saved draft for a connection, seeded from its
    /// current attach/assign state on first read.
    func assignmentDraft(for profile: NativeTelemetryProfile, store: CookStore) -> NativeTelemetryAssignmentDraft {
        if let existing = assignmentDrafts[profile.id] { return existing }
        let seeded = NativeTelemetryAssignmentDraft.seed(profile: profile, store: store)
        assignmentDrafts[profile.id] = seeded
        return seeded
    }
    func updateAssignmentDraft(_ draft: NativeTelemetryAssignmentDraft, for profileID: String) { assignmentDrafts[profileID] = draft }
    func update(_ profile: NativeTelemetryProfile) throws {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            if profiles[index].monitoring != profile.monitoring, let cook = profile.cookId, let store {
                for source in profile.sources where profile.selected.contains(source.id) { try store.setTelemetryMonitoring(source, cookId: cook, enabled: profile.monitoring) }
            }
            profiles[index] = profile; try persist()
        }
    }
    private struct DuplicateCookDevice: LocalizedError {
        var errorDescription: String? { "This device is saved. Reconnect from its existing connection." }
    }

    func refreshReadings(_ cook: String) async {
        for profile in profiles where profile.cookId == cook && profile.monitoring {
            await collect(profile, recover: false)
        }
    }

    func onLog(_ cook: String) async {
        await withTaskGroup(of: Void.self) { group in
            for profile in profiles where profile.cookId == cook && profile.monitoring && profile.onLogOnly { group.addTask { @MainActor [weak self] in await self?.collect(profile, recover: false) } }
        }
    }
    private func restart() {
        collection?.cancel(); collection = nil
        guard visible else { return }
        collection = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                for profile in profiles where profile.monitoring && !profile.onLogOnly {
                    group.addTask { @MainActor [weak self] in
                        guard let self else { return }
                        var nextRecovery = 0.0
                        while !Task.isCancelled {
                            guard self.store?.library.cooks.first(where: { $0.id == profile.cookId })?.status == "active" else { return }
                            let now = Double(Int64(Date.now.timeIntervalSince1970 * 1000))
                            await self.collect(profile, recover: now >= nextRecovery)
                            if now >= nextRecovery { nextRecovery = now + 300_000 }
                            guard self.profiles.first(where: { $0.id == profile.id })?.monitoring == true else { return }
                            let minimum = (try? self.connector(profile).minimumInterval) ?? 30_000
                            try? await Task.sleep(for: .milliseconds(max(profile.interval, minimum)))
                        }
                    }
                }
            }
        }
    }
    private func collect(_ profile: NativeTelemetryProfile, recover: Bool) async {
        guard let cook = profile.cookId, let store, store.library.cooks.first(where: { $0.id == cook })?.status == "active" else { return }
        do {
            let adapter = try connector(profile)
            var valid = false, historyUnavailable = false
            for source in profile.sources where profile.selected.contains(source.id) {
                do {
                    if recover && adapter.supportsHistory {
                        do { try await backfill(profile, source: source, adapter: adapter, store: store) }
                        catch is CancellationError { return }
                        catch { historyUnavailable = true }
                    }
                    let batch = try await adapter.snapshot(source.id)
                    if Task.isCancelled { return }
                    let available = batch.contains { $0.normalized != nil }
                    messages[profile.id + ":" + source.id] = available ? "Connected" : "Unavailable or stale"
                    publishBatch(profile, source: source, batch: batch)
                    try store.ingestTelemetry(source, cookId: cook, observations: batch, samplingInterval: profile.onLogOnly ? 0 : max(profile.interval, adapter.minimumInterval))
                    valid = valid || available
                } catch is CancellationError { return }
                catch NativeTelemetryError.authorization { throw NativeTelemetryError.authorization }
                catch { messages[profile.id + ":" + source.id] = error is NativeTelemetryError ? error.localizedDescription : "Reconnecting…"; refreshLiveDevices() }
            }
            messages[profile.id] = valid ? (historyUnavailable ? "Connected · history unavailable" : "Connected") : "Unavailable or stale"
        } catch is CancellationError { return }
        catch NativeTelemetryError.authorization {
            for source in profile.sources { messages[profile.id + ":" + source.id] = "Sign in again" }; refreshLiveDevices()
            messages[profile.id] = NativeTelemetryError.authorization.localizedDescription
            if var current = profiles.first(where: { $0.id == profile.id }) { current.monitoring = false; try? update(current) }
        }
        catch { for source in profile.sources { messages[profile.id + ":" + source.id] = "Reconnecting…" }; refreshLiveDevices(); messages[profile.id] = error is NativeTelemetryError ? error.localizedDescription : "Reconnecting…" }
    }
    private func backfill(_ profile: NativeTelemetryProfile, source: NativeTelemetrySource, adapter: any NativeReadOnlyTelemetry, store: CookStore) async throws {
        guard let cook = profile.cookId else { return }
        let now = Double(Int64(Date.now.timeIntervalSince1970 * 1000)), device = NativeTelemetryIdentity.device(cook, source)
        let pending = store.pendingTelemetryRecovery(source, cook: cook)
        let probes = store.library.probes.compactMap(\.objectValue).filter { $0["deviceId"]?.stringValue == device }
        let readings = store.library.readings.compactMap(\.objectValue)
        let watermark = probes.compactMap { probe -> Double? in
            readings.filter { $0["probeId"]?.stringValue == probe["id"]?.stringValue }.compactMap { $0["measuredAtUtcMillis"]?.numberValue }.max() ?? probe["createdAtUtcMillis"]?.numberValue
        }.min()
        guard let previous = pending?.lowerBound ?? watermark else { return }
        let until = pending?.upperBound ?? now
        var from = max(previous, until - 864_000_000)
        guard until > from else { return }
        try store.saveTelemetryRecovery(source, cook: cook, from: from, until: until)
        var requests = 0
        func window(_ start: Double, _ end: Double, depth: Int) async throws -> Bool {
            if Task.isCancelled { throw CancellationError() }
            guard requests < 80 else { return false }; requests += 1
            let values = try await adapter.history(source.id, from: start, until: end)
            if values.count >= 20_000 && end - start > 1000 && depth < 16 {
                let middle = start + (end - start) / 2
                guard try await window(start, middle, depth: depth + 1) else { return false }
                return try await window(middle, end, depth: depth + 1)
            }
            try store.ingestTelemetry(source, cookId: cook, observations: values.map { var item = $0; item.history = true; return item })
            try store.saveTelemetryRecovery(source, cook: cook, from: end, until: until)
            return true
        }
        var windows = 0
        while from < until && windows < 40 {
            let end = min(until, from + 21_600_000)
            guard try await window(from, end, depth: 0) else { return }
            from = end; windows += 1
        }
        try store.saveTelemetryRecovery(source, cook: cook, from: until, until: until, complete: true)
        if pending != nil && until < now { try store.saveTelemetryRecovery(source, cook: cook, from: until, until: now) }
    }
}

extension NativeTelemetryRuntime {
    nonisolated static func freshness(age: TimeInterval, interval: Double) -> String {
        if age < 0 || age * 1000 > interval * 6 { return "Stale" }
        if age * 1000 > interval * 3 { return "Delayed" }
        return "Live"
    }
}
