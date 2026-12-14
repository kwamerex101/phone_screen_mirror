"""adb backend core for the iMirror Android tools. Standard library only.

Safety rules:
- Loopback only. adb talks to a local adb server, and the server may only be
  reached on this machine. `check_adb_env_local` rejects ADB_SERVER_SOCKET and
  ANDROID_ADB_SERVER_ADDRESS values that point off-box, and `Adb.select_serial`
  rejects network serials (`host:port`) unless the host is loopback.
- No host shell. adb is always spawned with an argv list. Anything that reaches
  the device shell goes through `Adb.shell` / `Adb.exec_out`, which `shlex.quote`
  every argument after the command name. The command name is a literal chosen
  by our own code, never user input.

`AndroidError.kind` uses the same strings as `imirror_mcp.ErrorKind`; this
module does not import imirror_mcp, to avoid an import cycle.
"""
from __future__ import annotations

import ipaddress
import os
import re
import shlex
import shutil
import subprocess
from typing import Callable, Mapping

TIMEOUT_PROBE = 5
TIMEOUT_INTERACT = 15
TIMEOUT_TREE = 30

_KINDS = frozenset({"validation", "not_found", "unreachable", "timeout", "unsupported"})

FIXED_ADB_PATHS: tuple[str, ...] = (
    "/opt/homebrew/bin/adb",
    "/usr/local/bin/adb",
    "~/Library/Android/sdk/platform-tools/adb",
)

_ADB_MISSING_HINT = (
    "adb not found. Install it with `brew install --cask android-platform-tools`, "
    "or set IMIRROR_ADB to the full path of the adb binary."
)

_PACKAGE_RE = re.compile(r"[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+")
_SERIAL_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:\-]*")
# Device-level adb failures only. Shell-command errors such as
# "sh: foo: inaccessible or not found" must not match.
_DEVICE_ERROR_RE = re.compile(
    r"error: device .* not found|device offline|no devices/emulators found|unauthorized",
    re.IGNORECASE)


class AndroidError(RuntimeError):
    """A failure with a machine-readable `kind` (see imirror_mcp.ErrorKind)."""

    def __init__(self, message: str, *, kind: str):
        if kind not in _KINDS:
            raise ValueError(f"unknown AndroidError kind: {kind!r}")
        super().__init__(message)
        self.kind = kind


Runner = Callable[[list[str], float], bytes]


def subprocess_runner(argv: list[str], timeout: float) -> bytes:
    """Run argv (no shell) and return stdout; map failures to AndroidError."""
    try:
        # stdin=DEVNULL: adb shell/exec-out forward stdin to the device, and ours
        # is the MCP JSON-RPC stream.
        proc = subprocess.run(argv, capture_output=True, timeout=timeout,
                              stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        raise AndroidError(f"adb timed out after {timeout}s: {' '.join(argv[1:3])}",
                           kind="timeout") from None
    except FileNotFoundError:
        raise AndroidError(_ADB_MISSING_HINT, kind="unreachable") from None
    if proc.returncode != 0:
        stderr = proc.stderr.decode("utf-8", "replace").strip()
        kind = "unreachable" if _DEVICE_ERROR_RE.search(stderr) else "validation"
        raise AndroidError(f"adb failed (exit {proc.returncode}): {stderr}", kind=kind)
    return proc.stdout


def find_adb(
    env: Mapping[str, str],
    which: Callable[[str], str | None] = shutil.which,
    is_file: Callable[[str], bool] = os.path.isfile,
    home: str | None = None,
) -> str:
    """Locate adb: IMIRROR_ADB, then PATH, then well-known install paths."""
    override = env.get("IMIRROR_ADB")
    if override and is_file(override):
        return override
    on_path = which("adb")
    if on_path:
        return on_path
    home_dir = home if home is not None else os.path.expanduser("~")
    for fixed in FIXED_ADB_PATHS:
        candidate = home_dir + fixed[1:] if fixed.startswith("~") else fixed
        if is_file(candidate):
            return candidate
    raise AndroidError(_ADB_MISSING_HINT, kind="unreachable")


def _is_loopback_host(host: str) -> bool:
    if host == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def check_adb_env_local(env: Mapping[str, str]) -> None:
    """Refuse an environment that would send adb to a non-loopback server."""
    sock = env.get("ADB_SERVER_SOCKET")
    if sock:
        parts = sock.split(":")
        # "tcp:host:port" or "tcp:port"; local unix sockets are fine.
        if parts[0] == "tcp":
            host = parts[1] if len(parts) >= 3 else "localhost"
            if not _is_loopback_host(host):
                raise AndroidError(
                    f"ADB_SERVER_SOCKET points off-box ({sock!r}); only loopback is allowed.",
                    kind="validation")
        elif not sock.startswith("local"):
            raise AndroidError(
                f"ADB_SERVER_SOCKET has an unsupported form ({sock!r}); only loopback is allowed.",
                kind="validation")
    addr = env.get("ANDROID_ADB_SERVER_ADDRESS")
    if addr and not _is_loopback_host(addr):
        raise AndroidError(
            f"ANDROID_ADB_SERVER_ADDRESS points off-box ({addr!r}); only loopback is allowed.",
            kind="validation")


def parse_devices(text: str) -> list[tuple[str, str]]:
    """Parse `adb devices` (or `-l`) output into (serial, state) pairs."""
    out: list[tuple[str, str]] = []
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("*") or line.startswith("List of devices"):
            continue
        fields = line.split()
        if len(fields) >= 2:
            out.append((fields[0], fields[1]))
    return out


def validate_package(pkg: str) -> str:
    """Return pkg if it looks like an Android package name, else raise."""
    if not isinstance(pkg, str) or not _PACKAGE_RE.fullmatch(pkg):
        raise AndroidError(
            f"Invalid package name {pkg!r}; expected a dotted name like com.android.settings.",
            kind="validation")
    return pkg


def _validate_serial(serial: str) -> str:
    if "._adb-tls-" in serial or serial.endswith("._tcp"):
        raise AndroidError(
            f"Serial {serial!r} is a wireless debugging (mDNS) device; wireless "
            "debugging is not supported in this phase. Connect by USB.",
            kind="validation")
    if serial.startswith("["):
        raise AndroidError(
            f"Serial {serial!r} uses an IPv6 address; IPv6 serials are not supported.",
            kind="validation")
    if not _SERIAL_RE.fullmatch(serial):
        raise AndroidError(f"Invalid device serial {serial!r}.", kind="validation")
    # A network serial looks like host:port; the host must be loopback.
    if ":" in serial:
        host = serial.rsplit(":", 1)[0]
        if not _is_loopback_host(host):
            raise AndroidError(
                f"Serial {serial!r} is a network device; only loopback is allowed.",
                kind="validation")
    return serial


class Adb:
    """Thin argv builder over an injectable runner, pinned to one device."""

    def __init__(self, adb_path: str, runner: Runner, serial: str | None = None):
        self.adb_path = adb_path
        self.runner = runner
        self.serial = _validate_serial(serial) if serial is not None else None

    def host(self, *args: str, timeout: float) -> bytes:
        """Run a host-side adb command (no -s)."""
        return self.runner([self.adb_path, *args], timeout)

    def _device_cmd(self, subcommand: str, args: tuple[str, ...], timeout: float) -> bytes:
        if self.serial is None:
            raise AndroidError("No device selected; call select_serial first.",
                               kind="validation")
        # args[0] is a literal command name from our code; the rest is quoted.
        command = " ".join([args[0], *(shlex.quote(a) for a in args[1:])]) if args else ""
        return self.runner([self.adb_path, "-s", self.serial, subcommand, command], timeout)

    def shell(self, *args: str, timeout: float) -> bytes:
        return self._device_cmd("shell", args, timeout)

    def exec_out(self, *args: str, timeout: float) -> bytes:
        return self._device_cmd("exec-out", args, timeout)

    def select_serial(self, explicit: str | None) -> str:
        """Pick and pin the target device; later calls reuse the pin."""
        if explicit:
            self.serial = _validate_serial(explicit)
            return self.serial
        if self.serial:
            return self.serial
        devices = parse_devices(
            self.host("devices", timeout=TIMEOUT_PROBE).decode("utf-8", "replace"))
        ready = [s for s, state in devices if state == "device"]
        if len(ready) == 1:
            self.serial = _validate_serial(ready[0])
            return self.serial
        if len(ready) > 1:
            raise AndroidError(
                f"Several Android devices are connected ({', '.join(ready)}). "
                "Set IMIRROR_ANDROID_SERIAL to choose one.", kind="validation")
        if any(state == "unauthorized" for _, state in devices):
            raise AndroidError(
                "The device is unauthorized: unlock it and accept the USB debugging prompt.",
                kind="unreachable")
        if devices:
            states = ", ".join(f"{s} ({st})" for s, st in devices)
            raise AndroidError(f"No Android device is ready: {states}.", kind="unreachable")
        raise AndroidError(
            "No Android device found. Connect it by USB and enable USB debugging.",
            kind="not_found")
