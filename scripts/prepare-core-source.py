#!/usr/bin/env python3
"""Assemble the reproducible corresponding-source archive for the bundled core."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import stat
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parent.parent
MATERIALS = ROOT / ".build/release-source-materials"
OUTPUT = ROOT / "dist/source/mihomo-v1.19.33-CampusLink-source.tar.gz"
FIXED_TIME = 1_793_275_200  # 2026-10-29T12:00:00Z
FIXED_TIME_TEXT = "2026-10-29T12:00:00Z"
INPUTS = {
    "mihomo_source": (
        "mihomo-v1.19.33.tar.gz",
        "e7c596b37ff27ec487d19b1920f73e0c97a78067ea35766530ee9659ade72711",
    ),
    "vendor_source_no_easytier": (
        "mihomo-v1.19.33-vendor-source-no-easytier.tar.gz",
        "5d96d10376cbc3355191bce76d864ea9b895bce0b59c84a1555f607b75834114",
    ),
    "go_runtime_source": (
        "go1.26.10-darwin-arm64.tar.gz",
        "18ec7eefd48747a8e4b0bcbdb5303c3ba6d5ae4469ae9de3a65e58c6557ebf89",
    ),
    "ca_certificates": (
        "ca-certificates.crt",
        "0e4c9a8eb123513b1c131c0aec2d3f9ddaad02b77b8af53bff30e1e7fc3c6b71",
    ),
    "chacha_mit_license": (
        "evidence/chacha-original-MIT-LICENSE",
        "16685415eddfc629886f470a177a55985da5d57d42610483f997634cc783e8d5",
    ),
}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def verified_input(key: str) -> Path:
    name, expected = INPUTS[key]
    path = MATERIALS / name
    if not path.is_file():
        raise SystemExit(f"缺少固定输入：{name}")
    actual = sha256(path)
    if actual != expected:
        raise SystemExit(f"输入 SHA-256 不匹配：{name}\n期望：{expected}\n实际：{actual}")
    return path


def safe_parts(name: str) -> tuple[str, ...]:
    if not name or "\x00" in name:
        raise SystemExit(f"归档包含无效路径：{name!r}")
    path = PurePosixPath(name)
    if path.is_absolute() or any(part == ".." for part in path.parts):
        raise SystemExit(f"归档包含绝对路径或路径穿越：{name}")
    return tuple(part for part in path.parts if part not in ("", "."))


def validated_members(archive: tarfile.TarFile):
    members = archive.getmembers()
    for member in members:
        safe_parts(member.name)
        if not (member.isfile() or member.isdir()):
            raise SystemExit(f"归档包含不支持的特殊文件：{member.name}")
    return members


def extract_selected(
    archive: tarfile.TarFile,
    members: list[tarfile.TarInfo],
    destination: Path,
    selector,
) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    for member in members:
        relative = selector(safe_parts(member.name))
        if relative is None:
            continue
        if any(part in ("", ".", "..") for part in relative):
            raise SystemExit(f"选择器产生无效路径：{member.name}")
        target = destination.joinpath(*relative)
        if member.isdir():
            target.mkdir(parents=True, exist_ok=True)
            os.chmod(target, stat.S_IMODE(member.mode))
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        source = archive.extractfile(member)
        if source is None:
            raise SystemExit(f"无法读取归档成员：{member.name}")
        with source, target.open("wb") as output:
            shutil.copyfileobj(source, output)
        os.chmod(target, stat.S_IMODE(member.mode))


def add_text(path: Path, text: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")
    os.chmod(path, mode)


def source_readme() -> str:
    return f"""# CampusLink v0.3.0 mihomo 对应源码

本目录包含 CampusLink v0.3.0 所分发的自建 mihomo 核心对应源码和必要的构建材料。该核心基于 MetaCubeX/mihomo `v1.19.33`，使用 Go `1.26.10`、`with_gvisor,no_easytier` 构建标签及本包中的离线 vendor 源码。`no_easytier` 构建不包含上游可选 EasyTier WASM 组件。

主源码位于 `mihomo/`，Go runtime 源码位于 `go-runtime-source/`。Go 编译器二进制没有包含在本包中；它是独立的构建工具，需按下文从 Go 官方渠道获取。所有输入版本和 SHA-256 列于 `SOURCE_INPUTS.json`。

## 在 macOS 上构建

1. 解压本包，并进入解压后的目录（含有 `mihomo/` 和 `build-mihomo-core.sh` 的目录）。
2. 安装 Go `1.26.10`。从 <https://go.dev/dl/> 下载与构建机器匹配的官方 macOS 工具链，并先按 Go 官方发布信息核对下载校验和。编译器架构可以是 arm64 或 amd64；目标核心架构通过 `--arch` 指定。
3. 执行以下命令，将 `/path/to/go/bin/go` 替换为已安装的 Go 编译器路径：

```sh
bash build-mihomo-core.sh \\
  --source-dir mihomo \\
  --arch arm64 \\
  --go /path/to/go/bin/go \\
  --output ./mihomo-darwin-arm64
```

Intel Mac 将 `--arch arm64` 改为 `--arch x86_64`。构建通过 `GOPROXY=off` 使用包内 vendor 依赖；过程不需要下载 Go modules。输出旁会生成构建信息及 manifest。

## 来源与许可

- mihomo 固定源码：<https://github.com/MetaCubeX/mihomo/tree/v1.19.33>，GPL-3.0，见 `mihomo/LICENSE`。
- Go runtime 源码：Go `1.26.10`，许可与专利声明见 `go-runtime-source/LICENSE`、`PATENTS`。
- 第三方 Go 模块的源码和各自许可证保留在 `mihomo/vendor/`。
- 构建脚本：CampusLink 仓库中的 `scripts/build-mihomo-core.sh`。

本源码包以可复现的固定输入、固定归档时间 `{FIXED_TIME_TEXT}` 生成。重建二进制还需要符合目标 macOS 架构要求的 Go `1.26.10` 编译器及 macOS 系统环境。
"""


def collect_paths(root: Path):
    result = []
    for current, directories, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        directories.sort()
        files.sort()
        for name in directories:
            path = current_path / name
            if path.is_symlink():
                raise SystemExit(f"输出树不允许符号链接：{path}")
            result.append(path)
        for name in files:
            path = current_path / name
            if path.is_symlink() or not path.is_file():
                raise SystemExit(f"输出树包含非普通文件：{path}")
            result.append(path)
    return sorted(result, key=lambda path: path.relative_to(root).as_posix())


def write_tar(root: Path, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    with destination.open("wb") as raw, gzip.GzipFile(
        filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=9
    ) as compressed, tarfile.open(fileobj=compressed, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for path in collect_paths(root):
            name = path.relative_to(root).as_posix()
            safe_parts(name)
            info = tarfile.TarInfo(name + ("/" if path.is_dir() else ""))
            info.mode = stat.S_IMODE(path.stat().st_mode)
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            info.mtime = FIXED_TIME
            if path.is_dir():
                info.type = tarfile.DIRTYPE
                info.size = 0
                archive.addfile(info)
            else:
                info.type = tarfile.REGTYPE
                info.size = path.stat().st_size
                with path.open("rb") as source:
                    archive.addfile(info, source)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=OUTPUT, help="输出 tar.gz 路径")
    args = parser.parse_args()

    source_archive = verified_input("mihomo_source")
    vendor_archive = verified_input("vendor_source_no_easytier")
    go_archive = verified_input("go_runtime_source")
    ca_bundle = verified_input("ca_certificates")
    chacha_license = verified_input("chacha_mit_license")
    builder = ROOT / "scripts/build-mihomo-core.sh"
    if not builder.is_file():
        raise SystemExit("缺少 scripts/build-mihomo-core.sh")

    with tempfile.TemporaryDirectory(prefix="campuslink-core-source-") as temporary:
        staging = Path(temporary) / "package"
        mihomo = staging / "mihomo"
        runtime = staging / "go-runtime-source"
        mihomo.mkdir(parents=True)

        with tarfile.open(source_archive, "r:gz") as archive:
            members = validated_members(archive)

            def select_mihomo(parts):
                if not parts:
                    return None
                if parts[0] != "mihomo-1.19.33":
                    raise SystemExit(f"mihomo 源码归档根目录异常：{parts[0]}")
                if len(parts) > 1 and parts[1] == "vendor":
                    return None
                return parts[1:] or None

            extract_selected(archive, members, mihomo, select_mihomo)

        with tarfile.open(vendor_archive, "r:gz") as archive:
            members = validated_members(archive)

            def select_vendor(parts):
                if not parts:
                    return None
                if parts[0] != "vendor":
                    raise SystemExit(f"vendor 源码归档根目录异常：{parts[0]}")
                return ("vendor", *parts[1:])

            extract_selected(archive, members, mihomo, select_vendor)

        with tarfile.open(go_archive, "r:gz") as archive:
            members = validated_members(archive)

            def select_go(parts):
                normalized = tuple(part for part in parts if part != "..")
                while normalized and normalized[0] in (".", ""):
                    normalized = normalized[1:]
                if not normalized or normalized[0] != "go":
                    return None
                relative = normalized[1:]
                if relative and relative[0] in ("src", "lib"):
                    return relative
                if len(relative) == 1 and relative[0] in {
                    "LICENSE", "PATENTS", "VERSION", "README.md", "go.env"
                }:
                    return relative
                return None

            extract_selected(archive, members, runtime, select_go)

        required = [
            mihomo / "go.mod", mihomo / "LICENSE", mihomo / "vendor/modules.txt",
            mihomo / "component/ca/ca-certificates.crt",
            runtime / "src", runtime / "lib", runtime / "LICENSE", runtime / "PATENTS",
            runtime / "VERSION", runtime / "README.md", runtime / "go.env",
        ]
        missing = [str(path.relative_to(staging)) for path in required if not path.exists()]
        if missing:
            raise SystemExit("对应源码包缺少必要文件：" + ", ".join(missing))

        shutil.copyfile(ca_bundle, mihomo / "component/ca/ca-certificates.crt")
        os.chmod(mihomo / "component/ca/ca-certificates.crt", 0o644)
        chacha_target = mihomo / "vendor/github.com/metacubex/chacha/LICENSE"
        chacha_target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(chacha_license, chacha_target)
        os.chmod(chacha_target, 0o644)
        shutil.copyfile(builder, staging / "build-mihomo-core.sh")
        os.chmod(staging / "build-mihomo-core.sh", 0o755)

        metadata = {
            "schema_version": 1,
            "project": "CampusLink bundled mihomo corresponding source",
            "mihomo_version": "v1.19.33",
            "go_version": "1.26.10",
            "build_tags": ["with_gvisor", "no_easytier"],
            "source_date_utc": FIXED_TIME_TEXT,
            "upstream": {
                "mihomo": "https://github.com/MetaCubeX/mihomo/tree/v1.19.33",
                "mihomo_archive_sha256": INPUTS["mihomo_source"][1],
                "vendor_source_archive_sha256": INPUTS["vendor_source_no_easytier"][1],
                "vendor_filter_description": (
                    "Filtered corresponding vendor source for a newly built no_easytier core; "
                    "binary-only .wasm and .dll files were omitted."
                ),
                "go_runtime_archive_sha256": INPUTS["go_runtime_source"][1],
                "go_runtime_archive": "official Go 1.26.10 darwin-arm64 distribution; src/ and lib/ retained",
            },
            "additional_materials": {
                "ca_certificates_sha256": INPUTS["ca_certificates"][1],
                "chacha_license_sha256": INPUTS["chacha_mit_license"][1],
                "builder_sha256": sha256(builder),
            },
            "compiler_note": "Go compiler binary is intentionally not included; obtain Go 1.26.10 from go.dev/dl/.",
        }
        add_text(staging / "SOURCE_INPUTS.json", json.dumps(metadata, ensure_ascii=False, indent=2) + "\n")
        add_text(staging / "README.md", source_readme())

        for path in staging.rglob("*"):
            if path.is_file() and path.suffix.lower() in {".wasm", ".dll"}:
                if path.is_relative_to(mihomo / "vendor"):
                    raise SystemExit(f"vendor 源码包意外含有二进制依赖：{path.relative_to(staging)}")
        output = args.output if args.output.is_absolute() else ROOT / args.output
        output = output.resolve()
        if output.parent == ROOT / "dist/source" and output.name == "mihomo-v1.19.33-CampusLink-source.tar.gz":
            pass
        elif args.output == OUTPUT:
            pass
        else:
            print(f"写入源码包：{output}")
        write_tar(staging, output)

    with tarfile.open(output, "r:gz") as archive:
        members = validated_members(archive)
        names = [member.name.rstrip("/") for member in members]
        required_names = {
            "mihomo/LICENSE", "mihomo/vendor/modules.txt",
            "go-runtime-source/src", "go-runtime-source/lib",
            "go-runtime-source/LICENSE", "SOURCE_INPUTS.json", "README.md",
            "build-mihomo-core.sh",
        }
        missing = sorted(required_names - set(names))
        if missing:
            raise SystemExit("输出源码包复核失败，缺少：" + ", ".join(missing))
    print(f"源码包：{output}")
    print(f"大小：{output.stat().st_size:,} 字节")
    print(f"SHA-256：{sha256(output)}")


if __name__ == "__main__":
    main()
