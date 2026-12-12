#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only

"""Local HTTP interface for the Q-SYS Resolume plugin."""

import argparse
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ipaddress
import json
import math
import os
from pathlib import Path
import secrets
import subprocess
import sys
import threading
import time
from xml.etree import ElementTree

from desktop import DesktopError, key_parts, make_desktop


ACTION_KEYS = {"disable_output": "primary+shift+d", "test_card": "primary+shift+l"}
MAX_REQUEST = 8192


def absolute_path(value, suffix=None):
    if not isinstance(value, str) or not value or "\0" in value:
        raise ValueError("Enter an absolute local path.")
    path = Path(value).expanduser()
    if not path.is_absolute() or (suffix and path.suffix.lower() != suffix):
        raise ValueError(f"Invalid path {value}.")
    return path.resolve()


def named_entries(value, label):
    if not isinstance(value, dict) or len(value) > 128:
        raise ValueError(f"{label} must be an object with up to 128 entries.")
    for key in value:
        if not isinstance(key, str) or not key.strip() or key != key.strip() or len(key) > 100:
            raise ValueError(f"Invalid name in {label}.")
    return value


def validate_recipe(recipe):
    if not isinstance(recipe, dict):
        raise ValueError("Each preset needs a configuration object.")
    steps = recipe.get("steps")
    if not isinstance(steps, list) or not 1 <= len(steps) <= 20:
        raise ValueError("Each preset needs 1 to 20 calibrated steps.")
    total_pause = 0
    for step in steps:
        if not isinstance(step, dict) or {"key", "click"}.intersection(step.keys()) not in ({"key"}, {"click"}):
            raise ValueError("Each step needs a shortcut or a click.")
        pause = step.get("pause_ms", 150)
        if type(pause) is not int or not 0 <= pause <= 2000:
            raise ValueError("pause_ms must be between 0 and 2000.")
        total_pause += pause
        if "key" in step:
            key_parts(step["key"])
        else:
            click = step["click"]
            if not isinstance(click, dict) or not isinstance(click.get("window"), str) or not click["window"].strip():
                raise ValueError("A click step needs the title of the Resolume window.")
            for axis in ("x", "y"):
                ratio = click.get(axis)
                if type(ratio) not in (int, float) or not math.isfinite(ratio) or not 0 <= ratio < 1:
                    raise ValueError("Each click coordinate must be at least 0 and less than 1.")
    if total_pause > 10000:
        raise ValueError("Total pause time per preset must be 10 seconds or less.")
    verification = recipe.get("verify")
    if verification is not None:
        if not isinstance(verification, dict) or not isinstance(verification.get("name"), str) or not verification["name"].strip():
            raise ValueError("verify needs the expected preset name.")
        absolute_path(verification.get("file"), ".xml")
    return recipe


def settings(path):
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError("The configuration must be a JSON object.")
    address = ipaddress.ip_address(data.get("listen", "127.0.0.1"))
    port = data.get("port", 8095)
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError("Invalid port.")
    allowed = [ipaddress.ip_network(entry, strict=False) for entry in data.get("allow", [])]
    if not address.is_loopback and not allowed:
        raise ValueError("Add the Core address to allow when the bridge listens on the network.")
    env = data.get("token_env", "QSYS_RESOLUME_TOKEN")
    if not isinstance(env, str) or not env.isidentifier():
        raise ValueError("token_env must be an environment variable name.")
    app = absolute_path(data.get("app"), ".app" if sys.platform == "darwin" else ".exe")
    if not app.exists():
        raise ValueError(f"Resolume was not found at {app}.")
    projects = {name: absolute_path(value, ".avc")
                for name, value in named_entries(data.get("projects", {}), "projects").items()}
    monitors = named_entries(data.get("monitors", {}), "monitors")
    for name, monitor in monitors.items():
        if not isinstance(monitor, dict) or not isinstance(monitor.get("display_id"), str) or not monitor["display_id"]:
            raise ValueError(f"Set display_id for monitor {name}.")
        index = monitor.get("index")
        if type(index) is not int or not 1 <= index <= 9:
            raise ValueError(f"Set the Resolume output index (1–9) for {name}.")
        if "verify_window" in monitor and (not isinstance(monitor["verify_window"], str)
                                          or not monitor["verify_window"].strip()):
            raise ValueError(f"Invalid verification window title for {name}.")
    presets = {name: validate_recipe(value)
               for name, value in named_entries(data.get("presets", {}), "presets").items()}
    return address, port, allowed, env, app, projects, monitors, presets


def covers(window, display, tolerance=5):
    return all(abs(window[dimension] - display[dimension]) <= tolerance
               for dimension in ("x", "y", "width", "height"))


def updated_preset(path, expected, before):
    try:
        stat = path.stat()
        if stat.st_mtime_ns <= before or stat.st_size > 8 * 1024 * 1024:
            return False
        root = ElementTree.parse(path).getroot()
        return root.tag == "ScreenSetup" and root.get("name") == expected
    except (OSError, ElementTree.ParseError):
        return False


class Controller:
    def __init__(self, desktop, projects, monitors, presets):
        self.desktop = desktop
        self.projects = projects
        self.monitors = monitors
        self.presets = presets

    def status(self):
        return {"service": "qsys-resolume", "platform": sys.platform,
                "monitors": list(self.monitors), "presets": list(self.presets), "version": "1.2.1"}

    def open_project(self, target):
        project = self.projects.get(target)
        if project is None or not project.is_file():
            raise DesktopError("The configured project is unavailable on the workstation.")
        self.desktop.open(project)
        return "sent", f"Asked Resolume to open {target}. The UCI checks the composition through the API."

    def fullscreen(self, target):
        monitor = self.monitors.get(target)
        if not monitor:
            raise DesktopError("This monitor has no configuration.")
        info = self.desktop.inspect()
        display = next((row for row in info["displays"] if row["id"] == monitor["display_id"]), None)
        if display is None:
            raise DesktopError("The configured monitor was not found in the current session.")
        self.desktop.activate()
        self.desktop.key(f"primary+shift+{monitor['index']}")
        title = monitor.get("verify_window")
        if title:
            for _ in range(6):
                time.sleep(0.25)
                windows = self.desktop.inspect()["windows"]
                if any(row["title"] == title and covers(row["frame"], display["frame"]) for row in windows):
                    return "confirmed", f"Resolume output window detected on {target}."
        return "sent", f"Full-screen shortcut sent to {target}."

    def apply_preset(self, target):
        preset = self.presets.get(target)
        if not preset:
            raise DesktopError("This preset has no calibrated sequence.")
        verification = preset.get("verify")
        file = absolute_path(verification["file"], ".xml") if verification else None
        before = file.stat().st_mtime_ns if file and file.exists() else 0
        self.desktop.activate()
        for step in preset["steps"]:
            if "key" in step:
                self.desktop.key(step["key"])
            else:
                info = self.desktop.inspect()
                click = step["click"]
                matches = [row["frame"] for row in info["windows"] if row["title"] == click["window"]]
                if not info.get("focused") or len(matches) != 1:
                    raise DesktopError(f"Could not identify a unique window titled {click['window']}.")
                frame = matches[0]
                if frame["width"] <= 0 or frame["height"] <= 0:
                    raise DesktopError("The expected window has no visible area.")
                x = frame["x"] + frame["width"] * click["x"]
                y = frame["y"] + frame["height"] * click["y"]
                self.desktop.click(x, y)
            pause = step.get("pause_ms", 150)
            if pause:
                time.sleep(pause / 1000)
        if file:
            for _ in range(6):
                if updated_preset(file, verification["name"], before):
                    return "confirmed", f"The Advanced Output state file now reports {target}."
                time.sleep(0.25)
        return "sent", f"The workstation completed the sequence for preset {target}."

    def execute(self, action, target):
        if action == "open_project":
            return self.open_project(target)
        if action == "fullscreen":
            return self.fullscreen(target)
        if action == "apply_preset":
            return self.apply_preset(target)
        if action == "start":
            self.desktop.open()
            return "sent", "Asked the operating system to launch Resolume."
        if action in ACTION_KEYS:
            self.desktop.activate()
            self.desktop.key(ACTION_KEYS[action])
            name = {"disable_output": "Disable Output", "test_card": "Toggle Test Card"}[action]
            return "sent", f"{name} · shortcut sent."
        raise DesktopError("Unknown action.")


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, controller, token, allowed):
        if ":" in address[0]:
            import socket
            self.address_family = socket.AF_INET6
        self.controller, self.token, self.allowed = controller, token, allowed
        self.active = threading.Lock()
        super().__init__(address, Handler)


class Handler(BaseHTTPRequestHandler):
    server_version = "Resolume-QSYS"

    def setup(self):
        super().setup()
        self.connection.settimeout(6)

    def reply(self, status, value):
        body = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def auth(self):
        address = ipaddress.ip_address(self.client_address[0])
        if not address.is_loopback and not any(address in network for network in self.server.allowed):
            self.reply(HTTPStatus.FORBIDDEN, {"state": "error", "detail": "This source address is outside the workstation allowlist."})
            return False
        headers = self.headers.get_all("Authorization", [])
        header = headers[0] if len(headers) == 1 else ""
        if not secrets.compare_digest(header.encode("utf-8"), ("Bearer " + self.server.token).encode("utf-8")):
            self.reply(HTTPStatus.UNAUTHORIZED, {"state": "error", "detail": "Invalid token."})
            return False
        return True

    def do_GET(self):
        if not self.auth():
            return
        if self.path == "/v1/status":
            self.reply(HTTPStatus.OK, self.server.controller.status())
        else:
            self.reply(HTTPStatus.NOT_FOUND, {"state": "error", "detail": "Invalid endpoint."})

    def do_POST(self):
        if not self.auth():
            return
        if self.path != "/v1/action":
            self.reply(HTTPStatus.NOT_FOUND, {"state": "error", "detail": "Invalid endpoint."})
            return
        try:
            lengths = self.headers.get_all("Content-Length", [])
            if len(lengths) != 1 or self.headers.get("Transfer-Encoding"):
                raise ValueError
            length = int(lengths[0])
            if not 1 <= length <= MAX_REQUEST or self.headers.get_content_type() != "application/json":
                raise ValueError
            data = json.loads(self.rfile.read(length))
            if not isinstance(data, dict) or set(data) - {"action", "target"}:
                raise ValueError
            action, target = data.get("action"), data.get("target")
            if not isinstance(action, str) or not 1 <= len(action) <= 40:
                raise ValueError
            if target is not None and (not isinstance(target, str) or not 1 <= len(target) <= 100):
                raise ValueError
        except (ValueError, UnicodeError, TimeoutError):
            self.reply(HTTPStatus.BAD_REQUEST, {"state": "error", "detail": "Invalid request."})
            return
        if not self.server.active.acquire(blocking=False):
            self.reply(HTTPStatus.CONFLICT, {"state": "error", "detail": "The workstation is handling another command."})
            return
        try:
            state, detail = self.server.controller.execute(action, target)
        except (DesktopError, ValueError, OSError, subprocess.SubprocessError) as error:
            self.reply(HTTPStatus.UNPROCESSABLE_ENTITY, {"state": "error", "detail": str(error)})
        else:
            self.reply(HTTPStatus.OK, {"state": state, "detail": detail})
        finally:
            self.server.active.release()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["serve", "inspect", "token"])
    parser.add_argument("--config", type=Path, default=Path("station.json"))
    args = parser.parse_args()
    if args.command == "token":
        print(secrets.token_urlsafe(32))
        return 0
    try:
        address, port, allowed, env, app, projects, monitors, presets = settings(args.config)
        desktop = make_desktop(app)
        if args.command == "inspect":
            print(json.dumps(desktop.inspect(), ensure_ascii=False, indent=2))
            return 0
        token = os.environ.get(env, "")
        if not 24 <= len(token) <= 256 or not token.isascii() or any(char.isspace() for char in token):
            raise ValueError(f"Set {env} to a token generated by bridge.py token.")
        with Server((str(address), port), Controller(desktop, projects, monitors, presets), token, allowed) as server:
            print(f"Bridge listening on {address}:{port}", flush=True)
            server.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        return 0
    except (ValueError, OSError, KeyError, TypeError, DesktopError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
