--!strict
-- TSB Auto Fisher Bot
-- Automatically hooks on nibble and plays the fishing reel minigame when you start fishing.
-- Re-running this script cleanly replaces the previous instance.

if type(_G.__TSBAutoFisherCleanup) == "function" then
	pcall(_G.__TSBAutoFisherCleanup)
end

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local LocalPlayer = Players.LocalPlayer
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")

local FishingFolder = ReplicatedStorage:WaitForChild("Fishing")
local Animations = require(FishingFolder:WaitForChild("Animations"))
local Cast = require(FishingFolder:WaitForChild("Cast"))
local Client = require(FishingFolder:WaitForChild("Client"))
local ConfigModule = require(FishingFolder:WaitForChild("Config"))
local Minigame = require(FishingFolder:WaitForChild("FishingMinigame"))

local CONFIG = {
	Enabled = true,
	AutoHook = true,
	HookDelay = 0.01, -- seconds to wait after nibble starts before hooking
	AutoReel = true,
	Lookahead = 0.13, -- seconds of velocity prediction for the reel bar
	Deadzone = 0.006,
	AutoApproach = false, -- automatically move to nearest valid shore spot when away from water
	MoveMode = "Smart", -- "Smart" (walk if <= 35 studs, else teleport), "Teleport", or "Walk"
	WalkThreshold = 35,
	AutoRecast = true, -- automatically trigger FishingPrompt (E) when idle near water
	RecastDelay = 0.85,
	FastMode = true, -- reduces AutoCast/CastDelay/ReelLock and uses 4.00s min-wait seed
	FastSeed = 3912, -- Config.biteWait(3912, 0) == 4.0009s (minimum possible in 4..12s)
	StealthMode = "Underground", -- "Off", "Shore" (safest shore), or "Underground" (hidden under shore/ice)
	AntiThreat = true, -- automatically relocate to safest spot if another player gets close
	ThreatRadius = 20,
	AntiKnockback = true, -- lock position against skill knockback/pulls & strip foreign velocity movers
	AntiAFK = true, -- prevent the 20 minute idle kick
	AfkSaver = false, -- AFK anti-lag: stop 3D rendering + cap FPS (nothing in the map is deleted)
	AfkFps = 15, -- FPS cap while the saver is on
	AfkReelFps = 60, -- FPS cap during the reel minigame, so the bot doesn't lose fish
	NormalFps = 60, -- FPS cap to restore if the executor can't report the current one
	WebhookUrl = "", -- Discord webhook; set it in the menu, never put it in this public file
	LogCatches = true,
	LogFails = true,
	AutoOpenPresent = true, -- automatically open caught presents via ChristmasShop.Fx
	StuckTimeout = 18, -- seconds without a new bite before moving to the next spot
	ReelTimeout = 45, -- seconds before a hung minigame counts as stuck
	Debug = false,
}

local function log(...)
	if CONFIG.Debug then
		print("[TSB-AutoFish]", ...)
	end
end

local state = {
	connections = {} :: { RBXScriptConnection },
	activeMinigame = nil :: any,
	nibbleHookedFor = nil :: any,
	nibbleAt = 0,
	lastPromptFire = 0,
	lastMoveAt = 0,
	lastOpenPresentAt = 0,
	idleSince = 0,
	lastM1RecoveryAt = 0,
	cachedShoreSpots = nil :: { { pos: Vector3, water: Vector3 } }?,
	prevHook = nil :: number?,
	prevFish = nil :: number?,
	hookVel = 0,
	fishVel = 0,
	originalPlay = nil :: ((any) -> boolean?)?,
	originalCast = nil :: ((...any) -> ...any)?,
	originalStumble = nil :: ((...any) -> ...any)?,
	originalNamecall = nil :: ((...any) -> ...any)?,
	origConfig = nil :: { AutoCast: number, CastDelay: number, ReelLock: number, ArcHeight: { number } }?,
	holdingPrompt = false,
	stealthPlatform = nil :: Part?,
	cachedUndergroundSpots = nil :: { { pos: Vector3, water: Vector3 } }?,
	anchorSpot = nil :: { pos: Vector3, water: Vector3 }?,
	goodSpot = nil :: any, -- last spot where a fish actually bit
	fails = {} :: { [any]: number },
	tryingSince = 0,
	busy = false, -- true while the unstick sequence runs
	unstickTries = 0,
	bites = 0,
	lastTryAt = 0,
}

local function cancelFishing()
	if state.activeMinigame then
		state.interrupted = true
	end
	pcall(Client.cancel)
end

local function setPressed(pressed: boolean)
	if Minigame.Pressed ~= pressed then
		Minigame.Pressed = pressed
	end
end

local function resetTracker()
	state.prevHook = nil
	state.prevFish = nil
	state.hookVel = 0
	state.fishVel = 0
	setPressed(false)
end

----------------------------------------------------------------
-- Discord webhook logs. Messages are queued and sent in the background, one every 2 s,
-- so the bot never waits for Discord and doesn't hit its rate limit.
----------------------------------------------------------------
local HttpService = game:GetService("HttpService")
local WEBHOOK_FILE = "TSBFisher/webhook.txt"
local httpRequest: any = request or http_request or (syn and syn.request)

local webhook = {
	queue = {} :: { any },
	sending = false,
	caught = 0,
	lost = 0,
}

local function isWebhookUrl(url: string): boolean
	for _, host in ipairs({ "discord.com", "discordapp.com", "ptb.discord.com", "canary.discord.com" }) do
		local prefix = "https://" .. host .. "/api/webhooks/"
		if string.sub(url, 1, #prefix) == prefix then
			return true
		end
	end
	return false
end

-- returns ok, HTTP status, seconds to wait if rate limited
local function postWebhook(title: string, color: number): (boolean, number, number)
	local ok, res = pcall(httpRequest, {
		Url = CONFIG.WebhookUrl,
		Method = "POST",
		Headers = { ["Content-Type"] = "application/json" },
		Body = HttpService:JSONEncode({
			username = "TSB Fisher",
			allowed_mentions = { parse = {} },
			embeds = {
				{
					title = title,
					color = color,
					description = string.format(
						"Игрок: ||%s||\nЗа сессию: поймано %d, сорвалось %d",
						LocalPlayer.Name,
						webhook.caught,
						webhook.lost
					),
					timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
				},
			},
		}),
	})
	if not ok or type(res) ~= "table" then
		return false, 0, 0
	end
	local code = tonumber(res.StatusCode) or 0
	return code >= 200 and code < 300, code, if code == 429 then 5 else 0
end

local function sendLog(title: string, color: number)
	if not httpRequest or not isWebhookUrl(CONFIG.WebhookUrl) then
		return
	end
	if #webhook.queue >= 20 then
		table.remove(webhook.queue, 1) -- drop the oldest instead of piling up
	end
	table.insert(webhook.queue, { title = title, color = color })
	if webhook.sending then
		return
	end
	webhook.sending = true
	task.spawn(function()
		while #webhook.queue > 0 do
			local item = table.remove(webhook.queue, 1)
			local ok, code, retryAfter = postWebhook(item.title, item.color)
			if retryAfter > 0 then
				table.insert(webhook.queue, 1, item)
				task.wait(retryAfter)
			else
				if not ok then
					warn("[TSB-AutoFish] Webhook error, HTTP " .. code)
				end
				task.wait(2)
			end
		end
		webhook.sending = false
	end)
end

-- result is what Minigame.Play returned: true = caught, false = lost
local function reportCatch(result: any)
	if state.interrupted then
		return -- we cancelled it ourselves (stuck or a player came close)
	end
	if result == true then
		webhook.caught += 1
		if CONFIG.LogCatches then
			sendLog("✅ Рыба поймана", 0x2ECC71)
		end
	elseif result == false then
		webhook.lost += 1
		if CONFIG.LogFails then
			sendLog("❌ Рыба сорвалась", 0xE74C3C)
		end
	else
		log("Unknown minigame result:", result)
	end
end

-- FastMode: tune client timings & force minimum 4.00s biteWait seed
local FishingRemote = FishingFolder:WaitForChild("FishingRemote")
state.origConfig = {
	AutoCast = ConfigModule.AutoCast,
	CastDelay = ConfigModule.CastDelay,
	ReelLock = ConfigModule.Minigame and ConfigModule.Minigame.ReelLock or 0.75,
	ArcHeight = ConfigModule.ArcHeight,
}
local function applyFastMode(on: boolean)
	local orig = state.origConfig :: any
	ConfigModule.AutoCast = if on then 0.05 else orig.AutoCast
	ConfigModule.CastDelay = if on then 0.05 else orig.CastDelay
	if ConfigModule.Minigame then
		ConfigModule.Minigame.ReelLock = if on then 0.05 else orig.ReelLock
	end
end
applyFastMode(CONFIG.FastMode)

local origCast = Cast.cast
state.originalCast = origCast
Cast.cast = function(key: any, target: any, seed: any, ...)
	if CONFIG.Enabled and CONFIG.FastMode and key == LocalPlayer then
		seed = CONFIG.FastSeed
	end
	local res = origCast(key, target, seed, ...)
	-- In Underground mode, drop bobber vertically onto the verified water target so it never collides
	-- with the roof/bank/ice chunks during client-side stepFly, while preserving exact flight timing.
	if CONFIG.Enabled and key == LocalPlayer and CONFIG.StealthMode == "Underground" then
		local st = Cast.state(LocalPlayer)
		if st and typeof(st.target) == "Vector3" then
			local dropStart = st.target + Vector3.new(0, 2, 0)
			st.from = dropStart
			st.pos = dropStart
			st.arc = 0
		end
	end
	return res
end

-- Prevent catch/fail stumble pushback from knocking the character off the stealth spot
local origStumble = Animations.stumble
state.originalStumble = origStumble
Animations.stumble = function(...)
	if CONFIG.Enabled and CONFIG.StealthMode ~= "Off" then
		return
	end
	return origStumble(...)
end

if type(hookmetamethod) == "function" then
	local oldNc
	oldNc = hookmetamethod(game, "__namecall", function(self: any, ...)
		local method = getnamecallmethod and getnamecallmethod() or ""
		if CONFIG.Enabled and CONFIG.FastMode and self == FishingRemote and method == "FireServer" then
			local args = { ... }
			if args[1] == "cast" and type(args[3]) == "number" then
				args[3] = CONFIG.FastSeed
				return oldNc(self, table.unpack(args))
			end
		end
		return oldNc(self, ...)
	end)
	state.originalNamecall = oldNc
end

-- Hook Minigame.Play so we always get the exact local minigame instance (ignoring other players' mirrored GUIs)
local origPlay = Minigame.Play
state.originalPlay = origPlay
Minigame.Play = function(self: any, ...)
	state.activeMinigame = self
	state.bites += 1
	state.interrupted = false
	resetTracker()
	log("Minigame started, HookSize =", self.Config and self.Config.HookSize, "Difficulty =", self.Config and self.Config.Difficulty)
	local ok, res = pcall(origPlay, self, ...)
	if state.activeMinigame == self then
		state.activeMinigame = nil
		resetTracker()
	end
	if not ok then
		error(res)
	end
	task.spawn(reportCatch, res)
	return res
end

local function findFallbackMinigameGui(): (GuiObject?, GuiObject?)
	for _, gui in ipairs(PlayerGui:GetChildren()) do
		if gui.Name == "FishingMinigame" and (gui:IsA("ScreenGui") or (gui:IsA("SurfaceGui") and gui.AlwaysOnTop)) then
			if gui.Enabled then
				local root = gui:FindFirstChild("Root")
				local bar = root and root:FindFirstChild("Bar")
				local track = bar and bar:FindFirstChild("Track")
				local hook = track and track:FindFirstChild("Hook")
				local fish = track and track:FindFirstChild("Fish")
				if hook and hook:IsA("GuiObject") and fish and fish:IsA("GuiObject") then
					return hook, fish
				end
			end
		end
	end
	return nil, nil
end

local function stepReel(dt: number)
	local hookObj: GuiObject? = nil
	local fishObj: GuiObject? = nil

	if state.activeMinigame then
		local mg = state.activeMinigame
		if not mg.Gui or not mg.Gui.Enabled then
			return
		end
		hookObj = mg.Hook
		fishObj = mg.Fish
	else
		hookObj, fishObj = findFallbackMinigameGui()
	end

	if not hookObj or not fishObj then
		return
	end

	-- In FishingMinigame:
	-- Hook has AnchorPoint (0, 1), Position = UDim2.fromScale(0, 1 - hookBottom), Size = UDim2.fromScale(1, hookSize)
	-- Fish has AnchorPoint (0.5, 0.5), Position = UDim2.fromScale(0.5, 1 - fishCenter)
	local hookSize = hookObj.Size.Y.Scale
	local hookBottom = 1 - hookObj.Position.Y.Scale
	local hookCenter = hookBottom + hookSize * 0.5
	local fishCenter = 1 - fishObj.Position.Y.Scale

	local safeDt = math.max(dt, 1 / 240)
	if state.prevHook ~= nil and state.prevFish ~= nil then
		local rawHookVel = (hookCenter - state.prevHook) / safeDt
		local rawFishVel = (fishCenter - state.prevFish) / safeDt
		local alpha = 1 - math.exp(-18 * safeDt)
		state.hookVel += (rawHookVel - state.hookVel) * alpha
		state.fishVel += (rawFishVel - state.fishVel) * alpha
	end
	state.prevHook = hookCenter
	state.prevFish = fishCenter

	local predictedFish = math.clamp(fishCenter + state.fishVel * CONFIG.Lookahead, 0.04, 0.96)
	local predictedHook = hookCenter + state.hookVel * CONFIG.Lookahead
	local err = predictedFish - predictedHook

	-- Edge clamping: avoid hugging extremes when fish is near boundaries
	if hookBottom <= 0.005 and fishCenter > hookCenter then
		setPressed(true)
	elseif (hookBottom + hookSize) >= 0.995 and fishCenter < hookCenter then
		setPressed(false)
	elseif err > CONFIG.Deadzone then
		setPressed(true)
	elseif err < -CONFIG.Deadzone then
		setPressed(false)
	end
end

local function collectShoreSpots(): { { pos: Vector3, water: Vector3 } }
	if state.cachedShoreSpots and #state.cachedShoreSpots > 0 then
		return state.cachedShoreSpots
	end
	local spots = {}
	local map = workspace:FindFirstChild("Map")
	local waterPart = CollectionService:GetTagged(ConfigModule.WaterTag or "FishingWater")[1]
	if not map or not waterPart or not waterPart:IsA("BasePart") then
		return spots
	end

	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Include
	rp.FilterDescendantsInstances = { map }
	rp.RespectCanCollide = true

	local halfX, halfZ = waterPart.Size.X / 2, waterPart.Size.Z / 2
	for i = 0, 23 do
		local angle = (i / 24) * math.tau
		local dir = Vector3.new(math.cos(angle), 0, math.sin(angle))
		local edgeOffset = Vector3.new(dir.X * (halfX + 5), 10, dir.Z * (halfZ + 5))
		local probe = (waterPart.CFrame * CFrame.new(edgeOffset)).Position
		local hit = workspace:Raycast(probe, Vector3.new(0, -30, 0), rp)
		if hit and not hit.Instance:HasTag(ConfigModule.WaterTag or "FishingWater") then
			local standPos = hit.Position + Vector3.new(0, 3, 0)
			local near = ConfigModule.waterNear(standPos)
			if near and not ConfigModule.inLake(standPos) then
				table.insert(spots, { pos = standPos, water = near })
			end
		end
	end

	state.cachedShoreSpots = spots
	return spots
end

local function collectUndergroundSpots(): { { pos: Vector3, water: Vector3 } }
	if state.cachedUndergroundSpots and #state.cachedUndergroundSpots > 0 then
		return state.cachedUndergroundSpots
	end
	local spots = {}
	local map = workspace:FindFirstChild("Map")
	local waterPart = CollectionService:GetTagged(ConfigModule.WaterTag or "FishingWater")[1]
	if not map or not waterPart or not waterPart:IsA("BasePart") then
		return spots
	end
	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Include
	rp.FilterDescendantsInstances = { map }
	rp.RespectCanCollide = true

	local op = OverlapParams.new()
	op.FilterType = Enum.RaycastFilterType.Include
	op.FilterDescendantsInstances = { map }

	local waterTopY = waterPart.Position.Y + waterPart.Size.Y * 0.5
	local standY = waterTopY - 3.6 -- ~431.9 (head ~434.4, well under 438+ opaque snow bank)
	local halfX, halfZ = waterPart.Size.X * 0.5, waterPart.Size.Z * 0.5
	for i = 0, 35 do
		local angle = (i / 36) * math.tau
		local dir = Vector3.new(math.cos(angle), 0, math.sin(angle))
		for _, extra in ipairs({ 3, 5, 8 }) do
			local edgeOffset = Vector3.new(dir.X * (halfX + extra), 0, dir.Z * (halfZ + extra))
			local worldEdge = (waterPart.CFrame * CFrame.new(edgeOffset)).Position
			local standPos = Vector3.new(worldEdge.X, standY, worldEdge.Z)
			local hit = workspace:Raycast(Vector3.new(standPos.X, waterTopY + 25, standPos.Z), Vector3.new(0, -35, 0), rp)
			if hit and not hit.Instance:HasTag(ConfigModule.WaterTag or "FishingWater") and hit.Instance.Transparency < 0.2 and hit.Position.Y > standPos.Y + 3.5 then
				local overlap = workspace:GetPartBoundsInBox(CFrame.new(standPos), Vector3.new(2, 4.5, 2), op)
				if #overlap == 0 then
					local near = ConfigModule.waterNear(standPos)
					if near and not ConfigModule.inLake(standPos) then
						local dirToWater = (Vector3.new(near.X, standPos.Y, near.Z) - standPos) * Vector3.new(1, 0, 1)
						if dirToWater.Magnitude > 0.01 then
							local unit = dirToWater.Unit
							local hasWaterTarget = false
							for _, d in ipairs({ 12, 18, 24, 30 }) do
								local aimHit = workspace:Raycast((standPos + unit * d) + Vector3.new(0, 6, 0), Vector3.new(0, -40, 0), rp)
								if aimHit and aimHit.Instance:HasTag(ConfigModule.WaterTag or "FishingWater") then
									hasWaterTarget = true
									break
								end
							end
							if hasWaterTarget then
								table.insert(spots, { pos = standPos, water = near })
								break
							end
						end
					end
				end
			end
		end
	end
	state.cachedUndergroundSpots = spots
	return spots
end

local function ensureStealthPlatform(standPos: Vector3)
	if not state.stealthPlatform or not state.stealthPlatform.Parent then
		local p = Instance.new("Part")
		p.Name = "TSBStealthPlatform"
		p.Anchored = true
		p.CanCollide = true
		p.Transparency = 1
		p.Size = Vector3.new(16, 4, 16)
		p.Parent = workspace
		state.stealthPlatform = p
	end
	-- Top surface at standPos.Y - 3.0 (4 studs thick so character cannot tunnel)
	(state.stealthPlatform :: Part).CFrame = CFrame.new(standPos.X, standPos.Y - 5.0, standPos.Z)
end

local function nearestThreatDist(pos: Vector3): number
	local minD = math.huge
	for _, plr in ipairs(Players:GetPlayers()) do
		if plr ~= LocalPlayer and plr.Character then
			local hrp = plr.Character:FindFirstChild("HumanoidRootPart")
			if hrp and hrp:IsA("BasePart") then
				local d = ((hrp.Position - pos) * Vector3.new(1, 0, 1)).Magnitude
				if d < minD then
					minD = d
				end
			end
		end
	end
	return minD
end

local function pickSafestSpot(spots: { { pos: Vector3, water: Vector3 } }, fallbackPos: Vector3): { pos: Vector3, water: Vector3 }?
	local bestSpot: { pos: Vector3, water: Vector3 }? = nil
	local bestScore = -math.huge
	for _, spot in ipairs(spots) do
		local threat = nearestThreatDist(spot.pos)
		local score = if threat == math.huge then -(spot.pos - fallbackPos).Magnitude else threat
		if score > bestScore then
			bestScore = score
			bestSpot = spot
		end
	end
	return bestSpot
end

local function promptPosition(prompt: any): Vector3?
	local parent = prompt.Parent
	if not parent then
		return nil
	elseif parent:IsA("Attachment") then
		return parent.WorldPosition
	elseif parent:IsA("BasePart") then
		return parent.Position
	elseif parent:IsA("Model") then
		return parent:GetPivot().Position
	end
	return nil
end

local function nearestPrompt(pos: Vector3): (any, number)
	local best: any, bestDist = nil, math.huge
	for _, prompt in ipairs(CollectionService:GetTagged(ConfigModule.PromptTag or "FishingPrompt")) do
		local at = promptPosition(prompt)
		local d = if at then (at - pos).Magnitude else 100000
		if prompt:IsA("ProximityPrompt") and prompt.Enabled and d < bestDist then
			best, bestDist = prompt, d
		end
	end
	return best, bestDist
end

local function promptDistance(pos: Vector3): number
	local prompt, d = nearestPrompt(pos)
	return if prompt then d else 0
end

-- lower score wins: proven spot, then closest to the prompt, failed spots last
local function chooseSpot(exclude: any): any
	local best: any, bestScore = nil, math.huge
	for _, spot in ipairs(collectUndergroundSpots()) do
		if spot ~= exclude and (not CONFIG.AntiThreat or nearestThreatDist(spot.pos) >= CONFIG.ThreatRadius) then
			local score = promptDistance(spot.pos) + (state.fails[spot] or 0) * 1000
			if spot == state.goodSpot then
				score -= 1500
			end
			if score < bestScore then
				best, bestScore = spot, score
			end
		end
	end
	return best
end

local function moveToSpot(spot: any, hrp: any)
	state.anchorSpot = spot
	ensureStealthPlatform(spot.pos)
	hrp.CFrame = CFrame.lookAt(spot.pos, Vector3.new(spot.water.X, spot.pos.Y, spot.water.Z))
	hrp.AssemblyLinearVelocity = Vector3.zero
	state.lastMoveAt = os.clock()
	state.lastPromptFire = os.clock()
	state.tryingSince = 0
end

-- the current spot doesn't work: remember that and try another one
local function switchSpot(hrp: any)
	local current: any = state.anchorSpot
	if current then
		state.fails[current] = (state.fails[current] or 0) + 1
	end
	cancelFishing() -- reset a possibly stuck cast
	local nextOne = chooseSpot(current) or current
	if nextOne then
		moveToSpot(nextOne, hrp)
		log("Switched spot, distance to prompt =", math.floor(promptDistance(nextOne.pos)))
	end
end

local function doSingleM1()
	local character = LocalPlayer.Character
	local comm = character and character:FindFirstChild("Communicate")
	if comm and comm:IsA("RemoteEvent") then
		-- phones send an extra Mobile flag with the punch
		local mobile = if game:GetService("UserInputService").TouchEnabled then true else nil
		comm:FireServer({ Goal = "LeftClick", Mobile = mobile })
		task.delay(0.15, function()
			if comm.Parent then
				comm:FireServer({ Goal = "LeftClickRelease", Mobile = mobile })
			end
		end)
	elseif type(mouse1click) == "function" then
		pcall(mouse1click)
	end
end

-- what fixes a stuck rod by hand: punch once, then summon the rod again
local function unstick(hrp: any)
	if state.busy then
		return
	end
	state.unstickTries += 1
	if state.unstickTries > 2 then
		-- two punches in a row didn't help: change the spot too
		state.unstickTries = 0
		switchSpot(hrp)
	end
	state.busy = true
	cancelFishing()
	print("[TSB-AutoFish] Stuck: M1, then rod again")
	task.spawn(function()
		task.wait(0.3)
		pcall(doSingleM1)
		task.wait(1.5) -- let the punch finish before summoning the rod
		state.tryingSince = 0
		state.lastPromptFire = 0
		state.busy = false
	end)
end

local function hasOpaqueRoof(pos: Vector3): boolean
	local map = workspace:FindFirstChild("Map")
	if not map then
		return true
	end
	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Include
	rp.FilterDescendantsInstances = { map }
	rp.RespectCanCollide = true
	local hit = workspace:Raycast(Vector3.new(pos.X, pos.Y + 25, pos.Z), Vector3.new(0, -25, 0), rp)
	return hit ~= nil
		and not hit.Instance:HasTag(ConfigModule.WaterTag or "FishingWater")
		and hit.Instance.Transparency < 0.2
		and hit.Position.Y > pos.Y + 3.5
end

local function stepAutoApproach(): boolean
	local stealthActive = CONFIG.StealthMode == "Underground" or CONFIG.StealthMode == "Shore"
	if not CONFIG.AutoApproach and not stealthActive then
		return false
	end
	local character = LocalPlayer.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not hrp or not hrp:IsA("BasePart") or not humanoid or humanoid.Health <= 0 then
		return true
	end
	if character:FindFirstChild("HoldingPresent") or character:FindFirstChild("Ragdoll") then
		return true
	end

	local near = ConfigModule.waterNear(hrp.Position)
	local inLake = ConfigModule.inLake(hrp.Position)
	local threatNearby = CONFIG.AntiThreat and nearestThreatDist(hrp.Position) < CONFIG.ThreatRadius

	if CONFIG.StealthMode == "Underground" then
		local waterPart = CollectionService:GetTagged(ConfigModule.WaterTag or "FishingWater")[1]
		local waterTopY = if waterPart and waterPart:IsA("BasePart") then (waterPart.Position.Y + waterPart.Size.Y * 0.5) else 435.5
		local fixedY = waterTopY - 3.6
		local anchored = state.anchorSpot ~= nil
			and ((hrp.Position - state.anchorSpot.pos) * Vector3.new(1, 0, 1)).Magnitude <= 1.5
		if anchored and near and not inLake and hasOpaqueRoof(hrp.Position) and math.abs(hrp.Position.Y - fixedY) <= 1.5 and not threatNearby then
			ensureStealthPlatform(Vector3.new(hrp.Position.X, fixedY, hrp.Position.Z))
			return false
		end
	elseif near and not inLake and not threatNearby then
		return false
	end

	local now = os.clock()
	if now - state.lastMoveAt < 0.8 then
		return true
	end
	state.lastMoveAt = now

	local spots = if CONFIG.StealthMode == "Underground" then collectUndergroundSpots() else collectShoreSpots()
	local bestSpot = if CONFIG.StealthMode == "Underground"
		then chooseSpot(nil)
		elseif (stealthActive or threatNearby) then pickSafestSpot(spots, hrp.Position)
		else nil

	if not bestSpot then
		local bestDist = math.huge
		for _, spot in ipairs(spots) do
			local d = (spot.pos - hrp.Position).Magnitude
			if d < bestDist then
				bestDist = d
				bestSpot = spot
			end
		end
	end
	if not bestSpot then
		return true
	end

	local dist = (bestSpot.pos - hrp.Position).Magnitude
	local useWalk = CONFIG.StealthMode ~= "Underground" and (CONFIG.MoveMode == "Walk" or (CONFIG.MoveMode == "Smart" and dist <= CONFIG.WalkThreshold))

	if useWalk then
		humanoid:MoveTo(bestSpot.pos)
		log("AutoApproach: walking to shore, dist =", math.floor(dist))
	else
		if CONFIG.StealthMode == "Underground" then
			state.anchorSpot = bestSpot
			ensureStealthPlatform(bestSpot.pos)
		end
		local lookTarget = Vector3.new(bestSpot.water.X, bestSpot.pos.Y, bestSpot.water.Z)
		hrp.CFrame = CFrame.lookAt(bestSpot.pos, lookTarget)
		hrp.AssemblyLinearVelocity = Vector3.zero
		log("Stealth/Approach: moved to spot, mode =", CONFIG.StealthMode)
	end

	return true
end

local function stepAutoRecast()
	if not CONFIG.AutoRecast or state.holdingPrompt or state.busy then
		return
	end
	if Cast.state(LocalPlayer) ~= nil then
		return
	end
	local now = os.clock()
	if now - state.lastPromptFire < CONFIG.RecastDelay then
		return
	end
	local character = LocalPlayer.Character
	local hrp: any = character and character:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return
	end
	local prompt = nearestPrompt(hrp.Position)
	if prompt then
		-- a pause in attempts (ragdoll, present, etc.) restarts the timer
		if state.tryingSince == 0 or now - state.lastTryAt > 3 then
			state.tryingSince = now
		end
		state.lastTryAt = now
		if now - state.tryingSince > 5 then
			unstick(hrp)
			return
		end
		state.lastPromptFire = now
		if type(fireproximityprompt) == "function" then
			pcall(fireproximityprompt, prompt)
			log("AutoRecast: fireproximityprompt")
		end
		-- Fallback: if fireproximityprompt didn't start a cast within 0.75s, use InputHoldBegin/End
		task.delay(0.75, function()
			if not CONFIG.Enabled or not CONFIG.AutoRecast or state.busy then
				return
			end
			if Cast.state(LocalPlayer) ~= nil then
				return
			end
			if prompt.Parent and prompt.Enabled and not state.holdingPrompt then
				state.holdingPrompt = true
				pcall(function()
					prompt:InputHoldBegin()
					task.wait((prompt.HoldDuration or 0.375) + 0.05)
					prompt:InputHoldEnd()
				end)
				state.holdingPrompt = false
				log("AutoRecast: InputHold fallback")
			end
		end)
	end
end

local function stepAutoOpenPresent()
	if not CONFIG.AutoOpenPresent then
		return
	end
	local character = LocalPlayer.Character
	if not character then
		return
	end
	if not character:FindFirstChild("HoldingPresent") and not character:FindFirstChild("ShopPresent") then
		return
	end
	local now = os.clock()
	if now - state.lastOpenPresentAt < 0.8 then
		return
	end
	local christmasShop = ReplicatedStorage:FindFirstChild("ChristmasShop")
	local fx = christmasShop and christmasShop:FindFirstChild("Fx")
	if fx and fx:IsA("RemoteEvent") then
		state.lastOpenPresentAt = now
		fx:FireServer("Open")
		log("AutoOpenPresent: fired Fx('Open')")
	end
end

local function stepAntiSkill(): boolean
	local character = LocalPlayer.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not hrp or not hrp:IsA("BasePart") or not humanoid or humanoid.Health <= 0 then
		return false
	end

	-- 1. Strip any skill knockback/pull movers & zero velocity
	if CONFIG.AntiKnockback and CONFIG.StealthMode == "Underground" then
		for _, child in ipairs(hrp:GetChildren()) do
			if child:IsA("BodyMover") or child:IsA("LinearVelocity") or child:IsA("VectorForce") or child:IsA("AlignPosition") then
				child:Destroy()
			end
		end
		if hrp.AssemblyLinearVelocity.Magnitude > 2 then
			hrp.AssemblyLinearVelocity = Vector3.zero
		end
		if hrp.AssemblyAngularVelocity.Magnitude > 1 then
			hrp.AssemblyAngularVelocity = Vector3.zero
		end
	end

	-- 2. Live threat evasion (works even mid-cast!)
	if CONFIG.AntiThreat and CONFIG.StealthMode == "Underground" and state.anchorSpot then
		local distToThreat = nearestThreatDist(state.anchorSpot.pos)
		if distToThreat < CONFIG.ThreatRadius then
			if Cast.state(LocalPlayer) ~= nil then
				cancelFishing()
			end
			local safeSpot: any = chooseSpot(nil)
			if safeSpot then
				state.anchorSpot = safeSpot
				ensureStealthPlatform(safeSpot.pos)
				local lookTarget = Vector3.new(safeSpot.water.X, safeSpot.pos.Y, safeSpot.water.Z)
				hrp.CFrame = CFrame.lookAt(safeSpot.pos, lookTarget)
				hrp.AssemblyLinearVelocity = Vector3.zero
				log("AntiThreat: relocated to safe spot")
				return false
			else
				-- All spots compromised: hide deep underground until area clears
				local evadePos = state.anchorSpot.pos + Vector3.new(0, -120, 0)
				ensureStealthPlatform(evadePos)
				hrp.CFrame = CFrame.new(evadePos) * hrp.CFrame.Rotation
				hrp.AssemblyLinearVelocity = Vector3.zero
				return true
			end
		end
	end

	-- 3. Hard anchor lock against pulls/knockbacks
	if CONFIG.AntiKnockback and CONFIG.StealthMode == "Underground" and state.anchorSpot then
		if (hrp.Position - state.anchorSpot.pos).Magnitude > 0.35 then
			ensureStealthPlatform(state.anchorSpot.pos)
			hrp.CFrame = CFrame.new(state.anchorSpot.pos) * hrp.CFrame.Rotation
			hrp.AssemblyLinearVelocity = Vector3.zero
		end
	end

	return false
end

local hbConn = RunService.RenderStepped:Connect(function(dt: number)
	if not CONFIG.Enabled then
		if state.anchorSpot then
			stepAntiSkill()
		end
		return
	end

	stepAutoOpenPresent()
	if stepAntiSkill() then
		state.idleSince = 0
		return
	end

	local castState = Cast.state(LocalPlayer)
	if not castState then
		state.nibbleHookedFor = nil
		if state.prevHook ~= nil then
			resetTracker()
		end
		local character = LocalPlayer.Character
		local holdingPresent = character and (character:FindFirstChild("HoldingPresent") or character:FindFirstChild("ShopPresent"))
		if holdingPresent then
			state.tryingSince = 0
		end
		if not stepAutoApproach() then
			stepAutoRecast()
		end
		return
	end

	state.idleSince = 0
	state.tryingSince = 0

	local phase = castState.phase

	if phase == "nibble" then
		if state.nibbleHookedFor ~= castState then
			state.nibbleHookedFor = castState
			state.nibbleAt = os.clock()
			log("Nibble detected!")
		elseif CONFIG.AutoHook and (os.clock() - state.nibbleAt) >= CONFIG.HookDelay then
			if castState.phase == "nibble" then
				log("Auto-hooking fish")
				Client.click(true)
				task.defer(Client.click, false)
			end
		end
	elseif phase == "bite" then
		state.nibbleHookedFor = nil
		if CONFIG.AutoReel then
			stepReel(dt)
		end
	else
		state.nibbleHookedFor = nil
		if state.prevHook ~= nil then
			resetTracker()
		end
	end
end)
table.insert(state.connections, hbConn)

-- Anti-AFK: Roblox fires Idled before kicking for inactivity
table.insert(state.connections, LocalPlayer.Idled:Connect(function()
	if CONFIG.AntiAFK then
		pcall(function()
			local VirtualUser = game:GetService("VirtualUser")
			VirtualUser:CaptureController()
			VirtualUser:ClickButton2(Vector2.new())
		end)
		log("AntiAFK: simulated input")
	end
end))

-- Watchdog: if stuck, cycle to the next spot
do
	local lastProgress = os.clock()
	local lastPhase: any = nil

	table.insert(state.connections, RunService.Heartbeat:Connect(function()
		local now = os.clock()
		local cast = Cast.state(LocalPlayer)
		local phase: any = if cast then cast.phase else nil
		if phase ~= lastPhase then
			lastPhase = phase
			if phase == "nibble" or phase == "bite" then
				lastProgress = now
				state.unstickTries = 0
				local anchor: any = state.anchorSpot
				if anchor then
					state.goodSpot = anchor
					state.fails[anchor] = nil
				end
			end
		end

		local character = LocalPlayer.Character
		local hrp = character and character:FindFirstChild("HumanoidRootPart")
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		local paused = state.busy or not CONFIG.Enabled or not CONFIG.AutoRecast
			or (CONFIG.StealthMode == "Off" and not CONFIG.AutoApproach)
			or not hrp or not humanoid or humanoid.Health <= 0
			or character:FindFirstChild("HoldingPresent") or character:FindFirstChild("ShopPresent")
			or character:FindFirstChild("Ragdoll")
			-- hiding deep underground from players: leave it alone
			or (state.anchorSpot and hrp.Position.Y < state.anchorSpot.pos.Y - 50)
		if paused then
			lastProgress = now
			return
		end

		local limit = if phase == "bite" then CONFIG.ReelTimeout else CONFIG.StuckTimeout
		if now - lastProgress < limit then
			return
		end
		lastProgress = now
		unstick(hrp)
	end))
end

-- Return to the shore before leaving the underground spot, so the character isn't left under the map
local function surface()
	local character = LocalPlayer.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	if hrp and hrp:IsA("BasePart") and state.anchorSpot then
		local best, bestDist = nil, math.huge
		for _, spot in ipairs(collectShoreSpots()) do
			local d = (spot.pos - hrp.Position).Magnitude
			if d < bestDist then
				best, bestDist = spot, d
			end
		end
		if not best then
			return -- no shore found: keep the platform so we don't fall
		end
		hrp.CFrame = CFrame.lookAt(best.pos, Vector3.new(best.water.X, best.pos.Y, best.water.Z))
		hrp.AssemblyLinearVelocity = Vector3.zero
	end
	state.anchorSpot = nil
	if state.stealthPlatform then
		state.stealthPlatform:Destroy()
		state.stealthPlatform = nil
	end
end

local function cancelCast()
	if Cast.state(LocalPlayer) ~= nil then
		cancelFishing()
	end
end

local function setEnabled(on: boolean)
	CONFIG.Enabled = on
	resetTracker()
	if on then
		state.lastMoveAt = 0
		state.idleSince = 0
	else
		cancelCast()
	end
end

local function setStealth(mode: string)
	if mode == CONFIG.StealthMode then
		return
	end
	cancelCast()
	if mode ~= "Underground" then
		surface()
	end
	CONFIG.StealthMode = mode
	state.lastMoveAt = 0
end

----------------------------------------------------------------
-- AFK anti-lag. It only switches rendering off and caps FPS: no textures or parts are
-- removed or changed (mass edits of the map cause a long freeze and can't be undone).
----------------------------------------------------------------
local saver = {
	gui = nil :: ScreenGui?,
	label = nil :: TextLabel?,
	previousFps = nil :: number?,
	appliedFps = nil :: number?,
	setToggle = nil :: ((boolean) -> ())?,
}

local function setFps(fps: number)
	if type(setfpscap) == "function" and saver.appliedFps ~= fps then
		saver.appliedFps = fps
		pcall(setfpscap, fps)
	end
end

local setSaver: (boolean) -> ()

local function createSaverScreen()
	local gui = Instance.new("ScreenGui")
	gui.Name = "TSBAfkSaver"
	gui.IgnoreGuiInset = true
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 1000000 -- above the game HUD, below our menu

	local back = Instance.new("Frame")
	back.Size = UDim2.fromScale(1, 1)
	back.BackgroundColor3 = Color3.fromRGB(8, 8, 12)
	back.BorderSizePixel = 0
	back.Active = true -- swallow accidental taps
	back.Parent = gui

	local label = Instance.new("TextLabel")
	label.AnchorPoint = Vector2.new(0.5, 0.5)
	label.Position = UDim2.fromScale(0.5, 0.45)
	label.Size = UDim2.new(0.9, 0, 0, 90)
	label.BackgroundTransparency = 1
	label.Font = Enum.Font.GothamMedium
	label.TextSize = 18
	label.TextColor3 = Color3.fromRGB(190, 190, 205)
	label.TextWrapped = true
	label.Text = "АФК-режим"
	label.Parent = back

	local button = Instance.new("TextButton")
	button.AnchorPoint = Vector2.new(0.5, 0.5)
	button.Position = UDim2.fromScale(0.5, 0.65)
	button.Size = UDim2.fromOffset(220, 46)
	button.BackgroundColor3 = Color3.fromRGB(45, 45, 60)
	button.Font = Enum.Font.GothamBold
	button.TextSize = 16
	button.TextColor3 = Color3.new(1, 1, 1)
	button.Text = "Вернуть картинку"
	button.Parent = back
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 10)
	corner.Parent = button
	button.Activated:Connect(function()
		setSaver(false)
	end)

	local parented = type(gethui) == "function" and pcall(function()
		gui.Parent = gethui()
	end)
	if not parented then
		gui.Parent = PlayerGui
	end
	saver.gui = gui
	saver.label = label
end

function setSaver(on: boolean)
	if on == (saver.gui ~= nil) then
		return
	end
	CONFIG.AfkSaver = on
	if on then
		if type(getfpscap) == "function" then
			local ok, cap = pcall(getfpscap)
			saver.previousFps = if ok and type(cap) == "number" and cap > 0 then cap else nil
		end
		createSaverScreen()
		pcall(RunService.Set3dRenderingEnabled, RunService, false)
		setFps(CONFIG.AfkFps)
	else
		pcall(RunService.Set3dRenderingEnabled, RunService, true)
		setFps(saver.previousFps or CONFIG.NormalFps)
		saver.appliedFps = nil
		if saver.gui then
			saver.gui:Destroy()
		end
		saver.gui = nil
		saver.label = nil
	end
	if saver.setToggle then
		saver.setToggle(on) -- keep the menu switch in sync
	end
end

table.insert(state.connections, RunService.Heartbeat:Connect(function()
	if not saver.gui then
		return
	end
	local cast = Cast.state(LocalPlayer)
	local reeling = cast ~= nil and (cast.phase == "nibble" or cast.phase == "bite")
	setFps(if reeling then CONFIG.AfkReelFps else CONFIG.AfkFps)
	if saver.label then
		saver.label.Text = "АФК-режим: 3D-графика выключена\nПоклёвок за сессию: " .. state.bites
	end
end))

local function cleanup()
	CONFIG.Enabled = false
	setSaver(false)
	table.clear(webhook.queue)
	if (state :: any).menu then
		(state :: any).menu:destroy()
		;(state :: any).menu = nil
	end
	for _, conn in ipairs(state.connections) do
		conn:Disconnect()
	end
	table.clear(state.connections)
	if state.originalPlay and Minigame.Play ~= state.originalPlay then
		Minigame.Play = state.originalPlay
	end
	if state.originalCast and Cast.cast ~= state.originalCast then
		Cast.cast = state.originalCast
	end
	if state.originalStumble and Animations.stumble ~= state.originalStumble then
		Animations.stumble = state.originalStumble
	end
	if state.originalNamecall and type(hookmetamethod) == "function" then
		pcall(hookmetamethod, game, "__namecall", state.originalNamecall)
	end
	if state.origConfig then
		ConfigModule.AutoCast = state.origConfig.AutoCast
		ConfigModule.CastDelay = state.origConfig.CastDelay
		ConfigModule.ArcHeight = state.origConfig.ArcHeight
		if ConfigModule.Minigame then
			ConfigModule.Minigame.ReelLock = state.origConfig.ReelLock
		end
	end
	if state.stealthPlatform then
		state.stealthPlatform:Destroy()
		state.stealthPlatform = nil
	end
	resetTracker()
	_G.TSBAutoFish = nil
	log("Cleaned up")
end

_G.__TSBAutoFisherCleanup = cleanup
_G.TSBAutoFish = {
	Config = CONFIG,
	Stop = cleanup,
	Toggle = function(val: boolean?)
		setEnabled(if val == nil then not CONFIG.Enabled else val)
		print("[TSB-AutoFish] Enabled =", CONFIG.Enabled)
		return CONFIG.Enabled
	end,
	SetAFK = function(val: boolean?)
		local on = if val == nil then not (CONFIG.AutoApproach and CONFIG.AutoRecast) else val
		CONFIG.AutoApproach = on
		CONFIG.AutoRecast = on
		if on then
			setEnabled(true)
		end
		print("[TSB-AutoFish] AFK Mode =", on)
		return on
	end,
	SetSaver = function(val: boolean?)
		setSaver(if val == nil then not CONFIG.AfkSaver else val)
		return CONFIG.AfkSaver
	end,
	SetStealth = function(mode: string)
		setStealth(mode)
		print("[TSB-AutoFish] StealthMode =", mode)
		return mode
	end,
}

----------------------------------------------------------------
-- Menu: WindUI library (MIT, github.com/Footagesus/WindUI)
-- pinned to a release so a new version can't silently replace what runs
----------------------------------------------------------------
local LIBRARY_URL = "https://github.com/Footagesus/WindUI/releases/download/1.6.66/main.lua"

local function buildMenu(WindUI: any)
	local window = WindUI:CreateWindow({
		Title = "TSB Fisher",
		Author = "авто-рыбалка",
		Icon = "fish",
		Folder = "TSBFisher",
		Theme = "Dark",
		Size = UDim2.fromOffset(580, 380),
		SideBarWidth = 170,
		Transparent = false,
		Acrylic = false, -- the blur effect costs FPS
		Resizable = false,
		ToggleKey = Enum.KeyCode.RightShift,
		OpenButton = {
			Title = "TSB Fisher",
			Enabled = true,
			Draggable = true,
			OnlyMobile = false,
		},
	})
	;(state :: any).menu = {
		destroy = function()
			saver.setToggle = nil
			window:Destroy()
		end,
	}
	-- WindUI draws behind everything by default; lift it above the AFK screen
	WindUI.ScreenGui.DisplayOrder = 1000001
	WindUI.DropdownGui.DisplayOrder = 1000002
	WindUI.NotificationGui.DisplayOrder = 1000003
	WindUI.TooltipGui.DisplayOrder = 1000004

	local fishing = window:Tab({ Title = "Рыбалка", Icon = "fish" })
	local afk = window:Tab({ Title = "АФК и лаги", Icon = "moon" })

	local status = fishing:Paragraph({ Title = "Статус", Desc = "..." })
	fishing:Toggle({ Title = "Авто-рыбалка", Value = CONFIG.Enabled, Callback = setEnabled })
	fishing:Toggle({
		Title = "Уходить от игроков",
		Desc = "Менять позицию, если кто-то подошёл близко",
		Value = CONFIG.AntiThreat,
		Callback = function(v)
			CONFIG.AntiThreat = v
		end,
	})
	fishing:Button({
		Title = "Сменить позицию",
		Callback = function()
			local character = LocalPlayer.Character
			local hrp = character and character:FindFirstChild("HumanoidRootPart")
			if hrp and CONFIG.Enabled then
				switchSpot(hrp)
			end
		end,
	})
	fishing:Button({
		Title = "Выгрузить и выйти на берег",
		Callback = function()
			surface()
			cleanup()
		end,
	})

	local hasCap = type(setfpscap) == "function"
	local saverToggle = afk:Toggle({
		Title = "АФК анти-лаг",
		Desc = if hasCap
			then "Выключает 3D-графику и ограничивает FPS. Текстуры не удаляются"
			else "Выключает 3D-графику (ограничить FPS этот экзекутор не умеет)",
		Value = CONFIG.AfkSaver,
		Callback = setSaver,
	})
	saver.setToggle = function(on: boolean)
		saverToggle:Set(on, false)
	end
	if hasCap then
		afk:Slider({
			Title = "FPS в АФК",
			Desc = "Меньше = меньше нагрев и расход батареи",
			Step = 1,
			Value = { Min = 5, Max = 30, Default = CONFIG.AfkFps },
			Callback = function(v)
				CONFIG.AfkFps = tonumber(v) or CONFIG.AfkFps
			end,
		})
	end
	afk:Toggle({
		Title = "Анти-АФК",
		Desc = "Не даёт Roblox кикнуть за бездействие",
		Value = CONFIG.AntiAFK,
		Callback = function(v)
			CONFIG.AntiAFK = v
		end,
	})

	local logs = window:Tab({ Title = "Discord", Icon = "bell" })
	local function notify(text: string)
		WindUI:Notify({ Title = "Discord", Content = text, Duration = 4 })
	end

	local saved = ""
	if type(isfile) == "function" then
		pcall(function()
			if isfile(WEBHOOK_FILE) then
				saved = readfile(WEBHOOK_FILE)
			end
		end)
	end
	logs:Input({
		Title = "Ссылка вебхука",
		Desc = "Никому не показывай: по ней можно писать в твой канал",
		Placeholder = "https://discord.com/api/webhooks/...",
		Value = saved,
		Callback = function(value: string)
			local url = (string.gsub(value, "%s", ""))
			if url ~= "" and not isWebhookUrl(url) then
				CONFIG.WebhookUrl = ""
				notify("Это не ссылка на вебхук Discord")
				return
			end
			CONFIG.WebhookUrl = url
			if type(writefile) == "function" then
				pcall(writefile, WEBHOOK_FILE, url)
			end
		end,
	})
	logs:Toggle({
		Title = "Писать об удачной рыбалке",
		Value = CONFIG.LogCatches,
		Callback = function(v)
			CONFIG.LogCatches = v
		end,
	})
	logs:Toggle({
		Title = "Писать о неудачной рыбалке",
		Value = CONFIG.LogFails,
		Callback = function(v)
			CONFIG.LogFails = v
		end,
	})
	logs:Button({
		Title = "Отправить тестовое сообщение",
		Callback = function()
			if not httpRequest then
				notify("Этот экзекутор не умеет отправлять запросы")
			elseif not isWebhookUrl(CONFIG.WebhookUrl) then
				notify("Сначала вставь ссылку и нажми Enter")
			else
				local ok, code = postWebhook("🔔 Проверка вебхука", 0x3498DB)
				notify(if ok then "Отправлено" else "Ошибка, HTTP " .. code)
			end
		end,
	})

	fishing:Select()

	local function statusText(): string
		if not CONFIG.Enabled then
			return "Выключено"
		end
		local cast = Cast.state(LocalPlayer)
		if state.busy then
			return "Перезапускаю удочку"
		elseif not cast then
			return "Забрасываю"
		elseif cast.phase == "nibble" then
			return "Клюёт"
		elseif cast.phase == "bite" then
			return "Вытягиваю"
		end
		return "Жду поклёвку"
	end

	local shown, elapsed = nil, 1
	table.insert(state.connections, RunService.Heartbeat:Connect(function(dt: number)
		elapsed += dt
		if elapsed < 0.25 then
			return
		end
		elapsed = 0
		local text = statusText() .. " · поклёвок: " .. state.bites
		if text ~= shown then
			shown = text
			status:SetDesc(text)
		end
	end))
end

-- the bot keeps working even if the menu fails to download
local menuOk, menuError = pcall(function()
	buildMenu(loadstring(game:HttpGet(LIBRARY_URL))())
end)
if not menuOk then
	warn("[TSB-AutoFish] Menu failed to load: " .. tostring(menuError))
end

print("[TSB-AutoFish] Loaded! StealthMode=" .. CONFIG.StealthMode .. " | AutoRecast + FastMode ON.")
