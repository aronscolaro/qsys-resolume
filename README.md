# Resolume Control for Q-SYS

![Version 1.2.3](docs/badges/version.svg) ![Q-SYS Designer 10.5.1 F6](docs/badges/designer.svg) [![License GPLv3](docs/badges/license.svg)](LICENSE)

Launch clips, control layers and inspect output from Resolume Arena or Avenue through a Q-SYS Core. An optional desktop bridge handles workstation output functions.

[![Download Q-SYS ZIP](docs/badges/download.svg)](https://github.com/aronscolaro/qsys-resolume/raw/refs/heads/main/downloads/qsys-resolume.zip)　[SHA-256](downloads/SHA256SUMS.txt)　·　**Developed by Aron Scolaro**　·　[aronscolaro.com](https://aronscolaro.com)

![Resolume Live panel with an empty clip grid and no workstation connected](docs/images/resolume-01-live.png)

The Live grid is waiting for the workstation. Configure the Arena host and load a composition to populate the grid.

Set **Arena Host** and the web server port. Use **Validate Catalog** on Setup before making the commands available on the operator UCI.

Extract the ZIP and install **Plugins/Resolume-Control.qplugx**. Keep one installed copy per plugin ID.

## Panels and properties

Captured in Q-SYS Designer 10.5.1 on Windows in local emulation (F6).

<details>
<summary>Workstation and bridge properties</summary>

![Resolume host, OSC, bridge and thumbnail options](docs/images/resolume-properties.png)

</details>

<details>
<summary>Setup and catalog validation</summary>

![Setup page with blank bridge token and catalog validation controls](docs/images/resolume-02-setup.png)

</details>

## Installation

1. Open `Plugins/Resolume-Control.qplugx` on Windows with Q-SYS Designer or copy it to the Designer Plugins folder. Add **Video → Resolume Control** to the schematic.
2. In Resolume, enable **Preferences → Webserver → Enable Webserver & REST API**. Set **Arena Host** and **Arena Port** in the plugin properties. Resolume uses port 8080 by default. The Core needs network access to the Resolume workstation.
3. On **Setup**, paste `examples/catalog.json`, update paths and names, and press **Validate Catalog**. The composition files and media live on the Resolume workstation.
4. Follow the [UCI setup guide](uci/UCI-Setup.md) for the touch panel. Use **Emulate** for initial checks in Designer.
5. To send OSC commands, enable **OSC** in the plugin properties and in **Preferences → OSC** in Resolume. The default incoming port is 7000. Check addresses and argument types in **Shortcuts → Edit OSC** and add each command to the `osc` list in the catalog.

When upgrading from an earlier release, use the new plugin file and review **Bridge Host**, **Bridge Port**, **Grid Thumbnails**, and **Editing** in Designer. This release uses the original plugin ID and control names. Recopy the panels to refresh labels in an existing UCI. Composition, deck, and clip names come from Resolume.

The UCI connects through the Core. The Core uses HTTP and OSC on the AV network to reach the workstation. Restrict access to the devices that need control. Q-SYS 10.0 includes scripting and UCI deployment. For Q-SYS 9.x, check the free activation that applies to the Core model. [Q-SYS release notes](https://help.qsys.com/q-sys_10.0/Content/Release_Notes.htm)

[View the example operator UCI](uci/Control-Panel-Credit.png)

## Operation

**Load** opens a composition from the catalog. **Start Show** also selects the deck, switches the configured output, and triggers the opening column. The plugin checks the internal composition name and the active deck. Set `expected` to the name reported by Resolume, which can differ from the filename. Use a unique internal name for each composition in the catalog.

The **Live** grid shows eight columns by five layers, with the highest layers at the top. Use the arrows to change banks. Tap a header to trigger a column and tap a slot to play a clip. Enable **Select** to inspect slots locally and use **Play Clip** to trigger the selected clip. Green indicates playback reported by Resolume and amber marks the local selection. Switch decks using the tabs or the deck selector below the grid.

The grid requests thumbnails individually from the API. Each cell keeps its caption while a thumbnail is loading or when the thumbnail is unavailable or exceeds 36 KB. Use **Grid Thumbnails** to control loading. Press **B** to toggle bypass, **S** to toggle solo, and **×** to clear the layer.

**Layers & Clips** includes volume, crossfade, and triggering by column name, `#position`, or `id:<id>`. **Preview** retrieves the chosen clip thumbnail. To enable **Capture** on the output panel, set `snapshot` to an endpoint under `/monitors/` from the Swagger reference for the installed version. Use an endpoint that returns a PNG or JPEG up to 1 MB. The output panel displays the last captured frame.

**Blackout** controls composition bypass. Its button and pin show the state returned by the API. Directly routed slices can bypass the composition. Verify blackout on every physical output. Use the pin to trigger blanking on the video processor when that path provides a black picture while maintaining signal.

Enable **Editing** for the parameter inspector and actions including opening media and sources, adding effects, duplicating and reordering items, removing content, saving, and undo. To edit a clip, select its layer in **Layers & Clips**, then select the clip in **Editing**. Use the `file:///`, `source:///`, and `effect:///` URIs supported by the installation. Availability varies by Resolume version. Command acceptance indicates receipt by Resolume. Clip highlighting follows the playback state reported by the composition.

## Desktop bridge

The bridge runs in the workstation's graphical session with **Python 3.10+**. The package includes a universal macOS helper for macOS 13 and later. On macOS, grant Accessibility permission and keep the desktop session available. On Windows, use the same account and privilege level as Resolume and keep the session unlocked. The OS must allow the bridge to bring Resolume to the foreground for keyboard commands.

1. Copy `examples/station-windows.json` or `examples/station-macos.json` to `station.json`. Update `app` and `projects`. Each name in `projects` must match `bridge_project` in the Q-SYS catalog.
2. Run `python companion/bridge.py inspect --config station.json` to find display IDs and Resolume window titles. Enter the system display ID as `display_id` and the associated number in Resolume's **Output → Fullscreen** menu as `index`.
3. Generate a token with `python companion/bridge.py token`. Set the `QSYS_RESOLUME_TOKEN` environment variable to that value. To allow Core access, set `listen` to the workstation's local IP address and add the Core IP to `allow`. The examples use loopback for local checks.
4. Run `python companion/bridge.py serve --config station.json`. Set **Bridge Host** and **Bridge Port** in the plugin. On **Setup**, paste the same token and press **Check Bridge**.
5. When Resolume 7.24 or later is online, the plugin attempts to open compositions through the API. The bridge also supports opening projects with earlier versions and starting Resolume on the workstation. [Resolume 7.24 release notes](https://resolume.com/blog/32999)

## Output calibration

- **Full screen.** The bridge sends the documented shortcut for the selected output index. Verify the relationship between the OS display list and the Resolume menu in a test session. To verify an output window, set optional `verify_window` to its exact title. The bridge checks the window title and bounds on the configured display.
- **Mapping presets.** Create and save the preset in Advanced Output. Use `examples/preset-calibration.json` as the format for a sequence in the workstation's `presets` object. Replace the example window titles and coordinates using the window size planned for operation. The inspection command reports the window rectangle and pointer position. For each axis, use `(pointer position - window origin) / window size`. The usual sequence opens Advanced Output, selects the preset, and clicks **Save & Close**.
- **Output feedback.** **Sent** means the bridge completed the shortcut or sequence. For a preset configured with `verify`, **Confirmed** means the Advanced Output state file was updated and reported the chosen preset. For the test card and disabling output, the bridge reports shortcut delivery. Check the actual picture on each display during commissioning.
- **Recovery.** The UCI shows connection status. On reconnection, the plugin reloads the composition and the WebSocket subscriptions. It clears queued commands when the session is lost or another show starts.

## Build and tests

Run `python3 build.py` from the source folder to build the ZIP on macOS. Use `python3 build.py --plugin-only` to build just the `.qplug`. To run the Lua and HTTP bench tests, install `lupa` in a test environment and run `python -m unittest discover -s tests -v` in this folder.

[Resolume REST API](https://resolume.com/docs/restapi/), [Resolume WebSocket API](https://resolume.com/support/en/websocket-api), [Output shortcuts](https://resolume.com/support/en/shortcuts), [Advanced Output](https://resolume.com/support/en/advanced-output), [Q-SYS plugin framework](https://help.qsys.com/DeveloperHelp/Content/Code_Examples/Basic_Plugin_Framework.htm)

## Author and license

Copyright (C) 2026 Aron Scolaro. [aronscolaro.com](https://aronscolaro.com)

This project is licensed under the GNU General Public License version 3 only (GPL-3.0-only). The release package includes the matching source and build script. [License text](LICENSE)
