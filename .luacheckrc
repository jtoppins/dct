codes = true
std   = "lua51"
jobs  = 3
self  = false
max_line_length = 80
max_cyclomatic_complexity = 10
exclude_files = {
	"tests/extern/Scripts/dcsext/*",
	"tests/extern/Scripts/loadplugins.lua",
	"tests/extern/Scripts/terrain.lua",
}

read_globals = {
	-- common lua globals
	"lfs",

	-- DCT specific globals
	"dct",

	-- DCS specific globals
	"net",
	"atmosphere",
	"country",
	"env",
	"Unit",
	"Object",
	"StaticObject",
	"Group",
	"coalition",
	"world",
	"timer",
	"trigger",
	"missionCommands",
	"coord",
	"land",
	"SceneryObject",
	"AI",
	"Controller",
	"radio",
	"Weapon",
	"Airbase",
	"VoiceChat",
	"Disposition",
	"Spot",
	"Warehouse",

	-- DCSExt specific
	"dcsext",
}

files["tests/*"] = {
	ignore = {"143", },
	globals = {
		-- busted globals
		"describe",
		"test",
		"pending",
		"before_each",
		"after_each",
		"setup",
		"teardown",
		"it",
		"stub",
		"spy",
		"assert",
		"match",
		"insulate",
		"mock",

		-- test environment controls
		"dcsem",

		-- Override DCS
		"Unit",
		"Airbase",
		"atmosphere",
		"coalition",
		"io",
		"StaticObject",
		"Group",
		"env",
		"coord",
		"land",
		"radio",
	},
}

files["tests/extern/Scripts/dcs-world-api.lua"] = {
	max_line_length = false,
	ignore = {
		"111", "112", "113", "121", "122",
		"211", "212", "213",
		"561", "631", "614",
	},
	read_globals = {
		"atmosphere", "coalition", "coord", "env", "land", "timer", "trigger",
		"Group", "Unit", "StaticObject", "Weapon", "world", "net", "DCS",
	},
}
