-- Skyline Map Exporter for Transport Fever 2
-- Exports the open map to a `.tpf2map` JSON file readable directly by Skyline Map.
--
-- API notes (learned from TF2 modding docs & Cartograph/Tpf2MapExporter):
--  1. Engine queries (forEachEntityWithComponent, getComponent, getBaseHeightAt)
--     must run on the main thread; we step one layer per frame in guiUpdate.
--  2. sol2 userdata values (e.g. BASE_NODE.position, BASE_EDGE.tangent0) alias
--     engine scratch memory and must be copied into plain Lua numbers immediately.
--  3. BASE_EDGE tangent0/tangent1 are full-length Hermite derivatives (unlike
--     game.interface.getEntity which normalizes them).

local util = require("skyline_export_util")

----------------------------------------------------------------------
-- Configuration
----------------------------------------------------------------------
-- Leave empty to export into this mod's own `map_exports/` folder.
-- Or set an existing absolute directory path, e.g. "C:/Users/you/Documents/TPF2Export".
local CUSTOM_OUTPUT_FOLDER = ""
local TERRAIN_MAX_SIDE = 513       -- max grid samples on the longer axis
local TERRAIN_HEIGHT_SCALE = 10    -- Int16 quantization: 10 = 0.1 m vertical precision
local FOREST_GRID_SIZE = 256       -- tree density grid (256x256 Uint8)
local EXPORT_BUILDINGS = true      -- include town buildings, industries and depots
local EXPORT_LINES = true          -- include passenger & cargo transit lines

local OUTPUT_FOLDER = (function()
	if CUSTOM_OUTPUT_FOLDER ~= "" then return CUSTOM_OUTPUT_FOLDER end
	local info = debug.getinfo(1, "S")
	local src = (info and info.source or ""):gsub("^@", ""):gsub("\\", "/")
	local r = src:find("/res/")
	if r then return src:sub(1, r - 1) .. "/map_exports" end
	return "."
end)()

local function trace(...) print("[SkylineMapExporter]", ...) end

----------------------------------------------------------------------
-- State
----------------------------------------------------------------------
local guiState = {
	exporting = false,
	steps = nil,
	stepIndex = nil,
	ctx = nil,
	progressText = nil,
	statusText = nil,
	exportButton = nil,
	includeBuildings = EXPORT_BUILDINGS,
	includeLines = EXPORT_LINES,
	init = false,
}

----------------------------------------------------------------------
-- Reusable terrain height sampler
----------------------------------------------------------------------
local scratchV2
local function heightAt(x, y)
	if not scratchV2 then scratchV2 = api.type.Vec2f.new(0, 0) end
	scratchV2.x = x
	scratchV2.y = y
	return api.engine.terrain.getBaseHeightAt(scratchV2)
end

local function computeWaterLevel()
	local heights = {}
	local ok = pcall(function()
		api.engine.forEachEntityWithComponent(function(e)
			local m = api.engine.getComponent(e, api.type.ComponentType.WATER_MESH)
			if not m or not m.contours then return end
			for ci = 1, #m.contours do
				local verts = m.contours[ci].vertices
				for vi = 1, #verts do
					local p = verts[vi]
					heights[#heights + 1] = heightAt(p.x, p.y)
				end
			end
		end, api.type.ComponentType.WATER_MESH)
	end)
	if not ok or #heights == 0 then return 0 end
	table.sort(heights)
	return heights[math.floor(#heights / 2) + 1]
end

----------------------------------------------------------------------
-- Resolve streetType and trackType metadata once per type id
----------------------------------------------------------------------
local function inspectStreetType(typeId)
	local info = { name = tostring(typeId), cat = "urban", width = 8, sidewalk = 2, speed = 50, oneway = false, lanes = 2 }
	local ok, st = pcall(function() return api.res.streetTypeRep.get(typeId) end)
	if not ok or not st then return info end

	pcall(function()
		local fname = api.res.streetTypeRep.getName(typeId)
		if fname and fname ~= "" then info.name = fname end
	end)
	if st.categories and st.categories[1] then
		info.cat = tostring(st.categories[1])
	end
	if type(st.streetWidth) == "number" and st.streetWidth > 0 then
		info.width = st.streetWidth
	end
	if type(st.sidewalkWidth) == "number" and st.sidewalkWidth >= 0 then
		info.sidewalk = st.sidewalkWidth
	end
	if type(st.speed) == "number" and st.speed > 0 then
		-- TF2 streetType speed is stored in m/s (e.g. 11.11 => 40 km/h, 16.67 => 60 km/h)
		info.speed = math.floor(st.speed * 3.6 + 0.5)
	end
	-- Determine vehicle lane count & one-way from laneConfigs, excluding pedestrian sidewalks
	local fwd, bwd = 0, 0
	pcall(function()
		if st.laneConfigs and #st.laneConfigs > 0 then
			local n = #st.laneConfigs
			-- Check if transportModes marks vehicle lanes; fallback: outer 2 lanes are sidewalks when sidewalkWidth > 0
			local hasSidewalkPair = (info.sidewalk > 0 and n >= 3)
			local startIdx = hasSidewalkPair and 2 or 1
			local endIdx = hasSidewalkPair and (n - 1) or n
			for i = startIdx, endIdx do
				local lc = st.laneConfigs[i]
				if lc and lc.forward ~= nil then
					if lc.forward then fwd = fwd + 1 else bwd = bwd + 1 end
				end
			end
		end
	end)
	if fwd + bwd > 0 then
		info.lanes = fwd + bwd
		info.oneway = (fwd == 0 or bwd == 0)
	else
		local lowCat = string.lower(info.cat)
		local lowName = string.lower(info.name)
		info.oneway = (lowCat == "one-way" or lowCat == "highway"
			or string.find(lowName, "one_way") ~= nil
			or string.find(lowName, "oneway") ~= nil)
		info.lanes = math.max(info.oneway and 1 or 2, math.floor(info.width / 4 + 0.5))
	end
	return info
end

local function inspectTrackType(typeId)
	local info = { name = tostring(typeId), speed = 120, width = 5 }
	local ok, tt = pcall(function() return api.res.trackTypeRep.get(typeId) end)
	if not ok or not tt then return info end

	pcall(function()
		local fname = api.res.trackTypeRep.getName(typeId)
		if fname and fname ~= "" then info.name = fname end
	end)
	if type(tt.speedLimit) == "number" and tt.speedLimit > 0 then
		-- Track speedLimit is in m/s (e.g. 33.33 => 120 km/h, 83.33 => 300 km/h)
		info.speed = math.floor(tt.speedLimit * 3.6 + 0.5)
	end
	if type(tt.trackDistance) == "number" and tt.trackDistance > 0 then
		info.width = tt.trackDistance
	end
	return info
end

----------------------------------------------------------------------
-- Entity extraction steps (one per frame)
----------------------------------------------------------------------
local function stepTerrain(ctx)
	local bx, by = ctx.bx, ctx.by
	local maxAxis = math.max(bx, by)
	local w = math.max(17, math.floor(TERRAIN_MAX_SIDE * (bx / maxAxis) + 0.5))
	local h = math.max(17, math.floor(TERRAIN_MAX_SIDE * (by / maxAxis) + 0.5))
	trace("terrain: sampling " .. w .. "x" .. h .. " grid")

	local values = {}
	local idx = 0
	local stepX = (2 * bx) / (w - 1)
	local stepY = (2 * by) / (h - 1)
	for j = 0, h - 1 do
		local wy = -by + j * stepY
		for i = 0, w - 1 do
			local wx = -bx + i * stepX
			idx = idx + 1
			values[idx] = heightAt(wx, wy)
		end
	end

	ctx.waterLevel = computeWaterLevel()
	ctx.terrain = {
		w = w,
		h = h,
		scale = TERRAIN_HEIGHT_SCALE,
		heightB64 = util.encodeInt16B64(values, TERRAIN_HEIGHT_SCALE),
	}
	trace("terrain: done, waterLevel=" .. util.num(ctx.waterLevel))
end

local function stepNetworks(ctx)
	trace("networks: scanning BASE_EDGE")
	local nodes = {}        -- nodeId -> { x, y, z }
	local nodeOrder = {}    -- list of nodeIds
	local edges = {}
	local streetTypes = {}
	local trackTypes = {}
	local loggedStreet, loggedTrack = false, false

	local function ensureNode(nid)
		local p = nodes[nid]
		if p ~= nil then return p or nil end
		local nc = api.engine.getComponent(nid, api.type.ComponentType.BASE_NODE)
		if nc and nc.position then
			-- Copy immediately out of aliasing sol2 userdata
			p = { nc.position.x, nc.position.y, nc.position.z }
			nodes[nid] = p
			nodeOrder[#nodeOrder + 1] = nid
			return p
		end
		nodes[nid] = false
		return nil
	end

	api.engine.forEachEntityWithComponent(function(entity)
		local edge = api.engine.getComponent(entity, api.type.ComponentType.BASE_EDGE)
		if not edge then return end
		local n0, n1 = edge.node0, edge.node1
		local p0 = ensureNode(n0)
		local p1 = ensureNode(n1)
		if not p0 or not p1 then return end

		local dx, dy, dz = p1[1] - p0[1], p1[2] - p0[2], p1[3] - p0[3]
		if dx * dx + dy * dy < 0.25 then return end

		-- Copy Hermite tangents immediately out of sol2 userdata
		local t0x, t0y, t0z = dx, dy, dz
		local t1x, t1y, t1z = dx, dy, dz
		if edge.tangent0 then
			t0x, t0y, t0z = edge.tangent0.x, edge.tangent0.y, edge.tangent0.z
		end
		if edge.tangent1 then
			t1x, t1y, t1z = edge.tangent1.x, edge.tangent1.y, edge.tangent1.z
		end
		local bt = edge.type or 0 -- 0=ground, 1=bridge, 2=tunnel

		local te = api.engine.getComponent(entity, api.type.ComponentType.BASE_EDGE_TRACK)
		if te then
			local tid = te.trackType or 0
			if not trackTypes[tid] then
				trackTypes[tid] = inspectTrackType(tid)
				if not loggedTrack then
					loggedTrack = true
					local info = trackTypes[tid]
					trace("sample trackType", tid, info.name, "speed=" .. tostring(info.speed), "w=" .. tostring(info.width))
				end
			end
			local flags = te.catenary and 8 or 0
			edges[#edges + 1] = { entity, n0, n1, 1, tid, bt, t0x, t0y, t0z, t1x, t1y, t1z, flags }
		else
			local se = api.engine.getComponent(entity, api.type.ComponentType.BASE_EDGE_STREET)
			if not se then return end
			local sid = se.streetType or 0
			if not streetTypes[sid] then
				streetTypes[sid] = inspectStreetType(sid)
				if not loggedStreet then
					loggedStreet = true
					local info = streetTypes[sid]
					trace("sample streetType", sid, info.name, "cat=" .. info.cat, "w=" .. tostring(info.width), "spd=" .. tostring(info.speed), "lanes=" .. tostring(info.lanes), "ow=" .. tostring(info.oneway))
				end
			end
			local flags = 0
			if se.hasBus then flags = flags + 1 end
			local tramType = se.tramTrackType or 0
			if tramType == 1 then flags = flags + 2
			elseif tramType >= 2 then flags = flags + 4 end
			edges[#edges + 1] = { entity, n0, n1, 0, sid, bt, t0x, t0y, t0z, t1x, t1y, t1z, flags }
		end
	end, api.type.ComponentType.BASE_EDGE)

	ctx.nodes = nodes
	ctx.nodeOrder = nodeOrder
	ctx.edges = edges
	ctx.streetTypes = streetTypes
	ctx.trackTypes = trackTypes
	trace("networks: " .. #nodeOrder .. " nodes, " .. #edges .. " edges")
end

local function stepTowns(ctx)
	trace("towns: scanning TOWN")
	local towns = {}
	api.engine.forEachEntityWithComponent(function(entity)
		local ok, town = pcall(function() return game.interface.getEntity(entity) end)
		if not ok or not town or not town.position then return end
		local pop = nil
		if town.counts then
			pop = town.counts.RESIDENTIAL or town.counts.residential
		end
		local x, y, z = town.position[1], town.position[2], town.position[3] or heightAt(town.position[1], town.position[2])
		towns[#towns + 1] = {
			id = entity,
			name = town.name or ("Town " .. tostring(entity)),
			x = x, y = y, z = z,
			pop = pop,
		}
	end, api.type.ComponentType.TOWN)
	ctx.towns = towns
	trace("towns: " .. #towns)
end

local function stepStations(ctx)
	trace("stations: scanning STATION")
	local stations = {}
	local stationByGroup = {}
	local seenGroup = {}

	local function getNodePos(nid)
		local cached = ctx.nodes and ctx.nodes[nid]
		if cached and cached ~= false then return cached[1], cached[2], cached[3] end
		local nc = api.engine.getComponent(nid, api.type.ComponentType.BASE_NODE)
		if nc and nc.position then return nc.position.x, nc.position.y, nc.position.z end
		return nil
	end

	local function nameOf(ent)
		if not ent or ent < 0 then return nil end
		local nc = api.engine.getComponent(ent, api.type.ComponentType.NAME)
		if nc and nc.name and nc.name ~= "" then return nc.name end
		return nil
	end

	api.engine.forEachEntityWithComponent(function(entity)
		local station = api.engine.getComponent(entity, api.type.ComponentType.STATION)
		if not station then return end

		local groupId = entity
		pcall(function()
			local g = api.engine.system.stationGroupSystem.getStationGroup(entity)
			if g and g >= 0 then groupId = g end
		end)

		local constructionId = -1
		pcall(function()
			constructionId = api.engine.system.streetConnectorSystem.getConstructionEntityForStation(entity)
		end)

		local wx, wy, wz
		local linkedNodes = {}
		local linkedSet = {}
		local function addNode(nid)
			if nid and nid >= 0 and not linkedSet[nid] then
				linkedSet[nid] = true
				linkedNodes[#linkedNodes + 1] = nid
			end
		end

		if constructionId and constructionId ~= -1 then
			local c = api.engine.getComponent(constructionId, api.type.ComponentType.CONSTRUCTION)
			if c and c.transf then
				local o = c.transf:cols(3)
				wx, wy, wz = o.x, o.y, o.z
			end
		end

		if station.terminals then
			for ti = 1, #station.terminals do
				local term = station.terminals[ti]
				if term and term.vehicleNodeId then
					local ent = term.vehicleNodeId.entity
					local e = api.engine.getComponent(ent, api.type.ComponentType.BASE_EDGE)
					if e then
						addNode(e.node0)
						addNode(e.node1)
						if not wx then
							local x0, y0, z0 = getNodePos(e.node0)
							local x1, y1, z1 = getNodePos(e.node1)
							if x0 and x1 then
								wx, wy, wz = (x0 + x1) / 2, (y0 + y1) / 2, (z0 + z1) / 2
							end
						end
					else
						local nx, ny, nz = getNodePos(ent)
						if nx then
							addNode(ent)
							if not wx then wx, wy, wz = nx, ny, nz end
						end
					end
				end
			end
		end
		if not wx then return end

		local iface
		pcall(function() iface = game.interface.getEntity(entity) end)
		local carriers = (iface and iface.carriers) or {}
		local isCargo = (iface and iface.cargo) or station.cargo or false
		local carrier = (carriers.RAIL and "RAIL")
			or (carriers.TRAM and "TRAM")
			or (carriers.WATER and "WATER")
			or (carriers.AIR and "AIR")
			or "ROAD"

		local label = nameOf(groupId) or nameOf(entity) or nameOf(constructionId) or (iface and iface.name) or ""

		if seenGroup[groupId] then
			-- Merge linked network nodes into existing station group entry
			local prev = seenGroup[groupId]
			for i = 1, #linkedNodes do
				prev.nodeIds[#prev.nodeIds + 1] = linkedNodes[i]
			end
			if prev.name == "" and label ~= "" then prev.name = label end
			return
		end

		local entry = {
			id = entity,
			groupId = groupId,
			name = label,
			x = wx, y = wy, z = wz or heightAt(wx, wy),
			carrier = carrier,
			cargo = isCargo and true or false,
			nodeIds = linkedNodes,
		}
		seenGroup[groupId] = entry
		stationByGroup[groupId] = entry
		stationByGroup[entity] = entry
		stations[#stations + 1] = entry
	end, api.type.ComponentType.STATION)

	ctx.stations = stations
	ctx.stationByGroup = stationByGroup
	trace("stations: " .. #stations .. " station groups")
end

local function stepBuildings(ctx)
	ctx.buildings = {}
	if not guiState.includeBuildings then
		trace("buildings: skipped")
		return
	end
	trace("buildings: scanning TOWN_BUILDING, SIM_BUILDING & depots")
	local buildings = ctx.buildings
	local seenEnt = {}
	local nTownBld, nInd, nDepot, nModelFootprints, nBboxFallback = 0, 0, 0, 0, 0
	local loggedSample = false
	local nextSynthId = 90000000

	-- Cache model info: modelId -> { name, minX, minY, minZ, maxX, maxY, maxZ, skip } or false
	local modelCache = {}
	local loggedCube40 = false
	local function getModelInfo(modelId)
		local cached = modelCache[modelId]
		if cached ~= nil then return cached or nil end
		local info = false
		pcall(function()
			local m = api.res.modelRep.get(modelId)
			if not m then return end
			local mname = ""
			pcall(function() mname = api.res.modelRep.getName(modelId) or "" end)
			local low = string.lower(mname)
			local noCollider = false
			pcall(function()
				if m.collider ~= nil and m.collider.type == 0 then noCollider = true end
			end)
			-- Skip models with collider.type == 0 (NONE: invisible lane.mdl, tn_* wait areas, stock_lane)
			-- plus trees, props, fences, lamps, persons, vehicles, markers, ground decals.
			local skip = noCollider
				or (string.find(low, "tree/") ~= nil
				or string.find(low, "^asset/") ~= nil
				or string.find(low, "/asset/") ~= nil
				or string.find(low, "fence") ~= nil
				or string.find(low, "lamp") ~= nil
				or string.find(low, "person") ~= nil
				or string.find(low, "animal") ~= nil
				or string.find(low, "vehicle") ~= nil
				or string.find(low, "ground") ~= nil
				or string.find(low, "decal") ~= nil
				or string.find(low, "sign") ~= nil
				or string.find(low, "dummy") ~= nil
				or string.find(low, "empty") ~= nil
				or string.find(low, "smoke") ~= nil
				or string.find(low, "emitter") ~= nil
				or string.find(low, "particle") ~= nil
				or string.find(low, "sound") ~= nil
				or string.find(low, "invisible") ~= nil
				or string.find(low, "marker") ~= nil
				or string.find(low, "collider") ~= nil
				or string.find(low, "cargo_area") ~= nil
				or string.find(low, "stock") ~= nil
				or string.find(low, "lane") ~= nil)
			local bi = m.boundingInfo
			local bmin = bi and (bi.bbMin or bi.min)
			local bmax = bi and (bi.bbMax or bi.max)
			if bmin and bmax then
				local x0 = bmin.x or bmin[1]
				local y0 = bmin.y or bmin[2]
				local z0 = bmin.z or bmin[3]
				local x1 = bmax.x or bmax[1]
				local y1 = bmax.y or bmax[2]
				local z1 = bmax.z or bmax[3]
				if x0 and y0 and z0 and x1 and y1 and z1 then
					info = { name = mname, x0 = x0, y0 = y0, z0 = z0, x1 = x1, y1 = y1, z1 = z1, skip = skip, noCollider = noCollider }
				end
			end
		end)
		modelCache[modelId] = info
		return info or nil
	end

	-- Extract basis (c0, c1, c2, o) from either Mat4f userdata (:cols) or 16-number array
	local function readMat4(tr)
		if not tr then return nil end
		if type(tr) == "table" and tr[16] ~= nil then
			return tr[1], tr[2], tr[3], tr[5], tr[6], tr[7], tr[9], tr[10], tr[11], tr[13], tr[14], tr[15]
		end
		local ok, c0x, c0y, c0z, c1x, c1y, c1z, c2x, c2y, c2z, ox, oy, oz = pcall(function()
			local a = tr:cols(0); local ax, ay, az = a.x, a.y, a.z
			local b = tr:cols(1); local bx, by, bz = b.x, b.y, b.z
			local c = tr:cols(2); local cx, cy, cz = c.x, c.y, c.z
			local d = tr:cols(3); local dx, dy, dz = d.x, d.y, d.z
			return ax, ay, az, bx, by, bz, cx, cy, cz, dx, dy, dz
		end)
		if ok and ox ~= nil then
			return c0x, c0y, c0z, c1x, c1y, c1z, c2x, c2y, c2z, ox, oy, oz
		end
		return nil
	end

	-- Extract actual rotated building model rectangles from MODEL_INSTANCE_LIST on candidate entities.
	-- Returns list of { x, y, z, w, d, h, rot, area } sorted largest-first.
	local function modelFootprints(candidates, kind)
		local isStation = (kind == "station")
		local found = {}
		local function scanEntity(ent)
			if not ent or ent < 0 then return end
			local mil = api.engine.getComponent(ent, api.type.ComponentType.MODEL_INSTANCE_LIST)
			if not mil then return end

			if not loggedSample then
				loggedSample = true
				local nf = (mil.fatInstances and #mil.fatInstances) or 0
				local nt = (mil.thinInstances and #mil.thinInstances) or 0
				local sampleDesc = "fat=" .. nf .. " thin=" .. nt
				if nf > 0 then
					pcall(function()
						local ins = mil.fatInstances[1]
						local mid = ins.modelId
						local m = mid and api.res.modelRep.get(mid)
						local mn = mid and api.res.modelRep.getName(mid) or "?"
						local bi = m and m.boundingInfo
						sampleDesc = sampleDesc .. " f1=" .. tostring(mn) .. " trType=" .. type(ins.transf)
							.. " bi=" .. tostring(bi ~= nil)
							.. " bbMin=" .. tostring(bi and bi.bbMin ~= nil)
							.. " min=" .. tostring(bi and bi.min ~= nil)
					end)
				elseif nt > 0 then
					pcall(function()
						local ins = mil.thinInstances[1]
						local mid = ins.modelId
						local mn = mid and api.res.modelRep.getName(mid) or "?"
						sampleDesc = sampleDesc .. " t1=" .. tostring(mn)
					end)
				end
				trace("sample MIL on ent " .. tostring(ent) .. ": " .. sampleDesc)
			end

			-- 1. fatInstances (full 4x4 transform)
			pcall(function()
				if not mil.fatInstances then return end
				for i = 1, #mil.fatInstances do
					local inst = mil.fatInstances[i]
					local mi = inst and inst.modelId and getModelInfo(inst.modelId)
					if mi and not mi.skip then
						local lw = mi.x1 - mi.x0
						local ld = mi.y1 - mi.y0
						local lh = mi.z1 - mi.z0
						-- Require physical above-ground height (mi.z1 >= 2.5m for buildings/industries drops curbs/borders/pools/fences;
						-- stations allow low platforms/docks since collider.type==0 already filters invisible tn_* waiting areas).
						local tallEnough = isStation and (mi.z1 >= 0.5 or (mi.z1 >= -0.1 and lh >= 1.5)) or (mi.z1 >= 2.5)
						if lw >= 3 and ld >= 3 and tallEnough then
							local c0x, c0y, c0z, c1x, c1y, c1z, c2x, c2y, c2z, ox, oy, oz = readMat4(inst.transf)
							if ox ~= nil then
								local sx = math.sqrt(c0x * c0x + c0y * c0y)
								local sy = math.sqrt(c1x * c1x + c1y * c1y)
								local sz = math.sqrt(c2x * c2x + c2y * c2y + c2z * c2z)
								if sx > 0.05 and sy > 0.05 then
									local lcx = (mi.x0 + mi.x1) * 0.5
									local lcy = (mi.y0 + mi.y1) * 0.5
									local cx = ox + c0x * lcx + c1x * lcy
									local cy = oy + c0y * lcx + c1y * lcy
									local cz = oz + c0z * lcx + c1z * lcy + c2z * math.max(0, mi.z0)
									local rot = math.atan2(c0y, c0x)
									local w = math.max(3, math.min(200, lw * sx))
									local d = math.max(3, math.min(200, ld * sy))
									local aboveH = math.max(isStation and 1.5 or 2.5, mi.z1)
									local h = math.max(isStation and 1.5 or 2.5, math.min(180, aboveH * math.max(0.5, sz)))
									local pts = {
										{ ox + c0x * mi.x0 + c1x * mi.y0, oy + c0y * mi.x0 + c1y * mi.y0 },
										{ ox + c0x * mi.x1 + c1x * mi.y0, oy + c0y * mi.x1 + c1y * mi.y0 },
										{ ox + c0x * mi.x1 + c1x * mi.y1, oy + c0y * mi.x1 + c1y * mi.y1 },
										{ ox + c0x * mi.x0 + c1x * mi.y1, oy + c0y * mi.x0 + c1y * mi.y1 },
									}
									found[#found + 1] = { x = cx, y = cy, z = cz, w = w, d = d, h = h, rot = rot, area = w * d, pts = pts }
								end
							end
						end
					end
				end
			end)

			-- 2. thinInstances (pos, rot, scale)
			pcall(function()
				if not mil.thinInstances then return end
				for i = 1, #mil.thinInstances do
					local inst = mil.thinInstances[i]
					local mi = inst and inst.modelId and getModelInfo(inst.modelId)
					if mi and not mi.skip and inst.pos then
						local lw = mi.x1 - mi.x0
						local ld = mi.y1 - mi.y0
						local lh = mi.z1 - mi.z0
						local tallEnough = isStation and (mi.z1 >= 0.5 or (mi.z1 >= -0.1 and lh >= 1.5)) or (mi.z1 >= 2.5)
						if lw >= 3 and ld >= 3 and tallEnough then
							local px, py, pz = inst.pos.x, inst.pos.y, inst.pos.z
							local rot = inst.rot or 0
							local sc = (type(inst.scale) == "number" and inst.scale > 0.05) and inst.scale or 1
							local ca, sa = math.cos(rot), math.sin(rot)
							local lcx = (mi.x0 + mi.x1) * 0.5 * sc
							local lcy = (mi.y0 + mi.y1) * 0.5 * sc
							local cx = px + lcx * ca - lcy * sa
							local cy = py + lcx * sa + lcy * ca
							local w = math.max(3, math.min(200, lw * sc))
							local d = math.max(3, math.min(200, ld * sc))
							local aboveH = math.max(isStation and 1.5 or 2.5, mi.z1)
							local h = math.max(isStation and 1.5 or 2.5, math.min(180, aboveH * sc))
							found[#found + 1] = { x = cx, y = cy, z = pz + math.max(0, mi.z0) * sc, w = w, d = d, h = h, rot = rot, area = w * d }
						end
					end
				end
			end)
		end

		for i = 1, #candidates do scanEntity(candidates[i]) end
		table.sort(found, function(a, b) return a.area > b.area end)
		return found
	end

	local nParcelFaceLots, nLotPolys, nLotSkippedStroke = 0, 0, 0
	local loggedLot = false

	-- Drop nearly-collinear points to stay within Skyline Map's 16-vertex building ring cap while preserving corners.
	local function simplifyRing(pts, maxPts)
		if #pts <= maxPts then return pts end
		local cur = {}
		for i = 1, #pts do cur[i] = pts[i] end
		while #cur > maxPts do
			local bestIdx, bestArea = 1, math.huge
			local n = #cur
			for i = 1, n do
				local a = cur[i == 1 and n or (i - 1)]
				local b = cur[i]
				local c = cur[i == n and 1 or (i + 1)]
				local area2 = math.abs((b[1] - a[1]) * (c[2] - a[2]) - (b[2] - a[2]) * (c[1] - a[1]))
				if area2 < bestArea then bestArea = area2; bestIdx = i end
			end
			table.remove(cur, bestIdx)
		end
		return cur
	end

	-- Transform a construction's native con.params.parcelFace (exact road-hugging fence polygon in local coords) to world coords.
	local function emitParcelFaceLot(con, tb, kind)
		if not con or not con.transf then return 0 end
		local c0x, c0y, c0z, c1x, c1y, c1z, c2x, c2y, c2z, ox, oy, oz = readMat4(con.transf)
		if ox == nil then return 0 end

		local localPts = nil
		pcall(function()
			if con.params and con.params.parcelFace and #con.params.parcelFace >= 3 then
				localPts = con.params.parcelFace
			end
		end)

		local pts = {}
		if localPts then
			for i = 1, #localPts do
				local p = localPts[i]
				if p then
					local lx = p[1] or p.x or 0
					local ly = p[2] or p.y or 0
					local lz = p[3] or p.z or 0
					local wx = ox + c0x * lx + c1x * ly + c2x * lz
					local wy = oy + c0y * lx + c1y * ly + c2y * lz
					local prev = pts[#pts]
					if not prev or ((wx - prev[1]) * (wx - prev[1]) + (wy - prev[2]) * (wy - prev[2])) > 0.01 then
						pts[#pts + 1] = { wx, wy }
					end
				end
			end
		elseif tb then
			-- Official townbuildingutil.lua fallback: 8m per parcel cell, x in [-W*4, +W*4], y in [0, D*8]
			local wCells, dCells = 0, 0
			pcall(function()
				if tb.parcels then wCells = #tb.parcels end
				if type(tb.depth) == "number" then dCells = tb.depth end
			end)
			if wCells > 0 and dCells > 0 then
				local hx = wCells * 4
				local hy = dCells * 8
				local corners = { { -hx, 0 }, { hx, 0 }, { hx, hy }, { -hx, hy } }
				for i = 1, 4 do
					local lx, ly = corners[i][1], corners[i][2]
					pts[#pts + 1] = { ox + c0x * lx + c1x * ly, oy + c0y * lx + c1y * ly }
				end
			end
		end

		if #pts > 3 then
			local a, z = pts[1], pts[#pts]
			if ((a[1] - z[1]) * (a[1] - z[1]) + (a[2] - z[2]) * (a[2] - z[2])) <= 0.01 then
				pts[#pts] = nil
			end
		end
		if #pts < 3 then return 0 end

		pts = simplifyRing(pts, 16)
		local sx, sy = 0, 0
		for i = 1, #pts do sx = sx + pts[i][1]; sy = sy + pts[i][2] end
		local cx, cy = sx / #pts, sy / #pts
		nextSynthId = nextSynthId + 1
		buildings[#buildings + 1] = {
			id = nextSynthId, name = "", kind = kind, lot = true,
			x = cx, y = cy, z = oz or heightAt(cx, cy), w = 0, d = 0, h = 0, rot = 0, pts = pts,
		}
		nParcelFaceLots = nParcelFaceLots + 1
		return 1
	end

	-- Extract the exact outer boundary ring (supporting concave / L-shaped / irregular lots)
	-- from a triangle list (every 3 consecutive Vec2f entries = 1 triangle) by keeping edges used once.
	local function boundaryFromTriangles(tris)
		local n = #tris
		if n < 3 or (n % 3) ~= 0 then return nil end
		local keyOf = function(x, y) return math.floor(x * 100 + 0.5) .. "," .. math.floor(y * 100 + 0.5) end
		local coords = {}
		local edgeCount = {}
		local directed = {} -- undirKey -> { aKey, bKey }
		local function addEdge(ax, ay, bx, by)
			local ka, kb = keyOf(ax, ay), keyOf(bx, by)
			if ka == kb then return end
			coords[ka] = { ax, ay }
			coords[kb] = { bx, by }
			local uk = (ka < kb) and (ka .. "|" .. kb) or (kb .. "|" .. ka)
			edgeCount[uk] = (edgeCount[uk] or 0) + 1
			directed[uk] = { ka, kb }
		end
		for i = 1, n, 3 do
			-- Copy each Vec2f immediately to avoid sol2 scratch-buffer aliasing across consecutive reads.
			local a = tris[i];     local ax, ay = a and a.x, a and a.y
			local b = tris[i + 1]; local bx, by = b and b.x, b and b.y
			local c = tris[i + 2]; local cx, cy = c and c.x, c and c.y
			if type(ax) == "number" and type(bx) == "number" and type(cx) == "number" then
				addEdge(ax, ay, bx, by)
				addEdge(bx, by, cx, cy)
				addEdge(cx, cy, ax, ay)
			end
		end
		-- Build adjacency over boundary edges (count == 1)
		local adj = {}
		local startKey = nil
		for uk, cnt in pairs(edgeCount) do
			if cnt == 1 then
				local pair = directed[uk]
				local ka, kb = pair[1], pair[2]
				if not adj[ka] then adj[ka] = {} end
				if not adj[kb] then adj[kb] = {} end
				adj[ka][#adj[ka] + 1] = kb
				adj[kb][#adj[kb] + 1] = ka
				if not startKey then startKey = ka end
			end
		end
		if not startKey then return nil end
		-- Walk the longest closed boundary loop
		local visited = {}
		local bestRing = nil
		for sKey in pairs(adj) do
			if not visited[sKey] then
				local ring = {}
				local cur, prev = sKey, nil
				local steps = 0
				while cur and steps < 500 do
					visited[cur] = true
					ring[#ring + 1] = coords[cur]
					local nbs = adj[cur]
					local nxt = nil
					if nbs then
						for i = 1, #nbs do
							if nbs[i] ~= prev and (not visited[nbs[i]] or (nbs[i] == sKey and #ring >= 3)) then
								nxt = nbs[i]
								break
							end
						end
					end
					if not nxt or nxt == sKey then break end
					prev, cur = cur, nxt
					steps = steps + 1
				end
				if #ring >= 3 and (not bestRing or #ring > #bestRing) then
					bestRing = ring
				end
			end
		end
		return bestRing
	end

	-- Fallback 2D convex hull only if boundary walk cannot form a loop.
	local function convexHull(pts)
		local sorted = {}
		for i = 1, #pts do sorted[i] = pts[i] end
		table.sort(sorted, function(a, b)
			if a[1] ~= b[1] then return a[1] < b[1] end
			return a[2] < b[2]
		end)
		local function cross(o, a, b)
			return (a[1] - o[1]) * (b[2] - o[2]) - (a[2] - o[2]) * (b[1] - o[1])
		end
		local lower = {}
		for i = 1, #sorted do
			local p = sorted[i]
			while #lower >= 2 and cross(lower[#lower - 1], lower[#lower], p) <= 0 do
				lower[#lower] = nil
			end
			lower[#lower + 1] = p
		end
		local upper = {}
		for i = #sorted, 1, -1 do
			local p = sorted[i]
			while #upper >= 2 and cross(upper[#upper - 1], upper[#upper], p) <= 0 do
				upper[#upper] = nil
			end
			upper[#upper + 1] = p
		end
		lower[#lower] = nil
		upper[#upper] = nil
		for i = 1, #upper do lower[#lower + 1] = upper[i] end
		return lower
	end

	-- Extract native solid ground-lot polygons from ComponentType.LOT_LIST (skipping solid=false stroke ribbons).
	local function emitNativeLots(cands, kind, carrier)
		local LOT_LIST_CT = api.type.ComponentType.LOT_LIST
		if not LOT_LIST_CT then return 0 end
		local added = 0
		for ci = 1, #cands do
			local ent = cands[ci]
			if ent and ent >= 0 then
				local ll = api.engine.getComponent(ent, LOT_LIST_CT)
				if ll and ll.lots then
					pcall(function()
						for li = 1, #ll.lots do
							local lot = ll.lots[li]
							local isSolid = lot and lot.solid == true
							local nv = (lot and lot.vertices) and #lot.vertices or 0
							local nt = (lot and lot.triangles) and #lot.triangles or 0
							if not loggedLot then
								loggedLot = true
								local tk = ""
								pcall(function() tk = tostring(lot.texKey or "") end)
								trace("sample LOT_LIST on ent " .. tostring(ent) .. ": #lots=" .. tostring(#ll.lots)
									.. " #verts=" .. tostring(nv) .. " #tris=" .. tostring(nt)
									.. " texKey=" .. tk .. " solid=" .. tostring(isSolid))
							end
							if not isSolid then
								nLotSkippedStroke = nLotSkippedStroke + 1
							elseif nv >= 3 or (nt >= 3 and (nt % 3) == 0) then
								local pts = {}
								if nv >= 3 then
									for vi = 1, nv do
										local v = lot.vertices[vi]
										if v then
											local vx, vy = v.x, v.y
											if type(vx) == "number" and type(vy) == "number" then
												local prev = pts[#pts]
												if not prev or ((vx - prev[1]) * (vx - prev[1]) + (vy - prev[2]) * (vy - prev[2])) > 0.01 then
													pts[#pts + 1] = { vx, vy }
												end
											end
										end
									end
									-- Drop closing vertex if identical to first
									if #pts > 3 then
										local a, z = pts[1], pts[#pts]
										if ((a[1] - z[1]) * (a[1] - z[1]) + (a[2] - z[2]) * (a[2] - z[2])) <= 0.01 then
											pts[#pts] = nil
										end
									end
								end
								if #pts < 3 and nt >= 3 and (nt % 3) == 0 then
									local ring = boundaryFromTriangles(lot.triangles)
									if ring and #ring >= 3 then pts = ring end
								elseif #pts >= 3 then
									-- Detect triangulated quad/mesh vertex lists (non-adjacent repeated corners like A,B,A,B,C,D,C,B)
									local uniq, seenKey = {}, {}
									local hasNonAdjDup = false
									for pi = 1, #pts do
										local k = math.floor(pts[pi][1] * 10 + 0.5) .. "," .. math.floor(pts[pi][2] * 10 + 0.5)
										if seenKey[k] then
											hasNonAdjDup = true
										else
											seenKey[k] = true
											uniq[#uniq + 1] = pts[pi]
										end
									end
									if hasNonAdjDup then
										local ring = (lot.triangles and #lot.triangles >= 3) and boundaryFromTriangles(lot.triangles) or nil
										if not ring and #pts >= 3 and (#pts % 3) == 0 then
											local triLike = {}
											for pi = 1, #pts do triLike[pi] = { x = pts[pi][1], y = pts[pi][2] } end
											ring = boundaryFromTriangles(triLike)
										end
										if ring and #ring >= 3 then
											pts = ring
										elseif #uniq >= 3 then
											pts = convexHull(uniq)
										end
									end
								end
								if #pts >= 3 then
									pts = simplifyRing(pts, 16)
									local sx, sy = 0, 0
									for pi = 1, #pts do sx = sx + pts[pi][1]; sy = sy + pts[pi][2] end
									local cx, cy = sx / #pts, sy / #pts
									nextSynthId = nextSynthId + 1
									buildings[#buildings + 1] = {
										id = nextSynthId, name = "", kind = kind, carrier = carrier, lot = true,
										x = cx, y = cy, z = heightAt(cx, cy), w = 0, d = 0, h = 0, rot = 0, pts = pts,
									}
									added = added + 1
									nLotPolys = nLotPolys + 1
								end
							end
						end
					end)
				end
			end
		end
		return added
	end

	local function pushEntityBuildings(id, name, kind, conEnt, childEnt, con, maxParts, defW, defD, defH, carrier, emitFallbackLot, tb)
		local cands = { conEnt }
		if childEnt and childEnt ~= conEnt then cands[#cands + 1] = childEnt end
		local parts = modelFootprints(cands, kind)

		-- 1. Town buildings use native con.params.parcelFace (exact road-hugging parcel polygon);
		--    industries / stations / depots use solid LOT_LIST ground polygons.
		local gotLots = 0
		if tb then
			gotLots = emitParcelFaceLot(con, tb, kind)
		else
			gotLots = emitNativeLots(cands, kind, carrier)
		end

		-- 2. Only if an industry/station/depot had no LOT_LIST, fall back to raw fatInstances extent (0 padding)
		local c0x, c0y, _, _, _, _, _, _, _, ox, oy, oz = readMat4(con and con.transf)
		local conRot = (c0x and c0y) and math.atan2(c0y, c0x) or 0
		if gotLots == 0 and emitFallbackLot and ox and c0x and c0y then
			local len = math.sqrt(c0x * c0x + c0y * c0y)
			local ux, uy = (len > 1e-6) and (c0x / len) or 1, (len > 1e-6) and (c0y / len) or 0
			local vx, vy = -uy, ux
			local minU, maxU, minV, maxV = math.huge, -math.huge, math.huge, -math.huge
			local hasLotPts = false
			-- Project all non-tree fatInstances onto construction's local axes to get the true rotated lot/yard
			local maxSpan = (kind == "industry") and 110 or (kind == "station") and 160 or 32
			for ci = 1, #cands do
				local ent = cands[ci]
				local mil = ent and ent >= 0 and api.engine.getComponent(ent, api.type.ComponentType.MODEL_INSTANCE_LIST) or nil
				if mil and mil.fatInstances then
					pcall(function()
						for i = 1, #mil.fatInstances do
							local inst = mil.fatInstances[i]
							local mi = inst and inst.modelId and getModelInfo(inst.modelId)
							if mi then
								local low = string.lower(mi.name or "")
								-- Include buildings, yards, platforms, fences; skip trees/shrubs/animals/persons/vehicles
								local skipLot = mi.noCollider
									or (string.find(low, "tree/") ~= nil
									or string.find(low, "bush") ~= nil
									or string.find(low, "shrub") ~= nil
									or string.find(low, "hedge") ~= nil
									or string.find(low, "person") ~= nil
									or string.find(low, "animal") ~= nil
									or string.find(low, "vehicle") ~= nil)
								if not skipLot then
									local ic0x, ic0y, _, ic1x, ic1y, _, _, _, _, iox, ioy = readMat4(inst.transf)
									if iox ~= nil then
										for xi = 1, 2 do
											local lx = xi == 1 and mi.x0 or mi.x1
											for yi = 1, 2 do
												local ly = yi == 1 and mi.y0 or mi.y1
												local wx = iox + ic0x * lx + ic1x * ly
												local wy = ioy + ic0y * lx + ic1y * ly
												local dx, dy = wx - ox, wy - oy
												local u = dx * ux + dy * uy
												local v = dx * vx + dy * vy
												if math.abs(u) <= maxSpan and math.abs(v) <= maxSpan then
													if u < minU then minU = u end
													if u > maxU then maxU = u end
													if v < minV then minV = v end
													if v > maxV then maxV = v end
													hasLotPts = true
												end
											end
										end
									end
								end
							end
						end
					end)
				end
			end
			if hasLotPts and maxU > minU and maxV > minV then
				local lw = math.max(4, math.min(maxSpan * 2, maxU - minU))
				local ld = math.max(4, math.min(maxSpan * 2, maxV - minV))
				local cu, cv = (minU + maxU) * 0.5, (minV + maxV) * 0.5
				local lcx = ox + ux * cu + vx * cv
				local lcy = oy + uy * cu + vy * cv
				nextSynthId = nextSynthId + 1
				buildings[#buildings + 1] = {
					id = nextSynthId, name = "", kind = kind, carrier = carrier, lot = true,
					x = lcx, y = lcy, z = oz or heightAt(lcx, lcy),
					w = lw, d = ld, h = 0, rot = conRot,
				}
			end
		end

		if #parts > 0 then
			local limit = math.min(#parts, maxParts or 1)
			for i = 1, limit do
				local p = parts[i]
				local bid = id
				if i > 1 then
					nextSynthId = nextSynthId + 1
					bid = nextSynthId
				end
				buildings[#buildings + 1] = {
					id = bid,
					name = (i == 1) and (name or "") or "",
					kind = kind,
					carrier = carrier,
					x = p.x, y = p.y, z = p.z or heightAt(p.x, p.y),
					w = p.w, d = p.d, h = p.h, rot = p.rot, pts = p.pts,
				}
				nModelFootprints = nModelFootprints + 1
			end
			return true
		end

		-- Fallback: con.transf position/rotation + reasonable size (capped so AABB doesn't create giant blocks)
		local rot = conRot
		local x, y, z, w, d, h = ox, oy, oz, defW or 14, defD or 12, defH or 9
		local bb = api.engine.getComponent(conEnt, api.type.ComponentType.BOUNDING_VOLUME)
			or (childEnt and api.engine.getComponent(childEnt, api.type.ComponentType.BOUNDING_VOLUME))
		if bb then
			local okBox, minX, minY, minZ, maxX, maxY, maxZ = pcall(function()
				local box = bb.bbox or bb.bb or bb
				return box.min.x, box.min.y, box.min.z, box.max.x, box.max.y, box.max.z
			end)
			if okBox and minX and maxX and maxX > minX and maxY > minY then
				if not x then x = (minX + maxX) * 0.5; y = (minY + maxY) * 0.5; z = minZ end
				local cap = (kind == "industry") and 56 or 24
				w = math.max(5, math.min(cap, (maxX - minX) * 0.55))
				d = math.max(5, math.min(cap, (maxY - minY) * 0.55))
				h = math.max(4, math.min(40, (maxZ - minZ) * 0.6))
				nBboxFallback = nBboxFallback + 1
			end
		end
		if not x or not y then return false end
		buildings[#buildings + 1] = {
			id = id, name = name or "", kind = kind, carrier = carrier,
			x = x, y = y, z = z or heightAt(x, y),
			w = w, d = d, h = h, rot = rot,
		}
		return true
	end

	-- 1. Town buildings (residential / commercial / industrial) via TOWN_BUILDING
	local okTb, errTb = pcall(function()
		api.engine.forEachEntityWithComponent(function(entity)
			if seenEnt[entity] then return end
			seenEnt[entity] = true
			local tb = api.engine.getComponent(entity, api.type.ComponentType.TOWN_BUILDING)
			if not tb then return end

			local conId = -1
			pcall(function()
				conId = api.engine.system.streetConnectorSystem.getConstructionEntityForTownBuilding(entity)
			end)
			if not conId or conId == -1 then
				pcall(function()
					conId = api.engine.system.streetConnectorSystem.getConstructionEntityForSimBuilding(entity)
				end)
			end
			local targetId = (conId and conId ~= -1) and conId or entity
			if conId and conId ~= -1 then seenEnt[conId] = true end
			local con = (conId and conId ~= -1) and api.engine.getComponent(conId, api.type.ComponentType.CONSTRUCTION) or nil
			local fn = con and string.lower(con.fileName or "") or ""

			local kind = "commercial"
			if string.find(fn, "res") then kind = "residential"
			elseif string.find(fn, "ind") then kind = "industrial"
			elseif string.find(fn, "com") then kind = "commercial" end

			if pushEntityBuildings(targetId, "", kind, targetId, entity, con, 4, 14, 10, 9, nil, false, tb) then
				nTownBld = nTownBld + 1
			end
		end, api.type.ComponentType.TOWN_BUILDING)
	end)
	if not okTb then trace("TOWN_BUILDING loop error:", tostring(errTb)) end

	-- 2. Industries via SIM_BUILDING (export up to 8 actual halls/silos per industry)
	api.engine.forEachEntityWithComponent(function(entity)
		if seenEnt[entity] then return end
		local conId = -1
		pcall(function()
			conId = api.engine.system.streetConnectorSystem.getConstructionEntityForSimBuilding(entity)
		end)
		if not conId or conId == -1 or seenEnt[conId] then return end
		seenEnt[entity] = true
		seenEnt[conId] = true

		local con = api.engine.getComponent(conId, api.type.ComponentType.CONSTRUCTION)
		if not con then return end
		local fn = string.lower(con.fileName or "")
		if string.find(fn, "extension") then return end

		local nc = api.engine.getComponent(conId, api.type.ComponentType.NAME)
		local label = nc and nc.name or ""

		if string.find(fn, "industry") then
			if pushEntityBuildings(conId, label, "industry", conId, entity, con, 8, 32, 22, 12, nil, true) then
				nInd = nInd + 1
			end
			return
		end

		local kind = "commercial"
		if string.find(fn, "res") then kind = "residential"
		elseif string.find(fn, "ind") then kind = "industrial" end
		if pushEntityBuildings(conId, label, kind, conId, entity, con, 4, 14, 10, 9, nil, false) then
			nTownBld = nTownBld + 1
		end
	end, api.type.ComponentType.SIM_BUILDING)

	-- 3. Station constructions (real oriented station halls & platform lots)
	local nStationBld = 0
	pcall(function()
		api.engine.forEachEntityWithComponent(function(entity)
			local conId = -1
			pcall(function()
				conId = api.engine.system.streetConnectorSystem.getConstructionEntityForStation(entity)
			end)
			if not conId or conId == -1 or seenEnt[conId] then return end
			seenEnt[conId] = true
			local con = api.engine.getComponent(conId, api.type.ComponentType.CONSTRUCTION)
			if not con then return end
			local groupId = entity
			pcall(function()
				local g = api.engine.system.stationGroupSystem.getStationGroup(entity)
				if g and g >= 0 then groupId = g end
			end)
			local stInfo = ctx.stationByGroup and (ctx.stationByGroup[groupId] or ctx.stationByGroup[entity]) or nil
			local label = (stInfo and stInfo.name) or ""
			local carrier = (stInfo and stInfo.carrier) or "RAIL"
			local kind = (stInfo and stInfo.cargo) and "industry" or "station"
			if pushEntityBuildings(conId, label, kind, conId, entity, con, 10, 36, 18, 10, carrier, true) then
				nStationBld = nStationBld + 1
			end
		end, api.type.ComponentType.STATION)
	end)

	-- 4. Depots via CONSTRUCTION
	api.engine.forEachEntityWithComponent(function(entity)
		if seenEnt[entity] then return end
		local con = api.engine.getComponent(entity, api.type.ComponentType.CONSTRUCTION)
		if not con then return end
		local fn = string.lower(con.fileName or "")
		if not string.find(fn, "depot") then return end
		seenEnt[entity] = true
		local nc = api.engine.getComponent(entity, api.type.ComponentType.NAME)
		if pushEntityBuildings(entity, (nc and nc.name) or "Depot", "depot", entity, nil, con, 2, 24, 14, 10, nil, true) then
			nDepot = nDepot + 1
		end
	end, api.type.ComponentType.CONSTRUCTION)

	trace("buildings: total=" .. #buildings .. " town=" .. nTownBld .. " industry=" .. nInd .. " station=" .. nStationBld .. " depot=" .. nDepot .. " parcelFaces=" .. nParcelFaceLots .. " nativeLots=" .. nLotPolys .. " skippedStrokes=" .. nLotSkippedStroke .. " modelParts=" .. nModelFootprints .. " bboxFallback=" .. nBboxFallback)
end

local function stepForest(ctx)
	trace("forest: scanning ASSET_GROUP trees")
	local N = FOREST_GRID_SIZE
	local bx, by = ctx.bx, ctx.by
	local grid = {}
	for i = 1, N * N do grid[i] = 0 end
	local treeModelCache = {}
	local function isTree(modelId)
		local v = treeModelCache[modelId]
		if v ~= nil then return v end
		local ok, name = pcall(function() return api.res.modelRep.getName(modelId) end)
		local low = (ok and name) and string.lower(name) or ""
		local res = (string.find(low, "tree/") ~= nil or string.find(low, "/tree") ~= nil)
		treeModelCache[modelId] = res
		return res
	end
	local invX = N / (2 * bx)
	local invY = N / (2 * by)
	local floor = math.floor
	local treeCount = 0
	local function splat(wx, wy)
		local gx = floor((wx + bx) * invX)
		local gy = floor((wy + by) * invY)
		if gx >= 0 and gx < N and gy >= 0 and gy < N then
			local idx = gy * N + gx + 1
			local v = grid[idx] + 45
			grid[idx] = v > 255 and 255 or v
			treeCount = treeCount + 1
		end
	end

	pcall(function()
		api.engine.forEachEntityWithComponent(function(entity)
			local mil = api.engine.getComponent(entity, api.type.ComponentType.MODEL_INSTANCE_LIST)
			if not mil then return end
			pcall(function()
				if mil.thinInstances then
					for i = 1, #mil.thinInstances do
						local inst = mil.thinInstances[i]
						if inst and inst.pos and inst.modelId and isTree(inst.modelId) then
							splat(inst.pos.x, inst.pos.y)
						end
					end
				end
			end)
			pcall(function()
				if mil.fatInstances then
					for i = 1, #mil.fatInstances do
						local inst = mil.fatInstances[i]
						if inst and inst.transf and inst.modelId and isTree(inst.modelId) then
							local o = inst.transf:cols(3)
							splat(o.x, o.y)
						end
					end
				end
			end)
		end, api.type.ComponentType.ASSET_GROUP)
	end)

	if treeCount > 0 then
		local chunks, buf, bi = {}, {}, 0
		local char = string.char
		for i = 1, N * N do
			bi = bi + 1
			buf[bi] = char(grid[i])
			if bi >= 4096 then chunks[#chunks + 1] = table.concat(buf); buf = {}; bi = 0 end
		end
		if bi > 0 then chunks[#chunks + 1] = table.concat(buf) end
		ctx.forest = { size = N, dataB64 = util.base64(table.concat(chunks)) }
	end
	trace("forest: " .. treeCount .. " trees sampled into " .. N .. "x" .. N .. " grid")
end

local function stepLines(ctx)
	ctx.lines = {}
	if not guiState.includeLines then
		trace("lines: skipped")
		return
	end
	trace("lines: scanning LINE")
	local lines = ctx.lines
	local stationByGroup = ctx.stationByGroup or {}

	local function collectLine(entity)
		local lineComp = api.engine.getComponent(entity, api.type.ComponentType.LINE)
		if not lineComp then return end

		local nc = api.engine.getComponent(entity, api.type.ComponentType.NAME)
		local name = (nc and nc.name and nc.name ~= "") and nc.name or ("Line " .. tostring(entity))

		local r, g, b = 40, 110, 210
		local cc = api.engine.getComponent(entity, api.type.ComponentType.COLOR)
		if cc and cc.color then
			r = math.floor(math.max(0, math.min(1, cc.color.x)) * 255 + 0.5)
			g = math.floor(math.max(0, math.min(1, cc.color.y)) * 255 + 0.5)
			b = math.floor(math.max(0, math.min(1, cc.color.z)) * 255 + 0.5)
		end

		local stops = {}
		local okStops = pcall(function()
			if lineComp.stops then
				for i = 1, #lineComp.stops do
					local st = lineComp.stops[i]
					local sg = st and st.stationGroup
					if sg and sg >= 0 then stops[#stops + 1] = sg end
				end
			end
		end)
		if not okStops or #stops == 0 then
			pcall(function()
				local iface = game.interface.getEntity(entity)
				if iface and iface.stops then
					for i = 1, #iface.stops do stops[#stops + 1] = iface.stops[i] end
				end
			end)
		end
		if #stops < 2 then return end

		-- Determine carrier & passenger/cargo from the stations served
		local carrier = "ROAD"
		local isCargo = false
		for i = 1, #stops do
			local st = stationByGroup[stops[i]]
			if st then
				carrier = st.carrier or carrier
				if st.cargo then isCargo = true end
				break
			end
		end

		local vehicles, freq = nil, nil
		pcall(function()
			local iface = game.interface.getEntity(entity)
			if iface then
				if type(iface.frequency) == "number" and iface.frequency > 0 then
					freq = math.floor(1 / iface.frequency + 0.5)
				end
			end
		end)

		lines[#lines + 1] = {
			id = entity,
			name = name,
			color = { r, g, b },
			carrier = carrier,
			cargo = isCargo,
			stops = stops,
			vehicles = vehicles,
			freq = freq,
		}
	end

	api.engine.forEachEntityWithComponent(collectLine, api.type.ComponentType.LINE)
	trace("lines: " .. #lines)
end

----------------------------------------------------------------------
-- JSON writer (streamed directly to disk to keep memory footprint low)
----------------------------------------------------------------------
local function stepWrite(ctx)
	local stamp = "export"
	pcall(function() stamp = os.date("%Y%m%d_%H%M%S") end)
	local mapName = "Transport Fever 2"
	if ctx.towns and #ctx.towns > 0 then
		mapName = ctx.towns[1].name .. " Region"
	end
	local path = OUTPUT_FOLDER .. "/tpf2_" .. stamp .. ".tpf2map"
	local f, err = io.open(path, "wb")
	if not f then
		error("Could not open output file: " .. tostring(err) .. "\nPath: " .. path)
	end
	ctx.path = path

	local num, jstr = util.num, util.jsonStr
	local isoTime = ""
	pcall(function() isoTime = os.date("!%Y-%m-%dT%H:%M:%SZ") end)

	f:write('{\n')
	f:write('"format":"tpf2map","version":1,"producer":"skyline-map-tpf2 0.3.0",\n')
	f:write('"name":' .. jstr(mapName) .. ',"generated":' .. jstr(isoTime) .. ',\n')
	f:write('"bounds":{"halfX":' .. num(ctx.bx) .. ',"halfY":' .. num(ctx.by) .. '},\n')
	f:write('"waterLevel":' .. num(ctx.waterLevel or 0) .. ',\n')

	-- terrain
	local ter = ctx.terrain
	f:write('"terrain":{"w":' .. ter.w .. ',"h":' .. ter.h .. ',"scale":' .. ter.scale .. ',"heightB64":' .. jstr(ter.heightB64) .. '},\n')
	if ctx.forest then
		f:write('"forest":{"size":' .. ctx.forest.size .. ',"dataB64":' .. jstr(ctx.forest.dataB64) .. '},\n')
	end

	-- streetTypes
	f:write('"streetTypes":{')
	local first = true
	for k, v in pairs(ctx.streetTypes or {}) do
		if not first then f:write(',') end
		first = false
		f:write(jstr(tostring(k)) .. ':{"name":' .. jstr(v.name) .. ',"cat":' .. jstr(v.cat)
			.. ',"width":' .. num(v.width) .. ',"sidewalk":' .. num(v.sidewalk)
			.. ',"speed":' .. num(v.speed) .. ',"oneway":' .. (v.oneway and 'true' or 'false')
			.. ',"lanes":' .. tostring(v.lanes) .. '}')
	end
	f:write('},\n')

	-- trackTypes
	f:write('"trackTypes":{')
	first = true
	for k, v in pairs(ctx.trackTypes or {}) do
		if not first then f:write(',') end
		first = false
		f:write(jstr(tostring(k)) .. ':{"name":' .. jstr(v.name) .. ',"speed":' .. num(v.speed) .. ',"width":' .. num(v.width) .. '}')
	end
	f:write('},\n')

	-- nodes: [id, x, y, z]
	f:write('"nodes":[')
	local nodes, nodeOrder = ctx.nodes or {}, ctx.nodeOrder or {}
	for i = 1, #nodeOrder do
		if i > 1 then f:write(',') end
		local nid = nodeOrder[i]
		local p = nodes[nid]
		f:write('[' .. nid .. ',' .. num(p[1]) .. ',' .. num(p[2]) .. ',' .. num(p[3]) .. ']')
	end
	f:write('],\n')

	-- edges: [id, n0, n1, isTrack, typeId, bt, t0x, t0y, t0z, t1x, t1y, t1z, flags]
	f:write('"edges":[')
	local edges = ctx.edges or {}
	for i = 1, #edges do
		if i > 1 then f:write(',') end
		local e = edges[i]
		f:write('[' .. e[1] .. ',' .. e[2] .. ',' .. e[3] .. ',' .. e[4] .. ',' .. e[5] .. ',' .. e[6]
			.. ',' .. num(e[7]) .. ',' .. num(e[8]) .. ',' .. num(e[9])
			.. ',' .. num(e[10]) .. ',' .. num(e[11]) .. ',' .. num(e[12]) .. ',' .. e[13] .. ']')
	end
	f:write('],\n')

	-- towns
	f:write('"towns":[')
	local towns = ctx.towns or {}
	for i = 1, #towns do
		if i > 1 then f:write(',') end
		local tw = towns[i]
		f:write('{"id":' .. tw.id .. ',"name":' .. jstr(tw.name)
			.. ',"x":' .. num(tw.x) .. ',"y":' .. num(tw.y) .. ',"z":' .. num(tw.z)
			.. (tw.pop and (',"pop":' .. num(tw.pop, 0)) or '') .. '}')
	end
	f:write('],\n')

	-- stations
	f:write('"stations":[')
	local stations = ctx.stations or {}
	for i = 1, #stations do
		if i > 1 then f:write(',') end
		local st = stations[i]
		f:write('{"id":' .. st.id .. ',"groupId":' .. st.groupId .. ',"name":' .. jstr(st.name)
			.. ',"x":' .. num(st.x) .. ',"y":' .. num(st.y) .. ',"z":' .. num(st.z)
			.. ',"carrier":' .. jstr(st.carrier) .. ',"cargo":' .. (st.cargo and 'true' or 'false'))
		if st.nodeIds and #st.nodeIds > 0 then
			f:write(',"nodeIds":[')
			for k = 1, #st.nodeIds do
				if k > 1 then f:write(',') end
				f:write(tostring(st.nodeIds[k]))
			end
			f:write(']')
		end
		f:write('}')
	end
	f:write('],\n')

	-- buildings
	f:write('"buildings":[')
	local buildings = ctx.buildings or {}
	for i = 1, #buildings do
		if i > 1 then f:write(',') end
		local b = buildings[i]
		f:write('{"id":' .. b.id .. ',"name":' .. jstr(b.name) .. ',"kind":' .. jstr(b.kind)
			.. (b.carrier and (',"carrier":' .. jstr(b.carrier)) or '')
			.. (b.lot and ',"lot":true' or '')
			.. ',"x":' .. num(b.x) .. ',"y":' .. num(b.y) .. ',"z":' .. num(b.z)
			.. ',"w":' .. num(b.w) .. ',"d":' .. num(b.d) .. ',"h":' .. num(b.h) .. ',"rot":' .. num(b.rot))
		if b.pts and #b.pts >= 3 then
			f:write(',"pts":[')
			for pi = 1, #b.pts do
				if pi > 1 then f:write(',') end
				f:write('[' .. num(b.pts[pi][1]) .. ',' .. num(b.pts[pi][2]) .. ']')
			end
			f:write(']')
		end
		f:write('}')
	end
	f:write('],\n')

	-- lines
	f:write('"lines":[')
	local lines = ctx.lines or {}
	for i = 1, #lines do
		if i > 1 then f:write(',') end
		local ln = lines[i]
		f:write('{"id":' .. ln.id .. ',"name":' .. jstr(ln.name)
			.. ',"color":[' .. ln.color[1] .. ',' .. ln.color[2] .. ',' .. ln.color[3] .. ']'
			.. ',"carrier":' .. jstr(ln.carrier) .. ',"cargo":' .. (ln.cargo and 'true' or 'false')
			.. ',"stops":[')
		for k = 1, #ln.stops do
			if k > 1 then f:write(',') end
			f:write(tostring(ln.stops[k]))
		end
		f:write(']' .. (ln.freq and (',"freq":' .. tostring(ln.freq)) or '') .. '}')
	end
	f:write(']\n}\n')
	f:close()
	trace("written:", path)
end

----------------------------------------------------------------------
-- Step runner
----------------------------------------------------------------------
local function buildSteps()
	local ctx = {}
	local steps = {
		{ "bounds", function()
			ctx.bx, ctx.by = util.discoverMapBoundary()
			trace("bounds: halfX=" .. ctx.bx .. " halfY=" .. ctx.by)
		end },
		{ "terrain", function() stepTerrain(ctx) end },
		{ "networks", function() stepNetworks(ctx) end },
		{ "towns", function() stepTowns(ctx) end },
		{ "stations", function() stepStations(ctx) end },
		{ "buildings", function() stepBuildings(ctx) end },
		{ "forest", function() stepForest(ctx) end },
		{ "lines", function() stepLines(ctx) end },
		{ "writing .tpf2map", function() stepWrite(ctx) end },
	}
	return steps, ctx
end

local function finishExport(message)
	guiState.exporting = false
	guiState.steps = nil
	guiState.stepIndex = nil
	guiState.ctx = nil
	if guiState.exportButton then guiState.exportButton:setEnabled(true) end
	if guiState.statusText and message then guiState.statusText:setText(message) end
end

local function stepExport()
	if not guiState.steps then return end
	local i = guiState.stepIndex
	local step = guiState.steps[i]
	if not step then
		local p = guiState.ctx and guiState.ctx.path
		finishExport(_("Saved: ") .. tostring(p))
		if guiState.progressText then guiState.progressText:setText(_("Done")) end
		return
	end
	local label = step[1]
	if guiState.progressText then
		guiState.progressText:setText(_("Exporting: ") .. label .. " (" .. i .. "/" .. #guiState.steps .. ")")
	end
	local ok, err = pcall(step[2])
	if not ok then
		trace("ERROR at step", label, err)
		finishExport(_("Export failed: ") .. tostring(err))
		if guiState.progressText then guiState.progressText:setText(_("Failed")) end
		return
	end
	guiState.stepIndex = i + 1
end

----------------------------------------------------------------------
-- Toolbar button & Export dialog
----------------------------------------------------------------------
local function startExport()
	if guiState.exporting then return end
	if not io or not io.open then
		if guiState.statusText then
			guiState.statusText:setText(_("File writing (io.open) is unavailable in this game build."))
		end
		return
	end
	guiState.steps, guiState.ctx = buildSteps()
	guiState.stepIndex = 1
	guiState.exporting = true
	if guiState.exportButton then guiState.exportButton:setEnabled(false) end
	if guiState.progressText then guiState.progressText:setText(_("Starting...")) end
	if guiState.statusText then guiState.statusText:setText(_("Output: ") .. OUTPUT_FOLDER) end
end

local function buildWindow()
	local layout = api.gui.layout.BoxLayout.new("VERTICAL")
	layout:addItem(api.gui.comp.TextView.new(_("Export map data for Skyline Map (.tpf2map):")))

	local cbBld = api.gui.comp.CheckBox.new(_("Include buildings & industries"))
	cbBld:setSelected(guiState.includeBuildings, false)
	cbBld:onToggle(function(b) guiState.includeBuildings = b end)
	layout:addItem(cbBld)

	local cbLines = api.gui.comp.CheckBox.new(_("Include transit lines"))
	cbLines:setSelected(guiState.includeLines, false)
	cbLines:onToggle(function(b) guiState.includeLines = b end)
	layout:addItem(cbLines)

	layout:addItem(api.gui.comp.Component.new("HorizontalLine"))

	local exportButton = api.gui.comp.Button.new(api.gui.comp.TextView.new(_("Export .tpf2map")), true)
	exportButton:onClick(startExport)
	guiState.exportButton = exportButton
	layout:addItem(exportButton)

	guiState.progressText = api.gui.comp.TextView.new(_("Idle"))
	layout:addItem(guiState.progressText)
	guiState.statusText = api.gui.comp.TextView.new(_("Output: ") .. OUTPUT_FOLDER)
	layout:addItem(guiState.statusText)

	local wrap = api.gui.comp.Component.new("")
	wrap:setLayout(layout)

	local window = api.gui.comp.Window.new(_("Skyline Map Exporter"), wrap)
	window:setMinimumSize(api.gui.util.Size.new(440, 240))
	window:addHideOnCloseHandler()
	return window
end

local function createComponents()
	guiState.init = true
	local label = api.gui.comp.TextView.new("MAP")
	local button = api.gui.comp.ToggleButton.new(label)
	button:setTooltip(_("Skyline Map Exporter (.tpf2map)"))
	button:setName("SkylineMapExporterBtn")
	button:setMinimumSize(api.gui.util.Size.new(48, 48))

	local layout = api.gui.util.getById("mainButtonsLayout"):getItem(0)
	layout:insertItem(button, 0)

	local window = buildWindow()
	window:setVisible(false, false)

	button:onToggle(function(b)
		if b then
			local mainView = game.gui.getContentRect("mainView")
			local x = math.floor(mainView[3] / 2)
			local y = math.floor(mainView[4] * (1 / 3))
			window:setPosition(x, y)
			window:setVisible(true, false)
		else
			window:close()
		end
	end)
	window:onClose(function() button:setSelected(false, false) end)
	trace("toolbar button ready, output folder:", OUTPUT_FOLDER)
end

local function onErr(x)
	print("[SkylineMapExporter] error:", x)
	print(debug.traceback())
end

function data()
	return {
		save = function() return {} end,
		load = function(state) end,
		guiInit = function() xpcall(createComponents, onErr) end,
		guiUpdate = function()
			if not guiState.init then xpcall(createComponents, onErr) end
			if guiState.exporting then xpcall(stepExport, onErr) end
		end,
		update = function() end,
		guiHandleEvent = function(id, name, param) end,
		handleEvent = function(src, id, name, param) end,
	}
end
