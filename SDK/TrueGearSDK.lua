local module_source = debug.getinfo(1, "S").source or ""
if module_source:sub(1, 1) == "@" then
    module_source = module_source:sub(2)
end
module_source = module_source:gsub("\\", "/")
local sdk_dir = module_source:match("^(.*)/[^/]+$")
if not sdk_dir then
    error("TrueGearSDK could not determine its installation directory")
end

local json = dofile(sdk_dir .. "/json.lua")
local base64 = dofile(sdk_dir .. "/base64.lua")

local sdk = {supports_game_process = true}
local Player = {}
Player.__index = Player

local bridge_exe = sdk_dir .. "/TrueGearBridge.exe"
local retry_seconds = 5
local request_id = 0
local default_player = nil

local function quote_arg(value)
    value = tostring(value or "")
    if value:find('"', 1, true) then
        error("TrueGearSDK arguments cannot contain a double quote")
    end
    return '"' .. value .. '"'
end

local function sanitize_name(value)
    local result = tostring(value or "default"):gsub("[^%w%._%-]", "_")
    if result == "" then result = "default" end
    return result
end

local function ensure_directory(path)
    os.execute('if not exist ' .. quote_arg(path:gsub("/", "\\")) .. ' mkdir ' .. quote_arg(path:gsub("/", "\\")) .. ' >nul 2>nul')
end

local function append_line(path, line)
    local file, err = io.open(path, "ab")
    if not file then
        return false, err
    end
    local written, write_err = file:write(line, "\n")
    local closed, close_err = file:close()
    if not written then return false, write_err end
    if not closed then return false, close_err end
    return true
end

local function file_size(path)
    local file = io.open(path, "rb")
    if not file then return 0 end
    local size = file:seek("end") or 0
    file:close()
    return size
end

local function read_all(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local value = file:read("*a")
    file:close()
    return value
end

local function make_rpc(method, body)
    local rpc = {
        Method = method,
        Body = body == "" and "" or base64.encode(body),
        ReqId = tostring(request_id),
    }
    request_id = request_id + 1
    return json.encode(rpc)
end

local function deep_copy(value, seen)
    if type(value) ~= "table" then return value end
    seen = seen or {}
    if seen[value] then return seen[value] end
    local result = {}
    seen[value] = result
    for key, item in pairs(value) do
        result[deep_copy(key, seen)] = deep_copy(item, seen)
    end
    return result
end

function Player.new(app_id, api_key, game_pid, game_start)
    if game_pid ~= nil and (math.type(game_pid) ~= "integer" or game_pid < 1 or game_pid > 2147483647) then
        return nil, "invalid game process ID"
    end
    if game_start ~= nil and (not game_pid or math.type(game_start) ~= "integer" or game_start <= 0) then
        return nil, "invalid game process creation time"
    end
    local self = setmetatable({}, Player)
    self.app_id = tostring(app_id or "")
    self.api_key = tostring(api_key or "")
    self.game_pid = game_pid
    self.game_start = game_start
    self.runtime_dir = sdk_dir .. "/runtime/" .. sanitize_name(self.app_id)
    self.commands_path = self.runtime_dir .. "/commands.log"
    self.responses_path = self.runtime_dir .. "/responses.log"
    self.status_path = self.runtime_dir .. "/status.txt"
    self.response_offset = 0
    self.effects = {}
    self.pre_seek = {}
    self.pending_seek = {}
    self.started = false
    return self
end

function Player:start()
    if self.started then return true end
    ensure_directory(sdk_dir .. "/runtime")
    ensure_directory(self.runtime_dir)

    local command_file = io.open(self.commands_path, "ab")
    if not command_file then
        return false, "cannot open TrueGear bridge command queue"
    end
    command_file:close()

    local response_file = io.open(self.responses_path, "ab")
    if response_file then response_file:close() end
    self.response_offset = file_size(self.responses_path)

    self:_launch_bridge(os.time())
    self.started = true
    return true
end

function Player:_launch_bridge(now)
    if self.last_launch_at and math.abs(now - self.last_launch_at) < retry_seconds then return end
    self.last_launch_at = now
    self.last_register_at = now
    local ok, err = append_line(self.commands_path, "__restart__")
    if not ok then return false, err end
    local command = "start \"\" /b " .. quote_arg(bridge_exe:gsub("/", "\\"))
        .. " --runtime " .. quote_arg(self.runtime_dir:gsub("/", "\\"))
        .. " --app-id " .. quote_arg(self.app_id)
        .. " --api-key " .. quote_arg(self.api_key)
    if self.game_pid then command = command .. " --game-pid " .. tostring(self.game_pid) end
    if self.game_start then command = command .. " --game-start " .. tostring(self.game_start) end
    return os.execute(command)
end

function Player:_request_registration(now)
    if self.last_register_at and math.abs(now - self.last_register_at) < retry_seconds then return true end
    self.last_register_at = now
    return append_line(self.commands_path, "__restart__")
end

function Player:_poll_bridge()
    local now = os.time()
    local value = (read_all(self.status_path) or ""):match("^%s*(.-)%s*$")
    local state, heartbeat = value:match("^([^|]+)|(%d+)$")
    local alive = heartbeat ~= nil and state ~= "stopped" and math.abs(now - tonumber(heartbeat)) <= retry_seconds
    if self.started then
        if alive then
            self.status_probe_at = nil
        elseif state == "stopped" or (self.status_probe_at and now ~= self.status_probe_at) then
            self:_launch_bridge(now)
        else
            -- The bridge can be rewriting status.txt. Confirm the failure on a later poll.
            self.status_probe_at = now
        end
        if alive and state == "connected" then
            self.connected_at = self.connected_at or now
            if math.abs(now - self.connected_at) >= retry_seconds then self:_request_registration(now) end
        else
            self.connected_at = nil
        end
    end
    return alive and state == "registered", state or (value ~= "" and value or "stopped"), alive
end

function Player:get_status()
    local ready, state = self:_poll_bridge()
    if self.started then
        if ready and not self.registered then
            for uuid in pairs(self.pre_seek) do self.pending_seek[uuid] = true end
        end
        self.registered = ready
        if ready then
            for uuid in pairs(self.pending_seek) do
                if append_line(self.commands_path, make_rpc("seek_by_uuid", self.app_id .. ";" .. uuid)) then
                    self.pending_seek[uuid] = nil
                end
            end
        end
    end
    return ready, state
end

function Player:_send(method, body)
    if not self.started then
        local ok, err = self:start()
        if not ok then return false, err end
    end
    if not self:get_status() then return false, "TrueGear Player is not registered" end
    if method == "play_effect_by_content" then body = json.encode(body) end
    return append_line(self.commands_path, make_rpc(method, body or ""))
end

function Player:send_play(uuid)
    return self:_send("play_effect_by_uuid", self.app_id .. ";" .. tostring(uuid))
end

function Player:send_play_effect_by_content(effect)
    return self:_send("play_effect_by_content", effect)
end

function Player:send_seek_effect_by_uuid(uuid)
    if not self.started then
        local ok, err = self:start()
        if not ok then return false, err end
    end
    return self:pre_seek_effect(uuid)
end

function Player:pre_seek_effect(uuid)
    uuid = tostring(uuid)
    self.pre_seek[uuid] = true
    self.pending_seek[uuid] = true
    if self.started then self:get_status() end
    return true
end

function Player:stop_effect(uuid)
    return self:_send("stop", tostring(uuid))
end

function Player:stop_all()
    return self:_send("stop_all", "")
end

function Player:send_register()
    if not self.started then
        return self:start()
    end
    local _, state, alive = self:_poll_bridge()
    if alive and (state == "connected" or state == "registered") then
        return self:_request_registration(os.time())
    end
    return true
end

function Player:update()
    if self.started then self:get_status() end
    local file = io.open(self.responses_path, "rb")
    if not file then return 0 end
    local size = file:seek("end") or 0
    if size < self.response_offset then self.response_offset = 0 end
    file:seek("set", self.response_offset)

    local count = 0
    for line in file:lines() do
        local ok_rpc, rpc = pcall(json.decode, line)
        if ok_rpc and type(rpc) == "table" and rpc.Method == "seek_by_uuid" and rpc.Result then
            local ok_body, body = pcall(base64.decode, rpc.Result)
            if ok_body and body and body ~= "" then
                local ok_effect, effect = pcall(json.decode, body)
                if ok_effect and type(effect) == "table" then
                    local uuid = effect.uuid or effect.name
                    if uuid then
                        self.effects[uuid] = effect
                        count = count + 1
                    end
                end
            end
        end
    end
    self.response_offset = file:seek() or size
    file:close()
    return count
end

function Player:find_effect_by_uuid(uuid)
    self:update()
    return self.effects[tostring(uuid)]
end

function Player:shutdown()
    if self.started then
        append_line(self.commands_path, "__shutdown__")
        self.started = false
        self.registered = false
        self.last_launch_at = nil
        self.last_register_at = nil
        self.status_probe_at = nil
        self.connected_at = nil
    end
end

-- TrueGearSDK.dll-style method aliases for easy ports from C# mods.
Player.Start = Player.start
Player.GetStatus = Player.get_status
Player.SendRegist = Player.send_register
Player.SendPlay = Player.send_play
Player.SendPlayEffectByContent = Player.send_play_effect_by_content
Player.SendSeekEffectByContent = Player.send_seek_effect_by_uuid
Player.PreSeekEffect = Player.pre_seek_effect
Player.FindEffectByUuid = Player.find_effect_by_uuid
Player.StopEffect = Player.stop_effect
Player.StopAll = Player.stop_all
Player.Update = Player.update
Player.Shutdown = Player.shutdown

sdk.Player = Player
sdk.new = Player.new
sdk.copy_effect = deep_copy

function sdk.init(app_id, api_key, game_pid, game_start)
    local player, reason = Player.new(app_id, api_key, game_pid, game_start)
    if not player then return false, reason end
    local ok, err = player:start()
    if not ok then return false, err end
    default_player = player
    return true
end

local function current()
    if not default_player then
        error("TrueGearSDK.init(app_id, api_key) must be called first")
    end
    return default_player
end

function sdk.get_status()
    if not default_player then return false, "stopped" end
    return default_player:get_status()
end
function sdk.play_effect_by_uuid(uuid) return current():send_play(uuid) end
function sdk.play_effect_by_content(effect) return current():send_play_effect_by_content(effect) end
function sdk.seek_by_uuid(uuid) return current():send_seek_effect_by_uuid(uuid) end
function sdk.pre_seek_effect(uuid) return current():pre_seek_effect(uuid) end
function sdk.find_effect(uuid) return current():find_effect_by_uuid(uuid) end
function sdk.stop_effect(uuid) return current():stop_effect(uuid) end
function sdk.stop_all() return current():stop_all() end
function sdk.update() return current():update() end
function sdk.shutdown() return current():shutdown() end

return sdk
