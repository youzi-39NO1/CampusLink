#!/usr/bin/env python3
"""Exercise the packaged worker's read-only request-validation mode.

This script never runs the worker's real mode, an ARP probe, a system extension,
or a network command. Python is a development check only, not an application runtime
dependency. Run after scripts/build.sh, as an ordinary macOS user.
"""

import argparse
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import uuid


def native_architecture() -> str:
    # A Python interpreter under Rosetta also reports x86_64 via platform.machine.
    result = subprocess.run(
        ["/usr/sbin/sysctl", "-n", "hw.optional.arm64"],
        capture_output=True, text=True, timeout=5, check=False,
    )
    if result.returncode == 0 and result.stdout.strip() == "1":
        return "arm64"
    return platform.machine()


def executable_architectures(path: Path) -> set[str]:
    result = subprocess.run(
        ["/usr/bin/lipo", "-archs", str(path)],
        capture_output=True, text=True, timeout=5, check=False,
    )
    if result.returncode != 0:
        raise ValueError(f"cannot inspect executable architecture: {path}")
    return set(result.stdout.split())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--app",
        type=Path,
        help="packaged application (default: dist/<native architecture>/CampusLink.app; compatible legacy path accepted)",
    )
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("this validation requires macOS")
    if os.getuid() == 0:
        parser.error("run as an ordinary user; no administrator permission is needed")
    try:
        native_arch = native_architecture()
    except (OSError, subprocess.SubprocessError) as error:
        parser.error(f"cannot determine the native machine architecture: {error}")
    dist = Path(__file__).resolve().parent.parent / "dist"
    if args.app is not None:
        app = args.app.resolve()
    else:
        app = dist / native_arch / "CampusLink.app"
        if not app.exists():
            # Do not overwrite or move old applications; only accept a legacy
            # build after checking all binaries support the physical machine.
            app = dist / "CampusLink.app"
        app = app.resolve()
    main_binary = app / "Contents" / "MacOS" / "CampusLink"
    worker = app / "Contents" / "MacOS" / "CampusWorker"
    provider = (app / "Contents" / "Library" / "SystemExtensions"
                / "io.github.campuslink.flow.systemextension" / "Contents"
                / "MacOS" / "CampusFlowProvider")
    if not all(path.is_file() for path in (main_binary, worker, provider)):
        parser.error(f"build the native application first: bash scripts/build.sh --arch {native_arch}")
    try:
        for executable in (main_binary, worker, provider):
            if native_arch not in executable_architectures(executable):
                parser.error(
                    f"{executable} does not support native {native_arch}; "
                    "validation will not launch an incompatible or Rosetta binary"
                )
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        parser.error(str(error))

    passed = 0
    failures = []
    profile_limits = (("lowPower", 10), ("standard", 32), ("aggressive", 128))

    with tempfile.TemporaryDirectory(prefix="campuslink-worker-check-", dir="/private/tmp") as temporary:
        root = Path(temporary)

        def fingerprint(directory):
            """Read-only validation must not create or change any session entry."""
            entries = {}
            for entry in directory.rglob("*"):
                metadata = entry.lstat()
                entries[str(entry.relative_to(directory))] = (
                    metadata.st_mode, metadata.st_size, metadata.st_mtime_ns,
                    metadata.st_nlink, metadata.st_uid, metadata.st_gid,
                )
            return entries

        def check(name, change_request=None, mutate=None, expect_valid=False, session_argument=None, uid=None):
            nonlocal passed
            session = root / f"session-{passed + len(failures)}"
            session.mkdir(mode=0o700)
            request_path = session / "request.json"
            request = {
                "ownerPID": os.getpid(),
                "settings": {
                    "physicalInterface": "en16",
                    "netmask": "255.255.255.0",
                    "gateway": "192.0.2.1",
                    "exits": [
                        {"index": index, "isEnabled": True, "addressMode": "manual", "address": f"192.0.2.{20 + index}"}
                        for index in range(10)
                    ],
                },
            }
            if change_request is not None:
                change_request(request)
            request_path.write_text(json.dumps(request), encoding="utf-8")
            request_path.chmod(0o600)
            if mutate is not None:
                mutate(session, request_path)
            argument = str(session) if session_argument is None else session_argument(session)
            before = fingerprint(session)
            try:
                result = subprocess.run(
                    [str(worker), "--validate-request", "--session", argument,
                     "--uid", str(os.getuid() if uid is None else uid)],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
                valid = result.returncode == 0
                unchanged = fingerprint(session) == before
                response_valid = not valid or json.loads(result.stdout) == {"valid": True}
                if valid == expect_valid and unchanged and response_valid:
                    passed += 1
                    print(f"PASS {name}")
                    return
                detail = f"expected valid={expect_valid}, exit={result.returncode}"
                if result.stderr.strip():
                    detail += f"; {result.stderr.strip()}"
                if not unchanged:
                    detail += "; validation mode unexpectedly changed the session"
                if not response_valid:
                    detail += "; invalid success response"
            except (OSError, subprocess.SubprocessError, ValueError) as error:
                detail = str(error)
            failures.append(name)
            print(f"FAIL {name}: {detail}")

        def settings_change(**values):
            return lambda request: request["settings"].update(values)

        def address_change(index, address):
            return lambda request: request["settings"]["exits"][index].update(address=address)

        def unconfigured(request):
            request["settings"]["gateway"] = ""
            for item in request["settings"]["exits"]:
                item["addressMode"] = "manual"
                item["address"] = ""

        def automatic(request):
            request["settings"]["exits"][0]["addressMode"] = "automatic"
            request["settings"]["exits"][0]["address"] = ""

        def automatic_subnet(request, mask, count=1):
            request["settings"]["netmask"] = mask
            request["settings"]["exits"] = [
                {"index": index, "isEnabled": True, "addressMode": "automatic", "address": ""}
                for index in range(count)
            ]

        def profile_exits(request, mode, count):
            request["settings"]["aggregationMode"] = mode
            request["settings"]["exits"] = [
                {"index": index, "isEnabled": True, "addressMode": "manual", "address": f"192.0.2.{20 + index}"}
                for index in range(count)
            ]

        def linked_request(session, request_path, *, symbolic):
            target = session / "request-target.json"
            request_path.rename(target)
            if symbolic:
                request_path.symlink_to(target)
            else:
                os.link(target, request_path)

        def directory_request(_session, request_path):
            request_path.unlink()
            request_path.mkdir(mode=0o700)

        def fifo_request(_session, request_path):
            request_path.unlink()
            os.mkfifo(request_path, mode=0o600)

        def linked_session(session):
            alias = root / f"alias-{session.name}"
            alias.symlink_to(session, target_is_directory=True)
            return str(alias)

        def pf_command(session, _request, *, text=None, mode=0o600, kind="regular"):
            path = session / "pf-command.json"
            value = text if text is not None else json.dumps({"id": str(uuid.uuid4()), "action": "start", "targetAddress": "1.1.1.1"})
            if kind == "directory":
                path.mkdir(mode=0o700)
            elif kind == "fifo":
                os.mkfifo(path, mode=0o600)
            else:
                path.write_text(value)
                path.chmod(mode)
                if kind in ("symlink", "hardlink"):
                    other = session / "pf-command-target.json"
                    path.rename(other)
                    if kind == "symlink":
                        path.symlink_to(other)
                    else:
                        os.link(other, path)

        check("valid PF start IPC", mutate=pf_command, expect_valid=True)
        check("valid PF stop IPC", mutate=lambda *paths: pf_command(*paths, text=json.dumps({"id": str(uuid.uuid4()), "action": "stop"})), expect_valid=True)
        check("PF IPC permission", mutate=lambda *paths: pf_command(*paths, mode=0o644))
        check("PF IPC symlink", mutate=lambda *paths: pf_command(*paths, kind="symlink"))
        check("PF IPC hardlink", mutate=lambda *paths: pf_command(*paths, kind="hardlink"))
        check("PF IPC directory", mutate=lambda *paths: pf_command(*paths, kind="directory"))
        check("PF IPC FIFO", mutate=lambda *paths: pf_command(*paths, kind="fifo"))
        check("PF IPC oversized", mutate=lambda *paths: pf_command(*paths, text=" " * 4097))
        check("PF IPC malformed JSON", mutate=lambda *paths: pf_command(*paths, text="{"))
        check("PF IPC invalid action", mutate=lambda *paths: pf_command(*paths, text=json.dumps({"id": str(uuid.uuid4()), "action": "shell"})))
        check("PF IPC invalid UUID", mutate=lambda *paths: pf_command(*paths, text=json.dumps({"id": "../com.apple", "action": "stop"})))
        check("valid ten static exits", expect_valid=True)
        # An absent mode remains a valid legacy request and decodes as standard.
        for mode, limit in profile_limits:
            check(f"{mode} permits {limit} exits",
                  lambda request, mode=mode, limit=limit: profile_exits(request, mode, limit), expect_valid=True)
            check(f"{mode} rejects {limit + 1} exits",
                  lambda request, mode=mode, limit=limit: profile_exits(request, mode, limit + 1))
        check("unknown aggregation mode", settings_change(aggregationMode="turbo"))
        check("invalid aggregation mode type", settings_change(aggregationMode=128))
        check("standard cannot retain an aggressive 128-exit plan",
              lambda request: profile_exits(request, "standard", 128))
        check("low-power cannot retain a standard 32-exit plan",
              lambda request: profile_exits(request, "lowPower", 32))
        check("ten unconfigured exits without gateway", unconfigured, expect_valid=True)
        check("automatic address mode", automatic, expect_valid=True)
        check("automatic slash22", lambda request: automatic_subnet(request, "255.255.252.0"), expect_valid=True)
        check("automatic slash21 is too large", lambda request: automatic_subnet(request, "255.255.248.0"))
        check("automatic slash30 with one exit", lambda request: automatic_subnet(request, "255.255.255.252"), expect_valid=True)
        check("automatic slash30 has insufficient addresses", lambda request: automatic_subnet(request, "255.255.255.252", count=2))
        check("only one enabled exit", lambda request: [item.update(isEnabled=False) for item in request["settings"]["exits"][1:]], expect_valid=True)
        check("disabled address is ignored", lambda request: request["settings"]["exits"][9].update(isEnabled=False, address="not-an-address"), expect_valid=True)
        check("interface argument injection", settings_change(physicalInterface="en16; /bin/echo injected"))
        check("non-ethernet interface", settings_change(physicalInterface="lo0"))
        check("missing settings", lambda request: request.pop("settings"))
        check("null settings", lambda request: request.update(settings=None))
        check("zero exits", lambda request: request["settings"].update(exits=[]))
        check("single exit", lambda request: request["settings"].update(exits=[request["settings"]["exits"][0]]), expect_valid=True)
        check("legacy request still enforces standard 32-exit maximum",
              lambda request: request["settings"].update(exits=[{"index": index, "isEnabled": True, "addressMode": "manual", "address": ""} for index in range(33)]))
        check("duplicate exit index", lambda request: request["settings"]["exits"][1].update(index=0))
        check("negative exit index", lambda request: request["settings"]["exits"][0].update(index=-1))
        check("out-of-order exits", lambda request: request["settings"]["exits"].reverse())
        check("all exits disabled", lambda request: [item.update(isEnabled=False) for item in request["settings"]["exits"]])
        check("malformed IPv4", address_change(0, "192.0.2.999"))
        check("IPv4 with leading zero", address_change(0, "192.000.2.20"))
        check("duplicate IPv4 addresses", address_change(1, "192.0.2.20"))
        check("network address", address_change(0, "192.0.2.0"))
        check("broadcast address", address_change(0, "192.0.2.255"))
        check("address equals gateway", address_change(0, "192.0.2.1"))
        check("address in a different subnet", address_change(0, "192.0.3.20"))
        check("loopback address", address_change(0, "127.0.0.20"))
        check("multicast address", address_change(0, "224.0.0.20"))
        check("link-local address", address_change(0, "169.254.2.20"))
        check("automatic address must be empty", lambda request: (request["settings"]["exits"][0].update(addressMode="automatic", address="192.0.2.20")))
        check("missing gateway for static exits", settings_change(gateway=""))
        check("gateway in a different subnet", settings_change(gateway="192.0.3.1"))
        check("gateway is network address", settings_change(gateway="192.0.2.0"))
        check("gateway is broadcast address", settings_change(gateway="192.0.2.255"))
        check("noncontiguous netmask", settings_change(netmask="255.0.255.0"))
        check("zero netmask", settings_change(netmask="0.0.0.0"))
        check("slash31 netmask", settings_change(netmask="255.255.255.254"))
        check("slash32 netmask", settings_change(netmask="255.255.255.255"))
        check("negative ownerPID", lambda request: request.update(ownerPID=-1))
        check("zero ownerPID", lambda request: request.update(ownerPID=0))
        check("system ownerPID", lambda request: request.update(ownerPID=1))
        check("ownerPID out of Int32 range", lambda request: request.update(ownerPID=2**31))
        check("missing ownerPID", lambda request: request.pop("ownerPID"))
        # Owner identity and liveness are verified immediately before real mode;
        # read-only request validation only checks the representable PID range.
        check("owner liveness is deferred to actual start", lambda request: request.update(ownerPID=2_000_000_000), expect_valid=True)
        check("invalid root uid argument", uid=0)
        check("insecure session permissions", mutate=lambda session, _: session.chmod(0o755))
        check("insecure request permissions", mutate=lambda _, request: request.chmod(0o644))
        check("incorrect request mode", mutate=lambda _, request: request.chmod(0o400))
        check("request symlink", mutate=lambda *paths: linked_request(*paths, symbolic=True))
        check("request hardlink", mutate=lambda *paths: linked_request(*paths, symbolic=False))
        check("request is a directory", mutate=directory_request)
        check("request is a FIFO", mutate=fifo_request)
        check("missing request", mutate=lambda _, request: request.unlink())
        check("session symlink", session_argument=linked_session)
        check("session with relative path component", session_argument=lambda session: str(session) + "/.")
        check("invalid JSON", mutate=lambda _, request: request.write_text("{", encoding="utf-8"))
        check("oversized request", mutate=lambda _, request: request.write_bytes(request.read_bytes() + b" " * 65_536))

    print(f"\n{passed} passed; {len(failures)} failed. No network configuration was changed.")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
