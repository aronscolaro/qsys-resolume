-- SPDX-License-Identifier: GPL-3.0-only

if not Controls then return end

local json = require("rapidjson")
local C = Controls
local function prop(name)
    return propertyValue(Properties, name)
end

local arenaHost = httpHost(prop("Arena Host"))
local helperHost = httpHost(prop("Bridge Host"))
local arenaURL = arenaHost and ("http://%s:%d/api/v1"):format(arenaHost, prop("Arena Port"))
local helperURL = helperHost and ("http://%s:%d/v1"):format(helperHost, prop("Bridge Port"))
local s = {
    catalog = { projects = {}, osc = {} }, choices = {}, composition = {}, epoch = 0,
    cueBank = 1, layerBank = 1, clipBank = 1, gridLayerBank = 1, subscriptions = {}, queue = {}, desired = {},
    bridge = { monitors = {}, presets = {} }, wait = 0, nextPoll = 0, nextProbe = 0, nextSocket = 0,
    lastRead = 0, lastStructure = 0, update = true, nextRender = 0, sequenceId = 0,
    socketReplies = {}, gridLayers = {}, gridSlots = {}, gridCache = {}, gridCacheOrder = {},
    gridImages = {}, nextGridImage = 0, now = Timer.Now
}
ResolumeRuntime = s

local function write(name, field, value)
    local control = C[name]
    if control and control[field] ~= value then control[field] = value end
end

local function message(text, failed)
    write("Status", "String", text)
    write("Failure", "String", failed and text or "")
end

local function setChoices(name, values)
    local previous = s.choices[name] or {}
    if #previous == #values then
        local equal = true
        for i, value in ipairs(values) do
            if value ~= previous[i] then equal = false break end
        end
        if equal then return end
    end
    C[name].Choices = values
    s.choices[name] = values
end

local function exactChoice(list, value)
    for index, entry in ipairs(list) do
        if value == entry then return index end
    end
end

local function labeled(list, fallback)
    local labels = {}
    for i, entry in ipairs(list) do labels[i] = ("%d · %s"):format(i, paramName(entry, fallback)) end
    return labels
end

local function names(list)
    local labels = {}
    for i, entry in ipairs(list) do labels[i] = entry.name end
    return labels
end

local function mark()
    s.update = true
end

local function http(method, url, body, mime, timeout, callback, token, accept)
    local args = { Url = url, Timeout = timeout, Headers = { Accept = accept or "application/json" } }
    if token then args.Headers.Authorization = "Bearer " .. token end
    args.EventHandler = function(_, status, data, err)
        local code = tonumber(status) or 0
        callback(code >= 200 and code < 300, data or "", code, err)
    end
    if method == "GET" then
        HttpClient.Download(args)
    else
        if body ~= nil then args.Headers["Content-Type"] = mime or "application/json" end
        args.Method, args.Data = method, body or ""
        HttpClient.Upload(args)
    end
end

local function decode(data)
    local ok, result = pcall(json.decode, data)
    if ok and type(result) == "table" then return result end
end

local function httpFailure(label, code)
    return ("%s · %s"):format(label, code == 0 and "no response" or ("HTTP " .. code))
end

local function catalogLoad()
    local catalog, err = parseCatalog(json, C.ProfileJSON.String)
    if not catalog then
        write("ConfigStatus", "String", err)
        return message(err, true)
    end
    s.catalog = catalog
    write("SavedCatalog", "String", C.ProfileJSON.String)
    write("ConfigStatus", "String", ("%d compositions · %d OSC commands"):format(#catalog.projects, #catalog.osc))
    mark()
end

local function observeParam(set, parameter)
    local path = paramPath(parameter)
    if path then set[path] = parameter end
end

local function socketSend(data)
    if not s.socketUp then return false end
    local ok = pcall(s.socket.Write, s.socket, json.encode(data))
    return ok
end

local function reconcileSubscriptions(set)
    if not s.socketUp then return end
    for path in pairs(s.subscriptions) do
        if not set[path] then socketSend({ action = "unsubscribe", parameter = path }) end
    end
    for path in pairs(set) do
        if not s.subscriptions[path] then socketSend({ action = "subscribe", parameter = path }) end
    end
    s.subscriptions = set
end

local function pageCount(total, size)
    return math.max(1, math.ceil(total / size))
end

local function configureBanks()
    local comp = s.composition
    s.cueBank = bounded(s.cueBank, 1, pageCount(#item(comp.columns), CUE_COUNT))
    s.layerBank = bounded(s.layerBank, 1, pageCount(#item(comp.layers), LAYER_COUNT))
    s.gridLayerBank = bounded(s.gridLayerBank, 1, pageCount(#item(comp.layers), LAYER_COUNT))
    if #item(comp.layers) == 0 then
        s.liveLayerIndex = nil
    else
        local target, index = selectResource(comp.layers, s.layerKey)
        if not target then index = 1 end
        s.layerKey = numberId(comp.layers[index].id) and ("id:" .. numberId(comp.layers[index].id)) or ("#" .. index)
        s.liveLayerIndex = index
    end
    local layer = item(item(comp.layers)[s.liveLayerIndex])
    s.clipBank = bounded(s.clipBank, 1, pageCount(#item(layer.clips), CLIP_COUNT))
end

local EDIT_ACTIONS = {
    "Save Composition", "Save a Copy", "New Layer", "New Group", "New Column", "New Deck",
    "Duplicate Target", "Remove Target", "Move Layer Before", "Move Column Before",
    "Open Media in Clip", "Open Source in Clip", "Remove Clip from Slot", "Add Video Effect",
    "Add Audio Effect", "Undo", "Redo"
}

local function collectTargets()
    local comp = s.composition
    local result = { { label = "Composition", object = comp, kind = "composition", path = "/composition" } }
    for _, group in ipairs({
        { "decks", "Deck" }, { "columns", "Column" }, { "layers", "Layer" }, { "layergroups", "Group" }
    }) do
        for i, entry in ipairs(item(comp[group[1]])) do
            result[#result + 1] = {
                label = ("%s %d · %s"):format(group[2], i, paramName(entry, group[2])),
                object = entry, kind = group[1], path = resourcePath(group[1], entry, i)
            }
        end
    end
    if s.liveLayerIndex then
        local layer = comp.layers[s.liveLayerIndex]
        for i, clip in ipairs(item(layer.clips)) do
            result[#result + 1] = {
                label = ("Clip %d:%d · %s"):format(s.liveLayerIndex, i, paramName(clip, "Empty")),
                object = clip, kind = "clips", path = resourcePath("clips", clip)
                    or ("/composition/layers/%d/clips/%d"):format(s.liveLayerIndex, i)
            }
        end
    end
    return result
end

local function collectParameters(object)
    local list = {}
    local function scan(node, prefix, depth)
        if depth > 10 or #list >= 400 or type(node) ~= "table" then return end
        local value = node.value
        if node.valuetype or value ~= nil then
            if paramPath(node) and (type(value) == "number" or type(value) == "boolean" or type(value) == "string") then
                list[#list + 1] = { label = prefix, param = node }
            end
            return
        end
        local keys = {}
        for key, child in pairs(node) do
            if type(child) == "table" and key ~= "clips" and key ~= "columns" and key ~= "decks"
                and key ~= "layers" and key ~= "layergroups" then
                keys[#keys + 1] = key
            end
        end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        for _, key in ipairs(keys) do
            local label = prefix == "" and tostring(key) or (prefix .. " / " .. tostring(key))
            scan(node[key], label, depth + 1)
        end
    end
    scan(object, "", 0)
    return list
end

local function choicesForObjects(objects)
    local choices = {}
    for i, object in ipairs(objects) do choices[i] = object.label end
    return choices
end

local function updateEdit()
    if not C.EditTarget then return end
    s.editTargets = collectTargets()
    local choices = choicesForObjects(s.editTargets)
    local targetIndex = exactChoice(choices, C.EditTarget.String) or 1
    setChoices("EditTarget", choices)
    write("EditTarget", "String", choices[targetIndex])
    s.editTarget = s.editTargets[targetIndex]
    s.editParams = collectParameters(s.editTarget.object)
    setChoices("EditParam", choicesForObjects(s.editParams))
    setChoices("EditAction", EDIT_ACTIONS)
end

local function activeDeck()
    local decks = item(s.composition.decks)
    for i, deck in ipairs(decks) do
        if paramValue(deck.selected) == true or #decks == 1 then return deck, i end
    end
end

local function gridScope()
    local deck, index = activeDeck()
    return (s.compositionKey or "") .. "|" .. (numberId(item(deck).id) or tostring(index or 0))
end

local function clipPath(clip, layerIndex, position)
    return resourcePath("clips", clip) or ("/composition/layers/%d/clips/%d"):format(layerIndex, position)
end

local function clipImage(data, maxBytes)
    if #data > maxBytes or not Crypto or not Crypto.Base64Encode then return nil end
    if data:sub(1, 4) ~= "\137PNG" and data:sub(1, 2) ~= "\255\216" then return nil end
    return json.encode({ DrawChrome = false, IconData = Crypto.Base64Encode(data) })
end

local function renderGrid(layers, columns, decks, selectedDeck, subscribed, inhibited)
    local scope = gridScope()
    if scope ~= s.gridScope then
        s.gridScope, s.gridSelected = scope, nil
        write("OutputImage", "Legend", "No Snapshot")
        write("OutputPreviewInfo", "String", "Snapshot")
    end
    local deckFirst = math.floor(((selectedDeck or 1) - 1) / DECK_TAB_COUNT) * DECK_TAB_COUNT + 1
    s.gridDeckFirst = deckFirst
    for tab = 1, DECK_TAB_COUNT do
        local index, name = deckFirst + tab - 1, "GridDeck" .. tab
        local deck = decks[index]
        write(name, "Legend", deck and paramName(deck, "Deck " .. index) or "")
        write(name, "Color", index == selectedDeck and "#006c60" or "#28303c")
        write(name, "IsDisabled", inhibited or s.sending ~= nil or deck == nil)
    end
    write("GridLayerRange", "String", ("%d/%d"):format(s.gridLayerBank, pageCount(#layers, LAYER_COUNT)))
    write("GridLayerPrev", "IsDisabled", s.gridLayerBank == 1)
    write("GridLayerNext", "IsDisabled", s.gridLayerBank >= pageCount(#layers, LAYER_COUNT))
    write("CueBankPrev", "IsDisabled", s.cueBank == 1)
    write("CueBankNext", "IsDisabled", s.cueBank >= pageCount(#columns, CUE_COUNT))
    write("GridSelect", "IsDisabled", inhibited)
    write("GridSelect", "Color", C.GridSelect.Boolean and "#704d17" or "#28303c")
    s.gridLayers, s.gridSlots, s.gridImages = {}, {}, {}
    local selection, selectedImage
    local useImages = Crypto and prop("Grid Thumbnails")
    for row = 1, LAYER_COUNT do
        local index = #layers - (s.gridLayerBank - 1) * LAYER_COUNT - row + 1
        local rowLayer = layers[index]
        local layer = item(rowLayer)
        local opacity, name = item(layer.video).opacity, "GridOpacity" .. row
        local layerName = rowLayer and paramName(layer, "Layer " .. index) or ""
        if rowLayer then
            s.gridLayers[row] = { index = index, id = numberId(layer.id), scope = scope }
        end
        write("GridLayer" .. row, "String", layerName)
        write("GridClear" .. row, "IsDisabled", inhibited or not rowLayer)
        local pending = s.desired[name]
        if not pending or pending.parameter ~= paramPath(opacity) then write(name, "Value", asPercent(opacity)) end
        write(name, "IsDisabled", inhibited or not opacity)
        observeParam(subscribed, opacity)
        for _, setting in ipairs({ { "GridBypass", layer.bypassed }, { "GridSolo", layer.solo } }) do
            write(setting[1] .. row, "Boolean", paramValue(setting[2]) == true)
            write(setting[1] .. row, "IsDisabled", inhibited or not setting[2])
            observeParam(subscribed, setting[2])
        end
        local clips = item(layer.clips)
        s.gridSlots[row] = {}
        for column = 1, CUE_COUNT do
            local position = (s.cueBank - 1) * CUE_COUNT + column
            local clip = clips[position]
            local picture, title = gridControl("GridImage", row, column), gridControl("GridTitle", row, column)
            local present, caption, imageLegend, active, selected = clipAvailable(clip), "", "", false, false
            if present then
                local path = clipPath(clip, index, position)
                caption = paramName(clip, "Clip " .. position)
                local slot = {
                    path = path, layer = index, position = position, name = caption, scope = scope,
                    active = not inhibited and playing(clip.connected),
                    context = layerName .. " · " .. paramName(columns[position], "Column " .. position)
                }
                s.gridSlots[row][column] = slot
                active, selected = slot.active, s.gridSelected == path
                if selected then selection = slot end
                imageLegend = "▶"
                local thumbnail = item(clip.thumbnail)
                if useImages and thumbnail.is_default ~= true then
                    local key = table.concat({ scope, path, tostring(thumbnail.last_update or caption) }, "|")
                    local cached = s.gridCache[key]
                    if cached and cached.image then
                        imageLegend = cached.image
                        if selected then selectedImage = cached.image end
                    elseif not inhibited and (not cached or s.now() >= cached.retry) then
                        s.gridImages[#s.gridImages + 1] = { key = key, path = path .. "/thumbnail" }
                    end
                end
                observeParam(subscribed, clip.connected)
            end
            local color = selected and "#704d17" or (active and "#006c60" or "#28303c")
            write(picture, "Legend", imageLegend)
            write(picture, "Color", selected and "#704d17" or (active and "#006c60" or "#0f161f"))
            write(picture, "IsDisabled", inhibited or not present)
            write(title, "Legend", caption)
            write(title, "Color", color)
            write(title, "IsDisabled", inhibited or not present)
        end
    end
    s.gridSelection = selection
    if not selection then s.gridSelected = nil end
    write("GridSelectedName", "String", selection and selection.name or "Tap a clip")
    write("GridSelectedInfo", "String", selection and (selection.context .. (selection.active and " · Playing" or "")) or "")
    write("GridSelectedImage", "Legend", selectedImage or "")
    write("GridFire", "IsDisabled", inhibited or not selection)
end

local function loadGridThumbnail()
    if s.gridImageLoading or s.previewBusy or s.sending or #s.queue > 0 or not s.online or s.plan
        or s.now() < s.nextGridImage then return end
    local request = s.gridImages[1]
    if not request then return end
    s.gridImageLoading, s.nextGridImage = true, s.now() + 0.3
    http("GET", arenaURL .. request.path, nil, nil, 3, function(ok, data)
        s.gridImageLoading = false
        local exists = s.gridCache[request.key] ~= nil
        s.gridCache[request.key] = {
            image = ok and clipImage(data, 36 * 1024) or nil, retry = s.now() + 30
        }
        if not exists then s.gridCacheOrder[#s.gridCacheOrder + 1] = request.key end
        if #s.gridCacheOrder > 60 then s.gridCache[table.remove(s.gridCacheOrder, 1)] = nil end
        mark()
    end, nil, "image/png,image/jpeg")
end

local function render()
    s.update = false
    local comp, online = s.composition, s.online == true
    local inhibited = not online or s.plan ~= nil
    local usingHelper = s.bridgeReady and not s.bridgeBusy and s.plan == nil
    local columns, layers, decks = item(comp.columns), item(comp.layers), item(comp.decks)
    local desiredSubscriptions = {}
    local _, selectedDeck = activeDeck()
    for _, deck in ipairs(decks) do observeParam(desiredSubscriptions, deck.selected) end
    local key = selectedDeck and (numberId(decks[selectedDeck].id) or tostring(selectedDeck))
    if key ~= s.deckKey then
        s.deckKey, s.lastCue = key, nil
    end
    s.activeDeck = selectedDeck
    write("Online", "Boolean", online)
    write("Busy", "Boolean", s.plan ~= nil or s.bridgeBusy == true)
    local connection = online and (s.socketUp and "Connected · WebSocket" or "Connected · HTTP")
        or (arenaURL and "Resolume unavailable" or "Set Arena Host")
    write("Connection", "String", connection)
    write("Composition", "String", online and paramName(comp, "Composition") or "")
    write("ActiveDeck", "String", selectedDeck and ("Active deck · " .. paramName(decks[selectedDeck], tostring(selectedDeck))) or "")

    local projectNames, deckNames, layerNames = names(s.catalog.projects), labeled(decks, "Deck"), labeled(layers, "Layer")
    setChoices("Project", projectNames)
    setChoices("Deck", deckNames)
    setChoices("Layer", layerNames)
    setChoices("OSCMacro", names(s.catalog.osc))
    setChoices("Monitor", s.bridge.monitors)
    setChoices("Preset", s.bridge.presets)
    if selectedDeck and not exactChoice(deckNames, C.Deck.String) then write("Deck", "String", deckNames[selectedDeck]) end
    if s.liveLayerIndex then write("Layer", "String", layerNames[s.liveLayerIndex]) end

    local selection = exactChoice(projectNames, C.Project.String)
    write("Load", "IsDisabled", (not online and not s.bridgeReady) or not selection or s.plan ~= nil or s.sending ~= nil)
    write("RunShow", "IsDisabled", C.Load.IsDisabled)
    for _, name in ipairs({ "DeckApply", "FireColumn", "PreviousCue", "NextCue", "DisconnectAll" }) do
        write(name, "IsDisabled", inhibited)
    end
    write("Blackout", "IsDisabled", inhibited or type(comp.bypassed) ~= "table")
    write("Blackout", "Boolean", paramValue(comp.bypassed) == true)
    observeParam(desiredSubscriptions, comp.bypassed)

    local active = {}
    for i, column in ipairs(columns) do
        if playing(column.clipconnected) or playing(column.connected) then active[#active + 1] = paramName(column, "#" .. i) end
    end
    write("ActiveCues", "String", table.concat(active, " · "))
    for i = 1, CUE_COUNT do
        local index = (s.cueBank - 1) * CUE_COUNT + i
        local column = columns[index]
        local control = "Cue" .. i
        local lit = column and (playing(column.clipconnected) or playing(column.connected))
        write(control, "Legend", column and paramName(column, "Column " .. index) or "—")
        write(control, "Color", lit and "#006c60" or "#2a3034")
        write(control, "IsDisabled", inhibited or not column)
        if column then
            observeParam(desiredSubscriptions, column.connected)
            observeParam(desiredSubscriptions, column.clipconnected)
        end
    end

    for i = 1, LAYER_COUNT do
        local index = (s.layerBank - 1) * LAYER_COUNT + i
        local layer = item(layers[index])
        local opacity, volume = item(layer.video).opacity, item(layer.audio).volume
        write("LayerName" .. i, "String", paramName(layer, layers[index] and ("Layer " .. index) or "—"))
        for _, detail in ipairs({ { "Opacity", opacity }, { "Volume", volume } }) do
            local name, parameter = detail[1] .. i, detail[2]
            local pending = s.desired[name]
            if not pending or pending.parameter ~= paramPath(parameter) then write(name, "Value", asPercent(parameter)) end
            write(name, "IsDisabled", inhibited or not parameter)
            observeParam(desiredSubscriptions, parameter)
        end
        for _, detail in ipairs({ { "Bypass", layer.bypassed }, { "Solo", layer.solo } }) do
            local name, parameter = detail[1] .. i, detail[2]
            write(name, "Boolean", paramValue(parameter) == true)
            write(name, "IsDisabled", inhibited or not parameter)
            observeParam(desiredSubscriptions, parameter)
        end
    end

    local layer = item(layers[s.liveLayerIndex])
    local clips = item(layer.clips)
    local previewLabels = {}
    s.previewTargets = {}
    for index, clip in ipairs(clips) do
        if clipAvailable(clip) then
            previewLabels[#previewLabels + 1] = ("%d · %s"):format(index, paramName(clip, "Clip"))
            s.previewTargets[#s.previewTargets + 1] = index
        end
    end
    setChoices("PreviewClip", previewLabels)
    write("GetThumbnail", "IsDisabled", inhibited or #previewLabels == 0 or not Crypto or s.previewBusy == true)
    write("GetSnapshot", "IsDisabled", inhibited or not s.catalog.snapshot or not Crypto or s.previewBusy == true)
    for i = 1, CLIP_COUNT do
        local index = (s.clipBank - 1) * CLIP_COUNT + i
        local clip, name = clips[index], "Clip" .. i
        local present = clipAvailable(clip)
        write(name, "Legend", present and paramName(clip, "Clip " .. index) or "—")
        write(name, "Color", present and playing(clip.connected) and "#006c60" or "#2a3034")
        write(name, "IsDisabled", inhibited or not present)
        if present then observeParam(desiredSubscriptions, clip.connected) end
    end
    write("ClipClear", "IsDisabled", inhibited or not s.liveLayerIndex)
    write("CueBank", "String", ("%d / %d"):format(s.cueBank, pageCount(#columns, CUE_COUNT)))
    write("LayerBank", "String", ("%d / %d"):format(s.layerBank, pageCount(#layers, LAYER_COUNT)))
    write("ClipBank", "String", ("%d / %d"):format(s.clipBank, pageCount(#clips, CLIP_COUNT)))

    local crossfade = item(comp.crossfader).phase
    local tempo = item(comp.tempocontroller or comp.tempo_controller).tempo
    local master = comp.master
    if not s.desired.Crossfade then write("Crossfade", "Value", asPercent(crossfade)) end
    if not s.desired.MasterLevel then write("MasterLevel", "Value", asPercent(master)) end
    write("Crossfade", "IsDisabled", inhibited or not crossfade)
    write("MasterLevel", "IsDisabled", inhibited or not master)
    write("TempoApply", "IsDisabled", inhibited or not tempo)
    local current = tonumber(paramValue(tempo))
    write("MasterStatus", "String", current and string.format("Current tempo · %.2f BPM", current) or "")
    if current and (C.Tempo.String == "" or C.Tempo.String == s.tempoDisplay) then
        s.tempoDisplay = string.format("%.2f", current)
        write("Tempo", "String", s.tempoDisplay)
    end
    observeParam(desiredSubscriptions, crossfade)
    observeParam(desiredSubscriptions, master)
    observeParam(desiredSubscriptions, tempo)
    if C.EditTarget and s.editParams then
        for _, entry in ipairs(s.editParams) do
            if C.EditParam.String == entry.label then observeParam(desiredSubscriptions, entry.param) break end
        end
    end

    write("FullScreen", "IsDisabled", not usingHelper or not exactChoice(s.bridge.monitors, C.Monitor.String))
    write("ApplyPreset", "IsDisabled", not usingHelper or not exactChoice(s.bridge.presets, C.Preset.String))
    for _, name in ipairs({ "StartArena", "TestCard", "DisableOutput" }) do write(name, "IsDisabled", not usingHelper) end
    write("OSCTrigger", "IsDisabled", not s.osc or not exactChoice(s.choices.OSCMacro or {}, C.OSCMacro.String))
    renderGrid(layers, columns, decks, selectedDeck, desiredSubscriptions, inhibited)
    reconcileSubscriptions(desiredSubscriptions)
end

local function acceptComposition(comp)
    if type(comp) ~= "table" or type(comp.layers) ~= "table" or type(comp.columns) ~= "table" then return false end
    local oldName = paramName(s.composition, "")
    local key = paramName(comp, "") .. "|" .. tostring(numberId(item(comp.name).id) or "")
    if key ~= s.compositionKey then
        s.cueBank, s.layerBank, s.clipBank, s.gridLayerBank = 1, 1, 1, 1
        s.layerKey, s.lastCue = nil, nil
        s.compositionKey = key
    end
    if oldName ~= paramName(comp, "") then write("Deck", "String", "") end
    s.composition, s.online = comp, true
    s.lastRead = s.now()
    s.epoch = s.epoch + 1
    configureBanks()
    updateEdit()
    mark()
    return true
end

local function requestComposition()
    if s.reading or not arenaURL then return end
    s.reading = true
    local epoch = s.lastStructure
    s.nextPoll = s.now() + (s.socketUp and 12 or 2)
    http("GET", arenaURL .. "/composition", nil, nil, 6, function(ok, data)
        s.reading = false
        if ok then
            if epoch == s.lastStructure and acceptComposition(decode(data)) then return end
            if epoch ~= s.lastStructure then return end
        end
        if s.online and s.now() - s.lastRead >= 4 then
            s.online, s.queue, s.desired = false, {}, {}
            mark()
        end
    end)
end

local function requestProduct()
    if not arenaURL or s.probing then return end
    s.probing, s.nextProbe = true, s.now() + 5
    http("GET", arenaURL .. "/product", nil, nil, 3, function(ok, data)
        s.probing = false
        local product = ok and decode(data)
        if not product or (product.name ~= "Arena" and product.name ~= "Avenue") then
            if not s.online then write("Product", "String", "Resolume version unavailable") end
            return
        end
        s.product = product
        write("Product", "String", string.format("%s %s.%s.%s", product.name,
            tostring(product.major or "?"), tostring(product.minor or "?"), tostring(product.micro or "?")))
    end)
end

local function openSocket()
    if not WebSocket or not arenaHost or s.socket then return end
    s.nextSocket = s.now() + 5
    local ok, socket = pcall(WebSocket.New)
    if not ok or not socket then return end
    s.socket = socket
    local function down()
        if s.socket ~= socket then return end
        s.socket, s.socketUp, s.subscriptions, s.socketDeadline = nil, false, {}, nil
        s.nextPoll, s.nextSocket = 0, s.now() + 4
        for id, pending in pairs(s.socketReplies) do
            s.socketReplies[id] = nil
            pending.callback(false)
        end
        mark()
    end
    socket.Connected = function()
        if s.socket ~= socket then return end
        s.socketDeadline = nil
        s.socketUp, s.subscriptions, s.lastPing = true, {}, s.now()
        mark()
    end
    socket.Closed, socket.Error = down, down
    socket.Data = function(_, frame)
        if s.socket ~= socket then return end
        local data = decode(frame)
        if not data then return end
        local response = s.socketReplies[data.id]
        if response and data.type == nil then
            s.socketReplies[data.id] = nil
            response.callback(data.error == nil or data.error == json.null)
            return
        end
        local comp = type(data.layers) == "table" and data or data.value or data.composition
        if acceptComposition(comp) then
            s.lastStructure = s.lastStructure + 1
            return
        end
        local path = data.path or paramPath(data)
        local parameter = s.subscriptions[path] or (path and path == s.editReadPath and s.editReadParameter)
        if parameter and data.type and data.type:match("^parameter_") and data.value ~= nil then
            parameter.value = data.value
            if data.index ~= nil then parameter.index = data.index end
            if path == s.editReadPath and data.type == "parameter_get" then s.editReadReady = true end
            mark()
        end
    end
    s.socketDeadline = s.now() + 8
    s.socketDown = down
    local connected = pcall(socket.Connect, socket, "ws", arenaHost, "/api/v1", prop("Arena Port"))
    if not connected then down() end
end

local function requestBridge(callback)
    local token = trim(C.BridgeToken.String)
    if not helperURL or token == "" then
        s.nextBridge = s.now() + 15
        s.bridgeReady = false
        s.bridge = { monitors = {}, presets = {} }
        write("BridgeStatus", "String", "Set Bridge Host and the bridge token.")
        mark()
        if callback then callback(false) end
        return
    end
    if s.bridgeChecking then return end
    s.bridgeChecking, s.nextBridge = true, s.now() + 15
    http("GET", helperURL .. "/status", nil, nil, 4, function(ok, data, code)
        s.bridgeChecking = false
        local response = ok and decode(data)
        s.bridgeReady = type(response) == "table" and response.service == "qsys-resolume"
        if s.bridgeReady then
            s.bridge = { monitors = item(response.monitors), presets = item(response.presets) }
            write("BridgeStatus", "String", "Bridge connected · " .. tostring(response.platform or "workstation"))
        else
            s.bridge = { monitors = {}, presets = {} }
            write("BridgeStatus", "String", httpFailure("Bridge unavailable", code))
        end
        mark()
        if callback then callback(s.bridgeReady) end
    end, token)
end

local function bridgeAction(action, target, callback)
    local token = trim(C.BridgeToken.String)
    if not helperURL or token == "" or s.bridgeBusy then
        callback(false, "The bridge is unavailable or busy.")
        return
    end
    s.bridgeBusy = true
    mark()
    local payload = json.encode({ action = action, target = target })
    http("POST", helperURL .. "/action", payload, nil, 30, function(ok, data, code)
        s.bridgeBusy = false
        local result = decode(data)
        local detail = type(result) == "table" and result.detail or httpFailure("No confirmation from the bridge", code)
        local sent = ok and result and (result.state == "sent" or result.state == "confirmed")
        local prefix = result and result.state == "confirmed" and "Confirmed" or "Sent"
        if sent then detail = prefix .. " · " .. tostring(detail) end
        write("OutputStatus", "String", tostring(detail))
        callback(sent, detail)
        mark()
    end, token)
end

local function sendAction(method, path, body, mime, label, callback)
    local payload = body
    if mime ~= "text/plain" and body ~= nil then payload = json.encode(body) end
    http(method, arenaURL .. path, payload, mime, 8, function(ok, data, code)
        s.nextPoll = 0
        if callback then
            callback(ok, data, code)
        elseif ok then
            message(label .. " · accepted by Resolume.")
        else
            message(httpFailure(label, code), true)
        end
    end)
end

local function enqueue(method, path, body, mime, label, done, silent, visibleDeck)
    if s.plan or not s.online or not path then
        message("Control unavailable. Check the composition and connection.", true)
        return false
    end
    if #s.queue >= 32 then
        message("The control queue is full. Wait for it to clear.", true)
        return false
    end
    s.queue[#s.queue + 1] = { method = method, path = path, body = body, mime = mime,
        label = label, scope = s.compositionKey, done = done, silent = silent, visibleDeck = visibleDeck }
    return true
end

local function dispatch()
    if s.sending or s.plan or not s.online then return end
    local action = table.remove(s.queue, 1)
    if not action then return end
    if action.scope ~= s.compositionKey or (action.visibleDeck and action.visibleDeck ~= gridScope()) then
        if action.done then action.done(false) end
        mark()
        return
    end
    s.sending = action
    sendAction(action.method, action.path, action.body, action.mime, action.label, function(ok, _, code)
        if s.sending ~= action then return end
        s.sending = nil
        if action.done then action.done(ok) end
        if not ok then
            message(httpFailure(action.label, code), true)
        elseif not action.silent then
            message(action.label .. " · accepted by Resolume.")
        end
        mark()
    end)
end

local function queuedParam(name, path, parameter, body, label, visibleDeck)
    if not s.online or s.plan or not parameter or not path then return end
    s.desired[name] = { path = path, parameter = paramPath(parameter), body = body,
        due = s.now() + 0.12, scope = s.compositionKey, label = label, visibleDeck = visibleDeck }
end

local function flushFaders()
    for name, entry in pairs(s.desired) do
        if s.plan or not s.online or entry.scope ~= s.compositionKey then
            s.desired[name] = nil
        elseif not entry.enqueued and entry.due <= s.now() and #s.queue < 16 then
            entry.enqueued = true
            local function done()
                if s.desired[name] == entry then s.desired[name] = nil end
            end
            if not enqueue("PUT", entry.path, entry.body, nil, entry.label, done, true, entry.visibleDeck) then done() end
        end
    end
end

local function fireColumn(column, index)
    local path = resourcePath("columns", column, index)
    if not column or not path then return message("Column not found in the active deck.", true) end
    local name = paramName(column, "Column " .. tostring(index or ""))
    enqueue("POST", path .. "/connect", nil, nil, "Trigger " .. name, function(ok)
        if ok then s.lastCue = { id = numberId(column.id), index = index } end
    end)
end

local function offsetCue(offset)
    local columns = item(s.composition.columns)
    local index
    if s.lastCue then
        if s.lastCue.id then
            local _, position = selectResource(columns, "id:" .. s.lastCue.id)
            index = position
        else
            index = s.lastCue.index
        end
    end
    if not index then
        for i, column in ipairs(columns) do
            if playing(column.clipconnected) or playing(column.connected) then index = i break end
        end
    end
    index = index and index + offset or 1
    if index < 1 or index > #columns then return message("End of the deck.") end
    fireColumn(columns[index], index)
end

local function finishPlan(plan, result, failed)
    if s.plan ~= plan then return end
    s.plan = nil
    s.nextPoll = 0
    message(result, failed)
    mark()
end

local function planWait(plan, caption, timeout, condition, callback)
    if s.plan ~= plan then return end
    local minimumRead = s.epoch
    plan.check = function()
        return s.epoch > minimumRead and s.online and condition()
    end
    plan.advance = callback
    plan.deadline = s.now() + timeout
    plan.pollAt = 0
    plan.caption = caption
    message(caption)
end

local function runOpeningCue(plan)
    if not plan.project.column then
        return finishPlan(plan, plan.outputDetail or (plan.project.name .. " · ready."))
    end
    local column, index, err = selectResource(item(s.composition.columns), plan.project.column)
    local path = resourcePath("columns", column, index)
    if not column or not path then return finishPlan(plan, err or "The opening column is missing from the deck.", true) end
    local name = paramName(column, "#" .. index)
    sendAction("POST", path .. "/connect", nil, nil, "Opening cue", function(ok, _, code)
        if ok then
            s.lastCue = { id = numberId(column.id), index = index }
            local detail = plan.outputDetail and (" · " .. plan.outputDetail) or ""
            finishPlan(plan, "Opening cue sent · " .. name .. detail)
        else
            finishPlan(plan, httpFailure("Opening cue", code), true)
        end
    end)
end

local function runOutput(plan)
    local output = plan.project.output
    if not output then return runOpeningCue(plan) end
    message("Switching output · " .. output.target)
    bridgeAction(output.action, output.target, function(ok, detail)
        if not ok then return finishPlan(plan, detail, true) end
        plan.outputDetail = detail
        runOpeningCue(plan)
    end)
end

local function planDeck(plan)
    if not plan.run then
        return finishPlan(plan, "Composition synced · " .. paramName(s.composition, plan.project.name))
    end
    local requested = plan.project.deck
    if not requested then return runOutput(plan) end
    local deck, index, err = selectResource(item(s.composition.decks), requested)
    local path = resourcePath("decks", deck, index)
    if not deck or not path then return finishPlan(plan, err or "The opening deck was not found.", true) end
    local id = numberId(deck.id)
    local function matches()
        local current, position = activeDeck()
        if not current then return false end
        if id then return numberId(current.id) == id end
        return position == index
    end
    if matches() then return runOutput(plan) end
    sendAction("POST", path .. "/select", nil, nil, "Select deck", function(ok, _, code)
        if not ok then return finishPlan(plan, httpFailure("Select deck", code), true) end
        planWait(plan, "Waiting for the deck to become active", 20, matches, function() runOutput(plan) end)
    end)
end

local function startPlan(run)
    if s.plan or s.sending or s.bridgeBusy then return message("Wait for the current command to finish.", true) end
    if not arenaURL then return message("Set Arena Host to read composition status.", true) end
    local index = exactChoice(names(s.catalog.projects), C.Project.String)
    local project = s.catalog.projects[index]
    if not project then return message("Select a composition from the catalog.", true) end
    local plan = { project = project, run = run }
    s.plan, s.queue, s.desired = plan, {}, {}
    message("Opening " .. project.name .. "…")
    mark()

    local function waitComposition()
        planWait(plan, "Waiting for composition " .. project.expected, 75, function()
            return paramName(s.composition, "") == project.expected
        end, function() planDeck(plan) end)
    end

    local function openWithHelper()
        bridgeAction("open_project", project.bridge_project or project.name, function(ok, detail)
            if ok then waitComposition() else finishPlan(plan, detail, true) end
        end)
    end

    local product = s.product or {}
    local version = tonumber(product.major)
    local minor = tonumber(product.minor) or 0
    if not s.online or (version == 7 and minor < 24) or (version and version < 7) then
        if not s.bridgeReady then
            return finishPlan(plan, "This workstation needs the bridge to open compositions.", true)
        end
        return openWithHelper()
    end
    http("POST", arenaURL .. "/composition/open", project.uri, "text/plain", 30, function(ok, _, code)
        if s.plan ~= plan then return end
        if ok then return waitComposition() end
        if (code == 404 or code == 405 or code == 501) and s.bridgeReady then return openWithHelper() end
        finishPlan(plan, httpFailure("Open composition", code), true)
    end)
end

local function planTick()
    local plan = s.plan
    if not plan or not plan.check then return end
    if plan.check() then
        local advance = plan.advance
        plan.check, plan.advance = nil, nil
        advance()
    elseif s.now() > plan.deadline then
        finishPlan(plan, "Timed out · " .. plan.caption, true)
    elseif s.now() >= plan.pollAt then
        plan.pollAt = s.now() + 0.85
        requestComposition()
    end
end

local function changeBank(name, offset)
    s[name] = s[name] + offset
    configureBanks()
    mark()
end

local function chooseLayer(index)
    local layers = item(s.composition.layers)
    if not index or not layers[index] then return end
    local id = numberId(layers[index].id)
    s.layerKey = id and ("id:" .. id) or ("#" .. index)
    s.clipBank = 1
    configureBanks()
    updateEdit()
    mark()
end

local function selectLayer()
    chooseLayer(exactChoice(s.choices.Layer or {}, C.Layer.String))
end

local function currentGridLayer(row)
    local visible = s.gridLayers[row]
    if not visible or visible.scope ~= gridScope() then return end
    local layer = item(s.composition.layers)[visible.index]
    if layer and numberId(layer.id) == visible.id then
        return layer, resourcePath("layers", layer, visible.index), visible.scope
    end
end

local function currentGridClip(slot)
    if not slot or slot.scope ~= gridScope() then return end
    local layer = item(s.composition.layers)[slot.layer]
    local clip = item(item(layer).clips)[slot.position]
    if clipAvailable(clip) and clipPath(clip, slot.layer, slot.position) == slot.path
        and paramName(clip, "Clip " .. slot.position) == slot.name then return clip end
end

local function fireGridClip(slot)
    if not currentGridClip(slot) then return message("Select a clip from the current grid.", true) end
    enqueue("POST", slot.path .. "/connect", nil, nil, "Trigger " .. slot.name, nil, nil, slot.scope)
end

local function sendOutput(action, field)
    if not s.bridgeReady or s.plan then return message("The bridge is unavailable or a show is loading.", true) end
    local target = field and C[field].String or nil
    if field then
        local list = field == "Monitor" and s.bridge.monitors or s.bridge.presets
        if not exactChoice(list, target) then return message("Select a configured output.", true) end
    end
    bridgeAction(action, target, function(ok, detail) message(detail, not ok) end)
end

local function bind(name, handler)
    if C[name] then C[name].EventHandler = handler end
end

bind("Refresh", function()
    s.nextProbe, s.nextPoll, s.nextSocket, s.nextBridge = 0, 0, 0, 0
    message("Refreshing connection…")
end)
bind("SaveConfig", catalogLoad)
bind("CheckBridge", function() requestBridge() end)
bind("BridgeToken", function() s.nextBridge = 0 end)
bind("Load", function() startPlan(false) end)
bind("RunShow", function() startPlan(true) end)
bind("FireColumn", function()
    local column, index, err = selectResource(item(s.composition.columns), C.Column.String)
    if err then return message(err, true) end
    fireColumn(column, index)
end)
bind("PreviousCue", function() offsetCue(-1) end)
bind("NextCue", function() offsetCue(1) end)

for i = 1, CUE_COUNT do
    bind("Cue" .. i, function()
        local index = (s.cueBank - 1) * CUE_COUNT + i
        fireColumn(item(s.composition.columns)[index], index)
    end)
end

local function selectDeck(index)
    if not s.online or s.plan or s.sending then return message("Wait for the current command to finish.", true) end
    local deck = item(s.composition.decks)[index]
    local path = resourcePath("decks", deck, index)
    if not deck or not path then return message("Select an available deck.", true) end
    local _, currentIndex = activeDeck()
    if currentIndex == index then return end
    local plan, id = {}, numberId(deck.id)
    s.plan, s.queue, s.desired = plan, {}, {}
    mark()
    sendAction("POST", path .. "/select", nil, nil, "Select deck", function(ok, _, code)
        if not ok then return finishPlan(plan, httpFailure("Select deck", code), true) end
        planWait(plan, "Waiting for the deck to become active", 20, function()
            local current, position = activeDeck()
            if not current then return false end
            if id then return numberId(current.id) == id end
            return position == index
        end, function()
            s.lastCue, s.clipBank, s.cueBank = nil, 1, 1
            write("Deck", "String", (s.choices.Deck or {})[index] or "")
            finishPlan(plan, "Active deck · " .. paramName(deck, "deck"))
        end)
    end)
end

bind("DeckApply", function()
    selectDeck(exactChoice(s.choices.Deck or {}, C.Deck.String))
end)

for i = 1, DECK_TAB_COUNT do
    bind("GridDeck" .. i, function()
        if s.gridScope == gridScope() then selectDeck((s.gridDeckFirst or 1) + i - 1) end
    end)
end

bind("DisconnectAll", function()
    if not s.online or s.plan or s.sending then return message("Wait for the connection and current commands to settle.", true) end
    local function clearLayers()
        local plan = { layers = item(s.composition.layers) }
        s.plan, s.queue, s.desired = plan, {}, {}
        mark()
        local index = 0
        local function advance()
            if s.plan ~= plan then return end
            index = index + 1
            local layer = plan.layers[index]
            if not layer then return finishPlan(plan, "Disconnected clips layer by layer.") end
            local path = resourcePath("layers", layer, index)
            sendAction("POST", path .. "/clear", nil, nil, "Disconnect layer", function(ok, _, code)
                if ok then
                    Timer.CallAfter(advance, 0.01)
                else
                    finishPlan(plan, httpFailure("Disconnect layer " .. index, code), true)
                end
            end)
        end
        advance()
    end
    if item(s.product).major == 7 and (tonumber(s.product.minor) or 0) < 24 then return clearLayers() end
    local plan = {}
    s.plan, s.queue, s.desired = plan, {}, {}
    mark()
    sendAction("POST", "/composition/disconnect-all", nil, nil, "Disconnect clips", function(ok, _, code)
        if ok then
            finishPlan(plan, "Disconnect all · accepted by Resolume.")
        elseif code == 404 or code == 405 then
            s.plan = nil
            clearLayers()
        else
            finishPlan(plan, httpFailure("Disconnect clips", code), true)
        end
    end)
end)
bind("Blackout", function(control)
    if type(s.composition.bypassed) ~= "table" then return end
    enqueue("PUT", "/composition", { bypassed = { value = control.Boolean } }, nil,
        control.Boolean and "Composition blackout" or "Restore composition")
end)

for _, bank in ipairs({ { "CueBank", "cueBank" }, { "LayerBank", "layerBank" }, { "ClipBank", "clipBank" } }) do
    bind(bank[1] .. "Prev", function() changeBank(bank[2], -1) end)
    bind(bank[1] .. "Next", function() changeBank(bank[2], 1) end)
end
bind("Layer", selectLayer)
bind("GridLayerPrev", function() changeBank("gridLayerBank", -1) end)
bind("GridLayerNext", function() changeBank("gridLayerBank", 1) end)
bind("GridSelect", mark)
bind("GridFire", function() fireGridClip(s.gridSelection) end)

for row = 1, LAYER_COUNT do
    local fader = "GridOpacity" .. row
    bind(fader, function(control)
        local layer, path, scope = currentGridLayer(row)
        if not layer then return end
        local opacity = item(layer.video).opacity
        local patch = { video = { opacity = { value = fromPercent(opacity, control.Value) } } }
        queuedParam(fader, path, opacity, patch, "Opacity", scope)
    end)
    for _, setting in ipairs({ { "GridBypass", "bypassed", "Bypass" }, { "GridSolo", "solo", "Solo" } }) do
        bind(setting[1] .. row, function(control)
            local layer, path, scope = currentGridLayer(row)
            if not item(layer)[setting[2]] then return end
            enqueue("PUT", path, { [setting[2]] = { value = control.Boolean } }, nil, setting[3], nil, nil, scope)
        end)
    end
    bind("GridClear" .. row, function()
        local layer, path, scope = currentGridLayer(row)
        if layer and path then enqueue("POST", path .. "/clear", nil, nil, "Clear layer", nil, nil, scope) end
    end)
    for column = 1, CUE_COUNT do
        local function chooseClip()
            if not s.online or s.plan then return end
            local slot = item(s.gridSlots[row])[column]
            if not currentGridClip(slot) then return end
            s.gridSelected = slot.path
            chooseLayer(slot.layer)
            if not C.GridSelect.Boolean then fireGridClip(slot) end
        end
        bind(gridControl("GridImage", row, column), chooseClip)
        bind(gridControl("GridTitle", row, column), chooseClip)
    end
end

for i = 1, LAYER_COUNT do
    for _, option in ipairs({ { "Opacity", "video", "opacity" }, { "Volume", "audio", "volume" } }) do
        local controlName = option[1] .. i
        bind(controlName, function(control)
            local position = (s.layerBank - 1) * LAYER_COUNT + i
            local layer = item(s.composition.layers)[position]
            if not layer then return end
            local parameter = item(layer[option[2]])[option[3]]
            local patch = { [option[2]] = { [option[3]] = { value = fromPercent(parameter, control.Value) } } }
            queuedParam(controlName, resourcePath("layers", layer, position), parameter, patch, option[1])
        end)
    end
    for _, option in ipairs({ { "Bypass", "bypassed" }, { "Solo", "solo" } }) do
        bind(option[1] .. i, function(control)
            local position = (s.layerBank - 1) * LAYER_COUNT + i
            local layer = item(s.composition.layers)[position]
            if not layer then return end
            local patch = { [option[2]] = { value = control.Boolean } }
            enqueue("PUT", resourcePath("layers", layer, position), patch, nil, option[1] .. " · " .. paramName(layer, "layer"))
        end)
    end
end

for i = 1, CLIP_COUNT do
    bind("Clip" .. i, function()
        local layer = item(item(s.composition.layers)[s.liveLayerIndex])
        local position = (s.clipBank - 1) * CLIP_COUNT + i
        local clip = item(layer.clips)[position]
        if not clipAvailable(clip) then return message("The clip slot is empty.", true) end
        local path = clipPath(clip, s.liveLayerIndex, position)
        enqueue("POST", path .. "/connect", nil, nil, "Trigger " .. paramName(clip, "clip"))
    end)
end
bind("ClipClear", function()
    local position = s.liveLayerIndex
    local layer = item(s.composition.layers)[position]
    local path = layer and resourcePath("layers", layer, position)
    if path then enqueue("POST", path .. "/clear", nil, nil, "Disconnect clip from layer") end
end)
bind("Crossfade", function(control)
    local parameter = item(s.composition.crossfader).phase
    queuedParam("Crossfade", "/composition", parameter,
        { crossfader = { phase = { value = fromPercent(parameter, control.Value) } } }, "Crossfader")
end)
bind("MasterLevel", function(control)
    local parameter = s.composition.master
    queuedParam("MasterLevel", "/composition", parameter,
        { master = { value = fromPercent(parameter, control.Value) } }, "Master")
end)
bind("TempoApply", function()
    local key = s.composition.tempocontroller and "tempocontroller" or "tempo_controller"
    local parameter = item(s.composition[key]).tempo
    local value = tonumber((trim(C.Tempo.String):gsub(",", ".")))
    if not parameter or not value or value ~= value or value < (parameter.min or 20) or value > (parameter.max or 500) then
        return message("BPM is outside the range reported by Resolume.", true)
    end
    local input = C.Tempo.String
    enqueue("PUT", "/composition", { [key] = { tempo = { value = value } } }, nil, "BPM", function(ok)
        if ok and C.Tempo.String == input then s.tempoDisplay = input end
    end)
end)

bind("StartArena", function() sendOutput("start") end)
bind("FullScreen", function() sendOutput("fullscreen", "Monitor") end)
bind("DisableOutput", function() sendOutput("disable_output") end)
bind("TestCard", function() sendOutput("test_card") end)
bind("ApplyPreset", function() sendOutput("apply_preset", "Preset") end)
for _, control in ipairs({ "Project", "Monitor", "Preset", "OSCMacro" }) do bind(control, mark) end

local function preview(path, title, output)
    if not s.online or s.plan or s.previewBusy or not path or not Crypto then return end
    s.previewBusy = true
    local scope = gridScope()
    mark()
    http("GET", arenaURL .. path, nil, nil, 6, function(ok, data, code)
        s.previewBusy = false
        if scope == gridScope() then
            local legend = ok and clipImage(data, 1024 * 1024)
            local status = title
            if legend then
                write("PreviewImage", "Legend", legend)
                if output then write("OutputImage", "Legend", legend) end
            else
                status = ok and "The response contained no usable image or exceeded 1 MB." or httpFailure(title, code)
            end
            write("PreviewStatus", "String", status)
            if output then write("OutputPreviewInfo", "String", legend and "Captured" or "Snapshot failed") end
        end
        mark()
    end, nil, "image/png,image/jpeg")
end
bind("GetThumbnail", function()
    local index = exactChoice(s.choices.PreviewClip or {}, C.PreviewClip.String)
    local position = item(s.previewTargets)[index]
    if not position or not s.liveLayerIndex then return message("Select a clip to retrieve its thumbnail.", true) end
    local layer = s.composition.layers[s.liveLayerIndex]
    local clip = item(layer.clips)[position]
    local path = clipPath(clip, s.liveLayerIndex, position)
    preview(path .. "/thumbnail", "Thumbnail · " .. paramName(clip, "clip"))
end)
local function captureOutput()
    preview(s.catalog.snapshot, "Output snapshot", true)
end
bind("GetSnapshot", captureOutput)
bind("OutputImage", captureOutput)
bind("GridSelectedImage", function()
    local selected = s.gridSelection
    if currentGridClip(selected) then preview(selected.path .. "/thumbnail", "Thumbnail · " .. selected.name) end
end)

if prop("OSC") and arenaHost and UdpSocket then
    local ok, socket = pcall(UdpSocket.New)
    if ok then
        local opened = pcall(socket.Open, socket)
        if opened then s.osc = socket end
    end
end
bind("OSCTrigger", function()
    local index = exactChoice(s.choices.OSCMacro or {}, C.OSCMacro.String)
    local macro = s.catalog.osc[index]
    if not s.osc or not macro then return message("Select an available OSC command.", true) end
    local ok = pcall(s.osc.Send, s.osc, arenaHost, prop("OSC Port"), macro.packet)
    message(ok and (macro.name .. " · OSC sent.") or "Could not send OSC.", not ok)
end)

local function selectedParameter()
    for _, entry in ipairs(s.editParams or {}) do
        if C.EditParam.String == entry.label then return entry.param end
    end
end

local function displayParameter()
    local parameter = selectedParameter()
    if not parameter then return end
    local current = tostring(parameter.value)
    write("EditValue", "String", current)
    local options = item(parameter.options)
    local hint
    if #options > 0 then
        hint = table.concat(options, " / ")
    elseif parameter.min and parameter.max then
        hint = ("%s to %s"):format(parameter.min, parameter.max)
    else
        hint = type(parameter.value)
    end
    write("EditResult", "String", "Current value · " .. current .. " | " .. hint)
end

local function editParameter(action)
    if not s.online or s.plan then return message("The composition is unavailable for editing.", true) end
    local parameter = selectedParameter()
    local path = paramPath(parameter)
    if not path then return message("Select a parameter.", true) end
    if action == "get" then
        displayParameter()
        s.editReadPath, s.editReadParameter, s.editReadDeadline = path, parameter, s.now() + 4
        if not socketSend({ action = "get", parameter = path }) then
            s.editReadPath, s.editReadParameter = nil, nil
            requestComposition()
        end
        return
    end
    local raw, value = C.EditValue.String
    if action == "set" then
        if type(parameter.value) == "number" then
            value = tonumber((trim(raw):gsub(",", ".")))
            if value and (value ~= value or value == math.huge or value == -math.huge or
                (parameter.min and value < parameter.min) or (parameter.max and value > parameter.max)) then value = nil end
        elseif type(parameter.value) == "boolean" then
            raw = trim(raw):lower()
            if raw == "true" or raw == "1" then value = true end
            if raw == "false" or raw == "0" then value = false end
        elseif type(parameter.value) == "string" then
            if #item(parameter.options) == 0 then value = raw end
            if exactChoice(item(parameter.options), raw) then value = raw end
        end
        if value == nil then return message("Invalid value for this parameter.", true) end
    end
    if socketSend({ action = action, parameter = path, value = value }) then
        s.nextPoll = 0
        message("Parameter command sent over WebSocket.")
    elseif action == "set" then
        enqueue("PUT", path, { value = value }, nil, "Update parameter")
    else
        enqueue("POST", path .. "/reset", nil, nil, "Reset parameter")
    end
end

local EDIT_CREATION = {
    ["New Layer"] = "/composition/layers/add", ["New Group"] = "/composition/layergroups/add",
    ["New Column"] = "/composition/columns/add", ["New Deck"] = "/composition/decks/add"
}

local function executeEdit()
    if not s.online or s.plan then return message("The composition is unavailable for editing.", true) end
    local action, arg, target = C.EditAction.String, trim(C.EditArg.String), s.editTarget
    local method, path, body, mime = "POST", EDIT_CREATION[action], nil, "text/plain"
    if path then
        if action == "New Group" and item(s.product).name == "Avenue" then
            return message("Creating groups requires Arena.", true)
        end
    elseif action == "Save Composition" then
        path = "/composition/save"
    elseif action == "Save a Copy" then
        body = fileURI(arg)
        if not body or not body:lower():match("%.avc$") then return message("Enter an absolute .avc path.", true) end
        path = "/composition/save"
    elseif action == "Undo" or action == "Redo" then
        path, body = "/composition/action", action == "Undo" and "undo" or "redo"
    elseif not target or not target.path then
        return message("Select an editing target.", true)
    elseif action == "Duplicate Target" and target.kind ~= "composition" and target.kind ~= "clips" then
        path = target.path .. "/duplicate"
    elseif action == "Remove Target" and target.kind ~= "composition" and target.kind ~= "clips" then
        s.sequenceId = s.sequenceId + 1
        local id = "qsys-remove-" .. s.sequenceId
        if not socketSend({ action = "remove", id = id, path = target.path }) then
            return message("Removal requires an active WebSocket connection.", true)
        end
        s.socketReplies[id] = { deadline = s.now() + 6, callback = function(ok)
            message(ok and "Removal accepted." or "Resolume did not confirm removal.", not ok)
            s.nextPoll = 0
        end }
        return
    elseif action == "Move Layer Before" and target.kind == "layers" then
        local other, index, err = selectResource(item(s.composition.layers), arg)
        if not other then return message(err or "Enter the destination layer.", true) end
        path, body = target.path .. "/move", resourcePath("layers", other, index)
    elseif action == "Move Column Before" and target.kind == "columns" then
        local other, index, err = selectResource(item(s.composition.columns), arg)
        if not other then return message(err or "Enter the destination column.", true) end
        path, body = resourcePath("columns", other, index) .. "/insert-move", target.path
    elseif action == "Open Media in Clip" and target.kind == "clips" then
        body = fileURI(arg)
        if not body then return message("Enter the absolute path to the media file.", true) end
        path = target.path .. "/openfile"
    elseif action == "Open Source in Clip" and target.kind == "clips" then
        if not arg:match("^source:///[^%c]+$") then return message("Enter a source:/// URI from Arena.", true) end
        path, body = target.path .. "/open", arg
    elseif action == "Remove Clip from Slot" and target.kind == "clips" then
        path = target.path .. "/clear"
    elseif action == "Add Video Effect" or action == "Add Audio Effect" then
        local kind = action == "Add Video Effect" and "video" or "audio"
        if target.kind == "decks" or target.kind == "columns" then return message("This target does not support effects.", true) end
        if not arg:match("^effect:///" .. kind .. "/[^%c]+$") then
            return message("Enter an effect:/// URI for " .. kind .. "/ from the Resolume catalog.", true)
        end
        path, body = target.path .. "/effects/" .. kind .. "/add", arg
    end
    if not path then return message("Select an action supported by this target.", true) end
    enqueue(method, path, body, mime, action)
end

bind("EditTarget", function() updateEdit() displayParameter() mark() end)
bind("EditParam", function() displayParameter() mark() end)
bind("EditRead", function() editParameter("get") end)
bind("EditSet", function() editParameter("set") end)
bind("EditReset", function() editParameter("reset") end)
bind("EditExecute", executeEdit)

local function tick()
    local now = s.now()
    if now >= s.nextProbe then requestProduct() end
    if now >= s.nextPoll then requestComposition() end
    if now >= s.nextSocket then openSocket() end
    if s.socket and s.socketDeadline and now >= s.socketDeadline then
        local socket = s.socket
        s.socketDown()
        if socket.Close then pcall(socket.Close, socket) end
    end
    if helperURL and now >= (s.nextBridge or 0) then requestBridge() end
    if s.socketUp and now - s.lastPing >= 15 then
        s.lastPing = now
        pcall(s.socket.Ping, s.socket)
    end
    for id, pending in pairs(s.socketReplies) do
        if now > pending.deadline then s.socketReplies[id] = nil pending.callback(false) end
    end
    if s.editReadReady then
        local parameter = selectedParameter()
        if paramPath(parameter) == s.editReadPath then displayParameter() end
        s.editReadPath, s.editReadParameter, s.editReadReady = nil, nil, nil
    elseif s.editReadPath and now >= s.editReadDeadline then
        s.editReadPath, s.editReadParameter = nil, nil
    end
    planTick()
    if s.update and now >= s.nextRender then
        s.nextRender = now + 0.1
        render()
    end
    flushFaders()
    dispatch()
    loadGridThumbnail()
end

local saved = C.SavedCatalog.String
if trim(saved) ~= "" then
    local catalog = parseCatalog(json, saved)
    if catalog then s.catalog = catalog end
elseif trim(C.ProfileJSON.String) ~= "" then
    catalogLoad()
end
write("Status", "String", "Waiting for the Resolume workstation.")
write("ConfigStatus", "String", ("%d compositions · %d OSC commands"):format(#s.catalog.projects, #s.catalog.osc))
configureBanks()
updateEdit()
render()
s.timer = Timer.New()
s.timer.EventHandler = tick
s.timer:Start(0.1)
