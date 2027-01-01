# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Node

# Entry point. The game's ModLoader instantiates this once at startup, before the
# main scene loads, so script extensions installed here take effect everywhere.

const VERSION = "0.4.3" # keep in sync with _metadata (build.ps1 checks this)
const MOD_OPTIONS_SCRIPT = "res://SoupModOptions/ModOptions.gd"

const GAME_HOOKS_PATH = "res://GameHooks.gd"

const Log = preload("res://pzx/yomih/Log.gd")

var _game_hooks_script = null
var _repair_logged = false

func _init(modLoader = ModLoader):
	Log.start_session(VERSION)

	modLoader.installScriptExtension("res://pzx/yomih/GameHooksExt.gd")

	# Mod Options is a soft dependency: use it when present, fall back to defaults otherwise.
	if ResourceLoader.exists(MOD_OPTIONS_SCRIPT):
		modLoader.installScriptExtension("res://pzx/yomih/ModOptionsExt.gd")
		Log.info("Mod Options detected; settings menu installed")
	else:
		Log.info("Mod Options not installed; using default settings")

func _ready():
	# All mods' extensions are installed by now, so this is the full GameHooks chain.
	_game_hooks_script = load(GAME_HOOKS_PATH)
	get_tree().connect("node_added", self, "_on_node_added")

	# Automated test run requested by scripts/lab.ps1?
	var Lab = load("res://pzx/yomih/Lab.gd")
	var job = Lab.take_job()
	if job != null:
		var lab = Lab.new()
		add_child(lab)
		lab.start(job)

# Quitting frees the whole tree; a crash never gets here. Controller reads this marker
# to tell a crashed session from a finished one (crash reports).
#
# Our Engine metadata goes too: Godot frees Engine after it has unloaded GDScript, and
# freeing a script object then (the MatchLog, the learned OpponentModels) crashed the
# game on every quit after a match (access violation at 0x120, Windows' crash dialog).
func _notification(what):
	if what == NOTIFICATION_PREDELETE:
		for key in Engine.get_meta_list():
			if key.begins_with("yomih"):
				Engine.remove_meta(key)
		Log.info(Log.SESSION_ENDED)

# A mod that extends main.gd and loads before us (e.g. Custom Stage Loader) makes Godot
# compile main.gd's preload("res://Game.tscn") early, caching the scene with the
# original GameHooks script. Our extension then never reaches real games. Re-point
# each new Game's Hooks node at the current script; this runs before the node's _ready.
#
# Not the player's move preview (a ghost without our marker): we need nothing there, and
# the full chain also switches on other mods' GameHooks extensions that the stale scene
# had left off. "Ninja Triple Palmstrike Enhanced" (True Kung Fu) instances a scene
# every tick in every game, previews included: a player lagged with the AI off, and
# not without our mod (2026-11-30).
func _on_node_added(node):
	if not node is Game:
		return
	if node.is_ghost and not node.has_meta("yomih_ai_ghost"): # Simulator.AI_GHOST_META
		return
	var hooks = node.get_node_or_null("Hooks")
	if hooks == null or hooks.get_script() == _game_hooks_script:
		return
	hooks.set_script(_game_hooks_script)
	if not _repair_logged:
		_repair_logged = true
		Log.info("Game scene had a stale GameHooks script (cached by an earlier mod); repaired")
