#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=".build/ios/Build/Products/Debug-iphonesimulator/Sceneo.app"
test -d "$app"
bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app/Info.plist")
if command -v ffmpeg >/dev/null; then
  ffmpeg -loglevel error -y -i TestMedia/playback.mp4 -map 0:v:0 -map 0:a:0 -c copy "$app/compatibility.mkv"
  echo "VLC check uses Matroska"
fi
cp TestMedia/contrast.mp4 TestMedia/playback.mp4 TestMedia/english.srt TestMedia/spanish.vtt "$app/"
families=(iPhone iPad)
if [[ $# -gt 0 ]]; then families=("$@"); fi
for family in "${families[@]}"; do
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
  if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    source Scripts/network-ci.sh
    export SIMCTL_CHILD_SCENEO_UI_CHECK=1
  fi
  xcrun simctl install "$device" "$app"
  result=$(xcrun simctl launch --terminate-running-process "$device" "$bundle" --sceneo-smoke)
  echo "$result"
  pid=${result##* }
  sleep 6
  data=$(xcrun simctl get_app_container "$device" "$bundle" data)
  report="$data/Documents/sceneo-result.txt"
  for ((i=0;i<240;i++)); do
    kill -0 "$pid"
    if [[ -f "$report" && "$report" -nt "$app/contrast.mp4" ]]; then break; fi
    sleep 1
  done
  kill -0 "$pid"
  [[ -f "$report" && "$report" -nt "$app/contrast.mp4" ]] || { echo "No fresh simulator report"; exit 1; }
  echo "$family media check: $(cat "$report")"
  if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    grep -Fxq 'PASS HTTP HTTPS WebDAV SMB' "$report"
    mkdir -p .build/screens
    if [[ "$family" == iPhone ]]; then cp "$data/Documents/Index.gif" .build/screens/Index.gif; fi
    for screen in Welcome Home Details Cloud; do
      cp "$data/Documents/$screen.png" ".build/screens/$family-$screen.png"
    done
  else
    grep -Fxq 'LOCAL ONLY' "$report"
  fi
  xcrun simctl terminate "$device" "$bundle"
  xcrun simctl shutdown "$device"
done
