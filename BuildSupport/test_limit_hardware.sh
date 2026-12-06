#!/bin/zsh
set -euo pipefail
project_dir=${0:A:h:h}
cd "$project_dir"

direction=${1:-}
target=${2:-}
duration=${3:-900}
if [[ "$direction" != charge && "$direction" != discharge ]] ||
   [[ "$target" != <20-100> || "$duration" != <25-3600> ]]; then
    print -u2 'Usage: zsh BuildSupport/test_limit_hardware.sh charge|discharge TARGET [25–3600 seconds]'
    exit 64
fi

swiftc -I Build/Modules -I Vendor/SMCKit/Sources/SMC/include \
    -L Build -lsmc_power -lSMCKit -lAidenteShared -lDefaults Build/Objects/smc.o \
    BuildSupport/diagnostics/ReadHoldTelemetry.swift -o Build/ReadHoldTelemetry

python3 -u - "$direction" "$target" "$duration" <<'PY'
import json
import subprocess
import sys
import time

direction, target, duration = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
flow_sign = 1 if direction == 'charge' else -1
deadline = time.monotonic() + duration
stable_since = None
flow_seen = False
baseline_raw = None

while True:
    evidence = json.loads(subprocess.check_output(['Build/ReadHoldTelemetry'], timeout=12))
    print(json.dumps(evidence, sort_keys=True))
    now = time.monotonic()
    percent = evidence['displayPercent']
    amps = evidence['batteryA']
    raw = evidence.get('rawCurrentMAh')
    if baseline_raw is None:
        if (target - percent) * flow_sign <= 0:
            sys.exit('NOT RUN: initial displayed battery level is on the wrong side of the target')
        if raw is None:
            sys.exit('NOT RUN: initial raw battery capacity is unavailable')
        baseline_raw = raw
    if (target - percent) * flow_sign < 0:
        sys.exit('NOT PASSED: displayed battery level crossed the target')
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
