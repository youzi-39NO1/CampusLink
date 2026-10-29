#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${0}")/.." && pwd)"
TARGET_ARCH="$(uname -m)"
if [ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || true)" = "1" ]; then TARGET_ARCH="arm64"; fi
APP_VERSION="0.3.0"
SIGN_IDENTITY=""
SIGN_TEAM=""
APP_PROFILE=""
EXTENSION_PROFILE=""
LOCAL_CORE_DIR=""
while [ "${#}" -gt 0 ]; do
    case "${1}" in
        --arch|--identity|--team-id|--app-profile|--extension-profile|--core-dir)
            [ "${#}" -ge 2 ] || { echo "${1} 缺少参数" >&2; exit 2; }
            case "${1}" in
                --arch) TARGET_ARCH="${2}" ;;
                --identity) SIGN_IDENTITY="${2}" ;;
                --team-id) SIGN_TEAM="${2}" ;;
                --app-profile) APP_PROFILE="${2}" ;;
                --extension-profile) EXTENSION_PROFILE="${2}" ;;
                --core-dir) LOCAL_CORE_DIR="${2}" ;;
            esac
            shift 2
            ;;
        --help|-h)
            echo "用法：bash scripts/build.sh [--arch arm64|x86_64] [--core-dir PATH]"
            echo "--core-dir 使用该目录中通过清单校验的本地核心 mihomo 和 manifest.json。"
            echo "正式签名：另加 --identity 'Developer ID Application: …' --team-id TEAMID --app-profile /path/host.provisionprofile --extension-profile /path/extension.provisionprofile"
            echo "默认生成内置 mihomo 的本地预览包；TUN 接管需运行时管理员授权，临时签名不具备激活 NE 系统扩展的权限。"
            exit 0 ;;
        *) echo "未知参数：${1}" >&2; exit 2 ;;
    esac
done
case "${TARGET_ARCH}" in arm64|x86_64) ;; *) echo "不支持的架构：${TARGET_ARCH}" >&2; exit 2 ;; esac
if [ -n "${SIGN_IDENTITY}" ]; then
    [[ "${SIGN_TEAM}" =~ ^[A-Z0-9]{10}$ ]] || { echo "正式签名需要 10 位 --team-id" >&2; exit 2; }
    [ -f "${APP_PROFILE}" ] && [ -f "${EXTENSION_PROFILE}" ] || { echo "需要宿主和扩展各自的 provisioning profile" >&2; exit 2; }
elif [ -n "${SIGN_TEAM}${APP_PROFILE}${EXTENSION_PROFILE}" ]; then
    echo "签名参数必须与 --identity 一同提供" >&2; exit 2
fi
for tool in swift python3 codesign plutil ditto tar shasum iconutil xattr lipo; do
    command -v "${tool}" >/dev/null || { echo "缺少构建工具：${tool}" >&2; exit 1; }
done
cd "${PROJECT_DIR}"
STAGING_DIR="$(mktemp -d /private/tmp/campuslink-build.XXXXXX)"
trap 'rm -rf -- "${STAGING_DIR}"' EXIT
if [ -n "${SIGN_IDENTITY}" ]; then
    python3 "${PROJECT_DIR}/scripts/system-routing.py" prepare \
        --identity "${SIGN_IDENTITY}" --team-id "${SIGN_TEAM}" \
        --app-profile "${APP_PROFILE}" --extension-profile "${EXTENSION_PROFILE}" \
        --output-dir "${STAGING_DIR}/signing"
fi
DIST_DIR="${PROJECT_DIR}/dist"
ARCH_DIST_DIR="${DIST_DIR}/${TARGET_ARCH}"
APP_PATH="${ARCH_DIST_DIR}/CampusLink.app"
mkdir -p "${ARCH_DIST_DIR}"
echo "构建 CampusLink / CampusWorker / CampusFlowProvider（${TARGET_ARCH}，Release）……"
swift build --configuration release --arch "${TARGET_ARCH}"
BIN_DIR="$(swift build --configuration release --arch "${TARGET_ARCH}" --show-bin-path)"
if [ -n "${LOCAL_CORE_DIR}" ]; then
    LOCAL_CORE_DIR="$(python3 -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).resolve())' "${LOCAL_CORE_DIR}")"
    python3 - "${LOCAL_CORE_DIR}" "${TARGET_ARCH}" <<'PY'
from pathlib import Path
import hashlib
import json
import sys
directory, arch = Path(sys.argv[1]), sys.argv[2]
manifest = json.loads((directory / 'manifest.json').read_text())
if (manifest.get('schema_version'), manifest.get('project'), manifest.get('version'), manifest.get('architecture')) != (1, 'mihomo', 'v1.19.33', arch):
    raise SystemExit('本地核心清单与打包版本或架构不匹配。')
actual = hashlib.sha256((directory / 'mihomo').read_bytes()).hexdigest()
if actual != manifest.get('unpacked_binary_sha256'):
    raise SystemExit('本地核心内容与清单 SHA-256 不匹配。')
PY
    CORE_INPUT_DIR="${LOCAL_CORE_DIR}"
else
    python3 "${PROJECT_DIR}/scripts/fetch-core.py" --arch "${TARGET_ARCH}" --output-dir "${DIST_DIR}"
    CORE_INPUT_DIR="${DIST_DIR}/cores/${TARGET_ARCH}"
fi
swift "${PROJECT_DIR}/scripts/make-icon.swift" "${DIST_DIR}/AppIcon.icns"
STAGED_APP="${STAGING_DIR}/CampusLink.app"
MACOS_DIR="${STAGED_APP}/Contents/MacOS"
RESOURCES_DIR="${STAGED_APP}/Contents/Resources"
EXTENSION_DIR="${STAGED_APP}/Contents/Library/SystemExtensions/io.github.campuslink.flow.systemextension"
EXTENSION_EXECUTABLE="${EXTENSION_DIR}/Contents/MacOS/CampusFlowProvider"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}/Licenses" "${EXTENSION_DIR}/Contents/MacOS"

strip_bundle_metadata() {
    # Finder can add FinderInfo/fileprovider metadata to a bundle while it is
    # being assembled. These attributes make strict codesign verification
    # fail even though they are not part of the application. Remove them
    # explicitly in addition to the recursive xattr clear.
    local bundle="$1" path
    xattr -rc "${bundle}" 2>/dev/null || true
    while IFS= read -r -d '' path; do
        xattr -d com.apple.FinderInfo "${path}" 2>/dev/null || true
        xattr -d com.apple.fileprovider.fpfs#P "${path}" 2>/dev/null || true
        xattr -d com.apple.ResourceFork "${path}" 2>/dev/null || true
    done < <(find "${bundle}" -print0)
}

cp "${BIN_DIR}/CampusLink" "${MACOS_DIR}/CampusLink"
cp "${BIN_DIR}/CampusWorker" "${MACOS_DIR}/CampusWorker"
cp "${BIN_DIR}/CampusFlowProvider" "${EXTENSION_EXECUTABLE}"
cp "${CORE_INPUT_DIR}/mihomo" "${RESOURCES_DIR}/mihomo"
cp "${CORE_INPUT_DIR}/manifest.json" "${RESOURCES_DIR}/mihomo-manifest.json"
cp "${DIST_DIR}/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
cp "${DIST_DIR}/licenses/mihomo-LICENSE" "${RESOURCES_DIR}/Licenses/mihomo-LICENSE"
cp "${PROJECT_DIR}/LICENSE" "${RESOURCES_DIR}/Licenses/CampusLink-LICENSE"
cp "${PROJECT_DIR}/THIRD_PARTY_NOTICES.md" "${RESOURCES_DIR}/Licenses/THIRD_PARTY_NOTICES.md"
chmod 755 "${MACOS_DIR}/CampusLink" "${MACOS_DIR}/CampusWorker" "${EXTENSION_EXECUTABLE}" "${RESOURCES_DIR}/mihomo"
for executable in "${MACOS_DIR}/CampusLink" "${MACOS_DIR}/CampusWorker" "${EXTENSION_EXECUTABLE}" "${RESOURCES_DIR}/mihomo"; do
    executable_archs="$(lipo -archs "${executable}")"
    [ "${executable_archs}" = "${TARGET_ARCH}" ] || { echo "架构不匹配：${executable}（期望 ${TARGET_ARCH}，实际 ${executable_archs}）" >&2; exit 1; }
done
python3 - "${STAGED_APP}" "${PROJECT_DIR}/ExtensionResources/FlowProvider-Info.plist" "${APP_VERSION}" "${SIGN_TEAM}" <<'PY'
from pathlib import Path
import plistlib
import sys
app, template, version, team = sys.argv[1:]
contents = Path(app) / 'Contents'
host = {
    'CFBundleDevelopmentRegion': 'zh_CN', 'CFBundleDisplayName': '超级链路',
    'CFBundleExecutable': 'CampusLink', 'CFBundleIdentifier': 'io.github.campuslink.app',
    'CFBundleInfoDictionaryVersion': '6.0', 'CFBundleName': 'CampusLink',
    'CFBundleIconFile': 'AppIcon', 'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': version, 'CFBundleVersion': '4',
    'LSMinimumSystemVersion': '13.0', 'LSUIElement': False,
    'NSHighResolutionCapable': True, 'NSPrincipalClass': 'NSApplication',
    'NSSystemExtensionUsageDescription': '将新建的 TCP 连接分配到 CampusLink 的虚拟网络出口。',
}
(contents / 'Info.plist').write_bytes(plistlib.dumps(host))
extension = plistlib.loads(Path(template).read_bytes().replace(b'__TEAM_IDENTIFIER_PREFIX__', (team + '.' if team else '').encode()))
extension['CFBundleShortVersionString'] = version
extension['CFBundleVersion'] = '4'
ext_dir = contents / 'Library/SystemExtensions/io.github.campuslink.flow.systemextension/Contents'
(ext_dir / 'Info.plist').write_bytes(plistlib.dumps(extension))
PY
if [ -n "${SIGN_IDENTITY}" ]; then
    cp "${APP_PROFILE}" "${STAGED_APP}/Contents/embedded.provisionprofile"
    cp "${EXTENSION_PROFILE}" "${EXTENSION_DIR}/Contents/embedded.provisionprofile"
fi
plutil -lint "${STAGED_APP}/Contents/Info.plist" "${EXTENSION_DIR}/Contents/Info.plist"
strip_bundle_metadata "${STAGED_APP}"
if [ -n "${SIGN_IDENTITY}" ]; then
    codesign --force --sign "${SIGN_IDENTITY}" --options runtime --timestamp "${MACOS_DIR}/CampusWorker"
    codesign --force --sign "${SIGN_IDENTITY}" --options runtime --timestamp "${RESOURCES_DIR}/mihomo"
    codesign --force --sign "${SIGN_IDENTITY}" --options runtime --timestamp --entitlements "${STAGING_DIR}/signing/FlowProvider.entitlements" "${EXTENSION_DIR}"
else
    # Restricted entitlements cannot be granted by an ad hoc signature. Omit
    # them from preview signatures so the UI can launch normally; the UI then
    # reports system extension activation unavailable instead of pretending.
    codesign --force --sign - --timestamp=none "${MACOS_DIR}/CampusWorker"
    codesign --force --sign - --timestamp=none "${RESOURCES_DIR}/mihomo"
    codesign --force --sign - --timestamp=none "${EXTENSION_DIR}"
fi
# Signing changes the core bytes. Record the signed child's digest before the
# host signature seals its manifest; signing the host must not sign children
# again (do not use codesign --deep for signing).
codesign --verify --strict "${RESOURCES_DIR}/mihomo"
python3 - "${RESOURCES_DIR}" "${TARGET_ARCH}" <<'PY'
from pathlib import Path
import hashlib
import json
import sys
resources, architecture = Path(sys.argv[1]), sys.argv[2]
manifest_path = resources / 'mihomo-manifest.json'
manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
if (manifest.get('schema_version'), manifest.get('project'), manifest.get('version'), manifest.get('architecture')) != (1, 'mihomo', 'v1.19.33', architecture):
    raise SystemExit('内核清单与打包目标不匹配')
manifest['bundled_binary_sha256'] = hashlib.sha256((resources / 'mihomo').read_bytes()).hexdigest()
manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
PY
if [ -n "${SIGN_IDENTITY}" ]; then
    codesign --force --sign "${SIGN_IDENTITY}" --options runtime --timestamp --entitlements "${STAGING_DIR}/signing/Host.entitlements" "${STAGED_APP}"
    echo "已使用 Developer ID 签名；此脚本不会自动提交公证。"
else
    codesign --force --sign - --timestamp=none "${STAGED_APP}"
    echo "临时签名预览：内置 mihomo，TUN 接管需运行时管理员授权；NE 系统扩展未获授权。"
fi
codesign --verify --deep --strict "${STAGED_APP}"
python3 - "${RESOURCES_DIR}" <<'PY'
from pathlib import Path
import hashlib
import json
import sys
resources = Path(sys.argv[1])
manifest = json.loads((resources / 'mihomo-manifest.json').read_text(encoding='utf-8'))
if hashlib.sha256((resources / 'mihomo').read_bytes()).hexdigest() != manifest['bundled_binary_sha256']:
    raise SystemExit('宿主签名后内核与清单哈希不一致')
PY
SOURCE_FILES=(Package.swift Sources ExtensionResources Tests Assets scripts docs README.md 使用说明.md LICENSE THIRD_PARTY_NOTICES.md CONTRIBUTING.md TODO.md .gitignore)
COPYFILE_DISABLE=1 tar -czf "${STAGING_DIR}/CampusLink-${APP_VERSION}-source.tar.gz" "${SOURCE_FILES[@]}"
mkdir -p "${DIST_DIR}/source"
mv -f "${STAGING_DIR}/CampusLink-${APP_VERSION}-source.tar.gz" "${DIST_DIR}/source/"
# Never replace a different architecture or the legacy app that may be running.
if [ -e "${APP_PATH}" ]; then rm -rf -- "${APP_PATH}"; fi
mv "${STAGED_APP}" "${APP_PATH}"
strip_bundle_metadata "${APP_PATH}"
# A synced Documents folder may immediately re-add FinderInfo to the final
# bundle directory. Verify an attribute-free copy, which is also the exact
# content model used by the archive flags below.
VERIFY_APP_DIR="${STAGING_DIR}/verify"
mkdir -p "${VERIFY_APP_DIR}"
ditto --norsrc --noextattr --noacl "${APP_PATH}" "${VERIFY_APP_DIR}/CampusLink.app"
codesign --verify --deep --strict "${VERIFY_APP_DIR}/CampusLink.app"
ARCHIVE_NAME="CampusLink-${APP_VERSION}-${TARGET_ARCH}.zip"
ditto -c -k --norsrc --noextattr --keepParent "${APP_PATH}" "${DIST_DIR}/${ARCHIVE_NAME}"
(
    cd "${DIST_DIR}"
    shasum -a 256 "${ARCHIVE_NAME}" > "${ARCHIVE_NAME}.sha256"
)
echo "已生成：${APP_PATH}"
echo "发布压缩包：${DIST_DIR}/${ARCHIVE_NAME}"
echo "对应源码：${DIST_DIR}/source/CampusLink-${APP_VERSION}-source.tar.gz"
echo "内核对应源码：${DIST_DIR}/source/mihomo-v1.19.33.tar.gz（发布安装包时应一同提供）"
echo "内置 mihomo 仅作 IPv4 TUN 与多出口直连调度；不需要远端代理节点或订阅。"
