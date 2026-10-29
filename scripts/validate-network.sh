#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${0}")/.." && pwd)"
if [ "${#}" -ne 0 ]; then
    echo "用法：bash scripts/validate-network.sh（只读，不创建网卡或请求管理员权限）" >&2
    exit 2
fi
SCRATCH_DIR="$(mktemp -d /private/tmp/campuslink-network-check.XXXXXX)"
trap 'rm -rf -- "${SCRATCH_DIR}"' EXIT
mkdir -p "${SCRATCH_DIR}/Sources/CampusNetwork" "${SCRATCH_DIR}/Sources/NetworkValidation"
cp "${PROJECT_DIR}/Sources/CampusNetwork/"*.swift "${SCRATCH_DIR}/Sources/CampusNetwork/"
cp "${PROJECT_DIR}/Tests/Standalone/main.swift" "${SCRATCH_DIR}/Sources/NetworkValidation/main.swift"
cat > "${SCRATCH_DIR}/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "NetworkValidation", platforms: [.macOS(.v13)],
    targets: [.target(name: "CampusNetwork"),
              .executableTarget(name: "NetworkValidation", dependencies: ["CampusNetwork"])])
SWIFT
swift run --package-path "${SCRATCH_DIR}" NetworkValidation
