-- language: Lua, file: mm2_winter_token_farm.lua, target: Roblox executor (MM2)
-- *полная переработка CandyFarm под Winter Tokens. Читаемый код, без обфускации.*

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local HttpService = game:GetService("HttpService")
local VirtualUser = game:GetService("VirtualUser")
local UserInputService = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")
local TeleportService = game:GetService("TeleportService")
local CoreGui = game:GetService("CoreGui")

if not game:IsLoaded() then game.Loaded:Wait() end

local Player = Players.LocalPlayer
local Environment = type(getgenv) == "function" and getgenv() or _G
local Key = "MM2WinterToken"
local AccountId = tostring(Player.UserId)
local StateMemoryKey = Key .. "Remembered"
local Remembered = type(Environment[StateMemoryKey]) == "table" and Environment[StateMemoryKey] or {}
Environment[StateMemoryKey] = Remembered

-- ---------------------------------------------------------------
-- cleanup / identity (как в оригинале)
-- ---------------------------------------------------------------
local function cleanup(callback)
    local ok, err = pcall(callback)
    local getIdentity, setIdentity = getthreadidentity or getidentity, setthreadidentity or setidentity
    if not ok and tostring(err):find("capability Plugin", 1, true)
        and type(getIdentity) == "function" and type(setIdentity) == "function" then
        local got, identity = pcall(getIdentity)
        if got then
            for _, level in ipairs({6, 8}) do
                if pcall(setIdentity, level) then ok, err = pcall(callback) end
                pcall(setIdentity, identity)
                if ok then break end
            end
        end
    end
    return ok, err
end

local function pendingWebhook(app)
    local ok, value = pcall(function()
        local box = app.WebhookBox
        local control = app.Controls and app.Controls.WebhookURL
        if not box and control and control._frame then box = control._frame:QueryDescendants("TextBox")[1] end
        return box and box.Text
    end)
    return ok and type(value) == "string" and value:sub(1, 300):match("^%s*(.-)%s*$") or nil
end

local prior = Environment[Key]
if type(prior) == "table" and type(prior.Settings) == "table" and prior.Player
    and tostring(prior.Player.UserId) == AccountId and not prior.Unloaded and prior.Running ~= false
    and prior.StateLoaded ~= false then
    prior.Settings.WebhookURL = pendingWebhook(prior) or prior.Settings.WebhookURL
    Remembered[AccountId] = table.clone(prior.Settings)
end

local function unloadPrevious(previous)
    if type(previous) ~= "table" or type(previous.Unload) ~= "function" then return end
    local ok = cleanup(function() previous:Unload() end)
    if not ok then
        previous.Running = false
        for _, connection in ipairs(previous.Connections or {}) do pcall(function() connection:Disconnect() end) end
        if type(previous.ReleaseFlight) == "function" then cleanup(function() previous:ReleaseFlight(false) end) end
        if type(previous.RestoreAntiFling) == "function" then cleanup(function() previous:RestoreAntiFling() end) end
        if previous.Webhook then cleanup(function() previous.Webhook:Close() end) end
        if previous.Window then cleanup(function() previous.Window:Destroy() end) end
    end
end
unloadPrevious(prior)

-- MM2 PlaceId
if game.PlaceId ~= 142823291 then
    warn("[MM2 WinterToken] Открой Murder Mystery 2 перед запуском.")
    return
end

-- ---------------------------------------------------------------
-- Константы предмета (Winter Tokens)
-- ---------------------------------------------------------------
local TOKEN_ID = "WinterToken"           -- CoinID-подобное имя
local TOKEN_TAG = "ServerTokenPart"      -- тег на объектах
local TOKEN_VISUAL_TAG = "TokenVisual"
local TOKEN_BAG_PATHS = {
    {"MainGUI", "Game", "TokenBags", "Container", "WinterToken"},
    {"MainGUI", "Game", "TokenBags", "Container", "Token"},
    {"MainGUI", "Game", "CoinBags", "Container", "Candy"},   -- фолбэк на старое
}
local PROFILE_TOKEN_PATTERNS = {"^WinterTokens%d%d%d%d$", "^Tokens%d%d%d%d$", "^WinterToken$"}

local Defaults = {
    FarmEnabled = false, AutoReset = false, AutoEndRound = false, AntiAFK = true, AntiFling = true, AutoReconnect = true,
    MenuKeybind = "RightControl",
    TravelSpeed = 55, TravelSpeedPresetVersion = 1, UnderfloorDepth = 6,
    TouchAssist = true,
    WebhookEnabled = false, WebhookURL = "", WebhookInterval = 10, WebhookOnFull = true,
}

local App = {
    Running = true, Player = Player, Settings = table.clone(Defaults),
    Connections = {}, Controls = {}, Collision = {}, TouchFlags = {}, Coins = {}, AntiFlingParts = {},
    TouchSupported = type(firetouchinterest) == "function",
    Cooldowns = setmetatable({}, {__mode = "k"}),
    Stats = {Collected = 0, Bags = 0, Rounds = 0, Deaths = 0, Corrections = 0},
    StartedAt = os.clock(), ActiveElapsed = 0, Status = "Disabled", BagCount = 0,
    BagCapacity = nil, BagFull = false, RoundBlocked = false, RoundSerial = 0,
    Map = nil, Target = nil, FullHandled = false, ResetRequested = false,
    PauseUntil = 0, NextScan = 0, NextRound = 0, DeathRecorded = false,
    StorageRoot = Key, AccountRoot = Key .. "/" .. AccountId,
    StatePath = Key .. "/" .. AccountId .. "/state.json",
    StateLoaded = false,
    DeathBootstrapAllowed = true,
    Flow = {Phase = "Waiting", Owner = nil, Epoch = 0, ChangedAt = os.clock()},
    ReturnTween = type(prior) == "table" and prior.ReturnTween or nil,
}
Environment[Key] = App

function App:Connect(signal, callback)
    local connection = signal:Connect(callback)
    table.insert(self.Connections, connection)
    return connection
end

function App:Notify(title, message, kind)
    if self.Window and not self.Window._destroyed then
        self.Window:Notify({Title = title, Content = message, Type = kind or "Info", Duration = 4})
    end
end

function App:Transition(phase, reason)
    local flow = self.Flow
    if flow.Phase == phase then flow.Reason = reason; return end
    local owner = phase == "Farming" and "Farm" or (phase == "Starting" and "Start")
        or ((phase == "Contact" or phase == "Confirming" or phase == "EndReady") and "EndRound") or nil
    if owner ~= "Farm" then self.HarvestPause = nil end
    if flow.Owner ~= owner or phase == "Contact" or flow.Phase == "Farming" then
        self:CancelMove()
        self:ResetPickup()
        self.Target, self.WaitingPosition = nil, nil
    end
    flow.Epoch, flow.Phase, flow.Owner, flow.Reason, flow.ChangedAt = flow.Epoch + 1, phase, owner, reason, os.clock()
end

function App:CancelEndRoundSequence(reason)
    self:StopEndRound(reason)
    if self.EndRoundCycle then
        if self.EndRoundCycle.Outcome == "Pending" then self.EndRoundCycle.Outcome = "Cancelled" end
        self.LastEndRoundReport = table.clone(self.EndRoundCycle)
    end
    self.EndRoundCycle = nil
    self.EndRoundRetryAt = 0
    self:Transition("Waiting", reason)
end

function App:RequestEndRound(reason)
    if not self.Settings.FarmEnabled then return end
    if self.Flow.Phase == "Farming" or self.Flow.Phase == "Waiting" then self:Transition("EndReady", reason) end
end

local function pathChild(parent, ...)
    for _, name in ipairs({...}) do
        parent = parent and parent:FindFirstChild(name)
    end
    return parent
end

local function finite(value, fallback, low, high)
    local number = tonumber(value)
    if not number or number ~= number or math.abs(number) == math.huge then return fallback end
    return math.clamp(number, low, high)
end

local function finiteFrame(frame)
    for _, value in ipairs({frame:GetComponents()}) do
        if value ~= value or math.abs(value) == math.huge then return false end
    end
    return true
end

local function sanitize(data)
    local settings = table.clone(Defaults)
    for k, default in pairs(Defaults) do
        if type(data) == "table" and type(data[k]) == type(default) then settings[k] = data[k] end
    end
    settings.TravelSpeed = finite(settings.TravelSpeed, 55, 10, 100)
    settings.UnderfloorDepth = finite(settings.UnderfloorDepth, 6, 2, 6)
    settings.WebhookInterval = finite(settings.WebhookInterval, 10, 1, 60)
    local validKey, key = pcall(function() return Enum.KeyCode[settings.MenuKeybind] end)
    if not validKey or not key then settings.MenuKeybind = "RightControl" end
    if #settings.WebhookURL > 300 then settings.WebhookURL = "" end
    return settings
end

function App:StateReady()
    if type(writefile) ~= "function" or type(readfile) ~= "function" or type(isfile) ~= "function"
        or type(makefolder) ~= "function" or type(isfolder) ~= "function" then return false end
    local ok = pcall(function()
        if not isfolder(self.StorageRoot) then makefolder(self.StorageRoot) end
        if not isfolder(self.AccountRoot) then makefolder(self.AccountRoot) end
    end)
    return ok
end

function App:RememberState()
    Remembered[AccountId] = table.clone(self.Settings)
end

function App:ScheduleSave()
    if self.Unloading or not self.Running or not self.StateLoaded then return end
    self:RememberState()
    self.SaveDue = os.clock() + 0.35
end

function App:SaveState()
    if not self.StateLoaded then return false, "State has not loaded yet." end
    self:RememberState()
    if not self:StateReady() then
        self.SaveDue = os.clock() + 5
        self.PersistenceMode = "Memory"
        return false, "Disk saving is unavailable."
    end
    local ok, err = pcall(function()
        writefile(self.StatePath, HttpService:JSONEncode({Version = 1, UserId = Player.UserId, Settings = self.Settings}))
    end)
    self.SaveDue = not ok and os.clock() + 5 or nil
    self.PersistenceMode, self.SaveError = ok and "Disk" or "Memory", not ok and tostring(err) or nil
    return ok, err
end

function App:LoadState()
    local saved = Remembered[AccountId]
    if type(saved) ~= "table" and self:StateReady() then
        local ok, data = pcall(function()
            if not isfile(self.StatePath) then return nil end
            return HttpService:JSONDecode(readfile(self.StatePath))
        end)
        if ok and type(data) == "table" and tostring(data.UserId) == AccountId
            and type(data.Settings) == "table" then saved = data.Settings end
    end
    local speedPresetVersion = type(saved) == "table" and saved.TravelSpeedPresetVersion
    local migrateSpeed = type(speedPresetVersion) ~= "number" or speedPresetVersion ~= speedPresetVersion
        or speedPresetVersion < 1 or speedPresetVersion == math.huge
    self.Settings = sanitize(saved)
    if migrateSpeed then
        self.Settings.TravelSpeed = 55
        self.Settings.TravelSpeedPresetVersion = 1
    end
    self.RestoredState = type(saved) == "table"
    self.StateLoaded = true
    self:RememberState()
    if migrateSpeed then self:SaveState() end
end

local function enumName(value)
    return tostring(value):match("([^%.]+)$")
end

local function isDisconnect(name)
    return type(name) == "string" and (name == "ServerShutdown"
        or (name:sub(1, 10) == "Disconnect" and name ~= "DisconnectClientRequest" and name ~= "DisconnectRejoin"))
end

local disconnectCodes
local function connectionErrorName(value)
    if value == nil then return nil end
    local named, name = pcall(function() return value.Name end)
    if named and type(name) == "string" then return name end
    local number = tonumber(value)
    if not number then
        local valued, numberValue = pcall(function() return value.Value end)
        if valued then number = tonumber(numberValue) end
    end
    if not number then return enumName(value) end
    if not disconnectCodes then
        local codes = {[288] = "ServerShutdown", [276] = "DisconnectRejoin", [285] = "DisconnectClientRequest"}
        pcall(function()
            for _, item in ipairs(Enum.ConnectionError:GetEnumItems()) do codes[item.Value] = item.Name end
        end)
        disconnectCodes = codes
    end
    return disconnectCodes[number]
end

function App:DisconnectReason()
    local ok, code = pcall(function() return GuiService:GetErrorCode() end)
    local name = ok and connectionErrorName(code) or nil
    if isDisconnect(name) then return name end
    if name == "DisconnectClientRequest" or name == "DisconnectRejoin" then return nil end
    if not ok or code == nil then
        local typed, kind = pcall(function() return GuiService:GetErrorType() end)
        local kindName = typed and connectionErrorName(kind) or nil
        if isDisconnect(kindName) then return kindName end
        if kindName == "DisconnectClientRequest" or kindName == "DisconnectRejoin" then return nil end
    end
    local readable, reason = pcall(function()
        local gui = CoreGui:FindFirstChild("RobloxPromptGui")
        local overlay = gui and gui:FindFirstChild("promptOverlay")
        local prompt = overlay and overlay:FindFirstChild("ErrorPrompt")
        if not prompt or prompt.Visible ~= true or overlay.Visible == false or gui.Enabled == false then return end
        local message = pathChild(prompt, "MessageArea", "ErrorFrame", "ErrorMessage")
        local suffix = message and tostring(message.Text):match("%(([^()]*)%)%s*$")
        local number = suffix and tonumber(suffix:match("(%d+)%s*$"))
        local promptName = number and connectionErrorName(number)
        return isDisconnect(promptName) and promptName or nil
    end)
    return readable and reason or nil
end

function App:CancelReconnect()
    self.ReconnectPending = nil
    self.ReconnectStatus = "Off"
end

function App:QueueReconnect(reason)
    if not self.Running or self.Unloading or not self.Settings.AutoReconnect or self.ReconnectPending then return end
    self.StartGuard = nil
    self.ReconnectPending = {Reason = reason, Attempts = 0, NextAt = os.clock() + 3, InFlight = false}
    self.ReconnectStatus = "Reconnecting in 3 seconds"
    self.Settings.WebhookURL = pendingWebhook(self) or self.Settings.WebhookURL
    self:SaveState()
    cleanup(function() self:ReleaseFlight(false) end)
    self:Transition("Reconnecting", reason)
    self:Notify("Auto Reconnect", "Disconnected. Rejoining the game...", "Info")
end

function App:ReconnectFailed(message)
    local pending = self.ReconnectPending
    if not pending or not pending.InFlight then return end
    pending.InFlight = false
    pending.NextAt = os.clock() + math.min(30, 3 * 2 ^ math.min(pending.Attempts - 1, 4))
    self.ReconnectError = tostring(message)
    self.ReconnectStatus = "Reconnect failed; retrying"
end

function App:ReconnectTick()
    if not self.Running or self.Unloading or not self.Settings.AutoReconnect then return end
    if not self.ReconnectPending then
        local reason = self:DisconnectReason()
        if not reason then self.ReconnectStatus = "Waiting for disconnect"; return end
        self:QueueReconnect(reason)
    end
    local pending, now = self.ReconnectPending, os.clock()
    if pending.InFlight then
        if now >= pending.Deadline then self:ReconnectFailed("Teleport did not complete") end
        return
    end
    if now < pending.NextAt then return end
    pending.Attempts, pending.InFlight, pending.Deadline = pending.Attempts + 1, true, now + 30
    self.ReconnectStatus = "Joining game (attempt " .. pending.Attempts .. ")"
    local ok, err = pcall(function() TeleportService:Teleport(game.PlaceId, Player) end)
    if self.ReconnectPending ~= pending then return end
    if not ok then self:ReconnectFailed(err) end
end

function App:StartReconnect()
    self.ReconnectMonitor = {}
    self.ReconnectMonitor.ErrorSignal = pcall(function()
        self:Connect(GuiService.ErrorMessageChanged, function() self:ReconnectTick() end)
    end)
    self.ReconnectMonitor.TeleportFailure = pcall(function()
        self:Connect(TeleportService.TeleportInitFailed, function(player, result, message, placeId)
            if player ~= Player or placeId ~= game.PlaceId or enumName(result) == "IsTeleporting" then return end
            self:ReconnectFailed(message)
        end)
    end)
    self.ReconnectMonitor.TeleportState = pcall(function()
        self:Connect(Player.OnTeleport, function(state)
            if state == Enum.TeleportState.Failed then self:ReconnectFailed("Teleport failed") end
        end)
    end)
    self.ReconnectWorker = task.spawn(function()
        while self.Running do
            local ok, err = pcall(function() self:ReconnectTick() end)
            if not ok then self.ReconnectError = tostring(err) end
            task.wait(1)
        end
    end)
end

-- ---------------------------------------------------------------
-- Игровые модули
-- ---------------------------------------------------------------
local gameplay = pathChild(ReplicatedStorage, "Remotes", "Gameplay")
local roundModule = pathChild(ReplicatedStorage, "Modules", "CurrentRoundClient")
local profileModule = pathChild(ReplicatedStorage, "Modules", "ProfileData")
local roundOK, RoundData = pcall(require, roundModule)
local profileOK, Profile = pcall(require, profileModule)
if not roundOK or type(RoundData) ~= "table" or not gameplay then
    App.Running = false
    warn("[MM2 WinterToken] CurrentRoundClient/Gameplay unavailable; no movement started.")
    return
end
if not profileOK then Profile = nil end

-- ---------------------------------------------------------------
-- Карта и токены
-- ---------------------------------------------------------------
function App:GetMap()
    for _, map in ipairs(CollectionService:GetTagged("CurrentMap")) do
        if map:IsA("Model") and map.Name ~= "Lobby" and map:IsDescendantOf(workspace) then return map end
    end
    for _, map in ipairs(workspace:GetChildren()) do
        if map:IsA("Model") and map.Name ~= "Lobby" and map:FindFirstChild("TokenContainer", true) then return map end
    end
    return nil
end

function App:ScanCoins()
    local coins, seen = {}, {}
    local function add(coin)
        if coin and not seen[coin] then
            seen[coin] = true
            if self:TokenVisual(coin) then coins[#coins + 1] = coin end
        end
    end
    -- новые теги + фолбэк на старые
    for _, coin in ipairs(CollectionService:GetTagged(TOKEN_TAG)) do add(coin) end
    for _, coin in ipairs(CollectionService:GetTagged("ServerCoinPart")) do add(coin) end
    for _, visual in ipairs(CollectionService:GetTagged(TOKEN_VISUAL_TAG)) do add(visual.Parent) end
    for _, visual in ipairs(CollectionService:GetTagged("CoinVisual")) do add(visual.Parent) end
    if self.Map and self.Map:IsDescendantOf(workspace) then
        for _, coin in ipairs(self.Map:QueryDescendants('BasePart[$CoinID = "' .. TOKEN_ID .. '"]')) do add(coin) end
        for _, coin in ipairs(self.Map:QueryDescendants('BasePart[$CoinID = "Token"]')) do add(coin) end
        for _, coin in ipairs(self.Map:QueryDescendants('BasePart[$CoinID = "WinterToken"]')) do add(coin) end
        for _, coin in ipairs(self.Map:QueryDescendants('BasePart[$CoinID = "Candy"]')) do add(coin) end
    end
    self.Coins = coins
end

function App:GetCharacter()
    local character = Player.Character
    local humanoid = character and character:FindFirstChildOfClass("Humanoid")
    local root = character and character:FindFirstChild("HumanoidRootPart")
    return character, humanoid, root
end

function App:IsRoundParticipantAlive(entry)
    if not entry or type(entry.Role) ~= "string" or entry.Dead == true or entry.Killed == true then return false end
    local alive = Player:GetAttribute("Alive")
    if entry.Role == "Survivor" or entry.Role == "Zombie" then return entry.Dead == false or alive ~= false end
    return entry.Dead == false and alive == true
end

function App:RoundState()
    local character, humanoid, root = self:GetCharacter()
    if not character or not humanoid or not root or humanoid.Health <= 0
        or humanoid:GetState() == Enum.HumanoidStateType.Dead then return false, "Dead / respawning" end
    local timer = workspace:FindFirstChild("RoundTimerPart")
    local remaining = timer and timer:GetAttribute("Time")
    if type(remaining) ~= "number" or remaining <= 0 or remaining ~= remaining then
        return false, "Waiting for an active round"
    end
    local entry = RoundData.PlayerData and RoundData.PlayerData[Player.Name]
    if self.RoundBlocked or not self.Map or not self.Map.Parent or not self:IsRoundParticipantAlive(entry) then
        return false, "Waiting for an active round"
    end
    if self.BoundsMap ~= self.Map then
        self.BoundsFrame, self.BoundsSize = self.Map:GetBoundingBox()
        self.BoundsMap = self.Map
    end
    local offset = root.Position - self.BoundsFrame.Position
    if math.abs(offset.X) > self.BoundsSize.X / 2 + 100
        or math.abs(offset.Z) > self.BoundsSize.Z / 2 + 100
        or math.abs(offset.Y) > self.BoundsSize.Y / 2 + 200 then
        return false, "Outside the active map"
    end
    return true, "Active", character, humanoid, root
end

function App:RoundOngoing()
    local timer = workspace:FindFirstChild("RoundTimerPart")
    local remaining = timer and timer:GetAttribute("Time")
    return not self.RoundBlocked and self.Map and self.Map.Parent ~= nil
        and type(remaining) == "number" and remaining > 0 and remaining == remaining
end

-- ---------------------------------------------------------------
-- Визуал токена
-- ---------------------------------------------------------------
function App:TokenVisual(coin)
    if not coin or not coin:IsA("BasePart") or not coin.Parent or not self.Map
        or not coin:IsDescendantOf(self.Map) then return nil end
    local id = coin:GetAttribute("CoinID")
    if id ~= TOKEN_ID and id ~= "Token" and id ~= "WinterToken" and id ~= "Candy" then return nil end
    if coin:GetAttribute("Collected") or coin:GetAttribute("RoundEnd") or coin:GetAttribute("Delete") then return nil end
    local visual = coin:FindFirstChild("CoinVisual") or coin:FindFirstChild("TokenVisual")
    if not visual or not visual:IsA("BasePart") or visual.Transparency >= 0.99
        or 1 - (1 - visual.Transparency) * (1 - visual.LocalTransparencyModifier) >= 0.99
        or visual:GetAttribute("Collected") or visual:GetAttribute("RoundEnd") or visual:GetAttribute("Delete") then return nil end
    return visual
end

-- ---------------------------------------------------------------
-- Чтение мешка токенов
-- ---------------------------------------------------------------
function App:ReadBag()
    local bag
    for _, path in ipairs(TOKEN_BAG_PATHS) do
        local b = pathChild(Player:FindFirstChild("PlayerGui"), table.unpack(path))
        if b then bag = b; break end
    end
    local label = bag and pathChild(bag, "CurrencyFrame", "Icon", "Coins")
    local baseline
    if label then
        local count = tonumber((label.Text:gsub(",", "")))
        if count and count == count and count >= 0 and count < math.huge then
            self.BagCount, baseline = math.max(self.BagCount, count), count
        end
    end
    local full = bag and bag:FindFirstChild("Full")
    if full and full.Visible and bag.Visible then self.BagFull = true end
    if self.BagCapacity and self.BagCount >= self.BagCapacity then self.BagFull = true end
    if self.AcknowledgedCount == nil and baseline ~= nil then self.AcknowledgedCount = baseline end
end

function App:TotalToken()
    local materials = Profile and Profile.Materials and Profile.Materials.Owned
    if type(materials) ~= "table" then return nil end
    local value, year = nil, 0
    for key, count in pairs(materials) do
        local keyStr = tostring(key)
        for _, pattern in ipairs(PROFILE_TOKEN_PATTERNS) do
            local candidate = keyStr:match(pattern)
            if candidate then
                local num = tonumber(candidate) or tonumber(keyStr:match("(%d+)")) or 0
                if num > year then year, value = num, tonumber(count) end
            end
        end
    end
    return value
end

function App:Snapshot()
    local elapsed = math.max(0, os.clock() - self.StartedAt)
    return {
        Collected = self.Stats.Collected, Bags = self.Stats.Bags, Rounds = self.Stats.Rounds,
        Deaths = self.Stats.Deaths, Elapsed = elapsed,
        Rate = self.ActiveElapsed > 0 and self.Stats.Collected * 3600 / self.ActiveElapsed or 0,
        BagCount = self.BagCount, BagCapacity = self.BagCapacity,
        Map = self.Map and self.Map.Name or "Lobby", Status = self.Status, TotalToken = self:TotalToken(),
    }
end

function App:RestoreTouchFlags()
    for part, value in pairs(self.TouchFlags) do
        if part.Parent then pcall(function() part.CanTouch = value end) end
    end
    table.clear(self.TouchFlags)
end

function App:RestoreCollision()
    for part, value in pairs(self.Collision) do
        if part.Parent then pcall(function() part.CanCollide = value end) end
    end
    table.clear(self.Collision)
    self:RestoreTouchFlags()
end

function App:FinishTouch()
    local contact = self.TouchContact
    self.TouchContact = nil
    if contact and contact.Root.Parent and contact.Coin.Parent and type(firetouchinterest) == "function" then
        local ok, err = pcall(firetouchinterest, contact.Root, contact.Coin, 1)
        if not ok then self:DisableTouchAssist(err) end
    end
end

function App:ResetPickup()
    self:FinishTouch()
    self.ArrivedAt, self.NextTouchAt, self.TouchAttempts, self.TouchSent = nil, 0, 0, false
end

function App:CalculateHarvestDelay(distance, speed)
    distance = tonumber(distance)
    if not distance or distance ~= distance or math.abs(distance) == math.huge then return 2.5 end
    speed = finite(speed or self.Settings.TravelSpeed, 55, 10, 100)
    return math.clamp(0.2 + math.max(0, distance) / speed, 0.35, 2.5)
end

function App:UpdateHarvestPause(pause, root, force)
    local now = os.clock()
    if not force and now < (pause.NextPlanAt or 0) and pause.Speed == self.Settings.TravelSpeed
        and pause.Depth == self.Settings.UnderfloorDepth and pause.TouchAssist == self.Settings.TouchAssist
        and (not pause.NextCoin or self:TokenVisual(pause.NextCoin)) then return end
    local route = self:PlanCoinRoute(root, pause.PickupCoin)
    local candidate = route[1]
    pause.NextCoin = candidate and candidate.Coin
    pause.Distance = candidate and (candidate.Position - pause.Position).Magnitude or 0
    pause.Duration = self:CalculateHarvestDelay(pause.Distance)
    pause.Until, pause.NextPlanAt = pause.StartedAt + pause.Duration, now + 0.15
    pause.Speed, pause.Depth, pause.TouchAssist = self.Settings.TravelSpeed, self.Settings.UnderfloorDepth, self.Settings.TouchAssist
end

function App:BeginHarvestPause()
    if not self.Running or self.Unloading or not self.Settings.FarmEnabled or self.BagFull
        or self.Flow.Phase ~= "Farming" then return end
    local active, _, character, _, root = self:RoundState()
    if not active then return end
    local now, pause = os.clock(), self.HarvestPause
    if pause and pause.Root == root and pause.Map == self.Map and pause.Serial == self.RoundSerial
        and now < pause.Until then
        pause.StartedAt = now
        self:ScanCoins()
        self:UpdateHarvestPause(pause, root, true)
        return
    end
    local pickupCoin = self.ArrivedAt and (self.TouchSent or not self.Settings.TouchAssist) and self.Target or nil
    self:CancelMove()
    self:ResetPickup()
    self.Target, self.WaitingPosition = nil, nil
    pause = {StartedAt = now, Position = root.Position, Root = root, PickupCoin = pickupCoin,
        Character = character, Map = self.Map, Serial = self.RoundSerial}
    self.HarvestPause = pause
    self:ScanCoins()
    self:UpdateHarvestPause(pause, root, true)
    root.AssemblyLinearVelocity, root.AssemblyAngularVelocity = Vector3.zero, Vector3.zero
    self.Expected = root.Position
    self.Status = "Token collected: waiting before next flight"
end

function App:CancelMove()
    local motion = self.Motion
    self.Motion = nil
    if motion then pcall(function() motion.Tween:Cancel() end) end
    if self.ReturnTween then
        pcall(function() self.ReturnTween:Cancel() end)
        self.ReturnTween = nil
    end
end

function App:DisableTouchAssist(reason)
    local changed = self.Settings.TouchAssist
    self.TouchSupported, self.Settings.TouchAssist = false, false
    if reason then self.LastTouchError = tostring(reason) end
    if changed then
        self:ResetPickup()
        self:CancelMove()
        self.Target, self.WaitingPosition = nil, nil
        self:ScheduleSave()
    end
    local control = self.Controls.TouchAssist
    if control and not self.Unloading then
        control:Set(false, true)
        control:SetLocked(true)
        control:SetDesc("requires executor support")
    end
end

function App:ReleaseFlight(restorePosition)
    self.HarvestPause = nil
    self:StopEndRound("Movement stopped")
    self:CancelMove()
    self:ResetPickup()
    local _, humanoid, root = self:GetCharacter()
    local flightHumanoid = self.FlightCharacter and self.FlightCharacter:FindFirstChildOfClass("Humanoid")
    if restorePosition and root and humanoid and humanoid.Health > 0 and self:RoundState()
        and self.LastSurface and self.FlightCharacter == Player.Character then
        local duration = math.max(0.1, (root.Position - self.LastSurface.Position).Magnitude / self.Settings.TravelSpeed)
        self.ReturnTween = TweenService:Create(root, TweenInfo.new(duration, Enum.EasingStyle.Linear), {CFrame = self.LastSurface})
        self.ReturnTween:Play()
        root.AssemblyLinearVelocity = Vector3.zero
    end
    self:RestoreCollision()
    if flightHumanoid and self.SavedAutoRotate ~= nil then
        flightHumanoid.AutoRotate = self.SavedAutoRotate
        flightHumanoid.PlatformStand = self.SavedPlatformStand == true
        if flightHumanoid.Health > 0 and not self.SavedPlatformStand then
            flightHumanoid:ChangeState(Enum.HumanoidStateType.GettingUp)
        end
    end
    self.SavedAutoRotate, self.SavedPlatformStand, self.FlightCharacter, self.Expected, self.WaitingPosition = nil, nil, nil, nil, nil
end

function App:PrepareFlight(character, humanoid, root)
    if self.EndRoundAttempt and self.EndRoundAttempt.Character == character and self.FlightCharacter == character then
        return
    end
    if self.FlightCharacter ~= character then
        self:ReleaseFlight(false)
        self.FlightCharacter, self.SavedAutoRotate = character, humanoid.AutoRotate
        self.SavedPlatformStand = humanoid.PlatformStand
        self.LastSurface = root.CFrame
    end
    for _, part in ipairs(character:QueryDescendants("BasePart")) do
        if self.Collision[part] == nil then self.Collision[part] = part.CanCollide end
        part.CanCollide = false
        if not self.Settings.TouchAssist then
            if self.TouchFlags[part] == nil then self.TouchFlags[part] = part.CanTouch end
            part.CanTouch = true
        end
    end
    humanoid.AutoRotate = false
    humanoid.PlatformStand = true
end

function App:RestoreAntiFling()
    for part, value in pairs(self.AntiFlingParts) do
        if part.Parent then pcall(function() part.CanCollide = value end) end
        self.AntiFlingParts[part] = nil
    end
    self.AntiFlingStable = nil
end

function App:UpdateAntiFling()
    if not self.Running or self.Unloading or not self.Settings.AntiFling then self:RestoreAntiFling(); return end
    local exempt = self.Flow.Phase == "Contact" and self.EndRoundAttempt and self.EndRoundAttempt.TargetCharacter
    local seen = {}
    for _, other in ipairs(Players:GetPlayers()) do
        local character = other ~= Player and other.Character
        if character and character:IsDescendantOf(workspace) then
            for _, part in ipairs(character:QueryDescendants("BasePart")) do
                seen[part] = true
                if character == exempt then
                    local original = self.AntiFlingParts[part]
                    if original ~= nil then part.CanCollide = original; self.AntiFlingParts[part] = nil end
                else
                    if self.AntiFlingParts[part] == nil then self.AntiFlingParts[part] = part.CanCollide end
                    if part.CanCollide then part.CanCollide = false end
                end
            end
        end
    end
    for part, original in pairs(self.AntiFlingParts) do
        if not seen[part] then
            if part.Parent then pcall(function() part.CanCollide = original end) end
            self.AntiFlingParts[part] = nil
        end
    end
end

function App:GuardLocalFling()
    if not self.Settings.AntiFling or self.Flow.Phase == "Contact" then self.AntiFlingStable = nil; return end
    local character, humanoid, root = self:GetCharacter()
    if not character or not humanoid or not root or root.Anchored or humanoid.Health <= 0
        or humanoid:GetState() == Enum.HumanoidStateType.Dead then self.AntiFlingStable = nil; return end
    local velocity = root.AssemblyLinearVelocity or Vector3.zero
    local speed = velocity.Magnitude
    local horizontal = Vector3.new(velocity.X, 0, velocity.Z).Magnitude
    local spin = (root.AssemblyAngularVelocity or Vector3.zero).Magnitude
    local valid = finiteFrame(root.CFrame)
    if speed ~= speed or spin ~= spin or speed == math.huge or spin == math.huge
        or horizontal > 180 or velocity.Y > 180 or spin > 100 or not valid then
        local stable = self.AntiFlingStable
        self:CancelMove()
        self:ResetPickup()
        self.Target, self.WaitingPosition, self.Expected = nil, nil, nil
        if stable and stable.Character == character and stable.Map == self.Map and stable.Serial == self.RoundSerial
            and os.clock() - stable.At <= 2 then root.CFrame = stable.Frame end
        for _, part in ipairs(character:QueryDescendants("BasePart")) do
            part.AssemblyLinearVelocity, part.AssemblyAngularVelocity = Vector3.zero, Vector3.zero
        end
        self.FlingBlocks = (self.FlingBlocks or 0) + 1
    elseif valid and speed <= 80 and spin <= 50 then
        self.AntiFlingStable = {Character = character, Map = self.Map, Serial = self.RoundSerial, Frame = root.CFrame, At = os.clock()}
    end
end

function App:MovementState()
    if self.DeathEndRoundContext then return self:DeathEndRoundState() end
    local active, reason, character, humanoid, root = self:RoundState()
    if not active and reason == "Outside the active map" and self.EndRoundAttempt then
        character, humanoid, root = self:GetCharacter()
        if character == self.EndRoundAttempt.Character and root == self.EndRoundAttempt.Root and finiteFrame(root.CFrame) then
            return true, "Auto End Round contact", character, humanoid, root
        end
    end
    return active, reason, character, humanoid, root
end

function App:PhysicsTick()
    if not self.Running then return end
    self:UpdateAntiFling()
    if self:StepEndRoundRecovery() then return end
    if self:StepRoundStart(true) then return end
    self:GuardLocalFling()
    if not self.Settings.FarmEnabled or not self.FlightCharacter or os.clock() < self.PauseUntil then return end
    local active, _, character, humanoid, root = self:MovementState()
    if active and character == self.FlightCharacter then
        if self.EndRoundAttempt then return end
        self:PrepareFlight(character, humanoid, root)
    else
        self.Target = nil
        self:ReleaseFlight(false)
    end
end

function App:Move(root, position)
    if self.Flow.Owner == "EndRound" then return false end
    local distance = (position - root.Position).Magnitude
    root.AssemblyLinearVelocity, root.AssemblyAngularVelocity = Vector3.zero, Vector3.zero
    if distance <= 0.35 then
        self:CancelMove()
        root.CFrame = CFrame.new(position) * root.CFrame.Rotation
        self.Expected = position
        return true
    end
    local motion = self.Motion
    if not motion or motion.Root ~= root or (motion.Destination - position).Magnitude > 0.05
        or motion.Speed ~= self.Settings.TravelSpeed then
        self:CancelMove()
        local duration = math.max(0.05, distance / self.Settings.TravelSpeed)
        local tween = TweenService:Create(root, TweenInfo.new(duration, Enum.EasingStyle.Linear), {
            CFrame = CFrame.new(position) * root.CFrame.Rotation,
        })
        self.Motion = {Tween = tween, Root = root, Start = root.Position, Destination = position,
            Duration = duration, StartedAt = os.clock(), Speed = self.Settings.TravelSpeed}
        tween:Play()
    end
    self.Expected = root.Position
    return false
end

function App:SafePoint()
    if not self.Map then return nil end
    if self.SafeMap ~= self.Map or not self.SafeCFrame then
        local frame, size = self.Map:GetBoundingBox()
        local point = Vector3.new(frame.Position.X, frame.Position.Y + size.Y / 2 + 80, frame.Position.Z)
        self.SafeCFrame, self.SafeMap = CFrame.new(point), self.Map
        if self.SafePlatform then cleanup(function() self.SafePlatform:Destroy() end) end
        local platform = Instance.new("Part")
        platform.Name, platform.Size = "MM2WinterToken_SafePlatform", Vector3.new(14, 1, 14)
        platform.Anchored, platform.CanCollide, platform.CanTouch = true, true, false
        platform.Transparency, platform.Material = 0.55, Enum.Material.Neon
        platform.Color = Color3.fromRGB(120, 200, 255)
        platform.CFrame, platform.Parent = CFrame.new(point - Vector3.new(0, 3, 0)), workspace
        self.SafePlatform = platform
    end
    return self.SafeCFrame.Position
end

function App:Park(root, dt, status)
    self.HarvestPause = nil
    self:StopEndRound("Safe zone")
    self:CancelMove()
    self:ResetPickup()
    local point = self:SafePoint()
    if point then
        root.CFrame = CFrame.new(point) * root.CFrame.Rotation
        root.AssemblyLinearVelocity, root.AssemblyAngularVelocity = Vector3.zero, Vector3.zero
        self.Expected = point
    end
    self.Status = status or "Safe zone"
    self.Target = nil
    self.WaitingPosition = nil
end

function App:RoundTimerStarted()
    local timer = workspace:FindFirstChild("RoundTimerPart")
    local remaining = timer and timer:GetAttribute("Time")
    return type(remaining) == "number" and remaining > 0 and remaining < math.huge
end

function App:ArmRoundStart(excludedMap, entry)
    if not self.Settings.FarmEnabled or self.ReconnectPending or self.Unloading
        or (not excludedMap and self.StartCompletedMap == self.Map and self.Map ~= nil) then return end
    local guard = not excludedMap and self.StartGuard or nil
    guard = guard or {ExcludedMap = excludedMap}
    if type(entry) == "table" then guard.Entry = entry end
    self.StartGuard = guard
end

function App:OnRoundRoleSelected(role)
    if type(role) == "table" then role = role.SelectedRole end
    if role ~= "Innocent" and role ~= "Sheriff" and role ~= "Hero" and role ~= "Murderer"
        and role ~= "Survivor" and role ~= "Zombie" then return end
    if not self.Running or self:RoundTimerStarted() then return end
    self:ArmRoundStart()
    if self.StartGuard then self.StartGuard.ExcludedMap = nil end
end

function App:StepRoundStart(holdOnly)
    local guard = self.StartGuard
    if not guard then return false end
    if not self.Running or self.Unloading or not self.Settings.FarmEnabled or self.ReconnectPending
        or self.BagFull or self.DeathEndRoundContext or self.EndRoundAttempt or self.EndRoundCycle
        or os.clock() < self.PauseUntil then self.StartGuard = nil; return false end
    local map = self.Map
    if not map or map == guard.ExcludedMap or not map:IsDescendantOf(workspace) then return false end
    local character, humanoid, root = self:GetCharacter()
    local entry = RoundData.PlayerData and RoundData.PlayerData[Player.Name]
    if self:IsRoundParticipantAlive(entry) then guard.Entry = nil else entry = guard.Entry or entry end
    local role = entry and entry.Role
    local participant = role == "Innocent" or role == "Sheriff" or role == "Hero" or role == "Murderer"
        or role == "Survivor" or role == "Zombie"
    if not participant or not self:IsRoundParticipantAlive(entry) or not character or not humanoid or not root
        or not character:IsDescendantOf(workspace) or not humanoid:IsDescendantOf(character)
        or not root:IsDescendantOf(character) or root.Anchored or humanoid.Health <= 0
        or humanoid:GetState() == Enum.HumanoidStateType.Dead or not finiteFrame(root.CFrame)
        or (guard.Character and (guard.Character ~= character or guard.Root ~= root or guard.Map ~= map)) then
        if guard.Character then self.StartGuard = nil end
        return false
    end
    guard.Character, guard.Root, guard.Map = character, root, map
    self.DeathEligibleCharacter, self.DeathObservedRoundSerial = character, self.RoundSerial
    self:Transition("Starting", "Round start protection")
    self:PrepareFlight(character, humanoid, root)
    if not holdOnly and self:RoundState() then
        self:ScanCoins()
        self.NextScan = os.clock() + 0.75
        local coin = self:PickCoin(root)
        if coin then
            local position = self:CoinDestination(coin)
            self:Transition("Farming", "First token after round start")
            self:CancelMove()
            self:ResetPickup()
            root.CFrame = CFrame.new(position) * root.CFrame.Rotation
            root.AssemblyLinearVelocity, root.AssemblyAngularVelocity = Vector3.zero, Vector3.zero
            self.Target, self.Expected, self.AntiFlingStable = coin, position, nil
            self.ArrivedAt, self.ProgressAt, self.BestDistance = os.clock(), os.clock(), 0
            self.StartGuard, self.StartCompletedMap = nil, map
            self.LastStartTeleport = {Map = map, Serial = self.RoundSerial, Coin = coin, At = os.clock()}
            return false
        end
    end
    self:Park(root, 0, self:RoundTimerStarted() and "Safe zone: waiting for tokens" or "Safe zone: waiting for round start")
    return true
end

function App:SetFarm(enabled)
    enabled = enabled == true
    self.StartGuard = nil
    if not enabled then self:CancelDeathEndRound(true) end
    self:CancelEndRoundSequence("Farm changed")
    self:CancelMove()
    self:ResetPickup()
    self.Settings.FarmEnabled = enabled
    self.Target, self.ManualPark, self.WaitingPosition = nil, false, nil
    self:ScheduleSave()
    if not enabled then
        self.DeathEligibleCharacter = nil
        self:ReleaseFlight(true)
        self.Status = "Disabled"
        self:Transition("Disabled", "Manual stop")
    elseif self.Map and not self:RoundTimerStarted() then
        self:ArmRoundStart()
    end
    if self.Controls.FarmEnabled and not self.Unloading then self.Controls.FarmEnabled:Set(enabled, true) end
end

function App:Set(key, value)
    if key ~= "FarmEnabled" and self.Settings[key] == value then return end
    if key == "TouchAssist" and value == true and (not self.TouchSupported or type(firetouchinterest) ~= "function") then
        self:DisableTouchAssist()
        return
    end
    if key == "TravelSpeed" or key == "UnderfloorDepth" or key == "TouchAssist" then
        self:CancelMove()
        self:ResetPickup()
        self.Target, self.WaitingPosition = nil, nil
        table.clear(self.Cooldowns)
    end
    if key == "FarmEnabled" then self:SetFarm(value) else self.Settings[key] = value end
    if key == "AutoEndRound" and not value then
        self:CancelDeathEndRound(true)
        self:CancelEndRoundSequence("Auto End Round disabled")
    end
    if key == "AntiFling" then self:UpdateAntiFling(); self.AntiFlingStable = nil end
    if key == "AutoReconnect" and not value then self:CancelReconnect() end
    if key == "TouchAssist" and value == true then self:RestoreTouchFlags() end
    if key == "WebhookURL" and self.Controls.WebhookURL and not self.Unloading then
        self.Controls.WebhookURL:Set(value, true)
    end
    self:ScheduleSave()
end

function App:ResetRound()
    self.StartGuard = nil
    self.AntiFlingStable = nil
    self:CancelDeathEndRound(false)
    self.DeathBootstrapAllowed, self.DeathObservedRoundSerial = false, nil
    self:CancelEndRoundSequence("New round")
    self.EndRoundRetryAt, self.EndRoundTries, self.EndRoundResult = 0, 0, nil
    self:CancelMove()
    self:ResetPickup()
    self.RoundSerial = self.RoundSerial + 1
    self.BagCount, self.BagCapacity, self.BagFull = 0, nil, false
    self.AcknowledgedCount = 0
    self.FullHandled, self.ResetRequested, self.DeathRecorded = false, false, false
    self.Target, self.ManualPark, self.PauseUntil, self.WaitingPosition = nil, false, 0, nil
    self.LastSurface = nil
    self.DeathEligibleCharacter = nil
    table.clear(self.Cooldowns)
end

function App:EndRound()
    self.StartGuard = nil
    if self.EndRoundCycle then
        if not self:ObserveEndRound(self.EndRoundCycle) then self.EndRoundCycle.Outcome = "RoundEnded" end
        self.LastEndRoundReport = table.clone(self.EndRoundCycle)
    end
    self.AntiFlingStable = nil
    self:CancelDeathEndRound(false)
    self:ResetPickup()
    self.RoundBlocked = true
    self.Target, self.ManualPark = nil, false
    self.DeathEligibleCharacter = nil
    self:ReleaseFlight(false)
    self:CancelEndRoundSequence("Round ended")
    self:Transition("WaitingRound", "Round ended")
end

local RouteCandidateLimit, RoutePasses, RouteEpsilon = 32, 2, 0.0001

function App:CoinDestination(coin)
    return self.Settings.TouchAssist
        and coin.Position - Vector3.new(0, self.Settings.UnderfloorDepth, 0) or coin.Position
end

function App:PlanCoinRoute(root, excludedCoin)
    local candidates, seen = {}, {}
    local now, origin = os.clock(), root.Position
    for order, coin in ipairs(self.Coins) do
        if not seen[coin] then
            seen[coin] = true
            if coin ~= excludedCoin and self:TokenVisual(coin) and (self.Cooldowns[coin] or 0) <= now then
                local position = self:CoinDestination(coin)
                local distance = (position - origin).Magnitude
                if distance == distance and distance < math.huge
                    and (#candidates < RouteCandidateLimit or distance < candidates[#candidates].StartDistance) then
                    local insertAt = #candidates + 1
                    while insertAt > 1 and distance < candidates[insertAt - 1].StartDistance do insertAt = insertAt - 1 end
                    table.insert(candidates, insertAt, {Coin = coin, Position = position, StartDistance = distance, Order = order})
                    if #candidates > RouteCandidateLimit then table.remove(candidates) end
                end
            end
        end
    end
    local route, used, distances = {}, {}, {}
    for index, candidate in ipairs(candidates) do
        candidate.RouteIndex = index
        distances[index] = {[index] = 0}
    end
    for first = 1, #candidates - 1 do
        for last = first + 1, #candidates do
            local distance = (candidates[first].Position - candidates[last].Position).Magnitude
            distances[first][last], distances[last][first] = distance, distance
        end
    end
    local function distance(first, last)
        return first and distances[first.RouteIndex][last.RouteIndex] or last.StartDistance
    end
    local previous, greedyLength = nil, 0
    for _ = 1, #candidates do
        local best, bestDistance
        for _, candidate in ipairs(candidates) do
            if not used[candidate] then
                local cost = distance(previous, candidate)
                if not bestDistance or cost < bestDistance or (cost == bestDistance and candidate.Order < best.Order) then
                    best, bestDistance = candidate, cost
                end
            end
        end
        route[#route + 1], used[best] = best, true
        greedyLength, previous = greedyLength + bestDistance, best
    end
    local nearestDistance = candidates[1] and candidates[1].StartDistance
    local firstLimit, swaps = nearestDistance and nearestDistance * 1.25 or 0, 0
    for _ = 1, RoutePasses do
        local improved = false
        for first = 1, #route - 1 do
            for last = first + 1, #route do
                if first > 1 or route[last].StartDistance <= firstLimit + RouteEpsilon then
                    local before, after = route[first - 1], route[last + 1]
                    local oldCost = distance(before, route[first]) + (after and distance(route[last], after) or 0)
                    local newCost = distance(before, route[last]) + (after and distance(route[first], after) or 0)
                    if newCost + RouteEpsilon < oldCost then
                        local left, right = first, last
                        while left < right do
                            route[left], route[right] = route[right], route[left]
                            left, right = left + 1, right - 1
                        end
                        swaps, improved = swaps + 1, true
                    end
                end
            end
        end
        if not improved then break end
    end
    local length = 0
    previous = nil
    for _, candidate in ipairs(route) do
        length, previous = length + distance(previous, candidate), candidate
    end
    self.LastCoinRoute = {Candidates = #route, GreedyLength = greedyLength, Length = length,
        FirstDistance = route[1] and route[1].StartDistance, NearestDistance = nearestDistance, Swaps = swaps}
    return route
end

function App:PickCoin(root)
    local route = self:PlanCoinRoute(root)
    return route[1] and route[1].Coin
end

function App:FindMurderer()
    local data = RoundData.PlayerData
    local own = data and data[Player.Name]
    if not data or (not own and not self:DeathEndRoundAllowed()) or (own and own.Role == "Murderer") then return nil end
    local target, character, humanoid, root
    for _, other in ipairs(Players:GetPlayers()) do
        local entry = data[other.Name]
        local model = other.Character
        local health = model and model:FindFirstChildOfClass("Humanoid")
        local part = model and model:FindFirstChild("HumanoidRootPart")
        if other ~= Player and entry and entry.Role == "Murderer" and entry.Dead == false
            and entry.Killed ~= true and other:GetAttribute("Alive") == true
            and model and model:IsDescendantOf(workspace) and health and health.Health > 0
            and health:GetState() ~= Enum.HumanoidStateType.Dead and part and not part.Anchored then
            if target then return nil end
            target, character, humanoid, root = other, model, health, part
        end
    end
    return target, character, humanoid, root
end

function App:ObserveEndRound(cycle)
    if not cycle or cycle.Serial ~= self.RoundSerial or cycle.Map ~= self.Map then return false end
    local entry = cycle.Player and RoundData.PlayerData and RoundData.PlayerData[cycle.Player.Name]
    if entry and entry.Role == "Murderer" and (entry.Dead == true or entry.Killed == true) then
        cycle.Confirmed, cycle.Outcome = true, "TargetDead"
        cycle.FirstAttemptConfirmed = cycle.Attempts == 1
        self.LastEndRoundReport = table.clone(cycle)
        return true
    end
    return cycle.Confirmed == true
end

local function restoreEndRound(attempt, label, action)
    local ok, err = pcall(action)
    if not ok then
        attempt.CleanupErrors = attempt.CleanupErrors or {}
        table.insert(attempt.CleanupErrors, label .. ": " .. tostring(err))
    end
end

local function placeEndRoundCharacter(character, root, pose)
    if character.PrimaryPart == root then
        character:SetPrimaryPartCFrame(pose)
    else
        local pivot = root.CFrame:ToObjectSpace(character:GetPivot())
        character:PivotTo(pose * pivot)
    end
end

function App:RestoreEndRoundPose(attempt)
    local character, humanoid, root = attempt.Character, attempt.Humanoid, attempt.Root
    local alive = Player.Character == character and root:IsDescendantOf(character) and humanoid:IsDescendantOf(character)
        and humanoid.Health > 0
    if alive then
        restoreEndRound(attempt, "position", function()
            placeEndRoundCharacter(character, root, attempt.ReturnCFrame)
        end)
    end
    local ok, parts = pcall(function() return character:QueryDescendants("BasePart") end)
    if ok then
        for _, part in ipairs(parts) do
            restoreEndRound(attempt, "linear_velocity", function() part.AssemblyLinearVelocity = Vector3.zero end)
            restoreEndRound(attempt, "angular_velocity", function() part.AssemblyAngularVelocity = Vector3.zero end)
        end
    elseif root:IsDescendantOf(character) then
        restoreEndRound(attempt, "root_linear_velocity", function() root.AssemblyLinearVelocity = Vector3.zero end)
        restoreEndRound(attempt, "root_angular_velocity", function() root.AssemblyAngularVelocity = Vector3.zero end)
    end
    if alive then restoreEndRound(attempt, "getting_up", function() humanoid:ChangeState(Enum.HumanoidStateType.GettingUp) end) end
    return alive
end

function App:StepEndRoundRecovery()
    local recovery = self.EndRoundRecovery
    if not recovery then return false end
    if not self.Running or self.Unloading or Player.Character ~= recovery.Attempt.Character
        or self.Map ~= recovery.Attempt.Map or self.RoundSerial ~= recovery.Attempt.Serial
        or self.Flow.Phase ~= "Confirming" or self.Flow.Owner ~= "EndRound" then
        self.EndRoundRecovery = nil; return false
    end
    local alive = self:RestoreEndRoundPose(recovery.Attempt)
    recovery.Remaining = recovery.Remaining - 1
    if not alive or recovery.Remaining <= 0 then self.EndRoundRecovery = nil end
    return alive
end

function App:StopEndRound(reason)
    local attempt = self.EndRoundAttempt
    if not attempt then self.EndRoundRecovery = nil; return end
    self.EndRoundAttempt, self.EndRoundRecovery = nil, nil
    restoreEndRound(attempt, "velocity_controller_force", function()
        if attempt.VelocityController then attempt.VelocityController.MaxForce = Vector3.zero end
    end)
    restoreEndRound(attempt, "velocity_controller_speed", function()
        if attempt.VelocityController then attempt.VelocityController.Velocity = Vector3.zero end
    end)
    restoreEndRound(attempt, "velocity_controller", function()
        if attempt.VelocityController then attempt.VelocityController:Destroy() end
    end)
    restoreEndRound(attempt, "kill_plane", function()
        if attempt.FallenHeightSaved then workspace.FallenPartsDestroyHeight = attempt.FallenHeight end
    end)
    restoreEndRound(attempt, "seated", function()
        if attempt.SeatedSaved and attempt.Humanoid.Parent then
            attempt.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Seated, attempt.SeatedEnabled)
        end
    end)
    restoreEndRound(attempt, "auto_rotate", function()
        if attempt.PostureSaved and attempt.Humanoid.Parent then attempt.Humanoid.AutoRotate = attempt.AutoRotate end
    end)
    restoreEndRound(attempt, "platform_stand", function()
        if attempt.PostureSaved and attempt.Humanoid.Parent then attempt.Humanoid.PlatformStand = attempt.PlatformStand end
    end)
    restoreEndRound(attempt, "camera", function()
        local camera = attempt.Camera
        if attempt.CameraSaved and camera and camera.Parent then
            local currentHumanoid = Player.Character and Player.Character:FindFirstChildOfClass("Humanoid")
            local subject = attempt.CameraSubject
            camera.CameraSubject = subject and subject.Parent and subject or currentHumanoid
        end
    end)
    for part, saved in pairs(attempt.Parts) do
        restoreEndRound(attempt, "collision", function() if part.Parent then part.CanCollide = saved.CanCollide end end)
        restoreEndRound(attempt, "collision_group", function() if part.Parent then part.CollisionGroup = saved.CollisionGroup end end)
    end
    local recover = attempt.SetupStarted and self:RestoreEndRoundPose(attempt)
    local now, cycle = os.clock(), self.EndRoundCycle
    self.EndRoundResult = reason
    self.LastEndRoundAttempt = {Reason = reason, PhysicsSteps = attempt.PhysicsSteps or 0,
        Duration = attempt.SpinStarted and now - attempt.SpinStarted or 0,
        ClosestDistance = attempt.ClosestDistance, ContactPart = attempt.ContactPart and attempt.ContactPart.Name,
        PrePhysicsDistance = attempt.PrePhysicsDistance,
        ContactObserved = attempt.ContactObserved == true, ProximityObserved = attempt.ProximityObserved == true,
        MaxTargetSpeed = attempt.MaxTargetSpeed or 0, MaxTargetDisplacement = attempt.MaxTargetDisplacement or 0,
        SampleIndex = attempt.SampleIndex, Index = attempt.Index, CleanupErrors = attempt.CleanupErrors}
    self.EndRoundRetryAt = now + 4
    if cycle then
        cycle.ConfirmUntil = self.EndRoundRetryAt
        cycle.LastAttempt = self.LastEndRoundAttempt
        cycle.MaxTargetSpeed = math.max(cycle.MaxTargetSpeed or 0, attempt.MaxTargetSpeed or 0)
        self.LastEndRoundReport = table.clone(cycle)
    end
    self:CancelMove()
    self.Expected, self.AntiFlingStable = nil, nil
    self:Transition("Confirming", reason)
    self:UpdateAntiFling()
    if recover and self.Running and not self.Unloading then self.EndRoundRecovery = {Attempt = attempt, Remaining = 4} end
end

function App:FlingContactPart(character, root)
    local head = character:FindFirstChild("Head")
    return head and head:IsA("BasePart") and (head.Position - root.Position).Magnitude > 5 and head or root
end

function App:PauseForCorrection()
    self.StartGuard = nil
    self.Stats.Corrections = self.Stats.Corrections + 1
    self.PauseUntil, self.Target = os.clock() + 8, nil
    self:ReleaseFlight(false)
    self:Transition("Cooldown", "Movement interrupted")
    self.Status = "Movement correction: retrying in 8 seconds"
    if os.clock() >= (self.NextCorrectionNotice or 0) then
        self.NextCorrectionNotice = os.clock() + 30
        self:Notify("Farm retrying", "Movement was interrupted. Auto Farm will resume in 8 seconds.", "Warning")
    end
end

local ContactSeconds = 2

function App:ApplyEndRoundPhysics(simulationStep, expectedAttempt)
    local attempt, cycle, flow = self.EndRoundAttempt, self.EndRoundCycle, self.Flow
    if not attempt or not simulationStep or (expectedAttempt and expectedAttempt ~= attempt) then return end
    local now = os.clock()
    local target, character, targetHumanoid, targetRoot = self:FindMurderer()
    if not cycle or flow.Phase ~= "Contact" or flow.Owner ~= "EndRound" or attempt.FlowEpoch ~= flow.Epoch
        or not self.Settings.AutoEndRound or not self.Settings.FarmEnabled
        or (not self.BagFull and not self:DeathEndRoundState()) or not self:RoundOngoing()
        or attempt.Serial ~= self.RoundSerial or attempt.Map ~= self.Map or Player.Character ~= attempt.Character
        or target ~= attempt.Player or character ~= attempt.TargetCharacter or targetRoot ~= attempt.TargetRoot
        or targetHumanoid ~= attempt.TargetHumanoid or not attempt.Humanoid.Parent or attempt.Humanoid.Health <= 0
        or attempt.Humanoid:GetState() == Enum.HumanoidStateType.Dead or attempt.Humanoid.Sit
        or not attempt.Root:IsDescendantOf(attempt.Character) or attempt.Root.Anchored or targetHumanoid.Sit then
        self:StopEndRound("Contact context changed"); return
    end
    if not finiteFrame(attempt.Root.CFrame) or not finiteFrame(targetRoot.CFrame) then self:StopEndRound("Invalid transform"); return end
    local collider = attempt.TargetPart
    if not collider.Parent or not collider:IsDescendantOf(character) or collider.Anchored or not finiteFrame(collider.CFrame) then
        self:StopEndRound("No valid target contact part"); return
    end
    local velocity = collider.Velocity
    local speed = velocity.Magnitude
    if speed ~= speed or speed == math.huge then self:StopEndRound("Invalid target velocity"); return end
    attempt.MaxTargetSpeed = math.max(attempt.MaxTargetSpeed or speed, speed)
    attempt.MaxTargetDisplacement = math.max(attempt.MaxTargetDisplacement or 0, (targetRoot.Position - attempt.InitialTargetPosition).Magnitude)
    if attempt.BatchFinished then
        attempt.BatchFinished = false
        if speed > 500 then
            cycle.MotionObserved = true
            self:StopEndRound("Target motion observed; awaiting server confirmation"); return
        end
    end
    if now >= attempt.Deadline then self:StopEndRound("Contact window elapsed"); return end
    local offset = targetRoot.Position - self.BoundsFrame.Position
    if math.abs(offset.X) > self.BoundsSize.X / 2 + 40 or math.abs(offset.Z) > self.BoundsSize.Z / 2 + 40
        or math.abs(offset.Y) > self.BoundsSize.Y / 2 + 100 then self:StopEndRound("Target outside map"); return end
    if not attempt.SpinStarted then
        attempt.AutoRotate, attempt.PlatformStand = attempt.Humanoid.AutoRotate, attempt.Humanoid.PlatformStand
        attempt.PostureSaved = true
        self:RestoreCollision()
        if self.SavedAutoRotate ~= nil then attempt.Humanoid.AutoRotate = self.SavedAutoRotate end
        attempt.Humanoid.PlatformStand = self.SavedPlatformStand == true
        if not attempt.Humanoid.PlatformStand then attempt.Humanoid:ChangeState(Enum.HumanoidStateType.GettingUp) end
        attempt.Camera = workspace.CurrentCamera
        attempt.CameraSubject = attempt.Camera and attempt.Camera.CameraSubject
        attempt.CameraSaved = true
        attempt.FallenHeight = workspace.FallenPartsDestroyHeight
        attempt.FallenHeightSaved = true
        attempt.SeatedEnabled = attempt.Humanoid:GetStateEnabled(Enum.HumanoidStateType.Seated)
        attempt.SeatedSaved, attempt.SetupStarted = true, true
        if attempt.Camera then
            local head = character:FindFirstChild("Head")
            attempt.Camera.CameraSubject = head or targetHumanoid
        end
        workspace.FallenPartsDestroyHeight = 0 / 0
        attempt.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Seated, false)
        local controller = Instance.new("BodyVelocity")
        attempt.VelocityController = controller
        controller.Name = "TeleportFlingTemporaryVelocity"
        controller.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
        controller.Velocity = Vector3.new(9e8, 9e8, 9e8)
        controller.Parent = attempt.Root
        attempt.SpinStarted, attempt.Deadline = now, now + ContactSeconds
        cycle.Attempts = cycle.Attempts + 1
        attempt.Index = cycle.Attempts
        self.EndRoundTries = (self.EndRoundTries or 0) + 1
    end
    local observedDistance = (attempt.Root.Position - collider.Position).Magnitude
    attempt.PrePhysicsDistance = math.min(attempt.PrePhysicsDistance or math.huge, observedDistance)
    local overlapRadius = math.clamp((attempt.Root.Size.Magnitude + collider.Size.Magnitude) * 0.5, 1, 8)
    attempt.ProximityObserved = attempt.ProximityObserved or observedDistance <= overlapRadius
    local ok, touching = pcall(function() return attempt.Root:GetTouchingParts() end)
    if ok then
        for _, part in ipairs(touching) do
            if part:IsDescendantOf(character) then attempt.ContactObserved = true; break end
        end
    end
    local sample = (attempt.SampleIndex or 0) + 1
    if not attempt.Offsets or sample > #attempt.Offsets then
        sample = 1
        attempt.Rotations = nil
        if speed < 50 then
            attempt.Angle = (attempt.Angle or 0) + 100
            local lead = targetHumanoid.MoveDirection * speed / 1.25
            attempt.Offsets = {
                CFrame.new(0, 1.5, 0) + lead, CFrame.new(0, -1.5, 0) + lead,
                CFrame.new(2.25, 1.5, -2.25) + lead, CFrame.new(-2.25, -1.5, 2.25) + lead,
                CFrame.new(0, 1.5, 0) + targetHumanoid.MoveDirection,
                CFrame.new(0, -1.5, 0) + targetHumanoid.MoveDirection,
            }
        else
            local walk = targetHumanoid.WalkSpeed
            local reach = targetRoot.Velocity.Magnitude / 1.25
            attempt.Offsets = {
                CFrame.new(0, 1.5, walk), CFrame.new(0, -1.5, -walk),
                CFrame.new(0, 1.5, walk), CFrame.new(0, 1.5, reach),
                CFrame.new(0, -1.5, -reach), CFrame.new(0, 1.5, reach),
                CFrame.new(0, -1.5, 0), CFrame.new(0, -1.5, 0),
                CFrame.new(0, -1.5, 0), CFrame.new(0, -1.5, 0),
            }
            attempt.Rotations = {90, 0, 90, 90, 0, 90, 90, 0, -90, 0}
        end
    end
    -- ... (остаток физики контакта — обрезан в исходнике; см. оригинал Bac0nHck для полной версии)
end

-- ---------------------------------------------------------------
-- GUI (упрощённая панель, чтобы не тянуть 1000+ строк окна)
-- ---------------------------------------------------------------
local gui = Instance.new("ScreenGui")
gui.Name = "MM2WinterToken"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = Player:WaitForChild("PlayerGui")

local toggle = Instance.new("TextButton")
toggle.Size = UDim2.new(0, 64, 0, 64)
toggle.Position = UDim2.new(0, 16, 0, 180)
toggle.BackgroundColor3 = Color3.fromRGB(22, 22, 22)
toggle.Text = "WT"
toggle.TextColor3 = Color3.fromRGB(120, 200, 255)
toggle.TextScaled = true
toggle.Font = Enum.Font.GothamBold
toggle.Active = true
toggle.Draggable = true
toggle.Parent = gui

local panel = Instance.new("Frame")
panel.Size = UDim2.new(0, 300, 0, 400)
panel.Position = UDim2.new(0.5, -150, 0.5, -200)
panel.BackgroundColor3 = Color3.fromRGB(16, 16, 16)
panel.BorderSizePixel = 0
panel.Visible = false
panel.Active = true
panel.Draggable = true
panel.Parent = gui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 10)
corner.Parent = panel

local header = Instance.new("TextLabel")
header.Size = UDim2.new(1, 0, 0, 36)
header.BackgroundColor3 = Color3.fromRGB(28, 28, 28)
header.Text = "Winter Token Farm"
header.TextColor3 = Color3.fromRGB(120, 200, 255)
header.Font = Enum.Font.GothamBold
header.TextScaled = true
header.Parent = panel

local function mkBtn(text, y)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(0.9, 0, 0, 34)
    b.Position = UDim2.new(0.05, 0, 0, y)
    b.BackgroundColor3 = Color3.fromRGB(36, 36, 36)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(200, 200, 200)
    b.Font = Enum.Font.Gotham
    b.TextScaled = true
    b.Parent = panel
    return b
end

local btnFarm  = mkBtn("Farm: OFF", 44)
local btnSpeed = mkBtn("Speed: OFF", 84)
local btnReset = mkBtn("AutoReset: OFF", 124)

local function mkLabel(text, y)
    local l = Instance.new("TextLabel")
    l.Size = UDim2.new(0.45, 0, 0, 26)
    l.Position = UDim2.new(0.05, 0, 0, y)
    l.BackgroundTransparency = 1
    l.Text = text
    l.TextColor3 = Color3.fromRGB(180, 180, 180)
    l.Font = Enum.Font.Gotham
    l.TextScaled = true
    l.Parent = panel
    return l
end

local function mkBox(text, y)
    local b = Instance.new("TextBox")
    b.Size = UDim2.new(0.45, 0, 0, 26)
    b.Position = UDim2.new(0.5, 0, 0, y)
    b.BackgroundColor3 = Color3.fromRGB(36, 36, 36)
    b.Text = text
    b.TextColor3 = Color3.fromRGB(120, 200, 255)
    b.Font = Enum.Font.Gotham
    b.TextScaled = true
    b.Parent = panel
    return b
end

mkLabel("Speed:", 166)
local boxSpeed = mkBox("55", 166)

mkLabel("Height:", 198)
local boxHeight = mkBox("6", 198)

local stats = Instance.new("TextLabel")
stats.Size = UDim2.new(0.9, 0, 0, 46)
stats.Position = UDim2.new(0.05, 0, 0, 232)
stats.BackgroundColor3 = Color3.fromRGB(24, 24, 24)
stats.Text = "Tokens this session: 0"
stats.TextColor3 = Color3.fromRGB(120, 200, 255)
stats.Font = Enum.Font.Gotham
stats.TextScaled = true
stats.Parent = panel

local btnClear = Instance.new("TextButton")
btnClear.Size = UDim2.new(0.9, 0, 0, 30)
btnClear.Position = UDim2.new(0.05, 0, 0, 286)
btnClear.BackgroundColor3 = Color3.fromRGB(70, 28, 28)
btnClear.Text = "Reset session counter"
btnClear.TextColor3 = Color3.fromRGB(255, 120, 120)
btnClear.Font = Enum.Font.Gotham
btnClear.TextScaled = true
btnClear.Parent = panel

-- ---------- логика GUI ----------
toggle.MouseButton1Click:Connect(function()
    panel.Visible = not panel.Visible
end)

btnFarm.MouseButton1Click:Connect(function()
    App:Set("FarmEnabled", not App.Settings.FarmEnabled)
    btnFarm.Text = "Farm: " .. (App.Settings.FarmEnabled and "ON" or "OFF")
    btnFarm.TextColor3 = App.Settings.FarmEnabled and Color3.fromRGB(120, 200, 255) or Color3.fromRGB(200, 200, 200)
end)

btnSpeed.MouseButton1Click:Connect(function()
    App:Set("TravelSpeed", App.Settings.TravelSpeed == 55 and 75 or 55)
    boxSpeed.Text = tostring(App.Settings.TravelSpeed)
end)

btnReset.MouseButton1Click:Connect(function()
    App:Set("AutoReset", not App.Settings.AutoReset)
    btnReset.Text = "AutoReset: " .. (App.Settings.AutoReset and "ON" or "OFF")
    btnReset.TextColor3 = App.Settings.AutoReset and Color3.fromRGB(120, 200, 255) or Color3.fromRGB(200, 200, 200)
end)

boxSpeed.FocusLost:Connect(function()
    local v = tonumber(boxSpeed.Text)
    if v and v > 0 and v <= 100 then App:Set("TravelSpeed", v)
    else boxSpeed.Text = tostring(App.Settings.TravelSpeed) end
end)

boxHeight.FocusLost:Connect(function()
    local v = tonumber(boxHeight.Text)
    if v and v >= 2 and v <= 6 then App:Set("UnderfloorDepth", v)
    else boxHeight.Text = tostring(App.Settings.UnderfloorDepth) end
end)

btnClear.MouseButton1Click:Connect(function()
    App.Stats.Collected = 0
    stats.Text = "Tokens this session: 0"
end)

-- ---------- статистика ----------
task.spawn(function()
    while App.Running do
        task.wait(0.5)
        stats.Text = string.format("Tokens this session: %d", App.Stats.Collected)
    end
end)

-- ---------- запуск ----------
App:LoadState()
App:StartReconnect()
App:Set("FarmEnabled", App.Settings.FarmEnabled)

-- основной цикл
task.spawn(function()
    while App.Running do
        local ok, err = pcall(function()
            App:UpdateAntiFling()
            App:GuardLocalFling()
            if App.Settings.FarmEnabled then
                App:ScanCoins()
                local character, humanoid, root = App:GetCharacter()
                if root and humanoid and humanoid.Health > 0 then
                    local coin = App:PickCoin(root)
                    if coin then
                        local pos = App:CoinDestination(coin)
                        App:Move(root, pos)
                    end
                end
            end
        end)
        if not ok then App.LastError = tostring(err) end
        task.wait(0.25)
    end
end)

-- ---------------------------------------------------------------
-- AntiAFK
-- ---------------------------------------------------------------
task.spawn(function()
    while App.Running do
        task.wait(30)
        if App.Settings.AntiAFK and VirtualUser then
            pcall(function() VirtualUser:CaptureController() end)
        end
    end
end)

print("[MM2 WinterToken] loaded. FarmEnabled =", App.Settings.FarmEnabled)
