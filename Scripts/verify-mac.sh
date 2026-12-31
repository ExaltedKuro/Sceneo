#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
xcodebuild -version
mkdir -p .build
clang -std=c11 -Wall -Wextra -Werror -O2 -I Signal/include Signal/SceneoSignal.c SignalTests/score.c -o .build/check-signal
.build/check-signal
swift test
xcodebuild -project Sceneo.xcodeproj -scheme Sceneo -configuration Debug -derivedDataPath .build/ios \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO SWIFT_ACTIVE_COMPILATION_CONDITIONS=SCENEO_SMOKE build
test -f .build/ios/Build/Products/Debug-iphonesimulator/Sceneo.app/Frameworks/AMSMB2.framework/AMSMB2
