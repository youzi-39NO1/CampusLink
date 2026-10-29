#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${0}")/.." && pwd)"
if [ "${#}" -ne 0 ]; then
    echo "用法：bash scripts/validate-pf.sh（只做模型测试和 pfctl -n 解析，不加载规则）" >&2
    exit 2
fi
SCRATCH_DIR="$(mktemp -d /private/tmp/campuslink-pf-check.XXXXXX)"
trap 'rm -rf -- "${SCRATCH_DIR}"' EXIT
mkdir -p "${SCRATCH_DIR}/Sources/CampusNetwork" "${SCRATCH_DIR}/Sources/PFValidation"
cp "${PROJECT_DIR}/Sources/CampusNetwork/"*.swift "${SCRATCH_DIR}/Sources/CampusNetwork/"
cp "${PROJECT_DIR}/Tests/PFValidation/main.swift" "${SCRATCH_DIR}/Sources/PFValidation/main.swift"
cat > "${SCRATCH_DIR}/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "PFValidation", platforms: [.macOS(.v13)],
    targets: [.target(name: "CampusNetwork"),
              .executableTarget(name: "PFValidation", dependencies: ["CampusNetwork"])])
SWIFT
swift build --package-path "${SCRATCH_DIR}" --product PFValidation
VALIDATOR="${SCRATCH_DIR}/.build/debug/PFValidation"
"${VALIDATOR}"
"${VALIDATOR}" --print-rules > "${SCRATCH_DIR}/experiment.pf"
# -n is mandatory: this invokes the real macOS parser without opening /dev/pf
# for a ruleset transaction. Never use sudo or omit -n in this validation script.
/sbin/pfctl -n -v -v -a 'com.apple/000.CampusLink.2e69a793-3a68-47a1-95e6-5ee1c44e175b' -f "${SCRATCH_DIR}/experiment.pf"
echo "PASS macOS pfctl -n accepted the generated two-exit rules; no rules loaded."
