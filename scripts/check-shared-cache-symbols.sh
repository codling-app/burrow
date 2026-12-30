#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Looks up, in a device's dyld shared cache, the symbols that the
# jailbreaks' own hooks find through the system's Substrate: the list that
# substrate-tests checks on a device (tests/substrate_tests.c), most of them
# symbols the shared cache keeps aside, and the newer names iOS gave some of
# them. It tells, from the firmware alone,
# whether a new iOS still has them before a jailbreak for it exists. Needs
# ipsw (github.com/blacktop/ipsw).
#
#   scripts/check-shared-cache-symbols.sh <dyld_shared_cache_arm64e>
#
# Fails when a symbol marked "required" is missing: RootHide's launchd
# asserts that IOSurface's two are found.
set -u

if [ $# -ne 1 ]; then
    echo "usage: $0 <dyld_shared_cache>" >&2
    exit 2
fi
cache=$1

missing_required=0
found=0
total=0
while IFS='|' read -r image symbol need; do
    case $image in '' | '#'*) continue ;; esac
    total=$((total + 1))
    name=${image##*/}
    # "--" keeps a method's name, which starts with "-", from being read as
    # an option.
    if output=$(ipsw dyld symaddr "$cache" --image "$image" -- "$symbol" 2>&1) &&
        address=$(printf '%s\n' "$output" | grep -o '0x[0-9a-fA-F]\{6,\}' | head -n 1) && [ -n "$address" ]; then
        found=$((found + 1))
        printf 'found      %s  %s  (%s)\n' "$address" "$symbol" "$name"
    else
        printf 'not found  %s  (%s)\n' "$symbol" "$name"
        reason=$(printf '%s\n' "$output" | grep -v '^[[:space:]]*$' | tail -n 1)
        [ -z "$reason" ] || printf '           %s\n' "$reason"
        if [ "$need" = required ]; then
            missing_required=$((missing_required + 1))
        fi
    fi
done <<'EOF'
/System/Library/Frameworks/IOSurface.framework/IOSurface|__iosService|required
/System/Library/Frameworks/IOSurface.framework/IOSurface|__iosConnect|required
/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation|__CFPrefsGetPathForTriplet|
/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation|__CFCopyHomeDirURLForUser|
/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation|-[CFPrefsDaemon handleMessage:fromPeer:replyHandler:]|
# iOS 27's name for the method above, which gained an argument.
/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation|-[CFPrefsDaemon handleMessage:originalMessage:fromPeer:replyHandler:]|
/System/Library/Frameworks/CoreServices.framework/CoreServices|__LSGetInboxURLForBundleIdentifier|
/System/Library/Frameworks/CoreServices.framework/CoreServices|__LSServer_RebuildApplicationDatabases|
/System/Library/Frameworks/CoreServices.framework/CoreServices|__LSSchemaCacheRead|
/System/Library/Frameworks/CoreServices.framework/CoreServices|__LSSchemaCacheWrite|
/System/Library/Frameworks/CoreServices.framework/CoreServices|__UTEnumerateTypesForTag|
/System/Library/Frameworks/CoreServices.framework/CoreServices|__UTEnumerateTypesForIdentifier|
/System/Library/Frameworks/CoreServices.framework/CoreServices|__UTTypeSearchConformingTypesWithBlock|
/System/Library/Frameworks/CoreServices.framework/CoreServices|__UTTypeSearchConformsToTypesWithBlock|
/System/Library/PrivateFrameworks/RunningBoard.framework/RunningBoard|-[RBProcess _allowedLockedFilePaths]|
/System/Library/PrivateFrameworks/RunningBoard.framework/RunningBoard|-[RBProcess _lock_allowedLockedFilePaths]|
/System/Library/PrivateFrameworks/MobileKeyBag.framework/MobileKeyBag|_MKBGetDeviceLockState|
/System/Library/Frameworks/Security.framework/Security|_SecAccessControlGetProtection|
EOF

echo "$found of $total found"
if [ "$missing_required" -gt 0 ]; then
    echo "$missing_required required symbol(s) missing" >&2
    exit 1
fi
