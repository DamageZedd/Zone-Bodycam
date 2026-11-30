-- Tests the effect-quality pass (lens rim and smear, sensor noise, block-local compression):
--   - the camera tier's recorded lines reach the shader (bus_zbc_ir.z) with the swing envelope (.w);
--   - the shader sizes grain, sharpening and blocks in the camera's own pixels;
--   - the sensor noise model (mirrored here from zbc_grain) grows with the exposure gain, sits in the dark
--     mid-tones and is crushed in near-black;
--   - structure: aspect-correct radial CA, per-channel housing rim, no frame-wide posterize.
--
-- Usage (from the repo root): lua tools/tests/zbc_fx_quality_test.lua

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		print("FAIL: " .. msg)
	end
end

local function load(path)
	local env = setmetatable({}, { __index = _G })
	local chunk = assert(loadfile(path))
	setfenv(chunk, env)
	local ok, err = pcall(chunk)
	check(ok, path .. " loads: " .. tostring(err))
	return env
end
local function read(path)
	local f = assert(io.open(path, "rb"))
	local s = f:read("*a")
	f:close()
	return (s:gsub("\r\n", "\n"))
end

local T = load("gamedata/scripts/zbc_tiers.script")
local lens = read("gamedata/shaders/r3/zbc_lens.h")
local bc = read("gamedata/scripts/zbc_bodycam.script")

---------------------------------------------------------------------------------------------------
-- Tier resolution -> shader
---------------------------------------------------------------------------------------------------
local lines = {}
for t = 1, 5 do lines[t] = T.apply({}, t, {}).sensor_lines end
check(lines[1] == 480 and lines[2] == 1080 and lines[3] == 1080 and lines[4] == 1440 and lines[5] == 2160,
	"tiers record 480 / 1080 / 1080 / 1440 / 2160 lines")
check(T.apply({}, nil, {}).sensor_lines == 0, "no tier: 0 (shader default)")
check(bc:find('send%("ir",%s+F%.ir, F%.exposure or 1, tonumber%(cfg%.sensor_lines%) or 0, clamp01%(fx_comp%)%)') ~= nil,
	"zbc_bodycam sends the camera's lines and the swing envelope on the ir lane")
check(lens:find("bus_zbc_ir%.z > 1%.0%) %? bus_zbc_ir%.z : 1440%.0") ~= nil, "shader: no lines sent = Body 4's 1440")

-- mirror of zbc_tier_px and the grain cell (zbc_grain): screen px per recorded px on a 1080p screen
local function tier_px(l) return 1080 / ((l and l > 1) and l or 1440) end
local function cell(l) return math.max(tier_px(l) * 1.1, 1.0) end
check(math.abs(tier_px(480) - 2.25) < 1e-9, "Body 1 on 1080p: 2.25 screen px per camera px")
check(cell(480) > cell(1080) and cell(1080) >= cell(1440) and cell(1440) == cell(2160),
	"grain clumps: Body 1 coarsest, Body 4/5 at the pixel")
check(lens:find("float  mb    = 16%.0 %* zbc_tier_px%(%)") ~= nil, "macroblocks are 16 recorded pixels")
check(lens:find("float  shp = max%(zbc_tier_px%(%), 0%.75 %* res%)") ~= nil, "sharpening radius = one recorded pixel (linear at 4K)")

---------------------------------------------------------------------------------------------------
-- Sensor noise model (mirror of zbc_grain's sigma)
---------------------------------------------------------------------------------------------------
local function smooth(a, b, x) local t = math.min(math.max((x - a) / (b - a), 0), 1) return t * t * (3 - 2 * t) end
local function sigma(y, gain)
	local lin = math.max(y, 0.001) ^ 2.2
	local dydl = (1 / 2.2) * math.max(lin, 0.002) ^ -0.5454
	local s = math.sqrt(math.max(gain, 0.2)) * (0.0012 + 0.010 * math.sqrt(lin)) * dydl
	return math.min(s, 0.09) * smooth(0.006, 0.06, y)
end
check(sigma(0.25, 1.75) > sigma(0.25, 1.0) and sigma(0.25, 1.0) > sigma(0.25, 0.72),
	"noise grows with the auto-exposure gain")
check(sigma(0.2, 1) > sigma(0.8, 1), "more noise in the dark mid-tones than in highlights")
check(sigma(0.003, 1) == 0, "the codec crushes the noise in near-black")
check(sigma(0.95, 1) > 0, "highlights keep a little noise")
check(lens:find("float  gain  = %(bus_zbc_ir%.y > 0%.01%) %? bus_zbc_ir%.y : 1%.0") ~= nil, "zbc_grain reads the exposure gain")
check(lens:find("0%.0012 %+ 0%.010 %* sqrt%(lin%)") ~= nil, "zbc_grain uses the mirrored shot + read noise")

---------------------------------------------------------------------------------------------------
-- Structure
---------------------------------------------------------------------------------------------------
check(lens:find("float2 rv  = %(src %- 0%.5%) %* asp") ~= nil, "CA and smear axes are aspect-correct")
check(lens:find("float2 o   = n %* %(0%.036 %* ca %* rn %* sqrt%(rn%) %* r%) / asp") ~= nil, "CA grows with the radius (clean centre)")
check(lens:find("float3 zbc_render3%(float2 uv%)") ~= nil and lens:find("float3%(1%.0 %+ dr, 1%.0, 1%.0 %- dr%)") ~= nil,
	"the housing rim is cut per colour channel")
check(lens:find("float zbc_render%(float2 uv%) { return zbc_render3%(uv%)%.g; }") ~= nil, "the HUD layer keeps one coverage")
check(lens:find("floor%(y0 %* steps") == nil, "no frame-wide posterize")
for _, path in ipairs({ "gamedata/shaders/r3/postprocess.ps", "gamedata/shaders/r3/postprocess_cm.ps" }) do
	local s = read(path)
	check(s:find("zbc_render3%(I%.Tex0%)") ~= nil, path .. ": the picture is masked per channel")
	check(s:find("zbc_grain%(image, I%.Tex0, osd_mask, scene_vis, ddx_img, ddy_img%)") ~= nil, path .. ": grain gets the derivatives")
	check(s:find("zbc_sensor_pass%([%w_]+, I%.Tex0, ddx_img, ddy_img, scene_vis") ~= nil, path .. ": codec gets the scene scale")
end

if failures > 0 then
	print("zbc_fx_quality_test: " .. failures .. " failure(s)")
	os.exit(1)
end
print("zbc_fx_quality_test: all checks passed")
