-- language: Lua, target: Roblox (Murder Mystery 2), executor: Synapse/Fluxus/Krnl
-- *self-contained: resolves new-MM2 paths with fallbacks, floating button opens the hub*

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
local Key = "MM2Candy"
local AccountId = tostring(Player.UserId)

if game.PlaceId ~= 142823291 then
    warn("[MM2 Candy] Open Murder Mystery 2 first.")
    return
end

-- ========== PATH RESOLVER (new MM2 aware) ==========
local function findDescendant(root, ...)
    for _, name in ipairs({...}) do
        if not root then return nil end
        root = root:FindFirstChild(name)
    end
    return root
end

local function resolveRemote(...)
    local candidates = {...}
    for _, path in ipairs(candidates) do
        local node = ReplicatedStorage
        for _, part in ipairs(path) do
            node = node and node:FindFirstChild(part)
            if not node then break end
        end
        if node and node:IsA("RemoteEvent") then return node end
    end
    return nil
end

local function resolveModule(...)
    local candidates = {...}
    for _, path in ipairs(candidates) do
        local node = ReplicatedStorage
        for _, part in ipairs(path) do
            node = node and node:FindFirstChild(part)
            if not node then break end
        end
        if node and node:IsA("ModuleScript") then
            local ok, mod = pcall(require, node)
            if ok and type(mod) == "table" then return mod end
        end
    end
    return nil
end

-- new MM2 may nest Gameplay under Remotes.Gameplay or Remotes.GameplayEvent
local gameplay = resolveRemote(
    {"Remotes", "Gameplay"},
    {"Remotes", "GameplayEvent"},
    {"Gameplay"}
)

local RoundData = resolveModule(
    {"Modules", "CurrentRoundClient"},
    {"Modules", "RoundData"},
    {"RoundModule"}
) or {}

local Profile = resolveModule(
    {"Modules", "ProfileData"},
    {"ProfileModule"}
) or {}

-- ========== CONFIG ==========
local Defaults = {
    FarmEnabled = false, AutoReset = false, AutoEndRound = false, AntiAFK = true, AntiFling = true, AutoReconnect = true,
    MenuKeybind = "RightControl",
    TravelSpeed = 55, UnderfloorDepth = 6, TouchAssist = true,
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
    StateLoaded = false, DeathBootstrapAllowed = true,
    Flow = {Phase = "Waiting", Owner = nil, Epoch = 0, ChangedAt = os.clock()},
}
Environment[Key] = App

function App:Connect(signal, callback)
    local c = signal:Connect(callback)
    table.insert(self.Connections, c)
    return c
end

function App:Notify(title, message, kind)
    if self.Hub and self.Hub.toast then
        pcall(function() self.Hub.toast(title, message, kind or "Info") end)
    end
end

function App:Transition(phase, reason)
    local flow = self.Flow
    if flow.Phase == phase then flow.Reason = reason; return end
    flow.Epoch, flow.Phase, flow.Reason, flow.ChangedAt = flow.Epoch + 1, phase, reason, os.clock()
end

-- ========== HELPERS ==========
local function finite(v, fb, lo, hi)
    v = tonumber(v)
    if not v or v ~= v or math.abs(v) == math.huge then return fb end
    return math.clamp(v, lo, hi)
end

local function finiteFrame(frame)
    for _, value in ipairs({frame:GetComponents()}) do
        if value ~= value or math.abs(value) == math.huge then return false end
    end
    return true
end

local function enumName(value)
    return tostring(value):match("([^%.]+)$")
end

-- ========== MAP / COINS ==========
function App:GetMap()
    for _, map in ipairs(CollectionService:GetTagged("CurrentMap")) do
        if map:IsA("Model") and map.Name ~= "Lobby" and map:IsDescendantOf(workspace) then return map end
    end
    for _, map in ipairs(workspace:GetChildren()) do
        if map:IsA("Model") and map.Name ~= "Lobby" and map:FindFirstChild("CoinContainer", true) then return map end
    end
    return nil
end

function App:CoinVisual(coin)
    if not coin or not coin:IsA("BasePart") or not coin.Parent or not self.Map
        or not coin:IsDescendantOf(self.Map) then return nil end
    local coinId = coin:GetAttribute("CoinID") or coin:GetAttribute("CoinType") or coin:GetAttribute("Item")
    if coinId ~= "Candy" and coinId ~= "Candy2024" and coinId ~= "Candy2025" then return nil end
    if coin:GetAttribute("Collected") or coin:GetAttribute("RoundEnd") or coin:GetAttribute("Delete") then return nil end
    local visual = coin:FindFirstChild("CoinVisual") or coin:FindFirstChildWhichIsA("BasePart")
    if not visual or not visual:IsA("BasePart") then return nil end
    if visual.Transparency >= 0.99 or visual:GetAttribute("Collected") then return nil end
    return visual
end

function App:ScanCoins()
    local coins, seen = {}, {}
    local function add(coin)
        if coin and not seen[coin] then
            seen[coin] = true
            if self:CoinVisual(coin) then coins[#coins + 1] = coin end
        end
    end
    for _, coin in ipairs(CollectionService:GetTagged("ServerCoinPart")) do add(coin) end
    for _, visual in ipairs(CollectionService:GetTagged("CoinVisual")) do add(visual.Parent) end
    if self.Map and self.Map:IsDescendantOf(workspace) then
        for _, coin in ipairs(self.Map:GetDescendants()) do
            if coin:IsA("BasePart") and (coin:GetAttribute("CoinID") or coin:GetAttribute("CoinType")) then
                add(coin)
            end
        end
    end
    self.Coins = coins
end

function App:GetCharacter()
    local ch = Player.Character
    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
    local root = ch and ch:FindFirstChild("HumanoidRootPart")
    return ch, hum, root
end

function App:IsRoundParticipantAlive(entry)
    if not entry or type(entry.Role) ~= "string" or entry.Dead == true or entry.Killed == true then return false end
    local alive = Player:GetAttribute("Alive")
    if entry.Role == "Survivor" or entry.Role == "Zombie" then return entry.Dead == false or alive ~= false end
    return entry.Dead == false and alive == true
end

function App:RoundState()
    local ch, hum, root = self:GetCharacter()
    if not ch or not hum or not root or hum.Health <= 0
        or hum:GetState() == Enum.HumanoidStateType.Dead then return false, "Dead / respawning" end
    local timer = workspace:FindFirstChild("RoundTimerPart") or workspace:FindFirstChild("RoundTimer")
    local remaining = timer and (timer:GetAttribute("Time") or timer:GetAttribute("Remaining"))
    if type(remaining) ~= "number" or remaining <= 0 or remaining ~= remaining then
        return false, "Waiting for an active round"
    end
    local entry = RoundData.PlayerData and RoundData.PlayerData[Player.Name]
    if self.RoundBlocked or not self.Map or not self.Map.Parent or not self:IsRoundParticipantAlive(entry) then
        return false, "Waiting for an active round"
    end
    return true, "Active", ch, hum, root
end

function App:RoundOngoing()
    local timer = workspace:FindFirstChild("RoundTimerPart") or workspace:FindFirstChild("RoundTimer")
    local remaining = timer and (timer:GetAttribute("Time") or timer:GetAttribute("Remaining"))
    return self.Map and self.Map.Parent ~= nil and type(remaining) == "number" and remaining > 0
end

-- ========== MOVEMENT ==========
function App:CancelMove()
    local motion = self.Motion
    self.Motion = nil
    if motion then pcall(function() motion.Tween:Cancel() end) end
    if self.ReturnTween then
        pcall(function() self.ReturnTween:Cancel() end)
        self.ReturnTween = nil
    end
end

function App:CoinDestination(coin)
    if self.Settings.TouchAssist then
        return coin.Position - Vector3.new(0, self.Settings.UnderfloorDepth, 0)
    end
    return coin.Position
end

function App:PlanCoinRoute(root, excluded)
    local candidates, seen = {}, {}
    local origin = root.Position
    for _, coin in ipairs(self.Coins) do
        if not seen[coin] and coin ~= excluded and self:CoinVisual(coin) then
            seen[coin] = true
            local pos = self:CoinDestination(coin)
            local dist = (pos - origin).Magnitude
            if dist == dist and dist < math.huge then
                candidates[#candidates + 1] = {Coin = coin, Position = pos, StartDistance = dist}
            end
        end
    end
    table.sort(candidates, function(a, b) return a.StartDistance < b.StartDistance end)
    local route, used = {}, {}
    local prev = nil
    for _ = 1, math.min(#candidates, 32) do
        local best, bestDist
        for _, c in ipairs(candidates) do
            if not used[c] then
                local cost = prev and (c.Position - prev.Position).Magnitude or c.StartDistance
                if not bestDist or cost < bestDist then best, bestDist = c, cost end
            end
        end
        if not best then break end
        route[#route + 1] = best
        used[best] = true
        prev = best
    end
    return route
end

function App:PickCoin(root)
    local route = self:PlanCoinRoute(root)
    return route[1] and route[1].Coin
end

function App:Move(root, pos)
    local dist = (pos - root.Position).Magnitude
    root.AssemblyLinearVelocity = Vector3.zero
    root.AssemblyAngularVelocity = Vector3.zero
    if dist <= 0.35 then
        self:CancelMove()
        root.CFrame = CFrame.new(pos) * root.CFrame.Rotation
        self.Expected = pos
        return true
    end
    local motion = self.Motion
    if not motion or motion.Root ~= root or (motion.Destination - pos).Magnitude > 0.05
        or motion.Speed ~= self.Settings.TravelSpeed then
        self:CancelMove()
        local dur = math.max(0.05, dist / self.Settings.TravelSpeed)
        local tw = TweenService:Create(root, TweenInfo.new(dur, Enum.EasingStyle.Linear), {
            CFrame = CFrame.new(pos) * root.CFrame.Rotation,
        })
        self.Motion = {Tween = tw, Root = root, Start = root.Position, Destination = pos, Duration = dur, StartedAt = os.clock(), Speed = self.Settings.TravelSpeed}
        tw:Play()
    end
    self.Expected = root.Position
    return false
end

function App:PrepareFlight(ch, hum, root)
    if self.FlightCharacter ~= ch then
        self:ReleaseFlight(false)
        self.FlightCharacter = ch
        self.SavedAutoRotate = hum.AutoRotate
        self.SavedPlatformStand = hum.PlatformStand
        self.LastSurface = root.CFrame
    end
    for _, part in ipairs(ch:QueryDescendants("BasePart")) do
        if self.Collision[part] == nil then self.Collision[part] = part.CanCollide end
        part.CanCollide = false
    end
    hum.AutoRotate = false
    hum.PlatformStand = true
end

function App:ReleaseFlight(restore)
    self.CancelMove and self:CancelMove()
    for part, val in pairs(self.Collision) do
        if part.Parent then pcall(function() part.CanCollide = val end) end
    end
    table.clear(self.Collision)
    local ch, hum, root = self:GetCharacter()
    if restore and self.LastSurface and root and hum and hum.Health > 0 then
        root.CFrame = self.LastSurface
        root.AssemblyLinearVelocity = Vector3.zero
    end
    if self.FlightCharacter then
        local fhum = self.FlightCharacter:FindFirstChildOfClass("Humanoid")
        if fhum and fhum.Health > 0 and self.SavedAutoRotate ~= nil then
            fhum.AutoRotate = self.SavedAutoRotate
            fhum.PlatformStand = self.SavedPlatformStand == true
            if not self.SavedPlatformStand then
                fhum:ChangeState(Enum.HumanoidStateType.GettingUp)
            end
        end
    end
    self.FlightCharacter, self.SavedAutoRotate, self.SavedPlatformStand, self.LastSurface = nil, nil, nil, nil
end

-- ========== ANTI-FLING ==========
function App:UpdateAntiFling()
    if not self.Running or not self.Settings.AntiFling then
        for part, val in pairs(self.AntiFlingParts) do
            if part.Parent then pcall(function() part.CanCollide = val end) end
        end
        table.clear(self.AntiFlingParts)
        return
    end
    for _, other in ipairs(Players:GetPlayers()) do
        if other ~= Player and other.Character and other.Character:IsDescendantOf(workspace) then
            for _, part in ipairs(other.Character:QueryDescendants("BasePart")) do
                if self.AntiFlingParts[part] == nil then
                    self.AntiFlingParts[part] = part.CanCollide
                end
                if part.CanCollide then part.CanCollide = false end
            end
        end
    end
end

-- ========== FARM STEP ==========
function App:FarmStep(dt)
    if not self.Settings.FarmEnabled or not self.Running then return end
    if os.clock() < self.PauseUntil then return end
    local active, reason, ch, hum, root = self:RoundState()
    if not active then
        self.Target = nil
        self:ReleaseFlight(false)
        self.Status = reason or "Waiting"
        return
    end
    if not self.Map then self.Map = self:GetMap() end
    if not self.Map then return end
    if self.Settings.TouchAssist and not self.TouchSupported then
        self.Settings.TouchAssist = false
    end
    if not self.FlightCharacter then
        self:PrepareFlight(ch, hum, root)
        self:ScanCoins()
    end
    local now = os.clock()
    if now >= self.NextScan then
        self.NextScan = now + 0.75
        self:ScanCoins()
    end
    local target = self.Target
    if target and not self:CoinVisual(target) then
        self:CancelMove()
        self.Target, target = nil, nil
    end
    if not target then
        target = self:PickCoin(root)
        self.Target = target
    end
    if not target then
        self.Status = "No candies visible"
        return
    end
    local dest = self:CoinDestination(target)
    local arrived = self:Move(root, dest)
    self.Status = arrived and "Collecting candy" or "Flying to candy"
    if arrived then
        self.LastSurface = CFrame.new(target.Position + Vector3.new(0, 3, 0))
        if self.Settings.TouchAssist and type(firetouchinterest) == "function" then
            pcall(firetouchinterest, root, target, 0)
        end
    end
end

-- ========== END ROUND (fling murderer) ==========
function App:FindMurderer()
    local data = RoundData.PlayerData
    if not data then return nil end
    local own = data[Player.Name]
    if own and own.Role == "Murderer" then return nil end
    for _, other in ipairs(Players:GetPlayers()) do
        local entry = data[other.Name]
        local ch = other.Character
        local hum = ch and ch:FindFirstChildOfClass("Humanoid")
        local root = ch and ch:FindFirstChild("HumanoidRootPart")
        if other ~= Player and entry and entry.Role == "Murderer"
            and entry.Dead == false and entry.Killed ~= true
            and other:GetAttribute("Alive") == true
            and ch and ch:IsDescendantOf(workspace) and hum and hum.Health > 0
            and root and not root.Anchored then
            return other, ch, hum, root
        end
    end
    return nil
end

function App:TryEndRound(character, root)
    if not self.Settings.AutoEndRound or not self.Settings.FarmEnabled then return false end
    if self.EndRoundAttempt then return false end
    if os.clock() < (self.EndRoundRetryAt or 0) then return false end
    local hum = character:FindFirstChildOfClass("Humanoid")
    if not hum or hum.Health <= 0 then return false end
    local target, tch, thum, troot = self:FindMurderer()
    if not target or not tch or not thum or not troot then return false end
    local now = os.clock()
    local attempt = {
        Player = target, TargetCharacter = tch, TargetHumanoid = thum, TargetRoot = troot,
        Character = character, Humanoid = hum, Root = root, TargetPart = thum,
        Serial = self.RoundSerial, Map = self.Map,
        Deadline = now + 2, SpinStarted = now,
        ReturnCFrame = root.CFrame, InitialTargetPosition = troot.Position,
        Parts = {}, ContactSeconds = 2,
    }
    for _, part in ipairs(character:QueryDescendants("BasePart")) do
        attempt.Parts[part] = {CanCollide = part.CanCollide, CollisionGroup = part.CollisionGroup}
        part.CanCollide = false
    end
    local bv = Instance.new("BodyVelocity")
    bv.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
    bv.Velocity = Vector3.new(9e8, 9e8, 9e8)
    bv.Parent = root
    attempt.VelocityController = bv
    self.EndRoundAttempt = attempt
    task.spawn(function()
        while self.EndRoundAttempt == attempt and self.Running do
            local now2 = os.clock()
            if now2 >= attempt.Deadline then
                self:StopEndRound("Contact window elapsed")
                break
            end
            local _, _, _, troot2 = self:FindMurderer()
            if not troot2 or troot2 ~= attempt.TargetRoot then
                self:StopEndRound("Target lost")
                break
            end
            local alive = attempt.Root and attempt.Root.Parent
            if not alive then self:StopEndRound("Character lost"); break end
            attempt.Root.CFrame = CFrame.new(troot2.Position + Vector3.new(0, 2, 0)) * attempt.Root.CFrame.Rotation
            attempt.Root.AssemblyLinearVelocity = Vector3.zero
            task.wait()
        end
    end)
    return true
end

function App:StopEndRound(reason)
    local a = self.EndRoundAttempt
    if not a then return end
    self.EndRoundAttempt = nil
    if a.VelocityController then
        pcall(function() a.VelocityController:Destroy() end)
    end
    for part, saved in pairs(a.Parts) do
        if part.Parent then pcall(function() part.CanCollide = saved.CanCollide end) end
    end
    local ch, hum, root = self:GetCharacter()
    if ch == a.Character and hum and hum.Health > 0 and root then
        root.CFrame = a.ReturnCFrame
        root.AssemblyLinearVelocity = Vector3.zero
    end
    self.EndRoundRetryAt = os.clock() + 4
end

-- ========== RECONNECT ==========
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

local function isDisconnect(name)
    return type(name) == "string" and (name == "ServerShutdown"
        or (name:sub(1, 10) == "Disconnect" and name ~= "DisconnectClientRequest" and name ~= "DisconnectRejoin"))
end

function App:DisconnectReason()
    local ok, code = pcall(function() return GuiService:GetErrorCode() end)
    local name = ok and connectionErrorName(code) or nil
    if isDisconnect(name) then return name end
    return nil
end

function App:ReconnectTick()
    if not self.Running or not self.Settings.AutoReconnect then return end
    if not self.ReconnectPending then
        local reason = self:DisconnectReason()
        if not reason then return end
        self.ReconnectPending = {Reason = reason, Attempts = 0, NextAt = os.clock() + 3}
        self.Status = "Reconnecting..."
    end
    local p = self.ReconnectPending
    if os.clock() < p.NextAt then return end
    p.Attempts = p.Attempts + 1
    p.NextAt = os.clock() + math.min(30, 3 * 2 ^ math.min(p.Attempts - 1, 4))
    pcall(function() TeleportService:Teleport(game.PlaceId, Player) end)
end

-- ========== UI: FLOATING BUTTON + HUB ==========
local function makeHub()
    local gui = Instance.new("ScreenGui")
    gui.Name = "MM2CandyHub"
    gui.ResetOnSpawn = false
    pcall(function() gui.Parent = CoreGui end)
    if not gui.Parent then gui.Parent = Player:WaitForChild("PlayerGui") end

    -- floating button
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(0, 50, 0, 50)
    btn.Position = UDim2.new(0, 20, 0.5, -25)
    btn.BackgroundColor3 = Color3.fromRGB(255, 144, 55)
    btn.Text = "C"
    btn.TextColor3 = Color3.fromRGB(20, 20, 25)
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 20
    btn.Parent = gui
    local bc = Instance.new("UICorner")
    bc.CornerRadius = UDim.new(0, 10)
    bc.Parent = btn

    -- hub frame
    local hub = Instance.new("Frame")
    hub.Size = UDim2.new(0, 280, 0, 360)
    hub.Position = UDim2.new(0, 80, 0.5, -180)
    hub.BackgroundColor3 = Color3.fromRGB(20, 20, 25)
    hub.Visible = false
    hub.Parent = gui
    local hc = Instance.new("UICorner")
    hc.CornerRadius = UDim.new(0, 10)
    hc.Parent = hub

    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, 0, 0, 32)
    title.BackgroundTransparency = 1
    title.Text = "MM2 Candy Farm"
    title.TextColor3 = Color3.fromRGB(255, 144, 55)
    title.Font = Enum.Font.GothamBold
    title.TextSize = 14
    title.Parent = hub

    local close = Instance.new("TextButton")
    close.Size = UDim2.new(0, 30, 0, 30)
    close.Position = UDim2.new(1, -32, 0, 2)
    close.BackgroundTransparency = 1
    close.Text = "X"
    close.TextColor3 = Color3.fromRGB(200, 200, 200)
    close.Font = Enum.Font.GothamBold
    close.TextSize = 14
    close.Parent = hub
    close.MouseButton1Click:Connect(function() hub.Visible = false end)

    local function makeToggle(text, y, key)
        local b = Instance.new("TextButton")
        b.Size = UDim2.new(1, -20, 0, 30)
        b.Position = UDim2.new(0, 10, 0, y)
        b.BackgroundColor3 = Color3.fromRGB(35, 35, 45)
        b.TextColor3 = Color3.fromRGB(220, 220, 220)
        b.Font = Enum.Font.Gotham
        b.TextSize = 12
        b.Text = text .. ": " .. (App.Settings[key] and "ON" or "OFF")
        b.Parent = hub
        local c = Instance.new("UICorner")
        c.CornerRadius = UDim.new(0, 6)
        c.Parent = b
        b.MouseButton1Click:Connect(function()
            App.Settings[key] = not App.Settings[key]
            b.Text = text .. ": " .. (App.Settings[key] and "ON" or "OFF")
            if key == "FarmEnabled" and not App.Settings[key] then
                App:ReleaseFlight(true)
                App.Target = nil
                App.Status = "Disabled"
            end
            if key == "AntiFling" then App:UpdateAntiFling() end
        end)
        return b
    end

    makeToggle("Auto Farm", 40, "FarmEnabled")
    makeToggle("Auto End Round", 75, "AutoEndRound")
    makeToggle("Anti-Fling", 110, "AntiFling")
    makeToggle("Auto Reconnect", 145, "AutoReconnect")
    makeToggle("Anti AFK", 180, "AntiAFK")
    makeToggle("Touch Assist", 215, "TouchAssist")

    local status = Instance.new("TextLabel")
    status.Size = UDim2.new(1, -20, 0, 40)
    status.Position = UDim2.new(0, 10, 0, 250)
    status.BackgroundTransparency = 1
    status.Text = "Status: Idle"
    status.TextColor3 = Color3.fromRGB(160, 160, 160)
    status.Font = Enum.Font.Gotham
    status.TextSize = 11
    status.TextWrapped = true
    status.Parent = hub

    local stats = Instance.new("TextLabel")
    stats.Size = UDim2.new(1, -20, 0, 40)
    stats.Position = UDim2.new(0, 10, 0, 295)
    stats.BackgroundTransparency = 1
    stats.Text = "Collected: 0"
    stats.TextColor3 = Color3.fromRGB(160, 160, 160)
    stats.Font = Enum.Font.Gotham
    stats.TextSize = 11
    stats.Parent = hub

    btn.MouseButton1Click:Connect(function()
        hub.Visible = not hub.Visible
    end)

    task.spawn(function()
        while gui.Parent and App.Running do
            status.Text = "Status: " .. (App.Status or "Idle")
            stats.Text = string.format("Collected: %d | Rounds: %d | Bags: %d", App.Stats.Collected, App.Stats.Rounds, App.Stats.Bags)
            task.wait(0.5)
        end
    end)

    App.Hub = {gui = gui, btn = btn, hub = hub}
end

-- ========== REMOTE EVENTS ==========
local function bindRemotes()
    local function on(name, cb)
        local remote = gameplay and gameplay:FindFirstChild(name)
        if remote and remote:IsA("RemoteEvent") then
            App:Connect(remote.OnClientEvent, cb)
        end
    end
    on("CoinCollected", function(id, count, capacity)
        if id ~= "Candy" or type(count) ~= "number" or count ~= count or count < 0 or count == math.huge then return end
        local previous = App.AcknowledgedCount
        if App.Settings.FarmEnabled and previous ~= nil and count > previous then
            App.Stats.Collected = App.Stats.Collected + count - previous
        end
        App.BagCount = count
        App.AcknowledgedCount = count
        if type(capacity) == "number" and capacity > 0 and capacity < math.huge then App.BagCapacity = capacity end
        App.BagFull = App.BagCapacity ~= nil and count >= App.BagCapacity
    end)
    on("CoinsStarted", function()
        App:StopEndRound("New candies")
        App.BagCount, App.BagCapacity, App.BagFull = 0, nil, false
        App.AcknowledgedCount = 0
        App.Target, App.NextScan = nil, 0
    end)
    on("RoleSelect", function(role)
        if type(role) == "table" then role = role.SelectedRole end
        if role and not App:RoundTimerStarted() then
            App.ArmRoundStart = true
        end
    end)
    on("RoundStart", function()
        App:StopEndRound("New round")
        App:ResetRound()
        App.RoundBlocked = false
    end)
    for _, name in ipairs({"GameOver", "RoundEndFade", "VictoryScreen", "LoadingMap"}) do
        on(name, function()
            App:StopEndRound("Round ended")
            App.RoundBlocked = true
            App.Target = nil
        end)
    end
    on("PlayerDataChanged", function(data)
        local entry = type(data) == "table" and data[Player.Name]
        if entry and (entry.Dead == true or entry.Killed == true) then
            App.Stats.Deaths = App.Stats.Deaths + 1
            App.Target = nil
            App:ReleaseFlight(false)
        end
    end)
end

function App:ResetRound()
    self.AntiFlingStable = nil
    self:StopEndRound("New round")
    self:CancelMove()
    self.RoundSerial = self.RoundSerial + 1
    self.BagCount, self.BagCapacity, self.BagFull = 0, nil, false
    self.AcknowledgedCount = 0
    self.FullHandled, self.ResetRequested, self.DeathRecorded = false, false, false
    self.Target, self.PauseUntil = nil, 0
    self.LastSurface = nil
    self.DeathEligibleCharacter = nil
    table.clear(self.Cooldowns)
end

function App:RoundTimerStarted()
    local timer = workspace:FindFirstChild("RoundTimerPart") or workspace:FindFirstChild("RoundTimer")
    local remaining = timer and (timer:GetAttribute("Time") or timer:GetAttribute("Remaining"))
    return type(remaining) == "number" and remaining > 0 and remaining < math.huge
end

-- ========== MAIN LOOP ==========
function App:Heartbeat(dt)
    if not self.Running then return end
    self:ReconnectTick()
    self:UpdateAntiFling()
    if not self.Settings.FarmEnabled then
        self.Status = "Disabled"
        return
    end
    local now = os.clock()
    if now >= self.NextRound then
        self.NextRound = now + 0.25
        local map = self:GetMap()
        if map ~= self.Map then
            self:ReleaseFlight(false)
            self.Map = map
            self:ResetRound()
        end
    end
    self.ActiveElapsed = self.ActiveElapsed + dt
    local active, reason, ch, hum, root = self:RoundState()
    if not active then
        self:ReleaseFlight(false)
        self.Status = reason
        return
    end
    if self.BagFull then
        self:PrepareFlight(ch, hum, root)
        if self:TryEndRound(ch, root) then return end
        self.Status = "Bag full: waiting"
        return
    end
    self:FarmStep(dt)
end

function App:Unload()
    if not self.Running then return end
    self.Unloading = true
    self.Running = false
    self:StopEndRound("Unload")
    self:ReleaseFlight(false)
    for _, c in ipairs(self.Connections) do pcall(function() c:Disconnect() end) end
    table.clear(self.Connections)
    if self.Hub and self.Hub.gui then pcall(function() self.Hub.gui:Destroy() end) end
    if Environment[Key] == self then Environment[Key] = nil end
end

-- ========== START ==========
local ok, err = xpcall(function()
    makeHub()
    bindRemotes()

    App:Connect(Player.CharacterAdded, function()
        App:ReleaseFlight(false)
        App.Target = nil
        App.DeathEligibleCharacter = nil
    end)

    App:Connect(Player.Idled, function()
        if App.Running and App.Settings.AntiAFK then
            pcall(function()
                VirtualUser:CaptureController()
                VirtualUser:ClickButton2(Vector2.zero)
            end)
        end
    end)

    App:Connect(UserInputService.InputBegan, function(input, gpe)
        if gpe then return end
        if input.KeyCode == Enum.KeyCode.RightControl then
            local hub = App.Hub and App.Hub.hub
            if hub then hub.Visible = not hub.Visible end
        end
    end)

    App:Connect(RunService.Heartbeat, function(dt)
        local ok2, err2 = pcall(function() App:Heartbeat(dt) end)
        if not ok2 then
            warn("[MM2 Candy] " .. tostring(err2))
        end
    end)

    App.Status = "Ready"
    App:Notify("MM2 Candy", "Loaded. Press the C button or RightCtrl.", "Success")
end, debug.traceback)

if not ok then
    warn("[MM2 Candy] Startup failed: " .. tostring(err))
    pcall(function() App:Unload() end)
end
