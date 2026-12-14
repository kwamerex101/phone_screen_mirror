"""Live smoke test for the Android backend. Needs a real phone; skipped by default.

    IMIRROR_ANDROID_LIVE=1 IMIRROR_ANDROID_SERIAL=<serial> \
        mcp-server/.venv/bin/python -m pytest mcp-server/test_android_live.py -v -s

The phone must be connected over adb, authorized and unlocked. The tests only open
Settings (top-level list and the About phone page, plus its search field) and a browser,
and restore the screen rotation settings afterwards. They run in file order.
"""
from __future__ import annotations

import importlib
import json
import os
import pathlib
import statistics
import subprocess
import sys
import time

import pytest

import android_backend as ab

pytestmark = pytest.mark.skipif(
    os.environ.get("IMIRROR_ANDROID_LIVE") != "1",
    reason="live Android test: set IMIRROR_ANDROID_LIVE=1 with a phone attached",
)

SETTINGS = "com.android.settings"
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
SAMPLES = 5
TIMINGS: dict[str, list[float]] = {}


def timed(name: str, fn, *args, **kwargs):
    t0 = time.perf_counter()
    out = fn(*args, **kwargs)
    TIMINGS.setdefault(name, []).append((time.perf_counter() - t0) * 1000.0)
    return out


def summarize(name: str) -> str:
    xs = TIMINGS[name]
    return (f"{name}: n={len(xs)} median={statistics.median(xs):.0f}ms "
            f"min={min(xs):.0f}ms max={max(xs):.0f}ms")


@pytest.fixture(scope="module")
def m(tmp_path_factory):
    mp = pytest.MonkeyPatch()
    mp.setenv("IMIRROR_TARGET", "android")
    if not os.environ.get("IMIRROR_RUNS_DIR"):
        mp.setenv("IMIRROR_RUNS_DIR", str(tmp_path_factory.mktemp("runs")))
    sys.modules.pop("imirror_mcp", None)
    yield importlib.import_module("imirror_mcp")
    sys.modules.pop("imirror_mcp", None)
    mp.undo()


@pytest.fixture(scope="module")
def adb(m):
    return m._android()


@pytest.fixture(scope="module", autouse=True)
def restore_rotation(m, adb):
    """Remember rotation settings up front and put them back at the end, including
    the displayed rotation (settings alone do not rotate a display that is already
    turned, so teardown nudges it)."""
    def get(key: str) -> str:
        return adb.shell("settings", "get", "system", key, timeout=10).decode().strip()

    def put(key: str, value: str) -> None:
        adb.shell("settings", "put", "system", key, value, timeout=10)

    orig = {k: get(k) for k in ("accelerometer_rotation", "user_rotation")}
    w0, h0 = json.loads(m.ios_window_size()).values()
    was_portrait = h0 > w0
    print(f"\noriginal rotation settings: {orig}, portrait={was_portrait}")
    yield orig
    # Nudge: pin the original user rotation with auto-rotate off, then restore auto-rotate.
    put("accelerometer_rotation", "0")
    put("user_rotation", orig["user_rotation"] if orig["user_rotation"] not in ("", "null") else "0")
    time.sleep(1.5)
    for k, v in orig.items():
        if v not in ("", "null"):
            put(k, v)
    now = {k: get(k) for k in orig}
    print(f"rotation settings after restore: {now}")
    assert now == orig, f"rotation not restored: wanted {orig}, got {now}"
    if was_portrait:
        for _ in range(10):
            w, h = json.loads(m.ios_window_size()).values()
            if h > w:
                break
            time.sleep(0.5)
        assert h > w, f"display left in landscape after teardown: {w}x{h}"


def tree_text(m) -> str:
    return m.ios_source("text")


def tree_lines_with(m, needle: str) -> list[str]:
    return [ln.strip() for ln in tree_text(m).splitlines() if needle in ln]


SEARCH_FIELD = 'name="search_src_text"'


def search_field_lines(m) -> list[str]:
    """Lines for the open Settings search input (an AutoCompleteTextView hosted by the
    Settings Intelligence package; the idle search bar on the main list has no `search_panel`)."""
    text = tree_text(m)
    if "search_panel" not in text:
        return []
    return [ln.strip() for ln in text.splitlines() if SEARCH_FIELD in ln]


def back_out_of_search(m) -> None:
    """Leave the Settings search UI (discarding its text) without leaving Settings.
    The first back may only dismiss the keyboard."""
    for _ in range(4):
        if "search_panel" not in tree_text(m):
            return
        m.ios_press_button("back")
        time.sleep(0.7)
    assert "search_panel" not in tree_text(m), "search UI still open after 4 backs"


def ensure_settings_top_level(m) -> None:
    """Leave Settings on its top-level list with the Search row visible, relaunching
    it when an earlier failure left it elsewhere."""
    if not tree_lines_with(m, 'label="About phone"'):
        m.ios_terminate_app(SETTINGS)
        m.ios_launch_app(SETTINGS)
        m.ios_wait_for("Settings", timeout_s=10)
        if not tree_lines_with(m, 'label="About phone"'):
            m.ios_scroll_to("About phone", max_swipes=12)
    assert tree_lines_with(m, 'label="About phone"'), "not on the Settings top-level list"
    if not tree_lines_with(m, 'label="Search"'):
        m.ios_scroll_to("Search", direction="up", max_swipes=12)
    assert tree_lines_with(m, 'label="Search"'), "Search row not visible on the top-level list"


ABOUT_ONLY_LABELS = ("Model name", "Software information", "Status information",
                     "Legal information")


def test_status_ready(m):
    info = json.loads(m.ios_status())
    print("status:", {k: info[k] for k in ("android", "sdk", "device", "coordinate_unit")})
    assert info["ready"] is True
    assert info["platform"] == "android"
    assert info["coordinate_unit"] == "pixels"


def test_window_size_and_orientation(m, adb):
    # The Samsung launcher is portrait-only, so rotate while Settings (top-level list) is open.
    m.ios_terminate_app(SETTINGS)
    m.ios_launch_app(SETTINGS)
    m.ios_wait_for("Settings", timeout_s=10)
    w, h = json.loads(m.ios_window_size()).values()
    print("portrait size:", w, h)
    assert h > w
    try:
        m.ios_orientation("LANDSCAPE")
        for _ in range(10):
            time.sleep(0.5)
            r = json.loads(m.ios_orientation())
            if r["orientation"] == "LANDSCAPE":
                break
        lw, lh = json.loads(m.ios_window_size()).values()
        print("landscape:", r, lw, lh)
        assert r["orientation"] == "LANDSCAPE"
        assert (lw, lh) == (h, w)
    finally:
        r = json.loads(m.ios_orientation("AUTO"))
        print("after AUTO:", r)
    assert r["auto_rotate"] is True
    time.sleep(2.0)
    print("settled:", json.loads(m.ios_orientation()))


def test_screenshot_is_png(m):
    for _ in range(SAMPLES):
        img = timed("screencap", m.ios_screenshot)
    data = img.data
    print("screenshot bytes:", len(data))
    assert data[:8] == PNG_MAGIC
    print(summarize("screencap"))


def test_source_text_nonempty(m):
    for _ in range(SAMPLES):
        text = timed("dump", m.ios_source, "text")
    assert text.strip()
    assert "norm=" in text
    print(summarize("dump"))


def test_launch_settings_top_level(m):
    # Force-stop first so Settings opens on its top-level list, not a page it was left on.
    m.ios_terminate_app(SETTINGS)
    m.ios_launch_app(SETTINGS)
    m.ios_wait_for("Settings", timeout_s=10)
    state = json.loads(m.ios_app_state(SETTINGS))
    print("settings state:", state)
    assert state["state"] == "foreground"


def test_find_and_tap_navigation_row_then_back(m):
    label = "About phone"
    if not tree_lines_with(m, f'label="{label}"'):
        print("scrolling to", label, m.ios_scroll_to(label, max_swipes=12))
    assert tree_lines_with(m, f'label="{label}"'), f"no {label!r} row in the tree"
    for i in range(SAMPLES + 1):
        timed("find_and_tap (dump + tap)", m.ios_find_and_tap, label)
        time.sleep(1.0)
        # The tap must have moved us off the top-level list: the "About phone" row is
        # gone, or a label that only exists on the About page is showing.
        left = (not tree_lines_with(m, f'label="{label}"')
                or any(tree_lines_with(m, f'label="{x}"') for x in ABOUT_ONLY_LABELS))
        assert left, "still on the top-level list after tapping About phone"
        assert json.loads(m.ios_app_state(SETTINGS))["state"] == "foreground"
        timed("press_button back", m.ios_press_button, "back")
        time.sleep(1.0)
        assert json.loads(m.ios_app_state(SETTINGS))["state"] == "foreground"
        assert tree_lines_with(m, f'label="{label}"') or m.ios_scroll_to(label, max_swipes=12)
    print(summarize("find_and_tap (dump + tap)"))
    print(summarize("press_button back"))


def test_type_into_settings_search(m):
    ensure_settings_top_level(m)
    m.ios_find_and_tap("Search")
    time.sleep(1.0)
    assert search_field_lines(m), "search field did not open"
    m.ios_type("wifi")
    time.sleep(0.8)
    fields = search_field_lines(m)
    print("after typing wifi:", fields)
    back_out_of_search(m)
    assert any('label="wifi"' in ln for ln in fields), f"typed text not in the search field: {fields}"
    time.sleep(0.5)
    assert json.loads(m.ios_app_state(SETTINGS))["state"] == "foreground"


def test_type_literal_percent_s(m):
    """`100%sure` exercises the literal-%s split (adb `input text` turns %s into a space)."""
    ensure_settings_top_level(m)
    m.ios_find_and_tap("Search")
    time.sleep(1.0)
    assert search_field_lines(m), "search field did not open"
    m.ios_type("100%sure")
    time.sleep(0.8)
    fields = search_field_lines(m)
    print("field after typing 100%sure:", fields)
    back_out_of_search(m)
    assert any('label="100%sure"' in ln for ln in fields), f"literal text not found: {fields}"


def test_open_url_brings_browser_forward(m, adb):
    m.ios_open_url("https://example.com")
    time.sleep(3.0)
    focused = ab.parse_focused_package(adb.shell("dumpsys", "window", timeout=15).decode("utf-8", "replace"))
    print("focused after open_url:", focused)
    m.ios_press_button("home")
    time.sleep(0.8)
    assert focused and focused != SETTINGS
    assert focused != "com.sec.android.app.launcher"


def test_terminate_settings(m):
    m.ios_terminate_app(SETTINGS)
    time.sleep(0.8)
    state = json.loads(m.ios_app_state(SETTINGS))
    print("settings after terminate:", state)
    assert state["state"] != "foreground"


def test_recorded_run_produces_html(m):
    m.ios_start_run("android-live-smoke")
    m.ios_status()
    m.ios_run_note("live smoke note")
    path = m.ios_finish_run(video="none")
    print("report:", path)
    p = pathlib.Path(path)
    assert p.suffix == ".html" and p.is_file() and p.stat().st_size > 0
    assert "live smoke note" in p.read_text(encoding="utf-8")


def test_orientation_restored_after_auto(restore_rotation, adb):
    # Final check on its own: AUTO was applied earlier; the module fixture restores originals.
    got = adb.shell("settings", "get", "system", "accelerometer_rotation", timeout=10).decode().strip()
    print("accelerometer_rotation now:", got, "(original", restore_rotation["accelerometer_rotation"] + ")")
    assert got in ("0", "1")
