#!/usr/bin/env python3
"""Fetch the pinned mihomo binary and its exact upstream source for a build.

This is a build-time tool. CampusLink.app does not use Python at runtime.
Only the pinned official release assets are accepted; this script never runs
the downloaded executable. The build signs a separate copy in its app staging
directory and adds bundled_binary_sha256 to that copy's manifest afterwards.
"""

import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import struct
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request


VERSION = "v1.19.33"
REPOSITORY = "https://github.com/MetaCubeX/mihomo"
ASSETS = {
    "arm64": {
        "name": "mihomo-darwin-arm64-v1.19.33.gz",
        "sha256": "060b64b0f2c9a310831db0fe4adb2878de67bfa606c311813c1f13966aa504b6",
        "cpu_type": 0x0100000C,
    },
    "x86_64": {
        "name": "mihomo-darwin-amd64-compatible-v1.19.33.gz",
        "sha256": "eefe967b74312f70b64efa0dfa54929d00c7af8e94416e1b12df09863a40f35b",
        "cpu_type": 0x01000007,
    },
}
SOURCE_NAME = "mihomo-v1.19.33.tar.gz"
SOURCE_URL = "https://codeload.github.com/MetaCubeX/mihomo/tar.gz/refs/tags/v1.19.33"
SOURCE_SHA256 = "e7c596b37ff27ec487d19b1920f73e0c97a78067ea35766530ee9659ade72711"
LICENSE_URL = "https://raw.githubusercontent.com/MetaCubeX/mihomo/v1.19.33/LICENSE"
LICENSE_SHA256 = "3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986"
MAX_DOWNLOAD_BYTES = 128 * 1024 * 1024


def digest(data):
    return hashlib.sha256(data).hexdigest()


def atomic_write(path, data, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, name = tempfile.mkstemp(prefix="." + path.name + ".", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(data)
        os.chmod(name, mode)
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def verified_download(url, expected_sha256, destination):
    if destination.is_file():
        cached = destination.read_bytes()
        if digest(cached) == expected_sha256:
            print("已校验缓存：{}".format(destination.name), flush=True)
            return cached
        print("缓存校验失败，将重新下载：{}".format(destination.name), flush=True)
    print("下载并校验：{}".format(url), flush=True)
    request = urllib.request.Request(url, headers={"User-Agent": "CampusLink-build/0.3"})
    with urllib.request.urlopen(request, timeout=60) as response:
        if response.status != 200:
            raise RuntimeError("下载未返回 HTTP 200：{}".format(url))
        data = response.read(MAX_DOWNLOAD_BYTES + 1)
    if len(data) > MAX_DOWNLOAD_BYTES:
        raise RuntimeError("下载内容超出预期大小：{}".format(url))
    actual = digest(data)
    if actual != expected_sha256:
        raise RuntimeError("SHA-256 不匹配：{}\n预期：{}\n实际：{}".format(url, expected_sha256, actual))
    atomic_write(destination, data)
    return data


def validate_source(data, license_data):
    # Inspect the archive without extracting paths supplied by the network.
    prefix = "mihomo-" + VERSION.removeprefix("v") + "/"
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        required = [prefix + name for name in ("LICENSE", "go.mod", "go.sum", "Makefile")]
        members = set(archive.getnames())
        if not all(name in members for name in required):
            raise RuntimeError("上游源码归档缺少预期的许可证或构建材料。")
        source_license = archive.extractfile(prefix + "LICENSE")
        if source_license is None or source_license.read() != license_data:
            raise RuntimeError("源码归档中的许可证与固定版本许可证不一致。")


def prepare(architecture, output):
    asset = ASSETS[architecture]
    binary_url = "{}/releases/download/{}/{}".format(REPOSITORY, VERSION, asset["name"])
    compressed = verified_download(binary_url, asset["sha256"], output / "cache" / asset["name"])
    binary = gzip.decompress(compressed)
    if len(binary) < 32 or binary[:4] != b"\xcf\xfa\xed\xfe":
        raise RuntimeError("下载内容不是预期的 64 位 macOS Mach-O 可执行文件。")
    if struct.unpack_from("<I", binary, 4)[0] != asset["cpu_type"]:
        raise RuntimeError("内核 Mach-O 架构与请求的架构不匹配。")
    if struct.unpack_from("<I", binary, 12)[0] != 2:  # MH_EXECUTE
        raise RuntimeError("内核 Mach-O 不是可执行文件。")

    license_data = verified_download(LICENSE_URL, LICENSE_SHA256, output / "licenses" / "mihomo-LICENSE")
    source_data = verified_download(SOURCE_URL, SOURCE_SHA256, output / "source" / SOURCE_NAME)
    validate_source(source_data, license_data)

    # Publish the executable only after all release inputs passed verification.
    binary_path = output / "cores" / architecture / "mihomo"
    atomic_write(binary_path, binary, mode=0o755)
    manifest = {
        "schema_version": 1,
        "project": "mihomo",
        "version": VERSION,
        "architecture": architecture,
        "repository": REPOSITORY,
        "release": REPOSITORY + "/releases/tag/" + VERSION,
        "asset": {"url": binary_url, "sha256": asset["sha256"]},
        "unpacked_binary_sha256": digest(binary),
        "source": {"url": SOURCE_URL, "sha256": SOURCE_SHA256, "file": SOURCE_NAME},
        "license": {"spdx": "GPL-3.0", "url": LICENSE_URL, "sha256": LICENSE_SHA256},
    }
    atomic_write(output / "cores" / architecture / "manifest.json",
                 (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    print("准备完成：{}（{}，{}）".format(binary_path, VERSION, architecture), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=tuple(ASSETS), default=platform.machine())
    parser.add_argument("--output-dir", type=Path, default=Path(__file__).resolve().parents[1] / "dist")
    args = parser.parse_args()
    if args.arch not in ASSETS:
        parser.error("本机架构不受支持，请显式指定 --arch arm64 或 --arch x86_64")
    try:
        prepare(args.arch, args.output_dir.expanduser().resolve())
    except (OSError, RuntimeError, ValueError, EOFError, tarfile.TarError, urllib.error.URLError) as error:
        print("内核准备失败：{}".format(error), file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
