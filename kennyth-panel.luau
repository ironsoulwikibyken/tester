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
local farmPaused = false      -- farm batu di-pause sementara saat auto buy potion
local mobFarmPaused = false   -- farm mob di-pause sementara saat auto buy potion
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
-- mode Give: saat ore pilihan muncul (~50% HP), berhenti memukul dan menunggu
-- ore diambil orang atau batu reset ke 100%, lalu lanjut mining lagi
local giveOresOn = false
local giveWait = { active = false, host = nil, since = 0, lastHp = nil }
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
local giveOres = {}        -- set ore yang mau di-give: saat muncul, karakter menunggu
-- kalau tidak ada batu dengan ore yang cocok:
-- "tunggu" = diam sampai batu cocok muncul/respawn
-- "tambang" = tambang batu lain juga sampai hancur
local noMatchPolicy = "tunggu"
-- auto save/load setting (bisa diatur di tab Settings)
local autoSaveOn = true
local autoLoadOn = true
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
	local bestAny, bestAnyDist
	for _, r in ipairs(rockList) do
		local host = r.host
		local banned = blacklist[host]
		local base = host and host.Parent and (not banned or now >= banned)
		if base and anySelected(selectedRocks) and not selectedRocks[r.name] then
			base = false
		end
		-- batu mati tidak dipilih
		if base then
			local bb = host:FindFirstChildOfClass("BillboardGui")
			if not bb then
				base = false
			else
				local hpLbl = bb:FindFirstChild("rockHP", true)
				local hp = hpLbl and parseHp(hpLbl.Text)
				if hp ~= nil and hp <= 0 then base = false end
			end
		end
		if base then
			local d = (r.pos - hrp.Position).Magnitude
			local hp = 0
			if targetMode ~= "Terdekat" then
				hp = rockMaxHp(host, r.name)
			end
			-- kandidat utama: sesuai filter ore
			local match = true
			if anySelected(selectedOres) or (giveOresOn and anySelected(giveOres)) then
				local ores = r.ores or rockOreData[r.name]
				match = not anySelected(selectedOres)
				if ores and not match then
					for o in pairs(selectedOres) do
						if ores[o] then match = true; break end
					end
				end
				if ores and not match and giveOresOn then
					for o in pairs(giveOres) do
						if ores[o] then match = true; break end
					end
				end
			end
			if match and d <= FARM_CFG.maxTargetDistance then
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
			-- kandidat cadangan: batu apa saja (dipakai kalau tidak ada yang cocok
			-- dan pilihan "Kalau Ore Tidak Cocok" = Tambang Batu Lain)
			if not match and noMatchPolicy == "tambang" and d <= FARM_CFG.maxTargetDistance then
				if not bestAny or d < bestAnyDist then
					bestAny, bestAnyDist = r, d
				end
			end
		end
	end
	if best then return best, bestDist end
	if bestAny then return bestAny, bestAnyDist end
	return nil, nil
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
			giveWait.active = false
			giveWait.host = nil
		end
	end

	-- ore asli muncul setelah batu hancur ~50%: Give menang kalau ore give ada,
	-- kalau tidak ada ore yang dicari, tinggalkan batu ini (batu tidak dihancurkan penuh)
	-- PENTING: Ore children muncul lebih dulu, attribute namanya menyusul beberapa
	-- frame kemudian. Jangan putuskan "tidak cocok" saat attribute belum terbaca.
	if target and (anySelected(selectedOres) or anySelected(giveOres)) and not target.oreChecked then
		local ratio = targetHpRatio()
		if ratio and ratio <= FARM_CFG.oreCheckAt then
			local ores = embeddedOres(target.host)
			if not ores then
				-- belum ada children ore sama sekali: reset tunggu
				target.oreWaitSince = nil
			elseif next(ores) ~= nil then
				target.oreChecked = true
				target.oreWaitSince = nil
				local giveMatch = false
				for o in pairs(giveOres) do
					if ores[o] then giveMatch = true; break end
				end
				local mineMatch = false
				for o in pairs(selectedOres) do
					if ores[o] then mineMatch = true; break end
				end
				if giveOresOn and giveMatch then
					-- ore give ada: berhenti dulu, tunggu diambil orang / batu reset
					target.giveConfirmed = true
					log("give cocok di", target.name)
				elseif mineMatch or not anySelected(selectedOres) then
					target.oreConfirmed = true
					log("ore cocok di", target.name)
				else
					log("ore tidak ada, pindah:", target.name)
					if noMatchPolicy == "tambang" then
						-- mode tambang semua: batu salah ore tetap dihancurkan sampai habis
						target.oreConfirmed = true
					else
						-- isi ore batu tidak akan berubah: jangan pernah kembali selama filter ini aktif
						-- (dibuka lagi hanya lewat clearFarmFocus saat filter diganti)
						blacklist[target.host] = math.huge
						target = nil
						miningSince = nil
						stuckPos, stuckTime = nil, 0
						setVelocity(Vector3.zero)
					end
				end
			else
				-- children ore sudah ada tapi attribute namanya belum terbaca:
				-- terus memukul dulu, tunggu maksimal 1 detik sebelum diputuskan
				if not target.oreWaitSince then target.oreWaitSince = os.clock() end
				if os.clock() - target.oreWaitSince > 1 then
					log("ore belum terbaca, skip sementara:", target.name)
					blacklist[target.host] = os.clock() + FARM_CFG.blacklistTime
					target = nil
					miningSince = nil
					stuckPos, stuckTime = nil, 0
					setVelocity(Vector3.zero)
				end
			end
		end
	end

	-- GIVE ORES: ore give sudah muncul (~50% HP) -> berhenti memukul dan
	-- menunggu sampai ore diambil orang atau batu reset ke 100% HP, lalu lanjut lagi
	if giveOresOn and target and target.giveConfirmed then
		if not giveWait.active or giveWait.host ~= target.host then
			giveWait.active = true
			giveWait.host = target.host
			giveWait.since = os.clock()
			giveWait.lastHp = targetHp()
			giveWait.unreadable = nil
			log("give: menunggu di", target.name)
		end
		local hp = targetHp()
		local ratio = targetHpRatio()
		local ores = embeddedOres(target.host)
		local stillThere = false
		if ores then
			for o in pairs(giveOres) do
				if ores[o] then stillThere = true; break end
			end
		end
		local gone = not target.host.Parent or (hp ~= nil and hp <= 0)
		-- reset = batu benar-benar balik ke HP penuh (bukan naik dikit karena regen)
		local maxHp = target.host:GetAttribute("MaxHealth")
		local reset = (ratio ~= nil and ratio >= 0.99)
			or (hp ~= nil and maxHp ~= nil and maxHp > 0 and hp >= maxHp * 0.99)
		if hp then giveWait.lastHp = hp end
		-- ore terbaca hilang sesaat (attribute flicker) JANGAN langsung disimpulkan
		-- diambil: beri tenggang 3 detik tetap menunggu di tempat
		if not gone and not reset and not stillThere then
			giveWait.unreadable = giveWait.unreadable or os.clock()
			if os.clock() - giveWait.unreadable < 3 then
				setVelocity(Vector3.zero)
				facePoint(hrp, target.pos)
				return
			end
		else
			giveWait.unreadable = nil
		end
		if gone or reset or not stillThere then
			log("give selesai:", gone and "batu hilang" or (reset and "batu reset" or "ore diambil"))
			giveWait.active = false
			giveWait.host = nil
			giveWait.unreadable = nil
			target = nil
			miningSince = nil
			stuckPos, stuckTime = nil, 0
			setVelocity(Vector3.zero)
		else
			setVelocity(Vector3.zero)
			facePoint(hrp, target.pos)
			return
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
			-- tidak ada batu yang cocok: diam 0,5 dtk lalu buka blacklist supaya
			-- batu yang pernah di-skip bisa dicoba lagi (perilaku awal)
			idleNoTarget += dt
			if idleNoTarget - lastIdleClear > 0.5 then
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
	farmPaused = false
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
		if farmPaused then return end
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
	farmPaused = false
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
-- AUTO BUY POTION: restock otomatis saat potion habis
-- (terbang ke penjual, bukan teleport; farm di-pause sebentar lalu lanjut)
----------------------------------------------------------------------
local AUTO_BUY = {
	on = false,        -- restock otomatis aktif
	trip = false,      -- sedang dalam perjalanan beli
	potion = nil,      -- target manual (tombol Beli Sekali), mis. "MinerPotion2"
	qty = 1,           -- jumlah yang dibeli sekali restock
	busy = false,
	phase = "idle",    -- idle | fly | buy | back | done
	status = "mati",
	lastResult = "belum pernah",
	home = nil,        -- posisi awal untuk Beli Sekali (biar balik lagi)
	queue = {},        -- antrian potion lain yang ikut dibeli dalam satu perjalanan
	retryAt = {},      -- id/nama penjual -> waktu boleh coba restock lagi
	thread = nil,
}

-- fungsi pause/resume farm dipasang setelah bagian farm mob
local pauseFarmsForBuy, resumeFarmsAfterBuy

local function potionVendorNames()
	local out, seen = {}, {}
	local prox = workspace:FindFirstChild("Proximity")
	if not prox then return out end
	for _, npc in ipairs(prox:GetChildren()) do
		if not seen[npc.Name] and string.find(string.lower(npc.Name), "potion", 1, true) then
			if npc:FindFirstChildWhichIsA("ProximityPrompt", true) then
				seen[npc.Name] = true
				out[#out + 1] = npc.Name
			end
		end
	end
	table.sort(out)
	return out
end

-- harga & limit dibaca dari upvalue ProximityController (client)
local potionInfoCache = {}
local potionInfoAt = 0
local function potionInfo(name)
	if not name then return nil end
	if os.clock() - potionInfoAt > 10 then
		potionInfoCache = {}
		potionInfoAt = os.clock()
		local prox = workspace:FindFirstChild("Proximity")
		if prox then
			for _, npc in ipairs(prox:GetChildren()) do
				local prompt = npc:FindFirstChildWhichIsA("ProximityPrompt", true)
				if prompt then
					local conns = getconnections(prompt.Triggered)
					local c = conns and conns[1]
					if c then
						local ok, ups = pcall(debug.getupvalues, c.Function)
						if ok and type(ups) == "table" then
							for _, v in pairs(ups) do
								if type(v) == "table" and type(v.Shop) == "table" and type(v.Shop[npc.Name]) == "table" then
									potionInfoCache[npc.Name] = v.Shop[npc.Name]
									break
								end
							end
						end
					end
				end
			end
		end
	end
	return potionInfoCache[name]
end

local function findPotionVendor(name)
	if not name then return nil end
	local prox = workspace:FindFirstChild("Proximity")
	if not prox then return nil end
	local _, hrp = getChar()
	local best, bestD
	for _, npc in ipairs(prox:GetChildren()) do
		if npc.Name == name then
			local part = npc:FindFirstChild("HumanoidRootPart") or npc:FindFirstChildWhichIsA("BasePart")
			if part then
				local d = hrp and (part.Position - hrp.Position).Magnitude or 0
				if not bestD or d < bestD then best, bestD = part, d end
			end
		end
	end
	return best
end

local function buyPotionOnce(name, qty)
	local ok, rf = pcall(function()
		return game:GetService("ReplicatedStorage").Shared.Packages.Knit.Services.ProximityService.RF.Purchase
	end)
	if not ok or not rf then return false, "remote purchase tidak ada" end
	local okc, res = pcall(function() return rf:InvokeServer(name, qty) end)
	if not okc then return false, tostring(res) end
	if type(res) == "table" then
		if res.Success == false then
			local parts = {}
			for k, v in pairs(res) do
				if type(v) == "string" and v ~= "" then parts[#parts + 1] = v end
			end
			table.sort(parts)
			return false, (#parts > 0) and table.concat(parts, " ") or "gagal"
		end
		return true, "ok"
	end
	if res == false then return false, "gagal" end
	return true, "ok"
end

local function stopAutoBuy(status)
	AUTO_BUY.trip = false
	AUTO_BUY.busy = false
	AUTO_BUY.phase = "idle"
	AUTO_BUY.home = nil
	if status then AUTO_BUY.status = status end
	setVelocity(Vector3.zero)
	local hasFarm = farmOn or mobFarmOn
	local c, _, hum = getChar()
	if c then setCollide(c, false) end
	if hum and not hasFarm then
		hum.PlatformStand = false
		hum.AutoRotate = true
	end
	if align then align:Destroy(); align = nil end
	if mover then mover:Destroy(); mover = nil end
	if attachment then attachment:Destroy(); attachment = nil end
	-- farm yang tadi di-pause lanjut lagi dari sini
	if resumeFarmsAfterBuy then resumeFarmsAfterBuy() end
end

-- deteksi nyangkut saat terbang ke penjual (kalau mentok, naik dulu)
local buyStuckPos, buyStuckTime, buyLiftUntil = nil, 0, 0

local function autoBuyStep()
	local c, hrp, hum = getChar()
	if not (c and hrp) then AUTO_BUY.status = "karakter tidak ada" stopAutoBuy() return end
	local name = AUTO_BUY.potion
	if not name then AUTO_BUY.status = "pilih potion dulu" stopAutoBuy() return end

	if AUTO_BUY.phase == "done" then
		-- masih ada antrian potion lain? lanjut ke penjual berikutnya
		local nextUp = table.remove(AUTO_BUY.queue, 1)
		if nextUp then
			AUTO_BUY.potion = nextUp.vendor
			AUTO_BUY.phase = "fly"
			AUTO_BUY.status = "lanjut beli " .. nextUp.vendor
			return
		end
		stopAutoBuy("selesai • " .. AUTO_BUY.lastResult)
		return
	end

	-- fase pulang (khusus Beli Sekali manual)
	if AUTO_BUY.phase == "back" and AUTO_BUY.home then
		local delta = AUTO_BUY.home - hrp.Position
		if delta.Magnitude > 3 then
			AUTO_BUY.status = string.format("kembali ke posisi awal (%.0f stud)", delta.Magnitude)
			facePoint(hrp, AUTO_BUY.home)
			setVelocity(delta.Unit * math.min(FARM_CFG.flySpeed, math.max(delta.Magnitude * 2, 10)))
			return
		end
		stopAutoBuy("selesai • " .. AUTO_BUY.lastResult)
		return
	end

	local part = findPotionVendor(name)
	if not part then
		AUTO_BUY.retryAt[name] = os.clock() + 60
		local nextUp = table.remove(AUTO_BUY.queue, 1)
		if nextUp then
			AUTO_BUY.potion = nextUp.vendor
			AUTO_BUY.phase = "fly"
			AUTO_BUY.status = "penjual " .. name .. " tidak ada • lanjut " .. nextUp.vendor
			return
		end
		stopAutoBuy("penjual " .. name .. " tidak ditemukan")
		return
	end
	local aim = part.Position + Vector3.new(0, 2, 0)
	local dist = (aim - hrp.Position).Magnitude

	if dist > 7 then
		AUTO_BUY.phase = "fly"
		AUTO_BUY.status = string.format("terbang ke %s (%.0f stud)", name, dist)
		local delta = aim - hrp.Position
		facePoint(hrp, part.Position)
		-- kalau 1.5 dtk tidak maju, angkat ke atas dulu biar lepas dari tanah/batu
		if not buyStuckPos then
			buyStuckPos = hrp.Position
			buyStuckTime = 0
		end
		if (hrp.Position - buyStuckPos).Magnitude >= 2 then
			buyStuckPos = hrp.Position
			buyStuckTime = 0
		else
			buyStuckTime += 0.08
		end
		if buyStuckTime >= 1.5 then
			buyLiftUntil = os.clock() + 1.5
			buyStuckTime = 0
			buyStuckPos = hrp.Position
		end
		local dir = delta.Unit
		if os.clock() < buyLiftUntil then
			dir = Vector3.new(dir.X, math.max(dir.Y, 0.6), dir.Z).Unit
		end
		setVelocity(dir * math.min(FARM_CFG.flySpeed, math.max(delta.Magnitude * 2, 10)))
		return
	end

	setVelocity(Vector3.zero)
	facePoint(hrp, part.Position)
	if AUTO_BUY.busy then return end

	AUTO_BUY.phase = "buy"
	AUTO_BUY.busy = true
	AUTO_BUY.status = string.format("membeli %dx %s", AUTO_BUY.qty, name)
	local okBuy, msg = buyPotionOnce(name, AUTO_BUY.qty)
	AUTO_BUY.busy = false
	if okBuy then
		AUTO_BUY.lastResult = string.format("%dx %s • %s", AUTO_BUY.qty, name, os.date("%H:%M:%S"))
		AUTO_BUY.status = string.format("berhasil beli %dx %s", AUTO_BUY.qty, name)
		-- jeda aman: jangan langsung terbang lagi kalau stok belum kebaca
		AUTO_BUY.retryAt[name] = os.clock() + 20
	else
		AUTO_BUY.lastResult = "gagal: " .. msg
		AUTO_BUY.status = "gagal: " .. msg
		AUTO_BUY.retryAt[name] = os.clock() + 60
	end
	if AUTO_BUY.home then
		AUTO_BUY.phase = "back"
	else
		AUTO_BUY.phase = "done"
	end
end

-- mulai satu perjalanan beli. home = posisi yang dituju setelah beli
-- (nil = langsung selesai, farm lanjut dari tempat penjual)
local function startAutoBuyTrip(name, home)
	if AUTO_BUY.trip then return false end
	if not name then AUTO_BUY.status = "pilih potion dulu" return false end
	local c, hrp, hum = getChar()
	if not (c and hrp) then AUTO_BUY.status = "karakter belum siap" return false end
	AUTO_BUY.potion = name
	AUTO_BUY.home = home
	AUTO_BUY.trip = true
	AUTO_BUY.busy = false
	AUTO_BUY.phase = "fly"
	AUTO_BUY.status = "terbang ke penjual " .. name
	buyStuckPos, buyStuckTime, buyLiftUntil = nil, 0, 0
	if pauseFarmsForBuy then pauseFarmsForBuy() end
	hum.PlatformStand = true
	hum.AutoRotate = false
	setCollide(c, true)
	ensureMover(hrp)
	AUTO_BUY.thread = task.spawn(function()
		while AUTO_BUY.trip do
			local ok, err = pcall(autoBuyStep)
			if not ok then AUTO_BUY.status = "error: " .. tostring(err) end
			task.wait(0.08)
		end
	end)
	return true
end

----------------------------------------------------------------------
-- AUTO POTION: pakai potion otomatis, tetap bisa ngehit
-- (pakai ToolService.ToolActivated, tidak mengubah tool di tangan)
----------------------------------------------------------------------
local AUTO_POTION = {
	on = false,
	selected = {},    -- set id potion, misal "MinerPotion2"
	busy = false,
	status = "mati",
	lastResult = "belum pernah",
	cooldown = {},    -- id -> waktu (os.clock) boleh dicoba lagi
}

local cachedPotionSvc
local function getPotionSvc()
	local d0 = cachedPotionSvc and rawget(cachedPotionSvc, "Data")
	if type(d0) == "table" and type(rawget(d0, "Potions")) == "table" then return cachedPotionSvc end
	cachedPotionSvc = nil
	local ok, found = pcall(function()
		for _, obj in ipairs(getgc(true)) do
			if type(obj) == "table" then
				local d = rawget(obj, "Data")
				if type(d) == "table" and type(rawget(d, "Potions")) == "table" and rawget(obj, "OnClientEvent") ~= nil then
					return obj
				end
			end
		end
		return nil
	end)
	if ok and found then cachedPotionSvc = found end
	return cachedPotionSvc
end

local function findPotionTool(id)
	local bp = lp:FindFirstChild("Backpack")
	local c = lp.Character
	local t = bp and bp:FindFirstChild(id)
	if not t and c then t = c:FindFirstChild(id) end
	return t
end

-- sisa durasi buff dari label Hotbar (mis. "09:01" / "1:09:01")
local function buffLeftFromHotbar(id)
	local pg = lp:FindFirstChild("PlayerGui")
	local hb = pg and pg:FindFirstChild("Hotbar")
	local perks = hb and hb:FindFirstChild("Perks")
	local frame = perks and perks:FindFirstChild(id)
	local dur = frame and frame:FindFirstChild("Duration")
	if not (dur and dur:IsA("TextLabel")) then return nil end
	local nums = {}
	for n in string.gmatch(dur.Text, "%d+") do nums[#nums + 1] = tonumber(n) end
	if #nums == 2 then return nums[1] * 60 + nums[2] end
	if #nums == 3 then return nums[1] * 3600 + nums[2] * 60 + nums[3] end
	return nil
end

-- sisa buff dalam detik: dari Data.Potions, kalau tidak ada dari label Hotbar
local function potionBuffLeft(id)
	local svc = getPotionSvc()
	if svc and type(svc.Data.Potions) == "table" then
		local v = tonumber(svc.Data.Potions[id])
		if v then return v end
	end
	return buffLeftFromHotbar(id)
end

-- daftar potion yang dimiliki (tool di tas) + yang buffnya sedang aktif
local function potionCatalog()
	local out, seen = {}, {}
	local bp = lp:FindFirstChild("Backpack")
	local c = lp.Character
	local function addTool(t)
		if not t:IsA("Tool") then return end
		local id = tostring(t:GetAttribute("MiscJSON") or t.Name)
		if seen[id] then return end
		if not string.find(string.lower(id), "potion", 1, true) then return end
		seen[id] = true
		out[#out + 1] = {
			id = id,
			label = tostring(t:GetAttribute("Name") or id),
			count = tonumber(t:GetAttribute("Count")) or 0,
		}
	end
	if bp then for _, t in ipairs(bp:GetChildren()) do addTool(t) end end
	if c then for _, t in ipairs(c:GetChildren()) do addTool(t) end end
	local svc = getPotionSvc()
	if svc then
		for id in pairs(svc.Data.Potions) do
			if not seen[id] then
				seen[id] = true
				out[#out + 1] = { id = id, label = id, count = 0 }
			end
		end
	end
	table.sort(out, function(a, b) return string.lower(a.label) < string.lower(b.label) end)
	return out
end

local function potionById(id)
	for _, p in ipairs(potionCatalog()) do
		if p.id == id then return p end
	end
	return nil
end

-- nama yang dipilih = id potion (mis. "MinerPotion2"), tidak terbatas isi tas
local function autoPotionSelectedLabels()
	local ids = {}
	for id in pairs(AUTO_POTION.selected) do ids[#ids + 1] = id end
	table.sort(ids)
	return ids
end

local function usePotionTool(id)
	local ok, rf = pcall(function()
		return game:GetService("ReplicatedStorage").Shared.Packages.Knit.Services.ToolService.RF.ToolActivated
	end)
	if not ok or not rf then return false end
	local okc = pcall(function() return rf:InvokeServer(id, false) end)
	return okc
end

local function autoPotionRun()
	if next(AUTO_POTION.selected) == nil then
		AUTO_POTION.status = "pilih potion dulu"
		return
	end
	AUTO_POTION.busy = true
	local now = os.clock()
	local used, empty, lowLeft = {}, {}, nil
	for id in pairs(AUTO_POTION.selected) do
		local item = potionById(id)
		local count = item and item.count or 0
		local left = potionBuffLeft(id)
		local readyAt = AUTO_POTION.cooldown[id] or 0
		if count <= 0 then
			empty[#empty + 1] = id
		elseif now < readyAt then
			if left and left > 0 and (not lowLeft or left < lowLeft) then lowLeft = left end
		elseif left == nil or left <= 2 then
			-- buff sudah habis / hampir habis: langsung pasang lagi
			local okUse = usePotionTool(id)
			task.wait(0.15)
			local after = potionById(id)
			local countAfter = after and after.count or 0
			if countAfter < count then
				used[#used + 1] = id
				-- kalau sisa buff tidak terbaca, beri jeda supaya stok tidak boros
				if left == nil then AUTO_POTION.cooldown[id] = os.clock() + 60 end
			else
				-- server menolak (buff masih aktif) / gagal: cek lagi beberapa detik lagi
				AUTO_POTION.cooldown[id] = os.clock() + (okUse and 3 or 5)
				if left and left > 0 and (not lowLeft or left < lowLeft) then lowLeft = left end
			end
		else
			if not lowLeft or left < lowLeft then lowLeft = left end
		end
	end
	AUTO_POTION.busy = false
	if #used > 0 then
		AUTO_POTION.lastResult = "pakai " .. table.concat(used, ", ") .. " • " .. os.date("%H:%M:%S")
		AUTO_POTION.status = AUTO_POTION.lastResult
	elseif #empty > 0 then
		AUTO_POTION.status = "stok habis: " .. table.concat(empty, ", ")
	elseif lowLeft then
		AUTO_POTION.status = string.format("menunggu buff habis (sisa %d dtk)", math.floor(lowLeft))
	else
		AUTO_POTION.status = "menunggu"
	end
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
	mobFarmPaused = false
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
	mobFarmPaused = false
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

----------------------------------------------------------------------
-- integrasi farm <-> auto buy potion
-- farm di-pause saat karakter terbang beli, lalu lanjut otomatis
----------------------------------------------------------------------
pauseFarmsForBuy = function()
	setVelocity(Vector3.zero)
	if farmOn then
		farmPaused = true
		target = nil
		miningSince = nil
		stuckPos, stuckTime = nil, 0
	end
	if mobFarmOn then
		mobFarmPaused = true
		mobFarmState = "paused"
		mobTarget = nil
	end
end

resumeFarmsAfterBuy = function()
	local c, hrp, hum = getChar()
	if farmOn and farmPaused then
		farmPaused = false
		target = nil
		miningSince = nil
		stuckPos, stuckTime = nil, 0
		if c and hum then
			hum.PlatformStand = true
			hum.AutoRotate = false
			setCollide(c, true)
			ensureMover(hrp)
			attemptEquipPickaxe()
		end
		scanRocks()
	end
	if mobFarmOn and mobFarmPaused then
		mobFarmPaused = false
		mobFarmState = "travel"
		mobTarget = nil
		if c and hum then
			hum.PlatformStand = true
			hum.AutoRotate = false
			setCollide(c, true)
			ensureMover(hrp)
			hookAnimator(hum)
		end
	end
end

-- cari nama penjual yang cocok dengan id potion (biasanya sama persis)
local function findVendorForPotion(id)
	if findPotionVendor(id) then return id end
	local low = string.lower(id)
	for _, v in ipairs(potionVendorNames()) do
		local lv = string.lower(v)
		if string.find(lv, low, 1, true) or string.find(low, lv, 1, true) then return v end
	end
	return nil
end

-- cek stok semua potion yang dipakai Auto Potion; yang habis -> terbang beli
-- (bisa beberapa potion sekaligus dalam satu perjalanan)
local function autoRestockCheck()
	if not AUTO_BUY.on or AUTO_BUY.trip then return end
	if not AUTO_POTION.on then return end
	if next(AUTO_POTION.selected) == nil then
		AUTO_BUY.status = "pilih potion di Auto Potion dulu"
		return
	end
	local now = os.clock()
	local need = {}
	for id in pairs(AUTO_POTION.selected) do
		local item = potionById(id)
		local count = item and item.count or 0
		if count <= 0 then
			local vendor = findVendorForPotion(id)
			if vendor then
				if now >= (AUTO_BUY.retryAt[id] or 0) and now >= (AUTO_BUY.retryAt[vendor] or 0) then
					need[#need + 1] = { id = id, vendor = vendor }
				end
			end
		end
	end
	if #need == 0 then return end
	table.sort(need, function(a, b) return a.id < b.id end)
	local first = table.remove(need, 1)
	AUTO_BUY.queue = need
	if startAutoBuyTrip(first.vendor, nil) then
		AUTO_BUY.status = "stok habis • terbang beli " .. first.vendor
			.. (#need > 0 and (" + " .. #need .. " potion lain") or "")
	end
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

-- kalau script dijalankan ulang di sesi yang sama: matikan SEMUA instance panel
-- lama (bukan cuma yang terakhir), supaya tidak ada loop lama yang masih jalan
-- (mis. auto potion yang tidak bisa dimatikan dari UI baru)
local panelRegistry = _G.__kennythPanels
if type(panelRegistry) ~= "table" then
	panelRegistry = {}
	_G.__kennythPanels = panelRegistry
end
for i = #panelRegistry, 1, -1 do
	local destroyOld = panelRegistry[i]
	panelRegistry[i] = nil
	pcall(destroyOld)
end

-- lalu hapus GUI lamanya supaya tidak ada panel dobel
local oldApi = _G.KennythPanel
if oldApi then
	pcall(function()
		if oldApi.setFarm then oldApi.setFarm(false) end
		if oldApi.setMobFarm then oldApi.setMobFarm(false) end
		if oldApi.setEsp then oldApi.setEsp(false) end
		if oldApi.setMobEsp then oldApi.setMobEsp(false) end
		if oldApi.setRetry then oldApi.setRetry(false) end
		if oldApi.setReveal then oldApi.setReveal(false) end
		if oldApi.setCrit then oldApi.setCrit(false) end
	end)
end
local oldGui = playerGui:FindFirstChild("KennythPanel")
if oldGui then oldGui:Destroy() end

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

-- logo K emas: pakai gambar kalau bisa render, kalau tidak pakai logo pixel (bentuk asli)
local floatBtn
do
	local LOGO_FILE = "KLogo.png"
	local LOGO_B64 = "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"

	local function ensureLogoFile()
		if type(isfile) ~= "function" or type(writefile) ~= "function" then return false end
		if type(base64decode) ~= "function" then return false end
		local ok, exists = pcall(isfile, LOGO_FILE)
		if ok and exists then return true end
		return (pcall(function()
			writefile(LOGO_FILE, base64decode(LOGO_B64))
		end))
	end

	local function getLogoAsset()
		if not ensureLogoFile() then return nil end
		if type(getcustomasset) ~= "function" then return nil end
		local ok, asset = pcall(getcustomasset, LOGO_FILE)
		if ok and type(asset) == "string" and #asset > 0 then return asset end
		return nil
	end

	local LOGO_ASSET = getLogoAsset()

	-- logo K: digambar dari data pixel (bentuk asli, tetap tampil walau executor tidak bisa load gambar)
	local KMARK_GRID = 34
	local KMARK_DATA = {
		"11,1,2,#402608",
		"10,2,1,#482200",
		"11,2,2,#ab752c",
		"18,2,1,#261100",
		"22,2,2,#432401",
		"10,3,1,#5d3704",
		"11,3,2,#d5a72a",
		"13,3,1,#533009",
		"17,3,1,#5b3f1e",
		"18,3,1,#af8433",
		"21,3,1,#2c1700",
		"10,4,1,#865a0f",
		"11,4,1,#c19c18",
		"12,4,1,#fce173",
		"13,4,1,#cd9b46",
		"14,4,1,#6c450c",
		"16,4,1,#3a2208",
		"17,4,1,#f2c243",
		"18,4,1,#996f16",
		"19,4,2,#381800",
		"29,4,1,#2b1500",
		"5,5,2,#6a480f",
		"7,5,1,#36200c",
		"9,5,1,#6e4708",
		"10,5,1,#a47610",
		"11,5,1,#532900",
		"12,5,4,#c48315",
		"16,5,1,#4a2e10",
		"17,5,1,#a27611",
		"18,5,1,#583903",
		"25,5,2,#301a01",
		"27,5,2,#7c4501",
		"29,5,1,#2b1300",
		"5,6,1,#392805",
		"6,6,1,#edbc2a",
		"7,6,1,#90672d",
		"8,6,1,#58380e",
		"9,6,2,#a06e1a",
		"11,6,1,#3d2100",
		"12,6,1,#c3980a",
		"13,6,1,#7e5c13",
		"14,6,2,#c78d08",
		"16,6,1,#886127",
		"17,6,1,#b78f24",
		"21,6,1,#624920",
		"22,6,1,#ad9256",
		"23,6,4,#311b01",
		"27,6,2,#c77c02",
		"29,6,2,#5d3703",
		"6,7,1,#644500",
		"7,7,1,#b1871e",
		"8,7,1,#6a4711",
		"9,7,1,#9b6a0e",
		"10,7,2,#ca9c40",
		"12,7,2,#bd8609",
		"14,7,1,#f1dc95",
		"15,7,3,#ad8126",
		"21,7,1,#93752e",
		"22,7,1,#d8c276",
		"23,7,1,#4c2f03",
		"25,7,1,#221104",
		"26,7,1,#6f4b0f",
		"27,7,4,#c78e17",
		"31,7,1,#9b5e02",
		"32,7,1,#3e1e01",
		"7,8,1,#d0a621",
		"8,8,2,#85520b",
		"10,8,2,#f9d055",
		"12,8,1,#9f4d00",
		"13,8,1,#c5810d",
		"14,8,1,#f6f59e",
		"15,8,1,#e2ab30",
		"16,8,2,#b47412",
		"19,8,3,#3c2200",
		"22,8,3,#703a00",
		"25,8,2,#b98c1c",
		"27,8,2,#573600",
		"30,8,1,#261200",
		"31,8,2,#aa7501",
		"7,9,1,#82672e",
		"8,9,1,#d4a131",
		"9,9,1,#823c02",
		"10,9,3,#a57120",
		"13,9,1,#a47c4e",
		"14,9,1,#c9a971",
		"15,9,2,#7d5626",
		"17,9,1,#e4b543",
		"18,9,2,#572d02",
		"20,9,1,#845b25",
		"21,9,5,#e6c978",
		"26,9,2,#a7893e",
		"28,9,1,#eec561",
		"29,9,1,#b17d27",
		"30,9,1,#341001",
		"31,9,1,#734700",
		"32,9,1,#ffc501",
		"33,9,1,#3d1e00",
		"4,10,2,#442100",
		"7,10,1,#8a6525",
		"8,10,1,#c0963c",
		"9,10,1,#6c3a00",
		"10,10,1,#d3aa0b",
		"11,10,1,#ecdd76",
		"12,10,2,#fbfcb6",
		"14,10,1,#fcec77",
		"15,10,2,#351f21",
		"17,10,1,#a2670a",
		"18,10,1,#3c1600",
		"19,10,1,#785435",
		"20,10,1,#faf3b8",
		"21,10,1,#ffff6a",
		"22,10,5,#ffd820",
		"27,10,1,#f5e476",
		"28,10,1,#a18059",
		"29,10,1,#683a0c",
		"30,10,1,#9f5300",
		"31,10,2,#dbb20d",
		"33,10,1,#341400",
		"3,11,1,#231100",
		"4,11,2,#975501",
		"6,11,2,#311600",
		"8,11,1,#7d4203",
		"9,11,2,#be7506",
		"11,11,3,#fad020",
		"14,11,1,#caa229",
		"16,11,2,#281300",
		"18,11,1,#a4794c",
		"19,11,1,#fffda5",
		"20,11,1,#ffff4e",
		"21,11,3,#f2b008",
		"24,11,3,#bb7108",
		"27,11,1,#62380b",
		"29,11,1,#2e0a00",
		"30,11,1,#d6a818",
		"31,11,1,#ffff80",
		"32,11,1,#9a6b18",
		"3,12,2,#3f2201",
		"5,12,1,#b26c03",
		"6,12,1,#784100",
		"7,12,2,#422100",
		"9,12,2,#b57b0e",
		"11,12,3,#f6a500",
		"14,12,1,#8e640f",
		"16,12,1,#351204",
		"17,12,1,#b88f47",
		"18,12,1,#ffff79",
		"19,12,1,#fffd26",
		"20,12,1,#d48e02",
		"21,12,3,#be5b00",
		"24,12,3,#622912",
		"29,12,1,#a5690c",
		"30,12,1,#ffff9f",
		"31,12,1,#e2ba67",
		"32,12,1,#391300",
		"5,13,1,#62430d",
		"6,13,1,#e9ad21",
		"7,13,2,#814300",
		"9,13,5,#d08b09",
		"14,13,1,#553703",
		"16,13,1,#a78e23",
		"17,13,2,#fff729",
		"19,13,1,#c17a01",
		"20,13,3,#903a00",
		"23,13,2,#47250d",
		"27,13,1,#3c1700",
		"28,13,1,#ae781d",
		"29,13,1,#ffe366",
		"30,13,1,#c69945",
		"31,13,1,#5d2d00",
		"5,14,1,#341e04",
		"6,14,3,#95620d",
		"9,14,2,#f7b707",
		"11,14,1,#b55a01",
		"12,14,2,#e27d01",
		"14,14,1,#372d06",
		"15,14,1,#ba980b",
		"16,14,1,#ffcb09",
		"17,14,1,#ec9e00",
		"18,14,1,#a35200",
		"19,14,1,#682300",
		"20,14,2,#a75e08",
		"22,14,2,#432703",
		"26,14,1,#704411",
		"27,14,2,#dca949",
		"29,14,1,#704412",
		"30,14,1,#2e0e00",
		"3,15,1,#281703",
		"4,15,1,#65450f",
		"5,15,2,#261100",
		"7,15,1,#844400",
		"8,15,1,#c79119",
		"9,15,1,#ffe815",
		"10,15,1,#b97401",
		"11,15,1,#903f01",
		"12,15,1,#c76e01",
		"13,15,2,#dfbf24",
		"15,15,2,#c57b01",
		"17,15,4,#904100",
		"21,15,2,#3d2a00",
		"24,15,1,#271506",
		"25,15,1,#784c20",
		"26,15,1,#a87834",
		"27,15,1,#6e4a1d",
		"29,15,1,#291500",
		"3,16,1,#7b5a0f",
		"4,16,1,#e5c945",
		"5,16,2,#4b2c00",
		"7,16,1,#bc7001",
		"8,16,1,#fde06b",
		"9,16,1,#d6b633",
		"10,16,2,#723601",
		"12,16,1,#a25604",
		"13,16,1,#d38f1f",
		"14,16,5,#a95603",
		"19,16,2,#795a15",
		"21,16,2,#5d2b00",
		"23,16,3,#251300",
		"27,16,2,#543200",
		"3,17,3,#291600",
		"6,17,1,#894a01",
		"7,17,1,#c08916",
		"8,17,1,#eecb7a",
		"9,17,3,#8a4108",
		"12,17,5,#c86500",
		"17,17,2,#7b5b3e",
		"19,17,1,#f7c420",
		"20,17,1,#ecdf4f",
		"21,17,1,#bc8338",
		"22,17,1,#874500",
		"23,17,1,#271100",
		"26,17,1,#593804",
		"27,17,1,#edd196",
		"28,17,1,#bb944b",
		"29,17,1,#311a00",
		"2,18,3,#281500",
		"5,18,1,#b46d11",
		"6,18,2,#5a3505",
		"8,18,1,#ca7e1c",
		"9,18,2,#a44400",
		"11,18,1,#ed9c12",
		"12,18,2,#ffd928",
		"14,18,6,#d7a422",
		"20,18,1,#fffe59",
		"21,18,1,#ffffe3",
		"22,18,1,#f5be67",
		"23,18,1,#985100",
		"24,18,1,#240e00",
		"26,18,1,#5e4003",
		"27,18,1,#e4cf5c",
		"28,18,1,#b59834",
		"29,18,1,#301e00",
		"2,19,1,#271100",
		"3,19,1,#563107",
		"4,19,1,#e3a524",
		"5,19,1,#5b380e",
		"7,19,1,#895805",
		"8,19,1,#f1a617",
		"9,19,3,#ffc648",
		"12,19,1,#a4822e",
		"13,19,1,#573611",
		"15,19,1,#63412a",
		"16,19,1,#efcf5a",
		"17,19,1,#ce7200",
		"18,19,1,#954200",
		"19,19,1,#b97708",
		"20,19,1,#fee723",
		"21,19,2,#ffff70",
		"23,19,1,#dfa84d",
		"24,19,1,#874802",
		"25,19,1,#2c1300",
		"27,19,1,#562e00",
		"2,20,1,#4d2c07",
		"3,20,1,#bf832b",
		"4,20,2,#633709",
		"6,20,1,#a76b25",
		"7,20,3,#f8dd8b",
		"10,20,1,#7a5b25",
		"11,20,3,#421d00",
		"15,20,1,#3d1c00",
		"16,20,1,#79511d",
		"17,20,1,#d99e18",
		"18,20,1,#b65900",
		"19,20,1,#772c00",
		"20,20,1,#946412",
		"21,20,3,#f6e41f",
		"24,20,1,#e2b133",
		"25,20,1,#b97204",
		"26,20,1,#663400",
		"27,20,1,#270f00",
		"28,20,2,#794501",
		"30,20,2,#452300",
		"1,21,1,#502d03",
		"2,21,1,#d3a148",
		"3,21,2,#69380f",
		"5,21,1,#f7d658",
		"6,21,1,#f3ec86",
		"7,21,1,#b1a46c",
		"8,21,1,#5a4114",
		"9,21,2,#2b0700",
		"11,21,1,#934600",
		"12,21,1,#c86e03",
		"13,21,1,#503105",
		"16,21,1,#603e00",
		"17,21,1,#c29a0a",
		"18,21,1,#fbba0c",
		"19,21,1,#be6100",
		"20,21,1,#702a00",
		"21,21,1,#905a06",
		"22,21,4,#f19e02",
		"26,21,1,#965e03",
		"27,21,2,#c98203",
		"29,21,2,#955703",
		"31,21,1,#321d01",
		"1,22,1,#b38e51",
		"2,22,1,#f2de8d",
		"3,22,1,#d0a623",
		"4,22,1,#fad92d",
		"5,22,1,#b09c21",
		"6,22,2,#734d00",
		"8,22,1,#561e00",
		"9,22,1,#9f5d04",
		"10,22,2,#d47401",
		"12,22,1,#e2a310",
		"13,22,1,#352006",
		"15,22,2,#260f00",
		"17,22,1,#957906",
		"18,22,1,#fff620",
		"19,22,1,#ffc405",
		"20,22,1,#d37100",
		"21,22,1,#883a00",
		"22,22,1,#b36a0b",
		"23,22,3,#eb9612",
		"26,22,2,#b8890f",
		"28,22,1,#955201",
		"29,22,2,#532801",
		"0,23,1,#260a00",
		"1,23,1,#dcbf56",
		"2,23,1,#fffc6a",
		"3,23,1,#d8b51a",
		"4,23,2,#472f01",
		"6,23,3,#d18d27",
		"9,23,3,#ffad03",
		"12,23,1,#f7e041",
		"13,23,2,#3d1f12",
		"15,23,1,#6f4103",
		"16,23,2,#3e1c00",
		"18,23,1,#95870b",
		"19,23,1,#ffff30",
		"20,23,1,#ffce0a",
		"21,23,3,#e18100",
		"24,23,2,#7c460c",
		"26,23,2,#e4a418",
		"28,23,1,#ba6d00",
		"29,23,1,#6d3600",
		"1,24,2,#d99d07",
		"3,24,1,#241100",
		"5,24,1,#824500",
		"6,24,1,#f3b549",
		"7,24,1,#ffffc1",
		"8,24,2,#ffc31c",
		"10,24,2,#fffe6f",
		"12,24,1,#bf9641",
		"13,24,3,#78550e",
		"17,24,2,#341300",
		"19,24,1,#a29d4b",
		"20,24,1,#ffff81",
		"21,24,1,#ffe221",
		"22,24,2,#ed9d09",
		"24,24,3,#5b2f01",
		"27,24,2,#bb9137",
		"29,24,1,#c37500",
		"30,24,1,#793d00",
		"1,25,1,#6a4002",
		"2,25,1,#cf9005",
		"3,25,2,#5c3f02",
		"5,25,1,#ac6101",
		"6,25,2,#e5c13b",
		"8,25,1,#fe9407",
		"9,25,1,#dfbb48",
		"10,25,1,#b48962",
		"11,25,1,#ebae62",
		"12,25,1,#b9832a",
		"13,25,1,#523100",
		"16,25,5,#664a1a",
		"21,25,6,#958017",
		"27,25,1,#c37a07",
		"28,25,1,#fcd869",
		"29,25,1,#fffba0",
		"30,25,1,#e0ac1d",
		"31,25,1,#441700",
		"2,26,1,#5a3803",
		"3,26,3,#db9e0b",
		"6,26,1,#e8b838",
		"7,26,1,#f0820a",
		"8,26,2,#7f5119",
		"10,26,2,#b46f00",
		"12,26,1,#5a3202",
		"16,26,2,#947528",
		"18,26,1,#2e1400",
		"19,26,3,#693600",
		"22,26,6,#866710",
		"28,26,1,#bc973a",
		"29,26,1,#ecc798",
		"30,26,1,#fffd95",
		"31,26,1,#cd9b2d",
		"2,27,1,#2f1500",
		"3,27,2,#724001",
		"5,27,2,#a56910",
		"7,27,2,#47260c",
		"9,27,2,#ad7506",
		"11,27,1,#632f00",
		"13,27,1,#4d3307",
		"14,27,1,#7b4704",
		"19,27,1,#2b1400",
		"20,27,1,#5e2f01",
		"21,27,1,#9e5000",
		"22,27,1,#fbab0d",
		"23,27,1,#ffe225",
		"24,27,1,#e3a207",
		"25,27,2,#b56c02",
		"27,27,2,#774704",
		"29,27,1,#b7740e",
		"30,27,1,#d8a144",
		"31,27,1,#ffe77e",
		"32,27,1,#a36a19",
		"2,28,4,#663501",
		"6,28,1,#5c422e",
		"7,28,1,#9b8343",
		"8,28,1,#b68513",
		"9,28,3,#4d2901",
		"13,28,1,#4e3c0f",
		"19,28,1,#502600",
		"20,28,1,#af6603",
		"21,28,1,#eeb218",
		"22,28,1,#ffe42c",
		"23,28,1,#b56c08",
		"24,28,2,#4a1d00",
		"27,28,1,#2e1500",
		"29,28,2,#240c00",
		"31,28,2,#582f02",
		"2,29,3,#7a4201",
		"5,29,1,#9f7844",
		"6,29,1,#e8bb69",
		"7,29,1,#bb7c22",
		"8,29,3,#592800",
		"18,29,1,#552c01",
		"19,29,2,#a86808",
		"21,29,2,#574012",
		"23,29,2,#9c6004",
		"25,29,1,#271200",
		"2,30,2,#261200",
		"4,30,2,#e6b95d",
		"6,30,5,#8d4e05",
		"13,30,2,#342202",
		"16,30,1,#261100",
		"17,30,2,#895103",
		"19,30,1,#382003",
		"23,30,3,#301600",
		"3,31,1,#422401",
		"4,31,1,#906319",
		"5,31,1,#331600",
		"10,31,3,#402000",
		"15,31,1,#311801",
		"16,31,1,#7d4501",
		"17,31,1,#bd7e09",
		"18,31,1,#382003",
		"20,31,1,#211701",
		"15,32,1,#1f1000",
	}
	local function makeKMark(parent, box)
		local holder = Instance.new("Frame")
		holder.Name = "KMark"
		holder.Size = UDim2.fromOffset(box, box)
		holder.Position = UDim2.fromScale(0.5, 0.5)
		holder.AnchorPoint = Vector2.new(0.5, 0.5)
		holder.BackgroundTransparency = 1
		holder.Parent = parent
		local unit = 1 / KMARK_GRID
		for _, spec in ipairs(KMARK_DATA) do
			local sx, sy, sw, hex = string.match(spec, "^(%d+),(%d+),(%d+),#(%x%x%x%x%x%x)$")
			if sx then
				local f = Instance.new("Frame")
				f.BorderSizePixel = 0
				f.BackgroundColor3 = Color3.fromRGB(tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16))
				f.Position = UDim2.new(unit * tonumber(sx), 0, unit * tonumber(sy), 0)
				f.Size = UDim2.new(unit * tonumber(sw), 0, unit, 0)
				f.Parent = holder
			end
		end
		return holder
	end

	-- pakai gambar kalau asset benar-benar ter-render; kalau gagal, logo pixel tetap tampil
	local function mountLogoImage(mount, mark, tile)
		if not LOGO_ASSET then return nil end
		local img = Instance.new("ImageLabel")
		img.Name = "KImage"
		img.Size = UDim2.fromScale(1, 1)
		img.BackgroundTransparency = 1
		img.ScaleType = Enum.ScaleType.Fit
		img.Image = LOGO_ASSET
		img.ZIndex = 10
		img.Visible = true
		img.Parent = mount

		-- ContentImageSize baru terisi kalau gambar benar-benar tampil.
		-- Cek cepat: kalau kosong (executor tidak bisa render), biarkan logo pixel tampil.
		task.spawn(function()
			local loaded = false
			for _ = 1, 12 do
				task.wait(0.08)
				if not img.Parent then return end
				local ok, sz = pcall(function() return img.ContentImageSize end)
				if ok and typeof(sz) == "Vector2" and sz.Magnitude > 0 then
					loaded = true
					break
				end
			end
			if not img.Parent then return end
			if not loaded then
				img.Visible = false
				if mark then mark.Visible = true end
				return
			end
			if mark then mark.Visible = false end
			if tile then
				tile.BackgroundTransparency = 1
				local st = tile:FindFirstChildOfClass("UIStroke")
				if st then st:Destroy() end
			end
		end)
		return img
	end

	-- logo kecil di rail kiri atas
	local logo = Instance.new("Frame")
	logo.Size = UDim2.fromOffset(34, 34)
	logo.Position = UDim2.fromOffset(10, 11)
	logo.BackgroundColor3 = Color3.fromRGB(20, 20, 24)
	logo.BorderSizePixel = 0
	logo.Parent = rail
	round(logo, 9)
	stroke(logo, Color3.fromRGB(74, 58, 26), 1)
	local logoMark = makeKMark(logo, 34)
	mountLogoImage(logo, logoMark, logo)

	-- tombol mengambang saat panel di-minimize
	floatBtn = Instance.new("ImageButton")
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
	floatBtn.Image = ""
	floatBtn.Visible = false
	floatBtn.ZIndex = 80
	floatBtn.Parent = panelGui
	round(floatBtn, 12)
	stroke(floatBtn, THEME.accent, 1)
	local floatMark = makeKMark(floatBtn, 54)
	mountLogoImage(floatBtn, floatMark, nil)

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

local function addSlider(page, text, min, max, initial, fmt, onChange, step)
	local row = makeRow(page, 56, false)
	rowLabel(row, text, 12, 100)

	local valueBox = Instance.new("Frame")
	valueBox.Size = UDim2.fromOffset(60, 18)
	valueBox.Position = UDim2.new(1, -72, 0, 6)
	valueBox.BackgroundColor3 = Color3.fromRGB(30, 30, 36)
	valueBox.BorderSizePixel = 0
	valueBox.Parent = row
	round(valueBox, 5)

	-- angka bisa diketik langsung: ketuk, ketik, lalu Enter / ketuk di luar
	local valueInput = Instance.new("TextBox")
	valueInput.Size = UDim2.fromScale(1, 1)
	valueInput.BackgroundTransparency = 1
	valueInput.Font = Enum.Font.GothamBold
	valueInput.TextSize = 11
	valueInput.TextColor3 = THEME.text
	valueInput.TextXAlignment = Enum.TextXAlignment.Center
	valueInput.Text = ""
	valueInput.ClearTextOnFocus = false
	valueInput.Parent = valueBox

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
		if not valueInput:IsFocused() then
			valueInput.Text = fmt and fmt(value) or tostring(value)
		end
		fill.Size = UDim2.new((value - min) / math.max(max - min, 1), 0, 1, 0)
	end
	local stepSize = step or 1
	local function setValue(v, fire)
		v = math.clamp(math.floor(v / stepSize + 0.5) * stepSize, min, max)
		v = math.floor(v * 1000 + 0.5) / 1000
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

	-- terapkan angka yang diketik; kalau sedang menggeser slider, ketikan diabaikan
	valueInput.FocusLost:Connect(function()
		if dragging then
			valueInput.Text = fmt and fmt(value) or tostring(value)
			return
		end
		local num = tonumber((valueInput.Text:gsub("[^%d%.%-]", "")))
		if num then setValue(num, true) end
		valueInput.Text = fmt and fmt(value) or tostring(value)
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
local uiFarmRock, uiFarmMob, uiEspRock, uiMobEsp, uiCrit, uiRetry, uiReveal, uiGiveOres
local uiSellOres, uiSellRunes, uiSellInterval
local uiAutoBuy, uiAutoBuyPotionDd, uiAutoBuyQty
local uiAutoPotion, uiAutoPotionDd
local uiRockDd, uiOreDd, uiGiveOreDd, uiTargetDd, uiMobModeDd, uiNoMatchDd
local uiScaleSlider, uiFlySlider, uiMobHitSlider, uiMobScanSlider
local uiAutoSaveToggle, uiAutoLoadToggle
local setTargetMode
local toggleKey, rebinding = Enum.KeyCode.RightShift, false

-- farm batu & farm mob tetap tidak boleh bersamaan (sama-sama pakai mover karakter)
-- tapi Auto Buy Potion boleh nyala bareng farm: farm di-pause saat terbang beli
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

local function applyAutoBuy(v)
	AUTO_BUY.on = v and true or false
	if v then
		AUTO_BUY.retryAt = {}
		AUTO_BUY.status = "aktif • restock saat potion habis"
		if next(AUTO_POTION.selected) == nil then
			AUTO_BUY.status = "pilih potion di Auto Potion dulu"
		end
	else
		if AUTO_BUY.trip then stopAutoBuy("mati") else AUTO_BUY.status = "mati" end
	end
end

local function clearFarmFocus()
	target = nil
	miningSince = nil
	blacklist = {}
	stuckPos, stuckTime = nil, 0
	giveWait.active = false
	giveWait.host = nil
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

----------------------------------------------------------------------
-- auto sell stash: hanya item TANPA bintang favorit
----------------------------------------------------------------------
local AUTO_SELL = { ores = false, runes = false, busy = false, lastRun = 0, lastResult = "belum pernah", interval = 5 }
do
-- jual langsung lewat RF.SellAnywhere (dictionary nama/GUID -> jumlah).
-- tanpa buka stash, tanpa dialog, favorit tidak pernah dikirim.
local cachedSvc

local function getInvService()
	if cachedSvc and type(cachedSvc.Data) == "table" and type(cachedSvc.Data.Inventory) == "table" then
		return cachedSvc
	end
	cachedSvc = nil
	local ok, found = pcall(function()
		for _, obj in ipairs(getgc(true)) do
			if type(obj) == "table" then
				local d = rawget(obj, "Data")
				if type(d) == "table" and type(rawget(d, "Inventory")) == "table" and rawget(obj, "OnClientEvent") ~= nil then
					return obj
				end
			end
		end
		return nil
	end)
	if ok and found then
		cachedSvc = found
		return found
	end
	return nil
end

local function getSellRemote()
	local ok, rf = pcall(function()
		return game:GetService("ReplicatedStorage").Shared.Packages.Knit.Services.InventoryService.RF.SellAnywhere
	end)
	if ok then return rf end
	return nil
end

-- akun tanpa gamepass tidak didukung: tidak ada teleport ke NPC.

local function collect(wantOres, wantRunes)
	local svc = getInvService()
	if not svc then return nil, "data inventory tidak terbaca" end
	local inv = svc.Data.Inventory
	local favs = svc.Data.Favorites
	if type(favs) ~= "table" then favs = {} end
	local dict = {}
	local nOre, nRune, qOre, qRune = 0, 0, 0, 0
	if wantOres then
		for name, qty in pairs(inv) do
			if type(qty) == "number" and qty > 0 and favs[name] ~= true then
				dict[name] = qty
				nOre += 1
				qOre += qty
			end
		end
	end
	if wantRunes then
		local misc = rawget(inv, "Misc")
		if type(misc) == "table" then
			for _, item in pairs(misc) do
				if type(item) == "table" then
					local g = rawget(item, "GUID")
					if type(g) == "string" and favs[g] ~= true then
						local q = tonumber(rawget(item, "Quantity")) or 1
						dict[g] = q
						nRune += 1
						qRune += q
					end
				end
			end
		end
	end
	return dict, nOre, nRune, qOre, qRune
end

-- satu kali jual; label diisi hanya untuk tombol Coba Sell
local function sellPass(wantOres, wantRunes, label)
	local dict, nOre, nRune = collect(wantOres, wantRunes)
	if not dict then
		AUTO_SELL.lastResult = tostring(nOre)
		return
	end
	if next(dict) == nil then
		if label then AUTO_SELL.lastResult = label .. ": tidak ada item" end
		return
	end
	local rf = getSellRemote()
	if not rf then
		AUTO_SELL.lastResult = "remote SellAnywhere tidak ditemukan"
		return
	end
	pcall(function() rf:InvokeServer(dict) end)
	task.wait(1.2)
	local rem, rOre, rRune = collect(wantOres, wantRunes)
	local leftOre = rem and rOre or 0
	local leftRune = rem and rRune or 0
	local soldOre = math.max(nOre - leftOre, 0)
	local soldRune = math.max(nRune - leftRune, 0)
	local parts = {}
	if soldOre > 0 then table.insert(parts, soldOre .. " ore") end
	if soldRune > 0 then table.insert(parts, soldRune .. " rune") end
	local msg
	if #parts == 0 then
		msg = "gagal jual"
	else
		msg = "terjual " .. table.concat(parts, " + ")
	end
	if rem and next(rem) ~= nil then
		msg = msg .. " • sisa " .. leftOre .. " ore / " .. leftRune .. " rune"
	end
	AUTO_SELL.lastResult = (label and (label .. ": ") or "") .. msg
end

local function runSellTask(fn)
	if AUTO_SELL.busy then return false end
	AUTO_SELL.busy = true
	task.spawn(function()
		local ok, err = pcall(fn)
		if not ok then AUTO_SELL.lastResult = "error: " .. tostring(err) end
		AUTO_SELL.busy = false
	end)
	return true
end

local function runAutoSell()
	if not AUTO_SELL.ores and not AUTO_SELL.runes then return end
	runSellTask(function() sellPass(AUTO_SELL.ores, AUTO_SELL.runes) end)
end

local function testSell(kind)
	runSellTask(function()
		if kind == "rune" then
			sellPass(false, true, "Coba rune")
		else
			sellPass(true, false, "Coba ore")
		end
	end)
end
AUTO_SELL.run = runAutoSell
AUTO_SELL.test = testSell
end

----------------------------------------------------------------------
-- AUTO SAVE / AUTO LOAD SETTING
----------------------------------------------------------------------
local SETTINGS_FILE = "kennyth-settings.json"
local settingsAlive = true

local function setToArray(set)
	local out = {}
	for k, v in pairs(set) do
		if v then out[#out + 1] = k end
	end
	table.sort(out)
	return out
end

local function arrayToSet(arr, target)
	for k in pairs(target) do target[k] = nil end
	if type(arr) == "table" then
		for _, v in ipairs(arr) do
			if type(v) == "string" then target[v] = true end
		end
	end
end

local function buildSettings()
	return {
		rocks = setToArray(selectedRocks),
		ores = setToArray(selectedOres),
		giveOres = setToArray(giveOres),
		noMatchPolicy = noMatchPolicy,
		targetMode = targetMode,
		flySpeed = FARM_CFG.flySpeed,
		crit = autoCrit,
		giveOn = giveOresOn,
		espRock = espOn,
		mobEsp = mobEspOn,
		farmRock = farmOn,
		farmMob = mobFarmOn,
		mobMode = MOB_CFG.mode,
		mobHitDistance = MOB_CFG.hitDistance,
		mobScanDistance = MOB_CFG.maxTargetDistance,
		retry = retryOn,
		reveal = revealOn,
		sellOres = AUTO_SELL.ores,
		sellRunes = AUTO_SELL.runes,
		sellInterval = AUTO_SELL.interval,
		autoBuy = AUTO_BUY.on,
		autoBuyQty = AUTO_BUY.qty,
		autoBuyPotion = AUTO_BUY.potion,
		autoPotion = AUTO_POTION.on,
		autoPotionList = setToArray(AUTO_POTION.selected),
		scale = uiScale and math.floor(uiScale.Scale * 100 + 0.5) or 100,
		autoSave = autoSaveOn,
		autoLoad = autoLoadOn,
	}
end

local function encodeSettings()
	local ok, encoded = pcall(function()
		return game:GetService("HttpService"):JSONEncode(buildSettings())
	end)
	if ok and type(encoded) == "string" then return encoded end
	return nil
end

local function loadSettingsFile()
	local ok, data = pcall(function()
		if isfile and not isfile(SETTINGS_FILE) then return nil end
		return game:GetService("HttpService"):JSONDecode(readfile(SETTINGS_FILE))
	end)
	if ok and type(data) == "table" then return data end
	return nil
end

-- simpan sekarang juga (dipakai tombol & saat toggle auto save diubah)
local function saveSettingsNow()
	local encoded = encodeSettings()
	if encoded then pcall(function() writefile(SETTINGS_FILE, encoded) end) end
end

-- auto save: tulis file hanya kalau ada yang berubah (dicek tiap 2 detik)
local function startAutoSave()
	task.spawn(function()
		local last = nil
		while settingsAlive do
			task.wait(2)
			if autoSaveOn then
				local encoded = encodeSettings()
				if encoded and encoded ~= last then
					last = encoded
					pcall(function() writefile(SETTINGS_FILE, encoded) end)
				end
			end
		end
	end)
end

-- auto load: kembalikan semua settingan yang tersimpan
local function restoreSettings()
	local data = loadSettingsFile()
	if not data then return end
	-- baca preferensi auto save/load dulu
	autoLoadOn = data.autoLoad ~= false
	autoSaveOn = data.autoSave ~= false
	if uiAutoSaveToggle then uiAutoSaveToggle.set(autoSaveOn) end
	if uiAutoLoadToggle then uiAutoLoadToggle.set(autoLoadOn) end
	if not autoLoadOn then return end
	arrayToSet(data.rocks, selectedRocks)
	arrayToSet(data.ores, selectedOres)
	arrayToSet(data.giveOres, giveOres)
	if data.noMatchPolicy == "tambang" or data.noMatchPolicy == "tunggu" then
		noMatchPolicy = data.noMatchPolicy
	end
	if type(data.targetMode) == "string" then targetMode = data.targetMode end
	if type(data.flySpeed) == "number" then FARM_CFG.flySpeed = math.clamp(data.flySpeed, 10, 120) end
	autoCrit = data.crit == true
	MOB_CFG.mode = (data.mobMode == "front") and "front" or "above"
	if type(data.mobHitDistance) == "number" then MOB_CFG.hitDistance = math.clamp(data.mobHitDistance, 0, 30) end
	if type(data.mobScanDistance) == "number" then MOB_CFG.maxTargetDistance = math.clamp(data.mobScanDistance, 100, 5000) end
	if type(data.sellInterval) == "number" then AUTO_SELL.interval = math.clamp(data.sellInterval, 1, 300) end
	if type(data.autoBuyQty) == "number" then AUTO_BUY.qty = math.clamp(math.floor(data.autoBuyQty), 1, 10) end
	if type(data.autoBuyPotion) == "string" then AUTO_BUY.potion = data.autoBuyPotion end
	arrayToSet(data.autoPotionList, AUTO_POTION.selected)

	-- sinkron ke UI (tanpa memicu fitur)
	if uiCrit then uiCrit.set(autoCrit) end
	if uiFlySlider then uiFlySlider.set(FARM_CFG.flySpeed) end
	if uiMobHitSlider then uiMobHitSlider.set(MOB_CFG.hitDistance) end
	if uiMobScanSlider then uiMobScanSlider.set(MOB_CFG.maxTargetDistance) end
	if uiSellInterval then uiSellInterval.set(AUTO_SELL.interval) end
	if uiAutoBuyQty then uiAutoBuyQty.set(AUTO_BUY.qty) end
	if type(data.scale) == "number" then
		local sc = math.clamp(data.scale, 50, 150)
		uiScale.Scale = sc / 100
		if uiScaleSlider then uiScaleSlider.set(sc) end
	end
	if uiRockDd then uiRockDd.refresh() end
	if uiOreDd then uiOreDd.refresh() end
	if uiGiveOreDd then uiGiveOreDd.refresh() end
	if uiTargetDd then uiTargetDd.refresh() end
	if uiMobModeDd then uiMobModeDd.refresh() end
	if uiAutoBuyPotionDd then uiAutoBuyPotionDd.refresh() end
	if uiAutoPotionDd then uiAutoPotionDd.refresh() end
	if uiNoMatchDd then uiNoMatchDd.refresh() end

	-- fitur yang tersimpan: nyalakan sesuai urutan aman
	if data.giveOn then
		giveOresOn = true
		if uiGiveOres then uiGiveOres.set(true) end
	end
	if data.sellOres then AUTO_SELL.ores = true; if uiSellOres then uiSellOres.set(true) end end
	if data.sellRunes then AUTO_SELL.runes = true; if uiSellRunes then uiSellRunes.set(true) end end
	if data.autoPotion then
		AUTO_POTION.on = true
		AUTO_POTION.cooldown = {}
		AUTO_POTION.status = "mulai"
		if uiAutoPotion then uiAutoPotion.set(true) end
	end
	if data.autoBuy then
		if uiAutoBuy then uiAutoBuy.set(true) end
		applyAutoBuy(true)
	end
	if data.espRock then
		if uiEspRock then uiEspRock.set(true) end
		startEsp()
	end
	if data.mobEsp then
		if uiMobEsp then uiMobEsp.set(true) end
		startMobESP()
	end
	if data.retry then
		if uiRetry then uiRetry.set(true) end
		startAutoRetry()
	end
	if data.reveal then
		if uiReveal then uiReveal.set(true) end
		startAutoReveal()
	end
	if data.farmMob then
		if uiFarmMob then uiFarmMob.set(true) end
		applyFarmMob(true)
	elseif data.farmRock then
		if uiFarmRock then uiFarmRock.set(true) end
		applyFarmRock(true)
	end
end

-- MERCHANT SHOP (buka UI merchant dari jauh, tanpa terbang ke NPC)
local MERCHANT = { last = "-" }
do
	local function ctrl()
		local rs = game:GetService("ReplicatedStorage")
		local c = rs:FindFirstChild("Controllers")
		local uic = c and c:FindFirstChild("UIController")
		local mod = uic and uic:FindFirstChild("MerchantShop")
		if not mod then return nil end
		local ok, res = pcall(require, mod)
		if ok and type(res) == "table" then return res end
		return nil
	end

	local function gui()
		local pg = lp:FindFirstChild("PlayerGui")
		return pg and pg:FindFirstChild("MerchantShop")
	end

	MERCHANT.isOpen = function()
		local g = gui()
		local frame = g and g:FindFirstChild("Frame")
		return (frame and frame.Visible) == true
	end

	MERCHANT.open = function()
		local ms = ctrl()
		if not ms then return false, "MerchantShop controller tidak ditemukan" end
		-- Jangan panggil Load kalau list sudah terisi: Load menambah item baru (dobel)
		local list = gui() and gui():FindFirstChild("List", true)
		local hasItem = false
		if list then
			for _, ch in ipairs(list:GetChildren()) do
				if ch:IsA("Frame") then hasItem = true break end
			end
		end
		if not hasItem then
			pcall(function() ms:Load("MazeMerchant") end)
		end
		local ok, err = pcall(function() ms:Open() end)
		if ok then return true, "terbuka" end
		return false, tostring(err)
	end

	MERCHANT.close = function()
		local ms = ctrl()
		if ms then pcall(function() ms:Close() end) end
	end

	MERCHANT.stockText = function()
		local ms = ctrl()
		local slot = ms and type(ms.Slots) == "table" and ms.Slots.FungisMushroom
		if not slot then return "?" end
		local stock = "?"
		for _, d in ipairs(slot:GetDescendants()) do
			if d:IsA("TextLabel") then
				local s = d.Text
				if s == "No Stock" or string.find(s, "Stock") then stock = s end
			end
		end
		return stock
	end
end

-- MAIN
do
	local page = newPage("Main")
	addSection(page, "Auto Mining")
	addStatus(page, "Status Farm Batu", function()
		local lines = {}
		if farmOn then
			if giveWait.active then
				lines[1] = "Give: " .. (target and target.name or "?") .. " • menunggu " .. string.format("%.0f dtk", os.clock() - giveWait.since)
				lines[2] = "Berdiri di depan batu, tidak memukul..."
			elseif target then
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
		valueText = function() return anySelected(selectedOres) and shortList(selectedOres) or "Off" end,
	})
	uiGiveOreDd = addDropdown(page, "Ores To Give", {
		multi = true,
		searchable = true,
		options = oreOptions,
		isSelected = function(name) return giveOres[name] == true end,
		onPick = function(name)
			if giveOres[name] then giveOres[name] = nil else giveOres[name] = true end
			clearFarmFocus()
		end,
		onReset = function()
			giveOres = {}
			clearFarmFocus()
		end,
		valueText = function() return anySelected(giveOres) and shortList(giveOres) or "Off" end,
	})
	uiGiveOres = addToggle(page, "Give Ores from Mining", false, function(v)
		giveOresOn = v
		if not v then
			giveWait.active = false
			giveWait.host = nil
		end
	end)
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
	uiFlySlider = addSlider(page, "Kecepatan Terbang", 10, 120, FARM_CFG.flySpeed, function(v) return tostring(v) end, function(v)
		FARM_CFG.flySpeed = v
	end)
	addReminder(page, "Reminder", "Rocks kosong = semua batu. Ores To Mine kosong = Off (tanpa filter ore). Give Ores: saat ore di Ores To Give muncul (~50% HP), karakter berhenti memukul dan menunggu ore diambil orang / batu reset, lalu lanjut lagi. Kalau ore mine dan ore give ada di batu yang sama, Give yang menang.")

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
	uiMobHitSlider = addSlider(page, "Jarak Hit ke Mob (stud)", 0, 30, MOB_CFG.hitDistance, function(v) return tostring(v) end, function(v)
		MOB_CFG.hitDistance = v
	end)
	uiMobScanSlider = addSlider(page, "Jarak Cari Mob", 100, 5000, MOB_CFG.maxTargetDistance, function(v) return tostring(v) end, function(v)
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
-- POTION
do
	local page = newPage("Potion")
	addSection(page, "Auto Buy Potion")
	addStatus(page, "Status Auto Buy", function()
		local lines = {}
		local labels = autoPotionSelectedLabels()
		local hud = "Restock: " .. (AUTO_BUY.on and "AKTIF" or "off")
			.. "  •  " .. AUTO_BUY.qty .. "x per beli"
			.. "  •  pantau: " .. (#labels > 0 and table.concat(labels, ", ") or "Off")
		local inf = potionInfo(AUTO_BUY.potion)
		if inf and inf.Price then
			hud = hud .. "  •  manual $" .. tostring(inf.Price)
			if inf.MaxPurchaseLimit then hud = hud .. " (max " .. tostring(inf.MaxPurchaseLimit) .. ")" end
		end
		lines[1] = hud
		lines[2] = AUTO_BUY.status .. "  •  terakhir: " .. AUTO_BUY.lastResult
		return lines
	end)
	uiAutoBuyPotionDd = addDropdown(page, "Potion (manual / Beli Sekali)", {
		multi = false,
		searchable = true,
		options = potionVendorNames,
		isSelected = function(name) return AUTO_BUY.potion == name end,
		onPick = function(name)
			AUTO_BUY.potion = name
			uiAutoBuyPotionDd.refresh()
		end,
		onReset = function()
			AUTO_BUY.potion = nil
			uiAutoBuyPotionDd.refresh()
		end,
		valueText = function()
			local inf = potionInfo(AUTO_BUY.potion)
			local txt = AUTO_BUY.potion or "Off"
			if inf and inf.Price then txt = txt .. " ($" .. tostring(inf.Price) .. ")" end
			return txt
		end,
	})
	uiAutoBuyQty = addSlider(page, "Jumlah Beli", 1, 10, AUTO_BUY.qty, function(v) return tostring(math.floor(v + 0.5)) end, function(v)
		AUTO_BUY.qty = math.max(1, math.floor(v + 0.5))
	end)
	uiAutoBuy = addToggle(page, "Auto Buy Potion (restock saat habis)", false, applyAutoBuy)
	addButton(page, "Beli Sekali (Coba)", function()
		if not AUTO_BUY.potion then AUTO_BUY.status = "pilih potion dulu" return end
		local _, hrp = getChar()
		if not hrp then AUTO_BUY.status = "karakter belum siap" return end
		if AUTO_BUY.trip then stopAutoBuy("dibatalkan") end
		AUTO_BUY.queue = {}
		startAutoBuyTrip(AUTO_BUY.potion, hrp.Position)
	end)
	addReminder(page, "Reminder", "Karakter terbang ke penjual potion (bukan teleport) dan hanya bisa beli kalau sudah dekat penjual. Bisa nyala barengan Auto Farm: farm di-pause sebentar, setelah selesai beli langsung lanjut lagi.")
	addReminder(page, "Cara Pakai", "Pilih potion yang mau dipakai di Auto Potion (semua potion tersedia di daftar, termasuk yang belum ada di tas), lalu nyalakan Auto Buy Potion. Begitu stok salah satu potion habis, karakter terbang membeli 'Jumlah Beli' untuk potion itu; kalau beberapa potion habis sekaligus, semuanya dibeli dalam satu perjalanan. Tombol Beli Sekali hanya untuk tes manual.")

	-- pemisah judul: Auto Potion (pakai potion otomatis)
	addSection(page, "Auto Potion")
	addStatus(page, "Status Auto Potion", function()
		local lines = {}
		local labels = autoPotionSelectedLabels()
		lines[1] = "Aktif: " .. (#labels > 0 and table.concat(labels, ", ") or "Off")
			.. "  •  cek tiap 1 dtk"
		lines[2] = AUTO_POTION.status .. "  •  terakhir: " .. AUTO_POTION.lastResult
		return lines
	end)
	uiAutoPotionDd = addDropdown(page, "Potion yang Dipakai", {
		multi = true,
		searchable = true,
		options = function()
			-- semua potion dari daftar penjual + yang ada di tas
			local list, seen = {}, {}
			for _, v in ipairs(potionVendorNames()) do
				seen[v] = true
				list[#list + 1] = v
			end
			for _, p in ipairs(potionCatalog()) do
				if not seen[p.id] then
					seen[p.id] = true
					list[#list + 1] = p.id
				end
			end
			table.sort(list)
			return list
		end,
		isSelected = function(id) return AUTO_POTION.selected[id] == true end,
		onPick = function(id)
			if AUTO_POTION.selected[id] then
				AUTO_POTION.selected[id] = nil
			else
				AUTO_POTION.selected[id] = true
			end
		end,
		onReset = function() AUTO_POTION.selected = {} end,
		valueText = function()
			local ids = autoPotionSelectedLabels()
			return #ids > 0 and table.concat(ids, ", ") or "Off"
		end,
	})
	uiAutoPotion = addToggle(page, "Auto Potion", false, function(v)
		AUTO_POTION.on = v
		if v then
			AUTO_POTION.cooldown = {}
			AUTO_POTION.status = "mulai"
		else
			AUTO_POTION.status = "mati"
		end
	end)
	addReminder(page, "Cara Kerja", "Potion dipakai lewat skill/remote game, jadi tetap bisa ngehit walaupun Auto Mining atau Auto Farm Mob sedang jalan (tidak mengganti pickaxe di tangan). Boleh pilih potion yang belum ada di tas — nanti dibeli otomatis oleh Auto Buy Potion.")
	addReminder(page, "Pakai Otomatis", "Potion hanya dipakai saat buff sudah habis atau sisa <=2 detik, lalu dicek tiap 1 detik supaya langsung dipasang ulang. Tidak ada set interval — potion tetap tidak terbuang.")

	addSection(page, "Merchant Shop (Fungi)")
	addStatus(page, "Status Merchant Shop", function()
		local lines = {}
		lines[1] = "UI: " .. (MERCHANT.isOpen() and "TERBUKA" or "tertutup") .. "  •  Fungi's Potion: " .. MERCHANT.stockText()
		lines[2] = "Terakhir: " .. MERCHANT.last
		return lines
	end)
	addButton(page, "Buka Merchant Shop (Fungi)", function()
		local ok, msg = MERCHANT.open()
		MERCHANT.last = (ok and "dibuka" or ("gagal: " .. tostring(msg))) .. "  •  " .. os.date("%H:%M:%S")
	end)
	addButton(page, "Tutup Merchant Shop", function()
		MERCHANT.close()
		MERCHANT.last = "ditutup  •  " .. os.date("%H:%M:%S")
	end)
	addReminder(page, "Catatan Merchant", "Tombol ini hanya membuka tampilan shop. Kalau potion masih ada stok, beli lewat tombol BUY di shop itu. Stok shop dibatasi server dan bisa habis walau kamu buka dari jauh.")
end
-- SELLING
do
	local page = newPage("Selling")
	addSection(page, "Auto Sell Stash")
	addStatus(page, "Status Auto Sell", function()
		local lines = {}
		lines[1] = "Ores: " .. (AUTO_SELL.ores and "ON" or "OFF") .. "  •  Rune: " .. (AUTO_SELL.runes and "ON" or "OFF") .. "  •  tiap " .. string.format("%.1f", AUTO_SELL.interval) .. " dtk"
		lines[2] = "Terakhir: " .. AUTO_SELL.lastResult
		return lines
	end)
	uiSellInterval = addSlider(page, "Auto Sell Interval (detik)", 1, 300, AUTO_SELL.interval, function(v) return string.format("%.1f", v) end, function(v)
		AUTO_SELL.interval = v
	end, 0.1)
	uiSellOres = addToggle(page, "Auto sell Ores", false, function(v)
		AUTO_SELL.ores = v
		if v then AUTO_SELL.lastRun = 0 end
	end)
	addButton(page, "Coba Sell Ore", function() AUTO_SELL.test("ore") end)
	uiSellRunes = addToggle(page, "Auto Sell Rune", false, function(v)
		AUTO_SELL.runes = v
		if v then AUTO_SELL.lastRun = 0 end
	end)
	addButton(page, "Coba Sell Rune", function() AUTO_SELL.test("rune") end)
	addReminder(page, "Reminder", "Auto sell cuma bisa digunakan ketika ada gamepass Sell Anywhere.")
	addReminder(page, "Penting", "Perhatikan isi tas terlebih dahulu. Favorite kan ore/rune yang tidak ingin terjual, karena auto sell akan menjual seluruh ore dan rune yang tidak di-favorite.")
end
-- SETTINGS
do
	local page = newPage("Settings")
	addSection(page, "PANEL")
	uiScaleSlider = addSlider(page, "Skala Panel", 50, 150, 100, function(v) return v .. "%" end, function(v)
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
		giveOres = {}
		clearFarmFocus()
		if uiRockDd then uiRockDd.refresh() end
		if uiOreDd then uiOreDd.refresh() end
		if uiGiveOreDd then uiGiveOreDd.refresh() end
	end)
	addButton(page, "Matikan Semua Farm & ESP", function()
		if uiFarmRock then uiFarmRock.set(false) end
		if uiFarmMob then uiFarmMob.set(false) end
		if uiEspRock then uiEspRock.set(false) end
		if uiMobEsp then uiMobEsp.set(false) end
		if uiGiveOres then uiGiveOres.set(false); giveOresOn = false end
		if uiSellOres then uiSellOres.set(false); AUTO_SELL.ores = false end
		if uiSellRunes then uiSellRunes.set(false); AUTO_SELL.runes = false end
		if uiAutoBuy then uiAutoBuy.set(false) end
		AUTO_BUY.on = false
		stopAutoBuy("mati")
		if uiAutoPotion then uiAutoPotion.set(false) end
		AUTO_POTION.on = false
		AUTO_POTION.status = "mati"
		stopFarm()
		stopMobFarm()
		stopEsp()
		stopMobESP()
	end)
	addSection(page, "FARM")
	uiNoMatchDd = addDropdown(page, "Kalau Ore Tidak Cocok", {
		multi = false,
		searchable = false,
		options = function() return { "Tunggu Batu Cocok", "Tambang Batu Lain" } end,
		isSelected = function(name)
			return (name == "Tunggu Batu Cocok" and noMatchPolicy == "tunggu")
				or (name == "Tambang Batu Lain" and noMatchPolicy == "tambang")
		end,
		onPick = function(name)
			noMatchPolicy = (name == "Tambang Batu Lain") and "tambang" or "tunggu"
			clearFarmFocus()
		end,
		onReset = function() end,
		valueText = function()
			return noMatchPolicy == "tambang" and "Tambang Batu Lain" or "Tunggu Batu Cocok"
		end,
	})
	addReminder(page, "Kalau Ore Tidak Cocok", "Tunggu Batu Cocok: farm diam kalau semua batu di sekitar ore-nya tidak sesuai filter, sampai batu yang cocok muncul/respawn. Tambang Batu Lain: batu yang ore-nya tidak sesuai tetap dihancurkan sampai habis biar farm tidak diam.")
	addSection(page, "AUTO SAVE / AUTO LOAD")
	uiAutoSaveToggle = addToggle(page, "Auto Save Setting", autoSaveOn, function(v)
		autoSaveOn = v
		saveSettingsNow()
	end)
	uiAutoLoadToggle = addToggle(page, "Auto Load Setting", autoLoadOn, function(v)
		autoLoadOn = v
		saveSettingsNow()
	end)
	addButton(page, "Simpan Setting Sekarang", function()
		saveSettingsNow()
	end)
	addButton(page, "Hapus File Setting", function()
		pcall(function()
			if delfile then delfile(SETTINGS_FILE) end
		end)
		-- matikan auto save biar file tidak langsung dibuat lagi
		autoSaveOn = false
		if uiAutoSaveToggle then uiAutoSaveToggle.set(false) end
	end)
	addReminder(page, "Auto Save / Auto Load", "Semua setting (filter ore, kecepatan, mode, potion, toggle fitur, skala panel) tersimpan otomatis ke kennyth-settings.json. Setiap kali script dijalankan ulang, settingan terakhir langsung dimuat kembali. Matikan Auto Load kalau mau mulai dengan setting default (file tetap disimpan).")
	addReminder(page, "Reminder", "Setting tersimpan lokal di file kennyth-settings.json, jadi tetap ada walau place berganti. Hapus file itu kalau mau mulai dari default.")
end

----------------------------------------------------------------------
-- tab
----------------------------------------------------------------------
local tabs = {}
local tabOrder = { "Main", "Potion", "Selling", "Settings" }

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
	if mobFarmOn and not mobFarmPaused then mobFarmStep(dt) end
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

-- auto sell berkala selama ada opsi yang aktif
task.spawn(function()
	while alive do
		task.wait(1)
		if (AUTO_SELL.ores or AUTO_SELL.runes) and not AUTO_SELL.busy and os.clock() - AUTO_SELL.lastRun >= AUTO_SELL.interval then
			AUTO_SELL.lastRun = os.clock()
			AUTO_SELL.run()
		end
	end
end)

-- auto potion: cek tiap detik, pasang ulang begitu buff habis
-- sekaligus cek restock: kalau stok habis -> terbang beli
task.spawn(function()
	while alive do
		task.wait(1)
		if AUTO_POTION.on and not AUTO_POTION.busy then
			pcall(autoPotionRun)
		end
		pcall(autoRestockCheck)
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

local doCleanup
local api = {
	destroy = function()
		if doCleanup then pcall(doCleanup) end
	end,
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
	setGiveOres = function(v)
		v = v and true or false
		giveOresOn = v
		if uiGiveOres then uiGiveOres.set(v) end
		if not v then
			giveWait.active = false
			giveWait.host = nil
		end
	end,
	setMobEsp = function(v) v = v and true or false; uiMobEsp.set(v); if v then startMobESP() else stopMobESP() end end,
	setMobFarm = function(v) v = v and true or false; uiFarmMob.set(v); applyFarmMob(v) end,
	setSellOres = function(v)
		v = v and true or false
		AUTO_SELL.ores = v
		if uiSellOres then uiSellOres.set(v) end
		if v then AUTO_SELL.lastRun = 0 end
	end,
	setSellRunes = function(v)
		v = v and true or false
		AUTO_SELL.runes = v
		if uiSellRunes then uiSellRunes.set(v) end
		if v then AUTO_SELL.lastRun = 0 end
	end,
	setSellInterval = function(v)
		v = tonumber(v)
		if not v then return end
		AUTO_SELL.interval = math.clamp(v, 1, 300)
		if uiSellInterval then uiSellInterval.set(AUTO_SELL.interval) end
	end,
	testSell = function(kind)
		AUTO_SELL.test(kind == "rune" and "rune" or "ore")
	end,
	setAutoBuy = function(v)
		v = v and true or false
		if uiAutoBuy then uiAutoBuy.set(v) end
		applyAutoBuy(v)
	end,
	setAutoBuyPotion = function(name)
		if name == nil then return AUTO_BUY.potion end
		AUTO_BUY.potion = tostring(name)
		if uiAutoBuyPotionDd then uiAutoBuyPotionDd.refresh() end
		return AUTO_BUY.potion
	end,
	setAutoBuyQty = function(v)
		v = tonumber(v)
		if not v then return AUTO_BUY.qty end
		AUTO_BUY.qty = math.clamp(math.floor(v + 0.5), 1, 10)
		if uiAutoBuyQty then uiAutoBuyQty.set(AUTO_BUY.qty) end
		return AUTO_BUY.qty
	end,
	buyPotionNow = function()
		local _, hrp = getChar()
		if not AUTO_BUY.potion then return false, "pilih potion dulu" end
		if not hrp then return false, "karakter belum siap" end
		if AUTO_BUY.trip then stopAutoBuy("dibatalkan") end
		AUTO_BUY.queue = {}
		local started = startAutoBuyTrip(AUTO_BUY.potion, hrp.Position)
		return started, AUTO_BUY.status
	end,
	potionList = function() return potionVendorNames() end,
	setAutoPotion = function(v)
		v = v and true or false
		AUTO_POTION.on = v
		if uiAutoPotion then uiAutoPotion.set(v) end
		if v then AUTO_POTION.cooldown = {}; AUTO_POTION.status = "mulai" else AUTO_POTION.status = "mati" end
		return AUTO_POTION.on
	end,
	setAutoPotionList = function(ids)
		AUTO_POTION.selected = {}
		if type(ids) == "table" then
			for _, id in ipairs(ids) do AUTO_POTION.selected[tostring(id)] = true end
		end
		if uiAutoPotionDd then uiAutoPotionDd.refresh() end
		return autoPotionSelectedLabels()
	end,
	potionBag = function()
		local out = {}
		for _, p in ipairs(potionCatalog()) do out[#out + 1] = p.id end
		return out
	end,
	usePotionNow = function(id)
		id = tostring(id or "")
		if id == "" then return false, "pilih potion" end
		local ok = usePotionTool(id)
		AUTO_POTION.lastResult = (ok and "pakai " or "gagal ") .. id .. " • " .. os.date("%H:%M:%S")
		return ok
	end,
	setRetry = function(v) v = v and true or false; uiRetry.set(v); if v then startAutoRetry() else stopAutoRetry() end end,
	setReveal = function(v) v = v and true or false; uiReveal.set(v); if v then startAutoReveal() else stopAutoReveal() end end,
	status = function()
		return {
			rock = shortList(selectedRocks),
			ore = anySelected(selectedOres) and shortList(selectedOres) or "Off",
			target = target and target.name,
			mode = targetMode,
			crit = autoCrit,
			giveOres = giveOresOn,
			giveOreList = anySelected(giveOres) and shortList(giveOres) or "Off",
			giveWaiting = giveWait.active,
			espOn = espOn,
			farmOn = farmOn,
			mobEsp = mobEspOn,
			mobFarm = mobFarmOn,
			mobMode = MOB_CFG.mode,
			mobHitDistance = MOB_CFG.hitDistance,
			sellOres = AUTO_SELL.ores,
			sellRunes = AUTO_SELL.runes,
			sellInterval = AUTO_SELL.interval,
			sellLast = AUTO_SELL.lastResult,
			autoBuy = AUTO_BUY.on,
			autoBuyTrip = AUTO_BUY.trip,
			autoBuyPotion = AUTO_BUY.potion,
			autoBuyQty = AUTO_BUY.qty,
			autoBuyStatus = AUTO_BUY.status,
			autoBuyLast = AUTO_BUY.lastResult,
			farmPaused = farmPaused or mobFarmPaused,
			autoPotion = AUTO_POTION.on,
			autoPotionList = table.concat(autoPotionSelectedLabels(), ", "),
			autoPotionStatus = AUTO_POTION.status,
			autoPotionLast = AUTO_POTION.lastResult,
			mined = minedCount,
		}
	end,
}
_G.KennythPanel = api
_G.RockPanel = api

-- auto load setting yang tersimpan, lalu jalankan auto save berkala
pcall(restoreSettings)
startAutoSave()

----------------------------------------------------------------------
-- cleanup
----------------------------------------------------------------------
local function cleanup()
	alive = false
	settingsAlive = false
	if mainConn then mainConn:Disconnect(); mainConn = nil end
	AUTO_POTION.on = false
	AUTO_POTION.selected = {}
	AUTO_BUY.on = false
	stopAutoBuy("cleanup")
	stopFarm()
	stopMobFarm()
	stopEsp()
	stopMobESP()
	panelGui:Destroy()
	if _G.KennythPanel == api then _G.KennythPanel = nil end
	if _G.RockPanel == api then _G.RockPanel = nil end
	-- lepas dari daftar instance aktif
	local registry = _G.__kennythPanels
	if type(registry) == "table" then
		for i = #registry, 1, -1 do
			if registry[i] == cleanup then table.remove(registry, i) end
		end
	end
end
doCleanup = cleanup
-- daftarkan supaya reload berikutnya bisa mematikan instance ini sepenuhnya
do
	local registry = _G.__kennythPanels
	if type(registry) ~= "table" then
		registry = {}
		_G.__kennythPanels = registry
	end
	table.insert(registry, cleanup)
end
pcall(function() STATE.onCleanup(cleanup) end)

print("[KENNYTH] panel siap")
end
buildUI()

