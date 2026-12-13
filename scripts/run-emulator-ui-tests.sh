#!/usr/bin/env bash
set -euo pipefail

# The workflow runs this script once per phase (boot, upgrade, suites,
# restart, companion, flows, controller, verify) as separate steps of one
# job, so each phase carries its own step budget and a hang is attributed
# to the phase that hung. Invoked with no argument it runs every phase in
# order, exactly as the previous single-step version did. All phases of a
# job share one emulator AVD: the boot phase starts it detached (setsid,
# pid in $emulator_pid_file), the restart phase restarts it in place
# before the companion phase, and only the verify phase — or any
# failure — stops it for good.
phase="${1:-all}"
case "$phase" in
  all|boot|upgrade|suites|restart|companion|flows|controller|verify) ;;
  *) echo "Usage: $0 [all|boot|upgrade|suites|restart|companion|flows|controller|verify]" >&2; exit 2 ;;
esac

api_level="${PITTECH_API_LEVEL:-36}"
device_name="${PITTECH_EMULATOR_DEVICE:-pixel_2}"
avd_name="pittech-ci-api-${api_level}"
if [[ "$api_level" == "37" ]]; then
  system_image="system-images;android-37.0;google_apis_ps16k;x86_64"
else
  system_image="system-images;android-${api_level};google_apis;x86_64"
fi
sdk_root="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
# setup-android adds its selected release to PATH; a preinstalled `latest`
# directory can still point at old tools that misidentify API 37 as android-0.
avdmanager_bin="$(command -v avdmanager || true)"
if [[ -z "$avdmanager_bin" ]]; then avdmanager_bin="$sdk_root/cmdline-tools/latest/bin/avdmanager"; fi
emulator_bin="$sdk_root/emulator/emulator"
output_dir="${GITHUB_WORKSPACE:-$(pwd)}/app/build/ci-emulator"
emulator_pid=""
# Every lane gets 4 GB: the API 37 preview image needed it first, and
# the API 36 lanes showed why they do too — on the pixel_2 profile's
# default 2 GB, run 43922038257's font-1.5 upgrade phase logged repeated
# ActivityManager "Rescheduling restart of crashed service … for
# mem-pressure-event" for the app's recording service (issue #316).
# The hosted runner has the RAM; the guest was the constraint.
emulator_memory_args=(-memory 4096)

if [[ -z "$sdk_root" ]]; then
  echo "ANDROID_SDK_ROOT or ANDROID_HOME must point to the Android SDK." >&2
  exit 1
fi
if [[ ! -x "$avdmanager_bin" ]]; then
  avdmanager_bin="$(find "$sdk_root/cmdline-tools" -mindepth 3 -maxdepth 3 -type f -name avdmanager 2>/dev/null | sort -V | tail -n 1)"
fi
if [[ ! -x "$avdmanager_bin" || ! -x "$emulator_bin" ]]; then
  echo "Android SDK command-line tools and emulator are not installed in $sdk_root." >&2
  exit 1
fi

mkdir -p "$output_dir"
export ANDROID_AVD_HOME="${RUNNER_TEMP:-/tmp}/pittech-avd"
mkdir -p "$ANDROID_AVD_HOME"


emulator_pid_file="$output_dir/emulator.pid"
instrumentation_target=""

stop_emulator() {
  adb emu kill >/dev/null 2>&1 || true
  local pid_to_stop=""
  if [[ -n "$emulator_pid" ]]; then
    pid_to_stop="$emulator_pid"
  elif [[ -f "$emulator_pid_file" ]]; then
    pid_to_stop="$(cat "$emulator_pid_file" 2>/dev/null || true)"
  fi
  if [[ -n "$pid_to_stop" ]]; then
    kill "$pid_to_stop" >/dev/null 2>&1 || true
  fi
  return 0
}

require_running_emulator() {
  timeout 60 adb wait-for-device
  local booted
  booted="$(timeout 15 adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
  if [[ "$booted" != "1" ]]; then
    echo "The emulator started by the boot phase is not available; refusing to run the '$phase' phase without it." >&2
    exit 1
  fi
}

discover_instrumentation_target() {
  instrumentation_target="$(adb shell pm list instrumentation | sed -n 's/^instrumentation:\([^ ]*\) (target=com\.pittech\.debug)$/\1/p' | head -n 1 | tr -d '\r')"
  if [[ -z "$instrumentation_target" ]]; then
    echo "Could not find the installed PitTech instrumentation runner." >&2
    adb shell pm list instrumentation >&2
    exit 1
  fi
}
collect_evidence_and_stop() {
  local result=$?
  set +e
  timeout 20 adb logcat -d -v threadtime > "$output_dir/logcat.txt" 2>&1
  if (( result != 0 )); then
    for screenshot in ux-live ux-assigned ux-choose-food ux-connection ux-choose-probe ux-add-food reminder-after-log-now timeline-edit-dialog timeline-after-temperature-filter connected-cook-live connected-cook-final alert-routing guidance-plan prep-checklist food-first-live food-first-timeline food-first-note meal-preparation-note recipe-composed-live meal-finished-recipe-choice cook-pack-selective-preview cook-pack-saved-recipe cook-pack-recorded-history-preview show-guide-live show-guide-timeline show-guide-charts share-card-chart share-card-photo share-card-none share-card-relay share-card-preview telemetry-connections account-signed-in account-signed-out account-deletion-review account-deletion-complete sync-conflict-review community-report-saved community-report-status community-publisher-blocked public-detail public-selective-preview public-saved public-cook-review public-cook public-card public-fork-tweak public-plan-this publication-preview publication-complete publication-cookbook publication-owner-edit-preview publication-owner-draft-before-publish publication-owner-update-preview publication-failure source-change-review pro-paywall; do
      if timeout 10 adb shell run-as com.pittech.debug test -f "files/pittech-ui-test/${screenshot}.png"; then
        timeout 10 adb exec-out run-as com.pittech.debug cat "files/pittech-ui-test/${screenshot}.png" > "$output_dir/${screenshot}.png"
      fi
    done
    for tree in publication-before-publish-tree publication-failure-tree; do
      if timeout 10 adb shell run-as com.pittech.debug test -f "files/pittech-ui-test/${tree}.txt"; then
        timeout 10 adb exec-out run-as com.pittech.debug cat "files/pittech-ui-test/${tree}.txt" > "$output_dir/${tree}.txt"
      fi
    done
  fi
  timeout 20 adb exec-out screencap -p > "$output_dir/final-emulator-screen.png" 2>/dev/null
  # Preserve the exact failed shell command/line in CI logs and the artifact.
  if (( result != 0 )); then
    printf "Emulator script failed: exit=%s line=%s command=%s\\n" "$result" "${BASH_LINENO[0]:-unknown}" "${BASH_COMMAND:-unknown}" | tee "$output_dir/failure-context.txt" >&2
  fi
  python3 scripts/emit-ui-review-images.py "$output_dir/recipe-composed-live.png" "$output_dir/meal-finished-recipe-choice.png"
  # Only the terminal phase (verify, or a full `all` run) stops the shared
  # emulator; intermediate phases leave it running for the next step. Any
  # failure also stops it, because the job ends there anyway.
  if [[ "$phase" == "all" || "$phase" == "verify" ]] || (( result != 0 )); then
    stop_emulator
    if [[ -n "$emulator_pid" ]]; then
      wait "$emulator_pid" >/dev/null 2>&1 || true
    fi
  fi
  return "$result"
}
trap collect_evidence_and_stop EXIT

# #187: the first-run welcome would otherwise greet every UI-test class on a
# fresh data state — including the previous-release build below, which is
# built from current main and shows the same welcome on its first launch.
# Seed its seen flag in the app's preferences (merging into the existing
# file when one is present); WelcomeFlowTest clears the key itself when it
# needs the real first run. Call again after any `pm clear`.
seed_welcome_seen() {
  local existing attempt
  for attempt in 1 2 3; do
    existing="$(timeout 20 adb shell run-as com.pittech.debug cat shared_prefs/pittech-preferences.xml 2>/dev/null || true)"
    if [[ "$existing" == *"welcome-seen-v1"* ]]; then
      return 0
    fi
    if [[ "$existing" == *"</map>"* ]]; then
      existing="${existing/<\/map>/<boolean name=\"welcome-seen-v1\" value=\"true\" \/><\/map>}"
    else
      existing="<?xml version='1.0' encoding='utf-8' standalone='yes' ?><map><boolean name=\"welcome-seen-v1\" value=\"true\" /></map>"
    fi
    # shared_prefs/ does not exist until the app writes a preference, which a
    # fresh install (or an old release that never wrote one) has not done.
    # The nested quoting is the pattern the receipt write below uses: adb
    # shell joins its arguments, so the inner command must arrive quoted or
    # the redirection is parsed by the outer (non-app) shell and never lands.
    printf '%s' "$existing" | timeout 20 adb shell run-as com.pittech.debug sh -c "'mkdir -p shared_prefs; cat > shared_prefs/pittech-preferences.xml'" || true
  done
  echo "WARNING: could not seed the welcome-seen flag; UI tests may hit the first-run welcome." >&2
}

assert_png_file() {
  local name="$1"
  local screenshot="$2"
  if ! python3 - "$screenshot" <<'PY'
import pathlib
import sys

if not pathlib.Path(sys.argv[1]).read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
    raise SystemExit(1)
PY
  then
    rm -f "$screenshot"
    echo "The ${name} screenshot is missing or invalid." >&2
    return 1
  fi
}

png_has_magic() {
  python3 - "$1" <<'PY'
import pathlib
import sys

try:
    data = pathlib.Path(sys.argv[1]).read_bytes()
except OSError:
    raise SystemExit(1)
if not data.startswith(b"\x89PNG\r\n\x1a\n"):
    raise SystemExit(1)
PY
}

pull_app_screenshot() {
  local name="$1"
  local screenshot="$output_dir/${name}.png"
  # A single adb exec-out transfer can come back garbled under emulator
  # load even when the file is intact on the device: in the PR #222
  # cycle-4 API 36 / font 1.15 cell every suite passed and the first pull
  # still produced a non-PNG, while the failure collector's guarded pull
  # of the same file seconds later landed a valid PNG in the artifact.
  # Verify the file exists on the device and retry the transfer before
  # treating the screenshot as missing; a file that is truly absent or
  # invalid still fails through assert_png_file below.
  local attempt
  for attempt in 1 2 3 4; do
    if timeout 10 adb shell run-as com.pittech.debug test -f "files/pittech-ui-test/${name}.png" >/dev/null 2>&1; then
      timeout 20 adb exec-out run-as com.pittech.debug cat "files/pittech-ui-test/${name}.png" > "$screenshot" 2>/dev/null
      if png_has_magic "$screenshot"; then
        echo "Saved emulator screenshot: ${name}.png"
        return 0
      fi
    fi
    echo "Pull of ${name}.png (attempt ${attempt}) did not yield a valid PNG." >&2
    sleep 2
  done
  assert_png_file "$name" "$screenshot"
  echo "Saved emulator screenshot: ${name}.png"
}


# The API 37 preview image aborts in SurfaceFlinger's RegionSampling
# thread when its ranchu graphics mapper reads a color buffer
# through DMA; disable luma sampling and restart SurfaceFlinger
# once per emulator (re)start. No-op below API 37.
stabilize_api37_graphics() {
if (( api_level >= 37 )); then
  # This preview image aborts in SurfaceFlinger's RegionSampling thread when
  # its ranchu graphics mapper reads a color buffer through DMA.
  timeout 30 adb root >/dev/null 2>&1 || true
  timeout 60 adb wait-for-device || return 1
  shell_uid="$(timeout 10 adb shell id -u 2>/dev/null | tr -d '\r')"
  if [[ "$shell_uid" != "0" ]]; then
    echo "Android 17 emulator did not grant root shell access." >&2
    return 1
  fi
  timeout 20 adb shell setprop debug.sf.luma_sampling 0 || return 1
  luma_sampling_value="$(timeout 10 adb shell getprop debug.sf.luma_sampling 2>/dev/null | tr -d '\r')"
  if [[ "$luma_sampling_value" != "0" ]]; then
    echo "Could not disable SurfaceFlinger luma sampling." >&2
    return 1
  fi
  old_surfaceflinger_pid="$(timeout 10 adb shell pidof surfaceflinger 2>/dev/null | tr -d '\r' || true)"
  timeout 20 adb shell stop surfaceflinger || return 1
  timeout 20 adb shell start surfaceflinger || return 1
  timeout 60 adb wait-for-device || return 1
  for _ in $(seq 1 30); do
    new_surfaceflinger_pid="$(timeout 10 adb shell pidof surfaceflinger 2>/dev/null | tr -d '\r' || true)"
    if [[ -n "$new_surfaceflinger_pid" && "$new_surfaceflinger_pid" != "$old_surfaceflinger_pid" ]]; then
      break
    fi
    sleep 1
  done
  if [[ -z "$new_surfaceflinger_pid" || "$new_surfaceflinger_pid" == "$old_surfaceflinger_pid" ]]; then
    echo "SurfaceFlinger did not restart with luma sampling disabled." >&2
    return 1
  fi
fi

}

# One boot attempt. Runs with errexit suppressed by the caller's `if`, so
# every failure path returns 1 explicitly. A corrupt runner-image system
# image can kill the emulator or its graphics stack before boot completes;
# the caller retries once on a fresh AVD instead of losing the whole lane.
boot_emulator_once() {
printf 'no\n' | "$avdmanager_bin" create avd \
  --force \
  --name "$avd_name" \
  --package "$system_image" \
  --device "$device_name"

avd_config="$ANDROID_AVD_HOME/${avd_name}.avd/config.ini"
if (( api_level >= 37 )); then
  if ! grep -Eq '^target=android-37(\.0)?$' "$ANDROID_AVD_HOME/${avd_name}.ini"; then
    echo "The AVD tools did not recognize API 37; refusing an android-0 graphics configuration." >&2
    cat "$ANDROID_AVD_HOME/${avd_name}.ini" >&2
    return 1
  fi
  if [[ ! -f "$avd_config" ]]; then
    echo "The emulator AVD config was not created: $avd_config" >&2
    return 1
  fi
  if grep -q '^disk.dataPartition.size=' "$avd_config"; then
    sed -i 's/^disk.dataPartition.size=.*/disk.dataPartition.size=8G/' "$avd_config"
  else
    printf '\ndisk.dataPartition.size=8G\n' >> "$avd_config"
  fi
  configured_data_partition="$(grep '^disk.dataPartition.size=' "$avd_config")"
  if [[ "$configured_data_partition" != "disk.dataPartition.size=8G" ]]; then
    echo "Could not set the Android 17 emulator data partition size." >&2
    return 1
  fi
  echo "Configured Android 17 emulator data partition: 8G."
fi

setsid "$emulator_bin" \
  -avd "$avd_name" \
  -no-window \
  -gpu lavapipe \
  -noaudio \
  -no-boot-anim \
  -no-snapshot \
  -camera-back none \
  "${emulator_memory_args[@]}" \
  -wipe-data \
  > "$output_dir/emulator.log" 2>&1 &
emulator_pid=$!
printf '%s' "$emulator_pid" > "$emulator_pid_file"

adb start-server || return 1
timeout 240 adb wait-for-device || return 1

stabilize_api37_graphics || return 1
boot_deadline=$((SECONDS + 420))
until [[ "$(timeout 15 adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)" == "1" ]]; do
  if (( SECONDS >= boot_deadline )); then
    echo "The Android emulator did not finish booting within 7 minutes." >&2
    cat "$output_dir/emulator.log" >&2
    return 1
  fi
  if ! kill -0 "$emulator_pid" 2>/dev/null; then
    echo "The Android emulator process exited before boot completed." >&2
    cat "$output_dir/emulator.log" >&2
    return 1
  fi
  sleep 5
done
  return 0
}

apply_display_settings() {
  timeout 30 adb shell settings put global window_animation_scale 0
  timeout 30 adb shell settings put global transition_animation_scale 0
  timeout 30 adb shell settings put global animator_duration_scale 0
  font_scale="${PITTECH_FONT_SCALE:-1.15}"
  timeout 30 adb shell settings put system font_scale "$font_scale"
  echo "Using Android font scale ${font_scale}."
  # Issue #316: the cached-apps freezer must not freeze the app process
  # the upgrade phase kills and waits on. In run 43922038257 (font 1.5),
  # ActivityManager restarted the process for the recording service and
  # then froze it 24 s later ("freezing <pid> com.pittech.debug") —
  # before the service could promote to foreground — while its restart
  # was being rescheduled under memory pressure; the staged 600 s
  # restart deadline expired with the process alive but frozen. The
  # behavior under test (AMS restarts the sticky service, it promotes,
  # sampling resumes) still has to genuinely happen; the freezer is a
  # CI-emulator determinism setting in the same family as the animation
  # scales above.
  timeout 30 adb shell settings put global cached_apps_freezer disabled
  timeout 30 adb shell device_config put activity_manager_native_boot use_freezer false || true
}

run_boot_phase() {
  echo "Creating a clean ${device_name} emulator image for API ${api_level}."
  local attempt
  for attempt in 1 2; do
    if boot_emulator_once; then
      echo "Emulator booted on attempt ${attempt}."
      break
    fi
    echo "Emulator boot attempt ${attempt} did not complete." >&2
    stop_emulator
    emulator_pid=""
    rm -f "$emulator_pid_file"
    rm -rf "${ANDROID_AVD_HOME:?}/${avd_name}.avd" "${ANDROID_AVD_HOME:?}/${avd_name}.ini"
    if [[ "$attempt" == "2" ]]; then
      echo "The Android emulator did not boot after two attempts." >&2
      exit 1
    fi
    echo "Retrying the boot once with a fresh AVD."
  done

apply_display_settings
}


# One restart attempt: relaunch the EXISTING AVD without -wipe-data.
# Installed builds, app data and the screenshots earlier phases saved
# live on the data partition and must survive — the verify phase pulls
# them — so only the emulator process and the Android system state
# restart; the app process dies with the emulator, so the next phase
# also starts from a cold app process.
restart_emulator_once() {
  setsid "$emulator_bin" \
    -avd "$avd_name" \
    -no-window \
    -gpu lavapipe \
    -noaudio \
    -no-boot-anim \
    -no-snapshot \
    -camera-back none \
    "${emulator_memory_args[@]}" \
    > "$output_dir/emulator-restart.log" 2>&1 &
  emulator_pid=$!
  printf '%s' "$emulator_pid" > "$emulator_pid_file"

  adb start-server || return 1
  timeout 240 adb wait-for-device || return 1

  stabilize_api37_graphics || return 1

  boot_deadline=$((SECONDS + 420))
  until [[ "$(timeout 15 adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)" == "1" ]]; do
    if (( SECONDS >= boot_deadline )); then
      echo "The Android emulator did not finish rebooting within 7 minutes." >&2
      cat "$output_dir/emulator-restart.log" >&2
      return 1
    fi
    if ! kill -0 "$emulator_pid" 2>/dev/null; then
      echo "The Android emulator process exited before reboot completed." >&2
      cat "$output_dir/emulator-restart.log" >&2
      return 1
    fi
    sleep 5
  done
  return 0
}

# Issue #316: the companion chunks ran last in the suites phase, after
# 121 data/integration tests (plus the upgrade phase) on an emulator
# that had not restarted since boot, and every companion failure in run
# 42892930438's four attempts landed in chunks 1-2 while those 121 tests
# passed in every attempt. Restarting the emulator in place gives the
# companion phase a fresh Android system without losing the phase's
# earlier work.
phase_restart() {
  echo "Restarting the emulator on the existing AVD (no wipe) before the companion suites."
  local old_pid=""
  if [[ -f "$emulator_pid_file" ]]; then
    old_pid="$(cat "$emulator_pid_file" 2>/dev/null || true)"
  fi
  stop_emulator
  # adb emu kill is asynchronous: wait until the old process is really
  # gone and the device leaves adb's list before relaunching, or the
  # new emulator can collide with the dying one on the same console.
  if [[ -n "$old_pid" ]]; then
    for _ in $(seq 1 30); do
      kill -0 "$old_pid" 2>/dev/null || break
      sleep 1
    done
  fi
  emulator_pid=""
  rm -f "$emulator_pid_file"
  for _ in $(seq 1 30); do
    if ! timeout 10 adb devices 2>/dev/null | grep -q '^emulator-'; then break; fi
    sleep 1
  done
  local attempt
  for attempt in 1 2; do
    if restart_emulator_once; then
      echo "Emulator restarted on attempt ${attempt}."
      break
    fi
    echo "Emulator restart attempt ${attempt} did not complete." >&2
    stop_emulator
    emulator_pid=""
    rm -f "$emulator_pid_file"
    if [[ "$attempt" == "2" ]]; then
      echo "The Android emulator did not reboot after two attempts." >&2
      exit 1
    fi
    echo "Retrying the restart once."
  done
  apply_display_settings
}

phase_upgrade() {
app_apk="${GITHUB_WORKSPACE:-$(pwd)}/app/build/outputs/apk/debug/app-debug.apk"
test_apk="${GITHUB_WORKSPACE:-$(pwd)}/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
if [[ ! -f "$app_apk" || ! -f "$test_apk" ]]; then
  echo "Build the app and instrumented test APKs before running this script." >&2
  echo "Expected: $app_apk and $test_apk" >&2
  exit 1
fi

previous_dir="${RUNNER_TEMP:-/tmp}/pittech-before"
if (( api_level == 36 )) && [[ -f "$previous_dir/app/build/outputs/apk/debug/app-debug.apk" ]]; then
  echo "Installing the previous release and saving a cook before updating in place."
  timeout 120 adb install -r "$previous_dir/app/build/outputs/apk/debug/app-debug.apk"
  timeout 120 adb install -r -t "$previous_dir/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
  # The previous release is built from current main, so its first launch
  # shows the #187 welcome too; seed it before test02 drives its UI, exactly
  # as the current build is seeded below.
  seed_welcome_seen
  previous_instrumentation="$(adb shell pm list instrumentation | sed -n 's/^instrumentation:\([^ ]*\) (target=com\.pittech\.debug)$/\1/p' | head -n 1 | tr -d '\r')"
  timeout 12m adb shell am instrument -w -r \
    -e class 'com.pittech.PitTechUserFlowsTest#test02_createCookWithDishAndPreparationAndSaveLocally' \
    "$previous_instrumentation" | tee "$output_dir/previous-release-cook.txt"
  grep -q '^INSTRUMENTATION_STATUS_CODE: 0' "$output_dir/previous-release-cook.txt"
  grep -q 'OK (1 test)' "$output_dir/previous-release-cook.txt"
  ! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$output_dir/previous-release-cook.txt"
  timeout 20 adb shell am force-stop com.pittech.debug
fi

timeout 120 adb install -r "$app_apk"
timeout 120 adb install -r -t "$test_apk"

# The in-place upgrade kept the previous phase's app data, so the seeded
# flag normally survives; call again so the current build is seeded for
# certain before the suites run (a no-op when the flag is already present).
seed_welcome_seen

if (( api_level >= 37 )); then
  # Ahead-of-time compilation avoids startup ANRs while this preview image is
  # still doing first-boot dex work on the CI runner. Test assertions stay identical.
  timeout 180 adb shell cmd package compile -m speed -f com.pittech.debug
fi

instrumentation_target="$(adb shell pm list instrumentation | sed -n 's/^instrumentation:\([^ ]*\) (target=com\.pittech\.debug)$/\1/p' | head -n 1 | tr -d '\r')"
if [[ -z "$instrumentation_target" ]]; then
  echo "Could not find the installed PitTech instrumentation runner." >&2
  adb shell pm list instrumentation >&2
  exit 1
fi

if (( api_level == 36 )) && [[ -f "$previous_dir/app/build/outputs/apk/debug/app-debug.apk" ]]; then
  echo "Checking the previous cook and its ingredients after the APK and Room schema upgrade."
  timeout 12m adb shell am instrument -w -r \
    -e class com.pittech.UpgradeValidationTest \
    "$instrumentation_target" | tee "$output_dir/upgrade-validation.txt"
  grep -q '^INSTRUMENTATION_STATUS_CODE: 0' "$output_dir/upgrade-validation.txt"
  grep -q 'OK (1 test)' "$output_dir/upgrade-validation.txt"
  ! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$output_dir/upgrade-validation.txt"
fi

if (( api_level == 36 )) && [[ -f "$previous_dir/app/build/outputs/apk/debug/app-debug.apk" ]]; then
  echo "Validating package replacement while a foreground recorder is running."
  timeout 20 adb shell pm clear com.pittech.debug
  timeout 120 adb install -r -d "$previous_dir/app/build/outputs/apk/debug/app-debug.apk"
  timeout 120 adb install -r -d -t "$previous_dir/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk"
  # The pm clear wiped the seeded welcome flag, and prepareRunningCook
  # launches the previous build's MainActivity: without the flag it waits
  # on the Welcome surface, the main UI never composes, the grill monitor
  # never goes foreground, and no device is ever selected. Seed the
  # previous build now; the restore after the upgrade below stays as the
  # guarantee for the phases that follow it.
  seed_welcome_seen
  timeout 12m adb shell am instrument -w -r \
    -e class 'com.pittech.LiveUpgradeRecordingTest#prepareRunningCook' \
    "$instrumentation_target" | tee "$output_dir/live-upgrade-prepare.txt"
  grep -q 'OK (1 test)' "$output_dir/live-upgrade-prepare.txt"
  ! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$output_dir/live-upgrade-prepare.txt"
  # Instrumentation completion asynchronously kills its target process —
  # the same hazard the telemetry section below already handles. In run
  # 43938072799 attempt 2 the kill landed ~3 s after prepare finished,
  # after the foreground service had started (20:01:07) and around the
  # relaunch below: the activity's process died mid-wait and the
  # service poll could never succeed. Force-stop first so the kill is
  # deterministic and already landed, then cold-start the OLD app; the
  # prepared cook is durable state and survives, exactly as the
  # telemetry section's force-stop + cold start relies on.
  timeout 20 adb shell am force-stop com.pittech.debug
  # Only the OLD app is opened. Require its foreground service before replacement.
  timeout 20 adb shell am start -W -n com.pittech.debug/com.pittech.MainActivity
  timeout 20 adb shell input keyevent KEYCODE_HOME
  service_ready=false
  for attempt in $(seq 1 30); do
    if adb shell dumpsys activity services com.pittech.debug | grep -q 'isForeground=true'; then
      service_ready=true
      break
    fi
    sleep 1
  done
  [[ "$service_ready" == true ]]
  timeout 120 adb install -r -t "$test_apk"
  # Deliberately NO force-stop: installing the APK interrupts the old service.
  timeout 120 adb install -r "$app_apk"
  # The pm clear above wiped the seeded welcome flag (#187); restore it.
  seed_welcome_seen
  # Use a boundary after installation, then wait for another real accepted sample.
  install_epoch="$(adb shell date +%s | tr -d '\r')"
  [[ "$install_epoch" =~ ^[0-9]+$ ]]
  receipt_boundary="$(( (install_epoch + 1) * 1000 ))"
  adb shell run-as com.pittech.debug sh -c "'echo $receipt_boundary > files/upgrade-install-started.txt'"
  recovered=false
  for attempt in $(seq 1 60); do
    receipt="$(adb shell run-as com.pittech.debug cat files/upgrade-recording-receipt.txt 2>/dev/null | tr -d '\r' || true)"
    if [[ "$receipt" =~ ^[0-9]+$ ]] && (( receipt > receipt_boundary )) &&
       adb shell dumpsys activity services com.pittech.debug | grep -q 'isForeground=true'; then
      recovered=true
      break
    fi
    sleep 1
  done
  if [[ "$recovered" != true ]]; then
    adb shell dumpsys activity services com.pittech.debug > "$output_dir/live-upgrade-services.txt"
    adb logcat -d -t 500 > "$output_dir/live-upgrade-logcat.txt"
    echo "No foreground recorder with an accepted post-update receipt was observed." >&2
    exit 1
  fi
  timeout 12m adb shell am instrument -w -r \
    -e class 'com.pittech.LiveUpgradeRecordingTest#recordingRecoversWithoutOpeningActivity' \
    "$instrumentation_target" | tee "$output_dir/live-upgrade-validate.txt"
  grep -q 'OK (1 test)' "$output_dir/live-upgrade-validate.txt"
  ! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$output_dir/live-upgrade-validate.txt"
  timeout 20 adb shell am force-stop com.pittech.debug
fi

echo "Preparing durable telemetry for a real process-death test."
timeout 3m adb shell am instrument -w -r -e class 'com.pittech.TelemetryProcessDeathTest#preparePersistedBackgroundCook' "$instrumentation_target" | tee "$output_dir/telemetry-process-prepare.txt"
grep -q 'OK (1 test)' "$output_dir/telemetry-process-prepare.txt"
# Instrumentation completion asynchronously kills its target process. Cold-start the
# prepared app once so the launch cannot race that kill; the tested kill below is
# run-as kill -9 and is deliberately never a force-stop.
timeout 20 adb shell am force-stop com.pittech.debug
timeout 30 adb shell am start -W -n com.pittech.debug/com.pittech.MainActivity
previous_receipt=""
for _ in $(seq 1 60); do
  previous_receipt="$(timeout 10 adb shell run-as com.pittech.debug cat no_backup/telemetry-process-ci.receipt 2>/dev/null | tr -d '\r' || true)"
  if [[ "$previous_receipt" =~ ^[0-9]+$ ]]; then break; fi
  sleep 1
done
[[ "$previous_receipt" =~ ^[0-9]+$ ]]
# Visible sampling can commit before the foreground service is ready. Observe its
# actual foreground state before testing Android's sticky-service restart contract.
for _ in $(seq 1 30); do
  timeout 20 adb shell dumpsys activity services com.pittech.debug > "$output_dir/telemetry-process-before-services.txt"
  if grep -q 'isForeground=true' "$output_dir/telemetry-process-before-services.txt"; then break; fi
  sleep 1
done
grep -q 'isForeground=true' "$output_dir/telemetry-process-before-services.txt"
timeout 10 adb shell input keyevent KEYCODE_HOME
# Wait for the Home transition instead of killing a still-resumed activity.
for _ in $(seq 1 30); do
  timeout 20 adb shell dumpsys activity activities > "$output_dir/telemetry-process-before-activities.txt"
  if ! grep -qE 'mResumedActivity.*com.pittech.debug' "$output_dir/telemetry-process-before-activities.txt"; then break; fi
  sleep 1
done
if grep -qE 'mResumedActivity.*com.pittech.debug' "$output_dir/telemetry-process-before-activities.txt"; then exit 1; fi
# Establish ongoing background collection before killing it. A foreground service
# can be promoted while the Activity's Home/stop transition is still being handled;
# the receipt captured above only proves collection during the visible launch.
background_receipt=""
for _ in $(seq 1 60); do
  background_receipt="$(timeout 10 adb shell run-as com.pittech.debug cat no_backup/telemetry-process-ci.receipt 2>/dev/null | tr -d '\r' || true)"
  if [[ "$background_receipt" =~ ^[0-9]+$ && "$background_receipt" -gt "$previous_receipt" ]]; then break; fi
  sleep 1
done
[[ "$background_receipt" =~ ^[0-9]+$ && "$background_receipt" -gt "$previous_receipt" ]]
previous_receipt="$background_receipt"
timeout 20 adb shell dumpsys activity services com.pittech.debug > "$output_dir/telemetry-process-before-services.txt"
grep -q 'isForeground=true' "$output_dir/telemetry-process-before-services.txt"
old_telemetry_pid="$(timeout 10 adb shell pidof com.pittech.debug | tr -d '\r')"
[[ "$old_telemetry_pid" =~ ^[0-9]+$ ]]
timeout 10 adb shell run-as com.pittech.debug kill -9 "$old_telemetry_pid"
# Staged restart evidence: system restart latency is unbounded, but the 15s
# sampling cadence is not - the receipt window starts once the service is
# confirmed up, so every stage shares one wall-clock deadline and exits early.
# The deadline is 600s, not the original 300s: on the current runner image
# the font-1.5 lane's restart came back with a new PID but its foreground
# service had still not promoted when 300s ran out (push 69f4119, run
# 42837405480), while every stage assertion below is unchanged.
restart_start=$SECONDS
restart_deadline=$((restart_start + 600))
new_telemetry_pid=""
restored_receipt=""
last_receipt_seen=""
pid_wait_secs=0
service_wait_secs=0
receipt_wait_secs=0
capture_telemetry_restart_failure() {
  local failed_stage="$1"
  set +e
  timeout 10 adb shell ps -A 2>/dev/null | grep 'com.pittech.debug' > "$output_dir/telemetry-process-after-ps.txt" 2>&1 || true
  timeout 10 adb shell pidof com.pittech.debug > "$output_dir/telemetry-process-after-pid.txt" 2>&1 || true
  timeout 20 adb shell dumpsys activity services com.pittech.debug > "$output_dir/telemetry-process-after-services.txt" 2>&1 || true
  last_receipt_seen="$(timeout 10 adb shell run-as com.pittech.debug cat no_backup/telemetry-process-ci.receipt 2>/dev/null | tr -d '\r' || true)"
  {
    printf 'Failed stage: %s\n' "$failed_stage"
    printf 'Previous PID: %s\n' "$old_telemetry_pid"
    printf 'Restored PID: %s\n' "${new_telemetry_pid:-<none>}"
    printf 'Previous receipt: %s\n' "$previous_receipt"
    printf 'Last receipt seen: %s\n' "${last_receipt_seen:-<none>}"
    printf 'PID wait secs: %s\n' "$pid_wait_secs"
    printf 'Service wait secs: %s\n' "$service_wait_secs"
    printf 'Receipt wait secs: %s\n' "$receipt_wait_secs"
    printf 'Total elapsed secs: %s\n' "$((SECONDS - restart_start))"
  } > "$output_dir/telemetry-process-restart.txt"
  echo "Telemetry restart evidence failed at stage '${failed_stage}': previous PID ${old_telemetry_pid}, restored PID '${new_telemetry_pid:-<none>}', previous receipt ${previous_receipt}, last receipt '${last_receipt_seen:-<none>}'." >&2
  exit 1
}
pid_stage_start=$SECONDS
while (( SECONDS < restart_deadline )); do
  new_telemetry_pid="$(timeout 10 adb shell pidof com.pittech.debug 2>/dev/null | tr -d '\r' || true)"
  if [[ "$new_telemetry_pid" =~ ^[0-9]+$ && "$new_telemetry_pid" != "$old_telemetry_pid" ]]; then break; fi
  sleep 1
done
pid_wait_secs=$((SECONDS - pid_stage_start))
if [[ ! "$new_telemetry_pid" =~ ^[0-9]+$ ]] || [[ "$new_telemetry_pid" == "$old_telemetry_pid" ]]; then
  capture_telemetry_restart_failure "new-pid"
fi
service_stage_start=$SECONDS
service_ready=false
while (( SECONDS < restart_deadline )); do
  services_dump="$(timeout 10 adb shell dumpsys activity services com.pittech.debug 2>/dev/null || true)"
  if grep -q 'CookRecordingService' <<<"$services_dump" && grep -q 'isForeground=true' <<<"$services_dump"; then
    service_ready=true
    break
  fi
  sleep 1
done
service_wait_secs=$((SECONDS - service_stage_start))
if [[ "$service_ready" != true ]]; then
  capture_telemetry_restart_failure "foreground-service"
fi
receipt_stage_start=$SECONDS
while (( SECONDS < restart_deadline )); do
  restored_receipt="$(timeout 10 adb shell run-as com.pittech.debug cat no_backup/telemetry-process-ci.receipt 2>/dev/null | tr -d '\r' || true)"
  if [[ "$restored_receipt" =~ ^[0-9]+$ ]]; then
    last_receipt_seen="$restored_receipt"
  fi
  if [[ "$restored_receipt" =~ ^[0-9]+$ && "$restored_receipt" -gt "$previous_receipt" ]]; then break; fi
  sleep 1
done
receipt_wait_secs=$((SECONDS - receipt_stage_start))
if [[ ! "$restored_receipt" =~ ^[0-9]+$ ]] || [[ "$restored_receipt" -le "$previous_receipt" ]]; then
  capture_telemetry_restart_failure "receipt"
fi
# The fixture receipt is the persisted Room watermark, not an uncommitted frame.
timeout 20 adb shell dumpsys activity services com.pittech.debug > "$output_dir/telemetry-process-services.txt"
grep -q 'isForeground=true' "$output_dir/telemetry-process-services.txt"
{
  printf 'Previous PID: %s\n' "$old_telemetry_pid"
  printf 'Restored PID: %s\n' "$new_telemetry_pid"
  printf 'Previous receipt: %s\n' "$previous_receipt"
  printf 'Restored receipt: %s\n' "$restored_receipt"
  printf 'Last receipt seen: %s\n' "$last_receipt_seen"
  printf 'PID wait secs: %s\n' "$pid_wait_secs"
  printf 'Service wait secs: %s\n' "$service_wait_secs"
  printf 'Receipt wait secs: %s\n' "$receipt_wait_secs"
  printf 'Total elapsed secs: %s\n' "$((SECONDS - restart_start))"
} > "$output_dir/telemetry-process-restart.txt"
timeout 20 adb shell dumpsys activity activities > "$output_dir/telemetry-process-activities.txt"
if grep -E 'mResumedActivity.*com.pittech.debug' "$output_dir/telemetry-process-activities.txt"; then
  echo "Telemetry recovery unexpectedly required a visible activity." >&2
  exit 1
fi
timeout 3m adb shell am instrument -w -r -e previousReceipt "$previous_receipt" -e class 'com.pittech.TelemetryProcessDeathTest#validateRestoredCookWithoutOpeningAnActivity' "$instrumentation_target" | tee "$output_dir/telemetry-process-validate.txt"
grep -q 'OK (1 test)' "$output_dir/telemetry-process-validate.txt"

}

phase_suites() {
  discover_instrumentation_target

telemetry_test_output="$output_dir/telemetry-integration-tests.txt"
telemetry_test_selector='com.pittech.data.TelemetryRecordingIntegrationTest,com.pittech.devices.TelemetryTokenStoreTest,com.pittech.devices.CombustionAnchorStoreTest,com.pittech.devices.TelemetryRecoveryIntegrationTest,com.pittech.devices.TelemetryRuntimeIntegrationTest,com.pittech.TelemetryRecordingServiceTest,com.pittech.TelemetryConnectionsScreenTest'
# Issue #316: every suite in this phase starts from a cold app process
# (force-stop, data untouched) — the hygiene the companion chunks
# already had. The suites previously inherited whatever process state
# the suites before them accumulated.
timeout 20 adb shell am force-stop com.pittech.debug
echo "Running telemetry persistence, credentials, recovery and UI tests on API $api_level."
timeout 10m adb shell am instrument -w -r -e class "$telemetry_test_selector" "$instrumentation_target" | tee "$telemetry_test_output"
if ! grep -q 'OK (25 tests)' "$telemetry_test_output" || grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$telemetry_test_output"; then
  echo "Telemetry instrumentation tests did not all pass." >&2
  exit 1
fi

cloud_test_output="$output_dir/grillirg-cloud-tests.txt"
cloud_test_selector='com.pittech.ui.GrillirGCloudMonitorScreenTest,com.pittech.devices.PrimePolarisSessionStoreTest'
timeout 20 adb shell am force-stop com.pittech.debug
echo "Running GrillirG cloud UI and encrypted-session tests on API $api_level."
timeout 8m adb shell am instrument -w -r \
  -e class "$cloud_test_selector" \
  "$instrumentation_target" | tee "$cloud_test_output"
cloud_passed_count="$(grep -c '^INSTRUMENTATION_STATUS_CODE: 0' "$cloud_test_output" || true)"
if [[ "$cloud_passed_count" -ne 5 ]] || ! grep -q 'OK (5 tests)' "$cloud_test_output" ||
   grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$cloud_test_output"; then
  echo "GrillirG cloud instrumentation tests did not all pass." >&2
  exit 1
fi

provider_test_output="$output_dir/connected-provider-tests.txt"
provider_test_selector='com.pittech.ui.ConnectedGrillProviderScreenTest,com.pittech.devices.ConnectedGrillSessionStoreTest,com.pittech.data.ConnectedGrillCookIntegrationTest,com.pittech.ConnectedGrillRecordingServiceTest'
timeout 20 adb shell am force-stop com.pittech.debug
echo "Running provider setup, credential isolation, and four-probe cook integration tests on API $api_level."
timeout 10m adb shell am instrument -w -r \
  -e class "$provider_test_selector" \
  "$instrumentation_target" | tee "$provider_test_output"
provider_passed_count="$(grep -c '^INSTRUMENTATION_STATUS_CODE: 0' "$provider_test_output" || true)"
if [[ "$provider_passed_count" -ne 11 ]] || ! grep -q 'OK (11 tests)' "$provider_test_output" ||
   grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$provider_test_output"; then
  echo "Connected-provider instrumentation tests did not all pass." >&2
  exit 1
fi
if timeout 10 adb shell run-as com.pittech.debug test -f files/pittech-ui-test/provider-four-probe-setup.png; then
  timeout 10 adb exec-out run-as com.pittech.debug cat files/pittech-ui-test/provider-four-probe-setup.png > "$output_dir/provider-four-probe-setup.png"
fi

recording_test_output="$output_dir/cook-recording-tests.txt"
recording_test_selector='com.pittech.data.CookRecordingIntegrationTest,com.pittech.data.CookNoteIntegrationTest,com.pittech.data.CookExperienceMigrationTest,com.pittech.data.CookPhaseIntegrationTest,com.pittech.data.EventRecordingPathsTest,com.pittech.CookRecordingServiceTest,com.pittech.CookRecordingRecoveryTest,com.pittech.ui.ConnectedCookScreenTest'
timeout 20 adb shell am force-stop com.pittech.debug
echo "Running connected-cook persistence, migration, background-service, and UI tests on API $api_level."
timeout 10m adb shell am instrument -w -r \
  -e class "$recording_test_selector" \
  "$instrumentation_target" | tee "$recording_test_output"
recording_passed_count="$(grep -c '^INSTRUMENTATION_STATUS_CODE: 0' "$recording_test_output" || true)"
recording_expected_count=30
if [[ "$recording_passed_count" -ne "$recording_expected_count" ]] || ! grep -q "OK (${recording_expected_count} tests)" "$recording_test_output" ||
   grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$recording_test_output"; then
  echo "Connected-cook instrumentation tests did not all pass." >&2
  exit 1
fi
for shot in ux-live ux-assigned ux-choose-food ux-connection ux-add-food; do pull_app_screenshot "$shot"; done
if timeout 10 adb shell run-as com.pittech.debug test -f files/pittech-ui-test/connected-cook-live.png; then
  timeout 10 adb exec-out run-as com.pittech.debug cat files/pittech-ui-test/connected-cook-live.png > "$output_dir/connected-cook-live.png"
fi

recipe_test_output="$output_dir/recipe-preparation-tests.txt"
timeout 20 adb shell am force-stop com.pittech.debug
echo "Running recipe ownership, archive and durable preparation timer tests."
timeout 8m adb shell am instrument -w -r \
  -e class 'com.pittech.data.RecipeIntegrationTest,com.pittech.data.ActivityTimerIntegrationTest,com.pittech.data.ActivityTimerMigrationTest,com.pittech.data.RecipeCompositionIntegrationTest,com.pittech.data.ReminderIntegrationTest,com.pittech.data.ReminderMigrationTest,com.pittech.data.CrossPlatformArchiveTest,com.pittech.data.SharingIntegrationTest,com.pittech.data.CookPackIntegrationTest,com.pittech.data.CookPackCrossPlatformTest,com.pittech.data.DenseSharingPersistenceTest,com.pittech.data.WorkbookIntegrationTest,com.pittech.data.RecipeGuideIntegrationTest,com.pittech.data.ShareCardIntegrationTest,com.pittech.data.RelayStorageTest,com.pittech.data.AccountStorageTest,com.pittech.data.PublicStorageTest,com.pittech.data.PublicationOperationsTest,com.pittech.data.OwnedPublicationTest,com.pittech.data.PublicationAcceptanceTest,com.pittech.data.LocalJournalRemovalTest,com.pittech.data.PrivateSyncStoreTest,com.pittech.data.PrivateSyncApplyTest,com.pittech.data.PlanDerivedAlertsTest' \
  "$instrumentation_target" | tee "$recipe_test_output"
grep -q 'OK (50 tests)' "$recipe_test_output"
! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$recipe_test_output"
for card in chart photo none relay manual; do
  timeout 10 adb exec-out run-as com.pittech.debug cat "files/pittech-ui-test/share-card-${card}.png" > "$output_dir/share-card-${card}.png"
done
mkdir -p "$output_dir/portable-fixtures"
timeout 20 adb exec-out run-as com.pittech.debug cat files/pittech-publication/android-publication.pittech > "$output_dir/portable-fixtures/android-publication.pittech"
timeout 20 adb exec-out run-as com.pittech.debug cat files/pittech-publication/android-owned-update.pittech > "$output_dir/portable-fixtures/android-owned-update.pittech"
for kind in variant collection attempt; do
  timeout 20 adb exec-out run-as com.pittech.debug cat "files/pittech-publication/android-publication-$kind.pittech" > "$output_dir/portable-fixtures/android-publication-$kind.pittech"
done
timeout 20 adb exec-out run-as com.pittech.debug cat files/pittech-portable/android-meal-v9.zip > "$output_dir/portable-fixtures/android-meal-v9.zip"


}

phase_companion() {
  discover_instrumentation_target

# Issue #316: the companion chunks are their own phase, run after the
# restart phase, instead of the tail of the suites phase. In run
# 42892930438's four failed attempts the chunks were the only failures
# in the phase — they inherited an emulator that had already run the
# upgrade phase plus 121 data/integration tests since boot.
#
# The companion selector outgrew a single invocation: its 102 tests could
# not reliably finish inside the suite's 8-minute wrapper on the current
# runner image's slower emulator draws — lanes died mid-suite with every
# test so far passing (issue #296) — while the 25–50-test suites around it
# fit comfortably. The selector therefore runs as sequential chunks
# in its original class order, each inside the same 8-minute wrapper the
# 50-test recipe suite in the suites phase uses. The chunks are disjoint, no class is
# split, and their expected counts sum to the suite's 102 (guarded
# below); each chunk must report its full count or the phase fails,
# exactly as the single invocation did.
#
# The original three chunks (33/37/32) still lost individual tests on the
# font-1.5 lane to compose idle timeouts inside each long session —
# ComposeTimeoutException, "No compose hierarchies", semantics fetch
# failures. PR #310's two attempts lost 3 and then 4 of chunk 1's 33; the
# 206189d push lost 3 of chunk 1 and the 57ff45a push lost 1 of chunk 3,
# with the same heavy screen classes recurring. The chunks are therefore
# six (~13–20 tests each), and the app process is force-stopped before
# every chunk: each chunk starts from a cold app process instead of
# inheriting the process state accumulated by the hundred-plus tests
# that ran before it. App data is untouched — a force-stop kills the
# process only, exactly as the upgrade phase's force-stops already do.
companion_expected_total=0

companion_1_test_output="$output_dir/companion-tests-1.txt"
companion_1_expected_count=14
echo "Running cook playbook persistence and archive tests (companion chunk 1 of 6: ${companion_1_expected_count} tests)."
timeout 20 adb shell am force-stop com.pittech.debug
timeout 8m adb shell am instrument -w -r \
  -e class 'com.pittech.CookChartScreenTest,com.pittech.CookNoteScreenTest,com.pittech.FoodFirstCookScreenTest,com.pittech.PlaybookPersistenceTest,com.pittech.GuidanceIntegrationTest,com.pittech.GuidanceScreenTest,com.pittech.PreparationPersistenceTest,com.pittech.PreparationScreenTest' \
  "$instrumentation_target" | tee "$companion_1_test_output"
grep -q "OK (${companion_1_expected_count} tests)" "$companion_1_test_output"
! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$companion_1_test_output"
companion_expected_total=$((companion_expected_total + companion_1_expected_count))

companion_2_test_output="$output_dir/companion-tests-2.txt"
companion_2_expected_count=19
echo "Running cook playbook persistence and archive tests (companion chunk 2 of 6: ${companion_2_expected_count} tests)."
timeout 20 adb shell am force-stop com.pittech.debug
timeout 8m adb shell am instrument -w -r \
  -e class 'com.pittech.MealRecipeUserFlowsTest,com.pittech.AccountUserFlowTest' \
  "$instrumentation_target" | tee "$companion_2_test_output"
grep -q "OK (${companion_2_expected_count} tests)" "$companion_2_test_output"
! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$companion_2_test_output"
companion_expected_total=$((companion_expected_total + companion_2_expected_count))

companion_3_test_output="$output_dir/companion-tests-3.txt"
companion_3_expected_count=17
echo "Running cook playbook persistence and archive tests (companion chunk 3 of 6: ${companion_3_expected_count} tests)."
timeout 20 adb shell am force-stop com.pittech.debug
timeout 8m adb shell am instrument -w -r \
  -e class 'com.pittech.CommunityControlsUserFlowTest,com.pittech.PublicDiscoveryUserFlowTest,com.pittech.PublicationUserFlowTest,com.pittech.InsightsFreeToolsTest,com.pittech.ProPaywallContentTest' \
  "$instrumentation_target" | tee "$companion_3_test_output"
grep -q "OK (${companion_3_expected_count} tests)" "$companion_3_test_output"
! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$companion_3_test_output"
companion_expected_total=$((companion_expected_total + companion_3_expected_count))

companion_4_test_output="$output_dir/companion-tests-4.txt"
companion_4_expected_count=20
echo "Running cook playbook persistence and archive tests (companion chunk 4 of 6: ${companion_4_expected_count} tests)."
timeout 20 adb shell am force-stop com.pittech.debug
timeout 8m adb shell am instrument -w -r \
  -e class 'com.pittech.ProPaywallFlowTest,com.pittech.ProPaywallNoInterruptTest,com.pittech.ProPaywallTest,com.pittech.CommunityBenchmarksTest' \
  "$instrumentation_target" | tee "$companion_4_test_output"
grep -q "OK (${companion_4_expected_count} tests)" "$companion_4_test_output"
! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$companion_4_test_output"
companion_expected_total=$((companion_expected_total + companion_4_expected_count))

companion_5_test_output="$output_dir/companion-tests-5.txt"
companion_5_expected_count=13
echo "Running cook playbook persistence and archive tests (companion chunk 5 of 6: ${companion_5_expected_count} tests)."
timeout 20 adb shell am force-stop com.pittech.debug
timeout 8m adb shell am instrument -w -r \
  -e class 'com.pittech.CommunityBenchmarksFlowTest,com.pittech.ProPersonalTest' \
  "$instrumentation_target" | tee "$companion_5_test_output"
grep -q "OK (${companion_5_expected_count} tests)" "$companion_5_test_output"
! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$companion_5_test_output"
companion_expected_total=$((companion_expected_total + companion_5_expected_count))

companion_6_test_output="$output_dir/companion-tests-6.txt"
companion_6_expected_count=19
echo "Running cook playbook persistence and archive tests (companion chunk 6 of 6: ${companion_6_expected_count} tests)."
timeout 20 adb shell am force-stop com.pittech.debug
timeout 8m adb shell am instrument -w -r \
  -e class 'com.pittech.ProPersonalFlowTest,com.pittech.WelcomeFlowTest,com.pittech.FlowingLiveScreenTest,com.pittech.FlowingStoryScreenTest,com.pittech.FlowingPlanBoardScreenTest,com.pittech.FlowingHappyPathFlowTest' \
  "$instrumentation_target" | tee "$companion_6_test_output"
grep -q "OK (${companion_6_expected_count} tests)" "$companion_6_test_output"
! grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$companion_6_test_output"
companion_expected_total=$((companion_expected_total + companion_6_expected_count))

if [[ "$companion_expected_total" -ne 102 ]]; then
  echo "Companion chunk expected counts sum to ${companion_expected_total}, not the suite's 102 tests." >&2
  exit 1
fi
}

phase_flows() {
  discover_instrumentation_target

test_output="$output_dir/instrumented-tests.txt"
if (( api_level >= 37 )); then
  test_selector='com.pittech.PitTechUserFlowsTest#test01_homeNavigationAndPrimaryActionAreClear,com.pittech.PitTechUserFlowsTest#test02_createCookWithDishAndPreparationAndSaveLocally'
  expected_tests=("test01_homeNavigationAndPrimaryActionAreClear" "test02_createCookWithDishAndPreparationAndSaveLocally")
else
  test_selector='com.pittech.PitTechUserFlowsTest'
  expected_tests=(
    "test00_reminderCheckInBecomesCookTimelineNoteAndRestores"
    "test01_homeNavigationAndPrimaryActionAreClear"
    "test02_createCookWithDishAndPreparationAndSaveLocally"
    "test03_timelineTemperatureResultsAndInsightsWork"
    "test04_portableArchiveAndWorkbookRoundTrip"
    "test05_crashReportIsVisibleAndCopyable"
    "test05b_crashAttachOpensFeedbackOnceAndMoreStaysUsable"
    "test06_cameraPhotoUriAcceptsCameraOutput"
    "test07_photoLogIsOneEntryAndMissingAttachmentsBlockRestore"
    "test04b_preparationDurationStaysInOneOptionalNote"
    "test08_zipShareIntentUsesReadOnlyContentUri"
    "test08b_leavingAChangedSetupKeepsADraftAndResumeRestoresIt"
    "test08c_servePlanIsBadgedNotStarted"
    "test08d_startCookFieldsFollowTheCanonicalOrder"
    "test09_finishVerdictResultsHomeAndUndoFinish"
    "test08e_systemBackPopsCookDetailAndTabRootInsteadOfExiting"
    "test08f_brandStripFabAndRecipeViews"
  )
fi
echo "Running $instrumentation_target tests for API $api_level without uninstalling the app afterward."
timeout 25m adb shell am instrument -w -r \
  -e class "$test_selector" \
  "$instrumentation_target" | tee "$test_output"
passed_test_count="$(grep -c '^INSTRUMENTATION_STATUS_CODE: 0' "$test_output" || true)"
if [[ "$passed_test_count" -ne "${#expected_tests[@]}" ]] ||
   ! grep -q "OK (${#expected_tests[@]} tests)" "$test_output" ||
   grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$test_output"; then
  echo "PitTech instrumentation did not report success for every UI test." >&2
  exit 1
fi
for expected_test in "${expected_tests[@]}"; do
  if ! grep -q "INSTRUMENTATION_STATUS: test=${expected_test}" "$test_output"; then
    echo "Expected UI test did not run: $expected_test" >&2
    exit 1
  fi
done
echo "All ${#expected_tests[@]} expected PitTech UI tests passed."

}

phase_controller() {
  if (( api_level == 36 )); then
    discover_instrumentation_target
  fi

if (( api_level == 36 )); then
  controller_test_selector='com.pittech.ui.ControllerDiagnosticsScreenTest,com.pittech.devices.MongooseRpcInterrogationPlannerTest,com.pittech.devices.MongooseRpcResponseParserTest,com.pittech.devices.ControllerStableFingerprintTest,com.pittech.devices.ControllerDiagnosticSanitizerTest,com.pittech.devices.PitBossCloudProtocolTest'
  controller_test_output="$output_dir/controller-diagnostics-tests.txt"
  controller_expected_count=22
  echo "Running controller interrogation UI, protocol, fingerprint, and sanitization tests."
  timeout 12m adb shell am instrument -w -r \
    -e class "$controller_test_selector" \
    "$instrumentation_target" | tee "$controller_test_output"
  controller_passed_count="$(grep -c '^INSTRUMENTATION_STATUS_CODE: 0' "$controller_test_output" || true)"
  if [[ "$controller_passed_count" -ne "$controller_expected_count" ]] ||
     ! grep -q "OK (${controller_expected_count} tests)" "$controller_test_output" ||
     grep -q '^INSTRUMENTATION_STATUS_CODE: -2' "$controller_test_output"; then
    echo "Controller interrogation instrumentation tests did not all pass." >&2
    exit 1
  fi
  echo "All ${controller_expected_count} controller interrogation instrumentation tests passed."
fi
}

phase_verify() {
pull_app_screenshot telemetry-connections
pull_app_screenshot telemetry-ha-onboarding
pull_app_screenshot home-empty
pull_app_screenshot cook-saved
pull_app_screenshot settings-dark
pull_app_screenshot guidance-plan
pull_app_screenshot prep-checklist
pull_app_screenshot ux-choose-probe
pull_app_screenshot food-first-live
pull_app_screenshot food-first-timeline
pull_app_screenshot food-first-note
if (( api_level == 36 )); then
  pull_app_screenshot recipe-composed-live
  pull_app_screenshot meal-finished-recipe-choice
  pull_app_screenshot finish-verdict-step
  pull_app_screenshot cook-results-timeline
  pull_app_screenshot cook-pack-selective-preview
  pull_app_screenshot cook-pack-saved-recipe
  pull_app_screenshot cook-pack-recorded-history-preview
  pull_app_screenshot show-guide-live
  pull_app_screenshot show-guide-timeline
  pull_app_screenshot show-guide-charts
  pull_app_screenshot share-card-preview
  pull_app_screenshot account-signed-in
  pull_app_screenshot account-signed-out
  pull_app_screenshot account-sections-signed-out
  pull_app_screenshot account-sections-turn-on-sync
  pull_app_screenshot start-cook-review-recipes
  pull_app_screenshot start-cook-review-use-version
  pull_app_screenshot setup-leave-dialog
  pull_app_screenshot meals-setup-draft
  pull_app_screenshot serve-plan-not-started
  pull_app_screenshot account-deletion-review
  pull_app_screenshot account-deletion-complete
  pull_app_screenshot sync-conflict-review
  pull_app_screenshot community-report-saved
  pull_app_screenshot community-report-status
  pull_app_screenshot community-publisher-blocked
  pull_app_screenshot public-detail
  pull_app_screenshot public-selective-preview
  pull_app_screenshot public-saved
  pull_app_screenshot public-cook-review
  pull_app_screenshot public-cook
  pull_app_screenshot publication-preview
  pull_app_screenshot publication-complete
  pull_app_screenshot publication-cookbook
  pull_app_screenshot publication-owner-edit-preview
  pull_app_screenshot publication-owner-draft-before-publish
  pull_app_screenshot publication-owner-update-preview
  pull_app_screenshot source-change-review
  pull_app_screenshot pro-paywall
fi

if (( api_level >= 37 )); then
  echo "Android 17 launch and cook-save smoke checks passed."
  return 0
fi

pull_app_screenshot cook-log-entry
pull_app_screenshot cook-live-actions
pull_app_screenshot cook-live-dashboard-top
pull_app_screenshot cook-live-dashboard
pull_app_screenshot reminder-check-in

check_saved_diagnostic_report() {
  local checkpoint="$1"
  local report_contents
  if ! report_contents="$(timeout 20 adb exec-out run-as com.pittech.debug cat files/pittech-last-crash.properties 2>/dev/null)"; then
    echo "The saved diagnostic report could not be read $checkpoint." >&2
    return 1
  fi
  if ! grep -Fq "Synthetic diagnostic for UI test" <<< "$report_contents"; then
    echo "The synthetic diagnostic report contents were missing $checkpoint." >&2
    return 1
  fi
  echo "The synthetic diagnostic report is present $checkpoint."
}

check_saved_diagnostic_report "after instrumentation"
echo "Restarting PitTech to verify its saved crash report survives a process restart."
adb shell am force-stop com.pittech.debug
# PL-20 (#172): crash recovery's Continue now returns to the cook that
# was open when the crash hit (recorded in the diagnostics prefs by the
# view model). This phase covers the no-cook-open landing — recovery
# completes onto Meals home, where the saved cook's card is visible;
# the resume-to-the-open-cook landing is covered by WelcomeFlowTest's
# crash tests. Clear the diagnostics prefs (which also drops the
# open-cook record) while the app is stopped so the landing here is
# deterministic; the saved report itself lives in its own file and is
# unaffected.
timeout 20 adb shell run-as com.pittech.debug rm -f shared_prefs/pittech-diagnostics.xml || true
check_saved_diagnostic_report "after force-stop"
timeout 60 adb shell am start -W -n com.pittech.debug/com.pittech.MainActivity
check_saved_diagnostic_report "after relaunch"

window_dump="$output_dir/restarted-window.xml"
deadline=$((SECONDS + 30))
until (( SECONDS >= deadline )); do
  timeout 20 adb shell uiautomator dump /sdcard/pittech-window.xml >/dev/null 2>&1 || true
  timeout 20 adb exec-out cat /sdcard/pittech-window.xml > "$window_dump" 2>/dev/null || true
  if grep -q "Synthetic diagnostic for UI test" "$window_dump"; then
    break
  fi
  sleep 2
done

read -r tap_x tap_y <<< "$(python3 - "$window_dump" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
visible_text = " ".join(
    node.attrib.get("text", "") + " " + node.attrib.get("content-desc", "")
    for node in root.iter()
)
if "PitTech stopped unexpectedly" not in visible_text:
    print("Visible UI after relaunch: " + visible_text, file=sys.stderr)
    raise SystemExit("Crash recovery screen was not shown after force-stop and relaunch.")
if "Synthetic diagnostic for UI test" not in visible_text:
    raise SystemExit("Saved crash summary was not visible after relaunch.")
if re.search(r"PT-[0-9A-F]{8}", visible_text) is None:
    raise SystemExit("Saved crash reference code was not visible after relaunch.")
button = next(
    (node for node in root.iter() if node.attrib.get("text") == "Continue to PitTech"),
    None,
)
if button is None:
    raise SystemExit("Continue button was not found on the crash recovery screen.")
bounds = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", button.attrib.get("bounds", ""))
if bounds is None:
    raise SystemExit("Continue button bounds were missing from the accessibility tree.")
left, top, right, bottom = map(int, bounds.groups())
print((left + right) // 2, (top + bottom) // 2)
PY
)"
timeout 20 adb shell input tap "$tap_x" "$tap_y"

deadline=$((SECONDS + 30))
until (( SECONDS >= deadline )); do
  timeout 20 adb shell uiautomator dump /sdcard/pittech-window.xml >/dev/null 2>&1 || true
  timeout 20 adb exec-out cat /sdcard/pittech-window.xml > "$window_dump" 2>/dev/null || true
  if grep -q "Photo backup sample" "$window_dump" && grep -q "Whole packer" "$window_dump"; then
    break
  fi
  sleep 2
done

python3 - "$window_dump" <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
visible_text = " ".join(
    node.attrib.get("text", "") + " " + node.attrib.get("content-desc", "")
    for node in root.iter()
)
expected = ("Photo backup sample", "Whole packer")
missing = [value for value in expected if value not in visible_text]
if missing:
    raise SystemExit("Cook data was not visible after crash-report recovery: " + ", ".join(missing))
print("Crash report survived force-stop and relaunch; the saved cook is visible after continuing.")
PY

sleep 3
timeout 20 adb exec-out screencap -p > "$output_dir/restarted-home.png"
assert_png_file "restarted-home" "$output_dir/restarted-home.png"
}

case "$phase" in
  all)
    run_boot_phase
    phase_upgrade
    phase_suites
    phase_restart
    phase_companion
    phase_flows
    phase_controller
    phase_verify
    ;;
  boot) run_boot_phase ;;
  upgrade) require_running_emulator; phase_upgrade ;;
  suites) require_running_emulator; phase_suites ;;
  restart) require_running_emulator; phase_restart ;;
  companion) require_running_emulator; phase_companion ;;
  flows) require_running_emulator; phase_flows ;;
  controller) require_running_emulator; phase_controller ;;
  verify) require_running_emulator; phase_verify ;;
esac
