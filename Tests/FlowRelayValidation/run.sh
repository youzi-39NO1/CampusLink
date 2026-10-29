#!/bin/bash
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$TASK_ROOT"
swift build --product CampusFlowProvider >/dev/null
TASK_BUILD_DIRECTORY="$(swift build --show-bin-path)"
TASK_TEST_DIRECTORY="$(mktemp -d /private/tmp/campuslink-relay-validation.XXXXXX)"
trap 'rm -rf "$TASK_TEST_DIRECTORY"' EXIT
swiftc -target "$(uname -m)-apple-macos13.0" \
    -I "$TASK_BUILD_DIRECTORY/Modules" \
    Sources/CampusFlowProvider/FlowPolicy.swift \
    Sources/CampusFlowProvider/TCPRelay.swift \
    Tests/FlowRelayValidation/main.swift \
    "$TASK_BUILD_DIRECTORY/CampusNetwork.build/"*.swift.o \
    -o "$TASK_TEST_DIRECTORY/relay-validation"
"$TASK_TEST_DIRECTORY/relay-validation"
