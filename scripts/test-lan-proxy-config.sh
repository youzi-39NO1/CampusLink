#!/bin/bash
set -euo pipefail

if [ "$#" -ne 0 ]; then
    echo "用法：bash scripts/test-lan-proxy-config.sh（离线配置回归，不启动应用或核心，不修改网络）" >&2
    exit 2
fi

TASK_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TASK_TEST_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/campuslink-lan-config.XXXXXX")"
trap 'rm -rf -- "${TASK_TEST_DIRECTORY}"' EXIT

swiftc -parse-as-library \
    "${TASK_ROOT}/Sources/CampusNetwork/"*.swift \
    "${TASK_ROOT}/Tests/LANProxyConfigurationRegression.swift" \
    -o "${TASK_TEST_DIRECTORY}/lan-proxy-config-regression"
"${TASK_TEST_DIRECTORY}/lan-proxy-config-regression"
