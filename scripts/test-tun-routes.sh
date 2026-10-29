#!/bin/bash
set -euo pipefail

if [ "$#" -ne 0 ]; then
    echo "用法：bash scripts/test-tun-routes.sh（离线路由归属回归，不读取或修改系统路由）" >&2
    exit 2
fi

TASK_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TASK_TEST_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/campuslink-tun-routes.XXXXXX")"
trap 'rm -rf -- "${TASK_TEST_DIRECTORY}"' EXIT

swiftc -parse-as-library \
    "${TASK_ROOT}/Sources/CampusWorker/TUNRouteOwnership.swift" \
    "${TASK_ROOT}/Tests/TUNRouteOwnershipRegression.swift" \
    -o "${TASK_TEST_DIRECTORY}/tun-route-regression"
"${TASK_TEST_DIRECTORY}/tun-route-regression"
