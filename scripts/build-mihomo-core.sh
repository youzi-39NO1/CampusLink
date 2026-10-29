#!/bin/bash
set -euo pipefail

usage() {
    echo "用法：bash scripts/build-mihomo-core.sh --source-dir PATH --arch arm64|x86_64 --output PATH [--go PATH]"
}

SOURCE_DIR=""
TARGET_ARCH=""
OUTPUT_PATH=""
GO_BIN="$(command -v go || true)"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --source-dir) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; SOURCE_DIR="$2"; shift 2 ;;
        --arch) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; TARGET_ARCH="$2"; shift 2 ;;
        --output) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; OUTPUT_PATH="$2"; shift 2 ;;
        --go) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; GO_BIN="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
    esac
done

[ -d "$SOURCE_DIR" ] && [ -f "$SOURCE_DIR/go.mod" ] && [ -f "$SOURCE_DIR/vendor/modules.txt" ] || {
    echo "源码目录须包含固定 mihomo 源码及匹配的 vendor/。" >&2; exit 2;
}
case "$TARGET_ARCH" in arm64) TARGET_GOARCH=arm64 ;; x86_64) TARGET_GOARCH=amd64 ;; *) echo "架构必须为 arm64 或 x86_64。" >&2; exit 2 ;; esac
[ -n "$OUTPUT_PATH" ] || { usage >&2; exit 2; }
[ -x "$GO_BIN" ] || { echo "找不到 Go 1.26.10 工具链；可用 --go 指定路径。" >&2; exit 2; }
GO_VERSION="$("$GO_BIN" version)"
case "$GO_VERSION" in *"go1.26.10"*) ;; *) echo "需要 Go 1.26.10，当前为：$GO_VERSION" >&2; exit 2 ;; esac
GO_BIN="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$GO_BIN")"

OUTPUT_PATH="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUTPUT_PATH")"
mkdir -p "$(dirname "$OUTPUT_PATH")"
BUILD_TIME="${CAMPUSLINK_CORE_BUILD_TIME:-$(date -u '+%Y-%m-%dT%H:%M:%SZ')}"
BUILD_ENV=(CGO_ENABLED=0 GOOS=darwin GOARCH="$TARGET_GOARCH" GOTOOLCHAIN=local GOFLAGS=-mod=vendor GOPROXY=off GOSUMDB=off)
if [ "$TARGET_GOARCH" = amd64 ]; then BUILD_ENV+=(GOAMD64=v1); fi

echo "构建 mihomo v1.19.33（darwin/${TARGET_GOARCH}，with_gvisor,no_easytier）……"
(
    cd "$SOURCE_DIR"
    env "${BUILD_ENV[@]}" "$GO_BIN" build -trimpath -tags=with_gvisor,no_easytier \
        -ldflags "-X github.com/metacubex/mihomo/constant.Version=v1.19.33 -X github.com/metacubex/mihomo/constant.BuildTime=$BUILD_TIME -w -s -buildid=" \
        -o "$OUTPUT_PATH" ./
)
"$GO_BIN" version -m "$OUTPUT_PATH" > "$OUTPUT_PATH.buildinfo.txt"

python3 - "$OUTPUT_PATH" "$TARGET_ARCH" "$GO_VERSION" "$BUILD_TIME" <<'PY'
from pathlib import Path
import hashlib
import json
import sys

binary, architecture, toolchain, build_time = sys.argv[1:]
path = Path(binary)
data = path.read_bytes()
if len(data) < 32 or data[:4] != b'\xcf\xfa\xed\xfe':
    raise SystemExit('构建结果不是预期的 64 位 macOS Mach-O。')
expected = {'arm64': 0x0100000C, 'x86_64': 0x01000007}[architecture]
if int.from_bytes(data[4:8], 'little') != expected:
    raise SystemExit('mihomo Mach-O 架构不匹配。')
info = Path(binary + '.buildinfo.txt').read_text()
if '\tdep\tgithub.com/easytier/' in info or 'with_gvisor,no_easytier' not in info:
    raise SystemExit('核心构建标签或依赖不符合直连发布要求。')
metadata = {
    'project': 'CampusLink bundled mihomo',
    'upstream': 'https://github.com/MetaCubeX/mihomo',
    'version': 'v1.19.33',
    'architecture': architecture,
    'tags': ['with_gvisor', 'no_easytier'],
    'toolchain': toolchain,
    'build_time_utc': build_time,
    'binary_sha256': hashlib.sha256(data).hexdigest(),
}
Path(binary + '.build.json').write_text(json.dumps(metadata, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
manifest = {
    'schema_version': 1, 'project': 'mihomo', 'version': 'v1.19.33',
    'architecture': architecture, 'repository': metadata['upstream'],
    'unpacked_binary_sha256': metadata['binary_sha256'],
    'build': metadata,
    'source': {'url': 'https://codeload.github.com/MetaCubeX/mihomo/tar.gz/refs/tags/v1.19.33',
               'sha256': 'e7c596b37ff27ec487d19b1920f73e0c97a78067ea35766530ee9659ade72711'},
    'license': {'spdx': 'GPL-3.0'},
}
path.with_name('manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
print('mihomo SHA-256:', metadata['binary_sha256'])
PY
echo "构建清单：${OUTPUT_PATH}.build.json"

