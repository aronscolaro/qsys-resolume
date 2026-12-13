-- Developed by Aron Scolaro
-- SPDX-License-Identifier: GPL-3.0-only

PluginInfo = {
    Name = "Video~Resolume Control",
    Version = "1.2.3.0",
    BuildVersion = "1.2.3.0",
    Id = "2040405d-4578-4d35-949b-e45ac2f778d6",
    Author = "Aron Scolaro",
    Description = "Control Resolume Arena or Avenue from a Q-SYS Core."
}

local CUE_COUNT, LAYER_COUNT, CLIP_COUNT = 8, 5, 8
local DECK_TAB_COUNT = 4
local PAGES = { "Live", "Layers & Clips", "Outputs", "Preview", "Setup", "Editing" }
local LEGACY_PROPERTIES = {
    ["Bridge Host"] = "Auxiliar Host",
    ["Bridge Port"] = "Auxiliar Port",
    ["Grid Thumbnails"] = "Miniaturas na grade",
    Editing = "Edição"
}

local function propertyEntry(props, name)
    local legacyName = LEGACY_PROPERTIES[name]
    return props[name] or (legacyName and props[legacyName])
end

local function propertyValue(props, name)
    local entry = propertyEntry(props, name)
    return entry and entry.Value
end

local COLORS = {
    background = { 16, 20, 26 }, panel = { 26, 32, 41 }, field = { 40, 48, 60 },
    line = { 70, 82, 99 }, ink = { 241, 244, 248 }, muted = { 179, 191, 206 },
    grid = { 15, 22, 31 }, row = { 33, 41, 53 },
    accent = { 0, 106, 95 }, danger = { 104, 36, 46 }, select = { 112, 77, 23 }
}

local function gridControl(prefix, row, column)
    return ("%s%d_%d"):format(prefix, row, column)
end

function GetColor()
    return COLORS.accent
end

function GetPrettyName()
    return "Resolume Control"
end

function GetProperties()
    return {
        { Name = "Arena Host", Type = "string", Value = "" },
        { Name = "Arena Port", Type = "integer", Min = 1, Max = 65535, Value = 8080 },
        { Name = "OSC", Type = "boolean", Value = false },
        { Name = "OSC Port", Type = "integer", Min = 1, Max = 65535, Value = 7000 },
        { Name = "Bridge Host", Type = "string", Value = "" },
        { Name = "Bridge Port", Type = "integer", Min = 1, Max = 65535, Value = 8095 },
        { Name = "Grid Thumbnails", Type = "boolean", Value = true },
        { Name = "Editing", Type = "boolean", Value = false }
    }
end

function RectifyProperties(props)
    for _, definition in ipairs(GetProperties()) do
        if not props[definition.Name] then
            local prior = propertyEntry(props, definition.Name)
            if prior then definition.Value = prior.Value end
            props[definition.Name] = definition
        end
    end
    return props
end

function GetPages(props)
    local pages = {}
    local count = propertyValue(props, "Editing") and #PAGES or #PAGES - 1
    for i = 1, count do pages[i] = { name = PAGES[i] } end
    return pages
end

function GetControls(props)
    local controls = {}
    local function add(name, kind, extra, pin)
        local item = { Name = name, ControlType = kind, Count = 1 }
        for k, v in pairs(extra or {}) do item[k] = v end
        if pin then item.UserPin, item.PinStyle = true, pin end
        controls[#controls + 1] = item
    end
    local function buttons(list, buttonType, pin)
        for _, name in ipairs(list) do add(name, "Button", { ButtonType = buttonType }, pin) end
    end

    buttons({ "Load", "RunShow", "FireColumn", "PreviousCue", "NextCue", "DisconnectAll" }, "Trigger", "Input")
    buttons({ "Blackout" }, "Toggle", "Both")
    buttons({ "GridSelect" }, "Toggle")
    buttons({ "CueBankPrev", "CueBankNext", "LayerBankPrev", "LayerBankNext", "ClipBankPrev", "ClipBankNext",
        "ClipClear", "DeckApply", "OSCTrigger", "Refresh", "SaveConfig", "CheckBridge", "StartArena",
        "FullScreen", "DisableOutput", "ApplyPreset", "TestCard", "GetThumbnail", "GetSnapshot", "PreviewImage",
        "GridLayerPrev", "GridLayerNext", "GridFire", "GridSelectedImage", "OutputImage" }, "Trigger")
    for _, name in ipairs({ "Online", "Busy" }) do add(name, "Indicator", { IndicatorType = "Led" }, "Output") end
    for _, name in ipairs({ "Status", "Failure", "Composition", "ActiveDeck", "ActiveCues",
        "OutputStatus", "Product" }) do add(name, "Indicator", { IndicatorType = "Text" }, "Output") end
    for _, name in ipairs({ "CueBank", "LayerBank", "ClipBank", "Connection", "BridgeStatus",
        "MasterStatus", "ConfigStatus", "PreviewStatus", "GridLayerRange", "GridSelectedName",
        "GridSelectedInfo", "OutputPreviewInfo" }) do add(name, "Indicator", { IndicatorType = "Text" }) end
    for _, name in ipairs({ "Project", "Deck", "Column", "Layer", "Monitor", "Preset", "OSCMacro",
        "ProfileJSON", "SavedCatalog", "BridgeToken", "PreviewClip" }) do
        add(name, "Text", nil, (name == "Project" or name == "Column") and "Input" or nil)
    end
    add("Crossfade", "Knob", { ControlUnit = "Percent", Min = 0, Max = 100 })
    add("MasterLevel", "Knob", { ControlUnit = "Percent", Min = 0, Max = 100 })
    add("Tempo", "Text")
    buttons({ "TempoApply" }, "Trigger")

    for i = 1, CUE_COUNT do buttons({ "Cue" .. i }, "Trigger", "Input") end
    for i = 1, LAYER_COUNT do
        add("LayerName" .. i, "Indicator", { IndicatorType = "Text" })
        buttons({ "Bypass" .. i, "Solo" .. i }, "Toggle")
        add("Opacity" .. i, "Knob", { ControlUnit = "Percent", Min = 0, Max = 100 })
        add("Volume" .. i, "Knob", { ControlUnit = "Percent", Min = 0, Max = 100 })
    end
    for i = 1, CLIP_COUNT do buttons({ "Clip" .. i }, "Trigger") end
    for i = 1, DECK_TAB_COUNT do buttons({ "GridDeck" .. i }, "Trigger") end
    for row = 1, LAYER_COUNT do
        add("GridLayer" .. row, "Indicator", { IndicatorType = "Text" })
        add("GridOpacity" .. row, "Knob", { ControlUnit = "Percent", Min = 0, Max = 100 })
        buttons({ "GridBypass" .. row, "GridSolo" .. row }, "Toggle")
        buttons({ "GridClear" .. row }, "Trigger")
        for column = 1, CUE_COUNT do
            buttons({ gridControl("GridImage", row, column), gridControl("GridTitle", row, column) }, "Trigger")
        end
    end

    if propertyValue(props, "Editing") then
        for _, name in ipairs({ "EditTarget", "EditParam", "EditValue", "EditAction",
            "EditArg", "EditResult" }) do add(name, "Text") end
        buttons({ "EditRead", "EditSet", "EditReset", "EditExecute" }, "Trigger")
    end
    return controls
end

function GetControlLayout(props)
    local layout, graphics = {}, {}
    local page = props.page_index and props.page_index.Value or 1
    local function box(x, y, w, h, fill)
        graphics[#graphics + 1] = {
            Type = "GroupBox", Text = "", Fill = fill or COLORS.panel, StrokeWidth = 0,
            Position = { x, y }, Size = { w, h },
            -- One distinct layer per box. Labels use the default foreground.
            ZOrder = -100 + #graphics
        }
    end
    local function label(value, x, y, w, h, size, color)
        graphics[#graphics + 1] = {
            Type = "Label", Text = value, Position = { x, y }, Size = { w, h },
            FontSize = size or 13, IsBold = (size or 13) >= 18, Color = color or COLORS.ink,
            HTextAlign = "Left", VTextAlign = "Center"
        }
    end
    local function control(name, style, x, y, w, h, extra)
        local item = {
            Style = style, Position = { x, y }, Size = { w, h }, FontSize = 14, Color = COLORS.field,
            TextColor = COLORS.ink, StrokeColor = COLORS.line, CornerRadius = 5, ZOrder = 20
        }
        for k, v in pairs(extra or {}) do item[k] = v end
        layout[name] = item
    end
    local function button(name, value, x, y, w, h, color, toggle)
        control(name, "Button", x, y, w, h, {
            Legend = value, Color = color or COLORS.field, IsBold = true, HTextAlign = "Center",
            FontSize = h >= 49 and 20 or 13, ButtonStyle = toggle and "Toggle" or "Trigger",
            ButtonVisualStyle = "Flat", WordWrap = true,
            ClassName = (name == "Blackout" and "resolume-blackout") or (name:match("^Cue%d+$") and "resolume-cue")
        })
    end
    local function imageButton(name, value, x, y, w, h)
        control(name, "Button", x, y, w, h, {
            Legend = value, Color = COLORS.grid, HTextAlign = "Center", FontSize = 12,
            ButtonStyle = "Trigger", ButtonVisualStyle = "Flat", Padding = 2, CornerRadius = 2,
            WordWrap = true
        })
    end
    local function field(name, title, x, y, w, kind)
        label(title, x, y, w, 20, 13, COLORS.muted)
        control(name, kind or "ComboBox", x, y + 23, w, 36)
    end
    local function readout(name, x, y, w, height)
        control(name, "Text", x, y, w, height or 32, { TextBoxStyle = "NoBackground", HTextAlign = "Left",
            IsReadOnly = true })
    end
    local function header(name, x, y, w)
        label(name, x, y, w, 32, 21)
    end
    local function fader(name, x, y, w)
        control(name, "Fader", x, y, w, 33, { Color = COLORS.accent, ShowTextbox = true })
    end

    box(0, 0, 1200, 750, COLORS.background)
    box(0, 0, 1200, 74)
    label("Resolume Control", 26, 12, 416, 48, 30)
    if page ~= 1 then label(PAGES[page] or PAGES[1], 453, 14, 272, 45, 19) end
    control("Online", "Led", 882, 24, 20, 20, { Color = COLORS.accent })
    readout("Connection", 910, 17, 261, 34)
    box(0, 694, 1200, 56)
    readout("Status", 23, 707, 806)
    label("Developed by Aron Scolaro  ·  GPLv3", 845, 707, 331, 32, 13, COLORS.muted)

    if page == 1 then
        box(16, 83, 1168, 68)
        field("Project", "Composition", 28, 87, 230)
        button("Load", "Load", 267, 110, 86, 34)
        button("RunShow", "Start Show", 362, 110, 100, 34, COLORS.accent)
        label("Loaded Composition", 486, 89, 171, 19, 12, COLORS.muted)
        readout("Composition", 486, 111, 171, 29)
        label("Master", 679, 90, 146, 20, 12, COLORS.muted)
        fader("MasterLevel", 675, 110, 151)
        label("BPM", 844, 90, 90, 20, 12, COLORS.muted)
        control("Tempo", "Text", 843, 110, 50, 34)
        button("TempoApply", "OK", 899, 110, 40, 34)
        button("PreviousCue", "‹", 955, 110, 34, 34)
        button("NextCue", "›", 994, 110, 34, 34)
        button("DisconnectAll", "Clear Clips", 1037, 110, 132, 34)

        box(16, 161, 895, 444)
        label("Layers", 28, 167, 81, 27, 15)
        button("GridLayerPrev", "‹", 106, 168, 24, 25)
        readout("GridLayerRange", 134, 166, 35, 29)
        button("GridLayerNext", "›", 170, 168, 24, 25)
        label("Clip Grid", 202, 167, 320, 27, 15)
        button("CueBankPrev", "‹", 783, 168, 29, 25)
        readout("CueBank", 820, 166, 45, 29)
        button("CueBankNext", "›", 870, 168, 29, 25)
        for column = 1, CUE_COUNT do
            local x = 202 + (column - 1) * 87
            button("Cue" .. column, "", x, 200, 82, 33)
        end
        for row = 1, LAYER_COUNT do
            local y = 242 + (row - 1) * 61
            box(27, y, 168, 54, COLORS.row)
            readout("GridLayer" .. row, 33, y, 85, 24)
            button("GridBypass" .. row, "B", 119, y + 1, 21, 23, nil, true)
            button("GridSolo" .. row, "S", 142, y + 1, 21, 23, nil, true)
            button("GridClear" .. row, "×", 165, y + 1, 23, 23)
            control("GridOpacity" .. row, "Fader", 33, y + 26, 153, 25,
                { Color = COLORS.accent, ShowTextbox = true })
            for column = 1, CUE_COUNT do
                local x = 202 + (column - 1) * 87
                imageButton(gridControl("GridImage", row, column), "", x, y, 82, 35)
                control(gridControl("GridTitle", row, column), "Button", x, y + 35, 82, 19, {
                    Legend = "", FontSize = 11, ButtonStyle = "Trigger", ButtonVisualStyle = "Flat",
                    HTextAlign = "Center", CornerRadius = 2, Padding = 1
                })
            end
        end
        for i = 1, DECK_TAB_COUNT do button("GridDeck" .. i, "", 28 + (i - 1) * 112, 555, 106, 36) end
        label("Decks", 493, 557, 51, 34, 12, COLORS.muted)
        control("Deck", "ComboBox", 542, 555, 244, 36)
        button("DeckApply", "Select", 794, 555, 105, 36)

        box(16, 615, 895, 70)
        imageButton("GridSelectedImage", "", 29, 625, 89, 49)
        label("Selected Clip", 130, 619, 296, 21, 12, COLORS.muted)
        readout("GridSelectedName", 130, 642, 241, 31)
        readout("GridSelectedInfo", 384, 641, 263, 31)
        button("GridSelect", "Select", 654, 632, 112, 35, COLORS.select, true)
        button("GridFire", "Play Clip", 774, 632, 125, 35, COLORS.accent)

        box(923, 161, 261, 524)
        header("Output", 938, 169, 232)
        imageButton("OutputImage", "No Snapshot", 938, 207, 231, 130)
        readout("OutputPreviewInfo", 938, 345, 121, 31)
        button("GetSnapshot", "Capture", 1062, 345, 107, 31)
        field("Monitor", "Monitor", 938, 388, 231)
        button("FullScreen", "Full Screen", 938, 450, 231, 33)
        field("Preset", "Preset", 938, 492, 231)
        button("ApplyPreset", "Apply Preset", 938, 553, 231, 33)
        readout("OutputStatus", 938, 591, 231, 32)
        button("Blackout", "Blackout", 938, 632, 231, 39, COLORS.danger, true)
    elseif page == 2 then
        box(18, 88, 1164, 340)
        header("Layers", 33, 101, 400)
        label("Opacity", 309, 138, 253, 24, 13, COLORS.muted)
        label("Volume", 586, 138, 250, 24, 13, COLORS.muted)
        button("LayerBankPrev", "‹", 985, 103, 43, 32)
        readout("LayerBank", 1035, 103, 85)
        button("LayerBankNext", "›", 1123, 103, 43, 32)
        for i = 1, LAYER_COUNT do
            local y = 165 + (i - 1) * 49
            readout("LayerName" .. i, 35, y, 255)
            fader("Opacity" .. i, 300, y, 266)
            fader("Volume" .. i, 580, y, 245)
            button("Bypass" .. i, "Bypass", 850, y, 142, 34, nil, true)
            button("Solo" .. i, "Solo", 1003, y, 161, 34, nil, true)
        end
        box(18, 440, 1164, 250)
        field("Layer", "Layer Clips", 33, 449, 333)
        button("ClipClear", "Clear Layer", 378, 472, 146, 36)
        button("ClipBankPrev", "‹", 985, 474, 43, 32)
        readout("ClipBank", 1035, 474, 85)
        button("ClipBankNext", "›", 1123, 474, 43, 32)
        for i = 1, CLIP_COUNT do
            button("Clip" .. i, "", 33 + ((i - 1) % 4) * 285, 520 + math.floor((i - 1) / 4) * 48, 273, 43)
        end
        label("Crossfader", 34, 625, 83, 30, 13)
        fader("Crossfade", 120, 625, 292)
        label("BPM", 453, 625, 47, 30, 13)
        control("Tempo", "Text", 499, 625, 90, 30)
        button("TempoApply", "Apply", 601, 625, 95, 30)
        readout("MasterStatus", 720, 625, 440)
        label("Column Name or Number", 34, 659, 197, 27, 13, COLORS.muted)
        control("Column", "Text", 235, 658, 299, 28)
        button("FireColumn", "Trigger", 543, 658, 106, 28)
        readout("ActiveCues", 665, 657, 502, 29)
    elseif page == 3 then
        box(18, 88, 1164, 319)
        header("Video Output", 32, 103, 650)
        field("Monitor", "Display Configured in Bridge", 35, 150, 494)
        button("FullScreen", "Full Screen", 553, 173, 193, 36)
        button("DisableOutput", "Disable Output", 759, 173, 193, 36)
        button("TestCard", "Toggle Test Card", 964, 173, 200, 36)
        field("Preset", "Mapping Preset", 35, 227, 494)
        button("ApplyPreset", "Apply Preset", 553, 250, 193, 36)
        button("Blackout", "Composition Blackout", 759, 250, 405, 36, COLORS.danger, true)
        label("Last Output Command", 35, 320, 330, 24, 13, COLORS.muted)
        readout("OutputStatus", 35, 348, 1130)
        box(18, 422, 1164, 243)
        header("Resolume Workstation", 32, 439, 767)
        button("StartArena", "Start Resolume", 35, 494, 206, 41)
        button("CheckBridge", "Check Bridge", 255, 494, 206, 41)
        readout("BridgeStatus", 36, 551, 1128)
        readout("Product", 36, 603, 1128)
    elseif page == 4 then
        box(18, 88, 1164, 584)
        header("Preview", 33, 105, 800)
        field("Layer", "Layer", 34, 145, 310)
        field("PreviewClip", "Clip", 357, 145, 345)
        button("GetThumbnail", "Thumbnail", 723, 168, 186, 36)
        button("GetSnapshot", "Output Snapshot", 920, 168, 243, 36)
        control("PreviewImage", "Button", 278, 224, 644, 386, {
            Legend = "Select a clip or capture an output snapshot", Color = COLORS.background,
            ButtonStyle = "Trigger", ButtonVisualStyle = "Flat"
        })
        readout("PreviewStatus", 34, 625, 1128)
    elseif page == 5 then
        box(18, 88, 1164, 582)
        header("Setup", 32, 105, 795)
        field("BridgeToken", "Bridge Token", 34, 146, 480, "Text")
        button("Refresh", "Reconnect / Refresh", 539, 169, 187, 36)
        button("CheckBridge", "Check Bridge", 741, 169, 200, 36)
        readout("BridgeStatus", 33, 207, 1128)
        label("Composition and OSC Catalog (JSON)", 34, 249, 1126, 26, 15)
        control("ProfileJSON", "Text", 35, 279, 1129, 229, { WordWrap = true, VTextAlign = "Top" })
        button("SaveConfig", "Validate Catalog", 35, 518, 185, 35, COLORS.accent)
        readout("ConfigStatus", 235, 518, 924)
        field("OSCMacro", "Configured OSC Command", 34, 566, 511)
        button("OSCTrigger", "Send OSC", 568, 589, 162, 36)
        readout("Failure", 749, 590, 412)
        label("Copyright (C) 2026 Aron Scolaro. GPLv3. No warranty. See LICENSE at github.com/aronscolaro/qsys-resolume.",
            34, 633, 1118, 27, 12, COLORS.muted)
    elseif page == 6 and propertyValue(props, "Editing") then
        box(18, 88, 1164, 316)
        header("Resolume Parameters", 32, 106, 830)
        field("EditTarget", "Composition, Deck, Layer, Group, or Clip", 35, 153, 495)
        field("EditParam", "Parameter", 549, 153, 613)
        field("EditValue", "Value", 35, 233, 679, "Text")
        button("EditRead", "Read", 730, 256, 120, 36)
        button("EditSet", "Apply", 862, 256, 142, 36, COLORS.accent)
        button("EditReset", "Reset", 1015, 256, 147, 36)
        readout("EditResult", 35, 313, 1129, 51)
        box(18, 417, 1164, 253)
        header("Composition Editing", 32, 434, 900)
        field("EditAction", "Action", 35, 486, 514)
        field("EditArg", "Action Argument", 570, 486, 592, "Text")
        button("EditExecute", "Run Action", 35, 563, 187, 38)
        label("Editing actions use the selected target above.", 35, 611, 1125, 31, 13, COLORS.muted)
    end
    for _, definition in ipairs(GetControls(props)) do
        if definition.UserPin and not layout[definition.Name] then
            layout[definition.Name] = { Style = "None" }
        end
    end
    return layout, graphics
end
