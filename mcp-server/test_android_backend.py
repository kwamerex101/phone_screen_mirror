"""Unit tests for android_backend. No phone, adb or network needed."""
from __future__ import annotations

import asyncio
import importlib
import json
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


# ---- device operations ----

def adb_at(replies=None):
    return make_adb(replies or {}, "SER1")


def test_tap_argv():
    adb, r = adb_at()
    adb.tap(540.4, 1199.6)
    assert r.calls == [["/adb", "-s", "SER1", "shell", "input tap 540 1200"]]


def test_swipe_argv():
    adb, r = adb_at()
    adb.swipe(100.2, 900.7, 100.0, 300.4, 350)
    assert r.calls == [["/adb", "-s", "SER1", "shell", "input swipe 100 901 100 300 350"]]


@pytest.mark.parametrize("name,code", [
    ("home", 3), ("back", 4), ("volumeUp", 24), ("volumeDown", 25),
    ("power", 26), ("enter", 66), ("appSwitch", 187)])
def test_keyevent_names(name, code):
    adb, r = adb_at()
    adb.keyevent(name)
    assert r.calls == [["/adb", "-s", "SER1", "shell", f"input keyevent {code}"]]


def test_keyevent_unknown():
    adb, r = adb_at()
    with pytest.raises(ab.AndroidError) as ei:
        adb.keyevent("menu")
    assert ei.value.kind == "validation"
    assert "home" in str(ei.value) and "appSwitch" in str(ei.value)
    assert r.calls == []


def test_input_text_spaces():
    adb, r = adb_at()
    adb.input_text("hello world")
    assert r.calls == [["/adb", "-s", "SER1", "shell", "input text hello%sworld"]]


def test_input_text_hostile():
    adb, r = adb_at()
    adb.input_text("a;b$(c)'d")
    argv = r.calls[0]
    assert argv[:4] == ["/adb", "-s", "SER1", "shell"]
    assert shlex.split(argv[4]) == ["input", "text", "a;b$(c)'d"]


@pytest.mark.parametrize("bad", ["café", "line\nbreak", "tab\there", "", "\x7f"])
def test_input_text_rejects_unicode_control_and_empty(bad):
    adb, r = adb_at()
    with pytest.raises(ab.AndroidError) as ei:
        adb.input_text(bad)
    assert ei.value.kind == "validation"
    assert r.calls == []


def test_input_text_unicode_message_mentions_later_phase():
    with pytest.raises(ab.AndroidError, match="later phase"):
        ab.Adb.escape_input_text("café")


def test_launch_validates_package():
    adb, r = adb_at()
    with pytest.raises(ab.AndroidError) as ei:
        adb.launch("x; reboot")
    assert ei.value.kind == "validation"
    assert r.calls == []


def test_launch_argv():
    adb, r = adb_at()
    adb.launch("com.android.settings")
    assert r.calls == [["/adb", "-s", "SER1", "shell",
                        "monkey -p com.android.settings -c android.intent.category.LAUNCHER 1"]]


def test_force_stop_argv():
    adb, r = adb_at()
    adb.force_stop("com.android.settings")
    assert r.calls == [["/adb", "-s", "SER1", "shell", "am force-stop com.android.settings"]]
    with pytest.raises(ab.AndroidError):
        adb.force_stop("bad pkg")


class ScriptRunner:
    """Per-call scripted replies: each entry is (substring, bytes or exception)."""

    def __init__(self, script):
        self.script = script
        self.calls: list[list[str]] = []

    def __call__(self, argv, timeout):
        self.calls.append(argv)
        joined = " ".join(argv)
        for key, out in self.script:
            if key in joined:
                if isinstance(out, Exception):
                    raise out
                return out
        return b""


def _state(script, pkg="com.android.settings"):
    r = ScriptRunner(script)
    return ab.Adb("/adb", r, "SER1").app_state(pkg), r


def test_app_state_matrix():
    pkg = "com.android.settings"
    focus = fixture_text("dumpsys_window_focus.txt").encode()
    installed = (f"pm path {pkg}", b"package:/data/app/base.apk\n")
    running = (f"pidof {pkg}", b"1234\n")
    assert _state([installed, running, ("dumpsys window", focus)])[0] == "foreground"
    other = b"  mCurrentFocus=Window{1 u0 com.other.app/com.other.app.Main}\n"
    assert _state([installed, running, ("dumpsys window", other)])[0] == "background"
    assert _state([installed, running])[0] == "background"
    assert _state([installed, (f"pidof {pkg}", b"")])[0] == "not-running"
    assert _state([installed,
                   (f"pidof {pkg}", ab.AndroidError("exit 1", kind="validation"))])[0] == "not-running"
    assert _state([(f"pm path {pkg}", b"")])[0] == "not-installed"
    assert _state([(f"pm path {pkg}", ab.AndroidError("exit 1", kind="validation"))])[0] == "not-installed"


def test_app_state_propagates_unreachable_and_timeout():
    pkg = "com.android.settings"
    for kind in ("unreachable", "timeout"):
        err = ab.AndroidError("boom", kind=kind)
        with pytest.raises(ab.AndroidError) as ei:
            _state([(f"pm path {pkg}", err)])
        assert ei.value.kind == kind
        with pytest.raises(ab.AndroidError) as ei:
            _state([(f"pm path {pkg}", b"package:/x\n"), (f"pidof {pkg}", err)])
        assert ei.value.kind == kind


def test_app_state_validates_package():
    adb, r = adb_at()
    with pytest.raises(ab.AndroidError):
        adb.app_state("nope")
    assert r.calls == []


def test_open_url_argv():
    adb, r = adb_at()
    adb.open_url("myapp://item/42?x=1&y=2")
    argv = r.calls[0]
    assert argv[:4] == ["/adb", "-s", "SER1", "shell"]
    assert shlex.split(argv[4]) == ["am", "start", "-a", "android.intent.action.VIEW",
                                    "-d", "myapp://item/42?x=1&y=2"]


@pytest.mark.parametrize("bad", ["", "http://a b", "http://a\tb", "x" * 2001])
def test_open_url_rejects_bad_urls(bad):
    adb, r = adb_at()
    with pytest.raises(ab.AndroidError) as ei:
        adb.open_url(bad)
    assert ei.value.kind == "validation"
    assert r.calls == []


def test_open_url_rejects_spaces():
    adb, _ = adb_at()
    with pytest.raises(ab.AndroidError):
        adb.open_url("https://example.com/a b")


def test_install_requires_apk(tmp_path):
    adb, r = adb_at()
    with pytest.raises(ab.AndroidError) as ei:
        adb.install(str(tmp_path / "missing.apk"))
    assert ei.value.kind == "validation"
    ipa = tmp_path / "app.ipa"
    ipa.write_bytes(b"x")
    with pytest.raises(ab.AndroidError) as ei:
        adb.install(str(ipa))
    assert ei.value.kind == "validation"
    assert r.calls == []


def test_install_argv(tmp_path):
    apk = tmp_path / "App.APK"
    apk.write_bytes(b"x")
    adb, r = adb_at()
    adb.install(str(apk))
    assert r.calls == [["/adb", "-s", "SER1", "install", "-r", str(apk)]]


def test_set_orientation_landscape_argv():
    adb, r = adb_at()
    adb.set_orientation("LANDSCAPE")
    assert r.calls == [
        ["/adb", "-s", "SER1", "shell", "settings put system accelerometer_rotation 0"],
        ["/adb", "-s", "SER1", "shell", "settings put system user_rotation 1"],
    ]


def test_set_orientation_portrait_argv():
    adb, r = adb_at()
    adb.set_orientation("PORTRAIT")
    assert [c[4] for c in r.calls] == [
        "settings put system accelerometer_rotation 0",
        "settings put system user_rotation 0"]


def test_set_orientation_auto():
    adb, r = adb_at()
    adb.set_orientation("AUTO")
    assert r.calls == [
        ["/adb", "-s", "SER1", "shell", "settings put system accelerometer_rotation 1"]]


def test_set_orientation_invalid():
    adb, r = adb_at()
    with pytest.raises(ab.AndroidError) as ei:
        adb.set_orientation("SIDEWAYS")
    assert ei.value.kind == "validation"
    assert r.calls == []


IDLE_ERR = b"ERROR: could not get idle state.\n"
DUMP_CMD = "uiautomator dump /data/local/tmp/imirror_dump.xml"


def test_dump_tree_retries_once_then_errors():
    r = ScriptRunner([("uiautomator", IDLE_ERR)])
    adb = ab.Adb("/adb", r, "SER1")
    with pytest.raises(ab.AndroidError) as ei:
        adb.dump_tree_xml()
    assert ei.value.kind == "timeout"
    assert "animations" in str(ei.value)
    dumps = [c for c in r.calls if DUMP_CMD in c[4]]
    assert len(dumps) == 2
    removals = [c for c in r.calls if c[4] == "rm -f /data/local/tmp/imirror_dump.xml"]
    assert len(removals) == 2


def test_dump_tree_second_attempt_succeeds():
    xml = fixture_text("ui_list.xml")

    class Seq(ScriptRunner):
        def __call__(self, argv, timeout):
            self.calls.append(argv)
            cmd = argv[4]
            if cmd.startswith("uiautomator"):
                n = sum(1 for c in self.calls if c[4].startswith("uiautomator"))
                return IDLE_ERR if n == 1 else b"UI hierarchy dumped to: x\n"
            if cmd.startswith("cat"):
                return xml.encode()
            return b""

    r = Seq([])
    assert ab.Adb("/adb", r, "SER1").dump_tree_xml() == xml
    assert [c[3:] for c in r.calls if c[3] == "exec-out"] == [
        ["exec-out", "cat /data/local/tmp/imirror_dump.xml"]]
    assert sum(1 for c in r.calls if c[4].startswith("rm")) == 2


def test_dump_tree_cleans_up_when_dump_raises_unreachable():
    err = ab.AndroidError("gone", kind="unreachable")
    r = ScriptRunner([("uiautomator", err)])
    with pytest.raises(ab.AndroidError) as ei:
        ab.Adb("/adb", r, "SER1").dump_tree_xml()
    assert ei.value.kind == "unreachable"
    assert any(c[4].startswith("rm -f") for c in r.calls)


def test_dump_tree_cleanup_failure_does_not_mask_result():
    xml = fixture_text("ui_list.xml")
    r = ScriptRunner([("rm -f", ab.AndroidError("x", kind="validation")),
                      ("cat", xml.encode())])
    assert ab.Adb("/adb", r, "SER1").dump_tree_xml() == xml


def test_screenshot_uses_exec_out():
    png = b"\x89PNG\r\n\x1a\nDATA"
    adb, r = adb_at({"screencap": png})
    assert adb.screenshot_png() == png
    assert r.calls == [["/adb", "-s", "SER1", "exec-out", "screencap -p"]]


def test_screen_size_combines_wm_and_rotation():
    adb, r = adb_at({
        "wm size": fixture_text("wm_size.txt").encode(),
        "dumpsys display": fixture_text("dumpsys_display_landscape.txt").encode()})
    w, h = ab.parse_wm_size(fixture_text("wm_size.txt"))
    assert adb.screen_size() == (h, w)
    assert adb.rotation() in (1, 3)


def test_device_info_one_getprop_call():
    adb, r = adb_at({"getprop": fixture_text("getprop.txt").encode()})
    assert adb.device_info() == {
        "model": "SM-A546E", "manufacturer": "samsung", "android": "17", "sdk": "37"}
    assert r.calls == [["/adb", "-s", "SER1", "shell", "getprop"]]


# ---- review round 1 ----

def test_input_text_literal_percent_s_is_split():
    adb, r = adb_at()
    adb.input_text("100%sure")
    assert [c[4] for c in r.calls] == ["input text 100%", "input text sure"]


def test_input_text_percent_without_s_is_single_call():
    adb, r = adb_at()
    adb.input_text("50% off")
    assert [shlex.split(c[4]) for c in r.calls] == [["input", "text", "50%%soff"]]


def test_input_text_several_percent_s():
    adb, r = adb_at()
    adb.input_text("a%sb%s c%s")
    assert [shlex.split(c[4])[2] for c in r.calls] == ["a%", "sb%", "s%sc%", "s"]


def test_input_text_validates_before_typing_any_chunk():
    adb, r = adb_at()
    with pytest.raises(ab.AndroidError):
        adb.input_text("ok%sé")
    assert r.calls == []


def test_vanished_device_is_unreachable_not_not_installed(monkeypatch):
    monkeypatch.setattr(subprocess, "run", lambda *a, **k:
                        subprocess.CompletedProcess(a[0], 1, b"", b"error: closed\n"))
    adb = ab.Adb("/adb", ab.subprocess_runner, "SER1")
    with pytest.raises(ab.AndroidError) as ei:
        adb.app_state("com.android.settings")
    assert ei.value.kind == "unreachable"


@pytest.mark.parametrize("stderr", [b"error: closed\n",
                                    b"cannot connect to daemon at tcp:5037\n"])
def test_runner_connection_loss_is_unreachable(monkeypatch, stderr):
    monkeypatch.setattr(subprocess, "run", lambda *a, **k:
                        subprocess.CompletedProcess(a[0], 1, b"", stderr))
    with pytest.raises(ab.AndroidError) as ei:
        ab.subprocess_runner(["adb", "x"], 1)
    assert ei.value.kind == "unreachable"


def test_dump_tree_phrase_inside_xml_is_not_a_failure():
    xml = ('<?xml version="1.0"?><hierarchy rotation="0"><node text="could not get '
           'idle state" bounds="[0,0][10,10]"/></hierarchy>')
    r = ScriptRunner([("cat", xml.encode()), ("uiautomator", b"UI hierarchy dumped\n")])
    assert ab.Adb("/adb", r, "SER1").dump_tree_xml() == xml
    assert sum(1 for c in r.calls if c[4].startswith("uiautomator")) == 1


# ---- profile, registration and status ----

SERIAL = "R5CT00000000"


@pytest.fixture()
def amod(monkeypatch):
    """Fresh imirror_mcp on the android target (no adb is run at import)."""
    monkeypatch.setenv("IMIRROR_WDA", "http://127.0.0.1:8100")
    monkeypatch.setenv("IMIRROR_TARGET", "android")
    sys.modules.pop("imirror_mcp", None)
    return importlib.import_module("imirror_mcp")


def _fresh(monkeypatch, target: str | None):
    monkeypatch.setenv("IMIRROR_WDA", "http://127.0.0.1:8100")
    if target is None:
        monkeypatch.delenv("IMIRROR_TARGET", raising=False)
    else:
        monkeypatch.setenv("IMIRROR_TARGET", target)
    sys.modules.pop("imirror_mcp", None)
    return importlib.import_module("imirror_mcp")


def _tools(m):
    return {t.name: t for t in asyncio.run(m.mcp.list_tools())}


def _fake_android(amod, extra: dict[str, bytes] | None = None):
    replies = {
        "getprop": fixture_text("getprop.txt").encode(),
        "wm size": fixture_text("wm_size.txt").encode(),
        "dumpsys display": fixture_text("dumpsys_display.txt").encode(),
    }
    replies.update(extra or {})
    amod._adb = ab.Adb("/fake/adb", FakeRunner(replies), serial=SERIAL)
    return amod._adb


def test_target_android_accepted(amod):
    assert amod._IS_ANDROID is True
    assert amod._adb is None


def test_target_invalid_still_rejected(monkeypatch):
    with pytest.raises(SystemExit):
        _fresh(monkeypatch, "windows")


def test_android_tool_names(amod):
    names = set(_tools(amod))
    assert names == {"device_" + s for s in amod.TOOL_NAMES}
    assert len(amod.TOOL_NAMES) == 30
    assert not any(n.startswith(("ios_", "sim_")) for n in names)


def test_ios_tool_names_have_aliases(imod):
    tools = _tools(imod)
    assert "device_tap" in tools and "ios_tap" in tools
    assert tools["ios_tap"].description.startswith("Deprecated alias of device_tap. ")
    assert tools["device_tap"].description == imod.ios_tap.__doc__
    assert not any(n.startswith("sim_") for n in tools)
    assert len(tools) == 60


def test_sim_tool_names(monkeypatch):
    m = _fresh(monkeypatch, "simulator")
    tools = _tools(m)
    assert {"sim_push", "sim_privacy", "sim_status_bar", "device_tap", "ios_tap"} <= set(tools)
    assert len(tools) == 63


def test_alias_registers_recorded_wrapper(imod):
    assert hasattr(imod.ios_tap, "__wrapped__")


def test_android_status_json(amod):
    _fake_android(amod)
    out = json.loads(amod.ios_status())
    assert out["platform"] == "android"
    assert out["coordinate_unit"] == "pixels"
    assert out["serial"] == SERIAL
    assert out["adb_path"] == "/fake/adb"
    assert out["ready"] is True
    assert out["target"] == "android"
    assert out["device"] and out["android"] and out["sdk"]
    assert "clipboard_get" not in out["capabilities"]
    assert "clipboard_set" not in out["capabilities"]
    assert "tap" in out["capabilities"]


def test_ios_status_adds_platform(imod, monkeypatch):
    monkeypatch.setattr(imod, "_req", lambda *a, **k: (
        200, {"value": {"ready": True, "os": {"version": "18.0"}, "device": "iPhone"}}))
    out = json.loads(imod.ios_status())
    assert out["platform"] == "ios"
    assert out["coordinate_unit"] == "points"
    assert out["ios"] == "18.0"


def test_android_window_size_portrait(amod):
    _fake_android(amod)
    assert json.loads(amod.ios_window_size()) == {"width": 1080.0, "height": 2340.0}


def test_android_window_size_landscape(amod):
    _fake_android(amod, {"dumpsys display": fixture_text("dumpsys_display_landscape.txt").encode()})
    assert json.loads(amod.ios_window_size()) == {"width": 2340.0, "height": 1080.0}


def test_android_error_kind_passthrough(amod):
    def boom(argv, timeout):
        raise ab.AndroidError("device offline", kind="unreachable")

    amod._adb = ab.Adb("/fake/adb", boom, serial=SERIAL)
    with pytest.raises(amod.MCPToolError) as ei:
        amod.ios_status()
    assert str(ei.value).endswith("[kind=unreachable]")


def test_android_builds_adb_lazily_from_env(amod, monkeypatch):
    runner = FakeRunner(devices_reply(f"{SERIAL}\tdevice"))
    monkeypatch.setattr(amod.android_backend, "find_adb", lambda env: "/fake/adb")
    monkeypatch.setattr(amod.android_backend, "subprocess_runner", runner)
    monkeypatch.delenv("IMIRROR_ANDROID_SERIAL", raising=False)
    adb = amod._android()
    assert adb.serial == SERIAL and adb.adb_path == "/fake/adb"
    assert amod._android() is adb
    assert len(runner.calls) == 1


def test_android_build_failure_is_tool_error(amod, monkeypatch):
    monkeypatch.setattr(amod.android_backend, "find_adb", lambda env: "/fake/adb")
    monkeypatch.setattr(amod.android_backend, "subprocess_runner",
                        FakeRunner(devices_reply()))
    with pytest.raises(amod.MCPToolError) as ei:
        amod._android()
    assert ei.value.error_kind == "not_found"
    assert amod._adb is None


# ---- Android primitives: input, apps, screenshot, orientation ----

PNG = b"\x89PNG\r\n\x1a\n" + b"fake-png-body"


def _calls(adb) -> list[str]:
    return [c[4] if c[3] == "shell" else " ".join(c[3:]) for c in adb.runner.calls]


def _start_run(m, tmp_path):
    m._run.update(active=True, dir=str(tmp_path), label="t", steps=[])


def test_auto_rotate_reads_setting():
    adb, r = make_adb({"settings get": b"1\n"}, "SER1")
    assert adb.auto_rotate() is True
    assert r.calls == [["/adb", "-s", "SER1", "shell",
                        "settings get system accelerometer_rotation"]]
    adb, _ = make_adb({"settings get": b"0\n"}, "SER1")
    assert adb.auto_rotate() is False
    adb, _ = make_adb({"settings get": b"null\n"}, "SER1")
    assert adb.auto_rotate() is False


def test_android_tap_records_and_sends(amod, tmp_path):
    adb = _fake_android(amod)
    _start_run(amod, tmp_path)
    assert amod.ios_tap(540.4, 1199.6) == "tapped (540.4, 1199.6)"
    assert "input tap 540 1200" in _calls(adb)
    assert [(s["action"], s["detail"]) for s in amod._run["steps"]] == [
        ("tap", "(540.4, 1199.6)")]


def test_android_swipe_passes_duration(amod, tmp_path):
    adb = _fake_android(amod)
    _start_run(amod, tmp_path)
    amod.ios_swipe(100, 900, 100, 300, duration_ms=450)
    assert "input swipe 100 900 100 300 450" in _calls(adb)
    assert amod._run["steps"][-1]["action"] == "swipe"


def test_android_scroll_uses_pixel_geometry(amod, tmp_path):
    adb = _fake_android(amod, {"wm size": b"Physical size: 1080x2400\n"})
    _start_run(amod, tmp_path)
    out = json.loads(amod.ios_scroll("down", distance_pct=40, duration_ms=300,
                                     settle_ms=0))
    swipes = [c for c in _calls(adb) if c.startswith("input swipe")]
    assert len(swipes) == 1
    _, _, x1, y1, x2, y2, dur = swipes[0].split()
    assert 0 <= int(y1) <= 2400 and 0 <= int(y2) <= 2400
    assert int(y2) < int(y1)  # finger moves up to reveal content below
    assert dur == "300"
    assert out["from_pt"][1] > out["to_pt"][1]
    assert amod._run["steps"][-1]["action"] == "scroll"


def test_android_type_ascii_only(amod, tmp_path):
    adb = _fake_android(amod)
    _start_run(amod, tmp_path)
    assert amod.ios_type("hi there") == "typed 8 char(s)"
    assert "input text hi%sthere" in _calls(adb)
    assert amod._run["steps"][-1]["action"] == "type"
    before = len(adb.runner.calls)
    with pytest.raises(amod.MCPToolError) as ei:
        amod.ios_type("café")
    assert str(ei.value).endswith("[kind=validation]")
    assert len(adb.runner.calls) == before


def test_android_press_back(amod, tmp_path):
    adb = _fake_android(amod)
    _start_run(amod, tmp_path)
    assert amod.ios_press_button("back") == "pressed back"
    assert "input keyevent 4" in _calls(adb)
    assert amod._run["steps"][-1]["action"] == "press_button"


def test_android_press_button_unknown(amod):
    _fake_android(amod)
    with pytest.raises(amod.MCPToolError) as ei:
        amod.ios_press_button("nope")
    msg = str(ei.value)
    assert "appSwitch" in msg and "back" in msg and msg.endswith("[kind=validation]")


def test_ios_press_button_set_unchanged(imod):
    with pytest.raises(RuntimeError, match="home"):
        imod.ios_press_button("back")


def test_android_orientation_auto(amod, tmp_path):
    adb = _fake_android(amod, {"settings get": b"1\n"})
    _start_run(amod, tmp_path)
    amod._window_cache.update(size=(1.0, 2.0), t=9e12)
    out = json.loads(amod.ios_orientation("auto"))
    assert out == {"orientation": "PORTRAIT", "auto_rotate": True}
    assert "settings put system accelerometer_rotation 1" in _calls(adb)
    assert amod._window_cache["size"] is None
    assert amod._run["steps"][-1]["action"] == "orientation"


def test_android_orientation_landscape_and_read(amod):
    adb = _fake_android(amod, {"dumpsys display": fixture_text(
        "dumpsys_display_landscape.txt").encode(), "settings get": b"0\n"})
    out = json.loads(amod.ios_orientation("landscape"))
    assert out == {"orientation": "LANDSCAPE", "auto_rotate": False}
    assert "settings put system user_rotation 1" in _calls(adb)
    n = len(adb.runner.calls)
    amod.ios_orientation()
    assert not any("settings put" in c for c in _calls(adb)[n:])


def test_android_orientation_invalid(amod):
    _fake_android(amod)
    with pytest.raises(amod.MCPToolError) as ei:
        amod.ios_orientation("sideways")
    assert str(ei.value).endswith("[kind=validation]")


def test_android_launch_and_state(amod, tmp_path):
    adb = _fake_android(amod, {
        "pm path": b"package:/data/app/base.apk\n", "pidof": b"4242\n",
        "dumpsys window": fixture_text("dumpsys_window_focus.txt").encode()})
    _start_run(amod, tmp_path)
    assert amod.ios_launch_app("com.android.settings") == "launched com.android.settings"
    assert any(c.startswith("monkey -p com.android.settings") for c in _calls(adb))
    assert amod.ios_activate_app("com.android.settings") == "activated com.android.settings"
    assert amod.ios_terminate_app("com.android.settings") == "terminated com.android.settings"
    assert "am force-stop com.android.settings" in _calls(adb)
    assert json.loads(amod.ios_app_state("com.android.settings")) == {
        "bundleId": "com.android.settings", "state": "foreground", "code": 4}
    assert [s["action"] for s in amod._run["steps"]] == [
        "launch_app", "activate_app", "terminate_app", "app_state"]


def test_android_app_state_codes(amod):
    _fake_android(amod)  # pm path empty -> not-installed
    assert json.loads(amod.ios_app_state("com.x.y")) == {
        "bundleId": "com.x.y", "state": "not-installed", "code": 0}
    _fake_android(amod, {"pm path": b"package:/a.apk\n"})  # pidof empty
    assert json.loads(amod.ios_app_state("com.x.y"))["code"] == 1
    _fake_android(amod, {"pm path": b"package:/a.apk\n", "pidof": b"7\n",
                         "dumpsys window": fixture_text("dumpsys_window_focus.txt").encode()})
    assert json.loads(amod.ios_app_state("com.x.y")) == {
        "bundleId": "com.x.y", "state": "background", "code": 3}


def test_android_open_url(amod, tmp_path):
    adb = _fake_android(amod)
    _start_run(amod, tmp_path)
    assert amod.ios_open_url("https://example.com/a") == "opened https://example.com/a"
    assert any(c.startswith("am start -a android.intent.action.VIEW -d")
               and "https://example.com/a" in c for c in _calls(adb))
    assert amod._run["steps"][-1]["action"] == "open_url"


def test_android_install_apk(amod, tmp_path):
    adb = _fake_android(amod)
    _start_run(amod, tmp_path)
    apk = tmp_path / "app.apk"
    apk.write_bytes(b"x")
    assert amod.ios_install_app(str(apk)) == "installed app.apk"
    assert adb.runner.calls[-1] == ["/fake/adb", "-s", SERIAL, "install", "-r", str(apk)]
    assert amod._run["steps"][-1]["action"] == "install_app"
    with pytest.raises(amod.MCPToolError) as ei:
        amod.ios_install_app(str(tmp_path / "missing.apk"))
    assert str(ei.value).endswith("[kind=validation]")


def test_android_clipboard_unsupported(amod):
    _fake_android(amod)
    for call in (lambda: amod.ios_clipboard_get(), lambda: amod.ios_clipboard_set("x")):
        with pytest.raises(amod.MCPToolError) as ei:
            call()
        assert "scrcpy channel" in str(ei.value)
        assert str(ei.value).endswith("[kind=unsupported]")


def test_android_screenshot_png_recorded(amod, tmp_path):
    adb = _fake_android(amod, {"screencap": PNG})
    _start_run(amod, tmp_path)
    img = amod.ios_screenshot()
    assert img.data == PNG and img._format == "png"
    assert "screencap -p" in _calls(adb)[-1]
    step = amod._run["steps"][-1]
    assert step["action"] == "screenshot" and step["screenshot"].endswith(".png")
    assert (tmp_path / step["screenshot"]).read_bytes() == PNG
