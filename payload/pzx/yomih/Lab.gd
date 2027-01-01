# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Node

# Automated test runs ("lab"). scripts/lab.ps1 writes user://yomih_ai/lab.json and
# launches the game; ModMain consumes (reads and deletes) the file and starts the lab,
# which plays AI vs AI matches back to back, runs benchmarks and accuracy checks, writes
# user://yomih_ai/lab_results.json and optionally quits the game.
#
# Job file fields (all optional):
#   matchups: [["Ninja", "Cowboy"], ...]   characters by name (default: all base pairs)
#   turns_per_match: 30                    AI turns before moving on to the next matchup
#   bench_sims: 40                         simulations per benchmark mode (0 = skip)
#   verify: true                           live determinism check every turn
#   physics_fps: 60                        raise to speed matches up
#   minimize: false                        minimize the game window
#   quit_when_done: true
#   combo_log: true                        record combo samples (lab/ComboLog.gd)
#   position_log: false                    record position samples (lab/PositionLog.gd)
#   match_log: false                       write match review files (core/MatchLog.gd)
#   exploit_check: false                   measure each decision's exploitability (MatrixBrain CHECK)
#   side_offset: 0                         A/B: added to the match index that alternates sides
#   queue: false                           take matches from QUEUE_DIR instead of matchups
#                                          (scripts/farm.ps1: copies share one queue)
#   reparent_at_turn: 0                    test: take the game node out of the tree and back at
#                                          this AI turn, as some character mods do (0 = never)
#   added_state_at_turn: 0                 test: give live P1 a state the character scene doesn't
#                                          have and enter it, as some mods do at runtime (0 = never)
#   undo_at_turn: 0                        test: undo once at this AI turn, as a player would
#                                          (0 = never); the match then runs turns_per_match more
#   human_side: 0                          test: this side (1 or 2) is a stand-in human: the AI
#                                          doesn't control it, the lab locks in a random legal move
#                                          0.8-6 s into its turn, and the AI plays it as a human
#                                          (population model, waits, holds); 0 = AI vs AI;
#                                          3 = both sides, AI off (the human v human review file)
#   human_first_move: ""                  test: the stand-in human's move on turn 1 (if legal)

const Log = preload("res://pzx/yomih/Log.gd")
const Settings = preload("res://pzx/yomih/Settings.gd")
const Probe = preload("res://pzx/yomih/Probe.gd")
const Controller = preload("res://pzx/yomih/Controller.gd")
const ComboLog = preload("res://pzx/yomih/ComboLog.gd")
const PositionLog = preload("res://pzx/yomih/PositionLog.gd")

const JOB_PATH = "user://yomih_ai/lab.json"
const RESULTS_PATH = "user://yomih_ai/lab_results.json"
const QUEUE_DIR = "user://yomih_ai/queue"
const LAB_META = "yomih_ai_lab"
const BASE_CHARACTERS = ["Ninja", "Cowboy", "Wizard", "Robot", "Mutant"]

var job = {}
var results = {}
var main = null
var matchups = []
var index = -1
var current = null
var _benched = false
var _advancing = false
var combo_log = null
var position_log = null
var _position_match_started = false

# The lab runs as a small state machine in _process:
#   WAIT_READY  wait for the (re)loaded main scene to finish loading characters
#   RUNNING     a match is on; the watchdog ends it if nothing happens for too long
#   RETURNING   match over: show its result briefly, then quit to the main menu the
#               way a player would (Global.reload), so no end-of-match UI or state
#               leaks into the next match
enum Phase { WAIT_READY, RUNNING, RETURNING, DONE }
const RESULT_SCREEN_MSEC = 3000
const WATCHDOG_MSEC = 150000 # Max thinks until done, up to complete_think_cap (60 s), per side
var _phase = Phase.WAIT_READY
var _phase_until = 0
var _last_progress = 0
var _ctl = null               # the latest Controller (human_side)
var _human_rng = RandomNumberGenerator.new()
var _human_due = {}           # side -> {tick, at}: when the stand-in human locks in this turn
var _human_done_tick = {}     # side -> tick it last locked in on

# Returns the job and deletes the file so a crash can't leave the game auto-starting.
static func take_job():
	var file = File.new()
	var path = Log.tagged(JOB_PATH)
	if not file.file_exists(path):
		return null
	file.open(path, File.READ)
	var parsed = JSON.parse(file.get_as_text())
	file.close()
	Directory.new().remove(path)
	if parsed.error != OK or not parsed.result is Dictionary:
		Log.error("Lab job file is not valid JSON; ignored")
		return null
	return parsed.result

func start(job_):
	job = job_
	name = "YomihAILab"
	Engine.set_meta(LAB_META, self)
	Engine.set_meta(load("res://pzx/yomih/Uploader.gd").LAB_SESSION_META, true) # never removed
	matchups = [] if job.get("queue", false) else job.get("matchups", _all_pairs(BASE_CHARACTERS))
	_time_population_model()
	Settings.set_overrides({
		"ai_player": 3 if int(job.get("human_side", 0)) <= 0 else max(0, 3 - int(job.get("human_side", 0))),
		"debug_logging": job.get("debug_logging", false),
		"verify_sim": job.get("verify", true),
		"think_time": float(job.get("think_time", 1.0)),
		"frame_budget_ms": float(job.get("frame_budget_ms", 200.0)), # windowless copies: big slices (1.5x faster turns, 2026-12-02)
		"super_use": float(job.get("super_use", -1)) if float(job.get("super_use", -1)) >= 0 else float(Settings.DEFAULTS.super_use),
		"think_fps": float(job.get("think_fps", 0.0)), # lab copies run windowless: fixed budget unless asked
		"track_terms": job.get("track_terms", true),
		"trace": job.get("trace", false),
		"diagnose": job.get("diagnose", false),
		"crumbs": job.get("crumbs", false),
		# The lab always keeps opponent models, so brain kinds can use them or not
		# ("matrix" does, "matrix_nomodel" / "habit" don't).
		"opponent_model": true,
		"copy_unregistered": job.get("copy_unregistered", true),
		"lab_match_log": job.get("match_log", false),
		"exploit_check": job.get("exploit_check", false),
		"stage_report": job.get("stage_report", false),
		"super_probe": job.get("super_probe", false),
		# Max's thinking can use most of its 60 s cap on its own; measuring needs room to finish.
		"complete_think_cap": 240.0 if job.get("exploit_check", false) else Settings.DEFAULTS.complete_think_cap,
		# Lab runs are full strength unless the job says otherwise (it used to follow
		# whatever the menu had saved).
		"difficulty": int(job.get("difficulty", 5)), # Max
		"personality": int(job.get("personality", 0)),
	})
	if job.has("physics_fps"):
		Engine.iterations_per_second = int(job.physics_fps)
	if job.get("minimize", false):
		OS.window_minimized = true
	results = {"started": Time.get_datetime_string_from_system(), "job": job, "matchups": [], "errors": []}
	if job.get("combo_log", true):
		combo_log = ComboLog.new()
	if job.get("position_log", false):
		position_log = PositionLog.new()
	Log.info("Lab started: %d matchups" % matchups.size())

func _process(_delta):
	var now = OS.get_ticks_msec()
	match _phase:
		Phase.WAIT_READY:
			if _main_ready():
				if _phase_until == 0:
					_phase_until = now + 1000 # let the menu settle
				elif now >= _phase_until:
					_phase_until = 0
					_next_matchup()
		Phase.RUNNING:
			_stand_in_human(now)
			_screenshot(now)
			if current != null and not _advancing and now - _last_progress > WATCHDOG_MSEC:
				var message = "Watchdog: no AI turn or match end for %d s in %s vs %s; moving on" % [
					WATCHDOG_MSEC / 1000, current.p1, current.p2]
				Log.error("Lab " + message)
				results.errors.append(message)
				current["watchdog"] = true
				_end_matchup(null)
		Phase.RETURNING:
			if now >= _phase_until:
				# Same as the in-game "quit to main menu" (UILayer._on_quit_button_pressed).
				_phase = Phase.WAIT_READY
				_phase_until = 0
				main = null
				Network.stop_multiplayer()
				Global.reload()

# The main scene exists and has finished loading character mods on its background
# thread (it hides the menu and blocks input meanwhile, then re-shows the main menu; a
# match started earlier would get the menu drawn over it). Players can't start a match
# before this point either, because of that input blocker.
func _main_ready() -> bool:
	var scene = get_tree().current_scene
	if scene == null or not scene.has_method("_on_match_ready") or not scene.is_inside_tree():
		return false
	if not Global.mods_loaded:
		return false
	var css = scene.find_node("CharacterSelect", true, false)
	if css == null or not css.get("loaded_mods"):
		return false
	main = scene
	return true

func _next_matchup():
	_advancing = false
	index += 1
	var number = index + int(job.get("side_offset", 0)) # this match's place in the whole run
	if job.get("queue", false):
		var claimed = _claim()
		if claimed != null:
			matchups.append(claimed.pair)
			number = int(claimed.index)
	if index >= matchups.size():
		_finish()
		return
	var pair = matchups[index]
	current = {"p1": pair[0], "p2": pair[1], "turns": 0, "ended": false, "bench": null, "verify": null, "index": number}
	# A/B test: the test brain plays one side, the baseline the other, alternating
	# sides every matchup so side advantage cancels out. ab_brains = [test, baseline].
	if job.get("ab_test", false):
		var brains = job.get("ab_brains", ["matrix", "greedy"])
		var eval_side = 1 if number % 2 == 0 else 2
		current["eval_side"] = eval_side
		# ab_weights = [test, baseline] evaluator weight overrides (optional);
		# ab_settings = [test, baseline] {difficulty, personality} (optional).
		var weights = job.get("ab_weights", [{}, {}])
		var per = job.get("ab_settings", [{}, {}])
		var p1_settings = per[0] if eval_side == 1 else per[1]
		var p2_settings = per[0] if eval_side == 2 else per[1]
		Settings.update_overrides({
			"difficulty_p1": int(p1_settings.get("difficulty", -1)),
			"personality_p1": int(p1_settings.get("personality", -1)),
			"difficulty_p2": int(p2_settings.get("difficulty", -1)),
			"personality_p2": int(p2_settings.get("personality", -1)),
			"level_p1": p1_settings.get("level", {}),
			"level_p2": p2_settings.get("level", {}),
		})
		Settings.update_overrides({
			"brain_p1": brains[0] if eval_side == 1 else brains[1],
			"brain_p2": brains[0] if eval_side == 2 else brains[1],
			"weights_p1": weights[0] if eval_side == 1 else weights[1],
			"weights_p2": weights[0] if eval_side == 2 else weights[1],
		})
		for side in [1, 2]:
			if Settings.get_value("brain_p%d" % side) == "general_ai":
				current["general_ai_side"] = side
	for k in range(2):
		var resolved = _resolve_character(pair[k])
		if resolved == "":
			results.errors.append("Unknown character: " + str(pair[k]))
			Log.error("Lab: unknown character '%s'; skipping matchup. Known: %s" % [str(pair[k]), PoolStringArray(Global.name_paths.keys()).join(", ")])
			return # still WAIT_READY: _process moves on to the next matchup
		pair[k] = resolved
	_benched = false
	if combo_log:
		combo_log.start_match(pair[0], pair[1])
	_position_match_started = false
	Log.info("Lab matchup %d/%d: %s vs %s" % [index + 1, matchups.size(), pair[0], pair[1]])
	var data = {
		"singleplayer": true,
		"selected_characters": {1: {"name": pair[0]}, 2: {"name": pair[1]}},
	}
	var settings_panel = main.find_node("GameSettingsPanelContainer", true, false)
	if settings_panel and settings_panel.has_method("get_data"):
		data.merge(settings_panel.get_data())
	if not data.has("stage_width"):
		# start_game() can't run without the match settings; stop instead of crashing.
		results.errors.append("Match settings panel not found; can't start matches")
		Log.error("Lab: match settings panel not found; stopping")
		_finish()
		return
	if current.has("general_ai_side") and not _set_general_ai(current.general_ai_side):
		results.errors.append("General AI (AI Opponent mod) not loaded; can't run head-to-head")
		Log.error("Lab: General AI's options page not found (is the AI Opponent mod enabled?); stopping")
		_finish()
		return
	randomize()
	data["seed"] = randi()
	data["p2_dummy"] = false
	data["singleplayer"] = true
	# Same path as pressing Singleplayer then Go: resets the UI and hides the menus.
	main._on_game_started(true)
	var css = main.find_node("CharacterSelect", true, false)
	if css:
		css.hide()
	main._on_match_ready(data)
	_phase = Phase.RUNNING
	_last_progress = OS.get_ticks_msec()

# Controller calls this at the start of every AI turn (once per tick).
# What the population table costs (it's a big constant script): a fresh load, its
# memory, and a turn's lookups (keys + predict, and moves for a few categories).
func _time_population_model():
	var path = "res://pzx/yomih/PopulationModel.gd"
	var mem = OS.get_static_memory_usage()
	var t0 = OS.get_ticks_usec()
	var model = ResourceLoader.load(path, "", true)
	var load_ms = (OS.get_ticks_usec() - t0) / 1000.0
	var mb = (OS.get_static_memory_usage() - mem) / 1048576.0
	t0 = OS.get_ticks_usec()
	for i in range(200):
		model.predict(model.keys("close", "attack", 100.0, "block", "Cowboy"))
		for c in ["attack", "block", "move", "grab"]:
			model.moves("Cowboy", c, "close")
	Log.info("Lab: PopulationModel fresh load %.0f ms, +%.1f MB; a turn's lookups %.0f us" % [
		load_ms, mb, (OS.get_ticks_usec() - t0) / 200.0])

# screenshots: N saves the screen every N seconds of a match to yomih_ai/shots (needs
# a window: lab.ps1 -ShowWindows).
var _next_shot = 0
func _screenshot(now):
	var every = int(job.get("screenshots", 0))
	if every <= 0 or now < _next_shot:
		return
	_next_shot = now + every * 1000
	var image = get_viewport().get_texture().get_data()
	image.flip_y()
	Directory.new().make_dir_recursive("user://yomih_ai/shots")
	image.save_png("user://yomih_ai/shots/%d.png" % now)

# Controller: treat the other side as a human (human_side).
func stand_in_human() -> bool:
	return int(job.get("human_side", 0)) > 0

func _stand_in_human(now):
	var side = int(job.get("human_side", 0))
	if side >= 3: # no AI: no Controller, so the lab drives the match itself
		var g = main.game if main != null and is_instance_valid(main.game) else null
		if g == null or current == null or _advancing:
			return
		if g.game_finished:
			current.ended = true
			current["hp"] = [g.p1.hp, g.p2.hp]
			_end_matchup(null)
			return
		for s in [1, 2]:
			if _stand_in_turn(g, s, now) and s == 1:
				_last_progress = OS.get_ticks_msec()
				current.turns += 1
				if current.turns >= int(job.get("turns_per_match", 30)):
					current["hp"] = [g.p1.hp, g.p2.hp]
					_end_matchup(null)
					return
		return
	if side <= 0 or not is_instance_valid(_ctl) or not is_instance_valid(_ctl.game) or _ctl.game.game_finished:
		return
	_stand_in_turn(_ctl.game, side, now)

# Locks in a random move for `side` once its delay is up; true when it did.
func _stand_in_turn(game, side, now) -> bool:
	var fighter = game.get_player(side)
	var panel = Network.action_button_panels.get(side)
	if fighter == null or not is_instance_valid(panel) or not panel.active or not fighter.state_interruptable \
			or fighter.queued_action != null or ReplayManager.playback or _human_done_tick.get(side, -1) == game.current_tick:
		return false
	if _human_due.get(side, {}).get("tick", -1) != game.current_tick:
		_human_due[side] = {"tick": game.current_tick, "at": now + _human_rng.randi_range(800, 6000)}
		return false
	if now < _human_due[side].at:
		return false
	var ctx = Controller.panel_context(game, side)
	var legal = []
	for action in ctx.legal:
		if not action in ["Undo", "Forfeit"]:
			legal.append(action)
	if legal.empty():
		return false
	var first = str(job.get("human_first_move", ""))
	if game.current_tick == 0 and first in legal:
		legal = [first]
	ctx.legal = legal
	var pick = _random_input(ctx, _human_rng)
	_human_done_tick[side] = game.current_tick
	panel.on_action_submitted(pick.action, pick.data, pick.extra)
	return true

func on_turn(controller):
	if controller != _ctl: # an undo builds a new Controller: the same tick gets a new lock-in
		_human_done_tick = {}
		_human_due = {}
	_ctl = controller
	if current == null or _advancing:
		return
	_last_progress = OS.get_ticks_msec()
	current.turns = controller.turns_taken
	if combo_log:
		combo_log.on_turn(controller.game)
	if position_log:
		if not _position_match_started:
			_position_match_started = true
			position_log.start_match(current.p1, current.p2, controller.range_model, controller.punish_model)
		position_log.on_turn(controller.game)
	# Passivity metric: fighter distance at each turn.
	var a = controller.game.p1.get_pos()
	var b = controller.game.p2.get_pos()
	current["dist_sum"] = current.get("dist_sum", 0.0) + Vector2(float(a.x) - float(b.x), float(a.y) - float(b.y)).length()
	current["dist_n"] = current.get("dist_n", 0) + 1
	if current.turns == 3:
		# Ghosts must not steal the main view (their cameras are "current" in Game.tscn).
		var ok = controller.game.camera.is_current()
		current["live_camera_current"] = ok
		if ok:
			Log.info("Live camera is still current after ghost sims")
		else:
			Log.error("Live camera is NOT current: a ghost camera took over the view")
	if not _benched:
		_log_candidates(controller)
	if not _benched and int(job.get("bench_sims", 40)) > 0:
		current.bench = run_bench(controller, int(job.get("bench_sims", 40)))
	_benched = true
	if current.turns == int(job.get("reparent_at_turn", 0)):
		call_deferred("_reparent", controller.game)
	if current.turns == int(job.get("added_state_at_turn", 0)):
		_add_runtime_state(controller.game.p1)
	if current.turns == int(job.get("undo_at_turn", 0)) and not current.has("undone"):
		# Once per match: the undo builds a new Controller, which counts turns from 0 again.
		current["undone"] = true
		Log.info("Lab: undo at turn %d (%s)" % [current.turns, controller.range_model.describe()])
		controller.game.undoing = true # what a fighter's "Undo" lock-in sets (game.gd)
	if current.turns >= int(job.get("turns_per_match", 30)):
		current["hp"] = [controller.game.p1.hp, controller.game.p2.hp] # turn cap: who was ahead
		_end_matchup(controller)

# After every live tick.
func on_live_tick(controller):
	if combo_log and current != null and not _advancing:
		combo_log.on_tick(controller.game)

func on_match_ended(controller, winner):
	if current == null or _advancing:
		return
	if combo_log:
		combo_log.on_match_end(controller.game)
	current.ended = true
	current["winner"] = winner
	var g = controller.game
	current["ticks"] = g.current_tick
	current["timed_out"] = g.p1.hp > 0 and g.p2.hp > 0
	current["hp"] = [g.p1.hp, g.p2.hp]
	current["penalty"] = [g.p1.penalty, g.p2.penalty]
	current["sadness_enabled"] = bool(g.p1.get("sadness_enabled"))
	current["mean_distance"] = current.get("dist_sum", 0.0) / max(current.get("dist_n", 0), 1)
	Log.info("Lab match over: %s after %d ticks, HP %d/%d, penalty %d/%d (sadness %s), mean distance %.0f" % [
		"TIMEOUT" if current.timed_out else "KO", g.current_tick, g.p1.hp, g.p2.hp,
		g.p1.penalty, g.p2.penalty, "on" if current.sadness_enabled else "off", current.mean_distance])
	_end_matchup(controller)

func _end_matchup(controller):
	_advancing = true
	if position_log and _position_match_started and is_instance_valid(controller):
		position_log.on_match_end(controller.game)
	if current.has("eval_side") and current.has("winner"):
		current["eval_won"] = current.winner == current.eval_side
		Log.info("Lab A/B: test brain on P%d, winner %s -> %s" % [
			current.eval_side, ("P%d" % current.winner) if current.winner else "draw",
			"TEST WON" if current.eval_won else ("draw" if not current.winner else "baseline won")])
	# controller is null when the watchdog ended the match.
	if is_instance_valid(controller) and controller.simulator != null:
		Log.info("Lab simulations this match: " + controller.simulator.summary())
	if is_instance_valid(controller) and not controller.proxies.empty():
		current["proxy"] = controller.proxy_stats.duplicate()
		Log.info("Lab: proxy AI locked in %d turns, held (Continue) on %d" % [controller.proxy_stats.turns, controller.proxy_stats.held])
	if is_instance_valid(controller):
		var stats = {}
		for id in controller.brains:
			for key in controller.brains[id].term_stats:
				var s = controller.brains[id].term_stats[key]
				var acc = stats.get(key, [0.0, 0])
				stats[key] = [acc[0] + s[0], acc[1] + s[1]]
		if not stats.empty():
			var parts = []
			for key in stats:
				parts.append("%s %.0f" % [key, stats[key][0] / max(stats[key][1], 1)])
			current["term_mean_abs"] = parts
			Log.info("Lab eval terms, mean |value| (HP points): " + PoolStringArray(parts).join(", "))
		if controller.verifier:
			var v = controller.verifier
			current.verify = {"turns": v.turns_checked, "diverged": v.turns_diverged, "ticks": v.ticks_checked}
			Log.info("Lab %s vs %s: %s" % [current.p1, current.p2, v.summary()])
	results.matchups.append(current)
	_write_results()
	if index + 1 >= matchups.size() and not job.get("queue", false): # a queue says when it's empty
		_phase = Phase.DONE
		call_deferred("_finish")
		return
	_phase = Phase.RETURNING
	_phase_until = OS.get_ticks_msec() + RESULT_SCREEN_MSEC

# The next match from the farm's queue: files NNNN.json = {index, pair}. A copy claims one
# by renaming it, which is atomic, so two copies never play the same match. null = empty.
func _claim():
	var dir = Directory.new()
	if dir.open(QUEUE_DIR) != OK:
		return null
	var names = []
	dir.list_dir_begin(true, true)
	var name_ = dir.get_next()
	while name_ != "":
		if name_.ends_with(".json"):
			names.append(name_)
		name_ = dir.get_next()
	dir.list_dir_end()
	names.sort()
	for n in names:
		var mine = QUEUE_DIR.plus_file("%s.taken%d" % [n.get_basename(), OS.get_process_id()])
		if dir.rename(QUEUE_DIR.plus_file(n), mine) != OK:
			continue # another copy took it
		var file = File.new()
		file.open(mine, File.READ)
		var parsed = JSON.parse(file.get_as_text())
		file.close()
		dir.remove(mine)
		if parsed.error == OK and parsed.result is Dictionary:
			return parsed.result
		Log.error("Lab: bad queue file %s" % n)
	return null

# Lab test (reparent_at_turn): out of the tree and back, the way some character mods
# handle the game node. The AI must keep playing and keep its match file going.
func _reparent(game):
	if not is_instance_valid(game) or game.get_parent() == null:
		return
	var parent = game.get_parent()
	parent.remove_child(game)
	parent.add_child(game)
	Log.info("Lab: game node taken out of the tree and put back")

# Lab test (added_state_at_turn): some mods add a state node to the live fighter at
# runtime (ScriptedHeavenAddedNode, StrikeAPose_*), so the AI's ghosts, built from the
# character scene, don't have it. Copies Wait under a new name, registers it the way
# StateMachine.init does, and enters it.
func _add_runtime_state(fighter):
	var sm = fighter.state_machine
	var node = sm.states_map["Wait"].duplicate()
	node.name = "LabAddedNode"
	sm.add_child(node)
	sm.states_map[node.name] = node
	node.connect("queue_change", sm, "queue_state")
	node.connect("queue_change_with_data", sm, "queue_state")
	node.host = fighter
	node.init()
	fighter.change_state(node.name, null, false) # no _enter: Wait's would leave at once when airborne
	Log.info("Lab: live P1 given runtime state %s and put in it (now %s)" % [node.name, fighter.current_state().name])

# Head-to-head vs General AI (AxNoodle's AI Opponent mod): point its own Mod Options
# settings at `side` for the next match (0 = off). Only the in-memory values change,
# never the saved file; they're re-read from disk whenever the main scene reloads.
# General AI reads them when a match starts.
func _set_general_ai(side) -> bool:
	var options = main.get_node_or_null("ModOptions") if is_instance_valid(main) else null
	var menu = options.get("menu") if options else null
	var menus = menu.get("menus") if menu else null
	if not menus is Dictionary or not menus.has("_AIOptions"):
		return false
	var values = menus["_AIOptions"].current_values
	values["target_player"] = side
	if side != 0:
		values["difficulty"] = int(job.get("general_ai_difficulty", 2))
		# Its "Performance Increase" option (off in your saved settings) makes it think
		# faster (Hard takes 10-25 s per turn without it), but it crashed the game in
		# its own ghost copies within 2 minutes of a lab run (2026-09-29: missing
		# hitbox node, then the engine's access violation). Off unless a job asks.
		values["experimental_speedup"] = bool(job.get("general_ai_speedup", false))
		Log.info("Lab: General AI plays P%d (difficulty %d: 0 Easy, 1 Medium, 2 Hard)" % [side, values.difficulty])
	return true

# A character's key in Global.name_paths: exact, or a modded character by its plain
# name (modded keys look like "F-<mod folder hash>__Omega"). Modded characters are
# only loaded when picked on character select, so this loads them the same way
# (CharacterSelect.loadListChar, what clicking the character's button runs).
func _resolve_character(name) -> String:
	name = str(name)
	if Global.name_paths.has(name):
		return name
	for key in Global.name_paths:
		if str(key).ends_with("__" + name):
			return str(key)
	var css = main.find_node("CharacterSelect", true, false) if is_instance_valid(main) else null
	if css == null or not css.get("name_to_index") is Dictionary:
		return ""
	for key in css.name_to_index:
		if not str(key).ends_with("__" + name):
			continue
		var miss = css.loadListChar(css.name_to_index[key])
		css.currentlyLoading = false
		css.loadingLabel_vanish()
		if miss is Array and not miss.empty():
			Log.error("Lab: %s failed to load: %s" % [name, str(miss)])
			return ""
		Log.info("Lab: loaded modded character %s (%s)" % [name, key])
		return str(key) if Global.name_paths.has(str(key)) else ""
	return ""

func _finish():
	if job.get("ab_test", false) and "general_ai" in job.get("ab_brains", []):
		_set_general_ai(0)
	_phase = Phase.DONE
	results["finished"] = Time.get_datetime_string_from_system()
	_write_results()
	Log.info("Lab finished")
	Settings.set_overrides({})
	Engine.remove_meta(LAB_META)
	if job.get("quit_when_done", true):
		get_tree().quit()

func _write_results():
	var file = File.new()
	file.open(Log.tagged(RESULTS_PATH), File.WRITE)
	file.store_string(JSON.print(results, "  "))
	file.close()

# Candidate generation check: every fighter's coarse candidates at match start, with
# how many data variants each move produced.
func _log_candidates(controller):
	var Candidates = load("res://pzx/yomih/Candidates.gd")
	var summary = {}
	for id in [1, 2]:
		var fighter = controller.game.get_player(id)
		var catalog = controller.catalogs[id]
		var started = OS.get_ticks_usec()
		var cands = Candidates.coarse(fighter, catalog, controller.legal_actions(id))
		var ms = (OS.get_ticks_usec() - started) / 1000.0
		var per_action = {}
		for c in cands:
			per_action[c.action] = per_action.get(c.action, 0) + 1
		var parts = []
		for action in per_action:
			if per_action[action] > 1 or catalog.has_data(action):
				parts.append("%s x%d" % [action, per_action[action]])
		summary[id] = {"candidates": cands.size(), "ms": ms}
		Log.info("Candidates P%d (%s): %d from %d legal moves in %.1f ms; multi-variant: %s" % [
			id, current.p1 if id == 1 else current.p2, cands.size(), per_action.size(), ms, PoolStringArray(parts).join(", ")])
		for c in cands:
			if catalog.has_data(c.action):
				Log.debug("  %s data=%s rev=%s fc=%s" % [c.action, str(c.data), c.reverse, c.feint])
		# Moves that aren't legal at match start (supers, air moves) have variants too.
		for state_name in catalog._entries:
			if not per_action.has(state_name):
				for v in catalog.coarse(state_name):
					Log.debug("  (not legal now) %s data=%s" % [state_name, str(v.data)])
	current["candidates"] = summary

# --- Benchmark -------------------------------------------------------------------

# Runs the same random move pairs through three simulation methods and compares both
# speed and end states. "fresh" is the game's own preview method (and General AI's):
# a brand-new ghost per simulation. The pooled methods must end in identical states.
func run_bench(controller, n):
	var sim = controller.simulator
	var was = sim.quiet_begin()
	var out = _run_bench(controller, sim, n)
	sim.quiet_end(was)
	return out

func _run_bench(controller, sim, n):
	var rng = RandomNumberGenerator.new()
	rng.randomize()
	var ctx = {1: controller.turn_context(1), 2: controller.turn_context(2)}
	var pairs = []
	for i in range(n):
		pairs.append({1: _random_input(ctx[1], rng), 2: _random_input(ctx[2], rng)})

	var build_started = OS.get_ticks_usec()
	sim.ensure_pool()
	var pool_build_ms = (OS.get_ticks_usec() - build_started) / 1000.0

	var out = {"sims": n, "pool_build_ms": pool_build_ms}
	var reference = []
	var profile = sim.profile_copy(sim.ghost(0))
	out["profile"] = profile
	Log.info("Copy profile (%d states, %d objects): copy_to %.2f ms = states %.2f + hurtbox scan %.2f + state vars %.2f + other; reset %.2f ms; pristine %.2f ms (%d vars)" % [
		profile.states, profile.objects, profile.copy_to_ms, profile.states_copy_ms, profile.hurtbox_scan_ms,
		profile.state_vars_ms, profile.reset_ms, profile.pristine_ms, profile.pristine_vars])

	# 1. Fresh ghost per simulation.
	var started = OS.get_ticks_usec()
	for pair in pairs:
		var g = sim.fresh_ghost()
		sim.play(g, _dup(pair))
		reference.append(Probe.capture(g, true))
		sim.dispose(g)
	out["fresh_ms"] = (OS.get_ticks_usec() - started) / 1000.0 / n

	# 1b. General AI's method: fresh ghost per simulation, move states not copied.
	started = OS.get_ticks_usec()
	for pair in pairs:
		var g = sim.fresh_ghost(true)
		sim.play(g, _dup(pair))
		sim.dispose(g)
	out["general_ai_ms"] = (OS.get_ticks_usec() - started) / 1000.0 / n

	# 2-4. Pooled ghost: [name, pristine reset, dirty-state copying].
	for mode in [["pool_dirty", true, true], ["pool_full", true, false], ["pool_copy_only", false, true]]:
		sim.use_pristine = mode[1]
		sim.use_dirty_states = mode[2]
		sim.invalidate()
		sim.reset_stats()
		var mismatches = 0
		var first_diff = ""
		started = OS.get_ticks_usec()
		for i in range(n):
			var g = sim.ghost(0)
			sim.restore(g)
			sim.play(g, _dup(pairs[i]))
			var cap = Probe.capture(g, false)
			if cap[1] != reference[i][1]:
				mismatches += 1
				if first_diff == "":
					first_diff = "%s vs %s: %s" % [pairs[i][1].action, pairs[i][2].action, Probe.diff(reference[i], cap)]
		out[mode[0] + "_ms"] = (OS.get_ticks_usec() - started) / 1000.0 / n
		out[mode[0] + "_mismatches"] = mismatches
		out[mode[0] + "_detail"] = sim.summary()
		if first_diff != "":
			out[mode[0] + "_first_diff"] = first_diff
	sim.use_pristine = true
	sim.use_dirty_states = true
	sim.invalidate()
	sim.reset_stats()

	# Where does a tick's time go?
	var acc = {}
	for pair in pairs:
		sim.profile_ticks(sim.ghost(0), _dup(pair), 90, acc)
	sim.invalidate()
	var ticks = max(acc.get("ticks", 0), 1)
	var parts = []
	var total = 0.0
	for key in ["objects_setup", "tick_before", "fighter_tick", "collisions", "hitboxes", "post"]:
		var us = float(acc.get(key, 0)) / ticks
		total += us
		parts.append("%s %.0f" % [key, us])
	out["tick_profile_us"] = acc
	sim.restore(sim.ghost(0))
	var copy_steps = sim.profile_fighter_copy(sim.ghost(0))
	out["fighter_copy_us"] = copy_steps
	var step_parts = []
	for key in copy_steps:
		step_parts.append("%s %d" % [key, copy_steps[key]])
	Log.info("P1 copy steps (us, narrowed states): " + PoolStringArray(step_parts).join(", "))
	var ops = sim.profile_fighter_ops(sim.ghost(0))
	out["fighter_ops_us"] = ops
	sim.invalidate()
	Log.info("Tick profile (%d ticks, %.0f us/tick): %s | per call: update_data %.0f us, update_collision_boxes %.0f us, hook %.1f us, get_pos %.1f us" % [
		ticks, total, PoolStringArray(parts).join(", "),
		ops.update_data_us, ops.update_collision_boxes_us, ops.game_hook_call_us, ops.get_pos_us])

	for mode in ["pool_dirty", "pool_full", "pool_copy_only"]:
		out[mode + "_speedup"] = out.fresh_ms / max(out[mode + "_ms"], 0.001)
	out["speedup_vs_general_ai"] = out.general_ai_ms / max(out.pool_dirty_ms, 0.001)
	Log.info("Bench %s vs %s (%d sims, pool build %.0f ms): fresh %.2f ms/sim, General AI method %.2f ms/sim -> ours is x%.1f faster" % [
		current.p1, current.p2, n, pool_build_ms, out.fresh_ms, out.general_ai_ms, out.speedup_vs_general_ai])
	for mode in ["pool_dirty", "pool_full", "pool_copy_only"]:
		Log.info("  %-15s %6.2f ms/sim  x%-5.1f %2d/%d mismatches  [%s]" % [
			mode, out[mode + "_ms"], out[mode + "_speedup"], out[mode + "_mismatches"], n, out[mode + "_detail"]])
		if out.has(mode + "_first_diff"):
			Log.warn("    first diff: " + out[mode + "_first_diff"])
	return out

func _random_input(ctx, rng):
	var action = ctx.legal[rng.randi_range(0, ctx.legal.size() - 1)]
	var button = ctx.buttons.get(action)
	var data = button.get_data() if button else null
	var extra = {"DI": {"x": 0, "y": 0}, "reverse": false, "feint": false, "prediction": -1}
	if ctx.fighter_extra:
		extra.merge(ctx.fighter_extra.get_extra())
	return {"action": action, "data": data, "extra": extra}

static func _dup(pair):
	return pair.duplicate(true)

static func _all_pairs(names):
	var out = []
	for a in names:
		for b in names:
			out.append([a, b])
	return out
