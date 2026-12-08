--!nonstrict
-- GeminiBridge.server.lua  (v1.1)
-- Full-Access Roblox Studio Plugin <-> Render MCP Bridge
-- Polling and command execution run on SEPARATE threads, so long commands never drop the connection.

local DEFAULT_URL = ""
local DEFAULT_TOKEN = ""

local HttpService = game:GetService("HttpService")
local ChangeHistoryService = game:GetService("ChangeHistoryService")
local Selection = game:GetService("Selection")
local LogService = game:GetService("LogService")
local Lighting = game:GetService("Lighting")
local AssetService = game:GetService("AssetService")
local InsertService = game:GetService("InsertService")
local CollectionService = game:GetService("CollectionService")

-- ============================================================================
-- Cooperative yielding (keeps Studio responsive during heavy loops)
-- ============================================================================
local lastYield = os.clock()
local function maybeYield()
	if os.clock() - lastYield > 0.012 then
		task.wait()
		lastYield = os.clock()
	end
end

-- ============================================================================
-- Base64 (buffer based, fast)
-- ============================================================================
local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local ENC = {}
local DEC = table.create(256, 0)
for i = 1, 64 do
	local code = string.byte(B64_CHARS, i)
	ENC[i - 1] = code
	DEC[code + 1] = i - 1
end

local function base64EncodeBuffer(src: buffer, n: number): string
	local out = buffer.create(math.ceil(n / 3) * 4)
	local o = 0
	local i = 0
	while i < n do
		local b1 = buffer.readu8(src, i)
		local b2 = (i + 1 < n) and buffer.readu8(src, i + 1) or 0
		local b3 = (i + 2 < n) and buffer.readu8(src, i + 2) or 0
		local t = bit32.bor(bit32.lshift(b1, 16), bit32.lshift(b2, 8), b3)
		buffer.writeu8(out, o, ENC[bit32.rshift(t, 18)])
		buffer.writeu8(out, o + 1, ENC[bit32.band(bit32.rshift(t, 12), 63)])
		buffer.writeu8(out, o + 2, (i + 1 < n) and ENC[bit32.band(bit32.rshift(t, 6), 63)] or 61)
		buffer.writeu8(out, o + 3, (i + 2 < n) and ENC[bit32.band(t, 63)] or 61)
		o += 4
		i += 3
		if i % 30000 == 0 then
			maybeYield()
		end
	end
	return buffer.tostring(out)
end

local function base64DecodeToBuffer(b64: string): buffer
	local src = buffer.fromstring(b64)
	local len = buffer.len(src)
	local pad = 0
	if len > 0 and buffer.readu8(src, len - 1) == 61 then pad += 1 end
	if len > 1 and buffer.readu8(src, len - 2) == 61 then pad += 1 end
	local outLen = (len // 4) * 3 - pad
	local out = buffer.create(outLen)
	local o = 0
	for i = 0, len - 4, 4 do
		local t = bit32.bor(
			bit32.lshift(DEC[buffer.readu8(src, i) + 1], 18),
			bit32.lshift(DEC[buffer.readu8(src, i + 1) + 1], 12),
			bit32.lshift(DEC[buffer.readu8(src, i + 2) + 1], 6),
			DEC[buffer.readu8(src, i + 3) + 1]
		)
		if o < outLen then buffer.writeu8(out, o, bit32.band(bit32.rshift(t, 16), 255)) end
		if o + 1 < outLen then buffer.writeu8(out, o + 1, bit32.band(bit32.rshift(t, 8), 255)) end
		if o + 2 < outLen then buffer.writeu8(out, o + 2, bit32.band(t, 255)) end
		o += 3
		if i % 40000 == 0 then
			maybeYield()
		end
	end
	return out
end

-- ============================================================================
-- Console log buffer
-- ============================================================================
local logBuffer = {}
local MAX_LOGS = 250

local logConn = LogService.MessageOut:Connect(function(message, messageType)
	table.insert(logBuffer, {
		time = os.time(),
		type = tostring(messageType.Name),
		message = message,
	})
	if #logBuffer > MAX_LOGS then
		table.remove(logBuffer, 1)
	end
end)

-- ============================================================================
-- Path / value helpers
-- ============================================================================
local function getInstancePath(inst: Instance): string
	if inst == game then return "game" end
	local parts = {}
	local cur = inst
	while cur and cur ~= game do
		table.insert(parts, 1, cur.Name)
		cur = cur.Parent
	end
	return table.concat(parts, ".")
end

local function resolvePath(pathStr: string?): Instance?
	if pathStr == nil or pathStr == "" or pathStr == "game" then return game end
	local clean = string.gsub(pathStr, "^game%.", "")
	local cur = game
	for segment in string.gmatch(clean, "[^%.]+") do
		local child = cur:FindFirstChild(segment)
		if not child and cur == game then
			local ok, svc = pcall(function() return game:GetService(segment) end)
			if ok and svc then child = svc end
		end
		if not child then return nil end
		cur = child
	end
	return cur
end

local COLOR_PROPS = {
	Color = true, Color3 = true, Ambient = true, OutdoorAmbient = true, FogColor = true,
	BackgroundColor3 = true, TextColor3 = true, ImageColor3 = true, TintColor = true,
	ColorShift_Top = true, ColorShift_Bottom = true, BorderColor3 = true,
}

local function decodeValue(val, propName)
	if type(val) == "string" then
		if string.sub(val, 1, 5) == "Enum." then
			local segs = {}
			for s in string.gmatch(val, "[^%.]+") do table.insert(segs, s) end
			if #segs == 3 then
				local ok, enumVal = pcall(function() return Enum[segs[2]][segs[3]] end)
				if ok then return enumVal end
			end
		end
		return val
	elseif type(val) == "table" then
		local n = #val
		if COLOR_PROPS[propName] and n == 3 then
			return Color3.fromRGB(val[1], val[2], val[3])
		elseif propName == "CFrame" then
			if n == 3 then
				return CFrame.new(val[1], val[2], val[3])
			elseif n == 6 then
				return CFrame.new(val[1], val[2], val[3]) * CFrame.Angles(math.rad(val[4]), math.rad(val[5]), math.rad(val[6]))
			elseif n == 12 then
				return CFrame.new(table.unpack(val))
			end
		elseif n == 4 then
			return UDim2.new(val[1], val[2], val[3], val[4])
		elseif n == 2 then
			return Vector2.new(val[1], val[2])
		elseif n == 3 then
			return Vector3.new(val[1], val[2], val[3])
		end
	end
	return val
end

local function encodeValue(val)
	local t = typeof(val)
	if t == "Vector3" then
		return { val.X, val.Y, val.Z }
	elseif t == "Vector2" then
		return { val.X, val.Y }
	elseif t == "Color3" then
		return { math.round(val.R * 255), math.round(val.G * 255), math.round(val.B * 255) }
	elseif t == "CFrame" then
		local rx, ry, rz = val:ToOrientation()
		return { val.X, val.Y, val.Z, math.deg(rx), math.deg(ry), math.deg(rz) }
	elseif t == "UDim2" then
		return { val.X.Scale, val.X.Offset, val.Y.Scale, val.Y.Offset }
	elseif t == "EnumItem" then
		return tostring(val)
	elseif t == "Instance" then
		return getInstancePath(val)
	elseif t == "number" then
		if val ~= val or val == math.huge or val == -math.huge then return tostring(val) end
		return val
	elseif t == "string" or t == "boolean" or t == "nil" then
		return val
	end
	return tostring(val)
end

local function applyPropertiesAndAttributes(inst: Instance, props, attrs)
	if props then
		for k, v in pairs(props) do
			local decoded = decodeValue(v, k)
			pcall(function() inst[k] = decoded end)
		end
	end
	if attrs then
		for k, v in pairs(attrs) do
			pcall(function() inst:SetAttribute(k, v) end)
		end
	end
end

local function withUndo(label: string, fn)
	local rec = ChangeHistoryService:TryBeginRecording(label)
	local ok, res = pcall(fn)
	if rec then
		ChangeHistoryService:FinishRecording(rec, ok and Enum.FinishRecordingOperation.Commit or Enum.FinishRecordingOperation.Cancel)
	end
	if not ok then error(res, 0) end
	return res
end

-- ============================================================================
-- Command handlers
-- ============================================================================
local handlers = {}

function handlers.ping()
	return { pong = true, time = os.time() }
end

function handlers.studio_status()
	local cam = workspace.CurrentCamera
	local sel = {}
	for _, s in ipairs(Selection:Get()) do
		table.insert(sel, { name = s.Name, className = s.ClassName, path = getInstancePath(s) })
	end
	return {
		placeName = game.Name,
		placeId = game.PlaceId,
		selection = sel,
		camera = cam and {
			position = encodeValue(cam.CFrame.Position),
			lookVector = encodeValue(cam.CFrame.LookVector),
			fov = cam.FieldOfView,
		} or nil,
	}
end

local function terrainColor(material)
	if material == Enum.Material.Water then return Color3.fromRGB(45, 130, 210) end
	if material == Enum.Material.Sand then return Color3.fromRGB(220, 200, 145) end
	if material == Enum.Material.Rock or material == Enum.Material.Slate then return Color3.fromRGB(115, 115, 120) end
	if material == Enum.Material.Snow or material == Enum.Material.Glacier then return Color3.fromRGB(240, 245, 250) end
	if material == Enum.Material.Mud or material == Enum.Material.Ground then return Color3.fromRGB(110, 85, 60) end
	return Color3.fromRGB(100, 155, 85)
end

function handlers.capture_map_view(args)
	local mode = args.mode or "camera"
	local res = math.clamp(args.resolution or 96, 32, 160)
	local rgb = buffer.create(res * res * 3)
	local cam = workspace.CurrentCamera
	local sunDir = Lighting:GetSunDirection()

	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Exclude
	rp.FilterDescendantsInstances = {}

	local off = 0
	local function put(r, g, b)
		buffer.writeu8(rgb, off, math.clamp(math.round(r), 0, 255))
		buffer.writeu8(rgb, off + 1, math.clamp(math.round(g), 0, 255))
		buffer.writeu8(rgb, off + 2, math.clamp(math.round(b), 0, 255))
		off += 3
	end

	local function shadeHit(hit, minShade)
		local col
		if hit.Instance:IsA("BasePart") and hit.Instance ~= workspace.Terrain then
			col = hit.Instance.Color
		else
			col = terrainColor(hit.Material)
		end
		local shade = minShade + (1 - minShade) * math.clamp(hit.Normal:Dot(sunDir), 0, 1)
		put(col.R * 255 * shade, col.G * 255 * shade, col.B * 255 * shade)
	end

	if mode == "topdown" then
		local cx = args.centerX or (cam and cam.CFrame.Position.X or 0)
		local cz = args.centerZ or (cam and cam.CFrame.Position.Z or 0)
		local range = args.rangeStuds or 200
		local half = range / 2
		for y = 0, res - 1 do
			local wz = cz - half + (y / (res - 1)) * range
			for x = 0, res - 1 do
				local wx = cx - half + (x / (res - 1)) * range
				local hit = workspace:Raycast(Vector3.new(wx, 600, wz), Vector3.new(0, -1200, 0), rp)
				if hit then shadeHit(hit, 0.65) else put(24, 28, 36) end
			end
			maybeYield()
		end
		return {
			width = res, height = res,
			rgbBase64 = base64EncodeBuffer(rgb, res * res * 3),
			bounds = { centerX = cx, centerZ = cz, rangeStuds = range },
		}
	end

	if not cam then error("No CurrentCamera found") end
	local cf = cam.CFrame
	local halfH = math.tan(math.rad(cam.FieldOfView) / 2)
	local halfW = halfH * (cam.ViewportSize.X / math.max(cam.ViewportSize.Y, 1))
	for y = 0, res - 1 do
		local ny = 1 - (y / (res - 1)) * 2
		for x = 0, res - 1 do
			local nx = (x / (res - 1)) * 2 - 1
			local dir = cf:VectorToWorldSpace(Vector3.new(nx * halfW, ny * halfH, -1).Unit) * 1500
			local hit = workspace:Raycast(cf.Position, dir, rp)
			if hit then
				shadeHit(hit, 0.55)
			else
				local skyT = math.clamp((ny + 1) * 0.5, 0, 1)
				put(110 + 40 * (1 - skyT), 165 + 40 * (1 - skyT), 235)
			end
		end
		maybeYield()
	end
	return {
		width = res, height = res,
		rgbBase64 = base64EncodeBuffer(rgb, res * res * 3),
		camera = { position = encodeValue(cf.Position), lookVector = encodeValue(cf.LookVector) },
	}
end

function handlers.set_camera(args)
	local cam = workspace.CurrentCamera
	if not cam then error("No CurrentCamera") end
	if args.focusPath then
		local target = resolvePath(args.focusPath)
		if not target then error("Target not found: " .. tostring(args.focusPath)) end
		local pos = Vector3.zero
		if target:IsA("BasePart") then
			pos = target.Position
		elseif target:IsA("Model") then
			pos = target:GetPivot().Position
		end
		cam.CFrame = CFrame.lookAt(pos + Vector3.new(20, 14, 20), pos)
	elseif args.position and args.lookAt then
		cam.CFrame = CFrame.lookAt(
			Vector3.new(args.position[1], args.position[2], args.position[3]),
			Vector3.new(args.lookAt[1], args.lookAt[2], args.lookAt[3])
		)
	elseif args.position then
		cam.CFrame = CFrame.new(args.position[1], args.position[2], args.position[3])
	end
	if args.fov then cam.FieldOfView = args.fov end
	return { position = encodeValue(cam.CFrame.Position), fov = cam.FieldOfView }
end

function handlers.raycast(args)
	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Exclude
	local ignores = {}
	for _, p in ipairs(args.ignorePaths or {}) do
		local inst = resolvePath(p)
		if inst then table.insert(ignores, inst) end
	end
	rp.FilterDescendantsInstances = ignores
	local hit = workspace:Raycast(
		Vector3.new(args.origin[1], args.origin[2], args.origin[3]),
		Vector3.new(args.direction[1], args.direction[2], args.direction[3]),
		rp
	)
	if not hit then return { hit = false } end
	return {
		hit = true,
		position = encodeValue(hit.Position),
		normal = encodeValue(hit.Normal),
		distance = hit.Distance,
		material = hit.Material.Name,
		instancePath = getInstancePath(hit.Instance),
	}
end

function handlers.get_tree(args)
	local root = resolvePath(args.path or "game")
	if not root then error("Path not found: " .. tostring(args.path)) end
	local maxDepth = args.depth or 3
	local maxNodes = args.limit or 200
	local count = 0

	local function walk(inst, d)
		count += 1
		local node = { name = inst.Name, className = inst.ClassName, path = getInstancePath(inst) }
		if d < maxDepth and count < maxNodes then
			local children = inst:GetChildren()
			if #children > 0 then
				node.children = {}
				for _, ch in ipairs(children) do
					if count >= maxNodes then
						node.truncated = true
						break
					end
					table.insert(node.children, walk(ch, d + 1))
				end
			end
		else
			node.childCount = #inst:GetChildren()
		end
		return node
	end

	return walk(root, 0)
end

local INSPECT_PROPS = {
	"Name", "ClassName", "Parent", "Position", "Size", "CFrame", "Color", "Material",
	"Anchored", "CanCollide", "Transparency", "Reflectance", "Shape",
	"Text", "TextColor3", "BackgroundColor3", "BackgroundTransparency", "Visible",
	"Enabled", "Value", "Brightness", "Range", "SoundId", "Texture", "Image", "MeshId",
}

function handlers.inspect_instance(args)
	local inst = resolvePath(args.path)
	if not inst then error("Instance not found: " .. tostring(args.path)) end
	local props = {}
	for _, prop in ipairs(INSPECT_PROPS) do
		local ok, val = pcall(function() return inst[prop] end)
		if ok and val ~= nil then props[prop] = encodeValue(val) end
	end
	local attrs = {}
	for k, v in pairs(inst:GetAttributes()) do attrs[k] = encodeValue(v) end
	local children = {}
	for _, ch in ipairs(inst:GetChildren()) do
		table.insert(children, { name = ch.Name, className = ch.ClassName })
	end
	return {
		path = getInstancePath(inst),
		properties = props,
		attributes = attrs,
		tags = CollectionService:GetTags(inst),
		children = children,
	}
end

local function buildInstanceSpec(spec, parent)
	local inst = Instance.new(spec.className)
	if spec.name then inst.Name = spec.name end
	applyPropertiesAndAttributes(inst, spec.properties, spec.attributes)
	inst.Parent = parent
	if spec.children then
		for _, chSpec in ipairs(spec.children) do
			buildInstanceSpec(chSpec, inst)
		end
	end
	return inst
end

function handlers.create_instance(args)
	return withUndo("Gemini Create " .. tostring(args.className), function()
		local parent = resolvePath(args.parentPath or "Workspace")
		if not parent then error("Parent not found: " .. tostring(args.parentPath)) end
		local inst = buildInstanceSpec(args, parent)
		return { created = getInstancePath(inst), className = inst.ClassName }
	end)
end

function handlers.set_properties(args)
	return withUndo("Gemini Set Properties", function()
		local inst = resolvePath(args.path)
		if not inst then error("Instance not found: " .. tostring(args.path)) end
		applyPropertiesAndAttributes(inst, args.properties, args.attributes)
		return { updated = getInstancePath(inst) }
	end)
end

function handlers.delete_instance(args)
	return withUndo("Gemini Delete", function()
		local inst = resolvePath(args.path)
		if not inst or inst == game then error("Instance not found: " .. tostring(args.path)) end
		local p = getInstancePath(inst)
		inst:Destroy()
		return { deleted = p }
	end)
end

function handlers.clone_or_move(args)
	return withUndo(args.clone and "Gemini Clone" or "Gemini Move", function()
		local inst = resolvePath(args.path)
		local newParent = resolvePath(args.newParentPath)
		if not inst then error("Source not found: " .. tostring(args.path)) end
		if not newParent then error("Destination parent not found: " .. tostring(args.newParentPath)) end
		local target = args.clone and inst:Clone() or inst
		if args.newName then target.Name = args.newName end
		target.Parent = newParent
		if args.position then
			local pos = Vector3.new(args.position[1], args.position[2], args.position[3])
			if target:IsA("BasePart") then
				target.Position = pos
			elseif target:IsA("Model") then
				target:PivotTo(CFrame.new(pos))
			end
		end
		return { path = getInstancePath(target) }
	end)
end

function handlers.terrain_edit(args)
	return withUndo("Gemini Terrain " .. tostring(args.operation), function()
		local terrain = workspace.Terrain
		local op = args.operation
		local mat = Enum.Material[args.material or "Grass"] or Enum.Material.Grass
		local pos = Vector3.new(args.position[1], args.position[2], args.position[3])
		local sz = Vector3.new(args.size[1], args.size[2], args.size[3])

		if op == "clear" then
			terrain:Clear()
		elseif op == "fill_block" then
			terrain:FillBlock(CFrame.new(pos), sz, mat)
		elseif op == "fill_ball" then
			terrain:FillBall(pos, args.radius or 16, mat)
		elseif op == "fill_cylinder" then
			terrain:FillCylinder(CFrame.new(pos), args.height or 16, args.radius or 16, mat)
		elseif op == "fill_wedge" then
			terrain:FillWedge(CFrame.new(pos), sz, mat)
		elseif op == "generate_heightmap" then
			local amp = args.amplitude or 24
			local seed = args.seed or 42
			local step = 4
			local blocks = 0
			for x = -sz.X / 2, sz.X / 2, step do
				for z = -sz.Z / 2, sz.Z / 2, step do
					local h = (math.noise((pos.X + x) * 0.025, (pos.Z + z) * 0.025, seed) + 0.5) * amp
					local colHeight = math.max(4, h)
					local colMat = colHeight > amp * 0.72 and Enum.Material.Rock
						or (colHeight < 4.5 and Enum.Material.Sand or mat)
					terrain:FillBlock(
						CFrame.new(pos.X + x, pos.Y + colHeight / 2, pos.Z + z),
						Vector3.new(step, colHeight, step),
						colMat
					)
					blocks += 1
					if blocks % 40 == 0 then maybeYield() end
				end
			end
		end
		return { ok = true, operation = op }
	end)
end

function handlers.set_lighting(args)
	return withUndo("Gemini Lighting", function()
		if args.lighting then applyPropertiesAndAttributes(Lighting, args.lighting, nil) end
		local function ensureChild(name, className, props)
			if not props then return end
			local obj = Lighting:FindFirstChild(name) or Instance.new(className)
			obj.Name = name
			applyPropertiesAndAttributes(obj, props, nil)
			obj.Parent = Lighting
		end
		ensureChild("Atmosphere", "Atmosphere", args.atmosphere)
		ensureChild("Bloom", "BloomEffect", args.bloom)
		ensureChild("ColorCorrection", "ColorCorrectionEffect", args.colorCorrection)
		ensureChild("Sky", "Sky", args.sky)
		return { ok = true }
	end)
end

function handlers.script_read(args)
	local inst = resolvePath(args.path)
	if not inst or not inst:IsA("LuaSourceContainer") then
		error("Script not found: " .. tostring(args.path))
	end
	return { path = getInstancePath(inst), className = inst.ClassName, source = inst.Source }
end

function handlers.script_write(args)
	return withUndo("Gemini Script Write", function()
		local inst = args.path and resolvePath(args.path) or nil
		if not inst then
			local parent = resolvePath(args.parentPath or "ServerScriptService")
			if not parent then error("Parent not found: " .. tostring(args.parentPath)) end
			inst = Instance.new(args.className or "Script")
			inst.Name = args.name or "GeminiScript"
			inst.Parent = parent
		end
		inst.Source = args.source
		return { path = getInstancePath(inst), length = #args.source }
	end)
end

function handlers.script_patch(args)
	return withUndo("Gemini Script Patch", function()
		local inst = resolvePath(args.path)
		if not inst or not inst:IsA("LuaSourceContainer") then
			error("Script not found: " .. tostring(args.path))
		end
		local src = inst.Source
		local s, e = string.find(src, args.target, 1, true)
		if not s or not e then error("Target snippet not found in " .. tostring(args.path)) end
		inst.Source = string.sub(src, 1, s - 1) .. args.replacement .. string.sub(src, e + 1)
		return { path = getInstancePath(inst), patched = true }
	end)
end

function handlers.script_search(args)
	local root = resolvePath(args.rootPath or "game")
	if not root then error("Root not found") end
	local matches = {}
	local n = 0
	for _, desc in ipairs(root:GetDescendants()) do
		if desc:IsA("LuaSourceContainer") then
			if string.find(desc.Source, args.query, 1, true) then
				table.insert(matches, { path = getInstancePath(desc), className = desc.ClassName })
			end
		end
		n += 1
		if n % 200 == 0 then maybeYield() end
	end
	return { query = args.query, matches = matches }
end

function handlers.execute_luau(args)
	local timeout = math.clamp(args.timeoutSec or 20, 1, 120)
	return withUndo(args.waypointName or "Gemini Luau", function()
		local logs = {}
		local fn, compileErr = loadstring(args.code)
		if not fn then error("Compile error: " .. tostring(compileErr), 0) end

		local function joinArgs(...)
			local parts = {}
			for i = 1, select("#", ...) do
				table.insert(parts, tostring((select(i, ...))))
			end
			return table.concat(parts, "\t")
		end

		local baseEnv = getfenv()
		setfenv(fn, setmetatable({
			print = function(...) table.insert(logs, joinArgs(...)) end,
			warn = function(...) table.insert(logs, "[WARN] " .. joinArgs(...)) end,
		}, { __index = baseEnv }))

		local done, packed = false, nil
		local thread = task.spawn(function()
			packed = table.pack(pcall(fn))
			done = true
		end)

		local t0 = os.clock()
		while not done and os.clock() - t0 < timeout do
			task.wait(0.05)
		end
		if not done then
			pcall(task.cancel, thread)
			error(string.format("Luau execution exceeded %ds and was cancelled", timeout), 0)
		end
		if not packed[1] then error("Runtime error: " .. tostring(packed[2]), 0) end

		local ret = {}
		for i = 2, packed.n do table.insert(ret, encodeValue(packed[i])) end
		return { ok = true, logs = logs, returned = ret }
	end)
end

function handlers.get_console_logs(args)
	local limit = math.min(args.limit or 50, #logBuffer)
	local out = {}
	for i = math.max(1, #logBuffer - limit + 1), #logBuffer do
		table.insert(out, logBuffer[i])
	end
	if args.clear then table.clear(logBuffer) end
	return { logs = out }
end

local function normalFace(name)
	return Enum.NormalId[name or "Front"] or Enum.NormalId.Front
end

function handlers.load_editable_image(args)
	return withUndo("Gemini Load Image", function()
		local w, h = args.width, args.height
		local buf = base64DecodeToBuffer(args.rgbaBase64)
		local img = AssetService:CreateEditableImage({ Size = Vector2.new(w, h) })
		img:WritePixelsBuffer(Vector2.zero, Vector2.new(w, h), buf)
		local content = Content.fromObject(img)

		local target = args.targetPath and resolvePath(args.targetPath) or nil
		if not target then
			local part = Instance.new("Part")
			part.Name = args.name or "GeneratedImage"
			part.Anchored = true
			part.Size = Vector3.new(8, 8, 0.5)
			part.Position = Vector3.new(0, 5, 0)
			part.Parent = workspace
			local decal = Instance.new("Decal")
			decal.Name = "ImageDecal"
			decal.Face = normalFace(args.face)
			decal.TextureContent = content
			decal.Parent = part
			return { appliedTo = getInstancePath(decal), size = { w, h } }
		end

		if target:IsA("BasePart") and not target:IsA("MeshPart") then
			local decal = Instance.new("Decal")
			decal.Name = args.name or "ImageDecal"
			decal.Face = normalFace(args.face)
			decal.TextureContent = content
			decal.Parent = target
			return { appliedTo = getInstancePath(decal), size = { w, h } }
		elseif target:IsA("Decal") or target:IsA("Texture") or target:IsA("MeshPart") then
			target.TextureContent = content
		elseif target:IsA("ImageLabel") or target:IsA("ImageButton") then
			target.ImageContent = content
		else
			error("Unsupported target class for EditableImage: " .. target.ClassName)
		end
		return { appliedTo = getInstancePath(target), size = { w, h } }
	end)
end

function handlers.create_editable_mesh(args)
	return withUndo("Gemini Create Mesh", function()
		local parent = resolvePath(args.parentPath or "Workspace")
		if not parent then error("Parent not found: " .. tostring(args.parentPath)) end

		local em = AssetService:CreateEditableMesh()
		local vertIds = table.create(#args.vertices)
		for i, v in ipairs(args.vertices) do
			vertIds[i] = em:AddVertex(Vector3.new(v[1], v[2], v[3]))
			if i % 2000 == 0 then maybeYield() end
		end
		for i, tri in ipairs(args.triangles) do
			local v1, v2, v3 = vertIds[tri[1] + 1], vertIds[tri[2] + 1], vertIds[tri[3] + 1]
			if v1 and v2 and v3 then em:AddTriangle(v1, v2, v3) end
			if i % 2000 == 0 then maybeYield() end
		end

		local meshPart = AssetService:CreateMeshPartAsync(Content.fromObject(em))
		meshPart.Name = args.name or "GeneratedMesh"
		meshPart.Anchored = true
		if args.position then
			meshPart.Position = Vector3.new(args.position[1], args.position[2], args.position[3])
		end
		if args.color then
			meshPart.Color = Color3.fromRGB(args.color[1], args.color[2], args.color[3])
		end
		if args.material then
			meshPart.Material = Enum.Material[args.material] or Enum.Material.SmoothPlastic
		end
		meshPart.Parent = parent
		return { created = getInstancePath(meshPart), size = encodeValue(meshPart.Size) }
	end)
end

function handlers.insert_asset(args)
	return withUndo("Gemini Insert Asset", function()
		local parent = resolvePath(args.parentPath or "Workspace")
		if not parent then error("Parent not found: " .. tostring(args.parentPath)) end
		local assetId = tonumber(args.assetId)
		if not assetId then error("Invalid assetId") end

		local objects = {}
		local ok, res = pcall(function() return game:GetObjects("rbxassetid://" .. tostring(assetId)) end)
		if ok and type(res) == "table" and #res > 0 then
			objects = res
		else
			local loaded = InsertService:LoadAsset(assetId)
			for _, ch in ipairs(loaded:GetChildren()) do table.insert(objects, ch) end
		end

		local paths = {}
		for _, obj in ipairs(objects) do
			if args.name then obj.Name = args.name end
			obj.Parent = parent
			if args.position then
				local pos = Vector3.new(args.position[1], args.position[2], args.position[3])
				if obj:IsA("BasePart") then
					obj.Position = pos
				elseif obj:IsA("Model") then
					obj:PivotTo(CFrame.new(pos))
				end
			end
			table.insert(paths, getInstancePath(obj))
		end
		return { inserted = paths }
	end)
end

function handlers.batch(args)
	local results = {}
	for _, step in ipairs(args.steps or {}) do
		local h = handlers[step.action]
		if not h or step.action == "batch" then
			table.insert(results, { ok = false, error = "Unknown action: " .. tostring(step.action) })
			if args.stopOnError ~= false then break end
		else
			local ok, res = pcall(h, step.args or {})
			if ok then
				table.insert(results, { ok = true, result = res })
			else
				table.insert(results, { ok = false, error = tostring(res) })
				if args.stopOnError ~= false then break end
			end
		end
		maybeYield()
	end
	return { results = results }
end

-- ============================================================================
-- UI
-- ============================================================================
local toolbar = plugin:CreateToolbar("Gemini Bridge")
local toggleBtn = toolbar:CreateButton("GeminiBridge", "Open Gemini MCP Bridge Panel", "rbxassetid://4458901886")

local widget = plugin:CreateDockWidgetPluginGui(
	"GeminiBridgeWidget",
	DockWidgetPluginGuiInfo.new(Enum.InitialDockState.Float, false, false, 320, 270, 260, 220)
)
widget.Title = "Gemini Studio Bridge"

local rootFrame = Instance.new("Frame")
rootFrame.Size = UDim2.fromScale(1, 1)
rootFrame.BackgroundColor3 = Color3.fromRGB(28, 30, 36)
rootFrame.BorderSizePixel = 0
rootFrame.Parent = widget

local pad = Instance.new("UIPadding")
pad.PaddingTop = UDim.new(0, 10)
pad.PaddingBottom = UDim.new(0, 10)
pad.PaddingLeft = UDim.new(0, 12)
pad.PaddingRight = UDim.new(0, 12)
pad.Parent = rootFrame

local layout = Instance.new("UIListLayout")
layout.Padding = UDim.new(0, 8)
layout.SortOrder = Enum.SortOrder.LayoutOrder
layout.Parent = rootFrame

local function makeLabel(text, order, color)
	local lbl = Instance.new("TextLabel")
	lbl.Size = UDim2.new(1, 0, 0, 18)
	lbl.BackgroundTransparency = 1
	lbl.Font = Enum.Font.GothamMedium
	lbl.TextSize = 12
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.TextColor3 = color or Color3.fromRGB(215, 220, 230)
	lbl.Text = text
	lbl.LayoutOrder = order
	lbl.Parent = rootFrame
	return lbl
end

local function makeInput(placeholder, defaultText, order)
	local box = Instance.new("TextBox")
	box.Size = UDim2.new(1, 0, 0, 30)
	box.BackgroundColor3 = Color3.fromRGB(40, 44, 52)
	box.BorderSizePixel = 0
	box.Font = Enum.Font.Code
	box.TextSize = 12
	box.TextColor3 = Color3.fromRGB(240, 244, 250)
	box.PlaceholderText = placeholder
	box.Text = defaultText
	box.ClearTextOnFocus = false
	box.TextXAlignment = Enum.TextXAlignment.Left
	box.LayoutOrder = order
	box.Parent = rootFrame
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 6)
	corner.Parent = box
	return box
end

local function firstNonEmpty(a, b)
	if type(a) == "string" and a ~= "" then return a end
	return b
end

makeLabel("Render Server URL (con o sin /mcp):", 1)
local urlBox = makeInput("https://your-app.onrender.com", firstNonEmpty(plugin:GetSetting("RenderUrl"), DEFAULT_URL), 2)
makeLabel("Bridge Token:", 3)
local tokenBox = makeInput("BRIDGE_TOKEN", firstNonEmpty(plugin:GetSetting("BridgeToken"), DEFAULT_TOKEN), 4)

local connectBtn = Instance.new("TextButton")
connectBtn.Size = UDim2.new(1, 0, 0, 34)
connectBtn.BackgroundColor3 = Color3.fromRGB(59, 130, 246)
connectBtn.BorderSizePixel = 0
connectBtn.Font = Enum.Font.GothamBold
connectBtn.TextSize = 13
connectBtn.TextColor3 = Color3.new(1, 1, 1)
connectBtn.Text = "Connect"
connectBtn.LayoutOrder = 5
connectBtn.Parent = rootFrame
local btnCorner = Instance.new("UICorner")
btnCorner.CornerRadius = UDim.new(0, 6)
btnCorner.Parent = connectBtn

local statusLbl = makeLabel("Status: Disconnected", 6, Color3.fromRGB(160, 170, 185))
local lastCmdLbl = makeLabel("Last command: none", 7, Color3.fromRGB(130, 140, 155))

toggleBtn.Click:Connect(function()
	widget.Enabled = not widget.Enabled
end)

-- ============================================================================
-- Connection: poller thread + serial worker thread
-- ============================================================================
local MAX_BODY = 950000
local isConnected = false
local connectionId = 0
local commandQueue = {}

local function normalizeUrl(raw)
	local s = string.gsub(raw, "^%s+", "")
	s = string.gsub(s, "%s+$", "")
	s = string.gsub(s, "/+$", "")
	s = string.gsub(s, "/mcp$", "")
	s = string.gsub(s, "/+$", "")
	return s
end

local function setStatus(text, color)
	statusLbl.Text = text
	statusLbl.TextColor3 = color
end

local function sendResult(baseUrl, token, id, ok, result, errMsg)
	local encOk, body = pcall(function()
		return HttpService:JSONEncode({ id = id, ok = ok, result = result, error = errMsg })
	end)
	if not encOk or #body > MAX_BODY then
		local reason = encOk and ("Result too large (" .. #body .. " bytes). Ask for less data.") or "Result not serializable"
		body = HttpService:JSONEncode({ id = id, ok = false, error = reason })
	end
	for attempt = 1, 3 do
		local sent, res = pcall(function()
			return HttpService:RequestAsync({
				Url = baseUrl .. "/plugin/result",
				Method = "POST",
				Headers = { ["Content-Type"] = "application/json", ["X-Bridge-Token"] = token },
				Body = body,
			})
		end)
		if sent and res.Success then return end
		task.wait(0.5 * attempt)
	end
end

local function runCommand(baseUrl, token, cmd)
	lastCmdLbl.Text = "Last command: " .. tostring(cmd.action)
	local handler = handlers[cmd.action]
	if not handler then
		sendResult(baseUrl, token, cmd.id, false, nil, "Unknown action: " .. tostring(cmd.action))
		return
	end
	local ok, res = pcall(handler, cmd.args or {})
	if ok then
		sendResult(baseUrl, token, cmd.id, true, res, nil)
	else
		sendResult(baseUrl, token, cmd.id, false, nil, tostring(res))
	end
end

local function startConnection()
	local baseUrl = normalizeUrl(urlBox.Text)
	local token = tokenBox.Text
	if baseUrl == "" then
		setStatus("Status: Enter Render URL first", Color3.fromRGB(248, 113, 113))
		return
	end
	urlBox.Text = baseUrl
	plugin:SetSetting("RenderUrl", baseUrl)
	plugin:SetSetting("BridgeToken", token)
	plugin:SetSetting("AutoConnect", true)

	connectionId += 1
	local myId = connectionId
	isConnected = true
	table.clear(commandQueue)
	connectBtn.Text = "Disconnect"
	connectBtn.BackgroundColor3 = Color3.fromRGB(220, 38, 38)
	setStatus("Status: Connecting...", Color3.fromRGB(250, 204, 21))

	-- Worker: executes commands one by one; never blocks the poller.
	task.spawn(function()
		while isConnected and connectionId == myId do
			local cmd = table.remove(commandQueue, 1)
			if cmd then
				runCommand(baseUrl, token, cmd)
			else
				task.wait(0.05)
			end
		end
	end)

	-- Poller: always keeps the heartbeat alive, even while Studio is busy.
	task.spawn(function()
		local failures = 0
		while isConnected and connectionId == myId do
			local pollUrl = string.format(
				"%s/plugin/poll?placeName=%s&placeId=%d",
				baseUrl,
				HttpService:UrlEncode(game.Name),
				game.PlaceId
			)
			local ok, res = pcall(function()
				return HttpService:RequestAsync({
					Url = pollUrl,
					Method = "GET",
					Headers = { ["X-Bridge-Token"] = token },
				})
			end)
			if not (isConnected and connectionId == myId) then break end

			if ok and res.Success then
				failures = 0
				local busy = #commandQueue
				setStatus(
					busy > 0 and ("Status: Connected (" .. busy .. " queued)") or "Status: Connected",
					Color3.fromRGB(74, 222, 128)
				)
				local decodeOk, payload = pcall(function() return HttpService:JSONDecode(res.Body) end)
				if decodeOk and payload and payload.commands then
					for _, cmd in ipairs(payload.commands) do
						table.insert(commandQueue, cmd)
					end
				end
			else
				failures += 1
				local errText = ok and ("HTTP " .. tostring(res.StatusCode)) or tostring(res)
				if res and ok and res.StatusCode == 401 then errText = "Token invalido (401)" end
				setStatus("Status: Retry " .. failures .. " (" .. string.sub(errText, 1, 30) .. ")", Color3.fromRGB(248, 113, 113))
				task.wait(math.min(15, 2 ^ math.min(failures, 4)))
			end
		end
	end)
end

local function stopConnection(userInitiated)
	isConnected = false
	connectionId += 1
	table.clear(commandQueue)
	if userInitiated then plugin:SetSetting("AutoConnect", false) end
	connectBtn.Text = "Connect"
	connectBtn.BackgroundColor3 = Color3.fromRGB(59, 130, 246)
	setStatus("Status: Disconnected", Color3.fromRGB(160, 170, 185))
end

connectBtn.MouseButton1Click:Connect(function()
	if isConnected then
		stopConnection(true)
	else
		startConnection()
	end
end)

plugin.Unloading:Connect(function()
	stopConnection(false)
	logConn:Disconnect()
end)

if plugin:GetSetting("AutoConnect") ~= false and normalizeUrl(urlBox.Text) ~= "" then
	task.defer(startConnection)
end
