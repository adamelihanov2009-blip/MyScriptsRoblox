-- Small mobile-friendly UI library (mouse + touch)
-- local Library = loadstring(game:HttpGet(URL))()
-- local window = Library.new({ title = "Name" })

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")

local Theme = {
	bg = Color3.fromRGB(22, 23, 25),
	surface = Color3.fromRGB(30, 32, 35),
	raised = Color3.fromRGB(40, 43, 47),
	line = Color3.fromRGB(236, 237, 238), -- used at high transparency
	text = Color3.fromRGB(236, 237, 238),
	secondary = Color3.fromRGB(166, 169, 174),
	muted = Color3.fromRGB(113, 117, 123),
	accent = Color3.fromRGB(124, 196, 232),
	danger = Color3.fromRGB(229, 115, 111),
}

local WIDTH = 280
local PADDING = 10
local GAP = 8
local HEADER = 44

local function new(class, props, parent)
	local obj = Instance.new(class)
	for key, value in pairs(props) do
		obj[key] = value
	end
	obj.Parent = parent
	return obj
end

local function corner(obj, radius)
	new("UICorner", { CornerRadius = UDim.new(0, radius) }, obj)
end

local function hairline(obj)
	new("UIStroke", {
		Color = Theme.line,
		Transparency = 0.91,
		Thickness = 1,
		ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
	}, obj)
end

local function tween(obj, props, time)
	TweenService:Create(obj, TweenInfo.new(time or 0.16, Enum.EasingStyle.Quint, Enum.EasingDirection.Out), props):Play()
end

local function label(parent, text, props)
	local base = {
		BackgroundTransparency = 1,
		Font = Enum.Font.GothamMedium,
		TextSize = 14,
		TextColor3 = Theme.text,
		TextXAlignment = Enum.TextXAlignment.Left,
		Text = text,
	}
	for key, value in pairs(props or {}) do
		base[key] = value
	end
	return new("TextLabel", base, parent)
end

local function button(parent, props)
	local base = { AutoButtonColor = false, BorderSizePixel = 0, Text = "", BackgroundColor3 = Theme.surface }
	for key, value in pairs(props or {}) do
		base[key] = value
	end
	return new("TextButton", base, parent)
end

local Library = { Theme = Theme }

function Library.new(options)
	local window = {}
	local connections = {}
	local refreshers = {}
	local animators = {}
	local alive = true

	local function connect(signal, fn)
		table.insert(connections, signal:Connect(fn))
	end

	local function refresh()
		for _, fn in ipairs(refreshers) do
			fn()
		end
	end

	local gui = new("ScreenGui", {
		Name = "TSBAutoFishMenu",
		ResetOnSpawn = false,
		DisplayOrder = 999,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
		IgnoreGuiInset = true,
	}, nil)
	local ok = pcall(function()
		gui.Parent = (type(gethui) == "function" and gethui()) or game:GetService("CoreGui")
	end)
	if not ok or not gui.Parent then
		gui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")
	end

	-- one drag handler for both mouse and touch; a tap without movement is a click
	local function draggable(handle, target, onClick)
		local active, start, origin, moved = nil, nil, nil, false
		connect(handle.InputBegan, function(input)
			local kind = input.UserInputType
			if active or (kind ~= Enum.UserInputType.MouseButton1 and kind ~= Enum.UserInputType.Touch) then
				return
			end
			active, start, origin, moved = input, input.Position, target.Position, false
		end)
		connect(UserInputService.InputChanged, function(input)
			if not active then
				return
			end
			local mouse = active.UserInputType == Enum.UserInputType.MouseButton1
				and input.UserInputType == Enum.UserInputType.MouseMovement
			if input ~= active and not mouse then
				return
			end
			local delta = input.Position - start
			if math.abs(delta.X) + math.abs(delta.Y) > 8 then
				moved = true
			end
			if moved then
				local screen = gui.AbsoluteSize
				local half = target.AbsoluteSize.Y / 2
				local x = screen.X * origin.X.Scale + origin.X.Offset + delta.X
				local y = screen.Y * origin.Y.Scale + origin.Y.Offset + delta.Y
				target.Position = UDim2.fromOffset(
					math.clamp(x, 40, math.max(40, screen.X - 40)),
					math.clamp(y, half, math.max(half, screen.Y + half - HEADER))
				)
			end
		end)
		connect(UserInputService.InputEnded, function(input)
			if active and (input == active or input.UserInputType == Enum.UserInputType.MouseButton1) then
				active = nil
				if onClick and not moved then
					onClick()
				end
			end
		end)
	end

	-- quiet hover, tiny press
	local function feel(obj, idle, hover)
		local scale = new("UIScale", {}, obj)
		connect(obj.MouseEnter, function()
			tween(obj, { BackgroundColor3 = hover })
		end)
		connect(obj.MouseLeave, function()
			tween(obj, { BackgroundColor3 = idle })
			tween(scale, { Scale = 1 })
		end)
		connect(obj.MouseButton1Down, function()
			tween(scale, { Scale = 0.975 }, 0.08)
		end)
		connect(obj.MouseButton1Up, function()
			tween(scale, { Scale = 1 })
		end)
	end

	-- Window ----------------------------------------------------------------
	local main = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(WIDTH, HEADER + PADDING),
		BackgroundColor3 = Theme.bg,
		BorderSizePixel = 0,
		Active = true,
	}, gui)
	corner(main, 16)
	hairline(main)
	local mainScale = new("UIScale", {}, main)

	local header = new("Frame", { Size = UDim2.new(1, 0, 0, HEADER), BackgroundTransparency = 1, Active = true }, main)
	label(header, options.title or "Menu", {
		Position = UDim2.fromOffset(PADDING + 4, 0),
		Size = UDim2.new(1, -60, 1, 0),
		Font = Enum.Font.GothamBold,
		TextSize = 15,
	})
	local hide = button(header, {
		Position = UDim2.new(1, -40, 0, 8),
		Size = UDim2.fromOffset(30, 28),
		BackgroundColor3 = Theme.bg,
	})
	corner(hide, 8)
	feel(hide, Theme.bg, Theme.raised)
	new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(12, 2),
		BackgroundColor3 = Theme.secondary,
		BorderSizePixel = 0,
	}, hide)

	-- Minimized pill: state dot + title
	local pill = button(gui, {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.new(0, 70, 0.4, 0),
		Size = UDim2.fromOffset(112, 40),
		BackgroundColor3 = Theme.bg,
		Visible = false,
	})
	corner(pill, 20)
	hairline(pill)
	local pillScale = new("UIScale", {}, pill)
	local pillDot = new("Frame", {
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.new(0, 16, 0.5, 0),
		Size = UDim2.fromOffset(8, 8),
		BackgroundColor3 = Theme.muted,
		BorderSizePixel = 0,
	}, pill)
	corner(pillDot, 4)
	label(pill, options.short or "Меню", { Position = UDim2.fromOffset(34, 0), Size = UDim2.new(1, -40, 1, 0) })

	local fitScale = 1
	local shown = true

	local function targetHeight()
		return main.Size.Y.Offset + 20
	end

	local function fit()
		local screen = gui.AbsoluteSize
		if screen.X > 0 and screen.Y > 0 then
			fitScale = math.min(1, screen.X / (WIDTH + 20), screen.Y / targetHeight())
			mainScale.Scale = fitScale
		end
	end
	connect(gui:GetPropertyChangedSignal("AbsoluteSize"), fit)

	local function show(visible)
		shown = visible
		if visible then
			pill.Visible = false
			main.Visible = true
			mainScale.Scale = fitScale * 0.92
			tween(mainScale, { Scale = fitScale }, 0.22)
		else
			tween(mainScale, { Scale = fitScale * 0.92 }, 0.1)
			task.delay(0.1, function()
				if alive and not shown then
					main.Visible = false
					pill.Visible = true
					pillScale.Scale = 0.85
					tween(pillScale, { Scale = 1 }, 0.2)
				end
			end)
		end
	end

	draggable(header, main)
	draggable(pill, pill, function()
		show(true)
	end)
	connect(hide.Activated, function()
		show(false)
	end)
	connect(UserInputService.InputBegan, function(input, processed)
		if not processed and input.KeyCode == Enum.KeyCode.RightShift then
			show(not shown)
		end
	end)

	-- Layout ----------------------------------------------------------------
	local offset = HEADER

	local function place(obj, height)
		obj.Position = UDim2.fromOffset(PADDING, offset)
		obj.Size = UDim2.new(1, -PADDING * 2, 0, height)
		offset += height + GAP
		main.Size = UDim2.fromOffset(WIDTH, offset - GAP + PADDING)
		fit()
	end

	-- Status card with a float on a water line.
	-- get() returns text, detail, mode ("off" | "cast" | "wait" | "nibble" | "reel")
	function window:status(get)
		local card = new("Frame", { BackgroundColor3 = Theme.surface, BorderSizePixel = 0, ClipsDescendants = true }, main)
		corner(card, 10)
		place(card, 64)

		local title = label(card, "", { Position = UDim2.fromOffset(14, 13), Size = UDim2.new(1, -90, 0, 20) })
		local detail = label(card, "", {
			Position = UDim2.fromOffset(14, 34),
			Size = UDim2.new(1, -90, 0, 16),
			Font = Enum.Font.Gotham,
			TextSize = 12,
			TextColor3 = Theme.secondary,
		})

		local water = new("Frame", {
			Position = UDim2.new(1, -62, 0, 38),
			Size = UDim2.fromOffset(48, 1),
			BackgroundColor3 = Theme.accent,
			BackgroundTransparency = 0.6,
			BorderSizePixel = 0,
		}, card)
		local float = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.new(1, -38, 0, 34),
			Size = UDim2.fromOffset(10, 14),
			BackgroundColor3 = Theme.muted,
			BorderSizePixel = 0,
		}, card)
		corner(float, 5)
		local stem = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 1),
			Position = UDim2.new(0.5, 0, 0, 0),
			Size = UDim2.fromOffset(2, 8),
			BackgroundColor3 = Theme.secondary,
			BorderSizePixel = 0,
		}, float)

		local mode = "off"
		local clock = 0
		table.insert(refreshers, function()
			local text, sub, nextMode = get()
			if text ~= title.Text then
				title.Text = text
				title.TextTransparency = 0.6
				tween(title, { TextTransparency = 0 }, 0.2)
			end
			detail.Text = sub
			if nextMode ~= mode then
				mode = nextMode
				local color = if mode == "off" then Theme.muted else Theme.accent
				tween(float, { BackgroundColor3 = color })
				tween(pillDot, { BackgroundColor3 = color })
				tween(water, { BackgroundTransparency = if mode == "off" then 0.85 else 0.6 })
				stem.Visible = mode ~= "off"
			end
		end)
		-- the float only moves when something is actually happening
		table.insert(animators, function(dt)
			clock += dt
			local y = 34
			if mode == "wait" then
				y += math.sin(clock * 2.2) * 2
			elseif mode == "nibble" then
				y += 7 + math.sin(clock * 22) * 2
			elseif mode == "reel" then
				y += 4 + math.sin(clock * 9) * 3
			end
			float.Position = UDim2.new(1, -38, 0, y)
		end)
		refresh()
	end

	-- rows: { { text, get, set }, ... } grouped in one card
	function window:toggles(rows)
		local card = new("Frame", { BackgroundColor3 = Theme.surface, BorderSizePixel = 0 }, main)
		corner(card, 10)
		place(card, #rows * 40)

		for index, row in ipairs(rows) do
			local text, get, set = row[1], row[2], row[3]
			local hit = button(card, {
				Position = UDim2.fromOffset(0, (index - 1) * 40),
				Size = UDim2.new(1, 0, 0, 40),
				BackgroundTransparency = 1,
			})
			if index > 1 then
				new("Frame", {
					Position = UDim2.fromOffset(14, 0),
					Size = UDim2.new(1, -28, 0, 1),
					BackgroundColor3 = Theme.line,
					BackgroundTransparency = 0.93,
					BorderSizePixel = 0,
				}, hit)
			end
			local name = label(hit, text, { Position = UDim2.fromOffset(14, 0), Size = UDim2.new(1, -72, 1, 0) })
			local track = new("Frame", {
				AnchorPoint = Vector2.new(1, 0.5),
				Position = UDim2.new(1, -12, 0.5, 0),
				Size = UDim2.fromOffset(36, 20),
				BackgroundColor3 = Theme.raised,
				BorderSizePixel = 0,
			}, hit)
			corner(track, 10)
			local knob = new("Frame", {
				Position = UDim2.fromOffset(3, 3),
				Size = UDim2.fromOffset(14, 14),
				BackgroundColor3 = Theme.secondary,
				BorderSizePixel = 0,
			}, track)
			corner(knob, 7)

			local state = nil
			table.insert(refreshers, function()
				local on = get()
				if on ~= state then
					state = on
					tween(track, { BackgroundColor3 = if on then Theme.accent else Theme.raised })
					tween(knob, {
						Position = UDim2.fromOffset(if on then 19 else 3, 3),
						BackgroundColor3 = if on then Theme.bg else Theme.secondary,
					}, 0.2)
					tween(name, { TextColor3 = if on then Theme.text else Theme.secondary })
				end
			end)
			connect(hit.Activated, function()
				set(not get())
				refresh()
			end)
		end
		refresh()
	end

	-- style: nil for a normal button, "quiet" for a small destructive text button
	function window:button(text, callback, style)
		local quiet = style == "quiet"
		local idle = if quiet then Theme.bg else Theme.raised
		local hit = button(main, {
			BackgroundColor3 = idle,
			Font = Enum.Font.GothamMedium,
			TextSize = if quiet then 12 else 14,
			TextColor3 = if quiet then Theme.danger else Theme.text,
			Text = text,
		})
		corner(hit, 10)
		place(hit, if quiet then 28 else 36)
		feel(hit, idle, if quiet then Theme.surface else Color3.fromRGB(50, 54, 59))
		connect(hit.Activated, callback)
	end

	function window:destroy()
		alive = false
		for _, connection in ipairs(connections) do
			connection:Disconnect()
		end
		table.clear(connections)
		table.clear(refreshers)
		table.clear(animators)
		gui:Destroy()
	end

	local elapsed = 0
	connect(RunService.Heartbeat, function(dt)
		for _, fn in ipairs(animators) do
			fn(dt)
		end
		elapsed += dt
		if elapsed >= 0.15 then
			elapsed = 0
			refresh()
		end
	end)

	fit()
	mainScale.Scale = fitScale * 0.92
	tween(mainScale, { Scale = fitScale }, 0.25)

	return window
end

return Library
