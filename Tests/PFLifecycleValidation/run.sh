#!/bin/bash
set -euo pipefail

TASK_ROOT="$(cd -- "$(dirname -- "${0}")/../.." && pwd)"
if [ "${#}" -ne 0 ]; then
    echo "用法：bash Tests/PFLifecycleValidation/run.sh（离线模拟，不运行 pfctl 或申请管理员权限）" >&2
    exit 2
fi
TASK_TEST_DIRECTORY="$(mktemp -d /private/tmp/campuslink-pf-lifecycle-check.XXXXXX)"
trap 'rm -rf -- "${TASK_TEST_DIRECTORY}"' EXIT
mkdir -p "${TASK_TEST_DIRECTORY}/Sources/CampusNetwork" "${TASK_TEST_DIRECTORY}/Sources/PFLifecycleValidation"
cp "${TASK_ROOT}/Sources/CampusNetwork/"*.swift "${TASK_TEST_DIRECTORY}/Sources/CampusNetwork/"
cp "${TASK_ROOT}/Sources/CampusWorker/PFTestLifecycle.swift" "${TASK_TEST_DIRECTORY}/Sources/PFLifecycleValidation/"
cp "${TASK_ROOT}/Sources/CampusWorker/PrivateRuntimeDirectory.swift" "${TASK_TEST_DIRECTORY}/Sources/PFLifecycleValidation/"
cp "${TASK_ROOT}/Tests/PFLifecycleValidation/main.swift" "${TASK_TEST_DIRECTORY}/Sources/PFLifecycleValidation/main.swift"
cat > "${TASK_TEST_DIRECTORY}/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "PFLifecycleValidation", platforms: [.macOS(.v13)],
    targets: [.target(name: "CampusNetwork"),
              .executableTarget(name: "PFLifecycleValidation", dependencies: ["CampusNetwork"])])
SWIFT
swift run --configuration release --package-path "${TASK_TEST_DIRECTORY}" PFLifecycleValidation
