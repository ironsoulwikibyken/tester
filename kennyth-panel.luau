--!nocheck
-- Panel GUI terpisah untuk fitur Rock:
--   1. ESP Rock   - box + nama + HP + jarak untuk batu yang bisa di-mining
--   2. Auto Farm  - terbang ke batu terdekat, pukul pakai Pickaxe sampai hancur, pindah
-- Masing-masing punya toggle on/off sendiri. Tidak menimpa menu utama.
-- Dijalankan lewat live-reload (label "rock-panel").

local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")

local lp = Players.LocalPlayer

local ESP_CFG = {
	maxDistance = math.huge, -- tanpa batas: semua batu di experience
	boxThickness = 1.5,
	textSize = 14,
	infoSize = 12,
	scanInterval = 1,
}

local FARM_CFG = {
	flySpeed = 45,
	mineDistance = 5,
	maxTargetDistance = math.huge, -- tanpa batas: kejar batu ke mana pun di experience
	attackInterval = 0.1,
	scanInterval = 1,
	stuckLimit = 8,
	blacklistTime = 30,
	oreCheckAt = 0.5, -- saat HP batu <= 50%, cek ore asli yang muncul di dalam batu
	debug = false,
}

----------------------------------------------------------------------
-- helper umum
----------------------------------------------------------------------
local function log(...)
	if FARM_CFG.debug then print("[ROCK]", ...) end
end

local function getChar()
	local c = lp.Character
	if not c then return nil end
	local hrp = c:FindFirstChild("HumanoidRootPart")
	local hum = c:FindFirstChildOfClass("Humanoid")
	if hrp and hum then return c, hrp, hum end
	return nil
end

local function getToolRemote()
	local shared = ReplicatedStorage:FindFirstChild("Shared")
	local packages = shared and shared:FindFirstChild("Packages")
	local knit = packages and packages:FindFirstChild("Knit")
	local services = knit and knit:FindFirstChild("Services")
	local toolService = services and services:FindFirstChild("ToolService")
	local rf = toolService and toolService:FindFirstChild("RF")
	return rf and rf:FindFirstChild("ToolActivated")
end

local function parseHp(text)
	if not text then return nil end
	local num = text:match("([%d,%.]+)")
	if not num then return nil end
	num = num:gsub(",", "")
	return tonumber(num)
end

-- posisi jangkar sebuah batu (Hitbox kalau ada, kalau tidak bounding box)
local function rockPos(host)
	local hit = host:FindFirstChild("Hitbox", true)
	if hit and hit:IsA("BasePart") then return hit.Position end
	if host:IsA("BasePart") then return host.Position end
	if host:IsA("Model") then
		local ok, cf = pcall(function() return (host:GetBoundingBox()) end)
		if ok and cf then return cf.Position end
	end
	return nil
end

-- ore asli yang terlihat di dalam batu (model "Ore" dengan attribute "Ore").
-- Model ini baru dikirim server setelah batu hancur ~50%; nil = belum kelihatan.
local function embeddedOres(host)
	local set
	for _, ch in ipairs(host:GetChildren()) do
		if ch.Name == "Ore" then
			set = set or {}
			local o = ch:GetAttribute("Ore")
			if o then set[o] = true end
		end
	end
	return set
end

----------------------------------------------------------------------
-- ESP ROCK
----------------------------------------------------------------------
local ESP_COLORS = {
	default = Color3.fromRGB(210, 210, 220),
	Crystal = Color3.fromRGB(120, 200, 255),
	Thunder = Color3.fromRGB(255, 220, 80),
	Comet   = Color3.fromRGB(255, 140, 60),
	Soul    = Color3.fromRGB(180, 120, 255),
	Spirit  = Color3.fromRGB(120, 255, 200),
	Glowy   = Color3.fromRGB(255, 230, 120),
	Bamboo  = Color3.fromRGB(120, 220, 140),
	Blossom = Color3.fromRGB(255, 150, 200),
	Hana    = Color3.fromRGB(255, 150, 200),
}

local function rockColor(name)
	for key, color in pairs(ESP_COLORS) do
		if key ~= "default" and string.find(name, key, 1, true) then
			return color
		end
	end
	return ESP_COLORS.default
end

local espOn = false
local espConn = nil
local espAll = {}
local espCache = {}

local function espTrack(obj)
	table.insert(espAll, obj)
	return obj
end

local function espNewSquare(color)
	local s = espTrack(Drawing.new("Square"))
	s.Color = color
	s.Filled = false
	s.Thickness = ESP_CFG.boxThickness
	s.Transparency = 1
	s.Visible = false
	return s
end

local function espNewText(size, color)
	local t = espTrack(Drawing.new("Text"))
	t.Size = size
	t.Color = color
	t.Center = true
	t.Outline = true
	t.Transparency = 1
	t.Visible = false
	return t
end

local function espCreateSet(name)
	local color = rockColor(name)
	return {
		box = espNewSquare(color),
		name = espNewText(ESP_CFG.textSize, color),
		info = espNewText(ESP_CFG.infoSize, Color3.fromRGB(235, 235, 235)),
	}
end

local function espDestroySet(set)
	if not set then return end
	if set.box then set.box:Remove() end
	if set.name then set.name:Remove() end
	if set.info then set.info:Remove() end
end

local function espHide(entry)
	local set = entry.set
	if not set then return end
	set.box.Visible = false
	set.name.Visible = false
	set.info.Visible = false
end

-- bounding box world-space dari host (BasePart atau Model)
local function getBBox(host)
	if host:IsA("BasePart") then
		return host.CFrame, host.Size
	end
	if host:IsA("Model") then
		local ok, cf, size = pcall(function()
			return host:GetBoundingBox()
		end)
		if ok and cf and size and size.Magnitude > 0.1 then
			return cf, size
		end
	end
	return nil, nil
end

local function espScan()
	local seen = {}
	for _, bb in ipairs(workspace:GetDescendants()) do
		if bb:IsA("BillboardGui") and not bb:IsDescendantOf(workspace.Living) then
			local nameLbl = bb:FindFirstChild("rockName", true)
			local hpLbl = bb:FindFirstChild("rockHP", true)
			local host = bb.Parent
			if host and host.Parent and nameLbl and nameLbl:IsA("TextLabel") and nameLbl.Text ~= "" then
				seen[host] = true
				local entry = espCache[host]
				local cf, size = getBBox(host)
				if not entry then
					if cf then
						espCache[host] = {
							name = nameLbl.Text,
							hp = hpLbl and hpLbl.Text or "",
							cf = cf,
							size = size,
						}
					end
				else
					entry.name = nameLbl.Text
					entry.hp = hpLbl and hpLbl.Text or entry.hp
					if cf then entry.cf, entry.size = cf, size end
				end
			end
		end
	end

	for host, entry in pairs(espCache) do
		if not seen[host] then
			espDestroySet(entry.set)
			espCache[host] = nil
		end
	end
end

local function espDraw()
	local char = lp.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if not root then return end
	local myPos = root.Position
	local camera = workspace.CurrentCamera

	for host, entry in pairs(espCache) do
		if not host.Parent then
			espDestroySet(entry.set)
			espCache[host] = nil
		else
			local dist = (entry.cf.Position - myPos).Magnitude
			if dist > ESP_CFG.maxDistance then
				espHide(entry)
			else
				local half = entry.size * 0.5
				local minX, minY = math.huge, math.huge
				local maxX, maxY = -math.huge, -math.huge
				local any = false

				for xi = -1, 1, 2 do
					for yi = -1, 1, 2 do
						for zi = -1, 1, 2 do
							local world = entry.cf * Vector3.new(half.X * xi, half.Y * yi, half.Z * zi)
							local sp, onScreen = camera:WorldToViewportPoint(world)
							if onScreen and sp.Z > 0 then
								minX = math.min(minX, sp.X)
								maxX = math.max(maxX, sp.X)
								minY = math.min(minY, sp.Y)
								maxY = math.max(maxY, sp.Y)
								any = true
							end
						end
					end
				end

				local w, h = maxX - minX, maxY - minY
				if not any or w < 2 or h < 2 then
					espHide(entry)
				else
					local set = entry.set
					if not set then
						set = espCreateSet(entry.name)
						entry.set = set
					end

					set.box.Visible = true
					set.box.Position = Vector2.new(minX, minY)
					set.box.Size = Vector2.new(w, h)

					set.name.Visible = true
					set.name.Position = Vector2.new((minX + maxX) / 2, minY - ESP_CFG.textSize - 4)
					set.name.Text = entry.name

					set.info.Visible = true
					set.info.Position = Vector2.new((minX + maxX) / 2, maxY + 3)
					set.info.Text = string.format("%s  %dm", entry.hp ~= "" and entry.hp or "?", math.floor(dist))
				end
			end
		end
	end
end

local function startEsp()
	if espOn then return end
	espOn = true
	espScan()
	local acc = 0
	espConn = RunService.RenderStepped:Connect(function(dt)
		acc += dt
		if acc >= ESP_CFG.scanInterval then
			acc = 0
			espScan()
		end
		espDraw()
	end)
	print("[ROCK] ESP ON")
end

local function stopEsp()
	if not espOn then return end
	espOn = false
	if espConn then espConn:Disconnect(); espConn = nil end
	for _, entry in pairs(espCache) do
		espDestroySet(entry.set)
	end
	espCache = {}
	for _, obj in ipairs(espAll) do
		if obj then obj:Remove() end
	end
	espAll = {}
	print("[ROCK] ESP OFF")
end

----------------------------------------------------------------------
-- AUTO FARM ROCK
----------------------------------------------------------------------
local farmOn = false
local farmConn = nil
local attachment, mover, align
local target = nil
local miningSince = nil   -- kapan mulai memukul batu ini (timeout hanya saat mining)
local lastAttack = 0
local savedCollide = {}
local lastFlat = Vector3.new(1, 0, 0)
local noclipAcc = 0
local stuckPos, stuckTime = nil, 0
local idleNoTarget = 0 -- berapa lama farm tidak menemukan target (untuk buka blacklist permanen)
local lastIdleClear = 0
local blacklist = {}
local autoCrit = false -- kejar & pukul weak spot (critical) saat muncul di batu target
local critTarget, critPart, critIgnored = nil, nil, nil
local critSince, critLastHp = nil, nil
local minedCount = 0
local rockList = {}
local selectedRocks = {} -- set nama batu yang dipilih; kosong = semua batu
local knownRocks = {}      -- set nama batu yang pernah terlihat
local targetMode = "Terdekat" -- "Terdekat" | "Kuat ke Lemah" | "Lemah ke Kuat"
local refreshDropdown = nil

local rockOreData = {}     -- rockName -> set ore yang bisa keluar dari batu itu
local rockHealthData = {}  -- rockName -> MaxHealth dari data game (fallback)
local oreList = {}         -- semua ore yang bisa keluar dari batu (terurut)
local selectedOres = {}    -- set ore yang dipilih; kosong = semua ore
local refreshOreDropdown = nil

local function anySelected(set) return next(set) ~= nil end

local function noclipOnce()
	local c = lp.Character
	if not c then return end
	for _, d in ipairs(c:GetDescendants()) do
		if d:IsA("BasePart") and d.CanCollide then
			if savedCollide[d] == nil then savedCollide[d] = true end
			d.CanCollide = false
		end
	end
end

local function setCollide(char, off)
	if off then
		for _, d in ipairs(char:GetDescendants()) do
			if d:IsA("BasePart") then
				savedCollide[d] = d.CanCollide
				d.CanCollide = false
			end
		end
	else
		for part, cc in pairs(savedCollide) do
			if part.Parent then part.CanCollide = cc end
		end
		savedCollide = {}
	end
end

local function ensureMover(hrp)
	if not attachment or attachment.Parent ~= hrp then
		if attachment then attachment:Destroy() end
		attachment = Instance.new("Attachment")
		attachment.Name = "RockFarmAttach"
		attachment.Parent = hrp
	end
	if not mover or mover.Parent ~= hrp then
		if mover then mover:Destroy() end
		mover = Instance.new("LinearVelocity")
		mover.Name = "RockFarmMover"
		mover.Attachment0 = attachment
		mover.VelocityConstraintMode = Enum.VelocityConstraintMode.Vector
		mover.RelativeTo = Enum.ActuatorRelativeTo.World
		mover.MaxForce = 1e7
		mover.VectorVelocity = Vector3.zero
		mover.Parent = hrp
	end
	if not align or align.Parent ~= hrp then
		if align then align:Destroy() end
		align = Instance.new("AlignOrientation")
		align.Name = "RockFarmAlign"
		align.Mode = Enum.OrientationAlignmentMode.OneAttachment
		align.Attachment0 = attachment
		align.RigidityEnabled = true
		align.CFrame = CFrame.new()
		align.Parent = hrp
	end
end

local function setVelocity(v)
	if mover then mover.VectorVelocity = v end
end

local function facePoint(hrp, point, lookDown)
	if not align then return end
	local dir = point - hrp.Position
	local flat = Vector3.new(dir.X, 0, dir.Z)
	if flat.Magnitude >= 0.5 then lastFlat = flat.Unit end
	local base = CFrame.lookAt(Vector3.zero, lastFlat)
	if lookDown then
		align.CFrame = base * CFrame.Angles(-math.rad(90), 0, 0)
	else
		align.CFrame = base
	end
end

-- baca tabel loot batu -> ore dari Shared.Data.Rock (client bisa require)
local function loadOreData()
	if next(rockOreData) then return end
	local shared = ReplicatedStorage:FindFirstChild("Shared")
	local data = shared and shared:FindFirstChild("Data")
	local rockModule = data and data:FindFirstChild("Rock")
	if not rockModule then return end
	local ok, res = pcall(require, rockModule)
	if not ok or type(res) ~= "table" then return end
	local union = {}
	for name, info in pairs(res) do
		if type(info) == "table" and type(info.Ores) == "table" then
			local set = {}
			for _, o in ipairs(info.Ores) do
				set[o] = true
				union[o] = true
			end
			rockOreData[name] = set
		end
		if type(info) == "table" and type(info.Health) == "number" then
			rockHealthData[name] = info.Health
		end
	end
	oreList = {}
	for o in pairs(union) do oreList[#oreList+1] = o end
	table.sort(oreList)
end

local function scanRocks()
	local now = os.clock()
	local list = {}
	local namesChanged = false
	for _, bb in ipairs(workspace:GetDescendants()) do
		if bb:IsA("BillboardGui") and not bb:IsDescendantOf(workspace.Living) then
			local nameLbl = bb:FindFirstChild("rockName", true)
			local hpLbl = bb:FindFirstChild("rockHP", true)
			local host = bb.Parent
			if host and host.Parent and nameLbl and nameLbl:IsA("TextLabel") and nameLbl.Text ~= "" then
				if not knownRocks[nameLbl.Text] then
					knownRocks[nameLbl.Text] = true
					namesChanged = true
				end
				local banned = blacklist[host]
				if not banned or now >= banned then
					local pos = rockPos(host)
					if pos then
						local hp = parseHp(hpLbl and hpLbl.Text)
						if hp == nil or hp > 0 then
							-- kalau batu sudah setengah hancur, ore aslinya sudah kelihatan
							table.insert(list, {
								host = host,
								bb = bb,
								name = nameLbl.Text,
								pos = pos,
								ores = embeddedOres(host),
							})
						end
					end
				end
			end
		end
	end
	rockList = list
	if namesChanged and refreshDropdown then
		refreshDropdown()
	end
end

-- "done" hanya kalau batu benar-benar hancur
local function targetState()
	if not target then return "none" end
	local host = target.host
	if not host or not host.Parent then return "done" end
	local bb = target.bb
	if not bb or not bb.Parent then
		bb = host:FindFirstChildOfClass("BillboardGui")
		target.bb = bb
	end
	if not bb then return "done" end
	local hpLbl = bb:FindFirstChild("rockHP", true)
	if not hpLbl then return "unknown" end
	local hp = parseHp(hpLbl.Text)
	if hp ~= nil and hp <= 0 then return "done" end
	return "alive"
end

-- HP target sekarang (angka), nil kalau tidak bisa dibaca
local function targetHp()
	if not target then return nil end
	local host = target.host
	if not host or not host.Parent then return nil end
	local bb = target.bb
	if not bb or not bb.Parent then
		bb = host:FindFirstChildOfClass("BillboardGui")
		target.bb = bb
	end
	local hpLbl = bb and bb:FindFirstChild("rockHP", true)
	return hpLbl and parseHp(hpLbl.Text)
end

-- sisa HP target dalam persen (0..1), nil kalau tidak bisa dibaca
local function targetHpRatio()
	if not target then return nil end
	local maxHp = target.host:GetAttribute("MaxHealth")
	local hp = targetHp()
	if not maxHp or maxHp <= 0 or not hp then return nil end
	return hp / maxHp
end

local function rockMaxHp(host, name)
	local m = host:GetAttribute("MaxHealth")
	if m and m > 0 then return m end
	return rockHealthData[name] or 0
end

local function pickTarget(hrp)
	local now = os.clock()
	local best, bestDist, bestHp
	for _, r in ipairs(rockList) do
		local host = r.host
		local banned = blacklist[host]
		local ok = host and host.Parent and (not banned or now >= banned)
		if ok and anySelected(selectedRocks) and not selectedRocks[r.name] then
			ok = false
		end
		if ok and anySelected(selectedOres) then
			local ores = r.ores or rockOreData[r.name]
			local match = false
			if ores then
				for o in pairs(selectedOres) do
					if ores[o] then match = true; break end
				end
			end
			if not match then ok = false end
		end
		if ok then
			local bb = host:FindFirstChildOfClass("BillboardGui")
			if not bb then
				ok = false
			else
				local hpLbl = bb:FindFirstChild("rockHP", true)
				local hp = hpLbl and parseHp(hpLbl.Text)
				if hp ~= nil and hp <= 0 then ok = false end
			end
		end
		if ok then
			local d = (r.pos - hrp.Position).Magnitude
			if d <= FARM_CFG.maxTargetDistance then
				local hp = 0
				if targetMode ~= "Terdekat" then
					hp = rockMaxHp(host, r.name)
				end
				local better
				if not best then
					better = true
				elseif targetMode == "Kuat ke Lemah" then
					better = hp > bestHp or (hp == bestHp and d < bestDist)
				elseif targetMode == "Lemah ke Kuat" then
					better = hp < bestHp or (hp == bestHp and d < bestDist)
				else
					better = d < bestDist
				end
				if better then best, bestDist, bestHp = r, d, hp end
			end
		end
	end
	return best, bestDist
end

local function attemptEquipPickaxe()
	local c, _, hum = getChar()
	if not c or not hum then return end
	if c:FindFirstChild("Pickaxe") then return end
	local bp = lp:FindFirstChild("Backpack")
	local pick = bp and bp:FindFirstChild("Pickaxe")
	if pick then
		pcall(function() hum:EquipTool(pick) end)
	end
end

local function attackRock()
	if os.clock() - lastAttack < FARM_CFG.attackInterval then return end
	lastAttack = os.clock()

	local c = lp.Character
	local tool = c and c:FindFirstChildWhichIsA("Tool")
	if not tool or tool.Name ~= "Pickaxe" then
		attemptEquipPickaxe()
		return
	end

	local remote = getToolRemote()
	if not remote then return end

	pcall(function()
		remote:InvokeServer("Pickaxe", false)
	end)
end

local function farmStep(dt)
	local c, hrp, hum = getChar()
	if not c then return end
	if not mover or mover.Parent ~= hrp then
		ensureMover(hrp)
		hum.PlatformStand = true
		hum.AutoRotate = false
		setCollide(c, true)
	end

	noclipAcc += dt
	if noclipAcc >= 0.25 then
		noclipAcc = 0
		noclipOnce()
	end

	if hum.Health <= 0 then
		setVelocity(Vector3.zero)
		return
	end

	if target then
		local st = targetState()
		if st == "done" then
			log("selesai:", target.name)
			minedCount += 1
			target = nil
			miningSince = nil
			stuckPos, stuckTime = nil, 0
		end
	end

	-- ore asli muncul setelah batu hancur ~50%: kalau yang dicari tidak ada,
	-- tinggalkan batu ini dan cari batu lain (batu tidak dihancurkan penuh)
	if target and anySelected(selectedOres) and not target.oreConfirmed then
		local ratio = targetHpRatio()
		if ratio and ratio <= FARM_CFG.oreCheckAt then
			local ores = embeddedOres(target.host)
			if ores then
				local match = false
				for o in pairs(selectedOres) do
					if ores[o] then match = true; break end
				end
				if match then
					target.oreConfirmed = true
					log("ore cocok di", target.name)
				else
					log("ore tidak ada, pindah:", target.name)
					-- isi ore batu tidak akan berubah: jangan pernah kembali selama filter ini aktif
					blacklist[target.host] = math.huge
					target = nil
					miningSince = nil
					stuckPos, stuckTime = nil, 0
					setVelocity(Vector3.zero)
				end
			end
		end
	end

	-- AUTO CRITICAL HIT: weak spot muncul di permukaan batu -> kejar & pukul tepat di situ.
	-- Dibatasi: kalau tidak ada progres damage, weak spot diabaikan supaya farm tidak macet.
	if autoCrit and target then
		if critTarget ~= target then
			critTarget = target
			critPart, critIgnored = nil, nil
			critSince, critLastHp = nil, nil
		end
		local crit = target.host:FindFirstChild("RockCritical", true)
		if not crit then
			critPart, critIgnored = nil, nil
			critSince = nil
		elseif crit:IsA("BasePart") and crit ~= critIgnored then
			if critPart ~= crit then
				critPart = crit
				critSince = os.clock()
				critLastHp = nil
			end
			local hpNow = targetHp()
			if hpNow and critLastHp and hpNow < critLastHp then
				-- damage tetap masuk saat mengejar: boleh lanjut
				critSince = os.clock()
				miningSince = os.clock()
			end
			critLastHp = hpNow
			if critSince and os.clock() - critSince > 6 then
				critIgnored = crit
				log("weak spot buntu, abaikan:", target.name)
			else
				local normal = Vector3.new(
					crit:GetAttribute("surfaceX") or 0,
					crit:GetAttribute("surfaceY") or 0,
					crit:GetAttribute("surfaceZ") or 0
				)
				if normal.Magnitude < 0.1 then
					normal = crit.Position - target.pos
				end
				normal = normal.Magnitude > 0.1 and normal.Unit or Vector3.yAxis
				local stand = crit.Position + normal * 2.6
				local delta = stand - hrp.Position
				facePoint(hrp, crit.Position)
				attackRock()
				if delta.Magnitude > 1.2 then
					setVelocity(delta.Unit * math.min(FARM_CFG.flySpeed, math.max(delta.Magnitude * 3, 12)))
				else
					setVelocity(Vector3.zero)
				end
				return
			end
		end
	end

	if not target then
		local r, d = pickTarget(hrp)
		if not r then
			setVelocity(Vector3.zero)
			facePoint(hrp, hrp.Position + hrp.CFrame.LookVector * 10)
			-- tidak ada batu yang cocok: kalau kelamaan, buka blacklist permanen
			-- (batu yang ore-nya mismatch bisa respawn/refresh; jangan dikunci selamanya)
			idleNoTarget += dt
			if idleNoTarget - lastIdleClear > 5 then
				lastIdleClear = idleNoTarget
				for host, until_ in pairs(blacklist) do
					if until_ == math.huge then blacklist[host] = nil end
				end
			end
			return
		end
		idleNoTarget = 0
		lastIdleClear = 0
		target = r
		miningSince = nil
		stuckPos, stuckTime = nil, 0
		log("target:", r.name, string.format("%.0f studs", d))
	end

	local aim = target.pos
	local dist = (aim - hrp.Position).Magnitude

	if dist > FARM_CFG.mineDistance then
		miningSince = nil
		local dir = aim - hrp.Position
		facePoint(hrp, aim)
		local speed = math.min(FARM_CFG.flySpeed, math.max(dir.Magnitude * 2, 8))
		setVelocity(dir.Unit * speed)

		if not stuckPos then
			stuckPos = hrp.Position
			stuckTime = 0
		end
		if (hrp.Position - stuckPos).Magnitude >= 2 then
			stuckPos = hrp.Position
			stuckTime = 0
		else
			stuckTime += dt
		end
		if stuckTime >= FARM_CFG.stuckLimit then
			log("tidak terjangkau, skip:", target.name)
			blacklist[target.host] = os.clock() + FARM_CFG.blacklistTime
			target = nil
			stuckPos, stuckTime = nil, 0
			setVelocity(Vector3.zero)
		end
	else
		setVelocity(Vector3.zero)
		facePoint(hrp, aim)
		if not miningSince then miningSince = os.clock() end
		local since = miningSince
		-- selama HP masih turun, batu masih progres: jangan dianggap kelamaan
		local hpNow = targetHp()
		if hpNow and target.lastHp and hpNow < target.lastHp then
			miningSince = os.clock()
			since = miningSince
		end
		target.lastHp = hpNow
		attackRock()
		-- batu yang tidak hancur-hancur (misal tidak kena hitbox) di-skip
		if target and miningSince == since and os.clock() - since > 20 then
			log("kelamaan, skip:", target.name)
			blacklist[target.host] = os.clock() + FARM_CFG.blacklistTime
			target = nil
			miningSince = nil
			stuckPos, stuckTime = nil, 0
		end
	end
end

local function startFarm()
	if farmOn then return end
	farmOn = true
	target = nil
	miningSince = nil
	blacklist = {}
	idleNoTarget = 0
	lastIdleClear = 0
	stuckPos, stuckTime = nil, 0
	noclipAcc = 0
	lastAttack = 0

	local c, hrp, hum = getChar()
	if c then
		hum.PlatformStand = true
		hum.AutoRotate = false
		setCollide(c, true)
		ensureMover(hrp)
		attemptEquipPickaxe()
	end
	scanRocks()
	local acc = 0
	farmConn = RunService.RenderStepped:Connect(function(dt)
		acc += dt
		if acc >= FARM_CFG.scanInterval then
			acc = 0
			scanRocks()
		end
		farmStep(dt)
	end)
	print("[ROCK] FARM ON")
end

local function stopFarm()
	if not farmOn then return end
	farmOn = false
	if farmConn then farmConn:Disconnect(); farmConn = nil end
	setVelocity(Vector3.zero)
	local c, _, hum = getChar()
	if c then setCollide(c, false) end
	if hum then hum.PlatformStand = false; hum.AutoRotate = true end
	if align then align:Destroy(); align = nil end
	if mover then mover:Destroy(); mover = nil end
	if attachment then attachment:Destroy(); attachment = nil end
	target = nil
	miningSince = nil
	print("[ROCK] FARM OFF -", minedCount, "batu ditambang")
end

----------------------------------------------------------------------
-- GUI
----------------------------------------------------------------------
----------------------------------------------------------------------
-- MOB ESP (mob di workspace.Living)
----------------------------------------------------------------------
local MOB_ESP_CFG = {
	maxDistance = 900,
	boxThickness = 1.5,
	textSize = 14,
	infoSize = 12,
	healthBarWidth = 3,
	healthBarGap = 6,
}

local MOB_ESP_COLORS = {
	default = Color3.fromRGB(255, 70, 70),
	Delver  = Color3.fromRGB(80, 170, 255),
	Elite   = Color3.fromRGB(255, 165, 40),
	Brute   = Color3.fromRGB(195, 95, 255),
}

local function mobColor(name)
	for key, color in pairs(MOB_ESP_COLORS) do
		if key ~= "default" and string.find(name, key, 1, true) then
			return color
		end
	end
	return MOB_ESP_COLORS.default
end

local mobEspOn = false
local mobEspCache = {}
local mobEspAll = {}
local mobEspScanAcc = 0

local function mobEspTrack(obj)
	table.insert(mobEspAll, obj)
	return obj
end

local function mobEspNewLine(color)
	local l = mobEspTrack(Drawing.new("Line"))
	l.Color = color
	l.Thickness = MOB_ESP_CFG.boxThickness
	l.Transparency = 1
	l.Visible = false
	return l
end

local function mobEspNewText(size, color)
	local t = mobEspTrack(Drawing.new("Text"))
	t.Size = size
	t.Color = color
	t.Center = true
	t.Outline = true
	t.Transparency = 1
	t.Visible = false
	return t
end

local function mobEspNewSquare(color, filled)
	local s = mobEspTrack(Drawing.new("Square"))
	s.Color = color
	s.Filled = filled ~= false
	s.Thickness = 1
	s.Transparency = 1
	s.Visible = false
	return s
end

local function mobEspCreateVisual(name)
	local color = mobColor(name)
	local set = {
		box = {},
		color = color,
		name = mobEspNewText(MOB_ESP_CFG.textSize, color),
		info = mobEspNewText(MOB_ESP_CFG.infoSize, Color3.fromRGB(235, 235, 235)),
		hpBg = mobEspNewSquare(Color3.fromRGB(0, 0, 0), true),
		hpFg = mobEspNewSquare(Color3.fromRGB(60, 220, 120), true),
	}
	for i = 1, 4 do
		set.box[i] = mobEspNewLine(color)
	end
	set.objs = {
		set.box[1], set.box[2], set.box[3], set.box[4],
		set.name, set.info, set.hpBg, set.hpFg,
	}
	return set
end

local function mobEspDestroySet(set)
	for _, obj in ipairs(set.objs) do
		if obj then obj:Remove() end
	end
end

local function mobEspComputeCorners(model)
	local pp = model.PrimaryPart or model:FindFirstChildWhichIsA("BasePart", true)
	if not pp then return nil, nil end

	local inv = pp.CFrame:Inverse()
	local minV = Vector3.new(math.huge, math.huge, math.huge)
	local maxV = Vector3.new(-math.huge, -math.huge, -math.huge)

	for _, part in ipairs(model:GetDescendants()) do
		if part:IsA("BasePart") then
			local size, cf = part.Size, part.CFrame
			for xi = -1, 1, 2 do
				for yi = -1, 1, 2 do
					for zi = -1, 1, 2 do
						local localPos = inv * (cf * Vector3.new(size.X * xi / 2, size.Y * yi / 2, size.Z * zi / 2))
						minV = Vector3.new(math.min(minV.X, localPos.X), math.min(minV.Y, localPos.Y), math.min(minV.Z, localPos.Z))
						maxV = Vector3.new(math.max(maxV.X, localPos.X), math.max(maxV.Y, localPos.Y), math.max(maxV.Z, localPos.Z))
					end
				end
			end
		end
	end

	if minV.X == math.huge then return nil, nil end

	local corners = {}
	for _, x in ipairs({ minV.X, maxV.X }) do
		for _, y in ipairs({ minV.Y, maxV.Y }) do
			for _, z in ipairs({ minV.Z, maxV.Z }) do
				table.insert(corners, Vector3.new(x, y, z))
			end
		end
	end

	return pp, corners
end

local function mobEspHide(set)
	for _, l in ipairs(set.box) do l.Visible = false end
	set.name.Visible = false
	set.info.Visible = false
	set.hpBg.Visible = false
	set.hpFg.Visible = false
end

local function mobEspScan()
	local playerChars = {}
	for _, plr in ipairs(Players:GetPlayers()) do
		if plr.Character then playerChars[plr.Character] = true end
	end

	local seen = {}
	local folder = workspace:FindFirstChild("Living")
	if folder then
		for _, model in ipairs(folder:GetChildren()) do
			local hum = model:FindFirstChildOfClass("Humanoid")
			if hum and not playerChars[model] then
				seen[model] = true
				local entry = mobEspCache[model]
				if not entry then
					local pp, corners = mobEspComputeCorners(model)
					if pp and corners then
						mobEspCache[model] = {
							hum = hum,
							refPart = pp,
							corners = corners,
							set = mobEspCreateVisual(model.Name),
						}
					end
				elseif entry.hum.Parent ~= model then
					entry.hum = hum
				end
			end
		end
	end

	for model, entry in pairs(mobEspCache) do
		if not seen[model] then
			mobEspDestroySet(entry.set)
			mobEspCache[model] = nil
		end
	end
end

local function mobEspDraw()
	local char = lp.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	local cam = workspace.CurrentCamera
	if not root or not cam then return end
	local myPos = root.Position

	for model, entry in pairs(mobEspCache) do
		local hum, set, pp = entry.hum, entry.set, entry.refPart
		local valid = model.Parent and pp and pp.Parent and hum and hum.Parent
			and hum.Health > 0 and model:IsDescendantOf(workspace)

		local dist = valid and (pp.Position - myPos).Magnitude or math.huge
		if not valid or dist > MOB_ESP_CFG.maxDistance then
			mobEspHide(set)
		else
			local cf = pp.CFrame
			local minX, minY = math.huge, math.huge
			local maxX, maxY = -math.huge, -math.huge
			local any = false

			for _, c in ipairs(entry.corners) do
				local sp, onScreen = cam:WorldToViewportPoint(cf * c)
				if onScreen and sp.Z > 0 then
					minX = math.min(minX, sp.X)
					maxX = math.max(maxX, sp.X)
					minY = math.min(minY, sp.Y)
					maxY = math.max(maxY, sp.Y)
					any = true
				end
			end

			local w, h = maxX - minX, maxY - minY
			if not any or w < 2 or h < 2 then
				mobEspHide(set)
			else
				local x1, y1, x2, y2 = minX, minY, maxX, maxY
				local tl, tr, bl, br = set.box[1], set.box[2], set.box[3], set.box[4]
				tl.Visible, tr.Visible, bl.Visible, br.Visible = true, true, true, true
				tl.From = Vector2.new(x1, y1); tl.To = Vector2.new(x2, y1)
				tr.From = Vector2.new(x2, y1); tr.To = Vector2.new(x2, y2)
				bl.From = Vector2.new(x2, y2); bl.To = Vector2.new(x1, y2)
				br.From = Vector2.new(x1, y2); br.To = Vector2.new(x1, y1)

				set.name.Visible = true
				set.name.Position = Vector2.new((x1 + x2) / 2, y1 - MOB_ESP_CFG.textSize - 4)
				set.name.Text = model.Name

				local ratio = math.clamp(hum.Health / math.max(hum.MaxHealth, 1), 0, 1)
				local bw = MOB_ESP_CFG.healthBarWidth
				local hx = x1 - MOB_ESP_CFG.healthBarGap - bw
				set.hpBg.Visible = true
				set.hpBg.Position = Vector2.new(hx, y1)
				set.hpBg.Size = Vector2.new(bw, h)
				local fh = math.max(h * ratio, 1)
				set.hpFg.Visible = true
				set.hpFg.Position = Vector2.new(hx, y1 + (h - fh))
				set.hpFg.Size = Vector2.new(bw, fh)

				set.info.Visible = true
				set.info.Text = string.format("%d/%d  %dm", math.floor(hum.Health), math.floor(hum.MaxHealth), math.floor(dist))
				set.info.Position = Vector2.new((x1 + x2) / 2, y2 + 3)
			end
		end
	end
end

local function startMobESP()
	if mobEspOn then return end
	mobEspOn = true
	mobEspCache = {}
	mobEspAll = {}
	mobEspScanAcc = 0
	mobEspScan()
	print("[MOB] ESP ON")
end

local function stopMobESP()
	if not mobEspOn then return end
	mobEspOn = false
	for _, entry in pairs(mobEspCache) do
		mobEspDestroySet(entry.set)
	end
	mobEspCache = {}
	for _, obj in ipairs(mobEspAll) do
		if obj then obj:Remove() end
	end
	mobEspAll = {}
	print("[MOB] ESP OFF")
end

----------------------------------------------------------------------
-- AUTO FARM MOB (terbang ke atas mob, telungkup, serang)
----------------------------------------------------------------------
local MOB_CFG = {
	flySpeed = 45,
	mode = "above",           -- "above" = telungkup di atas mob, "front" = berdiri di depan mob
	hitDistance = 3,          -- jarak hit ke mob (stud): 0 = nempel badan mob, makin besar makin jauh/tinggi
	attackInterval = 0.1,      -- sama seperti hold LMB di game
	maxTargetDistance = 2000,
	lockRotation = true,
	freezeAnimations = true,
}

local mobFarmOn = false
local mobFarmState = "travel"
local mobTarget = nil
local mobLastAttack = 0
local mobTopCache = {}
local mobAnimatorConn, mobAnimatorRef = nil, nil
local mobAttackTask = nil
local mobAttackCount = 0
local mobNoclipAcc, mobAnimAcc = 0, 0
local mobStuckPos, mobStuckTime, mobUnstuckUntil = nil, 0, 0

local function mobLog(...)
	print("[MOB]", ...)
end

local function getMobs()
	local list, chars = {}, {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character then chars[p.Character] = true end
	end
	local living = workspace:FindFirstChild("Living")
	if living then
		for _, m in ipairs(living:GetChildren()) do
			local hum = m:FindFirstChildOfClass("Humanoid")
			local pp = m.PrimaryPart
			if hum and hum.Health > 0 and pp and not chars[m] then
				table.insert(list, { model = m, hum = hum, part = pp })
			end
		end
	end
	return list
end

local function nearestMob(myPos)
	local best, bestDist
	for _, m in ipairs(getMobs()) do
		local d = (m.part.Position - myPos).Magnitude
		if d <= MOB_CFG.maxTargetDistance and (not bestDist or d < bestDist) then
			best, bestDist = m, d
		end
	end
	return best, bestDist
end

local function mobTopY(mob)
	local now = os.clock()
	local cached = mobTopCache[mob.model]
	if cached and now - cached.t < 0.5 then
		return cached.y
	end
	local ok, cf, size = pcall(function()
		local a, b = mob.model:GetBoundingBox()
		return a, b
	end)
	local y
	if ok and cf and size then
		y = cf.Position.Y + size.Y * 0.5
	else
		y = mob.part.Position.Y + 3
	end
	mobTopCache[mob.model] = { y = y, t = now }
	return y
end

local function aimPoint(mob)
	local mp = mob.part.Position
	return Vector3.new(mp.X, mobTopY(mob) + MOB_CFG.hitDistance, mp.Z)
end

local function freezeAnims(hum)
	if not MOB_CFG.freezeAnimations then return end
	local animator = hum:FindFirstChildOfClass("Animator")
	if not animator then return end
	for _, track in ipairs(animator:GetPlayingAnimationTracks()) do
		track:Stop(0)
	end
end

local function hookAnimator(hum)
	if not MOB_CFG.freezeAnimations then return end
	local animator = hum:FindFirstChildOfClass("Animator")
	if not animator then return end
	if mobAnimatorRef == animator and mobAnimatorConn then return end
	if mobAnimatorConn then mobAnimatorConn:Disconnect() end
	mobAnimatorRef = animator
	mobAnimatorConn = animator.AnimationPlayed:Connect(function(track)
		if mobFarmState ~= "attack" then
			track:Stop(0)
		end
	end)
end

local function attemptEquipWeapon()
	local c, _, hum = getChar()
	if not c or not hum then return end
	if c:FindFirstChild("Weapon") then return end
	local bp = lp:FindFirstChild("Backpack")
	local wpn = bp and bp:FindFirstChild("Weapon")
	if wpn then
		pcall(function() hum:EquipTool(wpn) end)
	end
end

local function mobAttack()
	mobLastAttack = os.clock()

	local c = lp.Character
	local tool = c and c:FindFirstChildWhichIsA("Tool")
	if not tool or tool.Name ~= "Weapon" then
		attemptEquipWeapon()
		return
	end

	local remote = getToolRemote()
	if not remote then return end

	pcall(function()
		remote:InvokeServer("Weapon", false)
		mobAttackCount += 1
	end)
end

local function startMobAttackLoop()
	if mobAttackTask then return end
	mobAttackTask = task.spawn(function()
		while mobFarmOn do
			if mobFarmState == "attack" then
				mobAttack()
			end
			task.wait(MOB_CFG.attackInterval)
		end
		mobAttackTask = nil
	end)
end

local function startMobFarm()
	if mobFarmOn then return end
	mobFarmOn = true
	mobFarmState = "travel"
	mobTarget = nil
	mobNoclipAcc, mobAnimAcc = 0, 0
	mobStuckPos, mobStuckTime, mobUnstuckUntil = nil, 0, 0

	local c, hrp, hum = getChar()
	if c then
		hum.PlatformStand = true
		hum.AutoRotate = false
		setCollide(c, true)
		ensureMover(hrp)
		hookAnimator(hum)
	end
	print("[MOB] FARM ON")
end

local function stopMobFarm()
	if not mobFarmOn then return end
	mobFarmOn = false
	mobFarmState = "travel"
	mobTarget = nil
	setVelocity(Vector3.zero)

	local c, _, hum = getChar()
	if c then setCollide(c, false) end
	if hum then hum.PlatformStand = false; hum.AutoRotate = true end
	if align then align:Destroy(); align = nil end
	if mobAnimatorConn then mobAnimatorConn:Disconnect(); mobAnimatorConn = nil end
	mobAnimatorRef = nil
	if mover then mover:Destroy(); mover = nil end
	if attachment then attachment:Destroy(); attachment = nil end
	mobTopCache = {}
	print("[MOB] FARM OFF")
end

local function mobFarmStep(dt)
	local c, hrp, hum = getChar()
	if not c then return end
	if not mover or mover.Parent ~= hrp then
		ensureMover(hrp)
		hum.PlatformStand = true
		hum.AutoRotate = false
		setCollide(c, true)
		hookAnimator(hum)
	end

	mobNoclipAcc += dt
	if mobNoclipAcc >= 0.25 then
		mobNoclipAcc = 0
		noclipOnce()
	end

	if hum.Health <= 0 then
		setVelocity(Vector3.zero)
		return
	end

	if os.clock() < mobUnstuckUntil then
		setVelocity(Vector3.new(0, MOB_CFG.flySpeed, 0))
		return
	end

	if mobTarget then
		local mh = mobTarget.hum
		if not mobTarget.model.Parent or not mh or not mh.Parent or mh.Health <= 0 then
			mobLog("mob mati:", mobTarget.model.Name)
			mobTarget = nil
			mobFarmState = "travel"
		end
	end
	if not mobTarget then
		mobTarget = nearestMob(hrp.Position)
		if not mobTarget then
			setVelocity(Vector3.zero)
			if MOB_CFG.lockRotation then facePoint(hrp, hrp.Position + hrp.CFrame.LookVector * 10, false) end
			return
		end
		mobFarmState = "travel"
		mobLog("target:", mobTarget.model.Name)
	end

	local mobPos = mobTarget.part.Position
	local mode = MOB_CFG.mode
	local aim, reach, prone

	if mode == "front" then
		-- titik di depan mob, setinggi mob, sejauh setting "jarak hit ke mob"
		local flat = Vector3.new(hrp.Position.X - mobPos.X, 0, hrp.Position.Z - mobPos.Z)
		if flat.Magnitude < 0.5 then flat = Vector3.new(1, 0, 0) end
		local side = mobPos + flat.Unit * MOB_CFG.hitDistance
		aim = Vector3.new(side.X, mobPos.Y, side.Z)
		reach = 1.5
		prone = false
	else
		-- di ATAS kepala mob (telungkup): 0 = di badan, makin besar makin tinggi
		aim = aimPoint(mobTarget)
		reach = 1.5
		prone = true
	end

	local aimDist = (aim - hrp.Position).Magnitude

	if aimDist <= reach then
		if mobFarmState ~= "attack" then
			mobLog("serang:", mode, mobTarget.model.Name, math.floor(aimDist))
		end
		mobFarmState = "attack"
		if aimDist > 0.8 then
			setVelocity((aim - hrp.Position).Unit * math.min(MOB_CFG.flySpeed, aimDist * 4))
		else
			setVelocity(Vector3.zero)
		end
		if MOB_CFG.lockRotation then
			facePoint(hrp, mobPos, prone)
		end
		if not mobAttackTask then
			startMobAttackLoop()
		end
		return
	end

	mobFarmState = "travel"

	if MOB_CFG.freezeAnimations then
		mobAnimAcc += dt
		if mobAnimAcc >= 0.2 then
			mobAnimAcc = 0
			freezeAnims(hum)
		end
	end
	if MOB_CFG.lockRotation then
		facePoint(hrp, mobPos, prone)
	end

	if mobStuckPos and (hrp.Position - mobStuckPos).Magnitude < 1.0 then
		mobStuckTime += dt
	else
		mobStuckPos = hrp.Position
		mobStuckTime = 0
	end
	if mobStuckTime > 1.2 then
		mobLog("nyangkut, naik dulu")
		mobUnstuckUntil = os.clock() + 0.5
		mobStuckTime = 0
		mobStuckPos = nil
		return
	end

	local move = aim - hrp.Position
	if move.Magnitude < 0.5 then
		setVelocity(Vector3.zero)
	else
		local step = math.min(MOB_CFG.flySpeed, move.Magnitude * 4)
		setVelocity(move.Unit * step)
	end
end

----------------------------------------------------------------------
-- AUTO REVEAL + AUTO RETRY (layar akhir raid)
----------------------------------------------------------------------
local RETRY_CFG = {
	revealDelay = 1.0,   -- detik setelah layar end muncul sebelum auto reveal
	afterReveal = 4.0,   -- detik SETELAH reveal sebelum auto retry (bisa diatur di panel)
	cooldown = 5,        -- jeda pengaman antar retry
}

local retryOn = false
local revealOn = false
local screenOpen = false
local screenSeenAt = nil
local revealedAt = nil
local retryAttempts = 0
local retryLastAt = nil
local RETRY_MAX_ATTEMPTS = 3
local retryCount = 0
local revealCount = 0
local retryLast = "-"
local revealLast = "-"

local function getRewardFrame()
	local pg = lp:FindFirstChild("PlayerGui")
	local rr = pg and pg:FindFirstChild("RaidRewards")
	if not rr or not rr:IsA("ScreenGui") or not rr.Enabled then return nil end
	local main = rr:FindFirstChild("Mainframe")
	if not main or not main.Visible then return nil end
	return main:FindFirstChild("Frame")
end

local function getRetryButton()
	local frame = getRewardFrame()
	local btn = frame and frame:FindFirstChild("Retry")
	if not btn or not btn.Visible or not btn.Interactable then return nil end
	return btn
end

local function getRevealButton()
	local frame = getRewardFrame()
	local btn = frame and frame:FindFirstChild("RevealAll")
	if not btn or not btn.Visible then return nil end
	return btn
end

local function fireAutoReveal(btn)
	local ok, err = pcall(function()
		local InputAction = require(ReplicatedStorage.Shared.InputAction)
		local UIKeybinds = require(ReplicatedStorage.Shared.Data.UIKeybinds)
		local action = InputAction:Button(btn, UIKeybinds.Close)
		action.Activated:Fire(btn)
	end)

	if ok then
		revealCount += 1
		revealLast = os.date("%H:%M:%S")
		print("[REVEAL] reveal terkirim (total " .. revealCount .. ")")
	else
		revealLast = "gagal"
		warn("[REVEAL] gagal:", err)
	end
end

local function fireAutoRetry()
	local ok, err = pcall(function()
		local Knit = require(ReplicatedStorage.Shared.Packages.Knit)
		local raid = Knit.GetService("RaidService")

		local voteMode = false
		pcall(function()
			local RaidVote = require(ReplicatedStorage.Shared.Data.RaidVote)
			voteMode = RaidVote.IsOn and RaidVote.IsOn() or false
		end)

		if voteMode then
			raid:Vote("Retry")
		else
			raid:Retry()
		end
	end)

	if ok then
		retryCount += 1
		retryLast = os.date("%H:%M:%S")
		print("[RETRY] retry terkirim (total " .. retryCount .. ")")
	else
		retryLast = "gagal"
		warn("[RETRY] gagal:", err)
	end
end

local function resetScreen()
	screenOpen = false
	screenSeenAt = nil
	revealedAt = nil
	retryAttempts = 0
	retryLastAt = nil
end

local function retryStep()
	local now = os.clock()
	local frame = getRewardFrame()

	-- reset hanya kalau layar end benar-benar tertutup, bukan saat tombolnya transisi
	if not frame then
		if screenOpen then resetScreen() end
		return
	end

	local btn = getRetryButton()
	local revealBtn = getRevealButton()

	if not screenOpen then
		screenOpen = true
		screenSeenAt = now
		revealedAt = nil
		retryAttempts = 0
		retryLastAt = nil
		print("[RETRY] layar end terdeteksi - reveal " .. RETRY_CFG.revealDelay .. "s, retry " .. RETRY_CFG.afterReveal .. "s setelah reveal")
	end

	-- 1) auto reveal dulu
	if revealOn and revealBtn and not revealedAt and now - screenSeenAt >= RETRY_CFG.revealDelay then
		fireAutoReveal(revealBtn)
		revealedAt = now
	end

	-- 2) retry dihitung dari reveal (kalau reveal jalan), bukan dari layar muncul
	if retryOn and btn and retryAttempts < RETRY_MAX_ATTEMPTS then
		local base = if retryLastAt
			then retryLastAt + RETRY_CFG.cooldown
			else (revealedAt or screenSeenAt) + RETRY_CFG.afterReveal
		if now >= base then
			fireAutoRetry()
			retryAttempts += 1
			retryLastAt = now
		end
	end
end

local function startAutoRetry()
	if retryOn then return end
	retryOn = true
	resetScreen()
	print("[MENU] AUTO RETRY ON")
end

local function stopAutoRetry()
	if not retryOn then return end
	retryOn = false
	resetScreen()
	print("[MENU] AUTO RETRY OFF")
end

local function startAutoReveal()
	if revealOn then return end
	revealOn = true
	resetScreen()
	print("[MENU] AUTO REVEAL ON")
end

local function stopAutoReveal()
	if not revealOn then return end
	revealOn = false
	resetScreen()
	print("[MENU] AUTO REVEAL OFF")
end

local function setRetryAfter(v)
	RETRY_CFG.afterReveal = math.clamp(tonumber(v) or RETRY_CFG.afterReveal, 0, 60)
end


----------------------------------------------------------------------
-- GUI: panel tab (Main / Mining / Mob / Settings)
----------------------------------------------------------------------
local function buildUI()
local THEME = {
	bg = Color3.fromRGB(9, 9, 11),
	content = Color3.fromRGB(16, 16, 19),
	row = Color3.fromRGB(21, 21, 25),
	rowHover = Color3.fromRGB(28, 28, 33),
	line = Color3.fromRGB(34, 34, 40),
	accent = Color3.fromRGB(255, 190, 60),
	accentDim = Color3.fromRGB(52, 38, 12),
	accentSoft = Color3.fromRGB(255, 224, 150),
	text = Color3.fromRGB(232, 232, 238),
	muted = Color3.fromRGB(134, 134, 146),
	off = Color3.fromRGB(38, 38, 44),
}

local function round(obj, r)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, r)
	c.Parent = obj
	return c
end

local function stroke(obj, color, thickness)
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = thickness or 1
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = obj
	return s
end

local PANEL_W, PANEL_H = 720, 420

local playerGui = lp:FindFirstChild("PlayerGui") or lp:WaitForChild("PlayerGui")
local panelGui = Instance.new("ScreenGui")
panelGui.Name = "KennythPanel"
panelGui.ResetOnSpawn = false
panelGui.IgnoreGuiInset = true
panelGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
panelGui.DisplayOrder = 50
panelGui.Parent = playerGui

local panel = Instance.new("Frame")
panel.Name = "Panel"
panel.Size = UDim2.fromOffset(PANEL_W, PANEL_H)
panel.Position = UDim2.new(0.5, -PANEL_W / 2, 0.5, -PANEL_H / 2)
panel.BackgroundColor3 = THEME.bg
panel.BorderSizePixel = 0
panel.Parent = panelGui
round(panel, 12)
stroke(panel, Color3.fromRGB(38, 38, 44), 1)

local uiScale = Instance.new("UIScale")
uiScale.Scale = 1
uiScale.Parent = panel

-- rail kiri: logo, ikon dekoratif, profil; sekaligus pegangan geser panel
local rail = Instance.new("Frame")
rail.Size = UDim2.fromOffset(54, PANEL_H)
rail.BackgroundTransparency = 1
rail.Parent = panel

-- logo K emas: pakai file gambar kalau executor mendukung getcustomasset
local LOGO_ASSET = nil
pcall(function()
	if type(getcustomasset) == "function" then
		LOGO_ASSET = getcustomasset("KLogo.png")
	end
end)

local logo = Instance.new(LOGO_ASSET and "ImageLabel" or "TextLabel")
logo.Size = UDim2.fromOffset(34, 34)
logo.Position = UDim2.fromOffset(10, 11)
logo.BackgroundTransparency = 1
logo.Parent = rail
if LOGO_ASSET then
	logo.Image = LOGO_ASSET
	logo.ScaleType = Enum.ScaleType.Fit
else
	logo.BackgroundColor3 = THEME.accent
	logo.BorderSizePixel = 0
	logo.Font = Enum.Font.GothamBold
	logo.TextSize = 16
	logo.TextColor3 = Color3.fromRGB(15, 15, 18)
	logo.Text = "K"
	round(logo, 8)
end

local decor1 = Instance.new("Frame")
decor1.Size = UDim2.fromOffset(26, 26)
decor1.Position = UDim2.fromOffset(14, 78)
decor1.BackgroundColor3 = Color3.fromRGB(24, 24, 29)
decor1.BorderSizePixel = 0
decor1.Parent = rail
round(decor1, 7)
stroke(decor1, Color3.fromRGB(72, 56, 24), 1)
local decor1Dot = Instance.new("Frame")
decor1Dot.Size = UDim2.fromOffset(8, 8)
decor1Dot.Position = UDim2.new(0.5, -4, 0.5, -4)
decor1Dot.BackgroundColor3 = THEME.accent
decor1Dot.BorderSizePixel = 0
decor1Dot.Parent = decor1
round(decor1Dot, 4)

local decor2 = Instance.new("Frame")
decor2.Size = UDim2.fromOffset(26, 26)
decor2.Position = UDim2.fromOffset(14, 140)
decor2.BackgroundColor3 = Color3.fromRGB(24, 24, 29)
decor2.BorderSizePixel = 0
decor2.Parent = rail
round(decor2, 13)
local decor2Text = Instance.new("TextLabel")
decor2Text.Size = UDim2.fromScale(1, 1)
decor2Text.BackgroundTransparency = 1
decor2Text.Font = Enum.Font.GothamBold
decor2Text.TextSize = 11
decor2Text.TextColor3 = THEME.muted
decor2Text.Text = "..."
decor2Text.Parent = decor2

local profile = Instance.new("Frame")
profile.Size = UDim2.fromOffset(34, 34)
profile.Position = UDim2.new(0, 10, 1, -48)
profile.BackgroundColor3 = Color3.fromRGB(46, 36, 14)
profile.BorderSizePixel = 0
profile.Parent = rail
round(profile, 17)
stroke(profile, THEME.accent, 1)
local profileText = Instance.new("TextLabel")
profileText.Size = UDim2.fromScale(1, 1)
profileText.BackgroundTransparency = 1
profileText.Font = Enum.Font.GothamBold
profileText.TextSize = 14
profileText.TextColor3 = THEME.accentSoft
profileText.Text = string.upper(string.sub(lp.Name, 1, 1))
profileText.Parent = profile

-- minimize: panel disembunyikan, logo K muncul; klik logo untuk buka lagi (mobile friendly)
local minimizeBtn = Instance.new("TextButton")
minimizeBtn.Size = UDim2.fromOffset(24, 24)
minimizeBtn.Position = UDim2.new(1, -34, 0, 8)
minimizeBtn.BackgroundColor3 = Color3.fromRGB(28, 28, 34)
minimizeBtn.BorderSizePixel = 0
minimizeBtn.AutoButtonColor = false
minimizeBtn.Font = Enum.Font.GothamBold
minimizeBtn.TextSize = 14
minimizeBtn.TextColor3 = THEME.muted
minimizeBtn.Text = "-"
minimizeBtn.ZIndex = 80
minimizeBtn.Parent = panel
round(minimizeBtn, 6)

local floatBtn = Instance.new("ImageButton")
floatBtn.Size = UDim2.fromOffset(54, 54)
-- tengah atas, di bawah topbar Roblox (58px) supaya tidak bertabrakan dengan logo Roblox
local topInset = 36
pcall(function()
	local inset = game:GetService("GuiService"):GetGuiInset()
	if typeof(inset) == "Vector2" then topInset = inset.Y end
end)
floatBtn.Position = UDim2.new(0.5, -27, 0, topInset + 12)
floatBtn.BackgroundColor3 = Color3.fromRGB(14, 14, 17)
floatBtn.BorderSizePixel = 0
floatBtn.AutoButtonColor = false
floatBtn.Image = LOGO_ASSET or ""
floatBtn.ScaleType = Enum.ScaleType.Fit
floatBtn.Visible = false
floatBtn.ZIndex = 80
floatBtn.Parent = panelGui
round(floatBtn, 12)
stroke(floatBtn, THEME.accent, 1)
if not LOGO_ASSET then
	local fallback = Instance.new("TextLabel")
	fallback.Size = UDim2.fromScale(1, 1)
	fallback.BackgroundTransparency = 1
	fallback.Font = Enum.Font.GothamBold
	fallback.TextSize = 22
	fallback.TextColor3 = THEME.accent
	fallback.Text = "K"
	fallback.Parent = floatBtn
end

local panelVisible = true
local function setPanelVisible(v)
	panelVisible = v
	panel.Visible = v
	floatBtn.Visible = not v
end
minimizeBtn.MouseButton1Click:Connect(function() setPanelVisible(false) end)

-- bisa digeser pakai mouse atau sentuhan; klik tanpa geser = aksi
local function makeDraggable(handle, target, onClick)
	target = target or handle
	local dragging, dragStart, startPos, moved = false, nil, nil, false
	handle.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			moved = false
			dragStart = input.Position
			startPos = target.Position
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local delta = input.Position - dragStart
			if delta.Magnitude > 6 then moved = true end
			target.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			if dragging and not moved and onClick then onClick() end
			dragging = false
		end
	end)
end
makeDraggable(rail, panel)
makeDraggable(panel, panel)
makeDraggable(floatBtn, floatBtn, function() setPanelVisible(true) end)

-- bar tab
local tabBar = Instance.new("Frame")
tabBar.Position = UDim2.fromOffset(66, 8)
tabBar.Size = UDim2.new(1, -78, 0, 36)
tabBar.BackgroundTransparency = 1
tabBar.Parent = panel
makeDraggable(tabBar, panel)

local content = Instance.new("Frame")
content.Position = UDim2.fromOffset(66, 50)
content.Size = UDim2.new(1, -78, 1, -60)
content.BackgroundColor3 = THEME.content
content.BorderSizePixel = 0
content.Parent = panel
round(content, 10)

local scroller = Instance.new("ScrollingFrame")
scroller.Size = UDim2.fromScale(1, 1)
scroller.BackgroundTransparency = 1
scroller.BorderSizePixel = 0
scroller.ScrollBarThickness = 3
scroller.ScrollBarImageColor3 = THEME.accent
scroller.ScrollBarImageTransparency = 0.25
scroller.ScrollingDirection = Enum.ScrollingDirection.Y
scroller.CanvasSize = UDim2.new()
scroller.AutomaticCanvasSize = Enum.AutomaticSize.Y
scroller.Parent = content

----------------------------------------------------------------------
-- komponen baris
----------------------------------------------------------------------
local pages = {}
local function newPage(name)
	local page = Instance.new("Frame")
	page.Name = name
	page.Size = UDim2.new(1, -6, 0, 0)
	page.AutomaticSize = Enum.AutomaticSize.Y
	page.BackgroundTransparency = 1
	page.Visible = false
	page.Parent = scroller

	local layout = Instance.new("UIListLayout")
	layout.Padding = UDim.new(0, 4)
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Parent = page

	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 6)
	pad.PaddingRight = UDim.new(0, 6)
	pad.PaddingTop = UDim.new(0, 8)
	pad.PaddingBottom = UDim.new(0, 14)
	pad.Parent = page

	pages[name] = page
	return page
end

local order = 0
local function nextOrder()
	order += 1
	return order
end

local function makeRow(page, height, clickable)
	local row
	if clickable then
		row = Instance.new("TextButton")
		row.Text = ""
		row.AutoButtonColor = false
	else
		row = Instance.new("Frame")
	end
	row.Size = UDim2.new(1, 0, 0, height)
	row.BackgroundColor3 = THEME.row
	row.BorderSizePixel = 0
	row.LayoutOrder = nextOrder()
	row.Parent = page
	round(row, 6)
	return row
end

local function rowLabel(parent, text, x, width)
	local lbl = Instance.new("TextLabel")
	lbl.Position = UDim2.fromOffset(x or 12, 0)
	lbl.Size = UDim2.new(1, -(x or 12) - (width or 48), 1, 0)
	lbl.BackgroundTransparency = 1
	lbl.Font = Enum.Font.GothamMedium
	lbl.TextSize = 12
	lbl.TextColor3 = THEME.text
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.TextTruncate = Enum.TextTruncate.AtEnd
	lbl.Text = text
	lbl.Parent = parent
	return lbl
end

local function addSection(page, text)
	local lbl = Instance.new("TextLabel")
	lbl.Size = UDim2.new(1, 0, 0, 24)
	lbl.LayoutOrder = nextOrder()
	lbl.BackgroundTransparency = 1
	lbl.Font = Enum.Font.GothamBold
	lbl.TextSize = 11
	lbl.TextColor3 = THEME.muted
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.Text = text
	lbl.Parent = page
	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 10)
	pad.Parent = lbl
	return lbl
end

local function addToggle(page, text, initial, onChange)
	local row = makeRow(page, 34, true)
	rowLabel(row, text, 12, 56)

	local track = Instance.new("Frame")
	track.Size = UDim2.fromOffset(36, 20)
	track.Position = UDim2.new(1, -48, 0.5, -10)
	track.BorderSizePixel = 0
	track.Parent = row
	round(track, 10)

	local knob = Instance.new("Frame")
	knob.Size = UDim2.fromOffset(16, 16)
	knob.Position = UDim2.fromOffset(2, 2)
	knob.BackgroundColor3 = Color3.fromRGB(235, 235, 240)
	knob.BorderSizePixel = 0
	knob.Parent = track
	round(knob, 8)

	local state = initial and true or false
	local function paint()
		track.BackgroundColor3 = state and THEME.accent or THEME.off
		knob.Position = state and UDim2.fromOffset(18, 2) or UDim2.fromOffset(2, 2)
	end
	local ctrl
	local function setState(v, fire)
		state = v and true or false
		paint()
		if fire and onChange then onChange(state) end
	end
	row.MouseButton1Click:Connect(function()
		setState(not state, true)
	end)
	paint()
	ctrl = { set = function(v) setState(v, false) end, get = function() return state end }
	return ctrl
end

-- modal bersama untuk semua dropdown
local openModal, closeModal

local function addDropdown(page, text, cfg)
	-- cfg: { multi, searchable, options(), isSelected(name), onPick(name), onClose(),
	--        valueText() }
	local row = makeRow(page, 34, true)
	local lbl = rowLabel(row, "", 12, 40)

	local chevron = Instance.new("TextLabel")
	chevron.Size = UDim2.fromOffset(16, 16)
	chevron.Position = UDim2.new(1, -32, 0.5, -8)
	chevron.BackgroundTransparency = 1
	chevron.Font = Enum.Font.GothamBold
	chevron.TextSize = 12
	chevron.TextColor3 = THEME.muted
	chevron.Text = ">"
	chevron.Rotation = 90
	chevron.Parent = row

	local function refresh()
		lbl.Text = text .. ": " .. cfg.valueText()
	end
	refresh()

	row.MouseButton1Click:Connect(function()
		openModal({
			title = text,
			multi = cfg.multi,
			searchable = cfg.searchable,
			options = cfg.options,
			isSelected = cfg.isSelected,
			onPick = function(name)
				cfg.onPick(name)
				refresh()
			end,
			onReset = cfg.onReset,
			onClose = cfg.onClose,
		})
	end)
	return { refresh = refresh }
end

local function addSlider(page, text, min, max, initial, fmt, onChange)
	local row = makeRow(page, 56, false)
	rowLabel(row, text, 12, 100)

	local valueBox = Instance.new("Frame")
	valueBox.Size = UDim2.fromOffset(52, 18)
	valueBox.Position = UDim2.new(1, -64, 0, 6)
	valueBox.BackgroundColor3 = Color3.fromRGB(30, 30, 36)
	valueBox.BorderSizePixel = 0
	valueBox.Parent = row
	round(valueBox, 5)

	local valueLbl = Instance.new("TextLabel")
	valueLbl.Size = UDim2.fromScale(1, 1)
	valueLbl.BackgroundTransparency = 1
	valueLbl.Font = Enum.Font.GothamBold
	valueLbl.TextSize = 11
	valueLbl.TextColor3 = THEME.text
	valueLbl.Text = ""
	valueLbl.Parent = valueBox

	local trackBtn = Instance.new("TextButton")
	trackBtn.Size = UDim2.new(1, -24, 0, 6)
	trackBtn.Position = UDim2.fromOffset(12, 36)
	trackBtn.BackgroundColor3 = Color3.fromRGB(40, 40, 47)
	trackBtn.BorderSizePixel = 0
	trackBtn.AutoButtonColor = false
	trackBtn.Text = ""
	trackBtn.Parent = row
	round(trackBtn, 3)

	local fill = Instance.new("Frame")
	fill.Size = UDim2.new(0, 0, 1, 0)
	fill.BackgroundColor3 = THEME.accent
	fill.BorderSizePixel = 0
	fill.Parent = trackBtn
	round(fill, 3)

	local value = math.clamp(initial, min, max)
	local function paint()
		valueLbl.Text = fmt and fmt(value) or tostring(value)
		fill.Size = UDim2.new((value - min) / math.max(max - min, 1), 0, 1, 0)
	end
	local function setValue(v, fire)
		v = math.clamp(math.floor(v + 0.5), min, max)
		if v == value then return end
		value = v
		paint()
		if fire and onChange then onChange(value) end
	end

	local dragging = false
	local function setFromX(px)
		local rel = math.clamp((px - trackBtn.AbsolutePosition.X) / math.max(trackBtn.AbsoluteSize.X, 1), 0, 1)
		setValue(min + rel * (max - min), true)
	end
	trackBtn.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			setFromX(input.Position.X)
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			setFromX(input.Position.X)
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = false
		end
	end)

	paint()
	return {
		get = function() return value end,
		set = function(v) setValue(v, false) end,
	}
end

local statusUpdaters = {}
local function addStatus(page, title, getLines)
	local row = makeRow(page, 62, false)
	local t = Instance.new("TextLabel")
	t.Position = UDim2.fromOffset(12, 8)
	t.Size = UDim2.new(1, -24, 0, 16)
	t.BackgroundTransparency = 1
	t.Font = Enum.Font.GothamBold
	t.TextSize = 12
	t.TextColor3 = THEME.text
	t.TextXAlignment = Enum.TextXAlignment.Left
	t.Text = title
	t.Parent = row

	local line1 = Instance.new("TextLabel")
	line1.Position = UDim2.fromOffset(12, 26)
	line1.Size = UDim2.new(1, -24, 0, 14)
	line1.BackgroundTransparency = 1
	line1.Font = Enum.Font.Gotham
	line1.TextSize = 11
	line1.TextColor3 = THEME.muted
	line1.TextXAlignment = Enum.TextXAlignment.Left
	line1.TextTruncate = Enum.TextTruncate.AtEnd
	line1.Parent = row

	local line2 = Instance.new("TextLabel")
	line2.Position = UDim2.fromOffset(12, 42)
	line2.Size = UDim2.new(1, -24, 0, 14)
	line2.BackgroundTransparency = 1
	line2.Font = Enum.Font.Gotham
	line2.TextSize = 11
	line2.TextColor3 = THEME.muted
	line2.TextXAlignment = Enum.TextXAlignment.Left
	line2.TextTruncate = Enum.TextTruncate.AtEnd
	line2.Parent = row

	local function refresh()
		local lines = getLines() or {}
		line1.Text = lines[1] or ""
		line2.Text = lines[2] or ""
	end
	refresh()
	statusUpdaters[#statusUpdaters+1] = refresh
	return { refresh = refresh }
end

local function addButton(page, text, onClick)
	local row = makeRow(page, 34, true)
	local lbl = Instance.new("TextLabel")
	lbl.Size = UDim2.fromScale(1, 1)
	lbl.BackgroundTransparency = 1
	lbl.Font = Enum.Font.GothamMedium
	lbl.TextSize = 12
	lbl.TextColor3 = THEME.text
	lbl.Text = text
	lbl.Parent = row
	row.MouseButton1Click:Connect(onClick)
	return lbl
end

local function addReminder(page, title, text)
	local row = makeRow(page, 64, false)
	local t = Instance.new("TextLabel")
	t.Position = UDim2.fromOffset(12, 8)
	t.Size = UDim2.new(1, -24, 0, 15)
	t.BackgroundTransparency = 1
	t.Font = Enum.Font.GothamBold
	t.TextSize = 11
	t.TextColor3 = THEME.text
	t.TextXAlignment = Enum.TextXAlignment.Left
	t.Text = title
	t.Parent = row

	local body = Instance.new("TextLabel")
	body.Position = UDim2.fromOffset(12, 24)
	body.Size = UDim2.new(1, -24, 0, 34)
	body.BackgroundTransparency = 1
	body.Font = Enum.Font.Gotham
	body.TextSize = 11
	body.TextColor3 = THEME.muted
	body.TextXAlignment = Enum.TextXAlignment.Left
	body.TextYAlignment = Enum.TextYAlignment.Top
	body.TextWrapped = true
	body.Text = text
	body.Parent = row
	return row
end

----------------------------------------------------------------------
-- modal dropdown (multi-select + pencarian)
----------------------------------------------------------------------
local modal = Instance.new("Frame")
modal.Size = UDim2.new(1, -24, 1, -24)
modal.Position = UDim2.fromOffset(12, 12)
modal.BackgroundColor3 = Color3.fromRGB(12, 12, 15)
modal.BorderSizePixel = 0
modal.Visible = false
modal.ZIndex = 90
modal.Parent = content
round(modal, 10)
stroke(modal, THEME.line, 1)

local modalTitle = Instance.new("TextLabel")
modalTitle.Position = UDim2.fromOffset(14, 10)
modalTitle.Size = UDim2.new(1, -90, 0, 18)
modalTitle.BackgroundTransparency = 1
modalTitle.Font = Enum.Font.GothamBold
modalTitle.TextSize = 13
modalTitle.TextColor3 = THEME.text
modalTitle.TextXAlignment = Enum.TextXAlignment.Left
modalTitle.Text = ""
modalTitle.ZIndex = 91
modalTitle.Parent = modal

local modalClose = Instance.new("TextButton")
modalClose.Size = UDim2.fromOffset(22, 22)
modalClose.Position = UDim2.new(1, -34, 0, 8)
modalClose.BackgroundColor3 = Color3.fromRGB(28, 28, 34)
modalClose.BorderSizePixel = 0
modalClose.AutoButtonColor = false
modalClose.Font = Enum.Font.GothamBold
modalClose.TextSize = 12
modalClose.TextColor3 = THEME.muted
modalClose.Text = "x"
modalClose.ZIndex = 92
modalClose.Parent = modal
round(modalClose, 6)

local modalSearch = Instance.new("TextBox")
modalSearch.Position = UDim2.fromOffset(12, 38)
modalSearch.Size = UDim2.new(1, -24, 0, 28)
modalSearch.BackgroundColor3 = THEME.row
modalSearch.BorderSizePixel = 0
modalSearch.Font = Enum.Font.GothamMedium
modalSearch.TextSize = 12
modalSearch.TextColor3 = THEME.text
modalSearch.PlaceholderText = "Cari..."
modalSearch.PlaceholderColor3 = THEME.muted
modalSearch.TextXAlignment = Enum.TextXAlignment.Left
modalSearch.ClearTextOnFocus = false
modalSearch.Text = ""
modalSearch.ZIndex = 91
modalSearch.Parent = modal
round(modalSearch, 6)
local searchPad = Instance.new("UIPadding")
searchPad.PaddingLeft = UDim.new(0, 8)
searchPad.Parent = modalSearch

local modalList = Instance.new("ScrollingFrame")
modalList.Position = UDim2.fromOffset(8, 72)
modalList.Size = UDim2.new(1, -16, 1, -124)
modalList.BackgroundTransparency = 1
modalList.BorderSizePixel = 0
modalList.ScrollBarThickness = 3
modalList.ScrollBarImageColor3 = THEME.accent
modalList.CanvasSize = UDim2.new()
modalList.AutomaticCanvasSize = Enum.AutomaticSize.Y
modalList.ScrollingDirection = Enum.ScrollingDirection.Y
modalList.ZIndex = 91
modalList.Parent = modal
local listLayout = Instance.new("UIListLayout")
listLayout.Padding = UDim.new(0, 3)
listLayout.SortOrder = Enum.SortOrder.LayoutOrder
listLayout.Parent = modalList

local modalReset = Instance.new("TextButton")
modalReset.Size = UDim2.fromOffset(120, 26)
modalReset.Position = UDim2.new(0, 12, 1, -36)
modalReset.BackgroundColor3 = Color3.fromRGB(28, 28, 34)
modalReset.BorderSizePixel = 0
modalReset.AutoButtonColor = false
modalReset.Font = Enum.Font.GothamMedium
modalReset.TextSize = 11
modalReset.TextColor3 = THEME.muted
modalReset.Text = "Kosongkan (semua)"
modalReset.ZIndex = 91
modalReset.Parent = modal
round(modalReset, 6)

local modalDone = Instance.new("TextButton")
modalDone.Size = UDim2.fromOffset(90, 26)
modalDone.Position = UDim2.new(1, -102, 1, -36)
modalDone.BackgroundColor3 = THEME.accentDim
modalDone.BorderSizePixel = 0
modalDone.AutoButtonColor = false
modalDone.Font = Enum.Font.GothamBold
modalDone.TextSize = 11
modalDone.TextColor3 = THEME.accentSoft
modalDone.Text = "Selesai"
modalDone.ZIndex = 91
modalDone.Parent = modal
round(modalDone, 6)
stroke(modalDone, THEME.accent, 1)

local modalState = nil

local function refreshModalList()
	if not modalState then return end
	for _, ch in ipairs(modalList:GetChildren()) do
		if ch:IsA("GuiObject") then ch:Destroy() end
	end
	local query = string.lower(modalSearch.Text)
	local options = modalState.options() or {}
	local shown = 0
	for _, name in ipairs(options) do
		if query == "" or string.find(string.lower(name), query, 1, true) then
			shown += 1
			local sel = modalState.isSelected(name)
			local opt = Instance.new("TextButton")
			opt.Size = UDim2.new(1, -6, 0, 28)
			opt.BackgroundColor3 = sel and Color3.fromRGB(40, 34, 18) or THEME.row
			opt.BorderSizePixel = 0
			opt.AutoButtonColor = false
			opt.Font = Enum.Font.GothamMedium
			opt.TextSize = 12
			opt.TextColor3 = sel and Color3.fromRGB(255, 210, 110) or THEME.text
			opt.TextXAlignment = Enum.TextXAlignment.Left
			opt.Text = (sel and "✓  " or "    ") .. name
			opt.LayoutOrder = shown
			opt.ZIndex = 92
			opt.Parent = modalList
			round(opt, 5)
			local pad = Instance.new("UIPadding")
			pad.PaddingLeft = UDim.new(0, 6)
			pad.Parent = opt
			opt.MouseButton1Click:Connect(function()
				modalState.onPick(name)
				if modalState.multi then
					refreshModalList()
				else
					closeModal()
				end
			end)
		end
	end
	if shown == 0 then
		local empty = Instance.new("TextLabel")
		empty.Size = UDim2.new(1, -6, 0, 28)
		empty.BackgroundTransparency = 1
		empty.Font = Enum.Font.Gotham
		empty.TextSize = 12
		empty.TextColor3 = THEME.muted
		empty.TextXAlignment = Enum.TextXAlignment.Left
		empty.Text = "    Tidak ada hasil"
		empty.LayoutOrder = 1
		empty.ZIndex = 92
		empty.Parent = modalList
		local pad = Instance.new("UIPadding")
		pad.PaddingLeft = UDim.new(0, 6)
		pad.Parent = empty
	end
end

function openModal(cfg)
	modalState = cfg
	modalTitle.Text = cfg.title
	modalSearch.Visible = cfg.searchable and true or false
	modalSearch.Text = ""
	modalList.Position = UDim2.fromOffset(8, cfg.searchable and 72 or 38)
	modalList.Size = UDim2.new(1, -16, 1, cfg.searchable and -124 or -90)
	modalReset.Visible = cfg.multi and true or false
	modalDone.Text = cfg.multi and "Selesai" or "Tutup"
	refreshModalList()
	modal.Visible = true
end

function closeModal()
	if modalState and modalState.onClose then modalState.onClose() end
	modal.Visible = false
	modalState = nil
end

modalClose.MouseButton1Click:Connect(closeModal)
modalDone.MouseButton1Click:Connect(closeModal)
modalReset.MouseButton1Click:Connect(function()
	if not modalState or not modalState.multi then return end
	modalState.onReset()
	refreshModalList()
end)
modalSearch:GetPropertyChangedSignal("Text"):Connect(refreshModalList)

----------------------------------------------------------------------
-- state UI
----------------------------------------------------------------------
local uiFarmRock, uiFarmMob, uiEspRock, uiMobEsp, uiCrit, uiRetry, uiReveal
local uiRockDd, uiOreDd, uiTargetDd, uiMobModeDd
local setTargetMode
local toggleKey, rebinding = Enum.KeyCode.RightShift, false

-- farm batu dan farm mob tidak boleh jalan bersamaan (sama-sama pakai mover karakter)
local function applyFarmRock(v)
	if v then
		if mobFarmOn then
			stopMobFarm()
			if uiFarmMob then uiFarmMob.set(false) end
		end
		startFarm()
	else
		stopFarm()
	end
end

local function applyFarmMob(v)
	if v then
		if farmOn then
			stopFarm()
			if uiFarmRock then uiFarmRock.set(false) end
		end
		startMobFarm()
	else
		stopMobFarm()
	end
end

local function clearFarmFocus()
	target = nil
	miningSince = nil
	blacklist = {}
	stuckPos, stuckTime = nil, 0
end

local function joined(set)
	local out = {}
	for name in pairs(set) do out[#out+1] = name end
	table.sort(out)
	return out
end

local function shortList(set)
	local list = joined(set)
	if #list == 0 then return "Everything" end
	if #list == 1 then return list[1] end
	if #list == 2 then return list[1] .. ", " .. list[2] end
	return list[1] .. " +" .. (#list - 1)
end

local function rockOptions()
	local seen, out = {}, {}
	for name in pairs(knownRocks) do seen[name] = true end
	for name in pairs(rockOreData) do seen[name] = true end
	for name in pairs(selectedRocks) do seen[name] = true end
	for name in pairs(seen) do out[#out+1] = name end
	table.sort(out)
	return out
end

local function oreOptions()
	local seen, out = {}, {}
	for _, name in ipairs(oreList) do seen[name] = true end
	for name in pairs(selectedOres) do seen[name] = true end
	for name in pairs(seen) do out[#out+1] = name end
	table.sort(out)
	return out
end

local TARGET_MODES = { "Terdekat", "Kuat ke Lemah", "Lemah ke Kuat" }
local MOB_MODES = { "Di Atas", "Di Depan" }

----------------------------------------------------------------------
-- halaman
----------------------------------------------------------------------
loadOreData()

-- MAIN
do
	local page = newPage("Main")
	addSection(page, "Auto Mining")
	addStatus(page, "Status Farm Batu", function()
		local lines = {}
		if farmOn then
			if target then
				lines[1] = "Batu: " .. target.name
				lines[2] = miningSince and "Menambang..." or "Mendekati batu..."
			elseif idleNoTarget > 3 then
				lines[1] = "Menunggu batu cocok..."
			else
				lines[1] = "Mencari batu..."
			end
		else
			lines[1] = "Farm mati"
		end
		lines[2] = (lines[2] and (lines[2] .. "  •  ") or "") .. "Mode: " .. targetMode .. "  •  Ditambang: " .. minedCount
		return lines
	end)
	uiFarmRock = addToggle(page, "Auto Farm Batu", false, applyFarmRock)
	uiCrit = addToggle(page, "Auto Critical Hit", autoCrit, function(v)
		autoCrit = v
	end)

	uiRockDd = addDropdown(page, "Rocks To Mine", {
		multi = true,
		searchable = true,
		options = rockOptions,
		isSelected = function(name) return selectedRocks[name] == true end,
		onPick = function(name)
			if selectedRocks[name] then selectedRocks[name] = nil else selectedRocks[name] = true end
			clearFarmFocus()
		end,
		onReset = function()
			selectedRocks = {}
			clearFarmFocus()
		end,
		valueText = function() return shortList(selectedRocks) end,
	})
	uiOreDd = addDropdown(page, "Ores To Mine", {
		multi = true,
		searchable = true,
		options = oreOptions,
		isSelected = function(name) return selectedOres[name] == true end,
		onPick = function(name)
			if selectedOres[name] then selectedOres[name] = nil else selectedOres[name] = true end
			clearFarmFocus()
		end,
		onReset = function()
			selectedOres = {}
			clearFarmFocus()
		end,
		valueText = function() return shortList(selectedOres) end,
	})
	uiTargetDd = addDropdown(page, "Target Farm", {
		multi = false,
		searchable = false,
		options = function() return TARGET_MODES end,
		isSelected = function(name) return name == targetMode end,
		onPick = function(name) setTargetMode(name) end,
		onReset = function() end,
		valueText = function() return targetMode end,
	})
	uiEspRock = addToggle(page, "ESP Rock", false, function(v)
		if v then startEsp() else stopEsp() end
	end)
	addSlider(page, "Kecepatan Terbang", 10, 120, FARM_CFG.flySpeed, function(v) return tostring(v) end, function(v)
		FARM_CFG.flySpeed = v
	end)
	addReminder(page, "Reminder", "Rocks/Ores kosong = semua. Filter ore: batu ditambang sampai ~50% HP, lalu dilanjutkan hanya kalau ore pilihan muncul.")

	addSection(page, "Combat Farm")
	addStatus(page, "Status Farm Mob", function()
		local lines = {}
		if mobFarmOn then
			if mobTarget then
				local h = mobTarget.hum
				lines[1] = "Mob: " .. mobTarget.model.Name
				lines[2] = string.format("HP %d/%d", math.floor(h.Health), math.floor(h.MaxHealth))
			else
				lines[1] = "Mencari mob..."
			end
		else
			lines[1] = "Farm mob mati"
		end
		return lines
	end)
	uiFarmMob = addToggle(page, "Auto Farm Mob", false, applyFarmMob)
	uiMobModeDd = addDropdown(page, "Posisi Farm", {
		multi = false,
		searchable = false,
		options = function() return MOB_MODES end,
		isSelected = function(name)
			return (name == "Di Atas" and MOB_CFG.mode == "above") or (name == "Di Depan" and MOB_CFG.mode == "front")
		end,
		onPick = function(name)
			MOB_CFG.mode = (name == "Di Atas") and "above" or "front"
			uiMobModeDd.refresh()
		end,
		onReset = function() end,
		valueText = function() return MOB_CFG.mode == "above" and "Di Atas" or "Di Depan" end,
	})
	addSlider(page, "Jarak Hit ke Mob (stud)", 0, 30, MOB_CFG.hitDistance, function(v) return tostring(v) end, function(v)
		MOB_CFG.hitDistance = v
	end)
	addSlider(page, "Jarak Cari Mob", 100, 5000, MOB_CFG.maxTargetDistance, function(v) return tostring(v) end, function(v)
		MOB_CFG.maxTargetDistance = v
	end)
	uiMobEsp = addToggle(page, "Mob ESP", false, function(v)
		if v then startMobESP() else stopMobESP() end
	end)
	uiRetry = addToggle(page, "Auto Retry", false, function(v)
		if v then startAutoRetry() else stopAutoRetry() end
	end)
	uiReveal = addToggle(page, "Auto Reveal", false, function(v)
		if v then startAutoReveal() else stopAutoReveal() end
	end)
	addReminder(page, "Reminder", "Auto Retry/Reveal bekerja di layar akhir raid: reveal dulu, lalu retry beberapa detik setelahnya.")
end
-- SETTINGS
do
	local page = newPage("Settings")
	addSection(page, "PANEL")
	addSlider(page, "Skala Panel", 50, 150, 100, function(v) return v .. "%" end, function(v)
		uiScale.Scale = v / 100
	end)
	local keyRow = addButton(page, "Tombol Buka/Tutup : RightShift", function()
		if rebinding then
			rebinding = false
			keyRow.Text = "Tombol Buka/Tutup : " .. toggleKey.Name
		else
			rebinding = true
			keyRow.Text = "Tekan tombol baru..."
		end
	end)
	UserInputService.InputBegan:Connect(function(input, gpe)
		if gpe or not rebinding then return end
		if input.UserInputType ~= Enum.UserInputType.Keyboard then return end
		toggleKey = input.KeyCode
		keyRow.Text = "Tombol Buka/Tutup : " .. toggleKey.Name
		task.defer(function() rebinding = false end)
	end)
	addButton(page, "Reset Filter Rock & Ore", function()
		selectedRocks = {}
		selectedOres = {}
		clearFarmFocus()
		if uiRockDd then uiRockDd.refresh() end
		if uiOreDd then uiOreDd.refresh() end
	end)
	addButton(page, "Matikan Semua Farm & ESP", function()
		if uiFarmRock then uiFarmRock.set(false) end
		if uiFarmMob then uiFarmMob.set(false) end
		if uiEspRock then uiEspRock.set(false) end
		if uiMobEsp then uiMobEsp.set(false) end
		stopFarm()
		stopMobFarm()
		stopEsp()
		stopMobESP()
	end)
	addReminder(page, "Reminder", "Pengaturan tidak disimpan antar sesi. Script harus dijalankan ulang setiap kali place berganti.")
end

----------------------------------------------------------------------
-- tab
----------------------------------------------------------------------
local tabs = {}
local tabOrder = { "Main", "Settings" }

local function selectTab(name)
	for n, p in pairs(pages) do p.Visible = (n == name) end
	for n, t in pairs(tabs) do
		local active = (n == name)
		t.btn.BackgroundColor3 = THEME.accentDim
		t.btn.BackgroundTransparency = active and 0 or 1
		t.btn.TextColor3 = active and THEME.accentSoft or THEME.muted
		t.stroke.Transparency = active and 0 or 1
	end
	scroller.CanvasPosition = Vector2.zero
	closeModal()
end

for i, name in ipairs(tabOrder) do
	local btn = Instance.new("TextButton")
	btn.Size = UDim2.fromOffset(88, 28)
	btn.Position = UDim2.fromOffset((i - 1) * 96, 4)
	btn.BackgroundColor3 = THEME.accentDim
	btn.BackgroundTransparency = 1
	btn.AutoButtonColor = false
	btn.Font = Enum.Font.GothamMedium
	btn.TextSize = 12
	btn.TextColor3 = THEME.muted
	btn.Text = name
	btn.Parent = tabBar
	round(btn, 8)
	local s = stroke(btn, THEME.accent, 1)
	s.Transparency = 1
	tabs[name] = { btn = btn, stroke = s }
	btn.MouseButton1Click:Connect(function() selectTab(name) end)
end

selectTab("Main")

----------------------------------------------------------------------
-- logika gabungan: mob ESP/draw, farm mob, retry/reveal
----------------------------------------------------------------------
local mainConn = RunService.RenderStepped:Connect(function(dt)
	if mobEspOn then
		mobEspScanAcc += dt
		if mobEspScanAcc >= 1 then
			mobEspScanAcc = 0
			mobEspScan()
		end
		mobEspDraw()
	end
	if mobFarmOn then mobFarmStep(dt) end
	if retryOn or revealOn then retryStep() end
end)

-- keybind buka/tutup panel (logo K mengambang tetap bisa dipakai di mobile)
UserInputService.InputBegan:Connect(function(input, gpe)
	if gpe or rebinding then return end
	if input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode == toggleKey then
		setPanelVisible(not panelVisible)
	end
end)

----------------------------------------------------------------------
-- refresh status berkala
----------------------------------------------------------------------
local alive = true
task.spawn(function()
	while alive do
		task.wait(0.5)
		for _, f in ipairs(statusUpdaters) do
			pcall(f)
		end
	end
end)

----------------------------------------------------------------------
-- API
----------------------------------------------------------------------
setTargetMode = function(mode)
	if mode == nil then return targetMode end
	local want = string.lower(tostring(mode))
	for _, m in ipairs(TARGET_MODES) do
		if string.lower(m) == want then
			targetMode = m
			target = nil
			miningSince = nil
			if uiTargetDd then uiTargetDd.refresh() end
			break
		end
	end
	return targetMode
end

refreshDropdown = function()
	if uiRockDd then uiRockDd.refresh() end
end
refreshOreDropdown = function()
	if uiOreDd then uiOreDd.refresh() end
end

local api = {
	setRock = function(names)
		selectedRocks = {}
		if type(names) == "table" then
			for _, n in ipairs(names) do selectedRocks[n] = true end
		end
		clearFarmFocus()
		if uiRockDd then uiRockDd.refresh() end
	end,
	setOre = function(names)
		selectedOres = {}
		if type(names) == "table" then
			for _, n in ipairs(names) do selectedOres[n] = true end
		end
		clearFarmFocus()
		if uiOreDd then uiOreDd.refresh() end
	end,
	setTargetMode = setTargetMode,
	getTargetMode = function() return targetMode end,
	setEsp = function(v) v = v and true or false; uiEspRock.set(v); if v then startEsp() else stopEsp() end end,
	setFarm = function(v) v = v and true or false; uiFarmRock.set(v); applyFarmRock(v) end,
	setCrit = function(v) autoCrit = v and true or false; uiCrit.set(autoCrit) end,
	setMobEsp = function(v) v = v and true or false; uiMobEsp.set(v); if v then startMobESP() else stopMobESP() end end,
	setMobFarm = function(v) v = v and true or false; uiFarmMob.set(v); applyFarmMob(v) end,
	setRetry = function(v) v = v and true or false; uiRetry.set(v); if v then startAutoRetry() else stopAutoRetry() end end,
	setReveal = function(v) v = v and true or false; uiReveal.set(v); if v then startAutoReveal() else stopAutoReveal() end end,
	status = function()
		return {
			rock = shortList(selectedRocks),
			ore = shortList(selectedOres),
			target = target and target.name,
			mode = targetMode,
			crit = autoCrit,
			espOn = espOn,
			farmOn = farmOn,
			mobEsp = mobEspOn,
			mobFarm = mobFarmOn,
			mobMode = MOB_CFG.mode,
			mobHitDistance = MOB_CFG.hitDistance,
			mined = minedCount,
		}
	end,
}
_G.KennythPanel = api
_G.RockPanel = api

----------------------------------------------------------------------
-- cleanup
----------------------------------------------------------------------
local function cleanup()
	alive = false
	if mainConn then mainConn:Disconnect(); mainConn = nil end
	stopFarm()
	stopMobFarm()
	stopEsp()
	stopMobESP()
	panelGui:Destroy()
	if _G.KennythPanel == api then _G.KennythPanel = nil end
	if _G.RockPanel == api then _G.RockPanel = nil end
end
pcall(function() STATE.onCleanup(cleanup) end)

print("[KENNYTH] panel siap")
end
buildUI()

