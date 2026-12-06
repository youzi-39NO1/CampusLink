#!/bin/bash
set -euo pipefail

if [ "$#" -ne 0 ]; then
    echo "用法：bash scripts/test-private-runtime-directory.sh（优化构建的离线目录回归，不启动 App、不修改网络）" >&2
    exit 2
fi

TASK_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TASK_TEST_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/campuslink-private-directory-tests.XXXXXX")"
trap 'rm -rf -- "${TASK_TEST_DIRECTORY}"' EXIT

swiftc -O -emit-library -emit-module -module-name CampusNetwork \
    "${TASK_ROOT}/Sources/CampusNetwork/"*.swift \
    -emit-module-path "${TASK_TEST_DIRECTORY}/CampusNetwork.swiftmodule" \
    -o "${TASK_TEST_DIRECTORY}/libCampusNetwork.dylib"
swiftc -O -parse-as-library \
    -I "${TASK_TEST_DIRECTORY}" -L "${TASK_TEST_DIRECTORY}" -lCampusNetwork \
    -Xlinker -rpath -Xlinker "${TASK_TEST_DIRECTORY}" \
    "${TASK_ROOT}/Sources/CampusWorker/PrivateRuntimeDirectory.swift" \
    "${TASK_ROOT}/Tests/PrivateRuntimeDirectoryRegression.swift" \
    -o "${TASK_TEST_DIRECTORY}/private-runtime-directory-regression"
"${TASK_TEST_DIRECTORY}/private-runtime-directory-regression"
