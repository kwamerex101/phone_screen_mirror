"""wda_bringup - bring WebDriverAgent up on a real iPhone via go-ios, headless.

Replicates, in Python, the child-process chain the iMirror macOS app runs
itself (see Sources/iMirror/Transport.swift): a userspace RSD tunnel, an
install of the branded WebDriverAgentRunner if it is missing, runwda, and a
USB port forward. This lets the MCP server bring WDA up on its own, with no
GUI app running, when a caller opts in via IMIRROR_AUTOWDA. The server calls
it lazily on first use, with detach=True: the children outlive the session,
log to files, and are shared by every session.

Every subprocess spawn goes through an injectable `popen` factory and every
HTTP poll through an injectable `http_get`, so `WDABringup` can be exercised
in tests with no device, no go-ios binary, and no network (see
test_wda_bringup.py).
"""
from __future__ import annotations

import atexit
import fcntl
import json
import os
import signal
import socket
import subprocess
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Callable

# Matches Sources/iMirror/Transport.swift's WDAIdentity. The runner is
# rebranded to iMirror at build time (scripts/build-wda.sh); Xcode appends
# ".xctrunner" to the UI-test target's bundle id when it wraps it into the
# runner .app, so go-ios is told that suffixed id for both flags.
RUNNER_BUNDLE_ID = "com.local.imirror.WebDriverAgentRunner.xctrunner"
TEST_RUNNER_BUNDLE_ID = "com.local.imirror.WebDriverAgentRunner.xctrunner"
XCTEST_CONFIG = "WebDriverAgentRunner.xctest"

_POLL_INTERVAL = 0.5

_STATE_DIR = Path.home() / "Library" / "Application Support" / "iMirror" / "autowda"
DEFAULT_LOG_DIR = _STATE_DIR
DEFAULT_LOCK_PATH = _STATE_DIR / "bringup.lock"


class WDABringupError(RuntimeError):
    """Raised when WDABringup cannot get WebDriverAgent into a ready state."""


def _default_http_get(url: str, timeout: float | None = None) -> tuple[int, bytes]:
    """Plain stdlib GET. Returns (status_code, body_bytes).

    Never raises for a non-2xx response: an HTTPError still carries a status
    and body, and the caller treats anything but 200 as "not ready yet".
    A connection failure (device not there, tunnel not up) is left to raise,
    and callers that poll wrap this in their own try/except.
    """
    req = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def _default_port_open(port: int) -> bool:
    """True when something accepts TCP connections on 127.0.0.1:port."""
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1.0):
            return True
    except OSError:
        return False


def _default_log(message: str) -> None:
    print(f"[wda_bringup] {message}")


class WDABringup:
    """Brings a real iPhone's WebDriverAgent up over USB via go-ios, or
    reuses one that is already running (e.g. started by the iMirror app).

    Coexistence: if `base_url`/status already reports ready when `ensure_up`
    is called, nothing is spawned and that URL is returned as-is.

    Every process spawn goes through the injected `popen` and every HTTP
    poll through the injected `http_get`, so this class never touches the
    network or the OS process table except through those two seams.
    """

    def __init__(self, ios_bin: str, *, udid: str | None = None,
                 wda_ipa: str | None = None,
                 device_wda_port: int = 8100, host_forward_port: int = 8101,
                 tunnel_agent_url: str = "http://127.0.0.1:60105",
                 base_url: str | None = None,
                 popen: Callable[..., subprocess.Popen] = subprocess.Popen,
                 http_get: Callable[..., tuple[int, bytes]] = _default_http_get,
                 sleep: Callable[[float], None] = time.sleep,
                 log: Callable[[str], None] = _default_log,
                 detach: bool = False,
                 log_dir: str | os.PathLike | None = None,
                 lock_path: str | os.PathLike | None = None,
                 port_open: Callable[[int], bool] = _default_port_open):
        self._ios_bin = ios_bin
        self._udid = udid
        self._wda_ipa = wda_ipa
        self._device_wda_port = device_wda_port
        self._host_forward_port = host_forward_port
        self._tunnel_agent_url = tunnel_agent_url.rstrip("/")
        self.base_url = (base_url or f"http://127.0.0.1:{host_forward_port}").rstrip("/")
        self._popen = popen
        self._http_get = http_get
        self._sleep = sleep
        self._log = log
        self._detach = detach
        self._log_dir = Path(log_dir) if log_dir else DEFAULT_LOG_DIR
        self._lock_path = Path(lock_path) if lock_path else DEFAULT_LOCK_PATH
        self._port_open = port_open

        self._children: list[subprocess.Popen] = []
        self._up = False
        self._teardown_registered = False

    # -- public API -----------------------------------------------------

    def ensure_up(self, timeout: float = 60.0) -> str:
        """Bring WDA up if it is not already, and return its base URL.

        Idempotent: once up, a later call returns the same URL and spawns
        nothing new. In detach mode every call re-checks /status instead, so
        a WDA that died since the last call is brought up again.

        A cross-process file lock serialises bring-up, so sessions that start
        together bring WDA up once: later ones find it ready after the lock.
        """
        if self._up and not self._detach:
            return self.base_url

        with self._bringup_lock():
            return self._ensure_up_locked(timeout)

    def _ensure_up_locked(self, timeout: float) -> str:
        if self._status_ready():
            self._log(f"WDA already answering at {self.base_url}; leaving it as-is")
            self._up = True
            return self.base_url

        # Reuse of a tunnel/forward that another session left running is a
        # detach-mode behaviour: the default mode owns its whole chain.
        reuse = self._detach
        try:
            if reuse and self._tunnel_ready():
                self._log("go-ios tunnel already up; reusing it")
            else:
                self._start_tunnel()
                self._poll_until(self._tunnel_ready, timeout,
                                  "timed out waiting for the go-ios userspace tunnel to come up")

            if not self._runner_present():
                if not self._wda_ipa:
                    raise WDABringupError(
                        "WebDriverAgentRunner is not installed; install it or set "
                        "IMIRROR_WDA_IPA to a WebDriverAgent.ipa so it can be "
                        "installed automatically.")
                self._install_runner()
                if not self._runner_present():
                    raise WDABringupError(
                        "WebDriverAgentRunner install did not take; check the "
                        "ipa's code signature and try again.")

            self._start_runwda()
            if reuse and self._port_open(self._host_forward_port):
                self._log(f"port {self._host_forward_port} already forwarded; reusing it")
            else:
                self._start_forward()
            self._poll_until(self._status_ready, timeout,
                              "timed out waiting for WebDriverAgent to report ready")

            if not self._detach:
                self._register_teardown()
        except BaseException:
            # Failed bringup must not leave a tunnel or runner behind. Only
            # handles created by this instance are eligible for cleanup.
            self.shutdown()
            raise
        if self._detach:
            # The children now belong to nobody: they outlive this process.
            self._children = []
        self._up = True
        return self.base_url

    def _bringup_lock(self):
        return _FileLock(self._lock_path)

    def shutdown(self) -> None:
        """Terminate every long-running child process this instance started."""
        for proc in self._children:
            if proc.poll() is None:
                proc.terminate()
        for proc in self._children:
            try:
                proc.wait(timeout=3)
            except Exception:
                pass
            if proc.poll() is None:
                proc.kill()
        self._children = []
        self._up = False

    # -- tunnel -----------------------------------------------------------

    def _start_tunnel(self) -> None:
        args = [self._ios_bin, "tunnel", "start", "--userspace"] + self._udid_args()
        self._spawn_long_running(args, "tunnel")

    def _tunnel_ready(self) -> bool:
        """A non-empty /tunnels list means a device tunnel actually exists,
        not just that the tunnel agent process is up (see Transport.swift's
        tunnelReady, which explains why /ready is too early a signal)."""
        status, body = self._safe_get(f"{self._tunnel_agent_url}/tunnels")
        if status != 200:
            return False
        try:
            tunnels = json.loads(body)
        except (json.JSONDecodeError, TypeError):
            return False
        if not tunnels:
            return False
        if self._udid:
            return any(t.get("udid") == self._udid for t in tunnels)
        return True

    # -- runner check / install -------------------------------------------

    def _runner_present(self) -> bool:
        args = [self._ios_bin, "apps", "--list"] + self._udid_args()
        out = self._run_and_capture(args)
        return RUNNER_BUNDLE_ID in out

    def _install_runner(self) -> None:
        self._log(f"WebDriverAgentRunner missing; installing {self._wda_ipa}")
        args = [self._ios_bin, "install", f"--path={self._wda_ipa}"] + self._udid_args()
        self._run_and_capture(args)

    def _run_and_capture(self, args: list[str]) -> str:
        proc = self._popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        out, _err = proc.communicate()
        return out or ""

    # -- runwda / forward ---------------------------------------------------

    def _start_runwda(self) -> None:
        args = [self._ios_bin, "runwda",
                f"--bundleid={RUNNER_BUNDLE_ID}",
                f"--testrunnerbundleid={TEST_RUNNER_BUNDLE_ID}",
                f"--xctestconfig={XCTEST_CONFIG}"] + self._udid_args()
        self._spawn_long_running(args, "runwda")

    def _start_forward(self) -> None:
        args = [self._ios_bin, "forward",
                str(self._host_forward_port), str(self._device_wda_port)] + self._udid_args()
        self._spawn_long_running(args, "forward")

    def _spawn_long_running(self, args: list[str], name: str) -> None:
        self._log(f"starting: {' '.join(args)}")
        if not self._detach:
            self._children.append(self._popen(args))
            return
        # Detached children outlive this process and its process group, so
        # they must not hold the parent's stdio (an MCP server's pipes).
        self._log_dir.mkdir(parents=True, exist_ok=True)
        with open(self._log_dir / f"{name}.log", "ab") as log_file:
            proc = self._popen(args, stdin=subprocess.DEVNULL, stdout=log_file,
                               stderr=log_file, start_new_session=True)
        self._children.append(proc)

    # -- status -------------------------------------------------------------

    def _status_ready(self) -> bool:
        status, body = self._safe_get(f"{self.base_url}/status")
        if status != 200:
            return False
        try:
            data = json.loads(body)
        except (json.JSONDecodeError, TypeError):
            return False
        return bool(data.get("value", {}).get("ready"))

    # -- shared helpers -------------------------------------------------------

    def _udid_args(self) -> list[str]:
        return [f"--udid={self._udid}"] if self._udid else []

    def _safe_get(self, url: str, timeout: float = 2.0) -> tuple[int, bytes]:
        try:
            return self._http_get(url, timeout=timeout)
        except Exception:
            return 0, b""

    def _poll_until(self, check: Callable[[], bool], timeout: float,
                     timeout_message: str) -> None:
        elapsed = 0.0
        while not check():
            if elapsed >= timeout:
                raise WDABringupError(timeout_message)
            self._sleep(_POLL_INTERVAL)
            elapsed += _POLL_INTERVAL

    # -- teardown registration ------------------------------------------------

    def _register_teardown(self) -> None:
        if self._teardown_registered:
            return
        self._teardown_registered = True
        atexit.register(self.shutdown)
        for sig in (signal.SIGTERM, signal.SIGINT):
            try:
                previous = signal.getsignal(sig)
            except ValueError:
                continue  # not the main thread; signal handlers can't be set here

            def _handler(signum, frame, _previous=previous):
                self.shutdown()
                if callable(_previous) and _previous not in (signal.SIG_DFL, signal.SIG_IGN):
                    _previous(signum, frame)
                else:
                    raise SystemExit(128 + signum)

            try:
                signal.signal(sig, _handler)
            except (ValueError, OSError):
                pass


class _FileLock:
    """Exclusive, blocking flock on a lock file, held for the `with` body."""

    def __init__(self, path: Path):
        self._path = path
        self._fd: int | None = None

    def __enter__(self) -> "_FileLock":
        self._path.parent.mkdir(parents=True, exist_ok=True)
        self._fd = os.open(self._path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(self._fd, fcntl.LOCK_EX)
        except BaseException:
            os.close(self._fd)
            self._fd = None
            raise
        return self

    def __exit__(self, *exc) -> None:
        if self._fd is not None:
            try:
                fcntl.flock(self._fd, fcntl.LOCK_UN)
            finally:
                os.close(self._fd)
                self._fd = None
