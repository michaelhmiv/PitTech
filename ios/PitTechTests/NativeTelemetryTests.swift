import XCTest
import Security
@testable import PitTech

final class NativeTelemetryTests: XCTestCase {
    @MainActor func testCombustionExposesRawAndDerivedCelsiusWithoutGuessingHistory() {
        let readings = NativeCombustionConnector.observations(raw: (0..<8).map { 50.0 + Double($0) },
            core: 51, surface: 54, ambient: 57, instant: nil, receipt: 1_760_000_000_000, stale: false)
        XCTAssertEqual(NativeCombustionConnector.channels.count, 12)
        XCTAssertEqual(readings.first?.channel, "sensor0")
        XCTAssertEqual(readings.first?.normalized?.value, 122)
        XCTAssertEqual(readings.first?.normalized?.basis, "receipt")
        XCTAssertEqual(readings.first { $0.channel == "core" }?.value, 51)
        XCTAssertNil(readings.last?.normalized)
        XCTAssertFalse(NativeCombustionConnector().supportsHistory)
    }
    @MainActor func testCombustionStaleOrNonfiniteSensorsCannotBecomeLive() {
        let stale = NativeCombustionConnector.observations(raw: [50], core: 51, surface: 54, ambient: 57,
            instant: 60, receipt: 1_760_000_000_000, stale: true)
        XCTAssertTrue(stale.allSatisfy { $0.normalized == nil })
        let invalid = NativeCombustionConnector.observations(raw: [.nan], core: .infinity, surface: nil,
            ambient: nil, instant: nil, receipt: 1_760_000_000_000, stale: false)
        XCTAssertTrue(invalid.allSatisfy { $0.normalized == nil })
    }
    func testNormalizationUsesSourceTimestampsAndNeverInventsHistory() {
        let c = NativeTelemetryObservation(channel: "internal", value: 100, unit: "°C", observedAt: 1000, receivedAt: 2000, eventId: "sample")
        XCTAssertEqual(c.normalized?.value, 212)
        XCTAssertEqual(c.normalized?.at, 1000)
        XCTAssertNil(NativeTelemetryObservation(channel: "p", value: .nan, unit: "°C", observedAt: nil, receivedAt: 2000, eventId: nil).normalized)
        XCTAssertNil(NativeTelemetryObservation(channel: "p", value: 100, unit: "°C", observedAt: nil, receivedAt: 2000, eventId: nil, history: true).normalized)
        XCTAssertNotEqual(NativeTelemetryIdentity.key("ab", "c"), NativeTelemetryIdentity.key("a", "bc"))
    }
    func testHaUrlsCannotRedirectTokensToInsecureOrUnexpectedEndpoints() throws {
        XCTAssertEqual(try NativeTelemetryEndpoint.homeAssistant("https://ha.example.com:8123").host, "ha.example.com")
        for url in ["http://ha.example.com", "https://user:password@ha.example.com", "https://ha.example.com/api/services", "https://ha.example.com?target=other"] { XCTAssertThrowsError(try NativeTelemetryEndpoint.homeAssistant(url)) }
    }
    @MainActor func testMixedSourceArchiveAndDelayedRoleHistoryRemainIdempotent() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CookStore(directory: folder)
        store.startCook(title: "Telemetry", firstDish: "Brisket")
        let cook = store.library.cooks[0].id, food = store.dishRecords(cook)[0].id
        let start = Double(store.library.cooks[0].startedAtUtcMillis)
        let ha = NativeTelemetrySource(provider: .home_assistant, id: "sensor.private_id", label: "Probe", scope: "https://home.example.com", channels: [.init(id: "temperature", name: "Food", kind: .food)])
        let meater = NativeTelemetrySource(provider: .meater, id: "private_probe_id", label: "MEATER", channels: [.init(id: "internal", name: "Food", kind: .food)])
        try store.attachTelemetry(ha, cookId: cook, assignments: ["temperature": food], at: start + 1)
        try store.attachTelemetry(meater, cookId: cook, assignments: ["internal": food], at: start + 1)
        let sample = NativeTelemetryObservation(channel: "temperature", value: 90, unit: "°C", observedAt: start + 2, receivedAt: start + 10, eventId: "same-sample", history: true)
        XCTAssertEqual(try store.ingestTelemetry(ha, cookId: cook, observations: [sample]), 1)
        XCTAssertEqual(try store.ingestTelemetry(ha, cookId: cook, observations: [sample]), 0)
        var chamber = ha; chamber.channels[0].kind = .chamber
        try store.attachTelemetry(chamber, cookId: cook, assignments: [:], at: start + 5)
        var older = sample; older.eventId = "delayed"
        XCTAssertEqual(try store.ingestTelemetry(chamber, cookId: cook, observations: [older]), 1)
        XCTAssertEqual(store.library.readings.last?.objectValue?["dishId"]?.stringValue, food)
        XCTAssertEqual(store.library.readings.last?.objectValue?["measurementType"]?.stringValue, "food_probe")
        XCTAssertFalse(store.library.devices.contains { $0.objectValue?["id"]?.stringValue?.contains("private") == true })
        let restored = CookStore(directory: folder.appendingPathComponent("restored"))
        let bytes = try store.exportArchive(); _ = try restored.importArchive(bytes); _ = try restored.importArchive(bytes)
        XCTAssertEqual(restored.library.readings.count, 2)
        XCTAssertEqual(restored.library.devices.count, 2)
        try store.detachTelemetry(chamber, cookId: cook)
        var later = sample; later.observedAt = start + 20; later.receivedAt = start + 20; later.eventId = "later"
        XCTAssertEqual(try store.ingestTelemetry(chamber, cookId: cook, observations: [later]), 0)
        store.finishCook(cook)
        XCTAssertEqual(try store.ingestTelemetry(meater, cookId: cook, observations: [later]), 0)
    }
    @MainActor func testMeaterAndFireBoardSchemaPreservesUnavailableAndOriginalUnits() {
        let now = 1_760_000_000_000.0
        let meater: [String: Any] = ["id": "probe", "updated_at": now / 1000, "temperature": ["internal": 100.0, "ambient": 120.0]]
        let observations = NativeTelemetryCloudConnector.observations(provider: .meater, item: meater, receipt: now)
        XCTAssertEqual(observations[0].normalized?.value, 212)
        XCTAssertNil(observations.last?.normalized)
        let stale = NativeTelemetryCloudConnector.observations(provider: .meater, item: meater, receipt: now + 200_000)
        XCTAssertNil(stale[0].normalized)
        let fireboard: [String: Any] = ["latest_temps": [["channel": 2, "degreetype": 2, "created": "2026-10-12T20:00:00Z", "temp": 201.0]]]
        let at = NativeTelemetryEndpoint.millis("2026-10-12T20:00:00Z")!
        let fb = NativeTelemetryCloudConnector.observations(provider: .fireboard, item: fireboard, receipt: at)
        XCTAssertEqual(fb.first?.channel, "channel2"); XCTAssertEqual(fb.first?.unit, "°F")
    }
    @MainActor func testFailedCloudCallsConsumeQuotaAcrossDeviceReads() async {
        var calls = 0; let key = UUID().uuidString
        do { _ = try await NativeTelemetryCloudCache.shared.read(key: key, interval: 30_000, now: 1000) { calls += 1; throw NativeTelemetryError.network }; XCTFail() } catch {}
        do { _ = try await NativeTelemetryCloudCache.shared.read(key: key, interval: 30_000, now: 2000) { calls += 1; return Data() }; XCTFail() } catch {}
        XCTAssertEqual(calls, 1)
    }
    func testHaOAuthCallbackRequiresExactOriginAndState() throws {
        let request = try NativeHAAuthRequest(server: "https://HOME.example.com:443/", state: "nonce")
        XCTAssertEqual(request.origin.absoluteString, "https://home.example.com")
        XCTAssertEqual(try request.code(URL(string: NativeHASession.callback + "?code=valid&state=nonce")!), "valid")
        XCTAssertThrowsError(try request.code(URL(string: NativeHASession.callback + "?code=valid&state=other")!))
        XCTAssertNil(try request.code(URL(string: "https://pittech-privacy-production.up.railway.app.evil.example/ha/auth_callback?code=valid&state=nonce")!))
        XCTAssertFalse(request.allows(URL(string: "https://home.example.com.evil.example/auth/authorize")!))
    }
    func testHaNavigationDecisionBlocksForeignWithoutFailingTheFlow() throws {
        // PL-06 (#172): foreign navigation is blocked (and surfaced), never a
        // whole-flow failure; only a mismatched callback fails the flow.
        let request = try NativeHAAuthRequest(server: "https://home.example.com", state: "nonce")
        XCTAssertEqual(request.navigationDecision(URL(string: NativeHASession.callback + "?code=valid&state=nonce")!), .code("valid"))
        XCTAssertEqual(request.navigationDecision(URL(string: "https://home.example.com/auth/authorize")!), .allow)
        XCTAssertEqual(request.navigationDecision(URL(string: "https://evil.example/phish")!), .blocked)
        XCTAssertEqual(request.navigationDecision(URL(string: "http://home.example.com/auth/authorize")!), .blocked)
        XCTAssertEqual(request.navigationDecision(URL(string: NativeHASession.callback + "?code=valid&state=other")!), .failed)
    }
    func testDevicesPresentationTextAndInitialStep() {
        // PL-05 (#172): "No devices found" only after discovery settles.
        XCTAssertEqual(NativeTelemetryDevicesPresentation.emptyDevicesText(discoveryInFlight: true, discoverySettled: false), "Looking for devices…")
        XCTAssertEqual(NativeTelemetryDevicesPresentation.emptyDevicesText(discoveryInFlight: true, discoverySettled: true), "Looking for devices…")
        XCTAssertTrue(NativeTelemetryDevicesPresentation.emptyDevicesText(discoveryInFlight: false, discoverySettled: true).hasPrefix("No devices found."))
        XCTAssertEqual(NativeTelemetryDevicesPresentation.emptyDevicesText(discoveryInFlight: false, discoverySettled: false), "Connect this connection to discover its devices.")
        XCTAssertEqual(NativeTelemetryDevicesPresentation.initialStep(hasProfiles: false), 1)
        XCTAssertEqual(NativeTelemetryDevicesPresentation.initialStep(hasProfiles: true), 2)
    }
    @MainActor func testAssignmentDraftPersistsUntilAttachConsumesIt() async throws {
        // PL-05 (#172): draft edits live in the runtime (not view state), so
        // they survive the sheet being dismissed, and attach consumes them.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CookStore(directory: folder); store.startCook(title: "Draft persistence", firstDish: "Food")
        let cook = store.library.cooks[0].id
        final class Fixture: NativeReadOnlyTelemetry {
            let source = NativeTelemetrySource(provider: .meater, id: "draft-probe", label: "Probe", channels: [.init(id: "internal", name: "Internal", kind: .food)])
            func discover() async throws -> [NativeTelemetrySource] { [source] }
            func snapshot(_ device: String) async throws -> [NativeTelemetryObservation] { [] }
            func disconnect() {}
        }
        let adapter = Fixture(), runtime = NativeTelemetryRuntime(directory: folder, adapterFactory: { _, _ in adapter })
        runtime.foreground(true, store: store)
        let profile = NativeTelemetryProfile(provider: .meater, endpoint: "", onLogOnly: true)
        try await runtime.connect(profile, user: "", secret: "fixture-token")
        let saved = runtime.profiles[0]
        let seeded = runtime.assignmentDraft(for: saved, store: store)
        XCTAssertEqual(seeded.sourceID, "draft-probe")
        XCTAssertEqual(seeded.cookID, cook)
        XCTAssertEqual(seeded.roles["internal"], .food)
        var edited = seeded; edited.roles["internal"] = .chamber
        runtime.updateAssignmentDraft(edited, for: saved.id)
        // A later read (a fresh sheet presentation) returns the EDIT, not a reseed.
        XCTAssertEqual(runtime.assignmentDraft(for: saved, store: store).roles["internal"], .chamber)
        let draft = runtime.assignmentDraft(for: saved, store: store)
        var mapped = adapter.source; mapped.channels = mapped.channels.map { ch in var c = ch; c.kind = draft.roles[ch.id] ?? ch.kind; return c }
        try await runtime.attach(saved, source: mapped, cook: draft.cookID, assignments: [:], store: store)
        XCTAssertNil(runtime.assignmentDrafts[saved.id])
        XCTAssertEqual(runtime.profiles[0].sources[0].channels[0].kind, .chamber)
        runtime.foreground(false, store: store)
    }
    func testMqttGuardAndManufacturerFrameDoNotAcceptBooleanTemperatures() throws {
        XCTAssertThrowsError(try NativeFlameBossBroker("mqtt://myflameboss.com:1883"))
        XCTAssertThrowsError(try NativeFlameBossBroker("mqtts://myflameboss.com.evil.example:8883"))
        XCTAssertEqual(try NativeFlameBossCodec.subscribe("8838").first, 0x82)
        let frame: [String: Any] = ["name": "temps", "sec": 1621028684, "temps": [298, 249, -32767, true], "set_temp": 1056]
        let readings = NativeFlameBossCodec.observations(frame, receipt: 1621028685000)
        XCTAssertEqual(readings[0].value, 29.8)
        XCTAssertEqual(readings[1].value, 24.9)
        XCTAssertNil(readings[2].normalized); XCTAssertNil(readings[3].normalized)
        XCTAssertEqual(readings.last?.value, 105.6)
        XCTAssertNil(NativeTelemetryEndpoint.number(true))
    }
    @MainActor func testFireBoardHistoryMapsUniqueLabelsAndSharesLiveEventIdentity() {
        let at = NativeTelemetryEndpoint.millis("2026-10-12T20:00:00Z")!
        let channels = [NativeTelemetryChannel(id: "channel2", name: "Brisket", kind: .food)]
        let chart: [[String: Any]] = [["device": "device", "label": "Brisket", "degreetype": 2, "x": [at / 1000], "y": [201.0]]]
        let readings = NativeTelemetryCloudConnector.fireBoardHistory(chart, device: "device", channels: channels, from: at - 1000, until: at + 1000, receipt: at + 2000)
        XCTAssertEqual(readings.first?.channel, "channel2")
        XCTAssertEqual(readings.first?.eventId, String(Int64(at)))
        XCTAssertTrue(readings.first?.history == true)
        XCTAssertTrue(NativeTelemetryCloudConnector.fireBoardHistory(chart, device: "other", channels: channels, from: at - 1000, until: at + 1000, receipt: at + 2000).isEmpty)
        XCTAssertTrue(NativeTelemetryCloudConnector.fireBoardHistory(chart, device: "device", channels: channels + [.init(id: "channel3", name: "Brisket", kind: .food)], from: at - 1000, until: at + 1000, receipt: at + 2000).isEmpty)
    }
    @MainActor func testExplicitPauseRejectsHistoricalSamplesAndKeepsRecoveryCursor() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CookStore(directory: folder); store.startCook(title: "Pause", firstDish: "Brisket")
        let cook = store.library.cooks[0].id, start = Double(store.library.cooks[0].startedAtUtcMillis)
        let source = NativeTelemetrySource(provider: .home_assistant, id: "sensor.probe", label: "Probe", channels: [.init(id: "temperature", name: "Food", kind: .food)])
        try store.attachTelemetry(source, cookId: cook, assignments: [:], at: start)
        try store.setTelemetryMonitoring(source, cookId: cook, enabled: false, at: start + 10)
        try store.setTelemetryMonitoring(source, cookId: cook, enabled: true, at: start + 30)
        let readings = [5.0, 20, 40].map { NativeTelemetryObservation(channel: "temperature", value: 180, unit: "°F", observedAt: start + $0, receivedAt: start + 50, eventId: String($0), history: true) }
        XCTAssertEqual(try store.ingestTelemetry(source, cookId: cook, observations: readings), 2)
        XCTAssertFalse(store.events(for: cook).contains { $0.title == "Temperature monitoring" })
        try store.saveTelemetryRecovery(source, cook: cook, from: start + 10, until: start + 100)
        let restored = CookStore(directory: folder)
        XCTAssertEqual(restored.pendingTelemetryRecovery(source, cook: cook)?.lowerBound, start + 10)
    }

    func testProbeReminderRequiresFreshConnectedSamplesSustainedAcrossTime() throws {
        let config: [String: JSONValue] = ["thresholdF": .number(185), "direction": .string("above"), "sustainMillis": .number(60_000), "hysteresisF": .number(2)]
        func sample(_ at: Double, _ value: Double = 190) -> TemperatureSample {
            TemperatureSample(json: .object(["id": .string(String(at)), "cookId": .string("cook"), "probeName": .string("Brisket"), "measurementType": .string("food_probe"), "value": .number(value), "unit": .string("°F"), "measuredAtUtcMillis": .number(at), "source": .string("telemetry:fireboard"), "samplingIntervalMillis": .number(30_000)]))!
        }
        var state: [String: JSONValue] = [:]
        XCTAssertNil(NativeProbeReminder.due(config: config, sample: sample(100_000), eligible: true, now: 100_000, state: &state))
        XCTAssertEqual(NativeProbeReminder.due(config: config, sample: sample(160_000), eligible: true, now: 160_000, state: &state), 160_000)
        state["dueAtUtcMillis"] = .number(160_000)
        XCTAssertEqual(NativeProbeReminder.due(config: config, sample: sample(180_000, 184), eligible: true, now: 180_000, state: &state), 160_000)
        XCTAssertNil(NativeProbeReminder.due(config: config, sample: sample(190_000, 182), eligible: true, now: 190_000, state: &state))
        XCTAssertNil(NativeProbeReminder.due(config: config, sample: sample(200_000), eligible: false, now: 200_000, state: &state))
        XCTAssertNil(NativeProbeReminder.due(config: config, sample: sample(200_000), eligible: true, now: 600_000, state: &state))
        XCTAssertNil(state["badSinceUtcMillis"]?.numberValue)
    }

    @MainActor func testDefaultTelemetryTimestampMetadataExportsAsIntegerMilliseconds() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CookStore(directory: folder); store.startCook(title: "Default time", firstDish: "Food")
        let cook = store.library.cooks[0].id
        let source = NativeTelemetrySource(provider: .meater, id: "probe", label: "MEATER", channels: [.init(id: "internal", name: "Food", kind: .food)])
        try store.attachTelemetry(source, cookId: cook, assignments: [:])
        let now = Double(Int64(Date.now.timeIntervalSince1970 * 1000)) + 1
        try store.ingestTelemetry(source, cookId: cook, observations: [.init(channel: "internal", value: 180, unit: "°F", observedAt: now + 0.125, receivedAt: now + 1, eventId: "fixture")])
        let exported = try store.exportArchive()
        let restored = CookStore(directory: folder.appendingPathComponent("restored")); _ = try restored.importArchive(exported)
        XCTAssertEqual(restored.library.readings.count, 1)
        XCTAssertEqual(restored.library.readings[0].objectValue?["measuredAtUtcMillis"]?.numberValue, now)
    }

    func testDeviceOnlyKeychainCredentialCanBeReplacedAndRemoved() throws {
        let vault = NativeTelemetryTokenVault(), profile = "ci-" + UUID().uuidString
        defer { vault.clear(profile) }
        try vault.save(profile, "fixture-initial")
        XCTAssertEqual(try vault.load(profile), "fixture-initial")
        try vault.save(profile, "fixture-replacement")
        XCTAssertEqual(try vault.load(profile), "fixture-replacement")
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.pittech.telemetry.v1", kSecAttrAccount as String: profile, kSecReturnAttributes as String: true]
        var attributes: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &attributes), errSecSuccess)
        XCTAssertEqual((attributes as? [String: Any])?[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        vault.clear(profile)
        XCTAssertNil(try vault.load(profile))
    }

    @MainActor func testOneMissingSensorCannotStopAnotherSensorOnTheSameConnection() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CookStore(directory: folder); store.startCook(title: "Sensor isolation", firstDish: "Food")
        let cook = store.library.cooks[0].id
        final class Fixture: NativeReadOnlyTelemetry {
            var failing = false
            let sources = ["sensor.missing", "sensor.healthy"].map { NativeTelemetrySource(provider: .home_assistant, id: $0, label: $0, scope: "https://home.example.com", channels: [.init(id: "temperature", name: "Food", kind: .food)]) }
            func discover() async throws -> [NativeTelemetrySource] { sources }
            func snapshot(_ device: String) async throws -> [NativeTelemetryObservation] {
                if !failing { return [] }
                if device == "sensor.missing" { throw NativeTelemetryError.configuration }
                let now = Double(Int64(Date.now.timeIntervalSince1970 * 1000))
                return [.init(channel: "temperature", value: 180, unit: "°F", observedAt: now, receivedAt: now, eventId: String(Int64(now)))]
            }
            func disconnect() {}
        }
        let adapter = Fixture(), runtime = NativeTelemetryRuntime(directory: folder, adapterFactory: { _, _ in adapter })
        runtime.foreground(true, store: store)
        let profile = NativeTelemetryProfile(provider: .home_assistant, endpoint: "https://home.example.com", onLogOnly: true)
        try await runtime.connect(profile, user: "", secret: "fixture-token")
        for source in adapter.sources { try await runtime.attach(runtime.profiles[0], source: source, cook: cook, assignments: [:], store: store) }
        adapter.failing = true
        await runtime.onLog(cook)
        XCTAssertEqual(store.library.readings.count, 1)
        XCTAssertEqual(runtime.messages[profile.id + ":sensor.healthy"], "Connected")
        XCTAssertEqual(runtime.messages[profile.id + ":sensor.missing"], NativeTelemetryError.configuration.localizedDescription)
        try await runtime.remove(runtime.profiles[0], store: store); runtime.foreground(false, store: store)
    }

}

extension NativeTelemetryTests {
    func testFreshnessWithoutNewSamples() {
        for interval in [15000.0, 30000, 60000, 120000, 300000] {
            let seconds = interval / 1000
            XCTAssertEqual(NativeTelemetryRuntime.freshness(age: seconds * 3, interval: interval), "Live")
            XCTAssertEqual(NativeTelemetryRuntime.freshness(age: seconds * 3 + 1, interval: interval), "Delayed")
            XCTAssertEqual(NativeTelemetryRuntime.freshness(age: seconds * 6 + 1, interval: interval), "Stale")
            XCTAssertEqual(NativeTelemetryRuntime.freshness(age: -1, interval: interval), "Stale")
        }
    }

    @MainActor func testHomeAssistantDiscoveryInfersChamberAndAmbientRoles() {
        func entity(_ id: String, _ name: String) -> [String: Any] {
            ["entity_id": id, "state": "225.0", "attributes": ["friendly_name": name, "device_class": "temperature", "unit_of_measurement": "°F"]]
        }
        let sources = NativeTelemetryCloudConnector.sources(provider: .home_assistant, devices: [
            entity("sensor.pitboss_chamber_temperature", "Pit Boss Chamber"),
            entity("sensor.pitboss_probe_1_temperature", "Pit Boss Probe 1"),
            entity("sensor.smoker_ambient_temperature", "Smoker Ambient"),
            entity("sensor.patio_temperature", "Patio"),
            entity("sensor.pitboss_probe_chamber_test", "Probe Named Chamber"),
        ], scope: "https://ha.example.com")
        let byId = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.channels.first?.kind) })
        XCTAssertEqual(byId["sensor.pitboss_chamber_temperature"], .chamber)
        XCTAssertEqual(byId["sensor.pitboss_probe_1_temperature"], .food)
        XCTAssertEqual(byId["sensor.smoker_ambient_temperature"], .ambient)
        XCTAssertEqual(byId["sensor.patio_temperature"], .food)
        XCTAssertEqual(byId["sensor.pitboss_probe_chamber_test"], .food)
    }
}
