#!/bin/bash
set -euo pipefail

if [ "$#" -ne 0 ]; then
    echo "用法：bash scripts/test-tun-cleanup.sh（优化后的离线文件清理回归，不运行应用或网络命令）" >&2
    exit 2
fi

TASK_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TASK_TEST_DIRECTORY="$(mktemp -d /private/tmp/campuslink-tun-cleanup-test.XXXXXX)"
trap 'rm -rf -- "${TASK_TEST_DIRECTORY}"' EXIT

swiftc -O -emit-module -emit-library -module-name CampusNetwork \
    "${TASK_ROOT}/Sources/CampusNetwork/"*.swift \
    -o "${TASK_TEST_DIRECTORY}/libCampusNetwork.dylib"
swiftc -O -parse-as-library -I "${TASK_TEST_DIRECTORY}" -L "${TASK_TEST_DIRECTORY}" -lCampusNetwork \
    -Xlinker -rpath -Xlinker "${TASK_TEST_DIRECTORY}" \
    "${TASK_ROOT}/Sources/CampusWorker/PrivateRuntimeDirectory.swift" \
    "${TASK_ROOT}/Sources/CampusWorker/LANProxyReadiness.swift" \
    "${TASK_ROOT}/Sources/CampusWorker/TUNRouteOwnership.swift" \
    "${TASK_ROOT}/Sources/CampusWorker/TUNLifecycle.swift" \
    "${TASK_ROOT}/Tests/TUNCleanupRegression.swift" \
    -o "${TASK_TEST_DIRECTORY}/tun-cleanup-regression"
"${TASK_TEST_DIRECTORY}/tun-cleanup-regression"

# Type-check the integrated production Worker without creating an App bundle.
swiftc -typecheck -I "${TASK_TEST_DIRECTORY}" \
    "${TASK_ROOT}/Sources/CampusWorker/"*.swift
