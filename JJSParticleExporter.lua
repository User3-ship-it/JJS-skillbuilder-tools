--!nocheck
-- JJS Particle Exporter: selected ParticleEmitters -> Jujutsu Shenanigans Skill Builder code.
-- Code format: JSON -> Zstandard -> base64 (the same thing the game exports).

local HttpService = game:GetService("HttpService")
local EncodingService = game:GetService("EncodingService")

local Core = {}

local MAX_KEYS = 20

local function num(x)
	if x ~= x or x == math.huge or x == -math.huge then return "0" end
	local s = string.format("%.4f", x):gsub("0+$", ""):gsub("%.$", "")
	return s == "-0" and "0" or s
end
local function list(...)
	local t = { ... }
	for i, v in t do t[i] = num(v) end
	return table.concat(t, ", ")
end
local function round(x) return tonumber(num(x)) end

-- JJS spaces sequence values evenly, Roblox does not. Use the fewest evenly
-- spaced samples that still match the original curve.
local function resample(keys, lerp, dist, tolerance)
	local function at(t)
		if t <= keys[1].Time then return keys[1].Value end
		for i = 2, #keys do
			local a, b = keys[i - 1], keys[i]
			if t <= b.Time then
				local span = b.Time - a.Time
				return span <= 0 and b.Value or lerp(a.Value, b.Value, (t - a.Time) / span)
			end
		end
		return keys[#keys].Value
	end
	local flat = true
	for _, k in keys do if dist(k.Value, keys[1].Value) > 1e-4 then flat = false end end
	if flat then return { keys[1].Value } end
	local best, bestErr
	for n = 2, MAX_KEYS do
		local samples, err = {}, 0
		for i = 1, n do samples[i] = at((i - 1) / (n - 1)) end
		local function check(t)
			local x = t * (n - 1)
			local i = math.min(math.floor(x), n - 2)
			err = math.max(err, dist(lerp(samples[i + 1], samples[i + 2], x - i), at(t)))
		end
		for i = 0, 60 do check(i / 60) end
		for _, k in keys do check(k.Time) end
		if not best or err < bestErr - 1e-6 then best, bestErr = samples, err end
		if err <= tolerance then break end
	end
	return best
end

local function numberSequence(seq)
	local lo, hi, envelope = math.huge, -math.huge, false
	for _, k in seq.Keypoints do
		lo, hi = math.min(lo, k.Value), math.max(hi, k.Value)
		if k.Envelope > 0 then envelope = true end
	end
	local v = resample(seq.Keypoints, function(a, b, t) return a + (b - a) * t end,
		function(a, b) return math.abs(a - b) end, math.max((hi - lo) * 0.02, 1e-4))
	return list(table.unpack(v)), envelope
end

local function colorSequence(seq)
	local v = resample(seq.Keypoints, function(a, b, t) return a:Lerp(b, t) end, function(a, b)
		return math.max(math.abs(a.R - b.R), math.abs(a.G - b.G), math.abs(a.B - b.B))
	end, 0.02)
	local out = {}
	for i, c in v do
		out[i] = string.format("%d,%d,%d", math.round(c.R * 255), math.round(c.G * 255), math.round(c.B * 255))
	end
	return table.concat(out, " ")
end

function Core.textureId(content)
	content = tostring(content or "")
	return tonumber(content:match("rbxassetid://(%d+)") or content:match("[?&]id=(%d+)") or content:match("^%s*(%d+)%s*$"))
end

-- World CFrame of whatever holds the emitter, plus its size when it is a part.
local function holderOf(emitter)
	local h = emitter.Parent
	if not h then return CFrame.identity, nil end
	if h:IsA("BasePart") then return h.CFrame, h.Size end
	if h:IsA("Attachment") then return h.WorldCFrame, nil end
	return CFrame.identity, nil
end

-- JJS has no rotation field, so turn a rotation into the closest 90 degree one.
local function snapAxes(cf)
	local used, map = {}, {}
	local axes = { cf.RightVector, cf.UpVector, -cf.LookVector }
	local order = { 1, 2, 3 }
	local function peak(v) return math.max(math.abs(v.X), math.abs(v.Y), math.abs(v.Z)) end
	table.sort(order, function(a, b) return peak(axes[a]) > peak(axes[b]) end)
	local off = 0
	for _, i in order do
		local c, best = { axes[i].X, axes[i].Y, axes[i].Z }, nil
		for a = 1, 3 do
			if not used[a] and (not best or math.abs(c[a]) > math.abs(c[best])) then best = a end
		end
		used[best] = true
		map[i] = { axis = best, sign = c[best] < 0 and -1 or 1 }
		off = math.max(off, math.deg(math.acos(math.clamp(math.abs(c[best]), 0, 1))))
	end
	return map, off
end

local FACES = { [1] = { [1] = "Right", [-1] = "Left" }, [2] = { [1] = "Top", [-1] = "Bottom" }, [3] = { [1] = "Back", [-1] = "Front" } }

function Core.collect(instances)
	local seen, out = {}, {}
	local function add(x)
		if x:IsA("ParticleEmitter") and not seen[x] then
			seen[x] = true
			table.insert(out, x)
		end
	end
	for _, inst in instances do
		add(inst)
		for _, d in inst:GetDescendants() do add(d) end
	end
	return out
end

-- Rig root if the effect sits on a character, otherwise the middle of the effect.
function Core.origin(emitters)
	for _, e in emitters do
		local m = e:FindFirstAncestorWhichIsA("Model")
		while m do
			local root = m:FindFirstChild("HumanoidRootPart")
			if root and root:IsA("BasePart") then return root.CFrame, "HumanoidRootPart" end
			m = m:FindFirstAncestorWhichIsA("Model")
		end
	end
	local lo, hi
	for _, e in emitters do
		local p = holderOf(e).Position
		lo, hi = lo and lo:Min(p) or p, hi and hi:Max(p) or p
	end
	return CFrame.new(lo and (lo + hi) / 2 or Vector3.zero), "centre of the effect"
end

function Core.timing(e, opt)
	local count, dur = tonumber(e:GetAttribute("EmitCount")), tonumber(e:GetAttribute("EmitDuration"))
	local delay = math.max(tonumber(e:GetAttribute("EmitDelay")) or 0, 0)
	if dur and dur > 0 then return "rate", count or 0, dur, delay end
	if count and count > 0 then return "burst", count, 0, delay end
	if opt.mode == "BURST" then return "burst", opt.burst, 0, delay end
	if opt.mode == "RATE" or (e.Enabled and e.Rate > 0) then return "rate", opt.burst, opt.duration, delay end
	return "burst", opt.burst, 0, delay
end

function Core.node(e, origin, opt, warn)
	local cf, partSize = holderOf(e)
	local rel = origin:ToObjectSpace(cf)
	local map, off = snapAxes(rel)
	local face = ({ Right = { 1, 1 }, Left = { 1, -1 }, Top = { 2, 1 }, Bottom = { 2, -1 }, Back = { 3, 1 }, Front = { 3, -1 } })[e.EmissionDirection.Name]
	local m = map[face[1]]
	local direction = FACES[m.axis][m.sign * face[2]]
	if off > 10 then warn(e, "is rotated, and JJS has no rotation setting, so it was snapped to the nearest side") end

	local size = Vector3.zero
	if partSize then
		local s, src = { 0, 0, 0 }, { partSize.X, partSize.Y, partSize.Z }
		for i = 1, 3 do s[map[i].axis] = src[i] end
		size = Vector3.new(s[1], s[2], s[3])
	end

	local p = opt.keepOffsets and rel.Position or Vector3.zero
	if opt.gameAxes then p = Vector3.new(-p.X, p.Y, -p.Z) end
	p += opt.offset

	local texture = Core.textureId(e.Texture)
	if not texture then warn(e, "has no uploaded texture ID, so its texture is set to 0") end

	local flip, frames = "0, 0", { Grid2x2 = 2, Grid4x4 = 4, Grid8x8 = 8 }
	local layout = e.FlipbookLayout.Name
	if frames[layout] then
		flip = list(frames[layout], frames[layout])
	elseif layout ~= "None" then
		local ok, x, y = pcall(function() return e.FlipbookSizeX, e.FlipbookSizeY end)
		if ok then flip = list(x, y) else warn(e, "uses a flipbook grid that could not be read") end
	end

	local sizeSeq, env1 = numberSequence(e.Size)
	local transSeq, env2 = numberSequence(e.Transparency)
	local squashSeq, env3 = numberSequence(e.Squash)
	if env1 or env2 or env3 then warn(e, "uses random size/transparency ranges (envelopes), which JJS does not have") end
	if e.VelocityInheritance ~= 0 then warn(e, "uses VelocityInheritance, which JJS does not have") end

	-- JJS has no TimeScale, so bake it into everything that depends on time.
	local ts = e.TimeScale
	if ts <= 0 then ts = 1 end
	local mode, count, duration = Core.timing(e, opt)
	local a = e.Acceleration * ts * ts

	return {
		K_NAME = "PARTICLE",
		["BODY PART"] = opt.bodyPart,
		["PART SIZE"] = list(size.X, size.Y, size.Z),
		POSITION = list(p.X, p.Y, p.Z),
		TEXTURE = texture or 0,
		["EMIT COUNT"] = math.max(math.round(count), 0),
		RATE = round(e.Rate * ts),
		DURATION = mode == "rate" and round(duration) or 0,
		COLOR = colorSequence(e.Color),
		SIZE = sizeSeq,
		TRANSPARENCY = transSeq,
		SQUASH = squashSeq,
		LIFETIME = list(e.Lifetime.Min / ts, e.Lifetime.Max / ts),
		SPEED = list(e.Speed.Min * ts, e.Speed.Max * ts),
		ROTATION = list(e.Rotation.Min, e.Rotation.Max),
		["ROT SPEED"] = list(e.RotSpeed.Min * ts, e.RotSpeed.Max * ts),
		ACCELERATION = list(a.X, a.Y, a.Z),
		DRAG = round(e.Drag * ts),
		["LIGHT EMISSION"] = round(e.LightEmission),
		["LIGHT INFLUENCE"] = round(e.LightInfluence),
		BRIGHTNESS = round(e.Brightness),
		ZOFFSET = round(e.ZOffset),
		["SPREAD ANGLE"] = list(e.SpreadAngle.X, e.SpreadAngle.Y, 0),
		["LOCK TO PART"] = e.LockedToPart,
		["ORIENTATION TYPE"] = e.Orientation.Name,
		["EMISSION DIRECTION"] = direction,
		["FLIPBOOK SIZE"] = flip,
		["FLIPBOOK MODE"] = e.FlipbookMode.Name,
		["FLIPBOOK FRAMERATE"] = list(e.FlipbookFramerate.Min * ts, e.FlipbookFramerate.Max * ts),
		SHAPE = e.Shape.Name,
		["SHAPE INOUT"] = e.ShapeInOut.Name,
		["SHAPE PARTIAL"] = round(e.ShapePartial),
		["LAST HIT"] = -1,
		["CLIENT SIDED"] = false,
		["RUN ON SERVER"] = false,
		CANCEL = false,
		["CANCEL ON INTERRUPT"] = false,
	}
end

function Core.encode(value)
	local raw = buffer.fromstring(HttpService:JSONEncode(value))
	local packed = EncodingService:CompressBuffer(raw, Enum.CompressionAlgorithm.Zstd, 9)
	return buffer.tostring(EncodingService:Base64Encode(packed))
end

function Core.build(emitters, opt)
	local warnings, items = {}, {}
	local function warn(e, text) table.insert(warnings, e.Name .. " " .. text .. ".") end
	local origin, originName = Core.origin(emitters)
	for i, e in emitters do
		local _, _, _, delay = Core.timing(e, opt)
		table.insert(items, { delay = delay, order = i, node = Core.node(e, origin, opt, warn) })
	end
	table.sort(items, function(a, b)
		if a.delay == b.delay then return a.order < b.order end
		return a.delay < b.delay
	end)
	local line, now = {}, 0
	for _, it in items do
		if it.delay - now > 0.001 then
			table.insert(line, { K_NAME = "WAIT", TIME = round(it.delay - now) })
			now = it.delay
		end
		table.insert(line, it.node)
	end
	local moveset = { {
		ADD = false, K_NAME = "SKILL", NAME = opt.name, KEY = opt.key, ["TOOL TIP"] = "", COOLDOWN = opt.cooldown,
		DATA = HttpService:JSONEncode({ Line = line, Version = 2, Req = {}, Prop = {} }),
	} }
	return Core.encode(moveset), warnings, originName, moveset
end

Core.defaults = {
	name = "Particles", key = 1, cooldown = 0, bodyPart = "HumanoidRootPart", mode = "AUTO",
	burst = 10, duration = 1, keepOffsets = true, gameAxes = true, offset = Vector3.zero, font = "Marker", sounds = true, motion = true,
}

if not plugin then return Core end

---------------------------------------------------------------------- UI

local Selection = game:GetService("Selection")
local TweenService = game:GetService("TweenService")
local SoundService = game:GetService("SoundService")
local VERSION = "1.1.0"
local INK, CYAN = Color3.new(0, 0, 0), Color3.fromRGB(85, 245, 255)
local C = {
	panel = Color3.fromRGB(96, 94, 92), strip = Color3.fromRGB(222, 221, 220), row = Color3.fromRGB(219, 218, 217),
	on = Color3.fromRGB(162, 245, 111), onKnob = Color3.fromRGB(169, 255, 192), off = Color3.fromRGB(244, 114, 114), offKnob = Color3.fromRGB(86, 0, 0),
	wait = Color3.new(1, 1, 1), skill = Color3.fromRGB(255, 138, 138), special = Color3.fromRGB(255, 173, 125),
	anim = Color3.fromRGB(255, 255, 127), sound = Color3.fromRGB(188, 255, 112), velo = Color3.fromRGB(0, 255, 133),
	connect = Color3.fromRGB(90, 135, 255), hitbox = Color3.fromRGB(131, 82, 255), branch = Color3.fromRGB(231, 111, 255),
	state = Color3.fromRGB(53, 180, 244), visual = Color3.fromRGB(255, 90, 157), particle = Color3.fromRGB(239, 168, 241),
	green = Color3.fromRGB(71, 155, 89), blue = Color3.fromRGB(72, 113, 154), red = Color3.fromRGB(255, 108, 108),
}
local FONTS = { Marker = Enum.Font.PermanentMarker, Hand = Enum.Font.PatrickHand }
local FONT
local SMALL = Font.fromEnum(Enum.Font.PatrickHand)

local opt = table.clone(Core.defaults)
local saved = plugin:GetSetting("JJSParticleExporter")
if type(saved) == "table" then
	for k, v in saved do if k ~= "offset" and type(opt[k]) == type(v) then opt[k] = v end end
end
local function setFont() FONT = Font.fromEnum(FONTS[opt.font] or FONTS.Marker) end
setFont()
local function save()
	local t = table.clone(opt)
	t.offset = nil
	plugin:SetSetting("JJSParticleExporter", t)
end

local toolbar = plugin:CreateToolbar("JJS Tools")
local button = toolbar:CreateButton("JJSParticleExporter", "Turn selected particles into a JJS moveset code", "rbxasset://textures/particles/sparkles_main.dds", "JJS Particles")
button.ClickableWhenViewportHidden = true
local widget = plugin:CreateDockWidgetPluginGui("JJSParticleExporter", DockWidgetPluginGuiInfo.new(Enum.InitialDockState.Float, false, false, 600, 520, 400, 340))
widget.Title = "JJS Particle Exporter"
widget.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

local function make(class, props, parent)
	local x = Instance.new(class)
	if x:IsA("GuiObject") then x.BorderSizePixel = 0 end
	for k, v in props do x[k] = v end
	x.Parent = parent
	return x
end
local function text(class, props, parent)
	local base = { FontFace = FONT, TextColor3 = INK, TextSize = 21, BackgroundTransparency = 1 }
	for k, v in props do base[k] = v end
	return make(class, base, parent)
end
local function outline(x, w, color) return make("UIStroke", { Color = color or INK, Thickness = w or 2, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, x) end
local function round_(x) make("UICorner", { CornerRadius = UDim.new(0.5, 0) }, x) end

-- Sounds that ship with Studio, so nothing is copied from the game.
local SOUNDS = {
	hover = { "clickfast.wav", 0.05, 1.9 }, click = { "clickfast.wav", 0.35, 1.1 }, tab = { "switch.wav", 0.25, 1.5 },
	on = { "switch.wav", 0.35, 1.25 }, off = { "switch.wav", 0.35, 0.85 }, ok = { "electronicpingshort.wav", 0.2, 1.2 }, bad = { "bass.wav", 0.3, 0.8 },
}
local soundPool = {}
local function sfx(name)
	if not opt.sounds then return end
	pcall(function()
		local s = soundPool[name]
		if not s then
			local d = SOUNDS[name]
			s = make("Sound", { SoundId = "rbxasset://sounds/" .. d[1], Volume = d[2], PlaybackSpeed = d[3] }, widget)
			soundPool[name] = s
		end
		SoundService:PlayLocalSound(s)
	end)
end
local function tween(x, time, goal, style)
	if not opt.motion then
		for k, v in goal do x[k] = v end
		return
	end
	TweenService:Create(x, TweenInfo.new(time, style or Enum.EasingStyle.Quad, Enum.EasingDirection.Out), goal):Play()
end
-- Grows on hover, squeezes on press.
local function lively(b, quiet)
	local scale = make("UIScale", {}, b)
	b.MouseEnter:Connect(function() sfx("hover") if not quiet then tween(scale, 0.12, { Scale = 1.04 }) end end)
	b.MouseLeave:Connect(function() tween(scale, 0.12, { Scale = 1 }) end)
	b.MouseButton1Down:Connect(function() tween(scale, 0.06, { Scale = 0.93 }) end)
	b.MouseButton1Up:Connect(function() tween(scale, 0.25, { Scale = 1 }, Enum.EasingStyle.Back) end)
end

local bg = make("Frame", { Size = UDim2.fromScale(1, 1), BackgroundColor3 = C.panel }, widget)
local strip = make("Frame", { Size = UDim2.new(1, 0, 0, 42), BackgroundColor3 = C.strip }, bg)
make("Frame", { Size = UDim2.new(1, 0, 0, 2), Position = UDim2.new(0, 0, 1, 0), BackgroundColor3 = Color3.fromRGB(45, 44, 43) }, strip)
local TABS = { "Home", "Particles", "Settings", "Code", "Updates" }
local HOME = UDim2.fromOffset(12, 54)
local pages, tabs, current = {}, {}, nil
local line = make("Frame", { Size = UDim2.new(1 / #TABS, 0, 0, 4), Position = UDim2.new(0, 0, 1, -4), BackgroundColor3 = CYAN, ZIndex = 3 }, strip)
local buttons = {}
local function show(name)
	if current == name then return end
	current = name
	for i, k in TABS do
		pages[k].Visible = k == name
		tabs[k].TextTransparency = k == name and 0 or 0.4
		if k == name then tween(line, 0.28, { Position = UDim2.new((i - 1) / #TABS, 0, 1, -4) }, Enum.EasingStyle.Back) end
	end
	local work = name == "Particles" or name == "Settings" or name == "Code"
	for _, b in buttons do b.Visible = work end
	local page = pages[name]
	page.Size = UDim2.new(1, -24, 1, work and -116 or -64)
	page.Position = HOME + UDim2.fromOffset(0, 14)
	tween(page, 0.25, { Position = HOME })
end
for i, name in TABS do
	local b = text("TextButton", { Text = name, TextScaled = true, Size = UDim2.new(1 / #TABS, -8, 1, -8), AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.new((i - 0.5) / #TABS, 0, 0.5, -2) }, strip)
	make("UITextSizeConstraint", { MaxTextSize = 24, MinTextSize = 11 }, b)
	tabs[name] = b
	pages[name] = make("Frame", { Name = name, BackgroundTransparency = 1, Position = HOME, Size = UDim2.new(1, -24, 1, -116), Visible = false }, bg)
	lively(b, true)
	b.Activated:Connect(function() sfx("tab") show(name) end)
end

local function scroller(parent)
	local s = make("ScrollingFrame", {
		BackgroundTransparency = 1, Size = UDim2.fromScale(1, 1), CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollBarThickness = 7, ScrollBarImageColor3 = Color3.fromRGB(45, 44, 43), VerticalScrollBarInset = Enum.ScrollBarInset.ScrollBar,
	}, parent)
	make("UIListLayout", { Padding = UDim.new(0, 8), SortOrder = Enum.SortOrder.LayoutOrder }, s)
	make("UIPadding", { PaddingTop = UDim.new(0, 2), PaddingLeft = UDim.new(0, 2), PaddingRight = UDim.new(0, 8), PaddingBottom = UDim.new(0, 4) }, s)
	return s
end

local function squareButton(x, color, label, width, fn)
	local b = text("TextButton", { Text = label, TextSize = 20, BackgroundTransparency = 0, BackgroundColor3 = color, Size = UDim2.fromOffset(width, 40), AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.new(0, x + width / 2, 1, -32), AutoButtonColor = true, Visible = false }, bg)
	outline(b)
	round_(b)
	lively(b)
	table.insert(buttons, b)
	b.Activated:Connect(function() sfx("click") fn() end)
	return b
end

-- Particles page
local plist = scroller(pages.Particles)
local empty = text("TextLabel", { Text = "Select particle emitters, or the parts, attachments or models that hold them.", TextColor3 = Color3.new(1, 1, 1), TextWrapped = true, TextSize = 24, Size = UDim2.fromScale(1, 1) }, pages.Particles)
local emitters, rows = {}, {}

local function refresh()
	if not widget.Enabled then return end
	emitters = Core.collect(Selection:Get())
	for _, r in rows do r:Destroy() end
	table.clear(rows)
	empty.Visible = #emitters == 0
	for i, e in emitters do
		if i > 150 then break end
		local row = make("Frame", { LayoutOrder = i, Size = UDim2.new(1, 0, 0, 34), BackgroundColor3 = C.particle, ClipsDescendants = true }, plist)
		outline(row)
		make("ImageLabel", { BackgroundTransparency = 1, Image = e.Texture, ImageColor3 = INK, Size = UDim2.fromOffset(26, 26), Position = UDim2.fromOffset(5, 4), ScaleType = Enum.ScaleType.Fit }, row)
		local mode, count, duration, delay = Core.timing(e, opt)
		local how = mode == "burst" and ("x" .. count) or (num(duration) .. "s")
		if delay > 0 then how ..= " +" .. num(delay) .. "s" end
		local where = e.Parent and e.Parent:IsA("BasePart") and "part" or "attachment"
		text("TextLabel", { Text = where .. "  " .. how, TextSize = 17, TextTransparency = 0.25, TextXAlignment = Enum.TextXAlignment.Left, Size = UDim2.new(0.45, -40, 1, 0), Position = UDim2.fromOffset(40, 0), TextTruncate = Enum.TextTruncate.AtEnd }, row)
		text("TextLabel", { Text = "[" .. e.Name .. "] PARTICLE", TextXAlignment = Enum.TextXAlignment.Right, Size = UDim2.new(0.55, -8, 1, 0), Position = UDim2.fromScale(0.45, 0), TextTruncate = Enum.TextTruncate.AtEnd }, row)
		table.insert(rows, row)
	end
	empty.Text = "Select particle emitters, or the parts, attachments or models that hold them."
end

-- Settings page: rows like the JJS menus, with the name, what it does and a control
local slist = scroller(pages.Settings)
local order = 0
local function settingRow(label, about)
	order += 1
	local row = make("Frame", { LayoutOrder = order, Size = UDim2.new(1, 0, 0, 58), BackgroundColor3 = C.row }, slist)
	outline(row, 2, Color3.fromRGB(70, 68, 67))
	text("TextLabel", { Text = label, TextSize = 21, TextXAlignment = Enum.TextXAlignment.Left, Size = UDim2.new(0.62, -14, 0, 26), Position = UDim2.fromOffset(10, 5), TextTruncate = Enum.TextTruncate.AtEnd }, row)
	text("TextLabel", { Name = "Small", FontFace = SMALL, Text = about, TextSize = 17, TextXAlignment = Enum.TextXAlignment.Left, Size = UDim2.new(0.62, -14, 0, 22), Position = UDim2.fromOffset(10, 31), TextTruncate = Enum.TextTruncate.AtEnd }, row)
	return row
end
local PILL = { AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -10, 0.5, 0), Size = UDim2.new(0.38, -8, 0, 36), BackgroundTransparency = 0, BackgroundColor3 = Color3.new(1, 1, 1), TextSize = 18, TextTruncate = Enum.TextTruncate.AtEnd }
local function pill(class, props, row)
	local p = table.clone(PILL)
	for k, v in props do p[k] = v end
	local x = text(class, p, row)
	outline(x)
	round_(x)
	return x
end
local function field(label, about, value, parse)
	local box = pill("TextBox", { Text = value, ClearTextOnFocus = false, ClipsDescendants = true }, settingRow(label, about))
	box.FocusLost:Connect(function()
		local good = parse(box.Text)
		sfx(good ~= nil and "click" or "bad")
		if good ~= nil then value = good end
		box.Text = value
		save()
		refresh()
	end)
end
local function numberField(label, about, key, lo, hi, whole)
	field(label, about, num(opt[key]), function(s)
		local v = tonumber(s)
		if not v or v ~= v then return nil end
		v = math.clamp(v, lo, hi)
		if whole then v = math.round(v) end
		opt[key] = v
		return num(v)
	end)
end
local function choice(label, about, key, values, names, after)
	local b = pill("TextButton", {}, settingRow(label, about))
	lively(b)
	local function draw() b.Text = names[table.find(values, opt[key]) or 1] end
	b.Activated:Connect(function()
		opt[key] = values[(table.find(values, opt[key]) or 1) % #values + 1]
		sfx("click")
		draw()
		if after then after() end
		save()
		refresh()
	end)
	draw()
end
local function switch(label, about, key)
	local b = pill("TextButton", { Text = "", Size = UDim2.fromOffset(74, 38), AutoButtonColor = false }, settingRow(label, about))
	local knob = make("Frame", { Size = UDim2.fromOffset(38, 38), AnchorPoint = Vector2.new(0, 0.5) }, b)
	round_(knob)
	local function draw(time)
		tween(b, time, { BackgroundColor3 = opt[key] and C.on or C.off })
		tween(knob, time, { Position = UDim2.new(0, opt[key] and 0 or 36, 0.5, 0), BackgroundColor3 = opt[key] and C.onKnob or C.offKnob })
	end
	b.Activated:Connect(function()
		opt[key] = not opt[key]
		sfx(opt[key] and "on" or "off")
		draw(0.2)
		save()
		refresh()
	end)
	draw(0)
end
field("Ability name", "The name of the skill in JJS", opt.name, function(s)
	s = s:match("^%s*(.-)%s*$")
	if s == "" then return nil end
	opt.name = s
	return s
end)
choice("Key", "The key that uses the skill", "key", { 1, 2, 3, 4 }, { "1", "2", "3", "4" })
numberField("Cooldown", "Seconds before it can be used again", "cooldown", 0, 600)
local limbs = { "HumanoidRootPart", "Head", "Torso", "Left Arm", "Right Arm", "Left Leg", "Right Leg" }
choice("Limb", "The body part the particles follow", "bodyPart", limbs, limbs)
choice("Emit", "Auto reads EmitCount and EmitDuration", "mode", { "AUTO", "BURST", "RATE" }, { "Auto", "Always burst", "Always duration" })
numberField("Burst count", "Particles when there is no EmitCount", "burst", 1, 1000, true)
numberField("Duration", "Seconds when there is no EmitDuration", "duration", 0.05, 600)
switch("Keep layout", "Off: every particle goes to the limb", "keepOffsets")
choice("Axes", "Which way is forward", "gameAxes", { true, false }, { "JJS (+Z)", "Roblox (-Z)" })
field("Extra offset", "Moves everything: X, Y, Z", "0, 0, 0", function(s)
	local x, y, z = s:match("^%s*(%-?[%d%.]+)[%s,]+(%-?[%d%.]+)[%s,]+(%-?[%d%.]+)%s*$")
	x, y, z = tonumber(x), tonumber(y), tonumber(z)
	if not (x and y and z) then return nil end
	opt.offset = Vector3.new(x, y, z)
	return list(x, y, z)
end)
switch("Sounds", "Plays a sound for buttons and tabs", "sounds")
switch("Animations", "Moves tabs, pages and buttons", "motion")
choice("Font", "The font of titles and buttons", "font", { "Marker", "Hand" }, { "Permanent Marker", "Patrick Hand" }, function()
	setFont()
	for _, x in bg:GetDescendants() do
		if (x:IsA("TextLabel") or x:IsA("TextButton") or x:IsA("TextBox")) and x.Name ~= "Code" and x.Name ~= "Small" then x.FontFace = FONT end
	end
end)

-- Home and Updates pages
local function block(parent, n, title, body)
	local f = make("Frame", { LayoutOrder = n, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundColor3 = C.row }, parent)
	outline(f, 2, Color3.fromRGB(70, 68, 67))
	make("UIPadding", { PaddingTop = UDim.new(0, 8), PaddingBottom = UDim.new(0, 10), PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 12) }, f)
	make("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, f)
	text("TextLabel", { LayoutOrder = 1, Text = title, TextSize = 23, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y }, f)
	text("TextLabel", { Name = "Small", LayoutOrder = 2, FontFace = SMALL, Text = body, TextSize = 19, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y }, f)
end
local hlist = scroller(pages.Home)
local hello = make("Frame", { LayoutOrder = 1, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1 }, hlist)
make("UIListLayout", { Padding = UDim.new(0, 6), SortOrder = Enum.SortOrder.LayoutOrder }, hello)
text("TextLabel", { LayoutOrder = 1, Text = "Welcome to JJS Particle Exporter", TextColor3 = Color3.new(1, 1, 1), TextSize = 31, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y }, hello)
text("TextLabel", { Name = "Small", LayoutOrder = 2, FontFace = SMALL, Text = "JJS Particle Exporter is a simple tool that turns Roblox particles into a code for the Jujutsu Shenanigans Skill Builder. It goes with JJS Animation Finder, the app that finds the animations you want.", TextColor3 = Color3.new(1, 1, 1), TextSize = 21, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y }, hello)
local start = text("TextButton", { LayoutOrder = 3, Text = "START", TextSize = 24, BackgroundTransparency = 0, BackgroundColor3 = C.green, Size = UDim2.fromOffset(130, 42) }, hello)
outline(start)
round_(start)
lively(start)
start.Activated:Connect(function() sfx("click") show("Particles") end)
block(hlist, 2, "How to use it", "1. Select particle emitters, or the parts, attachments or models that hold them.\n2. Open Particles to see what will be exported. PREVIEW plays it in Studio.\n3. Press MAKE CODE, then Ctrl+C.\n4. In Skill Builder, press the import button, paste the code and press Finish.")
block(hlist, 3, "Example: a hit effect", "Put your effect on a rig, select its model, set Limb to Right Arm in Settings and make the code. Particles inside an attachment get part size 0, 0, 0. Particles inside a part use the size of that part.")
block(hlist, 4, "Timing", "The attributes EmitCount, EmitDelay and EmitDuration are read from each emitter. A delay becomes a WAIT block. Without them, the values in Settings are used.")
block(hlist, 5, "With Claude", "Claude works in the JJS Animation Finder app, not in this plugin. There you can use your own API key, or connect the Claude desktop app with the JJS Finder extension. The Home tab of the app shows how.")
block(hlist, 6, "Good to know", "JJS has no particle rotation, so a rotated emitter snaps to the nearest side. Textures must be uploaded to Roblox. Fan-made tool, not affiliated with Jujutsu Shenanigans or Roblox. Version " .. VERSION .. ".")
local ulist = scroller(pages.Updates)
block(ulist, 1, "V1.1.0  The big look update", "- New Home and Updates tabs\n- The look is closer to the JJS menus\n- Animations for tabs, pages, buttons and switches\n- Sounds, with a switch in Settings")
block(ulist, 2, "V1.0.0  First version", "- Turns selected particles into a JJS code\n- Reads EmitCount, EmitDelay and EmitDuration\n- Settings for name, key, cooldown, limb, axes and offset\n- Preview in Studio")

-- Code page
local info = text("TextLabel", { Name = "Small", FontFace = SMALL, Text = "Press MAKE CODE first.", TextColor3 = Color3.new(1, 1, 1), TextWrapped = true, TextSize = 19, TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, Size = UDim2.new(1, 0, 0.5, -4), Position = UDim2.new(0, 0, 0.5, 4), TextTruncate = Enum.TextTruncate.AtEnd }, pages.Code)
local codeBack = make("Frame", { BackgroundColor3 = Color3.new(1, 1, 1), Size = UDim2.new(1, -4, 0.5, -6), Position = UDim2.fromOffset(2, 2), ClipsDescendants = true }, pages.Code)
outline(codeBack)
local codeBox = make("TextBox", { Name = "Code", Font = Enum.Font.Code, TextSize = 13, TextColor3 = INK, Text = "", TextEditable = false, ClearTextOnFocus = false, MultiLine = true, TextWrapped = true, BackgroundTransparency = 1, TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top, Size = UDim2.new(1, -12, 1, -8), Position = UDim2.fromOffset(6, 4) }, codeBack)

local function selectCode()
	show("Code")
	if codeBox.Text == "" then return end
	codeBox:CaptureFocus()
	codeBox.CursorPosition = #codeBox.Text + 1
	codeBox.SelectionStart = 1
end
local function generate()
	refresh()
	show("Code")
	if #emitters == 0 then
		sfx("bad")
		codeBox.Text = ""
		info.Text = "Nothing selected. Pick at least one particle emitter, then press MAKE CODE."
		return
	end
	local ok, code, warnings, originName = pcall(Core.build, emitters, opt)
	if not ok then
		sfx("bad")
		codeBox.Text = ""
		info.Text = "Could not make the code: " .. tostring(code)
		return
	end
	codeBox.Text = code
	sfx("ok")
	local lines = { ("%d particle%s, %d characters. Press Ctrl+C to copy."):format(#emitters, #emitters == 1 and "" or "s", #code), "Positions measured from: " .. originName }
	for i, w in warnings do
		if i > 6 then table.insert(lines, ("...and %d more notes."):format(#warnings - 6)) break end
		table.insert(lines, "- " .. w)
	end
	info.Text = table.concat(lines, "\n")
	task.defer(selectCode)
end
local function preview()
	refresh()
	for _, e in emitters do
		local mode, count, duration, delay = Core.timing(e, opt)
		task.delay(delay, function()
			if e.Parent then e:Emit(mode == "burst" and count or math.clamp(math.round(e.Rate * math.min(duration, 1)), 1, 500)) end
		end)
	end
end

squareButton(12, C.green, "PREVIEW", 112, preview)
squareButton(134, C.connect, "MAKE CODE", 130, generate)
squareButton(274, C.wait, "SELECT ALL", 126, selectCode)

Selection.SelectionChanged:Connect(refresh)
button.Click:Connect(function() widget.Enabled = not widget.Enabled end)
widget:GetPropertyChangedSignal("Enabled"):Connect(function()
	button:SetActive(widget.Enabled)
	refresh()
end)
button:SetActive(widget.Enabled)
show("Home")
refresh()
