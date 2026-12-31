#!/bin/bash
# Build a normal debug app and leave it open for manual testing.
set -euo pipefail
cd "$(dirname "$0")/.."
family=${1:-iPhone}
case "$family" in iPhone|iPad) ;; *) echo "Use iPhone or iPad"; exit 2 ;; esac
device=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
options = []
for runtime, items in devices.items():
    if ".iOS-" not in runtime: continue
    version = tuple(map(int,runtime.split(".iOS-")[1].split("-")))
    if version[0] < 17: continue
    for device in items:
        if device["name"].startswith(sys.argv[1]) and device["isAvailable"]:
            options.append((device["state"] == "Booted",version,device["udid"]))
if not options: sys.exit("Install a matching iOS 17 or newer simulator in Xcode.")
print(max(options)[2])' "$family")
xcodebuild -project Sceneo.xcodeproj -scheme Sceneo -configuration Debug \
    -derivedDataPath .build/manual -destination "platform=iOS Simulator,id=$device" \
    CODE_SIGNING_ALLOWED=NO build
app=.build/manual/Build/Products/Debug-iphonesimulator/Sceneo.app
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
xcrun simctl bootstatus "$device" -b
open -a Simulator --args -CurrentDeviceUDID "$device"
xcrun simctl install "$device" "$app"
xcrun simctl launch --terminate-running-process "$device" "$bundle"
echo "Sceneo is running on $family. Choose Network in Home or Library."
