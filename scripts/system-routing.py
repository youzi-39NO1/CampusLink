#!/usr/bin/env python3
"""Read-only system-routing diagnostics and signing-input validation.

No command installs an extension, changes network preferences or exports keys.
"""
import argparse
import datetime as dt
import fnmatch
import hashlib
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent.parent
HOST_ID = "io.github.campuslink.app"
EXTENSION_ID = "io.github.campuslink.flow"
CAPABILITY = "app-proxy-provider-systemextension"
NE_KEY = "com.apple.developer.networking.networkextension"
APP_ID_KEY = "com.apple.application-identifier"
TEAM_KEY = "com.apple.developer.team-identifier"


def run(*args):
    result = subprocess.run(args, capture_output=True)
    if result.returncode:
        raise ValueError(result.stderr.decode(errors="replace").strip() or f"{args[0]} 执行失败")
    return result.stdout


def profile_entitlements(path, bundle_id, team, certificate_sha1):
    profile = plistlib.loads(run("security", "cms", "-D", "-i", str(path)))
    expiry = profile.get("ExpirationDate")
    if not isinstance(expiry, dt.datetime) or expiry.replace(tzinfo=dt.timezone.utc) <= dt.datetime.now(dt.timezone.utc):
        raise ValueError(f"{bundle_id} 的授权描述文件已过期或缺少有效期")
    if team not in profile.get("TeamIdentifier", []):
        raise ValueError(f"{bundle_id} 的授权描述文件属于其他开发者团队")
    if certificate_sha1 not in {hashlib.sha1(cert).hexdigest().upper() for cert in profile.get("DeveloperCertificates", [])}:
        raise ValueError(f"{bundle_id} 的授权描述文件不包含当前签名证书，请用该证书重新生成 profile")
    allowed = profile.get("Entitlements", {})
    prefix = (profile.get("ApplicationIdentifierPrefix") or [""])[0]
    app_id = f"{prefix}.{bundle_id}"
    if not prefix or not fnmatch.fnmatchcase(app_id, allowed.get(APP_ID_KEY, "")):
        raise ValueError(f"{bundle_id} 与授权描述文件的 App ID 不匹配")
    if allowed.get(TEAM_KEY) != team or CAPABILITY not in allowed.get(NE_KEY, []):
        raise ValueError(f"{bundle_id} 的 profile 缺少对应团队或 Network Extension capability")
    if bundle_id == HOST_ID and allowed.get("com.apple.developer.system-extension.install") is not True:
        raise ValueError("宿主 profile 缺少安装 System Extension 的 capability")
    # Developer ID profiles authorize all devices; development profiles do not.
    if profile.get("ProvisionsAllDevices") is not True:
        raise ValueError(f"{bundle_id} 需要 Developer ID 分发 profile，当前文件不能用于此直接分发构建")
    return {APP_ID_KEY: app_id, TEAM_KEY: team}


def prepare(args):
    identities = run("security", "find-identity", "-v", "-p", "codesigning").decode()
    matches = [(sha.upper(), name) for sha, name in re.findall(r'\) ([A-Fa-f0-9]{40}) "([^"]+)"', identities)
               if args.identity in (sha, name)]
    if len(matches) != 1:
        raise ValueError("钥匙串中找不到唯一、有效且含私钥的签名身份；请先导入 Developer ID Application 证书及其私钥")
    fingerprint, name = matches[0]
    if not name.startswith("Developer ID Application: ") or not name.endswith(f"({args.team_id})"):
        raise ValueError("签名身份必须是所选团队的 Developer ID Application 证书")
    output = Path(args.output_dir)
    output.mkdir(parents=True, exist_ok=True)
    for role, bundle_id, profile in [("Host", HOST_ID, args.app_profile), ("FlowProvider", EXTENSION_ID, args.extension_profile)]:
        identity = profile_entitlements(profile, bundle_id, args.team_id, fingerprint)
        entitlements = plistlib.loads((ROOT / "ExtensionResources" / f"{role}.entitlements").read_bytes())
        entitlements.update(identity)
        (output / f"{role}.entitlements").write_bytes(plistlib.dumps(entitlements))
    print("签名输入已通过检查：证书私钥、团队、两个 App ID、有效期和 Network Extension capability 均匹配。")


def diagnose(args):
    app = Path(args.app).expanduser().resolve()
    extension = app / "Contents/Library/SystemExtensions" / f"{EXTENSION_ID}.systemextension"
    problems = []
    host_team = None
    for label, bundle, expected_id in [("应用", app, HOST_ID), ("网络扩展", extension, EXTENSION_ID)]:
        try:
            info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
            if info.get("CFBundleIdentifier") != expected_id:
                raise ValueError("bundle ID 不匹配")
            details = subprocess.run(["codesign", "-d", "--verbose=4", str(bundle)], capture_output=True).stderr.decode()
            team_match = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", details, re.MULTILINE)
            if not team_match or "Signature=adhoc" in details:
                raise ValueError("当前是 ad hoc 预览签名，未获 Apple 授权，不能加载 Network Extension")
            team = team_match[1]
            if "Authority=Developer ID Application:" not in details:
                raise ValueError("需要 Developer ID Application 直接分发签名")
            run("codesign", "--verify", "--deep", "--strict", str(bundle))
            entitlements = plistlib.loads(run("codesign", "-d", "--entitlements", "-", "--xml", str(bundle)))
            if CAPABILITY not in entitlements.get(NE_KEY, []):
                raise ValueError("代码签名缺少 Network Extension capability")
            if label == "应用" and entitlements.get("com.apple.developer.system-extension.install") is not True:
                raise ValueError("代码签名缺少安装系统扩展的 entitlement")
            with tempfile.TemporaryDirectory(prefix="campuslink-certificate-") as temporary:
                prefix = str(Path(temporary) / "cert")
                run("codesign", "-d", "--extract-certificates", prefix, str(bundle))
                fingerprint = hashlib.sha1(Path(prefix + "0").read_bytes()).hexdigest().upper()
            identity = profile_entitlements(bundle / "Contents/embedded.provisionprofile", expected_id, team, fingerprint)
            if any(entitlements.get(key) != value for key, value in identity.items()):
                raise ValueError("签名缺少或错误声明 App ID / Team ID；请使用新版构建脚本重新签名")
            if label == "应用":
                host_team = team
            elif host_team is None or team != host_team:
                raise ValueError("宿主与扩展不属于同一个开发者团队")
            print(f"通过：{label}的签名、证书和授权描述文件匹配。")
        except (OSError, ValueError, plistlib.InvalidFileException) as error:
            problems.append(f"{label}：{error}")
    if not str(app).startswith("/Applications/"):
        problems.append("安装位置：签名后的应用需要放在 /Applications 中激活")
    listing = run("systemextensionsctl", "list").decode()
    lines = [line for line in listing.splitlines() if EXTENSION_ID in line]
    print("系统注册状态：" + ("\n".join(lines) if lines else "CampusLink 扩展尚未注册/激活"))
    for problem in problems:
        print(f"待处理：{problem}")
    if problems:
        print("当前包无法启用系统分流。诊断未修改网络或激活扩展；没有付费开发者资源时需要采用其他流量接入方案。")
        return 1
    print("安装前提通过；仍需在应用中激活扩展、按 macOS 提示批准，再实测 TCP 出口。此结果不代表扩展已运行。")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    check = commands.add_parser("diagnose", help="只读检查打包应用、授权描述文件及系统扩展注册状态")
    check.add_argument("app", help="CampusLink.app 的路径")
    preflight = commands.add_parser("prepare", help="构建时验证签名材料并生成完整 entitlement")
    for option in ("identity", "team-id", "app-profile", "extension-profile", "output-dir"):
        preflight.add_argument(f"--{option}", required=True)
    args = parser.parse_args()
    try:
        return diagnose(args) if args.command == "diagnose" else prepare(args) or 0
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        print(f"检查失败：{error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
