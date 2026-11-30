-- Regression test: the recording timer must start at 0 on a new game.
-- It used to start a playthrough without a saved value from utils_obj.time_spent_in_zone / time factor,
-- the game time since the A-Life start date. On GAMMA that is not 0 on a new game (the clock starts
-- away from the start date; Real Time Zone puts it on the wall clock at time factor 1), so a new game
-- showed about 16 h. Loaded saves must still continue from their saved seconds.
--
-- Usage (from the repo root): lua tools/tests/zbc_rec_timer_new_game_test.lua

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		print("FAIL: " .. msg)
	end
end

local stub
stub = setmetatable({}, {
	__index = function() return stub end,
	__call = function() return stub end,
	__add = function() return 0 end, __sub = function() return 0 end,
	__mul = function() return 0 end, __div = function() return 0 end,
	__unm = function() return 0 end, __concat = function() return "" end,
	__lt = function() return false end, __le = function() return false end,
})

local SIXTEEN_H = 16 * 3600
local game_ms = 1000
local vars = {}                         -- the actor's saved vars
local zone_calls = 0
local actor = {}
local game = {
	time_global = function() return game_ms end,
	db = { actor = actor },
	load_var = function(_, k) return vars[k] end,
	save_var = function(_, k, v) vars[k] = v end,
	-- a GAMMA + Real Time Zone new game: 16 h of game time since the start date at time factor 1
	utils_obj = { time_spent_in_zone = function() zone_calls = zone_calls + 1; return SIXTEEN_H end },
	level = { get_time_factor = function() return 1 end },
	ui_mcm = false,
}

local function load_module()
	local env = setmetatable({}, { __index = function(_, k)
		if game[k] ~= nil then return game[k] end
		local v = _G[k]
		if v ~= nil then return v end
		return stub
	end })
	local chunk = assert(loadfile("gamedata/scripts/zbc_bodycam.script"))
	setfenv(chunk, env)
	local ok, err = pcall(chunk)
	check(ok, "zbc_bodycam.script loads: " .. tostring(err))
	return env
end

local function step(env, ms) game_ms = game_ms + ms; env.rec_tick() end

local env = load_module()
local start, tick, secs = rawget(env, "rec_start_secs"), rawget(env, "rec_tick"), rawget(env, "rec_seconds")
check(type(start) == "function" and type(tick) == "function" and type(secs) == "function",
	"rec_start_secs, rec_tick and rec_seconds exist")

if type(start) == "function" then
	-- the start value on its own
	check(start(nil) == 0, "no saved value: starts at 0")
	check(select(2, start(nil)) == true, "no saved value: written out at once")
	check(start(1234) == 1234 and select(2, start(1234)) == false, "a saved value is kept")
	check(start("90") == 90, "a saved value read back as a string is kept")
	check(start(-5) == 0, "a broken (negative) saved value starts at 0")
	check(start(0 / 0) == 0, "a NaN saved value starts at 0")
end

if type(tick) == "function" and type(secs) == "function" then

	-- new game: nothing saved, 16 h of game time since the start date
	tick()
	check(secs() == 0, "new game starts at 0 s, not the game time since the start date: " .. secs())
	check(vars.zbc_rec_secs == 0, "the fresh start is saved on the actor right away")
	check(zone_calls == 0, "the timer no longer reads time_spent_in_zone")
	for _ = 1, 5 do step(env, 500) end
	check(math.abs(secs() - 2.5) < 1e-9, "counts real seconds from there: " .. secs())
	check(vars.zbc_rec_secs == 2, "whole seconds are saved")

	-- GAMMA's new game: fake_start, autosave, load that autosave. Saved before or after the first
	-- tick, the reload continues near 0.
	vars = { zbc_rec_secs = 2 }
	env = load_module()
	env.rec_tick()
	check(env.rec_seconds() == 2, "autosave taken after the first tick: continues from 2 s")
	vars = {}
	env = load_module()
	env.rec_tick()
	check(env.rec_seconds() == 0, "autosave taken before the first tick: still starts at 0")

	-- a loaded save continues from its own seconds
	vars = { zbc_rec_secs = 5000 }
	env = load_module()
	env.rec_tick()
	step(env, 900)
	check(env.rec_seconds() == 5000.9, "a loaded save continues: " .. env.rec_seconds())
	check(vars.zbc_rec_secs == 5000, "and keeps its saved whole seconds")

	-- time factor 0 (a death screen stopping time) cannot produce a start value either
	game.level = { get_time_factor = function() return 0 end }
	vars = {}
	env = load_module()
	env.rec_tick()
	check(env.rec_seconds() == 0, "time factor 0: starts at 0")

	-- the overlay text on a new game
	check(env.rec_text(0, false) == "REC 00:00:00", "overlay shows REC 00:00:00 on a new game")
end

if failures > 0 then
	print(failures .. " failure(s)")
	os.exit(1)
end
print("zbc_rec_timer_new_game_test: all passed")
