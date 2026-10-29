#!/bin/bash
set -euo pipefail

if [ "$#" -ne 0 ]; then
    echo "用法：bash scripts/test-lan-proxy-readiness.sh（离线就绪归属回归，不启动核心或读取网络）" >&2
    exit 2
fi

TASK_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TASK_TEST_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/campuslink-lan-readiness.XXXXXX")"
trap 'rm -rf -- "${TASK_TEST_DIRECTORY}"' EXIT

# Only temporary test support and the harness are compiled; no application or
# privileged worker executable is built or run.
swiftc -parse-as-library -emit-library -emit-module -module-name CampusNetwork \
    "${TASK_ROOT}"/Sources/CampusNetwork/*.swift \
    -emit-module-path "${TASK_TEST_DIRECTORY}/CampusNetwork.swiftmodule" \
    -o "${TASK_TEST_DIRECTORY}/libCampusNetwork.dylib"
swiftc -parse-as-library -I "${TASK_TEST_DIRECTORY}" -L "${TASK_TEST_DIRECTORY}" \
    -lCampusNetwork -Xlinker -rpath -Xlinker "${TASK_TEST_DIRECTORY}" \
    "${TASK_ROOT}/Sources/CampusWorker/LANProxyReadiness.swift" \
    "${TASK_ROOT}/Tests/LANProxyReadinessRegression.swift" \
    -o "${TASK_TEST_DIRECTORY}/lan-readiness-regression"
"${TASK_TEST_DIRECTORY}/lan-readiness-regression"
