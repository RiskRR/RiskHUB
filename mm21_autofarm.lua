-- language: Lua, file: mm2_autofarm.lua, target: Roblox executor (MM2)
-- *клиентский скрипт. Авторесет срабатывает, когда конфеты в мешке достигли лимита
--  или перестали расти (мешок полон). Серверный античит может резать телепорт.*

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local LocalPlayer = Players.LocalPlayer

local state = {
    autoFarm     = false,
    speedEnabled = false,
    speedValue   = 32,
    farmHeight   = 0,
    autoReset    = false,
    coinsSession = 0,
    lastCoins    = 0,
    candyLimit   = 1000,      -- лимит мешка конфет; подстрой под карту
    lastCandy    = 0,
    candyStuck   = 0,         -- счётчик тиков без роста конфет
    resetArmed   = false,
}

local character, humanoid, root

local function refreshChar()
    character = LocalPlayer.Character
    if not character then return end
    humanoid = character:FindFirstChildOfClass("Humanoid")
    root = character:FindFirstChild("HumanoidRootPart") or character.PrimaryPart
end

LocalPlayer.CharacterAdded:Connect(function(c)
    character = c
    c:WaitForChild("HumanoidRootPart", 5)
    refreshChar()
end)
refreshChar()

-- ---------- чтение монет и конфет ----------
local function readLeaderstat(names)
    local ls = LocalPlayer:FindFirstChild("leaderstats")
    if ls then
        for _, name in ipairs(names) do
            local v = ls:FindFirstChild(name)
            if v and tonumber(v.Value) then return tonumber(v.Value) end
        end
    end
    return nil
end

local function readCoins()
    local v = readLeaderstat({"Coins", "Coin", "Money", "Cash"})
    if v then return v end
    local attr = LocalPlayer:GetAttribute("Coins")
    if type(attr) == "number" then return attr end
    return nil
end

-- конфеты: разные варианты имени в MM2 (Candy, Candies, CandyCount, EventCandy)
local function readCandy()
    local v = readLeaderstat({"Candy", "Candies", "CandyCount", "EventCandy", "Candy_Count"})
    if v then return v end
    for _, attrName in ipairs({"Candy", "Candies", "CandyCount"}) do
        local attr = LocalPlayer:GetAttribute(attrName)
        if type(attr) == "number" then return attr end
    end
    return nil
end

-- ---------- поиск монет/конфет в Workspace ----------
local function isPickup(obj)
    if not obj:IsA("BasePart") then return false end
    local n = obj.Name:lower()
    if n:find("coin") or n:find("candy") then return true end
    if obj:GetAttribute("CoinValue") or obj:GetAttribute("Value") or obj:GetAttribute("CandyValue") then return true end
    if obj:HasTag("Coin") or obj:HasTag("Candy") then return true end
    if obj:FindFirstChildOfClass("PointLight") and obj.Size.Magnitude < 6 then return true end
    return false
end

local function findNearestPickup()
    if not root then return nil end
    local best, bestDist = nil, math.huge
    local myPos = root.Position
    for _, obj in ipairs(workspace:GetDescendants()) do
        if isPickup(obj) then
            local d = (obj.Position - myPos).Magnitude
            if d < bestDist then best, bestDist = obj, d end
        end
    end
    return best
end

-- ---------- автофарм ----------
local function farmStep()
    if not root or not humanoid or humanoid.Health <= 0 then return end
    local p = findNearestPickup()
    if not p then return end
    local target = p.Position + Vector3.new(0, 3 + state.farmHeight, 0)
    root.CFrame = CFrame.new(target)
    local prompt = p:FindFirstChildOfClass("ProximityPrompt")
    if prompt then
        pcall(function() prompt:InputHoldBegin() end)
        task.wait(0.1)
        pcall(function() prompt:InputHoldEnd() end)
    end
end

local function startAutoFarm()
    task.spawn(function()
        while state.autoFarm do
            pcall(farmStep)
            task.wait(0.15)
        end
    end)
end

-- ---------- скорость ----------
local speedConn
local function applySpeed()
    if speedConn then speedConn:Disconnect(); speedConn = nil end
    if not state.speedEnabled then return end
    speedConn = RunService.Heartbeat:Connect(function()
        if humanoid and humanoid.Health > 0 then humanoid.WalkSpeed = state.speedValue end
    end)
end

-- ---------- авторесет по полному мешку ----------
local function doReset()
    if humanoid then humanoid.Health = 0
    elseif character then character:BreakJoints() end
end

local function startAutoResetLoop()
    task.spawn(function()
        while true do
            task.wait(0.5)
            if not (state.autoReset and state.autoFarm) then
                state.candyStuck = 0
                state.resetArmed = false
                continue
            end

            local candy = readCandy()
            if candy == nil then
                -- конфетный счётчик не найден — ничего не делаем, чтобы не сбрасывать вхолостую
                continue
            end

            -- 1) мешок достиг лимита
            if candy >= state.candyLimit then
                if not state.resetArmed then
                    state.resetArmed = true
                    doReset()
                end
                continue
            end

            -- 2) мешок полон, но лимит не совпал: конфеты не растут N тиков подряд
            if candy > state.lastCandy then
                state.lastCandy = candy
                state.candyStuck = 0
            else
                state.candyStuck = state.candyStuck + 1
                -- ~5 сек без роста = мешок полон (при активном фарме)
                if state.candyStuck >= 10 and not state.resetArmed then
                    state.resetArmed = true
                    doReset()
                end
            end
        end
    end)
end

-- после респавна снимаем флаг «уже сбрасывали», чтобы следующий мешок снова отслеживался
LocalPlayer.CharacterAdded:Connect(function()
    task.wait(1)
    state.resetArmed = false
    state.candyStuck = 0
    state.lastCandy = readCandy() or 0
end)

-- ---------- счётчик монет за сессию ----------
local function startCoinCounter()
    task.spawn(function()
        state.lastCoins = readCoins() or 0
        while true do
            task.wait(0.5)
            local now = readCoins()
            if now and now > state.lastCoins then
                state.coinsSession = state.coinsSession + (now - state.lastCoins)
                state.lastCoins = now
            elseif now and now < state.lastCoins then
                state.lastCoins = now
            end
        end
    end)
end

-- =========================================================
-- GUI
-- =========================================================
local gui = Instance.new("ScreenGui")
gui.Name = "RiskHUB_MM2"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = LocalPlayer:WaitForChild("PlayerGui")

local toggle = Instance.new("TextButton")
toggle.Size = UDim2.new(0, 64, 0, 64)
toggle.Position = UDim2.new(0, 16, 0, 180)
toggle.BackgroundColor3 = Color3.fromRGB(22, 22, 22)
toggle.Text = "RH"
toggle.TextColor3 = Color3.fromRGB(0, 255, 130)
toggle.TextScaled = true
toggle.Font = Enum.Font.GothamBold
toggle.Active = true
toggle.Draggable = true
toggle.Parent = gui

local panel = Instance.new("Frame")
panel.Size = UDim2.new(0, 300, 0, 440)
panel.Position = UDim2.new(0.5, -150, 0.5, -220)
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
header.Text = "RiskHUB · MM2 AutoFarm"
header.TextColor3 = Color3.fromRGB(0, 255, 130)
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

local btnFarm  = mkBtn("AutoFarm: OFF", 44)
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
    b.TextColor3 = Color3.fromRGB(0, 255, 130)
    b.Font = Enum.Font.Gotham
    b.TextScaled = true
    b.Parent = panel
    return b
end

mkLabel("Speed:", 166)
local boxSpeed = mkBox("32", 166)

mkLabel("Height:", 198)
local boxHeight = mkBox("0", 198)

mkLabel("Candy limit:", 230)
local boxCandyLimit = mkBox("1000", 230)

local stats = Instance.new("TextLabel")
stats.Size = UDim2.new(0.9, 0, 0, 46)
stats.Position = UDim2.new(0.05, 0, 0, 264)
stats.BackgroundColor3 = Color3.fromRGB(24, 24, 24)
stats.Text = "Coins this session: 0\nCandy: 0 / 1000"
stats.TextColor3 = Color3.fromRGB(0, 255, 130)
stats.Font = Enum.Font.Gotham
stats.TextScaled = true
stats.Parent = panel

local btnClear = Instance.new("TextButton")
btnClear.Size = UDim2.new(0.9, 0, 0, 30)
btnClear.Position = UDim2.new(0.05, 0, 0, 320)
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
    state.autoFarm = not state.autoFarm
    btnFarm.Text = "AutoFarm: " .. (state.autoFarm and "ON" or "OFF")
    btnFarm.TextColor3 = state.autoFarm and Color3.fromRGB(0, 255, 130) or Color3.fromRGB(200, 200, 200)
    if state.autoFarm then startAutoFarm() end
end)

btnSpeed.MouseButton1Click:Connect(function()
    state.speedEnabled = not state.speedEnabled
    btnSpeed.Text = "Speed: " .. (state.speedEnabled and "ON" or "OFF")
    btnSpeed.TextColor3 = state.speedEnabled and Color3.fromRGB(0, 255, 130) or Color3.fromRGB(200, 200, 200)
    applySpeed()
end)

btnReset.MouseButton1Click:Connect(function()
    state.autoReset = not state.autoReset
    btnReset.Text = "AutoReset: " .. (state.autoReset and "ON" or "OFF")
    btnReset.TextColor3 = state.autoReset and Color3.fromRGB(0, 255, 130) or Color3.fromRGB(200, 200, 200)
end)

boxSpeed.FocusLost:Connect(function()
    local v = tonumber(boxSpeed.Text)
    if v and v > 0 and v <= 500 then state.speedValue = v
    else boxSpeed.Text = tostring(state.speedValue) end
end)

boxHeight.FocusLost:Connect(function()
    local v = tonumber(boxHeight.Text)
    if v then state.farmHeight = v
    else boxHeight.Text = tostring(state.farmHeight) end
end)

boxCandyLimit.FocusLost:Connect(function()
    local v = tonumber(boxCandyLimit.Text)
    if v and v > 0 then state.candyLimit = math.floor(v)
    else boxCandyLimit.Text = tostring(state.candyLimit) end
end)

btnClear.MouseButton1Click:Connect(function()
    state.coinsSession = 0
    state.lastCoins = readCoins() or 0
    stats.Text = "Coins this session: 0\nCandy: 0 / " .. state.candyLimit
end)

-- ---------- статистика ----------
task.spawn(function()
    while true do
        task.wait(0.5)
        local candy = readCandy() or 0
        stats.Text = string.format("Coins this session: %d\nCandy: %d / %d",
            state.coinsSession, candy, state.candyLimit)
    end
end)

-- ---------- запуск ----------
startCoinCounter()
startAutoResetLoop()
applySpeed()
