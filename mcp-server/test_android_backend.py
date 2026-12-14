"""Unit tests for android_backend. No phone, adb or network needed."""
from __future__ import annotations

import importlib
import pathlib
import shlex
import subprocess
import sys

import pytest

import android_backend as ab


FIXTURES = pathlib.Path(__file__).parent / "fixtures" / "android"


def fixture_text(name: str) -> str:
    return (FIXTURES / name).read_text(encoding="utf-8")


@pytest.fixture()
def imod(monkeypatch):
    """Fresh imirror_mcp on a loopback target, as in test_imirror_mcp.py."""
    monkeypatch.setenv("IMIRROR_WDA", "http://127.0.0.1:8100")
    monkeypatch.delenv("IMIRROR_TARGET", raising=False)
    sys.modules.pop("imirror_mcp", None)
    return importlib.import_module("imirror_mcp")


class FakeRunner:
    """Records argv and returns canned bytes keyed by a substring of the joined argv."""

    def __init__(self, replies: dict[str, bytes] | None = None):
        self.replies = replies or {}
        self.calls: list[list[str]] = []

    def __call__(self, argv: list[str], timeout: float) -> bytes:
        self.calls.append(argv)
        joined = " ".join(argv)
        for key, out in self.replies.items():
            if key in joined:
                return out
        return b""


def devices_reply(*lines: str) -> dict[str, bytes]:
    text = "List of devices attached\n" + "".join(l + "\n" for l in lines) + "\n"
    return {"devices": text.encode()}


# ---- find_adb ----

def test_find_adb_prefers_env():
    got = ab.find_adb({"IMIRROR_ADB": "/x/adb"}, which=lambda _: None,
                      is_file=lambda p: p == "/x/adb", home="/h")
    assert got == "/x/adb"


def test_find_adb_uses_path():
    got = ab.find_adb({}, which=lambda _: "/p/adb", is_file=lambda _: False, home="/h")
    assert got == "/p/adb"


def test_find_adb_fixed_paths_without_path():
    got = ab.find_adb({}, which=lambda _: None,
                      is_file=lambda p: p == "/usr/local/bin/adb", home="/h")
    assert got == "/usr/local/bin/adb"


def test_find_adb_expands_home_in_fixed_paths():
    want = "/h/Library/Android/sdk/platform-tools/adb"
    got = ab.find_adb({}, which=lambda _: None, is_file=lambda p: p == want, home="/h")
    assert got == want


def test_find_adb_missing_hint():
    with pytest.raises(ab.AndroidError) as ei:
        ab.find_adb({}, which=lambda _: None, is_file=lambda _: False, home="/h")
    assert ei.value.kind == "unreachable"
    assert "brew install --cask android-platform-tools" in str(ei.value)
    assert "IMIRROR_ADB" in str(ei.value)


# ---- loopback guard ----

def test_env_rejects_remote_adb_server():
    with pytest.raises(ab.AndroidError) as ei:
        ab.check_adb_env_local({"ADB_SERVER_SOCKET": "tcp:10.0.0.5:5037"})
    assert ei.value.kind == "validation"
    ab.check_adb_env_local({"ADB_SERVER_SOCKET": "tcp:127.0.0.1:5037"})
    ab.check_adb_env_local({"ADB_SERVER_SOCKET": "tcp:localhost:5037"})
    ab.check_adb_env_local({})
    with pytest.raises(ab.AndroidError):
        ab.check_adb_env_local({"ANDROID_ADB_SERVER_ADDRESS": "192.168.1.2"})
    ab.check_adb_env_local({"ANDROID_ADB_SERVER_ADDRESS": "127.0.0.1"})


# ---- parse_devices ----

def test_parse_devices_standard_output():
    text = "List of devices attached\nR5CT00000000\tdevice\n\n"
    assert ab.parse_devices(text) == [("R5CT00000000", "device")]


def test_parse_devices_states_and_long_format():
    text = (
        "* daemon not running; starting now at tcp:5037\n"
        "* daemon started successfully\n"
        "List of devices attached\n"
        "AAA111\tunauthorized usb:1-1 transport_id:1\n"
        "BBB222    offline\n"
        "emulator-5554\tdevice product:sdk model:Pixel\n"
        "\n"
    )
    assert ab.parse_devices(text) == [
        ("AAA111", "unauthorized"), ("BBB222", "offline"), ("emulator-5554", "device")]


# ---- select_serial ----

def make_adb(replies: dict[str, bytes], serial: str | None = None):
    r = FakeRunner(replies)
    return ab.Adb("/adb", r, serial), r


def test_select_serial_single():
    adb, _ = make_adb(devices_reply("R5CT00000000\tdevice"))
    assert adb.select_serial(None) == "R5CT00000000"


def test_select_serial_none():
    adb, _ = make_adb(devices_reply())
    with pytest.raises(ab.AndroidError) as ei:
        adb.select_serial(None)
    assert ei.value.kind == "not_found"
    assert "USB debugging" in str(ei.value)


def test_select_serial_several():
    adb, _ = make_adb(devices_reply("R5CT00000000\tdevice", "emulator-5554\tdevice"))
    with pytest.raises(ab.AndroidError) as ei:
        adb.select_serial(None)
    assert ei.value.kind == "validation"
    msg = str(ei.value)
    assert "R5CT00000000" in msg and "emulator-5554" in msg
    assert "IMIRROR_ANDROID_SERIAL" in msg


def test_select_serial_unauthorized():
    adb, _ = make_adb(devices_reply("R5CT00000000\tunauthorized"))
    with pytest.raises(ab.AndroidError) as ei:
        adb.select_serial(None)
    assert "accept the USB debugging prompt" in str(ei.value)


def test_select_serial_explicit():
    adb, r = make_adb({})
    assert adb.select_serial("R5CT00000000") == "R5CT00000000"
    assert r.calls == []


def test_select_serial_rejects_remote():
    adb, _ = make_adb({})
    with pytest.raises(ab.AndroidError) as ei:
        adb.select_serial("10.0.0.5:5555")
    assert ei.value.kind == "validation"
    assert adb.select_serial("127.0.0.1:5555") == "127.0.0.1:5555"


def test_select_serial_pins():
    adb, r = make_adb(devices_reply("R5CT00000000\tdevice"))
    assert adb.select_serial(None) == "R5CT00000000"
    n = len(r.calls)
    assert adb.select_serial(None) == "R5CT00000000"
    assert len(r.calls) == n


# ---- argv construction ----

def test_shell_quotes_hostile_args():
    adb, r = make_adb({}, serial="R5CT00000000")
    hostile = "a;rm -rf /$(id)`x'"
    adb.shell("input", "text", hostile, timeout=5)
    assert r.calls == [["/adb", "-s", "R5CT00000000", "shell",
                        "input text " + shlex.quote(hostile)]]


def test_exec_out_and_host_argv():
    adb, r = make_adb({}, serial="S1")
    adb.exec_out("screencap", "-p", timeout=5)
    adb.host("devices", timeout=5)
    assert r.calls[0] == ["/adb", "-s", "S1", "exec-out", "screencap -p"]
    assert r.calls[1] == ["/adb", "devices"]


def test_shell_requires_pinned_serial():
    adb, _ = make_adb({})
    with pytest.raises(ab.AndroidError) as ei:
        adb.shell("ls", timeout=5)
    assert ei.value.kind == "validation"


# ---- validate_package ----

def test_validate_package():
    assert ab.validate_package("com.android.settings") == "com.android.settings"
    for bad in ("settings", "com.x;reboot", ""):
        with pytest.raises(ab.AndroidError) as ei:
            ab.validate_package(bad)
        assert ei.value.kind == "validation"


# ---- subprocess_runner ----

def test_runner_maps_timeout(monkeypatch):
    def boom(*a, **k):
        raise subprocess.TimeoutExpired(cmd="adb", timeout=1)
    monkeypatch.setattr(subprocess, "run", boom)
    with pytest.raises(ab.AndroidError) as ei:
        ab.subprocess_runner(["adb", "devices"], 1)
    assert ei.value.kind == "timeout"


def test_runner_maps_device_not_found(monkeypatch):
    def fake(*a, **k):
        return subprocess.CompletedProcess(a[0], 1, b"", b"error: device 'X' not found\n")
    monkeypatch.setattr(subprocess, "run", fake)
    with pytest.raises(ab.AndroidError) as ei:
        ab.subprocess_runner(["adb", "-s", "X", "shell", "ls"], 1)
    assert ei.value.kind == "unreachable"

    def missing(*a, **k):
        raise FileNotFoundError("adb")
    monkeypatch.setattr(subprocess, "run", missing)
    with pytest.raises(ab.AndroidError) as ei:
        ab.subprocess_runner(["adb"], 1)
    assert ei.value.kind == "unreachable"


def test_runner_other_failure_is_validation_and_success_returns_stdout(monkeypatch):
    monkeypatch.setattr(subprocess, "run", lambda *a, **k:
                        subprocess.CompletedProcess(a[0], 1, b"", b"bad thing"))
    with pytest.raises(ab.AndroidError) as ei:
        ab.subprocess_runner(["adb", "x"], 1)
    assert ei.value.kind == "validation" and "bad thing" in str(ei.value)
    monkeypatch.setattr(subprocess, "run", lambda *a, **k:
                        subprocess.CompletedProcess(a[0], 0, b"ok", b""))
    assert ab.subprocess_runner(["adb", "x"], 1) == b"ok"


# ---- review fixes ----

MDNS = "adb-R5CT00000000-AbCdEf._adb-tls-connect._tcp"


def test_select_serial_rejects_mdns_explicit():
    adb, _ = make_adb({})
    with pytest.raises(ab.AndroidError) as ei:
        adb.select_serial(MDNS)
    assert ei.value.kind == "validation"
    assert "wireless debugging is not supported" in str(ei.value)


def test_select_serial_rejects_mdns_autodetect():
    adb, _ = make_adb(devices_reply(MDNS + "\tdevice"))
    with pytest.raises(ab.AndroidError) as ei:
        adb.select_serial(None)
    assert ei.value.kind == "validation"
    assert adb.serial is None


def test_select_serial_ipv6_and_localhost():
    adb, _ = make_adb({})
    with pytest.raises(ab.AndroidError) as ei:
        adb.select_serial("[::1]:5555")
    assert ei.value.kind == "validation" and "IPv6" in str(ei.value)
    assert adb.select_serial("localhost:5555") == "localhost:5555"


def test_adb_init_validates_serial():
    with pytest.raises(ab.AndroidError) as ei:
        ab.Adb("/adb", FakeRunner(), serial="10.0.0.5:5555")
    assert ei.value.kind == "validation"


def test_runner_passes_devnull_stdin(monkeypatch):
    seen = {}

    def fake(*a, **k):
        seen.update(k)
        return subprocess.CompletedProcess(a[0], 0, b"", b"")
    monkeypatch.setattr(subprocess, "run", fake)
    ab.subprocess_runner(["adb", "x"], 1)
    assert seen["stdin"] is subprocess.DEVNULL


def test_runner_shell_command_not_found_is_validation(monkeypatch):
    for msg in (b"sh: foo: inaccessible or not found\n", b"cmd: Can't find service: x not found\n"):
        monkeypatch.setattr(subprocess, "run", lambda *a, m=msg, **k:
                            subprocess.CompletedProcess(a[0], 127, b"", m))
        with pytest.raises(ab.AndroidError) as ei:
            ab.subprocess_runner(["adb", "-s", "S", "shell", "foo"], 1)
        assert ei.value.kind == "validation"
        assert msg.decode().strip() in str(ei.value)


@pytest.mark.parametrize("stderr", [
    b"adb: no devices/emulators found\n",
    b"error: device offline\n",
    b"error: device unauthorized.\n",
    b"error: device 'X' not found\n",
])
def test_runner_device_level_errors_are_unreachable(monkeypatch, stderr):
    monkeypatch.setattr(subprocess, "run", lambda *a, **k:
                        subprocess.CompletedProcess(a[0], 1, b"", stderr))
    with pytest.raises(ab.AndroidError) as ei:
        ab.subprocess_runner(["adb", "x"], 1)
    assert ei.value.kind == "unreachable"


def test_validate_package_allows_digit_leading_segment():
    assert ab.validate_package("com.foo.2fa") == "com.foo.2fa"


# ---- Task 3: parsers ---------------------------------------------------------

def _walk(node):
    yield node
    for c in node["children"]:
        yield from _walk(c)


def test_parse_devices_fixture():
    assert ab.parse_devices(fixture_text("devices.txt")) == [("R5CT00000000", "device")]


def test_parse_wm_size_physical():
    assert ab.parse_wm_size(fixture_text("wm_size.txt")) == (1080, 2340)


def test_parse_wm_size_override_wins():
    assert ab.parse_wm_size(fixture_text("wm_size_override.txt")) == (720, 1560)


def test_parse_wm_size_rejects_garbage():
    with pytest.raises(ab.AndroidError) as ei:
        ab.parse_wm_size("not a size")
    assert ei.value.kind == "validation"


def test_parse_rotation_fixture():
    assert ab.parse_rotation(fixture_text("dumpsys_display.txt")) == 0
    assert ab.parse_rotation(fixture_text("dumpsys_display_landscape.txt")) == 1


def test_parse_rotation_missing_field_defaults_to_zero():
    assert ab.parse_rotation("nothing useful") == 0
    assert ab.parse_rotation("") == 0


def test_screen_size_swaps_for_rotation():
    assert ab.oriented_size((1080, 2400), 1) == (2400, 1080)
    assert ab.oriented_size((1080, 2400), 3) == (2400, 1080)
    assert ab.oriented_size((1080, 2400), 0) == (1080, 2400)
    assert ab.oriented_size((1080, 2400), 2) == (1080, 2400)


def test_parse_focused_package_fixture():
    assert ab.parse_focused_package(fixture_text("dumpsys_window_focus.txt")) == "com.android.settings"
    assert ab.parse_focused_package(
        fixture_text("dumpsys_window_focus_landscape.txt")) == "com.android.settings"


def test_parse_focused_package_garbage_and_null_focus():
    assert ab.parse_focused_package("garbage") is None
    assert ab.parse_focused_package("") is None
    assert ab.parse_focused_package("  mCurrentFocus=null\n") is None


def test_parse_focused_package_falls_back_to_focused_app():
    text = "  mFocusedApp=ActivityRecord{1 u0 com.example.app/.Main t3}\n"
    assert ab.parse_focused_package(text) == "com.example.app"


def test_parse_getprop_fixture():
    props = ab.parse_getprop(fixture_text("getprop.txt"))
    assert props["ro.build.version.release"] == "17"
    assert props["ro.build.version.sdk"] == "37"
    assert props["ro.product.model"] == "SM-A546E"


def test_parse_uiautomator_list_fixture():
    root = ab.parse_uiautomator_xml(fixture_text("ui_list.xml"))
    assert root["type"] == "Hierarchy"
    nodes = list(_walk(root))
    assert any("." not in n["type"] and n["type"] != "Hierarchy" for n in nodes)
    title = next(n for n in nodes if n["identifier"] == "android:id/title"
                 and n["value"] == "Quick settings developer tiles")
    assert title["name"] == "title"
    assert title["label"] == "Quick settings developer tiles"
    assert title["type"] == "TextView"
    assert title["package"] == "com.android.settings"
    assert title["rect"] == (79.0, 38.0, 537.0, 53.0)
    assert title["visible"] is True and title["enabled"] is True


def test_parse_uiautomator_landscape_fixture_root_rect():
    root = ab.parse_uiautomator_xml(fixture_text("ui_landscape.xml"))
    first = root["children"][0]
    x, y, w, h = first["rect"]
    assert w > h


def test_parse_uiautomator_permission_dialog_fixture():
    root = ab.parse_uiautomator_xml(fixture_text("ui_permission_dialog.xml"))
    allow = next(n for n in _walk(root) if n["label"] == "Allow")
    assert allow["type"] == "Button"
    assert allow["name"] == "permission_allow_button"
    assert allow["hittable"] is True
    assert allow["package"] == "com.google.android.permissioncontroller"
    assert allow["rect"] == (67.0, 1864.0, 946.0, 119.0)
    assert any(n["label"] == "Don't allow" for n in _walk(root))


def test_parse_uiautomator_label_prefers_content_desc():
    xml = ('<hierarchy rotation="0">'
           '<node text="A" content-desc="B" resource-id="" class="android.widget.Button" '
           'bounds="[0,0][10,20]" clickable="true" enabled="true"/>'
           '<node text="A" content-desc="" resource-id="x" class="Weird" bounds="[0,0][1,1]"/>'
           '<node text="" content-desc="" resource-id="" bounds="bad"/>'
           '</hierarchy>')
    root = ab.parse_uiautomator_xml(xml)
    both, only_text, empty = root["children"]
    assert both["label"] == "B" and both["value"] == "A"
    assert only_text["label"] == "A"
    assert only_text["identifier"] == "x" and only_text["name"] == "x"
    assert only_text["type"] == "Weird"
    assert only_text["visible"] is True
    assert empty["label"] is None and empty["value"] is None
    assert empty["identifier"] is None and empty["name"] is None
    assert empty["type"] == "Other"
    assert empty["rect"] is None
    assert empty["package"] is None


def test_parse_uiautomator_tolerates_leading_noise():
    xml = "UI hierarchy dumped to: /dev/tty\n" + fixture_text("ui_permission_dialog.xml")
    assert ab.parse_uiautomator_xml(xml)["type"] == "Hierarchy"


def test_parse_uiautomator_renders_with_existing_renderer(imod, monkeypatch):
    monkeypatch.setattr(imod, "_win_size", lambda: (1080.0, 2340.0))
    root = ab.parse_uiautomator_xml(fixture_text("ui_list.xml"))
    text = imod._render_source_text(root)
    assert text
    assert "Quick settings developer tiles" in text


@pytest.mark.parametrize("bad", ["", "not xml at all", "<hierarchy><node></hierarchy>"])
def test_parse_uiautomator_rejects_malformed(bad):
    with pytest.raises(ab.AndroidError) as ei:
        ab.parse_uiautomator_xml(bad)
    assert ei.value.kind == "validation"
