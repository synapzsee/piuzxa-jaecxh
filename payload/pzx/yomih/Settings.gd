# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Single source of truth for AI settings. Values come from the Mod Options menu when
# that mod is installed, otherwise from DEFAULTS. ModOptionsExt.gd builds the menu
# from these same keys.

const MENU = "YomihAI" # Mod Options internal menu name; also its save file name

const AI_PLAYER_OPTIONS = ["Off", "Player 1", "Player 2", "Both (AI vs AI)"]
const DIFFICULTY_OPTIONS = ["Very Easy", "Easy", "Normal", "Hard", "Expert", "Max"]
const PERSONALITY_OPTIONS = ["Balanced", "Rushdown", "Zoner", "Turtle", "Chaos"]

const DEFAULTS = {
	"ai_player": 2,        # index into AI_PLAYER_OPTIONS
	"difficulty": 2,       # index into DIFFICULTY_OPTIONS (ai/Difficulty.gd): Normal
	"personality": 0,      # index into PERSONALITY_OPTIONS
	"super_use": 30,       # HP points the AI adds to its supers' results (not in the menu). 30 since v0.4.3, was 100: in player reports the AI spent supers twice as often as players, and lost HP on them. Lab (Easy) bonus 0 / 30 / 100: 6.9 / 10.6 / 14.2% supers
	"think_time": 8.0,     # levels with a work target (Difficulty "sims"): how long a brain done with it keeps improving while you decide; otherwise max seconds per turn
	"ready_grace": 0.6,    # seconds it may keep thinking after the opponent locks in (not in the menu)
	"use_opponent_time": true, # vs a human, Normal and up keep thinking while they're still deciding, up to think_time, not just their level's cap (not in the menu; false = before 2026-11-14)
	"essential_grace": 2.5, # ...or this long if it hasn't finished its essential thinking yet
	"copy_unregistered": true, # simulate modded characters' unlisted variables too (not in the menu)
	"complete_think_cap": 60.0, # Max thinks until done, but never longer than this (s, not in the menu)
	"complete_budget_factor": 3.0, # Max: frame_budget_ms x this while the opponent waits on it (not in the menu; 2.5 until v0.4)
	"locked_budget_factor": 3.0, # frame_budget_ms x this once the opponent has locked in (not in the menu; 1.5 until v0.4)
	"debug_logging": false,
	"verify_sim": false,   # predict each turn and compare with what really happens
	"frame_budget_ms": 12, # thinking per frame (ms): smoothness vs waiting for the lock-in; with think_fps, the least
	"trials": true,        # each match against a human draws one setting under test (Controller TRIAL_ARMS; not in the menu)
	"think_fps": 30,       # while thinking, raise the per-frame budget as far as frames stay at this rate (0 = fixed budget; not in the menu)
	"opponent_model": true, # Phase 7: learn the opponent's habits this match and exploit them (capped risk)
	"match_log": true,     # save a review file per match (core/MatchLog.gd), local only
	"share_reports": true, # opt-out: send each match's review file + ai.log to the developer (core/Uploader.gd); never without Mod Options (no off switch)
	"exploit_check": false,
	"super_probe": false,  # lab measurement: each legal super (and the pick) vs hold, scored at the turn and once its objects are gone (MatrixBrain)
	"stage_report": false, # measure: what each thinking stage changed (MatrixBrain STAGES lines; slower turns) # measure: after deciding, test every opponent candidate vs the AI's mix (MatrixBrain CHECK; slower turns)
	# Lab-only (not in the menu):
	"brain_p1": "matrix",  # "matrix" (MatrixBrain) or "greedy" (the interim GreedyBrain), for A/B tests; see Controller.setup
	"brain_p2": "matrix",
	"lab_match_log": false, # lab-only: write match review files in lab runs too
	"difficulty_p1": -1,   # lab-only: per-player difficulty / personality (-1 = the menu's)
	"difficulty_p2": -1,
	"personality_p1": -1,
	"personality_p2": -1,
	"weights_p1": {},      # lab-only: evaluator weight overrides per player (A/B tests)
	"weights_p2": {},
	"level_p1": {},        # lab-only: brain field overrides per player (A/B tests)
	"level_p2": {},
	"track_terms": false,  # collect per-term evaluation statistics
	"trace": false,        # step-by-step crash tracing in the log (very verbose)
	"crumbs": false,        # lab crash hunting: one log line per simulation
	"diagnose": false,     # scan for references to deleted objects (slow)
}

# Where each menu setting sits on the Mod Options page ("section/key"). Mod Options saves
# options inside sections nested by section, so this is also the path into its values.
const MENU_PATHS = {
	"ai_player": "ai/ai_player",
	"difficulty": "ai/level", # was "ai/difficulty" before Very Easy (ModOptionsExt migrates it)
	"personality": "ai/personality",
	"share_reports": "reports/share_reports",
	"match_log": "reports/match_log",
	"think_time": "advanced/think_time",
	"frame_budget_ms": "advanced/frame_budget_ms",
	"opponent_model": "advanced/opponent_model",
	"debug_logging": "debug/debug_logging",
	"verify_sim": "debug/verify_sim",
	"exploit_check": "debug/exploit_check",
}

# The lab (automated test runs) overrides settings without touching the user's saved
# Mod Options: Engine metadata lives only for this game session.
const OVERRIDES_META = "yomih_ai_overrides"

static func set_overrides(overrides: Dictionary):
	Engine.set_meta(OVERRIDES_META, overrides)

static func update_overrides(changes: Dictionary):
	var current = Engine.get_meta(OVERRIDES_META) if Engine.has_meta(OVERRIDES_META) else {}
	var merged = current.duplicate()
	for key in changes:
		merged[key] = changes[key]
	Engine.set_meta(OVERRIDES_META, merged)

static func get_value(key):
	if Engine.has_meta(OVERRIDES_META):
		var overrides = Engine.get_meta(OVERRIDES_META)
		if overrides.has(key):
			return overrides[key]
	var mod_options = _mod_options()
	if mod_options != null and MENU_PATHS.has(key):
		var value = mod_options.menu.menus[MENU].current_values
		for part in MENU_PATHS[key].split("/"):
			value = value.get(part) if value is Dictionary else null
		if value != null:
			return value
	return DEFAULTS[key]

# A per-player setting: the lab's "<key>_p<id>" override if set (>= 0), else the menu's.
static func get_for(id, key) -> int:
	var own = int(get_value("%s_p%d" % [key, id]))
	if own >= 0:
		return own
	if key == "difficulty":
		return int(min(get_int(key), DIFFICULTY_OPTIONS.size() - 1)) # an older saved pick past the list plays Max
	return get_int(key)

# Mod Options stores numbers as JSON, so they come back as floats.
static func get_int(key):
	return int(get_value(key))

static func get_float(key):
	return float(get_value(key))

static func get_bool(key):
	return bool(get_value(key))

# True if the AI should control the fighter with this id (1 or 2).
static func controls_player(id):
	var ai_player = get_int("ai_player")
	return ai_player == 3 or ai_player == id

static func summary():
	return "ai_player=%s difficulty=%s personality=%s think_time=%.1fs debug=%s verify=%s" % [
		AI_PLAYER_OPTIONS[get_int("ai_player")],
		DIFFICULTY_OPTIONS[int(clamp(get_int("difficulty"), 0, DIFFICULTY_OPTIONS.size() - 1))],
		PERSONALITY_OPTIONS[int(clamp(get_int("personality"), 0, PERSONALITY_OPTIONS.size() - 1))],
		get_float("think_time"),
		get_bool("debug_logging"),
		get_bool("verify_sim"),
	]

# True when the Mod Options menu is installed and loaded, i.e. the player can see and
# change the settings.
static func menu_available() -> bool:
	return _mod_options() != null

static func _mod_options():
	var tree = Engine.get_main_loop()
	if not (tree is SceneTree) or tree.current_scene == null:
		return null
	var node = tree.current_scene.get_node_or_null("ModOptions")
	if node == null or node.get("menu") == null:
		return null
	if not node.menu.menus.has(MENU):
		return null
	return node
