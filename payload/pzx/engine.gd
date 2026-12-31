extends Node
# PZX engine — orchestrator for the injected payload.
#
# Boot chain: the patcher wires one of three bootstraps (ModOverride.gd
# replacement, or a _pzx_boot() injected into Global.gd / Boot.gd). That
# bootstrap instantiates this node, adds it as a child, and calls start().
# Everything after that is guarded: the payload must never take the game
# down with it.

const TAG := "PZX"
const PAYLOAD_VERSION := "0.1.0"

var cfg = null          # res://pzx/config.gd (Reference)
var safety = null       # res://pzx/safety.gd (Reference)
var movedb = null       # res://pzx/movedb.gd
var agent = null        # res://pzx/agent.gd
var menu = null         # res://pzx/menu.gd (CanvasLayer)
var hooks_node = null   # our GameHooks extension instance
var started := false
var booted := false
var auto_disabled_notice := ""

func start():
	if started:
		return
	started = true
	_boot()

func _boot():
	print(TAG, ": boot (payload ", PAYLOAD_VERSION, ")")
	safety = _mk("res://pzx/safety.gd")
	if safety == null:
		_fail("safety.gd missing")
		return
	cfg = _mk("res://pzx/config.gd")
	if cfg == null:
		_fail("config.gd missing")
		return
	cfg.load_config()

	# Crash-loop guard: previous session had the agent on but never confirmed
	# boot completion -> keep the agent off this session. The menu still loads
	# so the player can re-enable it manually.
	if cfg.get_flag("agent_enabled", true) and not cfg.get_flag("boot_ok", true):
		cfg.set_flag("agent_enabled", false)
		auto_disabled_notice = "Auto-disabled after an unclean previous session. Re-enable in the PZX menu."

	if cfg.get_flag("agent_enabled", true):
		cfg.set_flag("boot_ok", false)
		cfg.save_config()

	Engine.set_meta("pzx_engine", self)

	movedb = _mk("res://pzx/movedb.gd")
	agent = _mk("res://pzx/agent.gd")
	menu = _mk("res://pzx/menu.gd")
	if movedb == null or agent == null or menu == null:
		_fail("subsystem script missing")
		return

	agent.engine = self
	agent.cfg = cfg
	agent.safety = safety
	agent.movedb = movedb
	movedb.engine = self
	menu.engine = self
	menu.cfg = cfg
	menu.safety = safety
	menu.agent = agent
	menu.auto_disabled_notice = auto_disabled_notice

	add_child(menu)
	_install_hooks()
	booted = true
	print(TAG, ": ready. agent_enabled=", cfg.get_flag("agent_enabled", true),
		" show_menu=", cfg.get_flag("show_menu", true))
	call_deferred("_confirm_boot")

func _confirm_boot():
	if cfg != null:
		cfg.set_flag("boot_ok", true)

func on_hooks_ready(hooks):
	hooks_node = hooks
	if agent != null:
		agent.hooks = hooks

func on_game_started(g, match_data):
	if _agent_active():
		agent.on_game_started(g, match_data)

func on_post_tick(g):
	if _agent_active():
		agent.tick(g)

func on_player_actionable(player):
	if _agent_active():
		agent.on_player_actionable(player)

func on_player_acted(player, action, data, extra):
	if _agent_active():
		agent.on_player_acted(player, action, data, extra)

func on_game_ended(g, winner):
	if _agent_active():
		agent.on_game_ended(g, winner)

func on_combat_event(kind: String, a, b):
	if _agent_active():
		agent.on_combat_event(kind, a, b)

func on_object_spawned(g, obj):
	if _agent_active():
		agent.on_object_spawned(g, obj)

func _agent_active() -> bool:
	return (agent != null and cfg != null and safety != null
		and not safety.disabled
		and bool(cfg.get_flag("agent_enabled", true)))

func _install_hooks():
	var ext = load("res://pzx/hooks.gd")
	if ext == null:
		print(TAG, ": hooks.gd missing — running without hook routing")
		return
	var ml = get_node_or_null("/root/ModLoader")
	if ml != null and ml.has_method("installScriptExtension"):
		ml.installScriptExtension("res://pzx/hooks.gd")
	else:
		# Same sequence the game's helper uses: force-compile, then take over.
		ext.new()
		ext.take_over_path("res://GameHooks.gd")

func _mk(path: String):
	var s = load(path)
	if s == null:
		print(TAG, ": failed to load ", path)
		return null
	return s.new()

func _fail(msg: String):
	print(TAG, ": FAIL — ", msg)
	if cfg != null:
		cfg.set_flag("last_fail", msg)
