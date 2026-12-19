-- language: Lua, target: Roblox (Murder Mystery 2, PlaceId 142823291), executor: Synapse/Fluxus/Krnl
-- *self-contained: no external raw load. Same core logic as CandyFarm, packaged for direct injection*

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local TweenService = game:GetService("TweenService")
local HttpService = game:GetService("HttpService")
local UserInputService = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")
local TeleportService = game:GetService("TeleportService")
local CoreGui = game:GetService("CoreGui")

if not game:IsLoaded() then game.Loaded:Wait() end
local Player = Players.LocalPlayer

if game.PlaceId ~= 142823291 then
    warn("[MM2 Candy] Open Murder Mystery 2 first.")
    return
end

-- ========== CONFIG ==========
local Settings = {
    FarmEnabled = false,
    AutoEndRound = false,
    AntiFling = true,
    AutoReconnect = true,
    AntiAFK = true,
    TravelSpeed = 55,
    UnderfloorDepth = 6,
    TouchAssist = true,
    MenuKeybind = Enum.KeyCode.RightControl,
    WebhookEnabled = false,
    WebhookURL = "",
    WebhookInterval = 10,
}

-- ========== STATE ==========
local App = {
    Running = true,
    Player = Player,
    Settings = Settings,
    Connections = {},
    Collision = {},
    TouchFlags = {},
    Coins = {},
    AntiFlingParts = {},
    Cooldowns = setmetatable({}, {__mode = "k"}),
    Stats = {Collected = 0, Bags = 0, Rounds = 0, Deaths = 0},
    Status = "Disabled",
    BagCount = 0,
    BagCapacity = nil,
    BagFull = false,
    Map = nil,
    Target = nil,
    RoundSerial = 0,
    FlightCharacter = nil,
    Motion = nil,
    Expected = nil,
    LastSurface = nil,
    StartGuard = nil,
    EndRoundAttempt = nil,
    EndRoundCycle = nil,
    PauseUntil = 0,
    NextScan = 0,
    ReconnectPending = nil,
    TouchSupported = type(firetouchinterest) == "function",
}

-- ========== HELPERS ==========
local function pathChild(parent, ...)
    for _, name in ipairs({...}) do
        parent = parent and parent:FindFirstChild(name)
    end
    return parent
end

local function finite(v, fb, lo, hi)
    v = tonumber(v)
    if not v or v ~= v or math.abs(v) == math.huge then return fb end
    return math.clamp(v, lo, hi)
end

local function enumName(v) return tostring(v):match("([^%.]+)$") end

function App:Connect(sig, cb)
    local c = sig:Connect(cb)
    table.insert(self.Connections, c)
    return c
end

-- ========== MODULES ==========
local gameplay = pathChild(ReplicatedStorage, "Remotes", "Gameplay")
local roundModule = pathChild(ReplicatedStorage, "Modules", "CurrentRoundClient")
local profileModule = pathChild(ReplicatedStorage, "Modules", "ProfileData")
local roundOK, RoundData = pcall(require, roundModule)
local profileOK, Profile = pcall(require, profileModule)

if not roundOK or type(RoundData) ~= "table" or not gameplay then
    warn("[MM2 Candy] Required game modules unavailable.")
    App.Running = false
    return
end
if not profileOK then Profile = nil end

-- ========== MAP / COINS ==========
function App:GetMap()
    for _, map in ipairs(CollectionService:GetTagged("CurrentMap")) do
        if map:IsA("Model") and map.Name ~= "Lobby" and map:IsDescendantOf(workspace) then
            return map
        end
    end
    for _, map in ipairs(workspace:GetChildren()) do
        if map:IsA("Model") and map.Name ~= "Lobby" and map:FindFirstChild("CoinContainer", true) then
            return map
        end
    end
    return nil
end

function App:CoinVisual(coin)
    if not coin or not coin:IsA("BasePart") or not coin.Parent or not self.Map
        or not coin:IsDescendantOf(self.Map) then return nil end
    if coin:GetAttribute("CoinID") ~= "Candy" then return nil end
    if coin:GetAttribute("Collected") or coin:GetAttribute("RoundEnd") or coin:GetAttribute("Delete") then return nil end
    local visual = coin:FindFirstChild("CoinVisual")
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
        for _, coin in ipairs(self.Map:QueryDescendants('BasePart[$CoinID = "Candy"]')) do add(coin) end
    end
    self.Coins = coins
end

function App:GetCharacter()
    local ch = Player.Character
    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
    local root = ch and ch:FindFirstChild("HumanoidRootPart")
    return ch, hum, root
end

function App:RoundState()
    local ch, hum, root = self:GetCharacter()
    if not ch or not hum or not root or hum.Health <= 0
        or hum:GetState() == Enum.HumanoidStateType.Dead then
        return false, "Dead"
    end
    local timer = workspace:FindFirstChild("RoundTimerPart")
    local rem = timer and timer:GetAttribute("Time")
    if type(rem) ~= "number" or rem <= 0 or rem ~= rem then
        return false, "No active round"
    end
    if not self.Map or not self.Map.Parent then return false, "No map" end
    return true, "Active", ch, hum, root
end

function App:RoundOngoing()
    local timer = workspace:FindFirstChild("RoundTimerPart")
    local rem = timer and timer:GetAttribute("Time")
    return self.Map and self.Map.Parent ~= nil and type(rem) == "number" and rem > 0
end

-- ========== MOVEMENT ==========
function App:CancelMove()
    if self.Motion then
        pcall(function() self.Motion.Tween:Cancel() end)
        self.Motion = nil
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
    for _ = 1, math.min(#candidates, 64) do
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
    if not self.Motion or self.Motion.Root ~= root or (self.Motion.Destination - pos).Magnitude > 0.05 then
        self:CancelMove()
        local dur = math.max(0.05, dist / self.Settings.TravelSpeed)
        local tw = TweenService:Create(root, TweenInfo.new(dur, Enum.EasingStyle.Linear), {
            CFrame = CFrame.new(pos) * root.CFrame.Rotation,
        })
        self.Motion = {Tween = tw, Root = root, Destination = pos}
        tw:Play()
    end
    self.Expected = root.Position
    return false
end

function App:PrepareFlight(ch, hum, root)
    if self.FlightCharacter ~= ch then
        self:ReleaseFlight(false)
        self.FlightCharacter = ch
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
    self:CancelMove()
    for part, val in pairs(self.Collision) do
        if part.Parent then pcall(function() part.CanCollide = val end) end
    end
    table.clear(self.Collision)
    if self.FlightCharacter then
        local hum = self.FlightCharacter:FindFirstChildOfClass("Humanoid")
        if hum and hum.Health > 0 then
            hum.AutoRotate = true
            hum.PlatformStand = false
            hum:ChangeState(Enum.HumanoidStateType.GettingUp)
        end
    end
    if restore then
        local ch, hum, root = self:GetCharacter()
        if root and hum and hum.Health > 0 and self.LastSurface then
            root.CFrame = self.LastSurface
        end
    end
    self.FlightCharacter = nil
    self.LastSurface = nil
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

-- ========== FARM LOOP ==========
function App:FarmStep()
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
    if not self.FlightCharacter then
        self:PrepareFlight(ch, hum, root)
        self:ScanCoins()
    end
    if self.Settings.TouchAssist and not self.TouchSupported then
        self.Settings.TouchAssist = false
    end
    if not self.Target or not self:CoinVisual(self.Target) then
        if os.clock() >= self.NextScan then
            self:ScanCoins()
            self.NextScan = os.clock() + 0.5
        end
        self.Target = self:PickCoin(root)
        if not self.Target then
            self.Status = "No coins nearby"
            self:CancelMove()
            return
        end
    end
    local dest = self:CoinDestination(self.Target)
    local arrived = self:Move(root, dest)
    if arrived then
        self.Stats.Collected = self.Stats.Collected + 1
        self.Target = nil
        self.NextScan = 0
        self.Status = "Candy collected"
    else
        self.Status = "Moving to candy"
    end
end

-- ========== AUTO END ROUND ==========
function App:FindMurderer()
    local data = RoundData.PlayerData
    local own = data and data[Player.Name]
    if not data or (own and own.Role == "Murderer") then return nil end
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

function App:TryEndRound()
    if not self.Settings.AutoEndRound or not self.Settings.FarmEnabled then return end
    if self.EndRoundAttempt then return end
    if os.clock() < (self.EndRoundRetryAt or 0) then return end
    local ch, hum, root = self:GetCharacter()
    if not ch or not hum or not root or hum.Health <= 0 then return end
    local target, tch, thum, troot = self:FindMurderer()
    if not target or not tch or not thum or not troot then return end
    local now = os.clock()
    self.EndRoundAttempt = {
        Player = target, TargetCharacter = tch, TargetHumanoid = thum, TargetRoot = troot,
        Character = ch, Humanoid = hum, Root = root, TargetPart = thum,
        Serial = self.RoundSerial, Map = self.Map,
        Deadline = now + 2, SpinStarted = now,
        ReturnCFrame = root.CFrame, InitialTargetPosition = troot.Position,
        Parts = {},
    }
    for _, part in ipairs(ch:QueryDescendants("BasePart")) do
        self.EndRoundAttempt.Parts[part] = {CanCollide = part.CanCollide, CollisionGroup = part.CollisionGroup}
        part.CanCollide = false
    end
    local bv = Instance.new("BodyVelocity")
    bv.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
    bv.Velocity = Vector3.new(9e8, 9e8, 9e8)
    bv.Parent = root
    self.EndRoundAttempt.VelocityController = bv
end

function App:EndRoundStep()
    local attempt = self.EndRoundAttempt
    if not attempt then return end
    local now = os.clock()
    local _, _, _, _, troot = self:FindMurderer()
    if not troot or now >= attempt.Deadline then
        self:StopEndRound()
        return
    end
    attempt.Root.CFrame = CFrame.new(troot.Position + Vector3.new(0, 2, 0)) * attempt.Root.CFrame.Rotation
end

function App:StopEndRound()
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

-- ========== AUTO RECONNECT ==========
function App:CheckDisconnect()
    if not self.Settings.AutoReconnect or self.ReconnectPending then return end
    local ok, code = pcall(function() return GuiService:GetErrorCode() end)
    if not ok then return end
    local name = enumName(code)
    if name == "ServerShutdown" or (name:sub(1, 10) == "Disconnect" and name ~= "DisconnectClientRequest") then
        self.ReconnectPending = {Attempts = 0, NextAt = os.clock() + 3}
        self:ReleaseFlight(false)
        self.Status = "Reconnecting..."
    end
end

function App:ReconnectTick()
    local p = self.ReconnectPending
    if not p then return end
    if os.clock() < p.NextAt then return end
    p.Attempts = p.Attempts + 1
    p.NextAt = os.clock() + math.min(30, 3 * 2 ^ math.min(p.Attempts - 1, 4))
    pcall(function() TeleportService:Teleport(game.PlaceId, Player) end)
end

-- ========== UI ==========
local function buildUI()
    if type(Instance.new) ~= "function" then return nil end
    local ok, gui = pcall(function()
        local g = Instance.new("ScreenGui")
        g.Name = "MM2CandyFarm"
        g.ResetOnSpawn = false
        g.Parent = (pcall(function() return CoreGui end) and CoreGui) or Player:WaitForChild("PlayerGui")
        return g
    end)
    if not ok or not gui then return nil end

    local frame = Instance.new("Frame")
    frame.Size = UDim2.new(0, 220, 0, 260)
    frame.Position = UDim2.new(0, 20, 0, 80)
    frame.BackgroundColor3 = Color3.fromRGB(20, 20, 25)
    frame.BackgroundTransparency = 0.1
    frame.BorderSizePixel = 0
    frame.Parent = gui
    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(0, 8)
    corner.Parent = frame

    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, 0, 0, 30)
    title.BackgroundTransparency = 1
    title.Text = "MM2 Candy Farm"
    title.TextColor3 = Color3.fromRGB(255, 144, 55)
    title.Font = Enum.Font.GothamBold
    title.TextSize = 14
    title.Parent = frame

    local function makeToggle(text, y, callback)
        local btn = Instance.new("TextButton")
        btn.Size = UDim2.new(1, -20, 0, 28)
        btn.Position = UDim2.new(0, 10, 0, y)
        btn.BackgroundColor3 = Color3.fromRGB(35, 35, 45)
        btn.TextColor3 = Color3.fromRGB(200, 200, 200)
        btn.Text = text
        btn.Font = Enum.Font.Gotham
        btn.TextSize = 12
        btn.Parent = frame
        local c = Instance.new("UICorner")
        c.CornerRadius = UDim.new(0, 5)
        c.Parent = btn
        btn.MouseButton1Click:Connect(callback)
        return btn
    end

    local farmBtn = makeToggle("Farm: OFF", 40, function()
        App.Settings.FarmEnabled = not App.Settings.FarmEnabled
        farmBtn.Text = "Farm: " .. (App.Settings.FarmEnabled and "ON" or "OFF")
        if not App.Settings.FarmEnabled then
            App:ReleaseFlight(true)
            App.Target = nil
            App.Status = "Disabled"
        end
    end)

    local endBtn = makeToggle("Auto End Round: OFF", 75, function()
        App.Settings.AutoEndRound = not App.Settings.AutoEndRound
        endBtn.Text = "Auto End Round: " .. (App.Settings.AutoEndRound and "ON" or "OFF")
    end)

    local flingBtn = makeToggle("Anti-Fling: ON", 110, function()
        App.Settings.AntiFling = not App.Settings.AntiFling
        flingBtn.Text = "Anti-Fling: " .. (App.Settings.AntiFling and "ON" or "OFF")
        App:UpdateAntiFling()
    end)

    local status = Instance.new("TextLabel")
    status.Size = UDim2.new(1, -20, 0, 40)
    status.Position = UDim2.new(0, 10, 0, 150)
    status.BackgroundTransparency = 1
    status.Text = "Status: Disabled"
    status.TextColor3 = Color3.fromRGB(150, 150, 150)
    status.Font = Enum.Font.Gotham
    status.TextSize = 11
    status.TextWrapped = true
    status.Parent = frame

    local stats = Instance.new("TextLabel")
    stats.Size = UDim2.new(1, -20, 0, 40)
    stats.Position = UDim2.new(0, 10, 0, 195)
    stats.BackgroundTransparency = 1
    stats.Text = "Collected: 0"
    stats.TextColor3 = Color3.fromRGB(150, 150, 150)
    stats.Font = Enum.Font.Gotham
    stats.TextSize = 11
    stats.Parent = frame

    task.spawn(function()
        while gui.Parent and App.Running do
            status.Text = "Status: " .. (App.Status or "Idle")
            stats.Text = string.format("Collected: %d", App.Stats.Collected)
            task.wait(0.5)
        end
    end)

    return gui
end

local ui = buildUI()

-- ========== MAIN LOOP ==========
App:Connect(workspace.ChildAdded, function(child)
    if child.Name == "RoundTimerPart" then
        App.Map = App:GetMap()
    end
end)

task.spawn(function()
    while App.Running do
        local ok, err = pcall(function()
            App:CheckDisconnect()
            App:ReconnectTick()
            App:UpdateAntiFling()
            App:FarmStep()
            App:TryEndRound()
            App:EndRoundStep()
        end)
        if not ok then
            warn("[MM2 Candy] Tick error: " .. tostring(err))
        end
        task.wait(0.1)
    end
end)

-- hotkey toggle
UserInputService.InputBegan:Connect(function(input, gpe)
    if gpe then return end
    if input.KeyCode == Settings.MenuKeybind then
        Settings.FarmEnabled = not Settings.FarmEnabled
        if not Settings.FarmEnabled then
            App:ReleaseFlight(true)
            App.Target = nil
            App.Status = "Disabled"
        end
    end
end)

print("[MM2 Candy] Loaded. Press RightCtrl to toggle farm.")
