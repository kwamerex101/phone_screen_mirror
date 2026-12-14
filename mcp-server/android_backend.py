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
import xml.etree.ElementTree as ET
from typing import Any, Callable, Mapping

TIMEOUT_PROBE = 5
TIMEOUT_INTERACT = 15
TIMEOUT_TREE = 30

# Per-process path so two server processes sharing one phone do not clobber each
# other's dump.
_DUMP_PATH = f"/data/local/tmp/imirror_dump_{os.getpid()}.xml"
_MAX_URL_LEN = 2000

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
    r"error: device .* not found|device offline|no devices/emulators found|unauthorized"
    r"|error: closed|cannot connect to daemon",
    re.IGNORECASE)


class AndroidError(RuntimeError):
    """A failure with a machine-readable `kind` (see imirror_mcp.ErrorKind)."""

    def __init__(self, message: str, *, kind: str):
        if kind not in _KINDS:
            raise ValueError(f"unknown AndroidError kind: {kind!r}")
        super().__init__(message)
        self.kind = kind


Runner = Callable[[list[str], float], bytes]


def _describe_argv(argv: list[str]) -> str:
    """Name the adb subcommand for messages, e.g. "shell uiautomator". Never the serial."""
    rest = argv[1:]
    if rest[:1] == ["-s"]:
        rest = rest[2:]
    if not rest:
        return "adb"
    if rest[0] in ("shell", "exec-out") and len(rest) > 1 and rest[1].split():
        return f"{rest[0]} {rest[1].split()[0]}"
    return rest[0]


def subprocess_runner(argv: list[str], timeout: float) -> bytes:
    """Run argv (no shell) and return stdout; map failures to AndroidError."""
    try:
        # stdin=DEVNULL: adb shell/exec-out forward stdin to the device, and ours
        # is the MCP JSON-RPC stream.
        proc = subprocess.run(argv, capture_output=True, timeout=timeout,
                              stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        raise AndroidError(f"adb timed out after {timeout}s: {_describe_argv(argv)}",
                           kind="timeout") from None
    except FileNotFoundError:
        raise AndroidError(_ADB_MISSING_HINT, kind="unreachable") from None
    except OSError as e:
        raise AndroidError(f"Could not run adb ({e.__class__.__name__}: {e}). "
                           + _ADB_MISSING_HINT, kind="unreachable") from None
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

    def _run(self, argv: list[str], timeout: float) -> bytes:
        """Run argv; replace the device serial with <serial> in any AndroidError, so
        it never reaches tool output, steps.jsonl or report.html."""
        try:
            return self.runner(argv, timeout)
        except AndroidError as e:
            if self.serial and self.serial in str(e):
                raise AndroidError(str(e).replace(self.serial, "<serial>"),
                                   kind=e.kind) from None
            raise

    def _scrub(self, text: str) -> str:
        return text.replace(self.serial, "<serial>") if self.serial else text

    def host(self, *args: str, timeout: float) -> bytes:
        """Run a host-side adb command (no -s)."""
        return self._run([self.adb_path, *args], timeout)

    def _device_cmd(self, subcommand: str, args: tuple[str, ...], timeout: float) -> bytes:
        if self.serial is None:
            raise AndroidError("No device selected; call select_serial first.",
                               kind="validation")
        # args[0] is a literal command name from our code; the rest is quoted.
        command = " ".join([args[0], *(shlex.quote(a) for a in args[1:])]) if args else ""
        return self._run([self.adb_path, "-s", self.serial, subcommand, command], timeout)

    def shell(self, *args: str, timeout: float) -> bytes:
        return self._device_cmd("shell", args, timeout)

    def exec_out(self, *args: str, timeout: float) -> bytes:
        return self._device_cmd("exec-out", args, timeout)

    # ---- device operations -------------------------------------------------

    KEYCODES: dict[str, int] = {
        "home": 3, "back": 4, "volumeUp": 24, "volumeDown": 25,
        "power": 26, "enter": 66, "appSwitch": 187,
    }

    def device_info(self) -> dict[str, str | None]:
        """Model, manufacturer, Android release and SDK level from one getprop call."""
        props = parse_getprop(
            self.shell("getprop", timeout=TIMEOUT_PROBE).decode("utf-8", "replace"))
        return {
            "model": props.get("ro.product.model"),
            "manufacturer": props.get("ro.product.manufacturer"),
            "android": props.get("ro.build.version.release"),
            "sdk": props.get("ro.build.version.sdk"),
        }

    def rotation(self) -> int:
        out = self.shell("dumpsys", "display", timeout=TIMEOUT_PROBE)
        return parse_rotation(out.decode("utf-8", "replace"))

    def screen_size(self) -> tuple[int, int]:
        """Screen (width, height) in pixels, as the user currently sees it."""
        out = self.shell("wm", "size", timeout=TIMEOUT_PROBE).decode("utf-8", "replace")
        return oriented_size(parse_wm_size(out), self.rotation())

    def screenshot_png(self) -> bytes:
        return self.exec_out("screencap", "-p", timeout=TIMEOUT_TREE)

    def screen_state(self) -> str:
        """"awake", "asleep" or "locked" (keyguard showing), from `dumpsys power` and
        `dumpsys window`. Unreadable output counts as awake."""
        power = self.shell("dumpsys", "power", timeout=TIMEOUT_PROBE).decode("utf-8", "replace")
        if not parse_awake(power):
            return "asleep"
        window = self.shell("dumpsys", "window", timeout=TIMEOUT_PROBE).decode("utf-8", "replace")
        return "locked" if parse_keyguard_showing(window) else "awake"

    def dump_tree_xml(self) -> str:
        """Dump the UI hierarchy via uiautomator, retrying once on an idle-state failure."""
        detail = ""
        for _ in range(2):
            xml = ""
            try:
                dumped = self.shell("uiautomator", "dump", _DUMP_PATH,
                                    timeout=TIMEOUT_TREE).decode("utf-8", "replace")
                detail = dumped
                # Only the dump command's own output is checked for the idle-state
                # failure; node text inside the XML may contain the same phrase.
                if "could not get idle state" not in dumped:
                    xml = self.exec_out("cat", _DUMP_PATH,
                                        timeout=TIMEOUT_TREE).decode("utf-8", "replace")
            except AndroidError as e:
                # A non-zero exit from the dump or cat is a failed attempt, not fatal.
                if e.kind != "validation":
                    raise
                detail = str(e)
            finally:
                try:
                    self.shell("rm", "-f", _DUMP_PATH, timeout=TIMEOUT_INTERACT)
                except AndroidError:
                    pass  # best-effort cleanup must not mask the real result
            if "<hierarchy" in xml:
                return xml
        try:
            state = self.screen_state()
        except AndroidError:
            state = "awake"  # the diagnosis is best effort; fall back to the timeout
        if state != "awake":
            raise AndroidError(
                f"The phone screen is {'off' if state == 'asleep' else 'locked'}: wake and "
                "unlock the phone, then try again.", kind="unreachable")
        detail = " ".join(self._scrub(detail).split())[:300]
        raise AndroidError(
            "uiautomator could not read the screen (device never went idle). Turn off "
            "animations in Developer options (Window, Transition and Animator duration "
            "scale) and try again."
            + (f" Last output: {detail}" if detail else ""), kind="timeout")

    def tap(self, x: float, y: float) -> None:
        self.shell("input", "tap", str(round(x)), str(round(y)), timeout=TIMEOUT_INTERACT)

    def swipe(self, x1: float, y1: float, x2: float, y2: float, duration_ms: int) -> None:
        self.shell("input", "swipe", str(round(x1)), str(round(y1)), str(round(x2)),
                   str(round(y2)), str(max(1, round(duration_ms))), timeout=TIMEOUT_INTERACT)

    def keyevent(self, name: str) -> None:
        code = self.KEYCODES.get(name)
        if code is None:
            raise AndroidError(
                f"Unknown key {name!r}; allowed: {', '.join(self.KEYCODES)}.",
                kind="validation")
        self.shell("input", "keyevent", str(code), timeout=TIMEOUT_INTERACT)

    @staticmethod
    def escape_input_text(text: str) -> str:
        """Prepare text for `input text`: ASCII only, spaces become %s.

        The result is quoted by `Adb.shell`, so no shell escaping happens here.
        """
        if not text:
            raise AndroidError("Text to type must not be empty.", kind="validation")
        for ch in text:
            if ord(ch) < 32 or ord(ch) > 126:
                raise AndroidError(
                    "Only printable ASCII can be typed on Android for now; Unicode typing "
                    "arrives in a later phase. Newlines and tabs are not supported.",
                    kind="validation")
        return text.replace(" ", "%s")

    def input_text(self, text: str) -> None:
        """Type text. `input text` turns every literal "%s" into a space and has no
        escape, so text is split between the "%" and the "s" of each literal "%s" and
        sent as consecutive calls. A trailing "%" in a chunk types a plain "%"."""
        chunks: list[str] = []
        rest = text
        while True:
            i = rest.find("%s")
            if i < 0:
                chunks.append(rest)
                break
            chunks.append(rest[:i + 1])
            rest = rest[i + 1:]
        escaped = [self.escape_input_text(c) for c in chunks]  # validate all before typing
        for chunk in escaped:
            self.shell("input", "text", chunk, timeout=TIMEOUT_INTERACT)

    def launch(self, pkg: str) -> None:
        validate_package(pkg)
        self.shell("monkey", "-p", pkg, "-c", "android.intent.category.LAUNCHER", "1",
                   timeout=TIMEOUT_INTERACT)

    def force_stop(self, pkg: str) -> None:
        validate_package(pkg)
        self.shell("am", "force-stop", pkg, timeout=TIMEOUT_INTERACT)

    def app_state(self, pkg: str) -> str:
        """One of not-installed, not-running, background, foreground."""
        validate_package(pkg)
        try:
            path = self.shell("pm", "path", pkg, timeout=TIMEOUT_PROBE)
        except AndroidError as e:
            if e.kind != "validation":
                raise
            return "not-installed"
        if not path.strip():
            return "not-installed"
        try:
            pid = self.shell("pidof", pkg, timeout=TIMEOUT_PROBE)
        except AndroidError as e:
            if e.kind != "validation":
                raise
            return "not-running"
        if not pid.strip():
            return "not-running"
        window = self.shell("dumpsys", "window", timeout=TIMEOUT_PROBE)
        focused = parse_focused_package(window.decode("utf-8", "replace"))
        return "foreground" if focused == pkg else "background"

    def open_url(self, url: str) -> None:
        if not url or any(c.isspace() for c in url):
            raise AndroidError("URL must be non-empty and contain no whitespace.",
                               kind="validation")
        if len(url) > _MAX_URL_LEN:
            raise AndroidError(f"URL is longer than {_MAX_URL_LEN} characters.",
                               kind="validation")
        self.shell("am", "start", "-a", "android.intent.action.VIEW", "-d", url,
                   timeout=TIMEOUT_INTERACT)

    def install(self, path: str) -> None:
        if not path.lower().endswith(".apk") or not os.path.isfile(path):
            raise AndroidError(f"{path!r} is not an existing .apk file.", kind="validation")
        if self.serial is None:
            raise AndroidError("No device selected; call select_serial first.",
                               kind="validation")
        self.host("-s", self.serial, "install", "-r", path, timeout=TIMEOUT_TREE)

    def auto_rotate(self) -> bool:
        """True when the device rotates with its sensor (accelerometer_rotation is 1)."""
        out = self.shell("settings", "get", "system", "accelerometer_rotation",
                         timeout=TIMEOUT_PROBE)
        return out.decode("utf-8", "replace").strip() == "1"

    def set_orientation(self, value: str) -> None:
        value = value.upper() if isinstance(value, str) else value
        if value == "AUTO":
            self.shell("settings", "put", "system", "accelerometer_rotation", "1",
                       timeout=TIMEOUT_INTERACT)
            return
        rotation = {"PORTRAIT": "0", "LANDSCAPE": "1"}.get(value)
        if rotation is None:
            raise AndroidError(
                "Orientation must be PORTRAIT, LANDSCAPE or AUTO.", kind="validation")
        self.shell("settings", "put", "system", "accelerometer_rotation", "0",
                   timeout=TIMEOUT_INTERACT)
        self.shell("settings", "put", "system", "user_rotation", rotation,
                   timeout=TIMEOUT_INTERACT)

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


# ---- parsers for adb output ----------------------------------------------------

_WM_SIZE_RE = re.compile(r"(Physical|Override) size:\s*(\d+)x(\d+)")
_ORIENTATION_RE = re.compile(r"mCurrentOrientation=(\d+)")
_FOCUS_PKG_RE = re.compile(r"([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+)/")
_GETPROP_RE = re.compile(r"^\[(.+?)\]: \[(.*)\]$")
_BOUNDS_RE = re.compile(r"\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]")


def parse_wm_size(text: str) -> tuple[int, int]:
    """Parse `wm size` into (width, height). An override wins over the physical size."""
    found: dict[str, tuple[int, int]] = {}
    for kind, w, h in _WM_SIZE_RE.findall(text):
        found[kind] = (int(w), int(h))
    size = found.get("Override") or found.get("Physical")
    if size is None:
        raise AndroidError(f"Could not read the screen size from `wm size` output: {text[:200]!r}",
                           kind="validation")
    return size


def parse_rotation(text: str) -> int:
    """Rotation (0 to 3) from `dumpsys display`'s first mCurrentOrientation field.

    The DisplayDeviceInfo `rotation` field is the physical panel and never changes,
    so it is not used. A missing or out-of-range value reads as 0.
    """
    m = _ORIENTATION_RE.search(text)
    if not m:
        return 0
    value = int(m.group(1))
    return value if 0 <= value <= 3 else 0


def oriented_size(size: tuple[int, int], rotation: int) -> tuple[int, int]:
    """Swap a portrait-natural (width, height) for the 90 and 270 degree rotations."""
    w, h = size
    return (h, w) if rotation % 2 == 1 else (w, h)


def parse_focused_package(text: str) -> str | None:
    """Package of the focused window from `dumpsys window` (mCurrentFocus, then mFocusedApp)."""
    for field in ("mCurrentFocus", "mFocusedApp"):
        for line in text.splitlines():
            if field + "=" not in line:
                continue
            m = _FOCUS_PKG_RE.search(line.split(field + "=", 1)[1])
            if m:
                return m.group(1)
    return None


_WAKEFULNESS_RE = re.compile(r"\bmWakefulness=(\w+)")
_KEYGUARD_RE = re.compile(r"\b(?:isKeyguardShowing|mShowingLockscreen)=(true|false)")


def parse_awake(text: str) -> bool:
    """False only when `dumpsys power` reports a wakefulness other than Awake.
    A missing or unreadable field reads as awake."""
    m = _WAKEFULNESS_RE.search(text)
    return m is None or m.group(1) == "Awake"


def parse_keyguard_showing(text: str) -> bool:
    """True when `dumpsys window` says the keyguard (lock screen) is showing."""
    return any(v == "true" for v in _KEYGUARD_RE.findall(text))


def parse_getprop(text: str) -> dict[str, str]:
    """Parse `getprop` lines of the form `[key]: [value]` into a dict."""
    props: dict[str, str] = {}
    for line in text.splitlines():
        m = _GETPROP_RE.match(line.strip())
        if m:
            props[m.group(1)] = m.group(2)
    return props


def _ui_bool(value: str | None, default: bool | None) -> bool | None:
    if value is None:
        return default
    low = value.strip().lower()
    if low in ("true", "1"):
        return True
    if low in ("false", "0"):
        return False
    return default


def _ui_rect(bounds: str | None) -> tuple[float, float, float, float] | None:
    m = _BOUNDS_RE.fullmatch((bounds or "").strip())
    if not m:
        return None
    x1, y1, x2, y2 = (float(g) for g in m.groups())
    return (x1, y1, x2 - x1, y2 - y1)


def _norm_ui_node(el: ET.Element) -> dict[str, Any]:
    a = el.attrib
    if el.tag == "hierarchy":
        node_type = "Hierarchy"
    else:
        node_type = (a.get("class") or "").rsplit(".", 1)[-1] or "Other"
    text = a.get("text") or None
    resource_id = a.get("resource-id") or None
    name = resource_id.split(":id/", 1)[-1] if resource_id else None
    return {
        "type": node_type,
        "label": a.get("content-desc") or text,
        "name": name,
        "value": text,
        "identifier": resource_id,
        "enabled": _ui_bool(a.get("enabled"), None),
        "visible": _ui_bool(a.get("visible-to-user"), True),
        "hittable": _ui_bool(a.get("clickable"), None),
        "rect": _ui_rect(a.get("bounds")),
        "package": a.get("package") or None,
        "children": [_norm_ui_node(c) for c in el],
    }


def parse_uiautomator_xml(xml: str) -> dict[str, Any]:
    """Normalize a `uiautomator dump` into the tree shape imirror_mcp renders.

    Same keys as `imirror_mcp._norm_source_xml`, plus `package` (used for
    system-dialog detection). Text before the XML (uiautomator prints a status
    line on some builds) is skipped.
    """
    start = xml.find("<?xml")
    if start < 0:
        start = xml.find("<hierarchy")
    try:
        root = ET.fromstring(xml[start:] if start >= 0 else xml)
    except ET.ParseError as e:
        raise AndroidError(f"Could not parse the uiautomator dump: {e}", kind="validation") from None
    return _norm_ui_node(root)
