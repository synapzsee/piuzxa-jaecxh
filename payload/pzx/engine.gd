extends Node
# PZX engine — orchestrator for the injected payload.
#
# Boot chain: the patcher wires one of three bootstraps (ModOverride.gd
# replacement, or a _pzx_boot() injected into Global.gd / Boot.gd). That
# bootstrap instantiates this node, adds it as a child, and calls start().
# Everything after that is guarded: the payload must never take the game
# down with it.

const TAG := "PZX"
const PAYLOAD_VERSION := "0.7.4"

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
		cfg.set_flag("boot_ok", true)
		auto_disabled_notice = "Auto-disabled after an unclean previous session. Re-enable with the PZX switch."

	# Debug-only switches are never carried across payload versions: a stored
	# version that differs from this build clears them, so an old test config
	# cannot leave autostart or verbose logging on for the user.
	var stored_ver = cfg.get_flag("_payload_version_cache", "")
	if String(stored_ver) != "" and String(stored_ver) != PAYLOAD_VERSION:
		cfg.set_flag("debug_autostart", false)
		cfg.set_flag("debug", false)
		print(TAG, ": payload version changed (", stored_ver, " -> ", PAYLOAD_VERSION,
			"); debug switches cleared")
	cfg.set_flag("_payload_version_cache", PAYLOAD_VERSION)

	# Debug sessions imply verbose logging: autostart was a deliberate test
	# switch, so treat it as enabling debug output too.
	if bool(cfg.get_flag("debug_autostart", false)):
		cfg.set_flag("debug", true)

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
		print(TAG, ": boot confirmed")
	if cfg != null and bool(cfg.get_flag("debug_autostart", false)):
		call_deferred("_debug_autostart")

func _debug_autostart():
	if _debug():
		print(TAG, ": DBG vp=", get_viewport().size, " win=", OS.window_size, " scr=", OS.get_screen_size())
	yield(get_tree().create_timer(3.0), "timeout")
	var main = get_tree().current_scene
	print(TAG, ": DBG autostart main=", main)
	if main == null or not main.has_method("_on_game_started"):
		return
	main.call("_on_game_started", true)
	yield(get_tree().create_timer(1.5), "timeout")
	var css = main.find_node("CharacterSelect", true, false)
	if css == null:
		print(TAG, ": DBG no CharacterSelect")
		return
	var btns = css.get("buttons")
	print(TAG, ": DBG css buttons=", btns.size() if btns != null else -1)
	if btns == null or btns.size() == 0:
		return
	# Discovery print (debug builds): every selectable character's node name —
	# this is what get_character_data() uses, and what mod-added characters
	# (addCustomChar) carry, so the list is complete for any mod.
	if _debug():
		var btn_names := []
		for b in btns:
			if b != null and typeof(b) == TYPE_OBJECT:
				btn_names.append(String(b.get("name", "?")))
		print(TAG, ": DBG css button names=", btn_names)
	# Optional config-driven picks for targeted testing (autostart_p1/p2 hold
	# character-name substrings, matched case-insensitively; no character is
	# hardcoded — the names come from the config and the game's own roster).
	var idx1 := 0
	var idx2 := 1 if btns.size() > 1 else 0
	if cfg != null:
		var want1 := String(cfg.get_flag("autostart_p1", "")).to_lower()
		var want2 := String(cfg.get_flag("autostart_p2", "")).to_lower()
		if want1 != "":
			for i in range(btns.size()):
				var bn := String(btns[i].get("name", "")).to_lower()
				if want1 in bn:
					idx1 = i
					break
		if want2 != "":
			for i in range(btns.size()):
				var bn2 := String(btns[i].get("name", "")).to_lower()
				if want2 in bn2:
					idx2 = i
					break
	var sc = css.get("selected_characters")
	sc[1] = css.call("get_character_data", btns[idx1])
	sc[2] = css.call("get_character_data", btns[idx2])
	css.set("selected_characters", sc)
	print(TAG, ": DBG selected=", sc)
	var data = css.call("get_match_data")
	# Compact on purpose: the full match_data dictionary is hundreds of KB and
	# once truncated the file logger mid-line (godot.log frozen at exactly
	# 8192 B), blinding the rest of the session. The selected names above plus
	# these first bytes are what actually needs verifying.
	var ds := str(data)
	print(TAG, ": DBG data=", ds.substr(0, 220))
	main.call("_on_match_ready", data)
	print(TAG, ": DBG match requested")

# Warm the YomihAI ghost pool one frame after match start (v0.7.4). The first
# ghost build is the expensive, riskiest part of the brain; doing it here —
# deferred, outside any hook callback — keeps it off the first turn's critical
# path. If it fails, the per-turn watchdog in agent.gd degrades seats to the
# classic brain instead of the match wedging.
func _warm_host():
	if agent != null and agent.matrix_host != null:
		agent.matrix_host.warm_ghosts()

var _dbg_frame := 0

func _process(_delta):
	if _agent_active() and agent != null:
		_sync_game()
		agent.poll()
	_dbg_frame += 1
	if _dbg_frame % 30 == 0 and agent != null and _debug():
		agent.write_status()

func _debug() -> bool:
	return cfg != null and bool(cfg.get_flag("debug", false))

# Toggling the agent on mid-match (or starting a session with it off) means the
# match_started hook already fired while we were inactive. Adopt the live real
# game from Global.current_game so the agent can pick up the open turn.
func _sync_game():
	if agent == null:
		return
	if agent.game != null and is_instance_valid(agent.game):
		return
	var root = get_node_or_null("/root")
	if root == null:
		return
	var gl = root.get_node_or_null("Global")
	if gl == null:
		return
	var g = gl.get("current_game")
	if g != null and typeof(g) == TYPE_OBJECT and is_instance_valid(g):
		agent.on_game_started(g, null)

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
	print(TAG, ": install hooks ext=", ext, " ml=", ml)
	if ml != null and ml.has_method("installScriptExtension"):
		ml.installScriptExtension("res://pzx/hooks.gd")
		print(TAG, ": installScriptExtension called")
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
