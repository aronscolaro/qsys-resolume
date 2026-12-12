# SPDX-License-Identifier: GPL-3.0-only

"""Desktop commands restricted to the configured Resolume installation."""

import ctypes as ct
from ctypes import wintypes as wt
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import time


class DesktopError(RuntimeError):
    pass


KEYS = set("abcdefghijklmnopqrstuvwxyz0123456789") | {
    "enter", "escape", "tab", "space", "left", "right", "up", "down"
}
MODIFIERS = {"primary", "shift", "alt", "ctrl"}


def key_parts(key):
    if not isinstance(key, str):
        raise ValueError("A shortcut must be a string.")
    parts = key.lower().split("+")
    if parts[-1] not in KEYS or set(parts[:-1]) - MODIFIERS or len(set(parts[:-1])) != len(parts[:-1]):
        raise ValueError(f"Invalid shortcut {key}.")
    return parts


class MacDesktop:
    def __init__(self, app):
        self.app = app
        info = app / "Contents" / "Info.plist"
        with info.open("rb") as handle:
            self.bundle = plistlib.load(handle)["CFBundleIdentifier"]
        if self.bundle not in {"com.resolume.arena", "com.resolume.avenue"}:
            raise ValueError("Select Arena.app or Avenue.app.")
        candidate = Path(__file__).resolve().with_name("mac-desktop")
        fallback = Path(__file__).resolve().parent.parent / "dist" / "mac-desktop"
        self.binary = candidate if candidate.is_file() else fallback

    def call(self, operation, *args):
        if not self.binary.is_file():
            raise DesktopError("The mac-desktop executable is missing. Use the copy included in the package.")
        result = subprocess.run([str(self.binary), operation, self.bundle, *map(str, args)],
                                capture_output=True, text=True, timeout=5, check=False)
        if result.returncode:
            raise DesktopError(result.stderr.strip() or "The macOS desktop helper failed.")
        return json.loads(result.stdout)

    def inspect(self):
        return self.call("inspect")

    def open(self, project=None):
        argv = ["/usr/bin/open", "-a", str(self.app)]
        if project:
            argv.append(str(project))
        result = subprocess.run(argv, capture_output=True, text=True, timeout=12, check=False)
        if result.returncode:
            raise DesktopError(result.stderr.strip() or "Could not start Resolume.")

    def activate(self):
        self.call("activate")

    def key(self, shortcut):
        key_parts(shortcut)
        self.call("key", shortcut)

    def click(self, x, y):
        self.call("click", x, y)


def rect_dict(rect):
    return {"x": rect.left, "y": rect.top, "width": rect.right - rect.left, "height": rect.bottom - rect.top}


class WindowsDesktop:
    def __init__(self, app):
        self.app = app
        if app.name.lower() not in {"arena.exe", "avenue.exe"} or not app.is_file():
            raise ValueError("Select Arena.exe or Avenue.exe.")
        self.user = ct.WinDLL("user32", use_last_error=True)
        self.kernel = ct.WinDLL("kernel32", use_last_error=True)
        self.window_enum = ct.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)
        self.monitor_enum = ct.WINFUNCTYPE(wt.BOOL, wt.HANDLE, wt.HDC, ct.POINTER(wt.RECT), wt.LPARAM)
        self._setup_signatures()
        self.user.SetProcessDPIAware()

    def _setup_signatures(self):
        class MonitorInfo(ct.Structure):
            _fields_ = [("size", wt.DWORD), ("monitor", wt.RECT), ("work", wt.RECT),
                        ("flags", wt.DWORD), ("device", wt.WCHAR * 32)]

        self.monitor_info = MonitorInfo
        for dll, definitions in (
            (self.user, {
                "EnumWindows": ([self.window_enum, wt.LPARAM], wt.BOOL),
                "EnumChildWindows": ([wt.HWND, self.window_enum, wt.LPARAM], wt.BOOL),
                "EnumDisplayMonitors": ([wt.HDC, ct.POINTER(wt.RECT), self.monitor_enum, wt.LPARAM], wt.BOOL),
                "GetMonitorInfoW": ([wt.HANDLE, ct.POINTER(MonitorInfo)], wt.BOOL),
                "GetForegroundWindow": ([], wt.HWND),
                "GetWindowThreadProcessId": ([wt.HWND, ct.POINTER(wt.DWORD)], wt.DWORD),
                "GetWindowRect": ([wt.HWND, ct.POINTER(wt.RECT)], wt.BOOL),
                "GetCursorPos": ([ct.POINTER(wt.POINT)], wt.BOOL),
                "IsWindowVisible": ([wt.HWND], wt.BOOL),
                "IsWindowEnabled": ([wt.HWND], wt.BOOL),
                "GetWindowTextW": ([wt.HWND, wt.LPWSTR, ct.c_int], ct.c_int),
                "GetClassNameW": ([wt.HWND, wt.LPWSTR, ct.c_int], ct.c_int),
                "SetForegroundWindow": ([wt.HWND], wt.BOOL),
                "ShowWindow": ([wt.HWND, ct.c_int], wt.BOOL),
                "IsIconic": ([wt.HWND], wt.BOOL),
                "SendMessageTimeoutW": ([wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM, wt.UINT,
                                        wt.UINT, ct.POINTER(ct.c_size_t)], wt.LPARAM),
                "SetCursorPos": ([ct.c_int, ct.c_int], wt.BOOL),
                "keybd_event": ([ct.c_ubyte, ct.c_ubyte, wt.DWORD, ct.c_size_t], None),
                "mouse_event": ([wt.DWORD, wt.DWORD, wt.DWORD, wt.DWORD, ct.c_size_t], None),
            }),
            (self.kernel, {
                "OpenProcess": ([wt.DWORD, wt.BOOL, wt.DWORD], wt.HANDLE),
                "QueryFullProcessImageNameW": ([wt.HANDLE, wt.DWORD, wt.LPWSTR, ct.POINTER(wt.DWORD)], wt.BOOL),
                "CloseHandle": ([wt.HANDLE], wt.BOOL),
            }),
        ):
            for name, (arguments, result) in definitions.items():
                function = getattr(dll, name)
                function.argtypes, function.restype = arguments, result

    def pid(self, hwnd):
        pid = wt.DWORD()
        self.user.GetWindowThreadProcessId(hwnd, ct.byref(pid))
        return pid.value

    def owns(self, pid):
        if not pid:
            return False
        handle = self.kernel.OpenProcess(0x1000, False, pid)
        if not handle:
            return False
        try:
            text = ct.create_unicode_buffer(32768)
            size = wt.DWORD(len(text))
            return bool(self.kernel.QueryFullProcessImageNameW(handle, 0, text, ct.byref(size))) and (
                os.path.normcase(text.value) == os.path.normcase(str(self.app))
            )
        finally:
            self.kernel.CloseHandle(handle)

    def window_text(self, hwnd, get_class=False):
        text = ct.create_unicode_buffer(512)
        getter = self.user.GetClassNameW if get_class else self.user.GetWindowTextW
        getter(hwnd, text, len(text))
        return text.value

    def windows(self):
        rows, known = [], {}

        @self.window_enum
        def collect(hwnd, _):
            if not self.user.IsWindowVisible(hwnd):
                return True
            pid = self.pid(hwnd)
            if pid not in known:
                known[pid] = self.owns(pid)
            if known[pid]:
                frame = wt.RECT()
                if self.user.GetWindowRect(hwnd, ct.byref(frame)):
                    rows.append({"handle": hwnd, "pid": pid, "title": self.window_text(hwnd),
                                 "frame": rect_dict(frame)})
            return True

        self.user.EnumWindows(collect, 0)
        return rows

    def inspect(self):
        monitors = []

        @self.monitor_enum
        def collect(handle, _, _rect, _data):
            info = self.monitor_info()
            info.size = ct.sizeof(info)
            if self.user.GetMonitorInfoW(handle, ct.byref(info)):
                monitors.append({"id": info.device, "name": info.device, "primary": bool(info.flags & 1),
                                 "frame": rect_dict(info.monitor)})
            return True

        self.user.EnumDisplayMonitors(None, None, collect, 0)
        windows = self.windows()
        instances = {row["pid"] for row in windows}
        point = wt.POINT()
        self.user.GetCursorPos(ct.byref(point))
        return {"windows": [{"title": row["title"], "frame": row["frame"]} for row in windows],
                "displays": monitors, "running": len(instances) == 1, "multiple_instances": len(instances) > 1,
                "focused": self.owns(self.pid(self.user.GetForegroundWindow())),
                "pointer": {"x": point.x, "y": point.y}}

    def activate(self):
        windows = self.windows()
        if len({row["pid"] for row in windows}) != 1:
            raise DesktopError("Open a single instance of Resolume in the local desktop session.")
        if self.owns(self.pid(self.user.GetForegroundWindow())):
            return
        titled = [row for row in windows if row["title"]]
        handle = (titled or windows)[0]["handle"]
        if self.user.IsIconic(handle):
            self.user.ShowWindow(handle, 9)
        self.user.SetForegroundWindow(handle)
        deadline = time.monotonic() + 1.7
        while time.monotonic() < deadline:
            if self.owns(self.pid(self.user.GetForegroundWindow())):
                return
            time.sleep(0.06)
        raise DesktopError("Windows kept Resolume in the background.")

    def key(self, shortcut):
        parts = key_parts(shortcut)
        if not self.owns(self.pid(self.user.GetForegroundWindow())):
            raise DesktopError("Resolume lost focus.")
        special = {"primary": 0x11, "ctrl": 0x11, "shift": 0x10, "alt": 0x12,
                   "return": 0x0D, "enter": 0x0D, "escape": 0x1B, "tab": 0x09,
                   "space": 0x20, "left": 0x25, "up": 0x26, "right": 0x27, "down": 0x28}
        keys = [special[part] if part in special else ord(part.upper()) for part in parts]
        for code in keys:
            self.user.keybd_event(code, 0, 0, 0)
        for code in reversed(keys):
            self.user.keybd_event(code, 0, 2, 0)

    def click(self, x, y):
        if not self.owns(self.pid(self.user.GetForegroundWindow())):
            raise DesktopError("Resolume lost focus.")
        if not self.user.SetCursorPos(round(x), round(y)):
            raise DesktopError("Windows rejected the cursor position.")
        self.user.mouse_event(0x0002, 0, 0, 0, 0)
        self.user.mouse_event(0x0004, 0, 0, 0, 0)

    def open(self, project=None):
        state = self.inspect()
        if state["multiple_instances"]:
            raise DesktopError("Multiple instances of Resolume are running.")
        if not state["running"]:
            subprocess.Popen([str(self.app)], cwd=self.app.parent)
            if not project:
                return
            deadline = time.monotonic() + 14
            while time.monotonic() < deadline and not self.inspect()["running"]:
                time.sleep(0.2)
        if not project:
            return
        self.activate()
        main = self.user.GetForegroundWindow()
        self.key("primary+o")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            dialog = self.user.GetForegroundWindow()
            if dialog != main and self.owns(self.pid(dialog)) and self.window_text(dialog, True) == "#32770":
                break
            time.sleep(0.08)
        else:
            raise DesktopError("The Open dialog did not appear. Check the desktop session and any unsaved changes.")
        edits = []

        @self.window_enum
        def collect(hwnd, _):
            if self.user.IsWindowVisible(hwnd) and self.user.IsWindowEnabled(hwnd):
                if self.window_text(hwnd, True) == "Edit":
                    edits.append(hwnd)
            return True

        self.user.EnumChildWindows(dialog, collect, 0)
        if len(edits) != 1:
            raise DesktopError("Could not identify the file name field in the Open dialog.")
        text = ct.create_unicode_buffer(str(project))
        result = ct.c_size_t()
        if not self.user.SendMessageTimeoutW(edits[0], 0x000C, 0, ct.addressof(text), 0x0002, 1200, ct.byref(result)):
            raise DesktopError("The Open dialog rejected the project path.")
        if self.user.GetForegroundWindow() != dialog:
            raise DesktopError("The Open dialog lost focus before the project could open.")
        self.key("enter")


def make_desktop(app):
    if sys.platform == "darwin":
        return MacDesktop(app)
    if os.name == "nt":
        return WindowsDesktop(app)
    raise ValueError("The desktop bridge requires Windows or macOS.")
