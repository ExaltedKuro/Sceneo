#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=".build/ios/Build/Products/Debug-iphonesimulator/Sceneo.app"
test -d "$app"
bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app/Info.plist")
for family in iPhone iPad; do
  device=$(xcrun simctl list devices available -j | python3 -c '
import json,sys
devices=json.load(sys.stdin)["devices"]
for runtime in sorted(devices, reverse=True):
    if ".iOS-" not in runtime or int(runtime.split(".iOS-")[1].split("-")[0]) < 17: continue
    for device in devices[runtime]:
        if device["name"].startswith(sys.argv[1]) and device["isAvailable"]:
            print(device["udid"])
            sys.exit(0)
sys.exit("Missing simulator: " + sys.argv[1])' "$family")
  echo "Testing $family $device"
  xcrun simctl bootstatus "$device" -b
  result=$(xcrun simctl install "$device" "$app" && xcrun simctl launch --terminate-running-process "$device" "$bundle")
  echo "$result"
  pid=${result##* }
  sleep 6
  kill -0 "$pid"
  xcrun simctl terminate "$device" "$bundle"
  xcrun simctl shutdown "$device"
done
