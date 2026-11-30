-- Tests for the chest-cam weapon position (gamedata/scripts/zbc_weapon_pos.script): the offset math,
-- the per-aspect ltx reads, the generated DLTX (idempotent, never stacks), the live backend's
-- apply/restore cycle, the Weapon Cover Tilt hook, and the MCM/localization wiring.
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

-- A fake system ini: sections[sec][key] = string; parents via sections[sec].__parent
local function make_ini(sections)
	local ini = {}
	local function lookup(sec, key)
		local s = sections[sec]
		while s do
			if s[key] ~= nil then return s[key] end
			s = s.__parent and sections[s.__parent]
		end
		return nil
	end
	function ini:line_exist(sec, key) return lookup(sec, key) ~= nil end
	function ini:r_string_ex(sec, key) return lookup(sec, key) end
	function ini:section_exist(sec) return sections[sec] ~= nil end
	function ini:section_for_each(fn)
		local names = {}
		for k in pairs(sections) do names[#names + 1] = k end
		table.sort(names)
		for _, k in ipairs(names) do if fn(k) then break end end
	end
	ini.lookup = lookup
	return ini
end

-- GAMMA-like data: an AK (vanilla base 0), a PM with its own base offset, a knife, a grenade,
-- a detector, and a child hud that inherits everything.
local function sample_sections()
	return {
		wpn_ak74 = { class = "WP_AK74", hud = "wpn_ak74_hud" },
		wpn_ak74_custom = { class = "WP_AK74", hud = "wpn_ak74_hud" },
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
		wpn_knife = { class = "WP_KNIFE", hud = "wpn_knife_hud" },
		wpn_knife_hud = { aim_hud_offset_pos = "0,0,0", aim_hud_offset_rot = "0,0,0" },
		grenade_f1 = { class = "G_F1", hud = "grenade_f1_hud" },
		grenade_f1_hud = { aim_hud_offset_pos = "0,0,0", aim_hud_offset_rot = "0,0,0" },
		detector_simple = { class = "D_SIMDET", hud = "detector_simple_hud" },
		detector_simple_hud = {},
		wpn_broken = { class = "WP_SVD", hud = "wpn_missing_hud" },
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
	check(wp.parse_vec("0, 0") == nil, "rejects a 2-vector")
	check(wp.parse_vec("a, b, c") == nil, "rejects non-numbers")
	check(wp.parse_vec(nil) == nil, "nil is no vector")
	check(wp.fmt_num(0) == "0" and wp.fmt_num(-0.0000001) == "0", "zero and -0 print as 0")
	check(wp.fmt_num(-0.035) == "-0.035" and wp.fmt_num(10) == "10", "trims trailing zeros")
	check(wp.fmt_vec({ 0.1, -0.2, 0 }) == "0.1, -0.2, 0", "formats a vector")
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

	-- pistols whose aim x is to the right still move toward their own sight line
	local pm_pos = wp.compute_offset({ -0.00276, -0.015875, 0.023615 }, { 0, 0, 0 },
		{ 0.0222, 0.018682, -0.028665 }, { 0, 0, 0 }, { center = 1, lower = 0, depth = 0 })
	check(near(pm_pos[1], 0.0222) and near(pm_pos[2], -0.015875), "pistol x moves toward its aim x, y keeps its base")

	check(vnear(op, { 0, 0, 0.027 }) and vnear(ap, { -0.068, 0.0285, -0.02 }), "inputs untouched")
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
	check(wp.defaults.weapon_pos_lower > 0 and wp.defaults.weapon_pos_lower <= 0.06, "default lowering is moderate")
	check(wp.defaults.weapon_pos_center > 0 and wp.defaults.weapon_pos_center <= 1, "default centering in range")
end

---------------------------------------------------------------------------------------------------
-- 4. Per-aspect ltx reads, classes
---------------------------------------------------------------------------------------------------
do
	local wp = load_wp()
	local ini = make_ini(sample_sections())
	local rd = function(sec, key) return ini.lookup(sec, key) end

	local op = wp.hud_values(rd, "wpn_pm_hud", true)
	check(vnear(op, { -0.00276, -0.015875, 0.023615 }), "widescreen reads base_hud_offset_pos_16x9")
	op = wp.hud_values(rd, "wpn_pm_hud", false)
	check(vnear(op, { 0.01, 0, 0 }), "4:3 reads base_hud_offset_pos")
	op = wp.hud_values(rd, "wpn_ak74_hud", true)
	check(vnear(op, { 0, 0, 0 }), "missing base is zero, like the engine")
	op = wp.hud_values(rd, "wpn_pm_child_hud", true)
	check(vnear(op, { -0.00276, -0.015875, 0.023615 }), "inherited hud sections read the parent")
	check(wp.hud_values(rd, "detector_simple_hud", true) == nil, "no aim offset, no values")

	local only_plain = make_ini({ h = { base_hud_offset_pos = "1,2,3", aim_hud_offset_pos = "0,0,0", aim_hud_offset_rot = "0,0,0" } })
	local prd = function(s, k) return only_plain.lookup(s, k) end
	op = wp.hud_values(prd, "h", true)
	check(vnear(op, { 0, 0, 0 }), "widescreen ignores the plain base key")
	local _, _, ap = wp.hud_values(prd, "h", true)
	check(vnear(ap, { 0, 0, 0 }), "aim falls back to the plain key")

	local marked = make_ini({ h = { zbc_wp_orig_pos_16x9 = "0.5,0.5,0.5", base_hud_offset_pos_16x9 = "9,9,9",
		aim_hud_offset_pos = "0,0,0", aim_hud_offset_rot = "0,0,0" } })
	op = wp.hud_values(function(s, k) return marked.lookup(s, k) end, "h", true)
	check(vnear(op, { 0.5, 0.5, 0.5 }), "original marker beats the modified base")

	check(wp.is_weapon_class("WP_AK74") and wp.is_weapon_class("WP_KNIFE") and wp.is_weapon_class("WP_BINOC"),
		"guns, knives and binoculars are weapons")
	check(not wp.is_weapon_class("G_F1") and not wp.is_weapon_class("D_SIMDET") and not wp.is_weapon_class("II_BOLT"),
		"grenades, detectors and bolts stay vanilla")
	check(not wp.is_weapon_class("WP_STATMGUN") and not wp.is_weapon_class(nil), "mounted guns and nil excluded")
end

---------------------------------------------------------------------------------------------------
-- 5. Generated DLTX: content, applied twice never stacks, off is empty
---------------------------------------------------------------------------------------------------
local function apply_dltx(sections, text)
	-- a minimal DLTX: ![sec] blocks add/override lines in that section
	local cur
	for line in text:gmatch("[^\r\n]+") do
		local sec = line:match("^!%[([^%]]+)%]")
		if sec then
			cur = sections[sec]
		elseif cur and not line:match("^;") then
			local k, v = line:match("^([%w_]+)%s*=%s*(.-)%s*$")
			if k then cur[k] = v end
		end
	end
end

do
	local sections = sample_sections()
	local ini = make_ini(sections)
	local wp = load_wp({ ini_sys = ini })
	local rd = function(sec, key) return ini.lookup(sec, key) end
	local s = { enabled = true, center = 0.85, lower = 0.035, depth = 0 }

	local huds = wp.collect_huds()
	local names = table.concat(huds, ",")
	check(names == "wpn_ak74_hud,wpn_knife_hud,wpn_pm_child_hud,wpn_pm_hud",
		"collects each weapon hud once, sorted, skipping grenades, detectors and missing huds (" .. names .. ")")

	local text1 = wp.build_dltx(huds, rd, s)
	check(text1:sub(1, #wp.HEADER) == wp.HEADER, "file starts with the header")
	check(text1:find("![wpn_ak74_hud]", 1, true) ~= nil, "has an override block per hud")
	check(not text1:find("grenade") and not text1:find("detector"), "no throwable or detector blocks")
	check(text1:find("\r\n", 1, true) and not text1:find("[^\r]\n"), "CRLF line endings")
	check(text1:find("base_hud_offset_pos_16x9 = ", 1, true) and text1:find("base_hud_offset_rot = ", 1, true),
		"writes both aspects and both pos/rot")

	apply_dltx(sections, text1)
	local pos = wp.parse_vec(sections.wpn_ak74_hud.base_hud_offset_pos_16x9)
	check(vnear(pos, { -0.068 * 0.85, -0.035, 0 }, 1e-6), "AK base becomes the chest-cam pose")

	-- after a restart the file is loaded; regenerating must give the identical file
	local text2 = wp.build_dltx(wp.collect_huds(), rd, s)
	check(text2 == text1, "regenerating with the file applied gives the same file (no stacking)")
	apply_dltx(sections, text2)
	pos = wp.parse_vec(sections.wpn_ak74_hud.base_hud_offset_pos_16x9)
	check(vnear(pos, { -0.068 * 0.85, -0.035, 0 }, 1e-6), "applying twice still gives one offset")

	pos = wp.parse_vec(sections.wpn_pm_hud.base_hud_offset_pos_16x9)
	check(vnear(pos, { -0.00276 + (0.0222 + 0.00276) * 0.85, -0.015875 - 0.035, 0.023615 }, 1e-6),
		"offset builds on a mod's own base offset")
	check(sections.wpn_pm_hud.zbc_wp_orig_pos_16x9 == "-0.00276, -0.015875, 0.023615", "original kept as a marker")

	local off = wp.build_dltx(huds, rd, { enabled = false, center = 1, lower = 0.1, depth = 0 })
	check(off == wp.HEADER, "disabled writes an empty file")
end

---------------------------------------------------------------------------------------------------
-- 6. sync_config_file writes only on change, through the game config path
---------------------------------------------------------------------------------------------------
do
	local tmp = os.tmpname()
	os.remove(tmp)
	local ini = make_ini(sample_sections())
	local alias_seen
	local env = {
		ini_sys = ini,
		getFS = function() return { update_path = function(_, alias, name) alias_seen = alias .. "|" .. name; return tmp end } end,
		printf = function() end,
	}
	local wp = load_wp(env)
	check(wp.sync_config_file() == true, "first run writes the file (defaults on)")
	check(alias_seen == "$game_config$|mod_system_zbc_weapon_pos.ltx", "writes configs\\mod_system_zbc_weapon_pos.ltx")
	local first = read(tmp)
	check(first and first:find("![wpn_ak74_hud]", 1, true), "file has the weapon blocks")
	check(wp.sync_config_file() == false, "unchanged content is not rewritten")
	-- the same file checked out with LF is still "unchanged"
	local lf = (first or ""):gsub("\r", "")
	local f = io.open(tmp, "wb"); f:write(lf); f:close()
	check(wp.sync_config_file() == false, "LF copy of the same content is not rewritten")
	check(wp.same_text("a\r\nb\r\n", "a\nb\n") and not wp.same_text("a", nil), "CR-insensitive compare")
	os.remove(tmp)
end

---------------------------------------------------------------------------------------------------
-- 6b. The mod ships a header-only copy so MO2 writes into the mod folder, not overwrite
---------------------------------------------------------------------------------------------------
do
	local wp = load_wp()
	local shipped = read("gamedata/configs/mod_system_" .. "zbc_weapon_pos.ltx")
	check(shipped ~= nil, "mod ships configs\\mod_system_zbc_weapon_pos.ltx")
	check(wp.same_text(shipped, wp.HEADER), "shipped file is the empty (header-only) DLTX")
	check(shipped and not shipped:find("%["), "shipped file overrides nothing")

	-- a fresh install with the option off: the shipped header is left alone, no restart tip
	local tmp = os.tmpname()
	local fh = io.open(tmp, "wb"); fh:write(shipped or ""); fh:close()
	local cbs, tips = {}, {}
	local env = {
		ini_sys = make_ini(sample_sections()),
		ui_mcm = { get = function(path) if path == "zone_bodycam/weapon_pos" then return false end end },
		getFS = function() return { update_path = function() return tmp end } end,
		db = { actor = { active_item = function() return nil end } },
		news_manager = { send_tip = function(_, id) tips[#tips + 1] = id end },
		RegisterScriptCallback = function(name, fn) cbs[name] = fn end,
		printf = function() end,
	}
	local wp2 = load_wp(env)
	wp2.on_game_start()
	cbs.actor_on_first_update()
	check(read(tmp) == shipped and #tips == 0, "option off + shipped header: nothing rewritten, no restart tip")
	os.remove(tmp)
end

---------------------------------------------------------------------------------------------------
-- 7. Live backend: on, off, MCM off, hiding, net destroy, WCT hook
---------------------------------------------------------------------------------------------------
do
	local ini = make_ini(sample_sections())
	local writes, vec_writes = {}, {}
	local callbacks = {}
	local now = 0
	local bodycam = true
	local mcm = { weapon_pos = true, weapon_pos_center = 1, weapon_pos_lower = 0.04, weapon_pos_depth = 0 }
	local held = { sec = "wpn_ak74", state = 0 }
	local wpn = {
		section = function() return held.sec end,
		get_state = function() return held.state end,
	}
	local wct_reset_calls = 0
	local wct = { reset_wpn_hud = function() wct_reset_calls = wct_reset_calls + 1; return "wct" end }
	local tmp = os.tmpname()
	os.remove(tmp)
	local env = {
		ini_sys = ini,
		hud_adjust = {
			set_hud_offset = function(t, idx, x, y, z) writes[#writes + 1] = { t, idx, x, y, z } end,
			set_vector = function(t, idx, x, y, z) vec_writes[#vec_writes + 1] = { t, idx, x, y, z } end,
		},
		zbc_bodycam = { fx_enabled = function() return bodycam end },
		weapon_cover_tilt = wct,
		ui_mcm = { get = function(path) return mcm[path:match("/(.+)$")] end },
		utils_xml = { is_widescreen = function() return true end },
		db = { actor = { active_item = function() return held.sec and wpn or nil end } },
		time_global = function() return now end,
		RegisterScriptCallback = function(name, fn) callbacks[name] = fn end,
		getFS = function() return { update_path = function() return tmp end } end,
		printf = function() end,
	}
	local wp = load_wp(env)
	wp.on_game_start()
	check(callbacks.actor_on_first_update and callbacks.actor_on_update and callbacks.actor_on_net_destroy
		and callbacks.on_option_change, "registers first update, update, net destroy and option change")
	check(wp.has_live(), "detects set_hud_offset")

	-- an MCM apply from the main menu (before any level) must not write a DLTX on live exes
	local db_actor_saved = env.db.actor
	env.db.actor = nil
	callbacks.on_option_change()
	check(read(tmp) == nil, "main-menu MCM apply on live exes writes no config file")
	env.db.actor = db_actor_saved

	local function last_pair()
		local p, r = writes[#writes - 1], writes[#writes]
		return p and { p[3], p[4], p[5] }, r and { r[3], r[4], r[5] }, p, r
	end

	callbacks.actor_on_first_update()
	local pos, rot, p, r = last_pair()
	check(p and p[1] == 0 and p[2] == 5 and r[1] == 1 and r[2] == 5, "writes slot 5 position then rotation")
	check(vnear(pos, { -0.068, -0.04, 0 }) and vnear(rot, { -0.0115, 0.0005, -0.006 }), "bodycam on: chest-cam pose")
	check(read(tmp) == nil, "live exes do not create a config file")

	local n = #writes
	now = 200; callbacks.actor_on_update()
	check(#writes == n, "no rewrite inside the reassert window")
	now = 1500; callbacks.actor_on_update()
	check(#writes == n + 2, "reasserts after a second (survives hud reloads)")

	bodycam = false
	now = 1700; callbacks.actor_on_update()
	pos, rot = last_pair()
	check(vnear(pos, { 0, 0, 0 }) and vnear(rot, { 0, 0, 0 }), "bodycam off restores the exact original")

	bodycam = true
	held.sec = "wpn_pm"
	now = 1900; callbacks.actor_on_update()
	pos = last_pair()
	check(vnear(pos, { 0.0222, -0.015875 - 0.04, 0.023615 }), "weapon switch applies the new weapon's pose")

	held.sec, held.state = "wpn_ak74", 2
	n = #writes
	now = 2100; callbacks.actor_on_update()
	check(#writes == n, "no write while the HUD item is hiding")
	held.state = 0
	now = 2300; callbacks.actor_on_update()
	check(#writes == n + 2, "writes once the item is settled")

	held.sec = "grenade_f1"
	n = #writes
	now = 2500; callbacks.actor_on_update()
	check(#writes == n, "throwables are left vanilla")
	held.sec = nil
	now = 2700; callbacks.actor_on_update()
	check(#writes == n, "empty hands write nothing")

	held.sec = "wpn_ak74"
	now = 2900; callbacks.actor_on_update()
	check(wct._zbc_wp_hooked, "Weapon Cover Tilt reset is wrapped")
	local ret = wct.reset_wpn_hud("wpn_ak74")
	check(ret == "wct" and wct_reset_calls == 1, "wrapped reset still runs WCT's own code")
	local v1, v2 = vec_writes[#vec_writes - 1], vec_writes[#vec_writes]
	check(v1 and v1[1] == 0 and v1[2] == 5 and near(v1[3], -0.068) and v2[1] == 1 and v2[2] == 5,
		"adjust slot 5 gets the chest-cam pose")
	local nv = #vec_writes
	wct.reset_wpn_hud("wpn_pm")
	check(#vec_writes == nv, "WCT reset of another weapon is left alone")

	mcm.weapon_pos = false
	callbacks.on_option_change()
	pos, rot = last_pair()
	check(vnear(pos, { 0, 0, 0 }) and vnear(rot, { 0, 0, 0 }), "MCM off restores the original at once")
	mcm.weapon_pos = true
	callbacks.on_option_change()
	pos = last_pair()
	check(vnear(pos, { -0.068, -0.04, 0 }), "MCM on applies again at once")

	callbacks.actor_on_net_destroy()
	pos, rot = last_pair()
	check(vnear(pos, { 0, 0, 0 }) and vnear(rot, { 0, 0, 0 }), "net destroy restores the original")
	os.remove(tmp)
end

---------------------------------------------------------------------------------------------------
-- 8. Config backend: generates on first update, restart tip, MCM change regenerates
---------------------------------------------------------------------------------------------------
do
	local sections = sample_sections()
	local ini = make_ini(sections)
	local callbacks, tips = {}, {}
	local mcm = { weapon_pos = true }
	local tmp = os.tmpname()
	os.remove(tmp)
	local env = {
		ini_sys = ini,
		hud_adjust = { set_vector = function() end },  -- Bodycam exes: no set_hud_offset
		zbc_bodycam = { fx_enabled = function() return true end },
		ui_mcm = { get = function(path) return mcm[path:match("/(.+)$")] end },
		db = { actor = { active_item = function() return nil end } },
		news_manager = { send_tip = function(_, id) tips[#tips + 1] = id end },
		time_global = function() return 0 end,
		RegisterScriptCallback = function(name, fn) callbacks[name] = fn end,
		getFS = function() return { update_path = function() return tmp end } end,
		printf = function() end,
	}
	local wp = load_wp(env)
	wp.on_game_start()
	check(not wp.has_live(), "Bodycam exes use the config backend")
	callbacks.actor_on_first_update()
	local text = read(tmp)
	check(text and text:find("![wpn_ak74_hud]", 1, true), "first run writes the DLTX")
	check(tips[1] == "st_zbc_weapon_pos_restart", "asks for a restart")

	-- the restart: file applied, nothing changes, no new tip
	apply_dltx(sections, text or "")
	local wp2 = load_wp(env)
	wp2.on_game_start()
	callbacks.actor_on_first_update()
	check(read(tmp) == text and #tips == 1, "after the restart the file is stable and no tip repeats")

	mcm.weapon_pos = false
	callbacks.on_option_change()
	check(read(tmp) == wp2.HEADER and #tips == 2, "MCM off empties the file and asks for a restart")
	os.remove(tmp)
end

---------------------------------------------------------------------------------------------------
-- 9. Wiring: MCM entries, localization, no save state, no global adjust mode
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
		"ui_mcm_zone_bodycam_weapon_pos_depth", "st_zbc_weapon_pos_restart" }) do
		check(eng:find('id="' .. id .. '"', 1, true), "English string " .. id)
		check(rus:find('id="' .. id .. '"', 1, true), "Russian string " .. id)
	end
	local src = read("gamedata/scripts/zbc_weapon_pos.script") or ""
	check(not src:find("save_state") and not src:find("load_state"), "nothing goes in the save")
	check(not src:find("\r"), "script uses LF line endings")
	check(not src:find("hud_adjust.enabled", 1, true), "never turns on global HUD-adjust mode")
end

if failures > 0 then
	print(("zbc_weapon_pos_test: %d failure(s)"):format(failures))
	os.exit(1)
end
print("zbc_weapon_pos_test: all checks passed")
