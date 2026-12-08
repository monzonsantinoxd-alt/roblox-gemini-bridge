--!strict
-- GeminiBridge.server.lua
-- Full-Access Roblox Studio Plugin <-> Render MCP Bridge

local HttpService = game:GetService("HttpService")
local ChangeHistoryService = game:GetService("ChangeHistoryService")
local Selection = game:GetService("Selection")
local LogService = game:GetService("LogService")
local Lighting = game:GetService("Lighting")
local AssetService = game:GetService("AssetService")
local InsertService = game:GetService("InsertService")
local CollectionService = game:GetService("CollectionService")

-- ============================================================================
-- Base64 Encoder / Decoder (Pure Luau)
-- ============================================================================
local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_LOOKUP = {}
for i = 1, #B64_CHARS do
	B64_LOOKUP[string.byte(B64_CHARS, i)] = i - 1
end

local function base64EncodeBytes(bytes: { number }): string
	local out = table.create(math.ceil(#bytes / 3) * 4)
	local n = #bytes
	local idx = 1
	for i = 1, n, 3 do
		local b1 = bytes[i]
		local b2 = bytes[i + 1] or 0
		local b3 = bytes[i + 2] or 0
		local triple = bit32.bor(bit32.lshift(b1, 16), bit32.lshift(b2, 8), b3)
		out[idx] = string.sub(B64_CHARS, bit32.rshift(triple, 18) + 1, bit32.rshift(triple, 18) + 1)
		out[idx + 1] = string.sub(B64_CHARS, bit32.band(bit32.rshift(triple, 12), 63) + 1, bit32.band(bit32.rshift(triple, 12), 63) + 1)
		out[idx + 2] = (i + 1 <= n) and string.sub(B64_CHARS, bit32.band(bit32.rshift(triple, 6), 63) + 1, bit32.band(bit32.rshift(triple, 6), 63) + 1) or "="
		out[idx + 3] = (i + 2 <= n) and string.sub(B64_CHARS, bit32.band(triple, 63) + 1, bit32.band(triple, 63) + 1) or "="
		idx += 4
	end
	return table.concat(out)
end

local function base64DecodeToBuffer(b64: string): buffer
	local clean = string.gsub(b64, "[^A-Za-z0-9+/=]", "")
	local len = #clean
	local pad = 0
	if string.sub(clean, len, len) == "=" then pad += 1 end
	if string.sub(clean, len - 1, len - 1) == "=" then pad += 1 end
	local outLen = math.floor(len * 3 / 4) - pad
	local buf = buffer.create(outLen)
	local outIdx = 0

	for i = 1, len, 4 do
		local c1 = B64_LOOKUP[string.byte(clean, i)] or 0
		local c2 = B64_LOOKUP[string.byte(clean, i + 1)] or 0
		local c3 = B64_LOOKUP[string.byte(clean, i + 2)] or 0
		local c4 = B64_LOOKUP[string.byte(clean, i + 3)] or 0
		local triple = bit32.bor(bit32.lshift(c1, 18), bit32.lshift(c2, 12), bit32.lshift(c3, 6), c4)

		if outIdx < outLen then
			buffer.writeu8(buf, outIdx, bit32.band(bit32.rshift(triple, 16), 255))
			outIdx += 1
		end
		if outIdx < outLen then
			buffer.writeu8(buf, outIdx, bit32.band(bit32.rshift(triple, 8), 255))
			outIdx += 1
		end
		if outIdx < outLen then
			buffer.writeu8(buf, outIdx, bit32.band(triple, 255))
			outIdx += 1
		end
	end
	return buf
end

-- ============================================================================
-- Console Log Buffer
-- ============================================================================
local logBuffer: { { time: number, type: string, message: string } } = {}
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
-- Instance Path & Property Helpers
-- ============================================================================
local function getInstancePath(inst: Instance): string
	if inst == game then return "game" end
	local parts = {}
	local cur: Instance? = inst
	while cur and cur ~= game do
		table.insert(parts, 1, cur.Name)
		cur = cur.Parent
	end
	return table.concat(parts, ".")
end

local function resolvePath(pathStr: string): Instance?
	if pathStr == "" or pathStr == "game" then return game end
	local clean = string.gsub(pathStr, "^game%.", "")
	local cur: Instance = game
	for segment in string.gmatch(clean, "[^%.]+") do
		local child = cur:FindFirstChild(segment)
		if not child then
			local ok, svc = pcall(function() return game:GetService(segment) end)
			if cur == game and ok and svc then
				child = svc
			end
		end
		if not child then return nil end
		cur = child
	end
	return cur
end

local function decodeValue(val: any, propName: string?): any
	if type(val) == "string" then
		if string.sub(val, 1, 5) == "Enum." then
			local segs = {}
			for s in string.gmatch(val, "[^%.]+") do table.insert(segs, s) end
			if #segs == 3 then
				local ok, enumVal = pcall(function() return (Enum :: any)[segs[2]][segs[3]] end)
				if ok then return enumVal end
			end
		end
		return val
	elseif type(val) == "table" then
		local n = #val
		if propName == "Color" or propName == "Color3" or propName == "Ambient" or propName == "OutdoorAmbient" or propName == "FogColor" or propName == "BackgroundColor3" or propName == "TextColor3" or propName == "ImageColor3" or propName == "TintColor" then
			if n == 3 then
				return Color3.fromRGB(val[1], val[2], val[3])
			end
		elseif propName == "CFrame" then
			if n == 3 then
				return CFrame.new(val[1], val[2], val[3])
			elseif n == 6 then
				return CFrame.new(val[1], val[2], val[3]) * CFrame.Angles(math.rad(val[4]), math.rad(val[5]), math.rad(val[6]))
			elseif n == 12 then
				return CFrame.new(table.unpack(val))
			end
		elseif propName == "Size" and n == 4 then
			return UDim2.new(val[1], val[2], val[3], val[4])
		elseif propName == "Position" and n == 4 then
			return UDim2.new(val[1], val[2], val[3], val[4])
		elseif n == 2 then
			return Vector2.new(val[1], val[2])
		elseif n == 3 then
			return Vector3.new(val[1], val[2], val[3])
		elseif n == 4 then
			return UDim2.new(val[1], val[2], val[3], val[4])
		end
	end
	return val
end

local function encodeValue(val: any): any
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
	elseif type(val) == "number" or type(val) == "string" or type(val) == "boolean" then
		return val
	end
	return tostring(val)
end

local function applyPropertiesAndAttributes(inst: Instance, props: { [string]: any }?, attrs: { [string]: any }?)
	if props then
		for k, v in pairs(props) do
			local decoded = decodeValue(v, k)
			pcall(function()
				(inst :: any)[k] = decoded
			end)
		end
	end
	if attrs then
		for k, v in pairs(attrs) do
			pcall(function()
				inst:SetAttribute(k, v)
			end)
		end
	end
end

local function withUndo(label: string, fn: () -> any): any
	local rec = ChangeHistoryService:TryBeginRecording(label)
	local ok, res = pcall(fn)
	if rec then
		ChangeHistoryService:FinishRecording(rec, ok and Enum.FinishRecordingOperation.Commit or Enum.FinishRecordingOperation.Cancel)
	end
	if not ok then
		error(res)
	end
	return res
end

-- ============================================================================
-- Command Handlers
-- ============================================================================
local handlers: { [string]: (args: { [string]: any }) -> any } = {}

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

function handlers.capture_map_view(args)
	local mode = args.mode or "camera"
	local res = math.clamp(args.resolution or 96, 32, 160)
	local rgb = table.create(res * res * 3)
	local cam = workspace.CurrentCamera

	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Exclude
	rp.FilterDescendantsInstances = {}

	local sunDir = Lighting:GetSunDirection()
	local idx = 1

	if mode == "topdown" then
		local cx = args.centerX or (cam and cam.CFrame.Position.X or 0)
		local cz = args.centerZ or (cam and cam.CFrame.Position.Z or 0)
		local range = args.rangeStuds or 200
		local half = range / 2

		for y = 0, res - 1 do
			local wz = cz - half + (y / (res - 1)) * range
			for x = 0, res - 1 do
				local wx = cx - half + (x / (res - 1)) * range
				local hit = workspace:Raycast(Vector3.new(wx, 500, wz), Vector3.new(0, -1000, 0), rp)
				if hit then
					local col = Color3.new(0.45, 0.7, 0.35)
					if hit.Instance:IsA("BasePart") then
						col = hit.Instance.Color
					elseif hit.Instance == workspace.Terrain then
						if hit.Material == Enum.Material.Water then
							col = Color3.fromRGB(45, 130, 210)
						elseif hit.Material == Enum.Material.Sand then
							col = Color3.fromRGB(220, 200, 145)
						elseif hit.Material == Enum.Material.Rock or hit.Material == Enum.Material.Slate then
							col = Color3.fromRGB(115, 115, 120)
						elseif hit.Material == Enum.Material.Snow then
							col = Color3.fromRGB(240, 245, 250)
						end
					end
					local shade = 0.65 + 0.35 * math.clamp(hit.Normal:Dot(sunDir), 0, 1)
					rgb[idx] = math.clamp(math.round(col.R * 255 * shade), 0, 255)
					rgb[idx + 1] = math.clamp(math.round(col.G * 255 * shade), 0, 255)
					rgb[idx + 2] = math.clamp(math.round(col.B * 255 * shade), 0, 255)
				else
					rgb[idx] = 24
					rgb[idx + 1] = 28
					rgb[idx + 2] = 36
				end
				idx += 3
			end
		end

		return {
			width = res,
			height = res,
			rgbBase64 = base64EncodeBytes(rgb),
			bounds = { centerX = cx, centerZ = cz, rangeStuds = range },
		}
	else
		if not cam then error("No CurrentCamera found") end
		local cf = cam.CFrame
		local fovRad = math.rad(cam.FieldOfView)
		local halfH = math.tan(fovRad / 2)
		local halfW = halfH * 1.333

		for y = 0, res - 1 do
			local ny = 1 - (y / (res - 1)) * 2
			for x = 0, res - 1 do
				local nx = (x / (res - 1)) * 2 - 1
				local localDir = Vector3.new(nx * halfW, ny * halfH, -1).Unit
				local worldDir = cf:VectorToWorldSpace(localDir) * 1500
				local hit = workspace:Raycast(cf.Position, worldDir, rp)
				if hit then
					local col = Color3.new(0.5, 0.72, 0.4)
					if hit.Instance:IsA("BasePart") then
						col = hit.Instance.Color
					elseif hit.Instance == workspace.Terrain then
						col = hit.Material == Enum.Material.Water and Color3.fromRGB(45, 130, 210) or Color3.fromRGB(100, 155, 85)
					end
					local shade = 0.55 + 0.45 * math.clamp(hit.Normal:Dot(sunDir), 0, 1)
					rgb[idx] = math.clamp(math.round(col.R * 255 * shade), 0, 255)
					rgb[idx + 1] = math.clamp(math.round(col.G * 255 * shade), 0, 255)
					rgb[idx + 2] = math.clamp(math.round(col.B * 255 * shade), 0, 255)
				else
					local skyT = math.clamp((ny + 1) * 0.5, 0, 1)
					rgb[idx] = math.round(110 + 40 * (1 - skyT))
					rgb[idx + 1] = math.round(165 + 40 * (1 - skyT))
					rgb[idx + 2] = 235
				end
				idx += 3
			end
		end

		return {
			width = res,
			height = res,
			rgbBase64 = base64EncodeBytes(rgb),
			camera = { position = encodeValue(cf.Position), lookVector = encodeValue(cf.LookVector) },
		}
	end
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
	if args.ignorePaths then
		for _, p in ipairs(args.ignorePaths) do
			local inst = resolvePath(p)
			if inst then table.insert(ignores, inst) end
		end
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
		material = tostring(hit.Material.Name),
		instancePath = getInstancePath(hit.Instance),
	}
end

function handlers.get_tree(args)
	local root = resolvePath(args.path or "game")
	if not root then error("Path not found: " .. tostring(args.path)) end
	local maxDepth = args.depth or 3
	local maxNodes = args.limit or 200
	local count = 0

	local function walk(inst: Instance, d: number): any
		count += 1
		local node: any = {
			name = inst.Name,
			className = inst.ClassName,
			path = getInstancePath(inst),
		}
		if d < maxDepth and count < maxNodes then
			local children = inst:GetChildren()
			if #children > 0 then
				node.children = {}
				for _, ch in ipairs(children) do
					if count >= maxNodes then break end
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

function handlers.inspect_instance(args)
	local inst = resolvePath(args.path)
	if not inst then error("Instance not found: " .. tostring(args.path)) end
	local commonProps = {
		"Name", "ClassName", "Parent", "Position", "Size", "CFrame", "Color", "Material",
		"Anchored", "CanCollide", "Transparency", "Reflectance", "Shape",
		"Text", "TextColor3", "BackgroundColor3", "BackgroundTransparency", "Visible",
		"Enabled", "Value", "Brightness", "Range", "SoundId", "Texture", "Image", "MeshId",
	}
	local props = {}
	for _, prop in ipairs(commonProps) do
		local ok, val = pcall(function() return (inst :: any)[prop] end)
		if ok and val ~= nil then
			props[prop] = encodeValue(val)
		end
	end
	local children = {}
	for _, ch in ipairs(inst:GetChildren()) do
		table.insert(children, { name = ch.Name, className = ch.ClassName })
	end
	return {
		path = getInstancePath(inst),
		properties = props,
		attributes = inst:GetAttributes(),
		tags = CollectionService:GetTags(inst),
		children = children,
	}
end

local function buildInstanceSpec(spec: { [string]: any }, parent: Instance): Instance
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
		if not inst then error("Instance not found: " .. tostring(args.path)) end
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
		local mat = (Enum.Material :: any)[args.material or "Grass"] or Enum.Material.Grass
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
			for x = -sz.X / 2, sz.X / 2, step do
				for z = -sz.Z / 2, sz.Z / 2, step do
					local h = (math.noise((pos.X + x) * 0.025, (pos.Z + z) * 0.025, seed) + 0.5) * amp
					local colHeight = math.max(4, h)
					local colMat = colHeight > amp * 0.72 and Enum.Material.Rock or (colHeight < 4.5 and Enum.Material.Sand or mat)
					terrain:FillBlock(
						CFrame.new(pos.X + x, pos.Y + colHeight / 2, pos.Z + z),
						Vector3.new(step, colHeight, step),
						colMat
					)
				end
			end
		end
		return { ok = true, operation = op }
	end)
end

function handlers.set_lighting(args)
	return withUndo("Gemini Lighting", function()
		if args.lighting then
			applyPropertiesAndAttributes(Lighting, args.lighting, nil)
		end
		local function ensureChild(name: string, className: string, props: { [string]: any }?)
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
	return { path = getInstancePath(inst), className = inst.ClassName, source = (inst :: any).Source }
end

function handlers.script_write(args)
	return withUndo("Gemini Script Write", function()
		local inst: Instance? = args.path and resolvePath(args.path) or nil
		if not inst then
			local parent = resolvePath(args.parentPath or "ServerScriptService")
			if not parent then error("Parent not found: " .. tostring(args.parentPath)) end
			local created = Instance.new(args.className or "Script")
			created.Name = args.name or "GeminiScript"
			created.Parent = parent
			inst = created
		end
		(inst :: any).Source = args.source
		return { path = getInstancePath(inst :: Instance), length = #args.source }
	end)
end

function handlers.script_patch(args)
	return withUndo("Gemini Script Patch", function()
		local inst = resolvePath(args.path)
		if not inst or not inst:IsA("LuaSourceContainer") then
			error("Script not found: " .. tostring(args.path))
		end
		local src: string = (inst :: any).Source
		local s, e = string.find(src, args.target, 1, true)
		if not s or not e then
			error("Target snippet not found in " .. args.path)
		end
		(inst :: any).Source = string.sub(src, 1, s - 1) .. args.replacement .. string.sub(src, e + 1)
		return { path = getInstancePath(inst), patched = true }
	end)
end

function handlers.script_search(args)
	local root = resolvePath(args.rootPath or "game")
	if not root then error("Root not found") end
	local q = args.query
	local matches = {}
	for _, desc in ipairs(root:GetDescendants()) do
		if desc:IsA("LuaSourceContainer") then
			local src: string = (desc :: any).Source
			if string.find(src, q, 1, true) then
				table.insert(matches, { path = getInstancePath(desc), className = desc.ClassName })
			end
		end
	end
	return { query = q, matches = matches }
end

function handlers.execute_luau(args)
	return withUndo(args.waypointName or "Gemini Luau", function()
		local logs = {}
		local fn, compileErr = loadstring(args.code)
		if not fn then error("Compile error: " .. tostring(compileErr)) end

		local env = setmetatable({
			print = function(...: any)
				local parts = {}
				for i = 1, select("#", ...) do
					table.insert(parts, tostring(select(i, ...)))
				end
				table.insert(logs, table.concat(parts, "\t"))
			end,
			warn = function(...: any)
				local parts = {}
				for i = 1, select("#", ...) do
					table.insert(parts, tostring(select(i, ...)))
				end
				table.insert(logs, "[WARN] " .. table.concat(parts, "\t"))
			end,
		}, { __index = getfenv(0) })
		setfenv(fn, env)

		local results = table.pack(pcall(fn))
		local ok = results[1]
		if not ok then
			error("Runtime error: " .. tostring(results[2]))
		end
		local ret = {}
		for i = 2, results.n do
			table.insert(ret, encodeValue(results[i]))
		end
		return { ok = true, logs = logs, returned = ret }
	end)
end

function handlers.get_console_logs(args)
	local limit = math.min(args.limit or 50, #logBuffer)
	local out = {}
	local startIdx = math.max(1, #logBuffer - limit + 1)
	for i = startIdx, #logBuffer do
		table.insert(out, logBuffer[i])
	end
	if args.clear then
		table.clear(logBuffer)
	end
	return { logs = out }
end

function handlers.load_editable_image(args)
	return withUndo("Gemini Load Image", function()
		local w = args.width
		local h = args.height
		local buf = base64DecodeToBuffer(args.rgbaBase64)
		local editableImg = AssetService:CreateEditableImage({ Size = Vector2.new(w, h) })
		editableImg:WritePixelsBuffer(Vector2.zero, Vector2.new(w, h), buf)
		local content = Content.fromObject(editableImg)

		local target: Instance? = args.targetPath and resolvePath(args.targetPath) or nil
		if not target then
			local part = Instance.new("Part")
			part.Name = args.name or "GeneratedImage"
			part.Anchored = true
			part.Size = Vector3.new(8, 8, 0.5)
			part.Position = Vector3.new(0, 5, 0)
			part.Parent = workspace

			local decal = Instance.new("Decal")
			decal.Name = "ImageDecal"
			decal.Face = (Enum.NormalId :: any)[args.face or "Front"] or Enum.NormalId.Front
			decal.TextureContent = content
			decal.Parent = part
			return { appliedTo = getInstancePath(decal), size = { w, h } }
		end

		if target:IsA("BasePart") and not target:IsA("MeshPart") then
			local decal = Instance.new("Decal")
			decal.Name = args.name or "ImageDecal"
			decal.Face = (Enum.NormalId :: any)[args.face or "Front"] or Enum.NormalId.Front
			decal.TextureContent = content
			decal.Parent = target
			return { appliedTo = getInstancePath(decal), size = { w, h } }
		elseif target:IsA("Decal") or target:IsA("Texture") or target:IsA("MeshPart") then
			(target :: any).TextureContent = content
		elseif target:IsA("ImageLabel") or target:IsA("ImageButton") then
			(target :: any).ImageContent = content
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
		local vertIds = {}
		for _, v in ipairs(args.vertices) do
			local vid = em:AddVertex(Vector3.new(v[1], v[2], v[3]))
			table.insert(vertIds, vid)
		end

		for _, tri in ipairs(args.triangles) do
			local v1 = vertIds[tri[1] + 1]
			local v2 = vertIds[tri[2] + 1]
			local v3 = vertIds[tri[3] + 1]
			if v1 and v2 and v3 then
				em:AddTriangle(v1, v2, v3)
			end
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
			meshPart.Material = (Enum.Material :: any)[args.material] or Enum.Material.SmoothPlastic
		end
		meshPart.Parent = parent

		return {
			created = getInstancePath(meshPart),
			size = encodeValue(meshPart.Size),
		}
	end)
end

function handlers.insert_asset(args)
	return withUndo("Gemini Insert Asset", function()
		local parent = resolvePath(args.parentPath or "Workspace")
		if not parent then error("Parent not found: " .. tostring(args.parentPath)) end

		local assetId = tonumber(args.assetId)
		if not assetId then error("Invalid assetId") end

		local objects: { Instance } = {}
		local ok, res = pcall(function()
			return game:GetObjects("rbxassetid://" .. tostring(assetId))
		end)
		if ok and type(res) == "table" and #res > 0 then
			objects = res
		else
			local loaded = InsertService:LoadAsset(assetId)
			for _, ch in ipairs(loaded:GetChildren()) do
				table.insert(objects, ch)
			end
		end

		local insertedPaths = {}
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
			table.insert(insertedPaths, getInstancePath(obj))
		end
		return { inserted = insertedPaths }
	end)
end

-- ============================================================================
-- Plugin UI & Poller Loop
-- ============================================================================
local toolbar = plugin:CreateToolbar("Gemini Bridge")
local toggleBtn = toolbar:CreateButton(
	"GeminiBridge",
	"Open Gemini MCP Bridge Panel",
	"rbxassetid://4458901886"
)

local widgetInfo = DockWidgetPluginGuiInfo.new(
	Enum.InitialDockState.Float,
	false,
	false,
	320,
	250,
	260,
	210
)
local widget = plugin:CreateDockWidgetPluginGui("GeminiBridgeWidget", widgetInfo)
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

local function makeLabel(text: string, order: number, color: Color3?): TextLabel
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

local function makeInput(placeholder: string, defaultText: string, order: number): TextBox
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

makeLabel("Render Server URL:", 1)
local urlBox = makeInput("https://your-app.onrender.com", plugin:GetSetting("RenderUrl") or "", 2)

makeLabel("Bridge Token:", 3)
local tokenBox = makeInput("BRIDGE_TOKEN", plugin:GetSetting("BridgeToken") or "", 4)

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

local isConnected = false
local pollThread: thread? = nil

local function sendResult(baseUrl: string, token: string, id: string, ok: boolean, result: any, errMsg: string?)
	pcall(function()
		HttpService:RequestAsync({
			Url = baseUrl .. "/plugin/result",
			Method = "POST",
			Headers = {
				["Content-Type"] = "application/json",
				["X-Bridge-Token"] = token,
			},
			Body = HttpService:JSONEncode({
				id = id,
				ok = ok,
				result = result,
				error = errMsg,
			}),
		})
	end)
end

local function startPolling()
	local baseUrl = string.gsub(urlBox.Text, "/+$", "")
	local token = tokenBox.Text
	plugin:SetSetting("RenderUrl", baseUrl)
	plugin:SetSetting("BridgeToken", token)

	if baseUrl == "" then
		statusLbl.Text = "Status: Enter Render URL first"
		statusLbl.TextColor3 = Color3.fromRGB(248, 113, 113)
		return
	end

	isConnected = true
	connectBtn.Text = "Disconnect"
	connectBtn.BackgroundColor3 = Color3.fromRGB(220, 38, 38)
	statusLbl.Text = "Status: Connecting..."
	statusLbl.TextColor3 = Color3.fromRGB(250, 204, 21)

	pollThread = task.spawn(function()
		while isConnected do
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

			if not isConnected then break end

			if ok and res.Success then
				statusLbl.Text = "Status: Connected"
				statusLbl.TextColor3 = Color3.fromRGB(74, 222, 128)
				local decodeOk, payload = pcall(function()
					return HttpService:JSONDecode(res.Body)
				end)
				if decodeOk and payload and payload.commands then
					for _, cmd in ipairs(payload.commands) do
						lastCmdLbl.Text = "Last command: " .. tostring(cmd.action)
						local handler = handlers[cmd.action]
						if not handler then
							sendResult(baseUrl, token, cmd.id, false, nil, "Unknown action: " .. tostring(cmd.action))
						else
							local runOk, runRes = pcall(handler, cmd.args or {})
							if runOk then
								sendResult(baseUrl, token, cmd.id, true, runRes, nil)
							else
								sendResult(baseUrl, token, cmd.id, false, nil, tostring(runRes))
							end
						end
					end
				end
			else
				local errText = ok and ("HTTP " .. tostring(res.StatusCode)) or tostring(res)
				statusLbl.Text = "Status: Retry (" .. string.sub(errText, 1, 28) .. ")"
				statusLbl.TextColor3 = Color3.fromRGB(248, 113, 113)
				task.wait(2)
			end
		end
	end)
end

local function stopPolling()
	isConnected = false
	if pollThread then
		pcall(task.cancel, pollThread)
		pollThread = nil
	end
	connectBtn.Text = "Connect"
	connectBtn.BackgroundColor3 = Color3.fromRGB(59, 130, 246)
	statusLbl.Text = "Status: Disconnected"
	statusLbl.TextColor3 = Color3.fromRGB(160, 170, 185)
end

connectBtn.MouseButton1Click:Connect(function()
	if isConnected then
		stopPolling()
	else
		startPolling()
	end
end)

plugin.Unloading:Connect(function()
	stopPolling()
	logConn:Disconnect()
end)
