extends Reference
# Settings + persistence for the PZX payload. File: user://pzx/config.json.
# Flat dictionary; unknown keys from newer payloads are preserved.

const CFG_PATH := "user://pzx/config.json"
const CFG_DIR := "user://pzx"

const DEFAULTS := {
	"agent_enabled": true,
	"drive_p1": true,
	"drive_p2": true,
	"self_play": true,
	"aggression": 0.5,
	"defense": 0.6,
	"reaction": 0.7,
	"adaptivity": 0.5,
	"show_menu": true,
	"boot_ok": true,
	# Online neural component (see neural.gd). On by default — it learns from
	# every outcome and generalises to unseen/mod characters; toggle it off in
	# the menu if you prefer the linear model + heuristics only.
	"neural": true,
	# Active playstyle persona (see styles.gd). "balanced" is the neutral default.
	"style": "balanced",
	# Style mixing: blend the primary style toward a secondary style (or "omni"
	# for a mix of everything). style_blend is 0..1 (0 = pure primary).
	"style_mix": "",
	"style_blend": 0.0,
	# Personality: the agent's whole playing character (personality.gd). The
	# depth tier (easy/medium/hard) controls how many presets are offered.
	"personality": "balanced",
	"personality_tier": "easy",
	# Humanizer: variable "deliberation" pause before committing, so play doesn't
	# look instant/robotic. Defaults ~3-5s, randomized, turn-timer safe.
	"humanize": true,
	"humanize_min_ms": 3000,
	"humanize_max_ms": 5500,
	# Hide the overlay menu (it overlaps the game). A small restore dot remains.
	"hide_menu": false,
}

var data := {}

func load_config():
	data = DEFAULTS.duplicate(true)
	var f = File.new()
	if f.file_exists(CFG_PATH):
		if f.open(CFG_PATH, File.READ) == OK:
			var parsed = JSON.parse(f.get_as_text())
			f.close()
			if parsed.error == OK and typeof(parsed.result) == TYPE_DICTIONARY:
				for k in parsed.result:
					data[k] = parsed.result[k]

func save_config():
	var d = Directory.new()
	if not d.dir_exists(CFG_DIR):
		d.make_dir_recursive(CFG_DIR)
	var f = File.new()
	if f.open(CFG_PATH, File.WRITE) == OK:
		f.store_string(JSON.print(data, "  "))
		f.close()

func get_flag(name: String, dflt):
	return data.get(name, dflt)

func set_flag(name: String, value) -> void:
	data[name] = value
	save_config()

func reset_defaults() -> void:
	data = DEFAULTS.duplicate(true)
	save_config()
