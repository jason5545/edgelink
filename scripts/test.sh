#!/bin/sh
set -eu

if [ "$#" -eq 0 ]; then
    mode=default
elif [ "$#" -eq 1 ] && [ "$1" = mi ]; then
    mode=mi
else
    echo "用法：$0 [mi]" >&2
    exit 2
fi

cd "$(dirname "$0")/.."
if [ "$mode" = mi ]; then
    (cd android && ./gradlew test -Pmi)
else
    (cd android && ./gradlew test)
fi

cd mac
xcodegen generate
run_mac_suite() {
    xcodebuild -project EdgeLink.xcodeproj -scheme "$1" -configuration Debug \
        -derivedDataPath /private/tmp/edgelink-test-dd test \
        -parallel-testing-enabled YES -maximum-parallel-testing-workers 4 \
        EDGELINK_TESTS="$mode"
}

run_mac_suite EdgeLinkKit
if [ "$mode" = mi ]; then
    run_mac_suite LyraServer
fi
run_mac_suite EdgeLinkMacTests
