#!/bin/bash
set -euo pipefail
# Select an available iPhone from the newest installed iOS simulator runtime.
simulator=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
runtimes = json.load(sys.stdin)["devices"]
for runtime in sorted(runtimes, key=lambda key: [int(x) for x in re.findall(r"[0-9]+", key)], reverse=True):
    if ".iOS-" not in runtime:
        continue
    for device in runtimes[runtime]:
        if device["name"].startswith("iPhone") and device.get("isAvailable"):
            print(device["udid"])
            sys.exit(0)
sys.exit("No available iPhone simulator")')
xcodebuild -project SimDeck.xcodeproj -scheme SimDeck -configuration Debug \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath build/TestDerivedData \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO test
