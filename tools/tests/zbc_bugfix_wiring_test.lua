-- Static regression checks for the v1.6.0 bug-fix pass wiring in gamedata/scripts/zbc_bodycam.script
-- (and the strings it uses). Each check names the bug it guards.
--
-- Usage (from the repo root): lua tools/tests/zbc_bugfix_wiring_test.lua

local failures = 0
local function check(cond, msg)
	if not cond then failures = failures + 1; print("FAIL: " .. msg) end
end
local function read(path)
	local f = assert(io.open(path, "rb"))
	local s = f:read("*a")
	f:close()
	return (s:gsub("\r\n", "\n"))
end
local function has(s, needle) return s:find(needle, 1, true) ~= nil end

local B = read("gamedata/scripts/zbc_bodycam.script")

check(has(B, "function actor_on_weapon_fired(obj)\n\tif not cfg.enabled or dead then return end"),
	"no shot triggers (Signal, audio, optics) after death")
check(has(B, "function actor_on_before_hit(shit, bone_id, flags)") and has(B, "if not cfg.enabled or dead then return end\n\tlocal cancelled = flags and flags.ret_value == false"),
	"cancelled hits and post-mortem hits do nothing")
check(has(B, "local function glass_hit(shit)") and has(B, "if glass_hit(shit) then"),
	"only physical hit types can crack the lens")
check(has(B, 'if lens_on and tokens then\n\t\tlocal oufn = mod_fn(zbc_optics, "update")'),
	"optics and anomaly lanes are only driven while the lens is on")
check(has(B, 'elseif tokens then\n\t\tlocal zfn = mod_fn(zbc_optics, "zero")'),
	"lens off zeroes optics/anomalies once instead of fighting lens_off()")
check(has(B, 'GetEvent("current_safe_cover")') and has(B, "elseif rain_f > 0.05 and level and level.rain_hemi then"),
	"rain_hemi only decides 'indoors' while it rains")
check(has(B, "dpfn(db.actor, cfg)") and has(B, "cfg.anomaly_artifacts ~= false"),
	"anomaly scan is skipped when the option is off and gets cfg")
check(has(B, 'local bfn = type(zbc_signal) == "table" and rawget(zbc_signal, "is_buffering")'),
	"the REC clock waits while the camera is buffering (standby)")
check(has(B, 'if torch_on and fx_dark > 0.4 then') and has(B, '"on_bright_flash"'),
	"a headlamp switched on in the dark flashes the sensor")
check(has(B, '"on_combat_sprint"') and has(B, "if sprint_now and not prev_sprint then"),
	"combat sprint triggers Axon Signal on the rising edge")
check(has(B, 'local ssfn = mod_fn(zbc_signal, "sync_silent")'),
	"first standby/mute sync after a load does not beep")
check(has(B, "on_sell = function(ev)") and has(B, "news_manager.relocate_money"),
	"selling intel pays out with feedback")
check(has(B, 'mod_fn(zbc_eventlog, "respond_alert")'),
	"Respond alerts honour the event log switch")
check(has(B, 'local r_active = mod_fn(zbc_respond, "is_alert_active")\n\tif r_active and r_active() then return nil end'),
	"the shader never draws ALERT on top of the HUD alert banner")
check(has(B, '"st_zbc_lens_repaired"') and has(B, '"st_zbc_lens_no_kit"') and has(B, '"st_zbc_lens_not_cracked"'),
	"the repair key tells the player what happened")

-- every st_zbc_* id the scripts use (except the dynamic st_zbc_mutant_ prefix) exists in both languages
local function ids(path)
	local set = {}
	for id in read(path):gmatch('<string id="([^"]+)"') do set[id] = true end
	return set
end
local eng = ids("gamedata/configs/text/eng/ui_st_zbc_bodycam.xml")
local rus = ids("gamedata/configs/text/rus/ui_st_zbc_bodycam.xml")
for _, id in ipairs({ "st_zbc_lens_repaired", "st_zbc_lens_no_kit", "st_zbc_lens_not_cracked", "st_zbc_ev_intel",
	"st_zbc_review_upload_hub", "st_zbc_review_upload_all", "st_zbc_brief_title" }) do
	check(eng[id], "eng has " .. id)
	check(rus[id], "rus has " .. id)
end

local M = read("gamedata/scripts/zbc_bodycam_mcm.script")
check(has(M, 'step = 0.01,  def = d("aberration")'), "aberration default sits on the MCM step grid")

if failures > 0 then
	print(failures .. " check(s) failed")
	os.exit(1)
end
print("zbc_bugfix_wiring_test: all checks passed")
