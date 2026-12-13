# SPDX-License-Identifier: GPL-3.0-only

import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from lupa.lua53 import LuaRuntime, lua_type

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "companion"))
from bridge import Controller, Server, validate_recipe

SOURCE = "\n".join((ROOT / "src" / name).read_text(encoding="utf-8")
                   for name in ("layout.lua", "protocol.lua", "runtime.lua"))
TEST_SDK = """
CLOCK = 100
TICK = nil
DELAYED = {}
package.preload.rapidjson = function()
    return { encode = function(v) return py_encode(v) end, decode = function(v) return py_decode(v) end }
end
Timer = {
    Now = function() return CLOCK end,
    New = function() return { Start = function(self) TICK = self.EventHandler end } end,
    CallAfter = function(fn, delay) table.insert(DELAYED, { fn = fn, at = CLOCK + delay }) end
}
function advance(seconds)
    for i = 1, math.ceil(seconds * 10) do
        CLOCK = CLOCK + .1
        local remaining = {}
        for _, event in ipairs(DELAYED) do
            if event.at <= CLOCK then event.fn() else table.insert(remaining, event) end
        end
        DELAYED = remaining
        TICK()
    end
end
HttpClient = {
    Download = function(req)
        local code, body = py_http("GET", req.Url, "", req.Headers)
        if body == "png-fixture" then body = string.char(137) .. "PNGfixture" end
        req.EventHandler(req, code, body, code == 0 and "timeout" or nil)
    end,
    Upload = function(req)
        local code, body = py_http(req.Method, req.Url, req.Data, req.Headers)
        req.EventHandler(req, code, body)
    end
}
WebSocket = { New = function()
    return { Connect = function(self) self.Connected(self) end,
        Ping = function() end, Write = function(_, text) py_ws(text) end }
end }
UdpSocket = { New = function()
    return { Open = function() end, Send = function(_, host, port, packet)
        py_udp(host, port, #packet, packet:byte(1))
    end }
end }
Crypto = { Base64Encode = function(value) return "aW1hZ2U=" end }
function deliver(frame)
    local s = ResolumeRuntime.socket
    s.Data(s, frame)
end
function setup(arenaPort, editing, bridge)
    Properties, Controls = {page_index={Value=1}}, {}
    for _, p in ipairs(GetProperties()) do Properties[p.Name] = p end
    Properties["Arena Host"].Value = "127.0.0.1"
    Properties["Arena Port"].Value = arenaPort
    Properties["OSC"].Value = true
    Properties["Editing"].Value = editing
    Properties["Bridge Host"].Value = bridge and "127.0.0.1" or ""
    for _, c in ipairs(GetControls(Properties)) do
        assert(not Controls[c.Name], "duplicate control")
        Controls[c.Name] = {String="", Boolean=false, Value=0}
    end
    for i = 1, #GetPages(Properties) do
        Properties.page_index.Value = i
        local layout, graphics = GetControlLayout(Properties)
        local visible = {}
        assert(#graphics > 2)
        for name, entry in pairs(layout) do
            assert(Controls[name], "unknown layout control: " .. name)
            if entry.Style ~= "None" then
                assert(entry.Position[1] >= 0 and entry.Position[2] >= 0)
                assert(entry.Position[1] + entry.Size[1] <= 1200)
                assert(entry.Position[2] + entry.Size[2] <= 750)
                if i == 1 then
                    local x, y = entry.Position[1], entry.Position[2]
                    local right, bottom = x + entry.Size[1], y + entry.Size[2]
                    for _, rect in ipairs(visible) do
                        assert(right <= rect.x or x >= rect.right or bottom <= rect.y or y >= rect.bottom,
                            name .. " overlaps " .. rect.name)
                    end
                    visible[#visible + 1] = { name = name, x = x, y = y, right = right, bottom = bottom }
                end
            end
        end
    end
end
"""


def native(value):
    if lua_type(value) != "table":
        return value
    entries = dict(value.items())
    if entries and set(entries.keys()) == set(range(1, len(entries) + 1)):
        return [native(entries[index]) for index in range(1, len(entries) + 1)]
    return {key: native(entry) for key, entry in entries.items()}


class Harness:
    def __init__(self, transport, *, port=8080, bridge=False, editing=True):
        self.runtime = LuaRuntime(unpack_returned_tuples=True)
        self.io = transport
        self.ws, self.osc = [], []
        g = self.runtime.globals()
        g.py_decode = lambda raw: self.runtime.table_from(json.loads(raw), recursive=True)
        g.py_encode = lambda value: json.dumps(native(value), ensure_ascii=False)
        g.py_http = transport
        g.py_ws = lambda raw: self.ws.append(json.loads(raw))
        g.py_udp = lambda *values: self.osc.append(values)
        self.runtime.execute(TEST_SDK)
        self.runtime.execute(SOURCE)
        g.setup(port, editing, bridge)
        self.runtime.execute(SOURCE)
        self.lua, self.controls = g, g.Controls

    def run(self, seconds=0.4):
        self.lua.advance(seconds)

    def press(self, name, **kwargs):
        control = self.controls[name]
        for key, value in kwargs.items():
            control[key] = value
        control.EventHandler(control)

    def frame(self, message):
        self.lua.deliver(json.dumps(message))


def param(pid, value, **special):
    return {"id": pid, "value": value, **special}


def fake_composition(name="Auditorium"):
    return {
        "name": param(500, name),
        "bypassed": param(55, False),
        "master": param(54, 1, min=0, max=1),
        "decks": [{"id": 1, "name": param(71, "Standby"), "selected": param(72, True)},
                  {"id": 2, "name": param(73, "Event"), "selected": param(74, False)}],
        "columns": [{"id": 91, "name": param(80, "Standby"), "clipconnected": param(81, False)},
                    {"id": 92, "name": param(82, "Talk"), "clipconnected": param(83, False)}],
        "layers": [{"id": 301, "name": param(30, "Background"), "bypassed": param(41, False), "solo": param(42, False),
                    "video": {"opacity": param(43, 1, min=0, max=1)}, "audio": {"volume": param(44, 1, min=0, max=2)},
                    "clips": [{"id": 601, "name": param(60, "Background"), "video": {"opacity": param(61, 1)},
                               "connected": param(62, "Disconnected")}]}],
        "crossfader": {"phase": param(56, 0.5, min=0, max=1)},
        "tempocontroller": {"tempo": param(57, 120, min=20, max=500)},
    }


def merge(target, patch):
    for key, value in patch.items():
        if isinstance(value, dict):
            merge(target.setdefault(key, {}), value)
        else:
            target[key] = value


class FakeArena:
    def __init__(self, minor=29):
        self.comp = fake_composition("Initial")
        self.minor = minor
        self.calls = []
        self.offline = False

    def __call__(self, method, url, data, headers):
        path = url.split("/api/v1", 1)[-1]
        payload = json.loads(data) if data and headers["Content-Type"] == "application/json" else data
        self.calls.append((method, path, payload))
        if url.endswith(":8095/v1/status"):
            return 200, json.dumps({"service": "qsys-resolume", "platform": "test",
                                    "monitors": ["Main LED"], "presets": ["Stage LED"]})
        if url.endswith(":8095/v1/action"):
            if payload["action"] == "open_project":
                self.comp = fake_composition("Auditorium")
                self.offline = False
            return 200, json.dumps({"state": "sent", "detail": "Simulated action"})
        if self.offline:
            return 0, ""
        if method == "GET" and path == "/product":
            return 200, json.dumps({"name": "Arena", "major": 7, "minor": self.minor, "micro": 2})
        if method == "GET" and path == "/composition":
            return 200, json.dumps(self.comp)
        if method == "GET" and (path.startswith("/composition/clips/by-id/") and path.endswith("/thumbnail")
                                or path == "/monitors/snapshot"):
            return 200, "png-fixture"
        if method == "POST" and path == "/composition/open":
            if self.minor < 24:
                return 404, ""
            self.comp = fake_composition("Auditorium")
        elif method == "POST" and path == "/composition/decks/by-id/2/select":
            for deck in self.comp["decks"]:
                deck["selected"]["value"] = deck["id"] == 2
        elif method == "POST" and path == "/composition/columns/by-id/91/connect":
            self.comp["columns"][0]["clipconnected"]["value"] = True
        elif method == "PUT" and path.startswith("/composition/layers/by-id/"):
            layer_id = int(path.rsplit("/", 1)[-1])
            target = next(layer for layer in self.comp["layers"] if layer["id"] == layer_id)
            merge(target, payload)
        elif method == "PUT" and path == "/composition":
            merge(self.comp, payload)
        elif path.endswith("/clear") or path == "/composition/disconnect-all":
            self.comp["columns"][0]["clipconnected"]["value"] = False
        elif method == "GET":
            return 404, ""
        return 204, ""


class PluginTests(unittest.TestCase):
    def test_english_layout_preserves_prior_configuration_when_available(self):
        runtime = LuaRuntime()
        runtime.execute(SOURCE)
        plugin = runtime.globals()
        properties = runtime.table_from({
            "Auxiliar Host": {"Value": "10.0.0.4"}, "Auxiliar Port": {"Value": 8096},
            "Miniaturas na grade": {"Value": False}, "Edição": {"Value": True},
        }, recursive=True)
        migrated = plugin.RectifyProperties(properties)
        self.assertEqual(migrated["Bridge Host"].Value, "10.0.0.4")
        self.assertEqual(migrated["Bridge Port"].Value, 8096)
        self.assertFalse(migrated["Grid Thumbnails"].Value)
        self.assertEqual([page.name for page in plugin.GetPages(migrated).values()],
                         ["Live", "Layers & Clips", "Outputs", "Preview", "Setup", "Editing"])
        layout = plugin.GetControlLayout(migrated)[0]
        self.assertEqual(layout.RunShow.Legend, "Start Show")
        self.assertEqual(layout.GridFire.Legend, "Play Clip")
        self.assertEqual(layout.FullScreen.Legend, "Full Screen")
        credit = "Developed by Aron Scolaro  ·  GPLv3"
        for page_index in range(1, 7):
            migrated.page_index = runtime.table_from({"Value": page_index})
            _, graphics = plugin.GetControlLayout(migrated)
            positions = [g.ZOrder for g in graphics.values() if g.ZOrder not in (None, 0)]
            self.assertEqual(len(positions), len(set(positions)), page_index)
            self.assertTrue(any(graphic.Text == credit for graphic in graphics.values()), page_index)

    def configured(self, minor=29):
        arena = FakeArena(minor)
        driver = Harness(arena, bridge=True)
        driver.press("BridgeToken", String="simulated-token-not-a-secret")
        config = {"projects": [{"name": "Auditorium", "file": "C:/Shows/Auditorium Café #1.avc", "expected": "Auditorium",
                                "deck": "Event", "column": "Standby",
                                "output": {"action": "fullscreen", "target": "Main LED"}}],
                  "osc": [{"name": "Cue OSC", "address": "/composition/connectnextcolumn", "args": [1]}]}
        driver.controls.ProfileJSON.String = json.dumps(config)
        driver.press("SaveConfig")
        driver.press("Project", String="Auditorium")
        driver.run()
        return arena, driver

    def test_modern_show_sequence_has_real_state(self):
        arena, driver = self.configured()
        self.assertTrue(driver.controls.Online.Boolean)
        driver.press("RunShow")
        driver.run(3)
        self.assertFalse(driver.controls.Busy.Boolean)
        self.assertEqual(driver.controls.Composition.String, "Auditorium")
        self.assertIn("Event", driver.controls.ActiveDeck.String)
        self.assertEqual(driver.controls.Cue1.Color, "#006c60")
        ordered = [path for method, path, _ in arena.calls if method == "POST"]
        self.assertEqual(ordered, ["/composition/open", "/composition/decks/by-id/2/select",
                                  "http://127.0.0.1:8095/v1/action", "/composition/columns/by-id/91/connect"])
        upload = next(body for method, path, body in arena.calls if path == "/composition/open")
        self.assertIn("Auditorium%20Caf%C3%A9%20%231.avc", upload)

    def test_legacy_and_controls(self):
        arena, driver = self.configured(13)
        driver.press("Load")
        driver.run(1.2)
        self.assertEqual(driver.controls.Composition.String, "Auditorium")
        self.assertIn({"action": "open_project", "target": "Auditorium"},
                      [body for method, _, body in arena.calls if method == "POST"])
        driver.press("Opacity1", Value=40)
        driver.press("Opacity1", Value=37)
        driver.run()
        writes = [body for method, path, body in arena.calls if method == "PUT" and "layers" in path]
        self.assertEqual(writes, [{"video": {"opacity": {"value": .37}}}])
        driver.press("Solo1", Boolean=True)
        driver.press("Blackout", Boolean=True)
        driver.controls.Tempo.String = "113,5"
        driver.press("TempoApply")
        driver.run(.8)
        self.assertTrue(arena.comp["bypassed"]["value"])
        self.assertTrue(arena.comp["layers"][0]["solo"]["value"])
        self.assertEqual(arena.comp["tempocontroller"]["tempo"]["value"], 113.5)
        driver.press("Cue1")
        driver.run()
        driver.frame({"type": "parameter_update", "id": 83, "value": True})
        driver.run(.2)
        self.assertEqual(driver.controls.Cue2.Color, "#006c60")
        driver.press("DisconnectAll")
        driver.run()
        self.assertIn(("POST", "/composition/layers/by-id/301/clear", ""), arena.calls)
        driver.press("OSCMacro", String="Cue OSC")
        driver.press("OSCTrigger")
        self.assertEqual(driver.osc[0][:2], ("127.0.0.1", 7000))
        self.assertEqual(driver.osc[0][3], ord("/"))

    def test_invalid_catalog_preserves_configuration_and_offline_blocks_triggers(self):
        arena, driver = self.configured()
        driver.controls.ProfileJSON.String = '{"projects":{"Auditorium":{}}}'
        driver.press("SaveConfig")
        self.assertIn("list of up to", driver.controls.ConfigStatus.String)
        self.assertEqual(driver.controls.Project.Choices[1], "Auditorium")
        arena.offline = True
        driver.lua.ResolumeRuntime.socket.Closed()
        driver.run(15)
        self.assertFalse(driver.controls.Online.Boolean)
        driver.press("Cue1")
        driver.run()
        self.assertFalse(any("connect" in path for method, path, _ in arena.calls if method == "POST"))

    def test_preview_and_unknown_show_do_not_dispatch_on_stale_state(self):
        arena, driver = self.configured()
        driver.controls.PreviewClip.String = "1 · Background"
        driver.press("GetThumbnail")
        driver.run()
        self.assertIn("Thumbnail", driver.controls.PreviewStatus.String)
        self.assertIn("IconData", driver.controls.PreviewImage.Legend)
        invalid = {"projects": [{"name": "Auditorium", "file": "C:/Shows/Auditorium.avc", "expected": "Different name",
                                 "deck": "Event", "column": "Standby"}]}
        driver.controls.ProfileJSON.String = json.dumps(invalid)
        driver.press("SaveConfig")
        driver.press("RunShow")
        driver.run(78)
        self.assertIn("Timed out", driver.controls.Failure.String)
        self.assertFalse(any("select" in path or "connect" in path
                             for method, path, _ in arena.calls if method == "POST"))

    def test_clip_grid_paginates_highest_layers_first_and_operates_displayed_slots(self):
        arena = FakeArena()
        for i in range(2, 7):
            arena.comp["layers"].append({
                "id": 300 + i, "name": param(700 + i, f"Layer {i}"), "bypassed": param(750 + i, False),
                "video": {"opacity": param(800 + i, 1, min=0, max=1)},
                "clips": [{"id": 600 + i, "name": param(900 + i, f"Clip {i}"),
                           "video": {"opacity": param(940 + i, 1)}, "connected": param(980 + i, "Connected")}]
            })
        driver = Harness(arena)
        driver.run(.8)
        self.assertEqual(driver.controls.GridLayer1.String, "Layer 6")
        self.assertEqual(driver.controls.GridLayer5.String, "Layer 2")
        self.assertIn("IconData", driver.controls.GridImage1_1.Legend)
        self.assertEqual(driver.controls.GridTitle1_1.Color, "#006c60")
        self.assertTrue(driver.controls.GridTitle1_2.IsDisabled)
        driver.press("GridSelect", Boolean=True)
        driver.press("GridTitle1_1")
        driver.run()
        self.assertEqual(driver.controls.GridSelectedName.String, "Clip 6")
        self.assertEqual(driver.controls.GridTitle1_1.Color, "#704d17")
        self.assertFalse(any(method == "POST" for method, _, _ in arena.calls))
        driver.press("GridFire")
        driver.run()
        self.assertIn(("POST", "/composition/clips/by-id/606/connect", ""), arena.calls)
        driver.press("GridOpacity1", Value=58)
        driver.run()
        self.assertEqual(arena.comp["layers"][-1]["video"]["opacity"]["value"], .58)
        self.assertEqual(arena.comp["layers"][0]["video"]["opacity"]["value"], 1)
        driver.press("GridLayerNext")
        driver.run()
        self.assertEqual(driver.controls.GridLayer1.String, "Background")
        self.assertTrue(driver.controls.GridFire.IsDisabled)
        driver.press("GridDeck2")
        driver.run(1.4)
        self.assertEqual(driver.controls.GridDeck2.Color, "#006c60")
        self.assertIn("Event", driver.controls.ActiveDeck.String)

    def test_grid_discards_a_queued_trigger_when_the_active_deck_changes(self):
        arena, driver = self.configured()
        driver.press("GridImage1_1")
        arena.comp["decks"][0]["selected"]["value"] = False
        arena.comp["decks"][1]["selected"]["value"] = True
        driver.frame({"type": "composition_update", "value": arena.comp})
        driver.run(.5)
        self.assertTrue(driver.controls.GridFire.IsDisabled)
        self.assertNotIn(("POST", "/composition/clips/by-id/601/connect", ""), arena.calls)

    def test_master_and_snapshot_are_available_from_operation(self):
        arena, driver = self.configured()
        driver.controls.ProfileJSON.String = '{"snapshot":"/monitors/snapshot"}'
        driver.press("SaveConfig")
        driver.run()
        driver.press("MasterLevel", Value=62)
        driver.press("GetSnapshot")
        driver.run(.5)
        self.assertEqual(arena.comp["master"]["value"], .62)
        self.assertEqual(driver.controls.OutputPreviewInfo.String, "Captured")
        self.assertIn("IconData", driver.controls.OutputImage.Legend)


class FakeDesktop:
    def __init__(self):
        self.calls = []
        self.focus = True
        self.window = {"title": "Advanced Output", "frame": {"x": 90, "y": 60, "width": 1000, "height": 600}}

    def inspect(self):
        return {"displays": [{"id": "2", "frame": {"x": 1300, "y": 0, "width": 1280, "height": 720}}],
                "windows": [self.window], "focused": self.focus}

    def activate(self):
        self.calls.append("activate")

    def key(self, value):
        self.calls.append(value)

    def click(self, x, y):
        self.calls.append((x, y))

    def open(self, project=None):
        self.calls.append(project)


class BridgeTests(unittest.TestCase):
    def test_authenticated_bridge_and_calibrated_actions(self):
        token = "only-a-test-key-that-is-not-real"
        desktop = FakeDesktop()
        preset = validate_recipe({"steps": [{"key": "primary+shift+a", "pause_ms": 0},
                                            {"click": {"window": "Advanced Output", "x": 0.2, "y": 0.5},
                                             "pause_ms": 0}]})
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp) / "Demo.avc"
            project.write_bytes(b"fixture")
            controller = Controller(desktop, {"Demo": project}, {"LED": {"display_id": "2", "index": 2}},
                                    {"Stage": preset})
            with Server(("127.0.0.1", 0), controller, token, []) as server:
                worker = threading.Thread(target=server.serve_forever, daemon=True)
                worker.start()
                root = f"http://127.0.0.1:{server.server_port}/v1"

                def call(suffix, body=None, authorized=True):
                    req = Request(root + suffix, data=json.dumps(body).encode() if body else None)
                    if authorized:
                        req.add_header("Authorization", "Bearer " + token)
                    req.add_header("Content-Type", "application/json")
                    try:
                        with urlopen(req, timeout=4) as response:
                            return response.status, json.load(response)
                    except HTTPError as error:
                        with error:
                            return error.code, json.load(error)

                try:
                    self.assertEqual(call("/status", authorized=False)[0], 401)
                    self.assertEqual(call("/status")[1]["monitors"], ["LED"])
                    self.assertEqual(call("/action", {"action": "open_project", "target": "Demo"})[1]["state"], "sent")
                    self.assertEqual(call("/action", {"action": "open_project", "target": "../other.avc"})[0], 422)
                    self.assertEqual(call("/action", {"action": "fullscreen", "target": "LED"})[1]["state"], "sent")
                    self.assertEqual(call("/action", {"action": "apply_preset", "target": "Stage"})[1]["state"], "sent")
                    desktop.focus = False
                    self.assertEqual(call("/action", {"action": "apply_preset", "target": "Stage"})[0], 422)
                    self.assertIn("primary+shift+2", desktop.calls)
                    self.assertEqual(desktop.calls.count((290, 360)), 1)
                finally:
                    server.shutdown()
                    worker.join(2)
