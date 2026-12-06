#!/bin/zsh
set -euo pipefail
project_dir=${0:A:h:h}
cd "$project_dir"

direction=${1:-}
target=${2:-}
duration=${3:-900}
wait_for_start=${4:-}
if [[ "$direction" != charge && "$direction" != discharge && "$direction" != recovery ]] ||
   [[ "$target" != <20-100> || "$duration" != <25-3600> ]] ||
   [[ -n "$wait_for_start" && "$wait_for_start" != --wait-for-start ]]; then
    print -u2 'Usage: zsh BuildSupport/test_limit_hardware.sh charge|discharge|recovery TARGET [25–3600 seconds] [--wait-for-start]'
    exit 64
fi

probe_directory=$(mktemp -d "${TMPDIR:-/tmp}/aidente-limit-check.XXXXXXXX")
probe="$probe_directory/read-hold"
trap 'if [[ -e "$probe" ]]; then unlink "$probe"; fi; rmdir "$probe_directory"' EXIT
swiftc -I Build/Modules -I Vendor/SMCKit/Sources/SMC/include \
    -L Build -lsmc_power -lSMCKit -lAidenteShared -lDefaults Build/Objects/smc.o \
    BuildSupport/diagnostics/ReadHoldTelemetry.swift -o "$probe"

python3 -u - "$direction" "$target" "$duration" "$wait_for_start" "$probe" <<'PY'
import json
import subprocess
import sys
import time

direction, target, duration = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
flow_sign = 1 if direction == 'charge' else -1
wait_for_start = sys.argv[4] == '--wait-for-start'
probe = sys.argv[5]
deadline = time.monotonic() + duration
stable_since = None
flow_seen = False
baseline_raw = None
recovery_baseline = None
recovery_flow_seen = False

while True:
    evidence = json.loads(subprocess.check_output([probe], timeout=12))
    print(json.dumps(evidence, sort_keys=True))
    now = time.monotonic()
    percent = evidence['displayPercent']
    amps = evidence['batteryA']
    raw = evidence.get('rawCurrentMAh')
    if baseline_raw is None:
        if (target - percent) * flow_sign <= 0:
            if not wait_for_start:
                sys.exit('NOT RUN: initial displayed battery level is on the wrong side of the target')
            if now >= deadline:
                sys.exit('NOT RUN: never observed an eligible starting level')
            time.sleep(min(4, deadline - now))
            continue
        if raw is None:
            sys.exit('NOT RUN: initial raw battery capacity is unavailable')
        baseline_raw = raw
    if (target - percent) * flow_sign < 0:
        if direction != 'recovery':
            sys.exit('NOT PASSED: displayed battery level crossed the target')
        if not flow_seen:
            sys.exit('NOT PASSED: crossed below the target before measured active discharge')
        if raw is None:
            sys.exit('NOT PASSED: raw capacity is unavailable during recovery')
        if recovery_baseline is None or (not recovery_flow_seen and raw < recovery_baseline):
            recovery_baseline = raw
        if amps > 0.08:
            recovery_flow_seen = True
    if flow_sign < 0 and not evidence['externalConnected']:
        sys.exit('NOT PASSED: adapter disconnected during active discharge observation')
    if (target - percent) * flow_sign > 0 and evidence['externalConnected'] and amps * flow_sign > 0.08:
        flow_seen = True

    at_target_and_holding = (
        percent == target and evidence['externalConnected'] and abs(amps) <= 0.08
        and evidence.get('systemReportsCharging') is False
        and evidence.get('nativeLimit') == target
        and evidence.get('nativeLimitEnabled') is True
        and set(evidence.get('activeNativeLimits', [])) == {target}
        and raw is not None and (raw - baseline_raw) * flow_sign > 0
    )
    if direction == 'recovery':
        if recovery_baseline is not None and percent > target:
            sys.exit('NOT PASSED: correction charged above the target')
        at_target_and_holding = (
            at_target_and_holding and recovery_flow_seen
            and recovery_baseline is not None and raw > recovery_baseline
        )

    if at_target_and_holding and flow_seen:
        if stable_since is None:
            stable_since = now
        if now - stable_since >= 20:
            print(f'PASS: {direction} reached {target}% and held for at least 20 seconds')
            sys.exit(0)
    else:
        stable_since = None
    if now >= deadline:
        sys.exit('NOT PASSED: physical flow and stable target hold were not both observed before timeout')
    time.sleep(min(4, deadline - now))
PY
