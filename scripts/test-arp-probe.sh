#!/bin/bash
set -euo pipefail

if [ "$#" -ne 0 ]; then
    echo "用法：bash scripts/test-arp-probe.sh（离线时序回归，不发送 ARP，不修改网络）" >&2
    exit 2
fi

TASK_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TASK_TEST_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/campuslink-arp-probe.XXXXXX")"
trap 'rm -rf -- "${TASK_TEST_DIRECTORY}"' EXIT

swiftc -parse-as-library \
    "${TASK_ROOT}/Sources/CampusWorker/ARPProbeLoop.swift" \
    "${TASK_ROOT}/Tests/ARPProbeLoopRegression.swift" \
    -o "${TASK_TEST_DIRECTORY}/arp-probe-regression"
"${TASK_TEST_DIRECTORY}/arp-probe-regression"
