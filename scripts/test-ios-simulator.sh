#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Runs Burrow's hooking tests in an iOS Simulator, on the newest iOS runtime
# that Xcode has: the hooking engine in every mode, code writing,
# Objective-C, relocation, and the Substrate and libhooker functions through
# the sample tweak, with MSFindSymbol on the runtime's shared cache. They
# run against that runtime's user space
# (dyld, libobjc, libSystem) before a jailbreak for it exists. The simulator
# runs arm64 processes on the Mac's kernel, so pointer authentication and the
# jailbreak's way of writing code are left to the device tests.
#
#   scripts/test-ios-simulator.sh <directory of the test programs> <hook test mode>...
#
# BURROW_SIMULATOR_MIN_IOS, such as 27.0, makes the run fail when the newest
# runtime is older. The script creates its own simulator and deletes it at
# the end.
set -eu

if [ $# -lt 2 ]; then
    echo "usage: $0 <directory> <mode>..." >&2
    exit 2
fi
dir=$(cd "$1" && pwd)
shift

# The newest iOS runtime and an iPhone it supports, as
# "<runtime id> <device type id> <iOS version> <device name>".
choice=$(xcrun simctl list runtimes --json | python3 -I -c '
import json, sys
runtimes = [r for r in json.load(sys.stdin)["runtimes"]
            if r.get("platform") == "iOS" and r.get("isAvailable")]
if not runtimes:
    sys.exit("no iOS Simulator runtime is installed")
def version(r):
    return tuple(int(p) for p in r["version"].split("."))
runtime = max(runtimes, key=version)
phones = [d for d in runtime.get("supportedDeviceTypes", []) if d.get("productFamily") == "iPhone"]
if not phones:
    sys.exit("the runtime %s supports no iPhone" % runtime["identifier"])
phone = phones[-1]
print(runtime["identifier"], phone["identifier"], runtime["version"], phone["name"])
')
runtime=$(echo "$choice" | cut -d" " -f1)
device_type=$(echo "$choice" | cut -d" " -f2)
version=$(echo "$choice" | cut -d" " -f3)
device_name=$(echo "$choice" | cut -d" " -f4-)
echo "iOS Simulator: iOS $version on $device_name"

if [ -n "${BURROW_SIMULATOR_MIN_IOS:-}" ]; then
    if ! python3 -I -c '
import sys
def v(s):
    return tuple(int(p) for p in s.split("."))
sys.exit(v(sys.argv[1]) < v(sys.argv[2]))' "$version" "$BURROW_SIMULATOR_MIN_IOS"; then
        echo "The newest iOS Simulator runtime is iOS $version; these tests need iOS $BURROW_SIMULATOR_MIN_IOS or later." >&2
        exit 1
    fi
fi

udid=$(xcrun simctl create "Burrow tests" "$device_type" "$runtime")
cleanup() {
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM
xcrun simctl bootstatus "$udid" -b >/dev/null

# simctl spawn returns the program's exit status; a program that fails must
# fail the run. hook-tests without a known mode exits with an error.
if xcrun simctl spawn "$udid" "$dir/hook-tests" no-such-mode >/dev/null 2>&1; then
    echo "xcrun simctl spawn did not report a failing program's exit status" >&2
    exit 1
fi

run() {
    echo "== $*"
    xcrun simctl spawn "$udid" "$@"
}

for mode in "$@"; do
    run "$dir/hook-tests" "$mode"
done
run "$dir/memory-tests"
run "$dir/objc-tests"
run "$dir/relocation-tests"
# The sample tweak's CydiaSubstrate.framework resolves to Burrow, as on a
# device; simctl passes SIMCTL_CHILD_ variables to the program.
export SIMCTL_CHILD_DYLD_FRAMEWORK_PATH="$dir/frameworks"
run "$dir/substrate-tests" "$dir/BurrowSampleTweak.dylib" "$dir/frameworks/CydiaSubstrate.framework/CydiaSubstrate"
unset SIMCTL_CHILD_DYLD_FRAMEWORK_PATH
echo "All tests passed in the iOS $version Simulator."
