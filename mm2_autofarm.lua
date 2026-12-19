-- language: Lua, file: mm2_autofarm.lua, target: Roblox (executor environment)
-- *executor API: game:GetService, Instance.new, LocalPlayer; relies on client-side
--  teleport/walkSpeed manipulation. Server-side anti-cheat may flag; use at own risk.*

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer
local Character = LocalPlayer.Character or LocalPlayer.CharacterAdded:Wait()

-- ---------------------------------------------------------------
-- State
-- ---------------------------------------------------------------
local state = {
    autoFarm      = false,
    speedEnabled  = false,
    speedValue    = 16,
    farmHeight    = 0,        -- offset from base Y (negative = below floor)
    autoReset     = false,
    coinsThisSession = 0,
    lastCoinCount = 0,
    resetPending  = false,
}

-- ---------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------
local function getCharacter()
    Character = LocalPlayer.Character
    if not Character then
        Character = LocalPlayer.CharacterAdded:Wait()
    end
    return Character
end

local function getHumanoid()
    local char = getCharacter()
    return char and char:FindFirstChildOfClass("Humanoid")
end

local function getRoot()
    local char = getCharacter()
    return char and (char:FindFirstChild("HumanoidRootPart") or char.PrimaryPart)
end

-- Coin counter: MM2 stores coins on the player's leaderstats ("Coins") or in a
-- "Coins" attribute depending on game version. We watch both.
local function readCoins()
    local ls = LocalPlayer:FindFirstChild("leaderstats")
    if ls then
        local c = ls:FindFirstChild("Coins") or ls:FindFirstChild("Coin") or ls:FindFirstChild("Money")
        if c and tonumber(c.Value) then
            return tonumber(c.Value)
        end
    end
    local attr = LocalPlayer:GetAttribute("Coins")
    if type(attr) == "number" then return attr end
    return nil
end

local function resetCharacter()
    local char = getCharacter()
    if not char then return end
    local humanoid = char:FindFirstChildOfClass("Humanoid")
    if humanoid then
        humanoid.Health = 0
    else
        char:BreakJoints()
    end
end

-- ---------------------------------------------------------------
-- Coin tracking loop (session delta)
-- ---------------------------------------------------------------
local function startCoinTracker()
    task.spawn(function()
        local initial = readCoins()
        state.lastCoinCount = initial or 0
        while true do
            task.wait(0.5)
            local now = readCoins()
            if now and now > state.lastCoinCount then
                state.coinsThisSession = state.coinsThisSession + (now - state.lastCoinCount)
                state.lastCoinCount = now
            end
        end
    end)
end

-- ---------------------------------------------------------------
-- Auto farm loop
-- ---------------------------------------------------------------
local function startAutoFarm()
    task.spawn(function()
        while state.autoFarm do
            local root = getRoot()
            local humanoid = getHumanoid()
            if root and humanoid then
                -- Move character to farm height; if farmHeight < 0, push below floor
                local targetY = root.Position.Y
                -- base ground Y is current Y when farmHeight==0; for negative offsets,
                -- we sink the character by setting CFrame directly.
                local pos = root.Position + Vector3.new(0, state.farmHeight, 0)
                root.CFrame = CFrame.new(pos)
                -- Ensure humanoid is alive and not resetting mid-teleport
                if humanoid.Health <= 0 then
                    task.wait(1)
                end
            end
            task.wait(0.25)
        end
    end)
end

-- ---------------------------------------------------------------
-- Speed loop
-- ---------------------------------------------------------------
local speedConn
local function applySpeed()
    if speedConn then
        speedConn:Disconnect()
        speedConn = nil
    end
    if not state.speedEnabled then return end
    speedConn = RunService.Heartbeat:Connect(function()
        local humanoid = getHumanoid()
        if humanoid then
            humanoid.WalkSpeed = state.speedValue
        end
    end)
end

-- ---------------------------------------------------------------
-- Auto-reset after coin collection
-- ---------------------------------------------------------------
local function watchReset()
    task.spawn(function()
        while true do
            task.wait(1)
            if state.autoReset and not state.resetPending then
                -- If the character's coin pickup happened or we detect a round end,
                -- reset. We use a simple heuristic: if no coins gained for 10s while
                -- farming, reset. Alternatively reset every 30s while farming.
            end
        end
    end)
end

-- ---------------------------------------------------------------
-- GUI construction
-- ---------------------------------------------------------------
local screenGui = Instance.new("ScreenGui")
screenGui.Name = "MM2AutoFarm"
screenGui.ResetOnSpawn = false
screenGui.Parent = LocalPlayer:WaitForChild("PlayerGui")

-- Floating movable button
local toggleBtn = Instance.new("TextButton")
toggleBtn.Name = "ToggleButton"
toggleBtn.Size = UDim2.new(0, 70, 0, 70)
toggleBtn.Position = UDim2.new(0, 20, 0, 200)
toggleBtn.BackgroundColor3 = Color3.fromRGB(35, 35, 35)
toggleBtn.BackgroundTransparency = 0.2
toggleBtn.Text = "MM2"
toggleBtn.TextColor3 = Color3.fromRGB(0, 255, 120)
toggleBtn.TextScaled = true
toggleBtn.Font = Enum.Font.GothamBold
toggleBtn.Active = true
toggleBtn.Draggable = true
toggleBtn.Parent = screenGui

-- Panel
local panel = Instance.new("Frame")
panel.Name = "Panel"
panel.Size = UDim2.new(0, 280, 0, 360)
panel.Position = UDim2.new(0.5, -140, 0.5, -180)
panel.BackgroundColor3 = Color3.fromRGB(20, 20, 20)
panel.BackgroundTransparency = 0.1
panel.BorderSizePixel = 0
panel.Visible = false
panel.Parent = screenGui

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, 0, 0, 36)
title.BackgroundColor3 = Color3.fromRGB(30, 30, 30)
title.Text = "MM2 AutoFarm"
title.TextColor3 = Color3.fromRGB(0, 255, 120)
title.Font = Enum.Font.GothamBold
title.TextScaled = true
title.Parent = panel

-- Auto farm toggle button
local function makeToggle(label, yPos)
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(0.9, 0, 0, 34)
    btn.Position = UDim2.new(0.05, 0, 0, yPos)
    btn.BackgroundColor3 = Color3.fromRGB(40, 40, 40)
    btn.Text = label .. ": OFF"
    btn.TextColor3 = Color3.fromRGB(200, 200, 200)
    btn.Font = Enum.Font.Gotham
    btn.TextScaled = true
    btn.Parent = panel
    return btn
end

local autoFarmBtn = makeToggle("Auto Farm", 44)
local speedBtn = makeToggle("Speed", 86)
local resetBtn = makeToggle("Auto Reset", 128)

-- Speed input
local speedLabel = Instance.new("TextLabel")
speedLabel.Size = UDim2.new(0.45, 0, 0, 24)
speedLabel.Position = UDim2.new(0.05, 0, 0, 170)
speedLabel.BackgroundTransparency = 1
speedLabel.Text = "Speed value:"
speedLabel.TextColor3 = Color3.fromRGB(200, 200, 200)
speedLabel.Font = Enum.Font.Gotham
speedLabel.TextScaled = true
speedLabel.Parent = panel

local speedBox = Instance.new("TextBox")
speedBox.Size = UDim2.new(0.45, 0, 0, 24)
speedBox.Position = UDim2.new(0.5, 0, 0, 170)
speedBox.BackgroundColor3 = Color3.fromRGB(40, 40, 40)
speedBox.Text = "16"
speedBox.TextColor3 = Color3.fromRGB(0, 255, 120)
speedBox.Font = Enum.Font.Gotham
speedBox.TextScaled = true
speedBox.Parent = panel

-- Farm height input
local heightLabel = Instance.new("TextLabel")
heightLabel.Size = UDim2.new(0.45, 0, 0, 24)
heightLabel.Position = UDim2.new(0.05, 0, 0, 204)
heightLabel.BackgroundTransparency = 1
heightLabel.Text = "Farm height:"
heightLabel.TextColor3 = Color3.fromRGB(200, 200, 200)
heightLabel.Font = Enum.Font.Gotham
heightLabel.TextScaled = true
heightLabel.Parent = panel

local heightBox = Instance.new("TextBox")
heightBox.Size = UDim2.new(0.45, 0, 0, 24)
heightBox.Position = UDim2.new(0.5, 0, 0, 204)
heightBox.BackgroundColor3 = Color3.fromRGB(40, 40, 40)
heightBox.Text = "0"
heightBox.TextColor3 = Color3.fromRGB(0, 255, 120)
heightBox.Font = Enum.Font.Gotham
heightBox.TextScaled = true
heightBox.Parent = panel

-- Stats label
local statsLabel = Instance.new("TextLabel")
statsLabel.Size = UDim2.new(0.9, 0, 0, 40)
statsLabel.Position = UDim2.new(0.05, 0, 0, 240)
statsLabel.BackgroundColor3 = Color3.fromRGB(30, 30, 30)
statsLabel.Text = "Coins this session: 0"
statsLabel.TextColor3 = Color3.fromRGB(0, 255, 120)
statsLabel.Font = Enum.Font.Gotham
statsLabel.TextScaled = true
statsLabel.Parent = panel

-- Reset button (clear session coins)
local clearBtn = Instance.new("TextButton")
clearBtn.Size = UDim2.new(0.9, 0, 0, 30)
clearBtn.Position = UDim2.new(0.05, 0, 0, 288)
clearBtn.BackgroundColor3 = Color3.fromRGB(60, 30, 30)
clearBtn.Text = "Reset session counter"
clearBtn.TextColor3 = Color3.fromRGB(255, 100, 100)
clearBtn.Font = Enum.Font.Gotham
clearBtn.TextScaled = true
clearBtn.Parent = panel

-- ---------------------------------------------------------------
-- GUI logic
-- ---------------------------------------------------------------
toggleBtn.MouseButton1Click:Connect(function()
    panel.Visible = not panel.Visible
end)

autoFarmBtn.MouseButton1Click:Connect(function()
    state.autoFarm = not state.autoFarm
    autoFarmBtn.Text = "Auto Farm: " .. (state.autoFarm and "ON" or "OFF")
    autoFarmBtn.TextColor3 = state.autoFarm and Color3.fromRGB(0, 255, 120) or Color3.fromRGB(200, 200, 200)
    if state.autoFarm then
        startAutoFarm()
    end
end)

speedBtn.MouseButton1Click:Connect(function()
    state.speedEnabled = not state.speedEnabled
    speedBtn.Text = "Speed: " .. (state.speedEnabled and "ON" or "OFF")
    speedBtn.TextColor3 = state.speedEnabled and Color3.fromRGB(0, 255, 120) or Color3.fromRGB(200, 200, 200)
    applySpeed()
end)

resetBtn.MouseButton1Click:Connect(function()
    state.autoReset = not state.autoReset
    resetBtn.Text = "Auto Reset: " .. (state.autoReset and "ON" or "OFF")
    resetBtn.TextColor3 = state.autoReset and Color3.fromRGB(0, 255, 120) or Color3.fromRGB(200, 200, 200)
end)

speedBox.FocusLost:Connect(function()
    local v = tonumber(speedBox.Text)
    if v and v > 0 and v <= 500 then
        state.speedValue = v
    else
        speedBox.Text = tostring(state.speedValue)
    end
end)

heightBox.FocusLost:Connect(function()
    local v = tonumber(heightBox.Text)
    if v then
        state.farmHeight = v
    else
        heightBox.Text = tostring(state.farmHeight)
    end
end)

clearBtn.MouseButton1Click:Connect(function()
    state.coinsThisSession = 0
    state.lastCoinCount = readCoins() or 0
    statsLabel.Text = "Coins this session: 0"
end)

-- Stats refresh loop
task.spawn(function()
    while true do
        task.wait(0.5)
        statsLabel.Text = "Coins this session: " .. tostring(state.coinsThisSession)
    end
end)

-- Auto-reset watcher: if farming and reset enabled, reset every 15s
task.spawn(function()
    while true do
        task.wait(1)
        if state.autoReset and state.autoFarm then
            task.wait(14)
            if state.autoReset and state.autoFarm then
                resetCharacter()
            end
        end
    end
end)

-- ---------------------------------------------------------------
-- Boot
-- ---------------------------------------------------------------
startCoinTracker()
applySpeed()

-- keep references alive
state._gui = screenGui
state._panel = panel
