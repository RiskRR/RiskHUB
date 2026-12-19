-- language: Lua, target: Roblox (Murder Mystery 2), executor: any
-- *readable light UI, robust module/coin resolver*

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local TeleportService = game:GetService("TeleportService")
local GuiService = game:GetService("GuiService")
local CoreGui = game:GetService("CoreGui")

if not game:IsLoaded() then game.Loaded:Wait() end
local Player = Players.LocalPlayer

local Settings = {
    FarmEnabled = false,
    AutoEndRound = false,
    AntiFling = true,
    AutoReconnect = true,
    AntiAFK = true,
    TravelSpeed = 55,
    UnderfloorDepth = 6,
    TouchAssist = false,
}

local App = {
    Running = true,
    Settings = Settings,
    Connections = {},
    Collision = {},
    AntiFlingParts = {},
    Stats = {Collected = 0, Rounds = 0, Bags = 0, Deaths = 0},
    Status = "Idle",
    Map = nil,
    Target = nil,
    FlightCharacter = nil,
    Motion = nil,
    LastSurface = nil,
    EndRoundAttempt = nil,
    EndRoundRetryAt = 0,
    PauseUntil = 0,
    NextScan = 0,
    NextRoundCheck = 0,
    RoundSerial = 0,
    BagFull = false,
    BagCount = 0,
    BagCapacity = nil,
    AcknowledgedCount = 0,
    RoundData = nil,
}

-- ========== HELPERS ==========
local function enumName(v) return tostring(v):match("([^%.]+)$") end

local function getModuleByPath(...)
    local node = ReplicatedStorage
    for _, p in ipairs({...}) do
        node = node and node:FindFirstChild(p)
        if not node then return nil end
    end
    if not node or not node:IsA("ModuleScript") then return nil end
    local ok, mod = pcall(require, node)
    if ok and type(mod) == "table" then return mod end
    return nil
end

-- Try many possible paths for CurrentRoundClient
local function resolveRoundData()
    local attempts = {
        {"Modules", "CurrentRoundClient"},
        {"Modules", "RoundData"},
        {"RoundModule"},
        {"Modules", "GameModules", "CurrentRoundClient"},
        {"Modules", "CurrentRound"},
    }
    for _, path in ipairs(attempts) do
        local mod = getModuleByPath(unpack(path))
        if mod then
            -- Verify it has PlayerData
            if type(mod.PlayerData) == "table" then return mod end
            -- Some versions expose it via method
            local ok, pd = pcall(function() return mod:GetPlayerData() end)
            if ok and type(pd) == "table" then
                mod.PlayerData = pd
                return mod
            end
        end
    end
    return nil
end

-- Try to find gameplay remote more aggressively
local function resolveGameplay()
    local attempts = {
        {"Remotes", "Gameplay"},
        {"Remotes", "GameplayEvent"},
        {"Gameplay"},
        {"Remotes", "GameplayRemote"},
    }
    for _, path in ipairs(attempts) do
        local node = ReplicatedStorage
        for _, p in ipairs(path) do
            node = node and node:FindFirstChild(p)
            if not node then break end
        end
        if node and node:IsA("RemoteEvent") then return node end
    end
    -- fallback: search all RemoteEvents with "Gameplay" in name
    for _, d in ipairs(ReplicatedStorage:GetDescendants()) do
        if d:IsA("RemoteEvent") and d.Name:lower():find("gameplay") then
            return d
        end
    end
    return nil
end

local gameplay = resolveGameplay()
App.RoundData = resolveRoundData()

-- ========== MAP / COIN SCAN ==========
function App:GetMap()
    for _, map in ipairs(CollectionService:GetTagged("CurrentMap")) do
        if map:IsA("Model") and map.Name ~= "Lobby" and map:IsDescendantOf(workspace) then
            return map
        end
    end
    for _, map in ipairs(workspace:GetChildren()) do
        if map:IsA("Model") and map.Name ~= "Lobby" then
            if map:FindFirstChild("CoinContainer", true) or map:FindFirstChild("Coins", true) then
                return map
            end
        end
    end
    return nil
end

function App:CoinVisual(coin)
    if not coin or not coin:IsA("BasePart") or not coin.Parent or not self.Map
        or not coin:IsDescendantOf(self.Map) then return nil end
    local id = coin:GetAttribute("CoinID") or coin:GetAttribute("CoinType") or coin:GetAttribute("Item")
    if not id then return nil end
    -- Accept any candy variant
    if not tostring(id):lower():find("candy") then return nil end
    if coin:GetAttribute("Collected") or coin:GetAttribute("RoundEnd") or coin:GetAttribute("Delete") then return nil end
    local visual = coin:FindFirstChild("CoinVisual") or coin
    if visual.Transparency >= 0.99 or visual:GetAttribute("Collected") then return nil end
    return visual
end

function App:ScanCoins()
    local coins, seen = {}, {}
    local function add(c)
        if c and not seen[c] then
            seen[c] = true
            if self:CoinVisual(c) then coins[#coins + 1] = c end
        end
    end
    for _, c in ipairs(CollectionService:GetTagged("ServerCoinPart")) do add(c) end
    for _, v in ipairs(CollectionService:GetTagged("CoinVisual")) do add(v.Parent) end
    if self.Map and self.Map:IsDescendantOf(workspace) then
        for _, d in ipairs(self.Map:GetDescendants()) do
            if d:IsA("BasePart") then
                local id = d:GetAttribute("CoinID") or d:GetAttribute("CoinType") or d:GetAttribute("Item")
                if id then add(d) end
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

function App:RoundTimerStarted()
    local timer = workspace:FindFirstChild("RoundTimerPart") or workspace:FindFirstChild("RoundTimer")
    local rem = timer and (timer:GetAttribute("Time") or timer:GetAttribute("Remaining"))
    return type(rem) == "number" and rem > 0 and rem < math.huge
end

-- Key fix: don't require RoundData entry to start farming
function App:RoundState()
    local ch, hum, root = self:GetCharacter()
    if not ch or not hum or not root or hum.Health <= 0
        or hum:GetState() == Enum.HumanoidStateType.Dead then
        return false, "Dead"
    end
    if not self:RoundTimerStarted() then return false, "No active round" end
    if not self.Map or not self.Map.Parent then return false, "No map" end
    return true, "Active", ch, hum, root
end

-- ========== MOVEMENT ==========
function App:CancelMove()
    if self.Motion then
        pcall(function() self.Motion.Tween:Cancel() end)
        self.Motion = nil
    end
    if self.ReturnTween then
        pcall(function() self.ReturnTween:Cancel() end)
        self.ReturnTween = nil
    end
end

function App:CoinDestination(coin)
    if self.Settings.TouchAssist and type(firetouchinterest) == "function" then
        return coin.Position - Vector3.new(0, self.Settings.UnderfloorDepth, 0)
    end
    return coin.Position
end

function App:PickCoin(root)
    local best, bestDist
    local origin = root.Position
    for _, coin in ipairs(self.Coins or {}) do
        if self:CoinVisual(coin) then
            local pos = self:CoinDestination(coin)
            local d = (pos - origin).Magnitude
            if d == d and d < math.huge and (not bestDist or d < bestDist) then
                best, bestDist = coin, d
            end
        end
    end
    return best
end

function App:Move(root, pos)
    local dist = (pos - root.Position).Magnitude
    root.AssemblyLinearVelocity = Vector3.zero
    root.AssemblyAngularVelocity = Vector3.zero
    if dist <= 0.35 then
        self:CancelMove()
        root.CFrame = CFrame.new(pos) * root.CFrame.Rotation
        return true
    end
    local m = self.Motion
    if not m or m.Root ~= root or (m.Destination - pos).Magnitude > 0.05 then
        self:CancelMove()
        local dur = math.max(0.05, dist / self.Settings.TravelSpeed)
        local tw = TweenService:Create(root, TweenInfo.new(dur, Enum.EasingStyle.Linear), {
            CFrame = CFrame.new(pos) * root.CFrame.Rotation,
        })
        self.Motion = {Tween = tw, Root = root, Destination = pos, Speed = self.Settings.TravelSpeed}
        tw:Play()
    end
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
    for _, part in ipairs(ch:GetDescendants()) do
        if part:IsA("BasePart") then
            if self.Collision[part] == nil then
                self.Collision[part] = part.CanCollide
            end
            part.CanCollide = false
        end
    end
    hum.AutoRotate = false
    hum.PlatformStand = true
end

function App:ReleaseFlight(restore)
    self:CancelMove()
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
            for _, part in ipairs(other.Character:GetDescendants()) do
                if part:IsA("BasePart") then
                    if self.AntiFlingParts[part] == nil then
                        self.AntiFlingParts[part] = part.CanCollide
                    end
                    if part.CanCollide then part.CanCollide = false end
                end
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
        self.Status = reason
        return
    end
    if not self.Map then self.Map = self:GetMap() end
    if not self.Map then self.Status = "No map"; return end
    if not self.FlightCharacter then
        self:PrepareFlight(ch, hum, root)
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
        self.Status = "No candies found (" .. #(self.Coins or {}) .. " scanned)"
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

-- ========== AUTO END ROUND ==========
function App:FindMurderer()
    local data = App.RoundData and App.RoundData.PlayerData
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

function App:TryEndRound(ch, root)
    if not self.Settings.AutoEndRound or not self.Settings.FarmEnabled then return false end
    if self.EndRoundAttempt then return false end
    if os.clock() < self.EndRoundRetryAt then return false end
    local hum = ch:FindFirstChildOfClass("Humanoid")
    if not hum or hum.Health <= 0 then return false end
    local target, tch, thum, troot = self:FindMurderer()
    if not target then return false end
    local now = os.clock()
    local attempt = {
        Player = target, TargetCharacter = tch, TargetHumanoid = thum, TargetRoot = troot,
        Character = ch, Humanoid = hum, Root = root,
        Deadline = now + 2,
        ReturnCFrame = root.CFrame,
        Parts = {},
    }
    for _, part in ipairs(ch:GetDescendants()) do
        if part:IsA("BasePart") then
            attempt.Parts[part] = part.CanCollide
            part.CanCollide = false
        end
    end
    local bv = Instance.new("BodyVelocity")
    bv.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
    bv.Velocity = Vector3.new(9e8, 9e8, 9e8)
    bv.Parent = root
    attempt.VelocityController = bv
    self.EndRoundAttempt = attempt
    task.spawn(function()
        while self.EndRoundAttempt == attempt and self.Running do
            if os.clock() >= attempt.Deadline then
                self:StopEndRound(); break
            end
            local _, _, _, troot2 = self:FindMurderer()
            if not troot2 or troot2 ~= attempt.TargetRoot then
                self:StopEndRound(); break
            end
            if not attempt.Root or not attempt.Root.Parent then
                self:StopEndRound(); break
            end
            attempt.Root.CFrame = CFrame.new(troot2.Position + Vector3.new(0, 2, 0)) * attempt.Root.CFrame.Rotation
            attempt.Root.AssemblyLinearVelocity = Vector3.zero
            task.wait()
        end
    end)
    return true
end

function App:StopEndRound()
    local a = self.EndRoundAttempt
    if not a then return end
    self.EndRoundAttempt = nil
    if a.VelocityController then pcall(function() a.VelocityController:Destroy() end) end
    for part, saved in pairs(a.Parts) do
        if part.Parent then pcall(function() part.CanCollide = saved end) end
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
        local valued, nv = pcall(function() return value.Value end)
        if valued then number = tonumber(nv) end
    end
    if not number then return enumName(value) end
    if not disconnectCodes then
        local codes = {[288] = "ServerShutdown", [276] = "DisconnectRejoin", [285] = "DisconnectClientRequest"}
        pcall(function()
            for _, item in ipairs(Enum.ConnectionError:GetEnumItems()) do
                codes[item.Value] = item.Name
            end
        end)
        disconnectCodes = codes
    end
    return disconnectCodes[number]
end

local function isDisconnect(name)
    return type(name) == "string" and (name == "ServerShutdown"
        or (name:sub(1, 10) == "Disconnect" and name ~= "DisconnectClientRequest" and name ~= "DisconnectRejoin"))
end

function App:ReconnectTick()
    if not self.Running or not self.Settings.AutoReconnect then return end
    if not self.ReconnectPending then
        local ok, code = pcall(function() return GuiService:GetErrorCode() end)
        if not ok then return end
        local name = connectionErrorName(code)
        if not isDisconnect(name) then return end
        self.ReconnectPending = {Attempts = 0, NextAt = os.clock() + 3}
        self.Status = "Reconnecting..."
    end
    local p = self.ReconnectPending
    if os.clock() < p.NextAt then return end
    p.Attempts = p.Attempts + 1
    p.NextAt = os.clock() + math.min(30, 3 * 2 ^ math.min(p.Attempts - 1, 4))
    pcall(function() TeleportService:Teleport(game.PlaceId, Player) end)
end

-- ========== UI (LIGHT, READABLE) ==========
local function makeUI()
    local gui = Instance.new("ScreenGui")
    gui.Name = "MM2CandyHub"
    gui.ResetOnSpawn = false
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    local ok = pcall(function() gui.Parent = CoreGui end)
    if not ok or not gui.Parent then
        gui.Parent = Player:WaitForChild("PlayerGui")
    end

    -- floating button
    local btn = Instance.new("TextButton")
    btn.Name = "OpenBtn"
    btn.Size = UDim2.new(0, 56, 0, 56)
    btn.Position = UDim2.new(0, 20, 0.5, -28)
    btn.BackgroundColor3 = Color3.fromRGB(255, 144, 55)
    btn.Text = "C"
    btn.TextColor3 = Color3.fromRGB(20, 20, 25)
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 24
    btn.ZIndex = 10
    btn.Parent = gui
    local bc = Instance.new("UICorner")
    bc.CornerRadius = UDim.new(0, 12)
    bc.Parent = btn
    local stroke = Instance.new("UIStroke")
    stroke.Color = Color3.fromRGB(255, 200, 120)
    stroke.Thickness = 2
    stroke.Parent = btn

    -- hub frame
    local hub = Instance.new("Frame")
    hub.Name = "Hub"
    hub.Size = UDim2.new(0, 300, 0, 400)
    hub.Position = UDim2.new(0, 90, 0.5, -200)
    hub.BackgroundColor3 = Color3.fromRGB(245, 245, 250)
    hub.BorderSizePixel = 0
    hub.Visible = false
    hub.ZIndex = 5
    hub.Parent = gui
    local hc = Instance.new("UICorner")
    hc.CornerRadius = UDim.new(0, 10)
    hc.Parent = hub

    -- top bar
    local topbar = Instance.new("Frame")
    topbar.Size = UDim2.new(1, 0, 0, 36)
    topbar.BackgroundColor3 = Color3.fromRGB(255, 144, 55)
    topbar.BorderSizePixel = 0
    topbar.Parent = hub
    local tbc = Instance.new("UICorner")
    tbc.CornerRadius = UDim.new(0, 10)
    tbc.Parent = topbar

    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, -40, 1, 0)
    title.Position = UDim2.new(0, 12, 0, 0)
    title.BackgroundTransparency = 1
    title.Text = "MM2 Candy Farm"
    title.TextColor3 = Color3.fromRGB(20, 20, 25)
    title.Font = Enum.Font.GothamBold
    title.TextSize = 15
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.Parent = topbar

    local close = Instance.new("TextButton")
    close.Size = UDim2.new(0, 28, 0, 28)
    close.Position = UDim2.new(1, -34, 0, 4)
    close.BackgroundTransparency = 1
    close.Text = "X"
    close.TextColor3 = Color3.fromRGB(20, 20, 25)
    close.Font = Enum.Font.GothamBold
    close.TextSize = 16
    close.Parent = topbar
    close.MouseButton1Click:Connect(function() hub.Visible = false end)

    local function makeToggle(text, y, key)
        local b = Instance.new("TextButton")
        b.Size = UDim2.new(1, -20, 0, 32)
        b.Position = UDim2.new(0, 10, 0, y)
        b.BackgroundColor3 = Color3.fromRGB(230, 230, 240)
        b.TextColor3 = Color3.fromRGB(30, 30, 40)
        b.Font = Enum.Font.GothamMedium
        b.TextSize = 13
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

    makeToggle("Auto Farm", 44, "FarmEnabled")
    makeToggle("Auto End Round", 80, "AutoEndRound")
    makeToggle("Anti-Fling", 116, "AntiFling")
    makeToggle("Auto Reconnect", 152, "AutoReconnect")
    makeToggle("Anti AFK", 188, "AntiAFK")
    makeToggle("Touch Assist", 224, "TouchAssist")

    local status = Instance.new("TextLabel")
    status.Size = UDim2.new(1, -20, 0, 44)
    status.Position = UDim2.new(0, 10, 0, 262)
    status.BackgroundTransparency = 1
    status.Text = "Status: Idle"
    status.TextColor3 = Color3.fromRGB(60, 60, 70)
    status.Font = Enum.Font.Gotham
    status.TextSize = 12
    status.TextWrapped = true
    status.TextXAlignment = Enum.TextXAlignment.Left
    status.Parent = hub

    local stats = Instance.new("TextLabel")
    stats.Size = UDim2.new(1, -20, 0, 60)
    stats.Position = UDim2.new(0, 10, 0, 310)
    stats.BackgroundTransparency = 1
    stats.Text = "Collected: 0 | Rounds: 0 | Bags: 0"
    stats.TextColor3 = Color3.fromRGB(60, 60, 70)
    stats.Font = Enum.Font.Gotham
    stats.TextSize = 12
    stats.TextWrapped = true
    stats.TextXAlignment = Enum.TextXAlignment.Left
    stats.Parent = hub

    btn.MouseButton1Click:Connect(function()
        hub.Visible = not hub.Visible
    end)

    task.spawn(function()
        while gui.Parent and App.Running do
            status.Text = "Status: " .. (App.Status or "Idle")
            stats.Text = string.format("Collected: %d | Rounds: %d | Bags: %d\nCoins scanned: %d | Map: %s",
                App.Stats.Collected, App.Stats.Rounds, App.Stats.Bags,
                #(App.Coins or {}), App.Map and App.Map.Name or "—")
            task.wait(0.5)
        end
    end)

    return gui, btn, hub
end

-- ========== REMOTE BINDING ==========
local function bindRemotes()
    if not gameplay then
        App.Status = "Gameplay remote not found"
        return
    end
    local function on(name, cb)
        local r = gameplay:FindFirstChild(name)
        if r and r:IsA("RemoteEvent") then
            App:Connect(r.OnClientEvent, cb)
        end
    end
    on("CoinCollected", function(id, count, capacity)
        if id ~= "Candy" or type(count) ~= "number" or count ~= count or count < 0 or count == math.huge then return end
        local prev = App.AcknowledgedCount
        if App.Settings.FarmEnabled and prev ~= nil and count > prev then
            App.Stats.Collected = App.Stats.Collected + count - prev
        end
        App.BagCount = count
        App.AcknowledgedCount = count
        if type(capacity) == "number" and capacity > 0 and capacity < math.huge then
            App.BagCapacity = capacity
        end
        App.BagFull = App.BagCapacity ~= nil and count >= App.BagCapacity
    end)
    on("CoinsStarted", function()
        App:StopEndRound()
        App.BagCount, App.BagCapacity, App.BagFull = 0, nil, false
        App.AcknowledgedCount = 0
        App.Target, App.NextScan = nil, 0
    end)
    on("RoundStart", function()
        App:StopEndRound()
        App:ResetRound()
    end)
    for _, name in ipairs({"GameOver", "RoundEndFade", "VictoryScreen", "LoadingMap"}) do
        on(name, function()
            App:StopEndRound()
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
    self:StopEndRound()
    self:CancelMove()
    self.RoundSerial = self.RoundSerial + 1
    self.BagCount, self.BagCapacity, self.BagFull = 0, nil, false
    self.AcknowledgedCount = 0
    self.Target, self.PauseUntil = nil, 0
    self.LastSurface = nil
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
    if now >= self.NextRoundCheck then
        self.NextRoundCheck = now + 0.25
        local map = self:GetMap()
        if map ~= self.Map then
            self:ReleaseFlight(false)
            self.Map = map
            self:ResetRound()
        end
    end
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
    self.Running = false
    self:StopEndRound()
    self:ReleaseFlight(false)
    for _, c in ipairs(self.Connections) do
        pcall(function() c:Disconnect() end)
    end
    table.clear(self.Connections)
    if self.Gui then pcall(function() self.Gui:Destroy() end) end
end

-- ========== BOOT ==========
local ok, err = xpcall(function()
    local gui, btn, hub = makeUI()
    App.Gui = gui
    bindRemotes()

    App:Connect(Player.CharacterAdded, function()
        App:ReleaseFlight(false)
        App.Target = nil
        App.FlightCharacter = nil
    end)

    App:Connect(Player.Idled, function()
        if App.Running and App.Settings.AntiAFK then
            pcall(function()
                VirtualUser:CaptureController()
                VirtualUser:ClickButton2(Vector2.zero)
            end)
        end
    end)

    App:Connect(RunService.Heartbeat, function(dt)
        local ok2, err2 = pcall(function() App:Heartbeat(dt) end)
        if not ok2 then
            warn("[MM2 Candy] " .. tostring(err2))
        end
    end)

    App.Status = "Ready"
    print("[MM2 Candy] loaded | gameplay remote: " .. tostring(gameplay and gameplay.Name or "nil")
        .. " | RoundData: " .. tostring(App.RoundData and "ok" or "nil"))
end, debug.traceback)

if not ok then
    warn("[MM2 Candy] startup failed: " .. tostring(err))
end
