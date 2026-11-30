-- Tests for the chest-cam weapon position (gamedata/scripts/zbc_weapon_pos.script): the offset math,
-- the per-aspect ltx reads, both live backends (set_hud_offset, and the in-memory ini + HUD rebuild
-- used on the Bodycam exes), restore on bodycam off / MCM off / level exit, the Weapon Cover Tilt
-- hook, and the MCM/localization wiring.
--
-- Regression (v1 bug): on exes without hud_adjust.set_hud_offset the offsets only went into a DLTX
-- file that applied after a restart, so toggling in game changed nothing. Section 6 checks that the
-- held weapon's HUD data is rebuilt with the new pose in the same session.
--
-- Usage (from the repo root): lua tools/tests/zbc_weapon_pos_test.lua

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		print("FAIL: " .. msg)
	end
end

local function near(a, b, eps) return math.abs(a - b) <= (eps or 1e-9) end
local function vnear(a, b, eps)
	return a and b and near(a[1], b[1], eps) and near(a[2], b[2], eps) and near(a[3], b[3], eps)
end

local function read(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local s = f:read("*a")
	f:close()
	return s
end

-- A fake system ini: sections[sec][key] = string; parents via sections[sec].__parent.
-- Writes behave like CInifile: assert when read only, assert on an existing name unless
-- override names is on, and only touch the named section.
local function make_ini(sections, opts)
	opts = opts or {}
	local ini = { readonly = true, override = false, save_on_exit = true, writes = 0 }
	local function lookup(sec, key)
		local s = sections[sec]
		while s do
			if s[key] ~= nil then return s[key] end
			s = s.__parent and sections[s.__parent]
		end
		return nil
	end
	function ini:line_exist(sec, key) return lookup(sec, key) ~= nil end
	function ini:r_string(sec, key) return lookup(sec, key) end
	function ini:r_string_ex(sec, key) return lookup(sec, key) end
	function ini:section_exist(sec) return sections[sec] ~= nil end
	if not opts.no_write then
		if not opts.no_save_at_end then
			function ini:save_at_end(b) self.save_on_exit = b end
		end
		function ini:set_readonly(b) self.readonly = b end
		function ini:set_override_names(b) self.override = b end
		function ini:w_string(sec, key, val, comment)
			assert(comment ~= nil, "luabind needs all four arguments")
			assert(not self.readonly, "w_string on a read-only ini")
			sections[sec] = sections[sec] or {}
			if rawget(sections[sec], key) ~= nil then assert(self.override, "name already exists") end
			sections[sec][key] = val
			self.writes = self.writes + 1
		end
	end
	ini.lookup = lookup
	return ini
end

-- GAMMA-like data: an AK (vanilla base 0), a PM with its own base offset, a grenade, a detector,
-- and a child hud that inherits everything.
local function sample_sections()
	return {
		wpn_ak74 = { class = "WP_AK74", hud = "wpn_ak74_hud" },
		wpn_ak74_hud = {
			aim_hud_offset_pos = "-0.068, 0.0285, -0.02", aim_hud_offset_pos_16x9 = "-0.068, 0.0285, -0.02",
			aim_hud_offset_rot = "-0.0115, 0.0005, -0.006", aim_hud_offset_rot_16x9 = "-0.0115, 0.0005, -0.006",
		},
		wpn_pm = { class = "WP_PM", hud = "wpn_pm_hud" },
		wpn_pm_hud = {
			base_hud_offset_pos = "0.01, 0, 0", base_hud_offset_pos_16x9 = "-0.00276, -0.015875, 0.023615",
			aim_hud_offset_pos = "0.0222, 0.018682, -0.028665", aim_hud_offset_pos_16x9 = "0.0222, 0.018682, -0.028665",
			aim_hud_offset_rot = "-0.002917, 0.011258, -0.11955", aim_hud_offset_rot_16x9 = "-0.002917, 0.011258, -0.11955",
		},
		wpn_pm_child = { class = "WP_PM", hud = "wpn_pm_child_hud" },
		wpn_pm_child_hud = { __parent = "wpn_pm_hud" },
		grenade_f1 = { class = "G_F1", hud = "grenade_f1_hud" },
		grenade_f1_hud = { aim_hud_offset_pos = "0,0,0", aim_hud_offset_rot = "0,0,0" },
		detector_simple = { class = "D_SIMDET", hud = "detector_simple_hud" },
		detector_simple_hud = {},
	}
end

local function load_wp(env_extra)
	local env = setmetatable(env_extra or {}, { __index = _G })
	local chunk = assert(loadfile("gamedata/scripts/zbc_weapon_pos.script"))
	setfenv(chunk, env)
	local ok, err = pcall(chunk)
	check(ok, "zbc_weapon_pos.script loads: " .. tostring(err))
	return env
end

---------------------------------------------------------------------------------------------------
-- 1. Parsing and formatting
---------------------------------------------------------------------------------------------------
do
	local wp = load_wp()
	check(vnear(wp.parse_vec("0.068, -0.028, 0.008"), { 0.068, -0.028, 0.008 }), "parses a 3-vector")
	check(vnear(wp.parse_vec("0,0,0, 0"), { 0, 0, 0 }), "parses only the first three of a 4-vector")
	check(wp.parse_vec("0, 0") == nil and wp.parse_vec("a, b, c") == nil and wp.parse_vec(nil) == nil,
		"rejects short, non-numeric and nil vectors")
	check(wp.fmt_num(0) == "0" and wp.fmt_num(-0.0000001) == "0", "zero and -0 print as 0")
	check(wp.fmt_num(-0.035) == "-0.035" and wp.fmt_num(10) == "10", "trims trailing zeros")
	local v = { -0.0591, 0.006732, 0.123456 }
	check(vnear(wp.parse_vec(wp.fmt_vec(v)), v, 1e-6), "format/parse round trip")
end

---------------------------------------------------------------------------------------------------
-- 2. Offset math
---------------------------------------------------------------------------------------------------
do
	local wp = load_wp()
	local s = { enabled = true, center = 1, lower = 0.04, depth = 0.01 }
	local op, orr = { 0, 0, 0.027 }, { 0, 0, 0 }
	local ap, ar = { -0.068, 0.0285, -0.02 }, { -0.0115, 0.0005, -0.006 }

	local pos, rot = wp.compute_offset(op, orr, ap, ar, s)
	check(near(pos[1], -0.068), "center 1 puts x on the weapon's aim line")
	check(near(pos[2], -0.04), "lowering drops y by the setting, ignoring the aim raise")
	check(near(pos[3], 0.037), "depth shifts z from the original base")
	check(vnear(rot, ar), "center 1 points the barrel like the aim pose")

	s.center, s.lower, s.depth = 0, 0, 0
	pos, rot = wp.compute_offset(op, orr, ap, ar, s)
	check(vnear(pos, op) and vnear(rot, orr), "all zero gives back the exact original")

	s.center = 0.5
	pos, rot = wp.compute_offset(op, orr, ap, ar, s)
	check(near(pos[1], -0.034) and near(rot[3], -0.003), "center 0.5 is halfway")

	local pm_pos = wp.compute_offset({ -0.00276, -0.015875, 0.023615 }, { 0, 0, 0 },
		{ 0.0222, 0.018682, -0.028665 }, { 0, 0, 0 }, { center = 1, lower = 0, depth = 0 })
	check(near(pm_pos[1], 0.0222) and near(pm_pos[2], -0.015875), "pistol x moves toward its aim x, y keeps its base")
	check(vnear(op, { 0, 0, 0.027 }) and vnear(ap, { -0.068, 0.0285, -0.02 }), "inputs untouched")

	check(wp.state_key({ enabled = true, center = 1, lower = 0.05, depth = 0 }, false) == "orig", "bodycam off = orig")
	check(wp.state_key({ enabled = false, center = 1, lower = 0.05, depth = 0 }, true) == "orig", "option off = orig")
	check(wp.state_key({ enabled = true, center = 1, lower = 0.05, depth = 0 }, true)
		~= wp.state_key({ enabled = true, center = 1, lower = 0.06, depth = 0 }, true), "slider change = new state")
end

---------------------------------------------------------------------------------------------------
-- 3. Settings sanitising
---------------------------------------------------------------------------------------------------
do
	local wp = load_wp()
	local s = wp.settings_from(function() return nil end)
	check(s.enabled == true and near(s.center, wp.defaults.weapon_pos_center)
		and near(s.lower, wp.defaults.weapon_pos_lower) and near(s.depth, wp.defaults.weapon_pos_depth),
		"missing values fall back to defaults")
	local vals = { weapon_pos = false, weapon_pos_center = 5, weapon_pos_lower = -1, weapon_pos_depth = "0.5" }
	s = wp.settings_from(function(id) return vals[id] end)
	check(s.enabled == false, "off stays off")
	check(s.center == 1 and s.lower == 0 and near(s.depth, 0.06), "values are clamped to the MCM ranges")
	check(wp.settings_from(function(id) return id == "weapon_pos_lower" and 1 or nil end).lower == 0.05, "lowering is capped at 5 cm so the weapon stays on screen")
	check(wp.defaults.weapon_pos_lower >= 0.02 and wp.defaults.weapon_pos_lower <= 0.04,
		"default lowering is clearly visible but moderate")
end

---------------------------------------------------------------------------------------------------
-- 4. Per-aspect ltx reads, ini lines, classes
---------------------------------------------------------------------------------------------------
do
	local wp = load_wp()
	local ini = make_ini(sample_sections())
	local rd = function(sec, key) return ini.lookup(sec, key) end

	check(vnear(wp.hud_values(rd, "wpn_pm_hud", true), { -0.00276, -0.015875, 0.023615 }), "widescreen reads _16x9 base")
	check(vnear(wp.hud_values(rd, "wpn_pm_hud", false), { 0.01, 0, 0 }), "4:3 reads the plain base")
	check(vnear(wp.hud_values(rd, "wpn_ak74_hud", true), { 0, 0, 0 }), "missing base is zero, like the engine")
	check(vnear(wp.hud_values(rd, "wpn_pm_child_hud", true), { -0.00276, -0.015875, 0.023615 }), "inherited huds read the parent")
	check(wp.hud_values(rd, "detector_simple_hud", true) == nil, "no aim offset, no values")

	local only_plain = make_ini({ h = { base_hud_offset_pos = "1,2,3", aim_hud_offset_pos = "0,0,0", aim_hud_offset_rot = "0,0,0" } })
	check(vnear(wp.hud_values(function(s, k) return only_plain.lookup(s, k) end, "h", true), { 0, 0, 0 }),
		"widescreen ignores the plain base key")

	local marked = make_ini({ h = { zbc_wp_orig_pos_16x9 = "0.5,0.5,0.5", base_hud_offset_pos_16x9 = "9,9,9",
		aim_hud_offset_pos = "0,0,0", aim_hud_offset_rot = "0,0,0" } })
	check(vnear(wp.hud_values(function(s, k) return marked.lookup(s, k) end, "h", true), { 0.5, 0.5, 0.5 }),
		"original marker beats the modified base")

	local s = { enabled = true, center = 1, lower = 0.05, depth = 0 }
	local lines = wp.ini_lines(rd, "wpn_ak74_hud", s, true)
	local got = {}
	for _, l in ipairs(lines) do got[l[1]] = l[2] end
	check(got.zbc_wp_orig_pos_16x9 == "0, 0, 0" and got.zbc_wp_orig_rot == "0, 0, 0", "markers keep the originals")
	check(got.base_hud_offset_pos_16x9 == "-0.068, -0.05, 0" and got.base_hud_offset_pos == "-0.068, -0.05, 0",
		"both aspects get the chest-cam base")
	check(lines[1][1]:find("zbc_wp_orig", 1, true) == 1, "markers are written before the base")
	check(wp.ini_lines(rd, "detector_simple_hud", s, true) == nil, "no lines for a section without aim data")

	check(wp.is_weapon_class("WP_AK74") and wp.is_weapon_class("WP_KNIFE") and wp.is_weapon_class("WP_BINOC"),
		"guns, knives and binoculars are weapons")
	check(not wp.is_weapon_class("G_F1") and not wp.is_weapon_class("D_SIMDET") and not wp.is_weapon_class("II_BOLT")
		and not wp.is_weapon_class("WP_STATMGUN") and not wp.is_weapon_class(nil), "everything else stays vanilla")
end

---------------------------------------------------------------------------------------------------
-- A fake game: actor, held weapon objects with per-object HUD data built from the ini.
---------------------------------------------------------------------------------------------------
local function make_game(opts)
	local sections = sample_sections()
	local ini = make_ini(sections, opts)
	local g = { sections = sections, ini = ini, callbacks = {}, now = 0, bodycam = true, zoomed = false,
		mcm = { weapon_pos = true, weapon_pos_center = 1, weapon_pos_lower = 0.05, weapon_pos_depth = 0 },
		offset_writes = {}, vec_writes = {}, rebuilds = {}, wct_calls = 0, logs = {} }

	-- weapon objects: HUD data = the ini's base offset when the data was (re)built
	local function new_wpn(id, sec)
		local w = { _id = id, _sec = sec, _state = 0 }
		function w:id() return self._id end
		function w:section() return self._sec end
		function w:get_state() return self._state end
		function w:build_hud()
			local hud = ini.lookup(self._sec, "hud")
			self.hud_base = ini.lookup(hud, "base_hud_offset_pos_16x9") or "0,0,0"
		end
		w:build_hud()
		return w
	end
	g.weapons = { ak = new_wpn(1, "wpn_ak74"), pm = new_wpn(2, "wpn_pm"), f1 = new_wpn(3, "grenade_f1") }
	g.held = g.weapons.ak

	local ha = {
		set_vector = function(t, idx, x, y, z) g.vec_writes[#g.vec_writes + 1] = { t, idx, x, y, z } end,
		remove_hud_model = function(sec)
			g.rebuilds[#g.rebuilds + 1] = sec
			if g.held and g.held:section() == sec then g.held:build_hud() end
		end,
	}
	if opts.offset_api then
		ha.set_hud_offset = function(t, idx, x, y, z) g.offset_writes[#g.offset_writes + 1] = { t, idx, x, y, z } end
	end
	g.wct = { reset_wpn_hud = function() g.wct_calls = g.wct_calls + 1; return "wct" end }
	g.env = {
		ini_sys = ini,
		hud_adjust = ha,
		zbc_bodycam = { fx_enabled = function() return g.bodycam end },
		axr_main = setmetatable({}, { __index = function(_, k) if k == "weapon_is_zoomed" then return g.zoomed end end }),
		weapon_cover_tilt = g.wct,
		ui_mcm = { get = function(path) return g.mcm[path:match("/(.+)$")] end },
		utils_xml = { is_widescreen = function() return true end },
		db = { actor = { active_item = function() return g.held end } },
		time_global = function() return g.now end,
		RegisterScriptCallback = function(name, fn) g.callbacks[name] = fn end,
		printf = function(fmt, ...) g.logs[#g.logs + 1] = string.format(fmt, ...) end,
	}
	g.wp = load_wp(g.env)
	g.wp.on_game_start()
	function g.tick(dt)
		g.now = g.now + (dt or 200)
		g.callbacks.actor_on_update()
	end
	return g
end

---------------------------------------------------------------------------------------------------
-- 5. Backend detection
---------------------------------------------------------------------------------------------------
do
	local g = make_game({ offset_api = true })
	g.callbacks.actor_on_first_update()
	check(g.wp.get_backend() == "offset", "set_hud_offset exes use the offset backend")
	g = make_game({})
	g.callbacks.actor_on_first_update()
	check(g.wp.get_backend() == "memory", "Bodycam exes (no set_hud_offset) use the live memory backend")
	g = make_game({ no_write = true })
	g.callbacks.actor_on_first_update()
	check(g.wp.get_backend() == nil, "no ini writes and no offset API: feature off, no errors")
	g.tick()
end

---------------------------------------------------------------------------------------------------
-- 6. Memory backend (Bodycam exes) - REGRESSION: the pose changes in the same session
---------------------------------------------------------------------------------------------------
do
	local g = make_game({})
	local ak = g.weapons.ak
	g.callbacks.actor_on_first_update()
	check(g.ini.save_on_exit == false and g.ini.readonly == true and g.ini.override == true,
		"system ini disables save_at_end and re-seals read-only after writes")
	check(#g.rebuilds == 1 and g.rebuilds[1] == "wpn_ak74", "held weapon's HUD data rebuilt right away")
	check(vnear(g.wp.parse_vec(ak.hud_base), { -0.068, -0.05, 0 }),
		"held AK now uses the chest-cam base (no restart needed)")
	check(g.sections.wpn_ak74_hud.zbc_wp_orig_pos_16x9 == "0, 0, 0", "original kept in the ini as a marker")

	-- steady: no rebuild spam
	g.tick(); g.tick(); g.tick()
	check(#g.rebuilds == 1, "no rebuild while nothing changes")

	-- bodycam off: back to vanilla, live
	g.bodycam = false
	g.tick()
	check(#g.rebuilds == 2 and vnear(g.wp.parse_vec(ak.hud_base), { 0, 0, 0 }), "bodycam off restores the exact original live")
	g.bodycam = true
	g.tick()
	check(#g.rebuilds == 3 and vnear(g.wp.parse_vec(ak.hud_base), { -0.068, -0.05, 0 }), "bodycam on applies it again")

	-- never rebuild mid-animation or while aiming
	g.mcm.weapon_pos_lower = 0.04
	ak._state = 7   -- reloading
	g.callbacks.on_option_change()
	g.tick()
	check(#g.rebuilds == 3, "no rebuild during reload/inspect")
	ak._state = 0
	g.zoomed = true
	g.tick()
	check(#g.rebuilds == 3, "no rebuild while aiming")
	g.zoomed = false
	g.tick()
	check(#g.rebuilds == 4 and vnear(g.wp.parse_vec(ak.hud_base), { -0.068, -0.04, 0 }), "slider change applies once idle")

	-- switching weapons: the PM is rebuilt from its own original base
	g.held = g.weapons.pm
	g.tick()
	check(g.rebuilds[#g.rebuilds] == "wpn_pm", "switched-to weapon is rebuilt")
	check(vnear(g.wp.parse_vec(g.weapons.pm.hud_base), { 0.0222, -0.015875 - 0.04, 0.023615 }, 1e-6),
		"PM keeps its own base inside the offset")
	check(g.sections.wpn_pm_hud.zbc_wp_orig_pos_16x9 == "-0.00276, -0.015875, 0.023615", "PM original kept")

	-- grenades: untouched
	local n = #g.rebuilds
	g.held = g.weapons.f1
	g.tick()
	check(#g.rebuilds == n and g.sections.grenade_f1_hud.base_hud_offset_pos == nil, "throwables are left vanilla")

	-- MCM off: restored live
	g.held = ak
	g.mcm.weapon_pos = false
	g.callbacks.on_option_change()
	check(vnear(g.wp.parse_vec(ak.hud_base), { 0, 0, 0 }), "MCM off restores the original at once")

	-- leaving the level: the ini goes back to the originals for every touched section
	g.mcm.weapon_pos = true
	g.callbacks.on_option_change()
	g.held = g.weapons.pm
	g.tick()
	g.callbacks.actor_on_net_destroy()
	check(g.sections.wpn_ak74_hud.base_hud_offset_pos_16x9 == "0, 0, 0"
		and g.sections.wpn_pm_hud.base_hud_offset_pos_16x9 == "-0.00276, -0.015875, 0.023615",
		"net destroy puts every touched section back to its original")
	check(g.ini.save_on_exit == false and g.ini.readonly == true,
		"net destroy leaves system ini non-saving and read-only so ~CInifile never dumps system.ltx")

	-- regression: if save_at_end is unavailable, refuse to leave system ini writable
	local g_nosave = make_game({ no_save_at_end = true })
	g_nosave.callbacks.actor_on_first_update()
	check(g_nosave.ini.readonly == true and g_nosave.ini.writes == 0,
		"missing save_at_end refuses writes and keeps system ini read-only")

	-- a reload of scripts after that (new Lua state, same ini): markers still give the originals
	local g2_wp = load_wp(g.env)
	local op = g2_wp.hud_values(function(s, k) return g.ini.lookup(s, k) end, "wpn_pm_hud", true)
	check(vnear(op, { -0.00276, -0.015875, 0.023615 }), "originals survive a load (no stacking)")
end

do
	-- an untouched weapon with the bodycam off is not rebuilt for nothing
	local g = make_game({})
	g.bodycam = false
	g.callbacks.actor_on_first_update()
	g.tick()
	check(#g.rebuilds == 0, "bodycam off and never modified: no rebuild")
end

do
	-- get_state missing/throwing must not block the feature (unknown counts as idle)
	local g = make_game({})
	g.weapons.ak.get_state = function() error("no such method") end
	g.callbacks.actor_on_first_update()
	check(#g.rebuilds == 1 and vnear(g.wp.parse_vec(g.weapons.ak.hud_base), { -0.068, -0.05, 0 }),
		"unreadable weapon state still applies the pose")

	-- the log says which backend ran and what each change did
	local all = table.concat(g.logs, "\n")
	check(all:find("[zbc_weapon_pos] backend memory", 1, true), "logs the chosen backend")
	check(all:find("wpn_ak74 [wpn_ak74_hud] -> on|", 1, true) and all:find("hud rebuild done", 1, true),
		"logs each applied change and the rebuild result")

	-- memoized r_string_ex must not hide our own writes: reads go through r_string
	local stale = g.ini.r_string_ex
	g.ini.r_string_ex = function(self, s, k)
		if k:find("zbc_wp_orig", 1, true) or k:find("base_hud_offset", 1, true) then return nil end
		return stale(self, s, k)
	end
	g.bodycam = false
	g.tick()
	check(vnear(g.wp.parse_vec(g.weapons.ak.hud_base), { 0, 0, 0 }), "restore works with a memoized r_string_ex")
end

---------------------------------------------------------------------------------------------------
-- 7. Offset backend: on, off, MCM off, hiding, net destroy, WCT hook
---------------------------------------------------------------------------------------------------
do
	local g = make_game({ offset_api = true })
	local w = g.offset_writes
	local function last_pair()
		local p, r = w[#w - 1], w[#w]
		return p and { p[3], p[4], p[5] }, r and { r[3], r[4], r[5] }, p, r
	end
	g.callbacks.actor_on_first_update()
	local pos, rot, p, r = last_pair()
	check(p and p[1] == 0 and p[2] == 5 and r[1] == 1 and r[2] == 5, "writes slot 5 position then rotation")
	check(vnear(pos, { -0.068, -0.05, 0 }) and vnear(rot, { -0.0115, 0.0005, -0.006 }), "bodycam on: chest-cam pose")
	check(#g.rebuilds == 0 and g.ini.writes == 0, "offset backend never touches the ini or rebuilds")

	local n = #w
	g.now = 200; g.callbacks.actor_on_update()
	check(#w == n, "no rewrite inside the reassert window")
	g.now = 1500; g.callbacks.actor_on_update()
	check(#w == n + 2, "reasserts after a second")

	g.bodycam = false
	g.now = 1700; g.callbacks.actor_on_update()
	pos, rot = last_pair()
	check(vnear(pos, { 0, 0, 0 }) and vnear(rot, { 0, 0, 0 }), "bodycam off restores the exact original")

	g.bodycam = true
	g.held = g.weapons.pm
	g.now = 1900; g.callbacks.actor_on_update()
	check(vnear(last_pair(), { 0.0222, -0.015875 - 0.05, 0.023615 }), "weapon switch applies the new weapon's pose")

	g.held = g.weapons.ak
	g.weapons.ak._state = 2
	n = #w
	g.now = 2100; g.callbacks.actor_on_update()
	check(#w == n, "no write while the HUD item is hiding")
	g.weapons.ak._state = 0
	g.now = 2300; g.callbacks.actor_on_update()
	check(#w == n + 2, "writes once the item is settled")

	check(g.wct._zbc_wp_hooked, "Weapon Cover Tilt reset is wrapped")
	check(g.wct.reset_wpn_hud("wpn_ak74") == "wct" and g.wct_calls == 1, "wrapped reset still runs WCT's own code")
	local v1, v2 = g.vec_writes[#g.vec_writes - 1], g.vec_writes[#g.vec_writes]
	check(v1 and v1[2] == 5 and near(v1[3], -0.068) and v2[1] == 1 and v2[2] == 5, "adjust slot 5 gets the chest-cam pose")

	g.mcm.weapon_pos = false
	g.callbacks.on_option_change()
	pos, rot = last_pair()
	check(vnear(pos, { 0, 0, 0 }) and vnear(rot, { 0, 0, 0 }), "MCM off restores the original at once")
	g.mcm.weapon_pos = true
	g.callbacks.on_option_change()
	g.callbacks.actor_on_net_destroy()
	pos = last_pair()
	check(vnear(pos, { 0, 0, 0 }), "net destroy restores the original")
end

---------------------------------------------------------------------------------------------------
-- 8. Wiring: MCM entries, localization, no save state, no files, no global adjust mode
---------------------------------------------------------------------------------------------------
do
	local mcm = read("gamedata/scripts/zbc_bodycam_mcm.script") or ""
	for _, id in ipairs({ "weapon_pos", "weapon_pos_center", "weapon_pos_lower", "weapon_pos_depth" }) do
		check(mcm:find('id = "' .. id .. '"', 1, true), "MCM has " .. id)
		check(mcm:find('dw("' .. id .. '")', 1, true), "MCM default for " .. id .. " comes from zbc_weapon_pos")
	end
	local eng = read("gamedata/configs/text/eng/ui_st_zbc_bodycam.xml") or ""
	local rus = read("gamedata/configs/text/rus/ui_st_zbc_bodycam.xml") or ""
	for _, id in ipairs({ "ui_mcm_zone_bodycam_weapon_pos", "ui_mcm_zone_bodycam_weapon_pos_desc",
		"ui_mcm_zone_bodycam_weapon_pos_center", "ui_mcm_zone_bodycam_weapon_pos_lower",
		"ui_mcm_zone_bodycam_weapon_pos_depth" }) do
		check(eng:find('id="' .. id .. '"', 1, true), "English string " .. id)
		check(rus:find('id="' .. id .. '"', 1, true), "Russian string " .. id)
	end
	check(not eng:find("restart", 1, true) or not eng:match('weapon_pos_desc">%s*<text>[^<]*restart'),
		"MCM text no longer asks for a restart")
	local src = read("gamedata/scripts/zbc_weapon_pos.script") or ""
	check(not src:find("save_state") and not src:find("load_state"), "nothing goes in the save")
	check(not src:find("io.open", 1, true), "nothing is written to disk")
	check(not src:find("\r"), "script uses LF line endings")
	check(not src:find("hud_adjust.enabled", 1, true), "never turns on global HUD-adjust mode")
	check(read("gamedata/configs/mod_system_zbc_weapon_pos.ltx") == nil, "no DLTX file shipped any more")
end

---------------------------------------------------------------------------------------------------
-- 9. Regressions (#266 #1, #2, #9): INISYS_CACHE / ini_cache invalidation, WCT & 3DSS magnifier_switch
--    on both backends, shared-HUD pool state (hud_state), 16x9-only aim fallback, and WP_KNIFE fallback
---------------------------------------------------------------------------------------------------
do
	-- 9a. #266 #9: _16x9-only aim offsets on 4:3 (wide=false) + WP_KNIFE without aim offsets
	local wp = load_wp()
	local mod_ini = make_ini({
		wpn_mod_hud = {
			base_hud_offset_pos_16x9 = "0.01, -0.02, 0.03",
			aim_hud_offset_pos_16x9  = "-0.05, 0.02, -0.01",
			aim_hud_offset_rot_16x9  = "-0.01, 0.002, -0.004",
		},
		wpn_qm_knife_hud = {
			base_hud_offset_pos_16x9 = "0.02, -0.01, 0.04",
			base_hud_offset_rot_16x9 = "0.005, -0.003, 0.001",
		},
	})
	local rd = function(sec, key) return mod_ini.lookup(sec, key) end
	local op43, _, ap43, ar43 = wp.hud_values(rd, "wpn_mod_hud", false)
	check(op43 ~= nil and vnear(ap43, { -0.05, 0.02, -0.01 }) and vnear(ar43, { -0.01, 0.002, -0.004 }),
		"4:3 hud_values falls back to _16x9 aim offsets when plain aim keys are absent")
	local s = { enabled = true, center = 1, lower = 0.03, depth = 0.01 }
	local mod_lines = wp.ini_lines(rd, "wpn_mod_hud", s, true)
	check(mod_lines ~= nil and #mod_lines >= 4, "ini_lines succeeds for _16x9-only HUD sections")

	check(wp.hud_values(rd, "wpn_qm_knife_hud", true) == nil, "non-knife without aim offsets still returns nil")
	local kop, korr, kap, kar = wp.hud_values(rd, "wpn_qm_knife_hud", true, "WP_KNIFE")
	check(kop ~= nil and vnear(kap, kop) and vnear(kar, korr), "WP_KNIFE without aim offsets falls back ap,ar -> op,orr")
	local kpos, krot = wp.target(rd, "wpn_qm_knife_hud", true, s, true, "WP_KNIFE")
	check(vnear(kpos, { 0.02, -0.01 - 0.03, 0.04 + 0.01 }, 1e-6) and vnear(krot, { 0.005, -0.003, 0.001 }, 1e-6),
		"WP_KNIFE applies lower and depth while preserving hip x and rot")
	local klines = wp.ini_lines(rd, "wpn_qm_knife_hud", s, true, "WP_KNIFE")
	check(klines ~= nil, "ini_lines succeeds for aimless WP_KNIFE")

	-- 9b. #266 #1(a) & #1(b): INISYS_CACHE + ini_cache invalidation, WCT hook on memory backend,
	--     push_adjust_slot5 on memory backend, and 3DSS magnifier_switch effective HUD sync
	local g = make_game({})
	g.sections.wpn_ak74_g33 = { class = "WP_AK74", hud = "wpn_ak74_g33_hud" }
	g.sections.wpn_ak74_g33_hud = {
		aim_hud_offset_pos_16x9 = "-0.072, 0.02, -0.03",
		aim_hud_offset_rot_16x9 = "-0.015, 0.001, -0.008",
	}
	g.sections.wpn_qm_knife = { class = "WP_KNIFE", hud = "wpn_qm_knife_hud" }
	g.sections.wpn_qm_knife_hud = { base_hud_offset_pos_16x9 = "0.02, -0.01, 0.04" }

	local mag_on = false
	g.env.magnifier_switch = {
		get_effective_section = function(wpn)
			if wpn and wpn:section() == "wpn_ak74" and mag_on then return "wpn_ak74_g33" end
			return wpn and wpn:section() or nil
		end,
	}
	g.env.INISYS_CACHE = {
		wpn_ak74_hud = { base_hud_offset_pos_16x9 = "0, 0, 0" },
		untouched_hud = { base_hud_offset_pos_16x9 = "1, 2, 3" },
	}
	g.env.ini_cache = {
		[g.ini] = {
			["wpn_ak74_hud&base_hud_offset_pos_16x9"] = "0, 0, 0",
			["wpn_ak74_hud&base_hud_offset_rot_16x9"] = "0, 0, 0",
			["untouched_hud&base_hud_offset_pos_16x9"] = "1, 2, 3",
		},
	}

	g.callbacks.actor_on_first_update()
	check(g.env.INISYS_CACHE.wpn_ak74_hud == nil, "write_ini clears INISYS_CACHE[hud]")
	check(g.env.ini_cache[g.ini]["wpn_ak74_hud&base_hud_offset_pos_16x9"] == nil
		and g.env.ini_cache[g.ini]["wpn_ak74_hud&base_hud_offset_rot_16x9"] == nil,
		"write_ini clears ini_cache[ini_sys][hud&key] for written keys")
	check(g.env.INISYS_CACHE.untouched_hud ~= nil and g.env.ini_cache[g.ini]["untouched_hud&base_hud_offset_pos_16x9"] == "1, 2, 3",
		"unrelated INISYS_CACHE and ini_cache entries stay intact")
	check(#g.vec_writes >= 2 and g.vec_writes[#g.vec_writes - 1][2] == 5 and near(g.vec_writes[#g.vec_writes - 1][3], -0.068),
		"memory backend pushes slot 5 via hud_adjust.set_vector on apply")

	-- WCT reset_wpn_hud on memory backend re-applies cur_target to slot 5
	g.vec_writes = {}
	check(g.wct.reset_wpn_hud("wpn_ak74") == "wct", "WCT hook runs on memory backend")
	check(#g.vec_writes == 2 and near(g.vec_writes[1][3], -0.068) and near(g.vec_writes[1][4], -0.05),
		"WCT hook on memory backend restores chest-cam slot 5 vector")

	-- Flipping 3DSS magnifier on memory backend writes effective HUD ini + pushes new slot 5 vector
	mag_on = true
	g.vec_writes = {}
	g.tick()
	check(g.sections.wpn_ak74_g33_hud.base_hud_offset_pos_16x9 == "-0.072, -0.05, 0",
		"3DSS effective HUD section written in system ini")
	check(#g.vec_writes >= 2 and near(g.vec_writes[#g.vec_writes - 1][3], -0.072),
		"3DSS flip pushes effective HUD chest-cam vector to slot 5")
	mag_on = false
	g.tick()

	-- Aimless knife equipped on memory backend -> lowered, then restored on actor_on_net_destroy even while holding AK
	local knife = {
		_id = 55, _sec = "wpn_qm_knife", _state = 0,
		id = function(self) return self._id end,
		section = function(self) return self._sec end,
		get_state = function(self) return self._state end,
		build_hud = function() end,
	}
	g.held = knife
	g.tick()
	check(g.sections.wpn_qm_knife_hud.base_hud_offset_pos_16x9 == "0.02, -0.06, 0.04",
		"aimless WP_KNIFE lowered in memory backend")
	g.held = g.weapons.ak
	g.tick()
	g.callbacks.actor_on_net_destroy()
	check(g.sections.wpn_qm_knife_hud.base_hud_offset_pos_16x9 == "0.02, -0.01, 0.04",
		"aimless WP_KNIFE restored to exact original on net_destroy while holding another weapon")

	-- 9c. #266 #2: Shared-HUD weapons (g_player_hud pools by hud section, not object id)
	local gs = make_game({})
	local pooled_hud = {}
	gs.sections.wpn_ak74_alt = { class = "WP_AK74", hud = "wpn_ak74_hud" }
	local ak_a = gs.weapons.ak
	local ak_b = {
		_id = 102, _sec = "wpn_ak74_alt", _state = 0,
		id = function(self) return self._id end,
		section = function(self) return self._sec end,
		get_state = function(self) return self._state end,
		build_hud = function() end,
	}
	gs.env.hud_adjust.remove_hud_model = function(sec)
		gs.rebuilds[#gs.rebuilds + 1] = sec
		local h = gs.ini.lookup(sec, "hud")
		pooled_hud[h] = gs.ini.lookup(h, "base_hud_offset_pos_16x9") or "0,0,0"
	end
	gs.held = ak_a
	gs.bodycam = true
	gs.callbacks.actor_on_first_update()
	check(vnear(gs.wp.parse_vec(pooled_hud.wpn_ak74_hud), { -0.068, -0.05, 0 }),
		"shared HUD: Weapon A builds chest-cam pose in pool")

	-- Switch to Weapon B (same hud) while bodycam is OFF -> pool rebuilt with orig
	gs.bodycam = false
	gs.held = ak_b
	gs.tick()
	check(vnear(gs.wp.parse_vec(pooled_hud.wpn_ak74_hud), { 0, 0, 0 }),
		"shared HUD: Weapon B with bodycam off rebuilds shared pool to orig")

	-- Switch back to Weapon A with bodycam ON -> must rebuild pool (must NOT skip because Weapon A was previously 'on')
	local rb_before = #gs.rebuilds
	gs.bodycam = true
	gs.held = ak_a
	gs.tick()
	check(#gs.rebuilds == rb_before + 1 and vnear(gs.wp.parse_vec(pooled_hud.wpn_ak74_hud), { -0.068, -0.05, 0 }),
		"shared HUD: switching back to Weapon A with bodycam on rebuilds shared pool to chest-cam pose")
end

if failures > 0 then
	print(("zbc_weapon_pos_test: %d failure(s)"):format(failures))
	os.exit(1)
end
print("zbc_weapon_pos_test: all checks passed")
