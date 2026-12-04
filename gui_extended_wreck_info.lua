local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "Extended Wreck Info",
		desc = "Shows the rank chevron a unit had when it died above its wreck, and adds its rank, XP, resurrection cost and veterancy bonuses to the info panel when you hover it. Set the lowest chevron rank shown with /wreckinfo_min <2-16>",
		author = "Omar",
		date = "2026-12-02",
		license = "GNU GPL, v2 or later",
		layer = 0, -- below gui_info (1) so the info panel lines draw on top of it
		enabled = true,
	}
end

--------------------------------------------------------------------------------
-- How it works
--------------------------------------------------------------------------------
-- BAR's "Resurrection Behavior" gadget stores a dead unit's experience on its
-- wreck as the feature rules param "previous_xp" (so a resurrected unit gets its
-- rank back). But the engine creates death wrecks with allyteam -1, and the param
-- has default (private) visibility, so players can't read it, not even on their
-- own wrecks. Only full-view spectators can, and everyone after game over.
--
-- So the widget also keeps its own record: when an allied unit
-- dies, it notes the unit's XP, type and position. The wreck appears a moment
-- later (after the death animation); it is matched to that record by the unit
-- type it resurrects into (Spring.GetFeatureResurrect) and the nearest position.
-- Enemy unit XP can't be read by widgets, so enemy wrecks are never marked; enemy
-- deaths you see are recorded too, so their wrecks aren't paired with allied deaths.
--
-- Rank math matches Rank Icons GL4: 16 rank textures spread over 0..0.8 XP.
-- Rank 1 is never drawn there, so the first chevron is rank 2.

--------------------------------------------------------------------------------
-- Config
--------------------------------------------------------------------------------

local minRank = 2 -- lowest rank drawn; 2 = every chevron, 16 = max rank only

local WIDGET_NAME = "Extended Wreck Info"
local OPTION_ID = "extended_wreck_info__min_rank"
local optionsRegistered = false

local MAX_RANK_XP = 0.8 -- same as Rank Icons GL4
local ICON_SIZE = 12 -- elmos, half the icon width
local MIN_PIXELS = 7 -- smallest on-screen half width, so icons stay readable zoomed out
local ICON_GAP = 6 -- elmos above the top of the wreck model
local MAX_DRAW_DISTANCE = 6000 -- elmos from the camera
local ICON_ALPHA = 0.9
local PENDING_FRAMES = 60 -- how long a new feature is re-checked for the param
local DEATH_RECORD_FRAMES = 150 -- how long a death waits for its wreck (death animations take a while)
local MATCH_RADIUS = 96 -- elmos between where the unit died and where its wreck appeared

-- experience scaling from BAR's gamedata/modrules.lua (not exposed to Lua), for the info panel lines
local HEALTH_XP_SCALE = 2.5
local RELOAD_XP_SCALE = 1.25
local RESURRECT_ENERGY_FACTOR = 0.5 -- modrules resurrect.energyCostFactor (metal factor is 0)

--------------------------------------------------------------------------------
-- Locals
--------------------------------------------------------------------------------

local spGetAllFeatures = Spring.GetAllFeatures
local spGetFeatureRulesParam = Spring.GetFeatureRulesParam
local spGetFeaturePosition = Spring.GetFeaturePosition
local spGetFeatureHeight = Spring.GetFeatureHeight
local spGetFeatureRadius = Spring.GetFeatureRadius
local spGetCameraPosition = Spring.GetCameraPosition
local spGetCameraFOV = Spring.GetCameraFOV
local spGetViewGeometry = Spring.GetViewGeometry
local spIsSphereInView = Spring.IsSphereInView
local spIsGUIHidden = Spring.IsGUIHidden
local spGetGameFrame = Spring.GetGameFrame
local spGetFeatureResurrect = Spring.GetFeatureResurrect
local spGetFeatureDefID = Spring.GetFeatureDefID
local spGetUnitExperience = Spring.GetUnitExperience
local spGetUnitPosition = Spring.GetUnitPosition
local spGetSpectatingState = Spring.GetSpectatingState
local spGetMyAllyTeamID = Spring.GetMyAllyTeamID
local spGetMouseState = Spring.GetMouseState
local spTraceScreenRay = Spring.TraceScreenRay

local glTexture = gl.Texture
local glTexRect = gl.TexRect
local glColor = gl.Color
local glPushMatrix = gl.PushMatrix
local glPopMatrix = gl.PopMatrix
local glTranslate = gl.Translate
local glBillboard = gl.Billboard
local glDepthTest = gl.DepthTest
local glDepthMask = gl.DepthMask

local mathCeil, mathMax, mathMin, mathSqrt, mathFloor = math.ceil, math.max, math.min, math.sqrt, math.floor

local numRanks = #VFS.DirList("LuaUI/Images/ranks", "*.png")
if numRanks < 2 then
	numRanks = 16
end
local xpPerLevel = MAX_RANK_XP / (numRanks - 1)
local rankTextures = {}
for i = 1, numRanks do
	rankTextures[i] = "LuaUI/Images/ranks/rank" .. i .. ".png"
end

-- featureID -> { rank, x, y, z, r }
local wrecks = {}
-- rank -> { featureID -> entry }, so each texture is bound once per frame
local byRank = {}
for i = 1, numRanks do
	byRank[i] = {}
end
-- featureID -> last game frame to keep checking for the param
local pending = {}
-- recent deaths waiting for their wreck: { name, x, z, xp (false for enemies), frame }
local deaths = {}
-- featureID -> xp matched from a recorded death (kept across rescans)
local matchedXP = {}
-- featureDefIDs that can be resurrected: wrecks yes, heaps (debris, resurrectable = 0) no
local resurrectableDef = {}
for featureDefID, fd in pairs(FeatureDefs) do
	resurrectableDef[featureDefID] = fd.resurrectable ~= 0
end
-- unitDefIDs whose wrecks get nothing: structures that don't attack (mexes, solars,
-- factories, radars, nano towers, shield generators, anti-nukes, ...)
local function canAttack(ud)
	for _, w in ipairs(ud.weapons or {}) do
		local wd = WeaponDefs[w.weaponDef]
		if wd then
			local isShield = wd.type == "Shield" or (wd.shieldRadius or 0) > 0
			local isInterceptor = (wd.interceptor or 0) ~= 0 -- anti-nuke: only shoots missiles
			local isBogus = (wd.name or ""):lower():find("bogus", 1, true) ~= nil
			if not (isShield or isInterceptor or isBogus) then
				return true
			end
		end
	end
	return false
end
local hiddenUnitDef = {}
for unitDefID, ud in pairs(UnitDefs) do
	if (ud.isBuilding or ud.isImmobile) and not canAttack(ud) then
		hiddenUnitDef[unitDefID] = true
	end
end
-- unitDefID -> unit name, as Spring.GetFeatureResurrect reports it
local unitDefName = {}
-- unitDefID -> range gained per XP (Gunslinger), as unit_xp_range_bonus applies it
local rangeXPScale = {}
for unitDefID, ud in pairs(UnitDefs) do
	unitDefName[unitDefID] = ud.name
	local scale = ud.customParams and tonumber(ud.customParams.rangexpscale)
	if scale then
		rangeXPScale[unitDefID] = scale
	end
end
local viewKey -- spectating / full view / allyteam, to rescan only when what's readable changes

--------------------------------------------------------------------------------
-- Tracking
--------------------------------------------------------------------------------

local function getRank(xp)
	local rank = mathCeil(xp / xpPerLevel)
	if rank < 1 then
		return 1
	end
	return mathMin(rank, numRanks)
end

local function untrack(featureID)
	local entry = wrecks[featureID]
	if entry then
		byRank[entry.rank][featureID] = nil
		wrecks[featureID] = nil
	end
end

-- pair a new wreck with the recorded death of the same unit type nearest to it
local function matchDeath(featureID)
	if not next(deaths) then
		return nil
	end
	local name = spGetFeatureResurrect(featureID)
	if not name or name == "" then
		return nil -- a heap or a map feature: nothing to resurrect
	end
	local fx, _, fz = spGetFeaturePosition(featureID)
	if not fx then
		return nil
	end
	local bestIndex, bestDistSq = nil, MATCH_RADIUS * MATCH_RADIUS
	for i = 1, #deaths do
		local d = deaths[i]
		if d.name == name then
			local dx, dz = d.x - fx, d.z - fz
			local distSq = dx * dx + dz * dz
			if distSq <= bestDistSq then
				bestIndex, bestDistSq = i, distSq
			end
		end
	end
	if not bestIndex then
		return nil
	end
	local xp = deaths[bestIndex].xp -- false for an enemy death
	table.remove(deaths, bestIndex)
	if xp then
		matchedXP[featureID] = xp
	end
	return xp
end

-- returns xp (or nil), and whether the wreck is settled (no point checking it again)
local function getWreckXP(featureID)
	local xp = spGetFeatureRulesParam(featureID, "previous_xp") -- readable when spectating / after game over
	if xp ~= nil then
		return tonumber(xp) or 0, true
	end
	if matchedXP[featureID] then
		return matchedXP[featureID], true
	end
	xp = matchDeath(featureID)
	if xp == false then
		return nil, true -- an enemy unit's wreck
	end
	return xp, xp ~= nil
end

-- returns true once the feature is settled (marked, or known to have nothing to show)
local function track(featureID)
	-- only resurrectable wreckage: never debris (heaps), trees or rocks
	local featureDefID = spGetFeatureDefID(featureID)
	local resName = spGetFeatureResurrect(featureID)
	if not (featureDefID and resurrectableDef[featureDefID]) or not resName or resName == "" then
		untrack(featureID)
		return true
	end
	local ud = UnitDefNames[resName]
	if not ud or hiddenUnitDef[ud.id] then
		untrack(featureID)
		return true -- wreck of a non-attacking structure
	end
	local xp, settled = getWreckXP(featureID)
	if xp == nil then
		return settled -- an enemy wreck (settled), or not a known wreck (yet)
	end
	untrack(featureID)
	local rank = getRank(xp)
	local x, y, z = spGetFeaturePosition(featureID)
	if not x then
		return true
	end
	local height = (spGetFeatureHeight and spGetFeatureHeight(featureID)) or 0
	local radius = spGetFeatureRadius(featureID) or 16
	if height <= 0 then
		height = radius
	end
	local entry = {
		rank = rank,
		xp = xp,
		unitDefID = ud and ud.id,
		x = x,
		y = y + height + ICON_GAP,
		z = z,
		r = radius,
	}
	wrecks[featureID] = entry
	byRank[rank][featureID] = entry
	return true
end

local function getViewKey()
	local spec, fullView = spGetSpectatingState()
	return tostring(spec) .. "/" .. tostring(fullView) .. "/" .. tostring(spGetMyAllyTeamID())
end

local function rescan()
	viewKey = getViewKey()
	wrecks = {}
	pending = {}
	for i = 1, numRanks do
		byRank[i] = {}
	end
	local features = spGetAllFeatures()
	for i = 1, #features do
		track(features[i])
	end
end

--------------------------------------------------------------------------------
-- Options
--------------------------------------------------------------------------------

local function registerOptions()
	if optionsRegistered then
		return
	end
	if not (WG["options"] and WG["options"].addOptions) then
		return
	end
	WG["options"].addOptions({
		{
			id = OPTION_ID,
			widgetname = WIDGET_NAME,
			name = "Minimum rank",
			description = "Lowest rank to mark on wrecks. 2 shows every chevron, 16 only max-rank units.",
			type = "slider",
			min = 2,
			max = numRanks,
			step = 1,
			value = minRank,
			onchange = function(_, value)
				minRank = mathMax(2, mathMin(numRanks, mathFloor((tonumber(value) or 2) + 0.5)))
			end,
		},
	})
	optionsRegistered = true
end

local function unregisterOptions()
	if WG["options"] and WG["options"].removeOptions then
		WG["options"].removeOptions({ OPTION_ID })
	end
	optionsRegistered = false
end

local function minRankCommand(_, _, args)
	local value = args and tonumber(args[1])
	if not value then
		Spring.Echo("Extended Wreck Info: minimum rank is " .. minRank .. " (use /wreckinfo_min <2-" .. numRanks .. ">)")
		return true
	end
	minRank = mathMax(2, mathMin(numRanks, mathFloor(value + 0.5)))
	Spring.Echo("Extended Wreck Info: minimum rank set to " .. minRank)
	if optionsRegistered then -- re-list so the slider shows the new value
		unregisterOptions()
		registerOptions()
	end
	return true
end

--------------------------------------------------------------------------------
-- Info panel lines
--------------------------------------------------------------------------------
-- When you hover a wreck, BAR's Info widget (gui_info, bottom left) shows its name
-- and metal. It has no hook for adding lines, so for marked wrecks this widget
-- prints extra lines over the panel's empty space, using the panel's own layout
-- math (position, font size, padding, line spacing) so they line up under Metal.
-- The widget's layer (0) is below gui_info's (1), so it draws on top of it.

local LABEL = "\255\200\200\200" -- gui_info's label color
local VALUE = "\255\255\255\255" -- gui_info's value color
local BONUS = "\255\120\255\120"
local ENERGY = "\255\255\255\000" -- gui_info's energy color

local spGetActiveCommand = Spring.GetActiveCommand
local spGetFeatureResources = Spring.GetFeatureResources
local spGetConfigFloat = Spring.GetConfigFloat

local vsx, vsy = spGetViewGeometry()
local uiScale = spGetConfigFloat("ui_scale", 1) or 1

local function percent(fraction)
	return string.format("+%d%%", mathFloor(fraction * 100 + 0.5))
end

local function formatNumber(n)
	if string.formatSI then
		return string.formatSI(n)
	end
	return tostring(mathFloor(n + 0.5))
end

-- what resurrecting costs (Recoil CBuilder::UpdateResurrect / CFeature::AddBuildPower):
-- energy = unit energy cost x resurrect energyCostFactor, build power = unit build time;
-- a partly reclaimed wreck is first restored, paying back the reclaimed metal/energy
local function costLine(entry, featureID)
	local ud = entry.unitDefID and UnitDefs[entry.unitDefID]
	if not ud then
		return nil
	end
	local energy = (ud.energyCost or 0) * RESURRECT_ENERGY_FACTOR
	local work = ud.buildTime or 0
	local metal, defMetal, featureEnergy, defEnergy, reclaimLeft, reclaimTime = spGetFeatureResources(featureID)
	local restoreMetal = 0
	if reclaimLeft and reclaimLeft < 1 then
		restoreMetal = mathMax(0, (defMetal or 0) - (metal or 0))
		energy = energy + mathMax(0, (defEnergy or 0) - (featureEnergy or 0))
		work = work + (1 - reclaimLeft) * (reclaimTime or 0)
	end

	local line = LABEL .. "Resurrect  " .. ENERGY .. formatNumber(energy) .. " E"
	if restoreMetal >= 1 then
		line = line .. "  " .. VALUE .. formatNumber(restoreMetal) .. " M"
	end
	return line .. "   " .. VALUE .. formatNumber(work) .. LABEL .. " BP"
end

local function panelLines(entry, featureID)
	local limXP = entry.xp / (entry.xp + 1) -- the engine's bounded experience
	local lines = {
		LABEL .. "Rank  " .. VALUE .. entry.rank .. " / " .. numRanks
			.. LABEL .. "     XP  " .. VALUE .. string.format("%.2f", entry.xp),
	}
	lines[#lines + 1] = costLine(entry, featureID)
	if entry.xp <= 0 then
		lines[#lines + 1] = LABEL .. "No experience bonus"
		return lines
	end
	lines[#lines + 1] = LABEL .. "Rezzed  " .. BONUS .. percent(HEALTH_XP_SCALE * limXP) .. LABEL .. " health   "
		.. BONUS .. percent(RELOAD_XP_SCALE * limXP) .. LABEL .. " fire rate"
	local rangeScale = entry.unitDefID and rangeXPScale[entry.unitDefID]
	if rangeScale then
		local bonus = ((3 * entry.xp) / (1 + 3 * entry.xp)) * rangeScale
		lines[#lines + 1] = LABEL .. "Rezzed  " .. BONUS .. percent(bonus) .. LABEL .. " range"
	end
	return lines
end

-- the marked wreck gui_info is currently describing, if any (mirrors its display-mode checks)
local function hoveredWreck()
	if not (WG.info and WG.info.getPosition) or not next(wrecks) then
		return nil
	end
	if WG.buildmenu and WG.buildmenu.hoverID then
		return nil -- showing a build menu unit
	end
	local _, activeCmdID = spGetActiveCommand()
	if activeCmdID and activeCmdID < 0 then
		return nil -- placing a building: showing its unit
	end
	local mx, my, _, _, _, offScreen, cameraPan = spGetMouseState()
	if offScreen or cameraPan then
		return nil
	end
	if WG.guiPip and WG.guiPip.IsAbove and WG.guiPip.IsAbove(mx, my) then
		return nil
	end
	local widthFrac, heightFrac = WG.info.getPosition()
	if mx <= widthFrac * vsx and my <= heightFrac * vsy then
		return nil -- over the panel itself
	end
	local kind, featureID = spTraceScreenRay(mx, my)
	if kind ~= "feature" or not wrecks[featureID] then
		return nil
	end
	local resName = spGetFeatureResurrect(featureID)
	if not resName or resName == "" then
		untrack(featureID) -- no longer resurrectable (e.g. the restrict-resurrection modoption)
		return nil
	end
	return featureID, heightFrac * vsy
end

local function drawPanelLines()
	local featureID, panelHeight = hoveredWreck()
	if not featureID or not WG.fonts then
		return
	end
	local featureDef = FeatureDefs[spGetFeatureDefID(featureID)]
	if not featureDef then
		return
	end

	-- gui_info's layout (drawInfo / drawEngineTooltip)
	local scaleFactor = 0.95 - ((1 - uiScale) * 0.5)
	local fontSize = (panelHeight * 0.11) * scaleFactor
	local contentPadding = (panelHeight * 0.075) * scaleFactor
	local heightStep = fontSize * 1.4

	-- skip past what gui_info already printed: title, energy, metal
	local used = 0
	local title = featureDef.tooltip
	if title == "" then
		title = featureDef.translatedDescription
	end
	if title and title ~= "" then
		used = used + fontSize * 0.5
	end
	local metal, _, energy = spGetFeatureResources(featureID)
	if (energy or 0) > 0 then
		used = used + heightStep
	end
	if (metal or 0) > 0 then
		used = used + heightStep
	end

	local font = WG.fonts.getFont()
	font:Begin(true)
	font:SetTextColor(1, 1, 1, 1)
	font:SetOutlineColor(0.1, 0.1, 0.1, 1)
	for _, line in ipairs(panelLines(wrecks[featureID], featureID)) do
		used = used + heightStep
		local y = panelHeight - contentPadding - (fontSize * 0.8) - used
		if y < contentPadding * 0.3 then
			break -- out of room in the panel
		end
		font:Print(line, contentPadding, y, fontSize, "o")
	end
	font:End()
end

--------------------------------------------------------------------------------
-- Callins
--------------------------------------------------------------------------------

function widget:Initialize()
	widgetHandler.actionHandler:AddAction(self, "wreckinfo_min", minRankCommand, nil, "t")
	rescan()
	registerOptions()
end

function widget:Shutdown()
	widgetHandler.actionHandler:RemoveAction(self, "wreckinfo_min")
	unregisterOptions()
end

function widget:GetConfigData()
	return { minRank = minRank }
end

function widget:SetConfigData(data)
	if type(data) == "table" and tonumber(data.minRank) then
		minRank = mathMax(2, mathMin(numRanks, mathFloor(tonumber(data.minRank))))
	end
end

-- becoming a spectator, toggling full view, or switching teams changes which params are readable
-- (PlayerChanged also fires for other players' changes, so only rescan when our view changed)
function widget:PlayerChanged()
	if getViewKey() ~= viewKey then
		rescan()
	end
end

-- a unit died: remember its XP until its wreck appears. Enemy XP can't be read; their deaths
-- are still recorded (xp = false) so an enemy wreck isn't paired with a nearby allied death.
function widget:UnitDestroyed(unitID, unitDefID)
	if hiddenUnitDef[unitDefID] then
		return -- its wreck is never marked
	end
	local x, _, z = spGetUnitPosition(unitID)
	if not x then
		return
	end
	local xp = spGetUnitExperience(unitID) or false
	deaths[#deaths + 1] = { name = unitDefName[unitDefID], x = x, z = z, xp = xp, frame = spGetGameFrame() }
end

-- every wreck's param becomes readable once the game is over
function widget:GameOver()
	rescan()
end

function widget:FeatureCreated(featureID)
	-- the gadget may set the param after this callin runs; check again on the next frames
	if not track(featureID) then
		pending[featureID] = spGetGameFrame() + PENDING_FRAMES
	end
end

function widget:FeatureDestroyed(featureID)
	pending[featureID] = nil
	matchedXP[featureID] = nil
	untrack(featureID) -- reclaimed, resurrected, or destroyed into a heap
end

function widget:GameFrame(frame)
	-- drop deaths that never produced a wreck (blown to heaps, sunk without a corpse, ...)
	for i = #deaths, 1, -1 do
		if frame - deaths[i].frame > DEATH_RECORD_FRAMES then
			table.remove(deaths, i)
		end
	end
	if not next(pending) then
		return
	end
	for featureID, untilFrame in pairs(pending) do
		if track(featureID) or frame > untilFrame then
			pending[featureID] = nil
		end
	end
end

function widget:Update()
	-- Settings may load after this widget; keep trying until the option is listed
	if not optionsRegistered then
		registerOptions()
	end
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------

function widget:DrawWorld()
	if spIsGUIHidden() or not next(wrecks) then
		return
	end
	local camX, camY, camZ = spGetCameraPosition()
	local _, viewHeight = spGetViewGeometry()
	local fov = (spGetCameraFOV and spGetCameraFOV()) or 45
	local focal = (viewHeight * 0.5) / math.tan(math.rad(fov) * 0.5)
	local scale = (WG.rankicons and WG.rankicons.getScale and WG.rankicons.getScale()) or 1
	local maxDistSq = MAX_DRAW_DISTANCE * MAX_DRAW_DISTANCE

	glDepthTest(true)
	glDepthMask(false)
	glColor(1, 1, 1, ICON_ALPHA)
	for rank = numRanks, minRank, -1 do -- minRank is at least 2: rank 1 wrecks get panel info only
		local bucket = byRank[rank]
		if next(bucket) then
			glTexture(rankTextures[rank])
			for _, e in pairs(bucket) do
				local dx, dy, dz = e.x - camX, e.y - camY, e.z - camZ
				local distSq = dx * dx + dy * dy + dz * dz
				if distSq < maxDistSq and spIsSphereInView(e.x, e.y, e.z, e.r + ICON_SIZE) then
					local pixelsPerElmo = focal / mathMax(1, mathSqrt(distSq))
					local size = mathMax(ICON_SIZE * scale, MIN_PIXELS / pixelsPerElmo)
					glPushMatrix()
					glTranslate(e.x, e.y + size, e.z)
					glBillboard()
					glTexRect(-size, -size, size, size)
					glPopMatrix()
				end
			end
		end
	end
	glTexture(false)
	glColor(1, 1, 1, 1)
	glDepthMask(true)
end

function widget:DrawScreen()
	drawPanelLines()
end

function widget:ViewResize(newX, newY)
	vsx, vsy = newX, newY
	uiScale = spGetConfigFloat("ui_scale", 1) or 1
end
