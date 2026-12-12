-- SPDX-License-Identifier: GPL-3.0-only

local function trim(value)
    return type(value) == "string" and value:match("^%s*(.-)%s*$") or ""
end

local function item(value)
    return type(value) == "table" and value or {}
end

local function paramValue(value)
    if type(value) == "table" then return value.value end
    return value
end

local function paramName(resource, fallback)
    local name = trim(paramValue(item(resource).name))
    return name ~= "" and name or fallback
end

local function numberId(value)
    if type(value) == "string" then return value:match("^%d+$") end
    if type(value) ~= "number" or value < 0 or value % 1 ~= 0 then return nil end
    if math.type(value) == "integer" then return tostring(value) end
    return value <= 9007199254740991 and string.format("%.0f", value) or nil
end

local function resourcePath(kind, object, index)
    local id = numberId(item(object).id)
    if id then return "/composition/" .. kind .. "/by-id/" .. id end
    if index and index >= 1 then return "/composition/" .. kind .. "/" .. index end
end

local function paramPath(parameter)
    local id = numberId(item(parameter).id)
    if id then return "/parameter/by-id/" .. id end
end

local function bounded(value, low, high)
    return math.max(low, math.min(high, value))
end

local function asPercent(parameter)
    local props = item(parameter)
    local low, high = tonumber(props.min) or 0, tonumber(props.max) or 1
    if high <= low then return 0 end
    local value = tonumber(paramValue(parameter)) or low
    return bounded((value - low) * 100 / (high - low), 0, 100)
end

local function fromPercent(parameter, percent)
    local props = item(parameter)
    local low, high = tonumber(props.min) or 0, tonumber(props.max) or 1
    return low + (high - low) * bounded(percent, 0, 100) / 100
end

local function playing(parameter)
    local value = paramValue(parameter)
    if value == true then return true end
    if type(value) == "number" then return value == 3 end
    if type(value) ~= "string" then return false end
    value = value:lower()
    return value == "connected" or value == "playing" or value == "playing connected"
end

local function clipAvailable(clip)
    if type(clip) ~= "table" then return false end
    if type(clip.video) == "table" or type(clip.audio) == "table" then return true end
    if type(clip.thumbnail) == "table" then return clip.thumbnail.is_default == false end
    return trim(paramValue(clip.name)) ~= "" and numberId(clip.id) ~= nil
end

local function selectResource(list, requested)
    if requested == nil or requested == "" then return nil end
    local key = trim(tostring(requested))
    local forcedId = key:match("^id:(%d+)$")
    local forcedIndex = key:match("^#(%d+)$")
    local numeric = tonumber(forcedIndex or key)
    if forcedIndex or (not forcedId and numeric and numeric % 1 == 0 and numeric > 0 and numeric <= #list) then
        return list[numeric], numeric
    end
    local found, position
    for i, resource in ipairs(list) do
        if (forcedId and numberId(resource.id) == forcedId)
            or (not forcedId and paramName(resource, "") == key) then
            if found then return nil, nil, "Duplicate name. Use #position or id:<id>." end
            found, position = resource, i
        end
    end
    return found, position
end

local function fileURI(value)
    local path = trim(value)
    if path:match("^file:///%S+$") then
        if path:gsub("%%%x%x", ""):find("%%") or path:find("[?#]") then return nil end
        return path
    end
    path = path:gsub("\\", "/")
    if path:match("^%a:/") then path = "/" .. path end
    if path:sub(1, 1) ~= "/" or path:sub(1, 2) == "//" or path:find("%c") then return nil end
    return "file://" .. path:gsub("([^A-Za-z0-9%-%._~/:])", function(ch) return string.format("%%%02X", ch:byte()) end)
end

local function oscString(value)
    local size = #value + 1
    return value .. string.rep("\0", -size % 4 + 1)
end

local function oscMessage(address, arguments)
    if type(address) ~= "string" or #address > 240 or not address:match("^/[A-Za-z0-9_./%-]+$") then
        return nil, "Invalid OSC address."
    end
    local types, values = { "," }, {}
    for _, arg in ipairs(arguments) do
        if type(arg) == "boolean" then
            types[#types + 1] = arg and "T" or "F"
        elseif type(arg) == "number" and arg == arg and math.abs(arg) < math.huge then
            if arg % 1 == 0 and arg >= -2147483648 and arg <= 2147483647 then
                types[#types + 1], values[#values + 1] = "i", string.pack(">i4", arg)
            elseif math.abs(arg) <= 3.402823466e38 then
                types[#types + 1], values[#values + 1] = "f", string.pack(">f", arg)
            else
                return nil, "OSC number is out of range."
            end
        elseif type(arg) == "string" and #arg <= 512 and not arg:find("\0", 1, true) then
            types[#types + 1], values[#values + 1] = "s", oscString(arg)
        else
            return nil, "Invalid OSC argument."
        end
    end
    return oscString(address) .. oscString(table.concat(types)) .. table.concat(values)
end

local function httpHost(value)
    local host = trim(value)
    if #host > 0 and #host <= 253 and host:match("^[A-Za-z0-9_.%-]+$") then return host end
end

local function guardTableList(value)
    if type(value) ~= "table" or #value > 128 then return false end
    local count = 0
    for key in pairs(value) do
        if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > #value then return false end
        count = count + 1
    end
    return count == #value
end

local function parseCatalog(json, text)
    if trim(text) == "" then return { projects = {}, osc = {} } end
    if #text > 32768 then return nil, "The catalog exceeds 32 KB." end
    local ok, data = pcall(json.decode, text)
    if not ok or type(data) ~= "table" then return nil, "Invalid catalog JSON." end
    local projects, macros = data.projects or {}, data.osc or {}
    if not guardTableList(projects) or not guardTableList(macros) then
        return nil, "Use a list of up to 128 entries for each of projects and osc."
    end
    local claimed = {}
    for i, project in ipairs(projects) do
        if type(project) ~= "table" or trim(project.name) == "" or claimed[project.name] then
            return nil, "Missing or duplicate name in projects #" .. i .. "."
        end
        local uri = fileURI(project.file)
        if not uri or not uri:lower():match("%.avc$") then return nil, "Invalid .avc path for " .. project.name .. "." end
        for _, key in ipairs({ "deck", "column" }) do
            if project[key] ~= nil and type(project[key]) ~= "string" and type(project[key]) ~= "number" then
                return nil, "Enter a name or position for " .. key .. "."
            end
        end
        if project.expected ~= nil and trim(project.expected) == "" then return nil, "Missing expected name for " .. project.name .. "." end
        if project.bridge_project ~= nil and trim(project.bridge_project) == "" then
            return nil, "Missing bridge_project for " .. project.name .. "."
        end
        local output = project.output
        if output ~= nil and (type(output) ~= "table" or
            (output.action ~= "fullscreen" and output.action ~= "apply_preset") or trim(output.target) == "") then
            return nil, "Invalid output for " .. project.name .. "."
        end
        project.uri = uri
        if uri:sub(1, 8) == "file:///" then
            local basename = uri:match("([^/]+)%.%a%a%a$")
            basename = basename and basename:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
            project.expected = project.expected or basename
        end
        claimed[project.name] = true
    end
    claimed = {}
    for i, macro in ipairs(macros) do
        if type(macro) ~= "table" or trim(macro.name) == "" or claimed[macro.name] then
            return nil, "Missing or duplicate name in osc #" .. i .. "."
        end
        if not guardTableList(macro.args or {}) or #(macro.args or {}) > 16 then
            return nil, "Invalid arguments for " .. macro.name .. "."
        end
        local packet, err = oscMessage(macro.address, macro.args or {})
        if not packet then return nil, macro.name .. " · " .. err end
        macro.packet = packet
        claimed[macro.name] = true
    end
    local snapshot = data.snapshot
    if snapshot ~= nil and (type(snapshot) ~= "string" or #snapshot > 180 or
        not snapshot:match("^/monitors/[%w_./%%%-]+$") or snapshot:find("..", 1, true)) then
        return nil, "Set snapshot to an API path under /monitors/."
    end
    return { projects = projects, osc = macros, snapshot = snapshot }
end
