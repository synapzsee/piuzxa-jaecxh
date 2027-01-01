# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Node

# Drives the AI-controlled fighter(s) in one live singleplayer game. Added as a child
# of the Game by GameHooksExt, so it's freed with the game.
#
# Turn plumbing: every turn the UI activates both players' action panels
# (UILayer.on_player_actionable). For each fighter the AI controls, we let its panel
# finish activating, ask the brain for a move, and submit through the panel's own
# lock-in path (ActionButtons.on_action_submitted), exactly as the game does for the
# training dummy. That keeps replays, undo and the turn flow identical to a human
# lock-in.
#
# The AI's panel stays visible, like an online opponent's: grayed out, showing its
# last move, and clickable so the human can preview what the AI *could* do. Its lock-in
# is disabled so the human can't submit for the AI.
#
# A directly submitted move never reaches the ghost preview (which only uses clicked
# moves).

const Log = preload("res://pzx/yomih/Log.gd")
const Settings = preload("res://pzx/yomih/Settings.gd")
const LegalMoves = preload("res://pzx/yomih/LegalMoves.gd")
const GreedyBrain = preload("res://pzx/yomih/GreedyBrain.gd")
const MatrixBrain = preload("res://pzx/yomih/MatrixBrain.gd")
const MoveCatalog = preload("res://pzx/yomih/MoveCatalog.gd")
const Evaluator = preload("res://pzx/yomih/Evaluator.gd")
const OpponentModel = preload("res://pzx/yomih/OpponentModel.gd")
const Difficulty = preload("res://pzx/yomih/Difficulty.gd")
const RangeModel = preload("res://pzx/yomih/RangeModel.gd")
const PunishModel = preload("res://pzx/yomih/PunishModel.gd")
const Simulator = preload("res://pzx/yomih/Simulator.gd")
const Verifier = preload("res://pzx/yomih/Verifier.gd")
const Diagnose = preload("res://pzx/yomih/Diagnose.gd")
const MatchLog = preload("res://pzx/yomih/MatchLog.gd")
const ModMain = preload("res://pzx/yomih/ModMain.gd")
const Uploader = preload("res://pzx/yomih/Uploader.gd")
const ThinkingIndicator = preload("res://pzx/yomih/ThinkingIndicator.gd")
const CRASH_CHECKED_META = "yomih_ai_crash_checked"
const LEARNED_META = "yomih_ai_learned"

# Frames to wait after a panel activates before submitting; activate() yields a
# frame before it finishes setting up.
const SETTLE_FRAMES = 2
# Same tint the game uses for the opponent's panel online (ActionButtons.activate).
const AI_PANEL_TINT = Color("b3b3b3")
const LAB_META = "yomih_ai_lab"

var game = null
var controlled_ids = []

# Lab habit bot (brain kind "habit"): in these situations it plays this kind of move
# 70% of the time (MatrixBrain.HABIT_RATE), to check the opponent model catches habits.
const HABIT_BOT = {"far": "jump", "close": "attack", "comboed": "di_away", "wakeup": "hold"}
var brains = {}           # id -> brain
var proxies = {}          # id -> true: another AI mod decides for this fighter (lab head-to-head)
var proxy_stats = {"turns": 0, "held": 0}
var models = {}           # fighter id -> OpponentModel of that fighter (Phase 7)
var _pending_obs = {}     # fighter id -> [bucket, category] of its lock-in, until the turn plays
var catalogs = {}         # id -> MoveCatalog (both fighters: ours and the one we predict)
var sandbox = null        # isolated viewport for ghosts and private widgets
var range_model = null    # learned threat ranges (P1's; in the lab each brain has its own)
var punish_model = null   # learned value of a free action (likewise)
var simulator = null
var verifier = null
var turns_taken = 0
var recorder = null       # core/Recorder.gd: writes the match's review file (GameHooksExt)
var match_log = null      # recorder's MatchLog, for the AI's own lines (null = off, or a lab run)
# Undo (docs/REVIEW-2026-11-22-difficulty.md): fighter id -> {tick: the move it locked in
# there last}, kept across undo in the learned metadata. A turn whose tick is already in
# it is a retry: the player has seen that move and what came of it.
var _shown = {1: {}, 2: {}}
var _retry_tick = -1      # tick of the turn being retried (its human lock-in isn't a habit)
var _log_eval = null      # Evaluator with default weights: the turn-start terms in match logs
# Randomized trials: what the lab can't measure (play against humans) is measured by
# drawing one value per match and comparing results in the reports (start.trial). Kept
# across undo with the rest of `learned`; never in lab runs.
const TRIAL_ARMS = {} # none running (v0.4.0-0.4.2 tried pop_confidence 0.3/0.5/0.8: 0.5 won)
var _trial = {}
var _frame_usec = 0       # when this frame's _process began (frame times while thinking, for logs)
var _budget_usec = 0      # thinking per frame, all brains together (_adapt_budget)
var _frame_ema = 0.0      # recent frame time while thinking (usec)
var _adapt_next = false   # whether the frame that just ended can steer the budget
# Population model context: tick -> {fighter id: category of its lock-in}, kept across
# undo in the learned metadata (a replayed tick drops the abandoned line after it).
var _turn_cats = {}
var _pending_cats = {}    # {"t": tick, id: category} until the turn plays

var _pending = {}         # id -> frame when its panel was first seen active this turn
var _handled_tick = {}    # id -> game tick we started thinking on (or submitted)
var _thinking = {}        # id -> {started, deadline}
var _indicators = {}      # id -> ThinkingIndicator ("thinking..." while it hasn't locked in)
var _proxy_turns = {}     # proxy id -> {started, tick} while waiting to lock in
var _reported_mismatches = {}

# Frame-time accounting while thinking (logs): the game's physics callbacks, timed from
# the first to the last of them each physics tick, and drawing (includes the vsync wait).
class PhysicsClock extends Node:
	var start = null # the clock that runs first; null on that one
	var begin = 0
	var usec = 0
	var idle_begin = 0
	var idle_usec = 0 # every node's _process, ours (brain.step) included
	func _physics_process(_delta):
		if start == null:
			begin = OS.get_ticks_usec()
		else:
			start.usec += OS.get_ticks_usec() - start.begin
	func _process(_delta):
		if start == null:
			idle_begin = OS.get_ticks_usec()
		else:
			start.idle_usec += OS.get_ticks_usec() - start.idle_begin

var _phys_first = null
var _draw_begin = 0
var _draw_usec = 0

func _on_pre_draw():
	_draw_begin = OS.get_ticks_usec()

func _on_post_draw():
	_draw_usec += OS.get_ticks_usec() - _draw_begin

func setup(game_, match_data):
	game = game_
	name = "YomihAIController"
	_phys_first = PhysicsClock.new()
	_phys_first.process_priority = -1000000
	add_child(_phys_first)
	var last = PhysicsClock.new()
	last.start = _phys_first
	last.process_priority = 1000000
	add_child(last)
	VisualServer.connect("frame_pre_draw", self, "_on_pre_draw")
	VisualServer.connect("frame_post_draw", self, "_on_post_draw")
	for id in [1, 2]:
		if Settings.controls_player(id) and not game.get_player(id).dummy: # dummy: the game plays it
			controlled_ids.append(id)
	var seed_value = hash(str(match_data.get("seed", 0)) + str(OS.get_ticks_usec()))
	sandbox = _make_sandbox()
	add_child(sandbox)
	simulator = Simulator.new()
	add_child(simulator)
	simulator.setup(game, sandbox)
	simulator.copy_unregistered = Settings.get_bool("copy_unregistered")
	var started = OS.get_ticks_usec()
	for id in [1, 2]:
		var catalog = MoveCatalog.new()
		add_child(catalog)
		catalog.setup(game.get_player(id), sandbox)
		catalogs[id] = catalog
	Log.debug("Move catalogs built in %.0f ms (P1 %d moves with data, P2 %d)" % [
		(OS.get_ticks_usec() - started) / 1000.0, catalogs[1]._entries.size(), catalogs[2]._entries.size()])
	# Each brain gets its own ghost (index = player id) so paused simulations of two
	# brains never share one; the verifier uses ghost 0.
	var kinds = []
	# What the AI learns during a match (reach, punish values, habits). An undo restarts
	# the game in playback, which builds a new Controller: like the MatchLog, these live
	# in Engine metadata so the new one carries on with them. Replayed lock-ins are not
	# observed again (_live_blocked). A new match, or a replay of another one, starts fresh.
	var learned = Engine.get_meta(LEARNED_META) if Engine.has_meta(LEARNED_META) else null
	if learned == null or not ReplayManager.playback or learned.match_seed != match_data.get("seed", 0):
		# Reach and punish values: one model for both brains (the simulations are the same
		# physics), except in the lab, where an A/B baseline sharing them would learn from
		# the test brain's searches.
		var reach = RangeModel.new()
		var punish = PunishModel.new()
		var own = _lab() != null
		learned = {"match_seed": match_data.get("seed", 0),
			"reach": {1: reach, 2: RangeModel.new() if own else reach},
			"punish": {1: punish, 2: PunishModel.new() if own else punish},
			"habits": {1: OpponentModel.new(), 2: OpponentModel.new()}, "history": {1: {}, 2: {}},
			"shown": {1: {}, 2: {}}, "turn_cats": {}, "trial": _draw_trial()}
		Engine.set_meta(LEARNED_META, learned)
	range_model = learned.reach[1]
	punish_model = learned.punish[1]
	_trial = learned.get("trial", {})
	_shown = learned.shown
	_turn_cats = learned.turn_cats
	_log_eval = Evaluator.new({})
	_log_eval.range_model = range_model
	_log_eval.punish_model = punish_model
	if Settings.get_bool("opponent_model"):
		models = learned.habits
	for id in controlled_ids:
		var kind = str(Settings.get_value("brain_p%d" % id))
		if kind == "general_ai":
			# Lab head-to-head: General AI (AxNoodle's AI Opponent mod) plays this fighter.
			# It swaps its own move in when the fighter locks in (its action_selected
			# hook), so all we do is lock in; see _update_proxies.
			proxies[id] = true
			kinds.append("P%d=general_ai (proxy)" % id)
			continue
		var evaluator = Evaluator.new()
		evaluator.set_weights(Settings.get_value("weights_p%d" % id))
		evaluator.range_model = learned.reach[id]
		evaluator.punish_model = learned.punish[id]
		if kind == "greedy":
			brains[id] = GreedyBrain.new(seed_value + id, simulator, catalogs, id, evaluator)
			brains[id].track_terms = Settings.get_bool("track_terms")
		else:
			# "matrix" = the default brain. For A/B tests: "matrix1" = no lookahead (the
			# Phase 5 brain); "matrix_lead" = matrix plus lead aims (Phase 6c, off by
			# default: in the lab the leads almost never beat the plain aim);
			# "matrix_nomodel" = no opponent model (Phase 7); "habit" = lab habit bot
			# (plays set habits, see HABIT_BOT, no model).
			if not kind in ["matrix1", "matrix_lead", "matrix_nomodel", "habit", "matrix_slow", "matrix_nopunish", "matrix_nooracle", "matrix_fulloracle", "matrix_pre1", "matrix_oldfallback", "matrix_shortstuck", "matrix_opptime"]:
				kind = "matrix"
			brains[id] = MatrixBrain.new(seed_value + id, simulator, catalogs, id, evaluator)
			brains[id].lookahead = kind != "matrix1"
			brains[id].history = learned.history[id] # how its moves usually screen (MatrixBrain)
			brains[id].opp_char = MatchLog.char_name(match_data, 3 - id) # the population model's character
			for key in _trial:
				brains[id].set(key, _trial[key])
			# "matrix_nopunish" = lookahead without punish nodes (before 2026-09-29).
			brains[id].punish_lookahead = kind != "matrix_nopunish"
			brains[id].lead_aims = kind == "matrix_lead"
			if not kind in ["matrix_nomodel", "habit"]:
				brains[id].opponent_model = models.get(3 - id)
			if kind == "habit":
				brains[id].habits = HABIT_BOT.duplicate()
			# "matrix_slow" = before the throughput changes (A/B baseline): full
			# screening, no hurry, no extra budget after the opponent locks in.
			brains[id].staged_screening = kind != "matrix_slow"
			brains[id].exploit_check = Settings.get_bool("exploit_check")
			brains[id].stage_report = Settings.get_bool("stage_report")
			brains[id].super_probe = Settings.get_bool("super_probe")
			Difficulty.apply(brains[id], evaluator, Settings.get_for(id, "difficulty"), Settings.get_for(id, "personality"))
			if "super_bonus" in brains[id]:
				brains[id].super_bonus = Settings.get_float("super_use")
			# The population model describes humans; an AI opponent doesn't play like one
			# (a lab level override can still turn it on, to test the code path).
			if (3 - id) in controlled_ids or proxies.has(3 - id):
				brains[id].population = false
			# Against a human, Normal and up keep thinking while the human is still deciding,
			# up to the Thinking time slider, not just their level's cap: in v0.2.0 reports
			# humans locked in after the AI nearly every turn (median wait 0 s), and ~30% of
			# its turns ran out of thinking, which lost exchanges (37% won vs 69% with full
			# lookahead). Very Easy and Easy (the old 3 s Normal) keep their caps. "matrix_opptime" (lab) thinks as if the opponent
			# always took the whole slider.
			brains[id].use_slider_time = kind == "matrix_opptime" or (Settings.get_bool("use_opponent_time") 					and int(Settings.get_for(id, "difficulty")) >= Settings.DIFFICULTY_OPTIONS.find("Normal") and not (3 - id) in controlled_ids)
			if kind == "matrix_nooracle": # before the double oracle (A/B baseline)
				brains[id].oracle_rounds = 0
			# "matrix_fulloracle" = the double oracle before it was pruned (A/B baseline).
			brains[id].fast_oracle = kind != "matrix_fulloracle"
			# "matrix_pre1" = before the 2026-09-30 solver fixes (A/B baseline).
			if kind == "matrix_pre1":
				brains[id].solver_fixes = false
				evaluator.win = Evaluator.WIN_PRE1
			# "matrix_oldfallback" = before the 2026-11-13 safe fallback (A/B baseline).
			brains[id].safe_fallback = kind != "matrix_oldfallback"
			# "matrix_shortstuck" = a move still running at the simulation cap counts as
			# ending there, as before 2026-11-14 (A/B baseline).
			evaluator.full_recovery = kind != "matrix_shortstuck"
			# Lab weight overrides (A/B tests) come last so they win over the personality.
			evaluator.set_weights(Settings.get_value("weights_p%d" % id))
			# Lab level overrides (A/B tests): brain fields by name, e.g. {"extra_probes": 2}.
			var level = Settings.get_value("level_p%d" % id)
			if not level.empty():
				Log.info("P%d level overrides: %s" % [id, JSON.print(level)])
			for key in level:
				if key == "habits":
					if not level[key]:
						brains[id].opponent_model = null
				elif typeof(level[key]) == TYPE_REAL and level[key] == floor(level[key]):
					brains[id].set(key, int(level[key])) # JSON numbers arrive as floats
				else:
					brains[id].set(key, level[key])
			if brains[id].get("old_projectile_owner"):
				simulator.old_owner_side = id
			if brains[id].look_depth <= 0:
				brains[id].lookahead = false
			if brains[id].old_reach: # lab only, where each brain has its own RangeModel
				learned.reach[id].windowed = true
			if brains[id].lookahead:
				# Lookahead ghost k is pool index id + 2k (see MatrixBrain._ghost_at);
				# levels 0..depth-1 need catalogs, and the deepest continuations one more
				# ghost. Only as deep as this level looks: Easy and Normal (depth 1) built
				# two ghost games and four catalogs they never used, every match and undo.
				for k in range(brains[id].look_depth):
					brains[id].look_catalogs.append(_look_catalogs(simulator.ghost(id + 2 * k)))
				simulator.ghost(id + 2 * brains[id].look_depth)
		brains[id].range_model = learned.reach[id]
		var weights = Settings.get_value("weights_p%d" % id)
		kinds.append("P%d=%s %s/%s%s" % [id, kind,
			Settings.DIFFICULTY_OPTIONS[int(clamp(Settings.get_for(id, "difficulty"), 0, Settings.DIFFICULTY_OPTIONS.size() - 1))],
			Settings.PERSONALITY_OPTIONS[int(clamp(Settings.get_for(id, "personality"), 0, Settings.PERSONALITY_OPTIONS.size() - 1))],
			(" weights " + JSON.print(weights)) if weights is Dictionary and not weights.empty() else ""])
	Log.info("Brains: " + PoolStringArray(kinds).join(", "))
	for id in [1, 2]:
		var mod = MatchLog.char_mod(game.get_player(id))
		if not mod.empty():
			Log.info("P%d %s is from mod %s" % [id, MatchLog.char_name(match_data, id), to_json(mod)])
	_report_previous_crash() # before this match's review file becomes the newest
	_open_match_log(match_data)
	if Settings.get_bool("verify_sim"):
		verifier = Verifier.new(simulator)
		verifier.deep = _lab() != null and Settings.get_bool("debug_logging") # lab -DebugLog
	if Settings.get_bool("diagnose"):
		simulator.diagnose = Diagnose.new(sandbox)
	var message = "Controller ready: controlling %s, verify=%s, seed=%d" % [
		str(controlled_ids), verifier != null, seed_value]
	if ReplayManager.playback:
		Log.debug(message)
	else:
		Log.info(message)

# A new match starts a review file; an undo (the game restarts in playback) keeps
# writing to the match's open one. Lab runs don't write any (they'd push the player's
# own matches out of the kept 50).
func _draw_trial() -> Dictionary:
	if _lab() != null or not Settings.get_bool("trials"):
		return {}
	var rng = RandomNumberGenerator.new()
	rng.randomize()
	var out = {}
	for key in TRIAL_ARMS:
		out[key] = TRIAL_ARMS[key][rng.randi() % TRIAL_ARMS[key].size()]
	return out

func _open_match_log(match_data):
	if recorder == null or brains.empty():
		return
	recorder.terms_source = self
	var ai = {}
	for id in brains:
		ai[str(id)] = {
			"difficulty": Settings.DIFFICULTY_OPTIONS[int(clamp(Settings.get_for(id, "difficulty"), 0, Settings.DIFFICULTY_OPTIONS.size() - 1))],
			"personality": Settings.PERSONALITY_OPTIONS[int(clamp(Settings.get_for(id, "personality"), 0, Settings.PERSONALITY_OPTIONS.size() - 1))],
			"brain": str(Settings.get_value("brain_p%d" % id)),
		}
		for key in ["weights", "level"]: # lab A/B overrides, so a log tells the arms apart
			var v = Settings.get_value("%s_p%d" % [key, id])
			if v is Dictionary and not v.empty():
				ai[str(id)][key] = v
	var start = {"mode": "ai", "ai": ai,
		"settings": {"think_time": Settings.get_float("think_time"), "frame_budget_ms": Settings.get_float("frame_budget_ms"),
			"think_fps": Settings.get_float("think_fps"), "vsync": OS.vsync_enabled, "refresh": OS.get_screen_refresh_rate(), "target_fps": Engine.target_fps,
			"opponent_model": Settings.get_bool("opponent_model")}}
	if not _trial.empty():
		start.trial = _trial
	recorder.open(game, match_data, start)
	match_log = recorder.match_log

# Lookahead generates moves for a simulated position, so it needs move catalogs bound
# to that brain's ghost fighters (the ghost is reused all match, so the binding holds).
# Built now, during match setup, rather than mid-game.
func _look_catalogs(g) -> Dictionary:
	var out = {}
	for pid in [1, 2]:
		var catalog = MoveCatalog.new()
		add_child(catalog)
		catalog.setup(g.get_player(pid), sandbox)
		out[pid] = catalog
	return out

# Everything hidden the AI uses (ghost games, private move-data widgets) lives in its
# own viewport, like the game's preview ghosts do. Otherwise each ghost's Camera2D
# (marked current in Game.tscn) takes over the main view, and 2D sounds from simulated
# moves play out loud. This viewport never renders, hears nothing and takes no input.
func _make_sandbox() -> Viewport:
	var v = Viewport.new()
	v.name = "YomihAISandbox"
	v.size = Vector2(4, 4)
	v.usage = Viewport.USAGE_2D
	v.disable_3d = true
	v.render_target_update_mode = Viewport.UPDATE_DISABLED
	v.audio_listener_enable_2d = false
	v.audio_listener_enable_3d = false
	v.gui_disable_input = true
	v.handle_input_locally = true
	return v

# Debug: audio players currently playing inside the sandbox. 2D players there are
# inaudible (no listener); plain AudioStreamPlayers would still be heard.
func sandbox_audio_report() -> String:
	var counts = {"2d": 0, "global": 0}
	var stack = [sandbox]
	while not stack.empty():
		var node = stack.pop_back()
		if node is AudioStreamPlayer2D and node.playing:
			counts["2d"] += 1
		elif node is AudioStreamPlayer and node.playing:
			counts.global += 1
		for child in node.get_children():
			stack.append(child)
	return "sandbox audio playing: %d positional (silent), %d global (audible)" % [counts["2d"], counts.global]

# The "thinking..." badge of each fighter we control: shown from the turn's start until
# its lock-in, in a layer of its own above the game's UI.
func _update_indicators():
	var live = is_instance_valid(game) and not game.game_finished and not ReplayManager.playback
	for id in controlled_ids:
		var panel = Network.action_button_panels.get(id)
		var show = live and _thinking.has(id) and is_instance_valid(panel)
		if not _indicators.has(id):
			if not show:
				continue
			var layer = CanvasLayer.new()
			layer.layer = 100
			add_child(layer)
			var indicator = ThinkingIndicator.new()
			indicator.side = id
			layer.add_child(indicator)
			_indicators[id] = indicator
		_indicators[id].visible = show
		if show:
			_indicators[id].place(panel)

# Panels are reused across matches; don't leave them tinted if the next match has no AI.
func _exit_tree():
	for id in brains:
		brains[id].settle()
	for id in controlled_ids:
		var panel = Network.action_button_panels.get(id)
		if is_instance_valid(panel):
			panel.modulate = Color.white

# Called from GameHooksExt when the player undoes: the same tick may need a new move.
func on_undo():
	_pending.clear()
	_handled_tick.clear()
	_thinking.clear()
	_proxy_turns.clear()
	_pending_obs.clear()
	_pending_cats.clear()
	simulator.invalidate()
	if verifier:
		verifier.clear()

# GameHooks.player_acted on the live game. Once both fighters have locked in, the
# verifier predicts the turn (reading the human's move is fine here: it's already
# locked in and only used to check the simulator, never to decide).
func on_player_acted(player, action):
	if _live_blocked():
		return
	# A retried turn's lock-in answers the move the player saw, so it isn't a habit.
	var retry = game.current_tick == _retry_tick
	if action != "Undo" and action != "Forfeit" and not game.forfeit:
		_pending_cats["t"] = game.current_tick
		_pending_cats[player.id] = OpponentModel.category(game, player, action, player.queued_extra)
	if not models.empty() and not game.forfeit and action != "Undo" and action != "Forfeit" and not retry:
		# Filed only once the turn plays (on_live_post_tick): no brain may learn the
		# move it is answering right now.
		_pending_obs[player.id] = [OpponentModel.bucket(game, player),
			OpponentModel.category(game, player, action, player.queued_extra), action, _prev_category(player.id)]
	if verifier == null:
		return
	var p1 = game.p1
	var p2 = game.p2
	if p1.queued_action == null or p2.queued_action == null:
		return
	for queued in [p1.queued_action, p2.queued_action]:
		if queued == "Undo" or queued == "Forfeit":
			return
	verifier.predict(game)

# GameHooks.post_tick on the live game.
func on_live_post_tick():
	if not _pending_cats.empty():
		var t = _pending_cats.t
		for tick in _turn_cats.keys():
			if tick > t:
				_turn_cats.erase(tick) # an undo's abandoned line
		_pending_cats.erase("t")
		_turn_cats[t] = _pending_cats
		_pending_cats = {}
	if not _pending_obs.empty():
		for fid in _pending_obs:
			var obs = _pending_obs[fid]
			models[fid].observe(obs[0], obs[1], obs[2], obs[3])
			if Settings.get_bool("debug_logging"):
				Log.debug("Tick %d P%d played %s in %s" % [game.current_tick, fid, obs[1], obs[0]])
		_pending_obs.clear()
	if verifier:
		verifier.check(game)
	var lab = _lab()
	if lab:
		lab.on_live_tick(self)

func on_game_ended(winner):
	if verifier:
		Log.info("Simulation check: " + verifier.summary())
	var lab = _lab()
	if lab:
		lab.on_match_ended(self, winner)

# Once per launch, at the first AI match (Mod Options settings are readable by then):
# if the previous session ran this version and never quit normally, it most likely
# crashed. Its log and the game's own log for it (engine/script errors, any crash
# backtrace) go out as a crash report, plus the newest review file if it played a match.
func _report_previous_crash():
	if Engine.has_meta(CRASH_CHECKED_META) or _lab() != null or ReplayManager.playback:
		return
	Engine.set_meta(CRASH_CHECKED_META, true)
	var file = File.new()
	if file.open(Log.PREV_PATH, File.READ) != OK:
		return
	var text = file.get_as_text()
	file.close()
	if text.find("YOMIH AI v%s," % ModMain.VERSION) < 0 or text.strip_edges().ends_with(Log.SESSION_ENDED):
		return
	var files = [Log.PREV_PATH, Log.previous_godot_log()]
	if text.find("Match started") >= 0:
		files.append(MatchLog.newest())
	Uploader.send(get_tree(), "crash", files)

func _live_blocked():
	return ReplayManager.playback or ReplayManager.resimulating or game.game_finished

func _lab():
	if Engine.has_meta(LAB_META):
		var lab = Engine.get_meta(LAB_META)
		if is_instance_valid(lab):
			return lab
	return null

func _process(_delta):
	_update_indicators()
	if not is_instance_valid(game) or game.game_finished:
		return
	if ReplayManager.playback or ReplayManager.resimulating:
		return
	var frame_start = OS.get_ticks_usec()
	_adapt_budget(frame_start - _frame_usec if _adapt_next and _frame_usec > 0 else 0)
	_adapt_next = false
	# frames: [count, wall usec, usec in brain.step, longest frame, longest step, physics usec, draw usec]
	# (logged as [count, mean frame ms, mean step ms, longest frame ms, longest step ms,
	# budget ms at the end, mean physics ms, mean draw ms])
	for id in _thinking:
		var fr = _thinking[id].frames
		if _frame_usec > 0 and fr[0] > 0:
			fr[1] += frame_start - _frame_usec
			fr[3] = max(fr[3], frame_start - _frame_usec)
			fr[5] += _phys_first.usec
			fr[6] += _draw_usec
			fr[7] += _phys_first.idle_usec
	_phys_first.usec = 0
	_phys_first.idle_usec = 0
	_draw_usec = 0
	_frame_usec = frame_start
	for id in controlled_ids:
		_update_player(id)
	if not _proxy_turns.empty():
		_update_proxies()
	if not _thinking.empty():
		_think()

func _update_player(id):
	var fighter = game.get_player(id)
	var panel = Network.action_button_panels.get(id)
	if fighter == null or not is_instance_valid(panel):
		return
	if fighter.dummy:
		return
	_lock_panel(panel)
	if not fighter.state_interruptable or not panel.active:
		_pending.erase(id)
		return
	if _handled_tick.get(id) == game.current_tick:
		return

	var frame = Engine.get_idle_frames()
	if not _pending.has(id):
		_pending[id] = frame
		return
	if frame - _pending[id] < SETTLE_FRAMES:
		return
	_pending.erase(id)
	_start_turn(id, fighter, panel)

var _lab_turn_tick = -1
var _catalog_turn_tick = -1

# Starts thinking for fighter `id`; _think() finishes the turn over the next frames.
func _start_turn(id, fighter, panel):
	var setup_start = OS.get_ticks_usec()
	var lab = _lab()
	simulator.invalidate() # the live game moved on since any earlier restore
	if _catalog_turn_tick != game.current_tick:
		# Once per turn, for both fighters, before anything reads their extras.
		_catalog_turn_tick = game.current_tick
		for cid in catalogs:
			Log.trace("turn %d: catalog %d begin_turn" % [game.current_tick, cid])
			catalogs[cid].begin_turn()
		Log.crumb("turn %d: catalogs reset" % game.current_tick)
	if lab and _lab_turn_tick != game.current_tick:
		_lab_turn_tick = game.current_tick
		turns_taken += 1
		lab.on_turn(self)
		if not is_instance_valid(game) or game.game_finished:
			return

	_handled_tick[id] = game.current_tick
	if proxies.has(id):
		_proxy_turns[id] = {"started": OS.get_ticks_usec(), "tick": game.current_tick, "legal": 0}
		return
	if simulator.diagnose:
		for bid in brains:
			Log.info("Last sim of P%d brain (ghost %d): %s" % [bid, brains[bid].ghost_index, brains[bid].last_sim])
		simulator.diagnose.scan_game(game, "live", true)
		simulator.diagnose.scan(Global, "Global", true)
	if Settings.get_bool("debug_logging"):
		Log.debug("Tick %d P%d turn start: %d fps before thinking" % [game.current_tick, id, Engine.get_frames_per_second()])
	Log.crumb("P%d legal" % id)
	var legal = legal_actions(id)
	Log.crumb("P%d checks" % id)
	_check_against_panel(id, fighter, legal, panel)
	_check_extras_against_panel(id, panel)
	var now = OS.get_ticks_usec()
	Log.crumb("P%d missing states" % id)
	var missing = simulator.missing_states()
	if not missing.empty():
		# Simulating now would crash the game (Simulator.missing_states): hold this turn.
		Log.warn("Tick %d P%d: ghosts lack live state %s; holding without thinking" % [game.current_tick, id, str(missing)])
		_submit(id, {"action": "Continue", "data": null, "extra": catalogs[id].extra_for("Continue")},
			{"tick": game.current_tick, "started": now, "legal": legal.size()}, "hold: ghosts lack %s" % str(missing))
		return
	_thinking[id] = {
		"started": now,
		"frames": [0, 0, 0, 0, 0, 0, 0, 0],
		# While they're deciding (a human opponent's time costs nobody anything)...
		"deadline": now + int(_think_time(id, not brains[id].get("use_slider_time")) * 1000000.0),
		# ...but done early, it holds its lock-in no longer than its own cap: a player
		# waiting for the AI to lock in first shouldn't wait for the whole slider.
		"cap_deadline": now + int(_think_time(id) * 1000000.0),
		# A work target (brain.sims_target) ignores the deadlines until the work is done,
		# up to this safety cap so a very heavy character can't stall the game.
		"safety": now + int(Settings.get_float("complete_think_cap") * 1000000.0),
		"tick": game.current_tick,
		"legal": legal.size(),
		"snap": {1: _snap(game.p1), 2: _snap(game.p2)}, # see _submit's unusable-move warning
	}
	Log.crumb("P%d snapped" % id)
	var shown = _shown[id].get(game.current_tick, "")
	if shown != "":
		_retry_tick = game.current_tick
	if "retry_shown" in brains[id]:
		brains[id].retry_shown = shown
		var tried = _turn_cats.get(game.current_tick, {}) # the try they undid
		brains[id].retry_cats = [tried.get(3 - id, ""), tried.get(id, "")] if shown != "" and tried.has(3 - id) and tried.has(id) else []
		# Last turn's categories ("start" on the first, "-" if a fighter didn't lock in).
		brains[id].prev_mine = _prev_category(id)
		brains[id].prev_theirs = _prev_category(3 - id)
	Log.crumb("P%d brain.begin" % id)
	var begin_start = OS.get_ticks_usec()
	brains[id].begin(id, legal, legal_actions(3 - id))
	Log.crumb("P%d brain.begin done" % id)
	_thinking[id]["setup_ms"] = [int((begin_start - setup_start) / 1000), int((OS.get_ticks_usec() - begin_start) / 1000)] # turn setup, brain.begin

# Seconds brain `id` may think: the Thinking time slider, capped by its difficulty.
# Max thinks until its analysis is complete (think_to_completion), with only a safety
# cap (Settings complete_think_cap) so a very heavy character can't stall the game.
# own_cap false: the slider only, for a brain using the opponent's thinking time.
func _think_time(id, own_cap = true) -> float:
	var brain = brains.get(id)
	if brain != null and brain.get("think_to_completion"):
		return min(Settings.get_float("complete_think_cap"), brain.think_cap)
	var t = Settings.get_float("think_time")
	if own_cap and brain != null and brain.get("think_cap") != null:
		t = min(t, brain.think_cap)
	return t

# Proxy fighters lock in once the other fighter has (or can't act this turn), so our
# brain gets its normal thinking time, as against a human; think_time at most. The
# proxy AI's hook then replaces the held move with its own choice.
func _update_proxies():
	var now = OS.get_ticks_usec()
	for id in _proxy_turns.keys():
		var info = _proxy_turns[id]
		var other = game.get_player(3 - id)
		var other_done = other.queued_action != null or not other.state_interruptable
		if not other_done and now - info.started < int(Settings.get_float("think_time") * 1000000.0):
			continue
		_proxy_turns.erase(id)
		_submit(id, {"action": "Continue", "data": null, "extra": catalogs[id].extra_for("Continue")}, info, "proxy lock-in")
		var fighter = game.get_player(id)
		proxy_stats.turns += 1
		if fighter.queued_action == "Continue":
			proxy_stats.held += 1
		Log.debug("Tick %d P%d proxy AI chose %s data=%s" % [game.current_tick, id, str(fighter.queued_action), str(fighter.queued_data)])

# The per-frame thinking budget. Fixed (frame_budget_ms) unless think_fps is set: then
# it grows while frames stay faster than think_fps and shrinks when they fall behind,
# never below frame_budget_ms. A player who set frame_budget_ms below the default asked
# for smoothness: fixed for them. Player reports (v0.3.x): frames took a median 28 ms while
# the AI thought with 12 ms of them, and with vsync a frame that misses a refresh waits
# for the next one, so a fixed 12 ms left much of each frame idle (the brain got 47% of
# wall time). Frames the budget was boosted in (opponent locked in) or slowed by a
# turn start don't steer it.
func _adapt_budget(frame_usec):
	var least = int(Settings.get_float("frame_budget_ms") * 1000.0)
	var fps = Settings.get_float("think_fps")
	if fps <= 0.0 or least < int(Settings.DEFAULTS.frame_budget_ms * 1000):
		_budget_usec = least
		return
	var target = 1000000.0 / fps
	_budget_usec = max(_budget_usec, least)
	if frame_usec <= 0 or frame_usec > 3 * target:
		return
	_frame_ema = frame_usec if _frame_ema <= 0.0 else 0.8 * _frame_ema + 0.2 * frame_usec
	if _frame_ema < 0.95 * target:
		_budget_usec += 500
	elif _frame_ema > 1.05 * target:
		_budget_usec -= 1000
	_budget_usec = int(clamp(_budget_usec, least, max(least, 0.9 * target)))

# Gives each brain a fixed share of this frame's budget (12 ms by default, leaving the
# rest of a 60 fps frame to the game, which does little while waiting for input);
# submits when a brain is done or out of time. The share is fixed per brain, not split
# among those still thinking: otherwise in AI vs AI a brain that thinks longer (e.g.
# lookahead) also starves the other one, which skewed A/B tests.
func _think():
	var share = _budget_usec / max(brains.size(), 1)
	var base = int(Settings.get_float("frame_budget_ms") * 1000.0) / max(brains.size(), 1) # boosts scale this, not the adaptive share
	var now = OS.get_ticks_usec()
	var boosted = false
	for id in _thinking.keys():
		var info = _thinking[id]
		# The AI thinks while the opponent does. Once the opponent has locked in, it
		# finishes within a short grace period so nobody waits on it, but it may take up
		# to essential_grace to finish its essential thinking (a player who locks in
		# fast shouldn't get a half-considered answer). Never past think_time.
		# Max (think_to_completion) doesn't cut its thinking short when they lock in: it
		# locks in once its analysis is done, like a careful player (the opponent could
		# keep deciding meanwhile, so waiting costs them nothing).
		if not info.get("opponent_ready", false) and game.get_player(3 - id).queued_action != null:
			info["opponent_ready"] = true
			info["ready_at"] = now # the review file reports how long they then waited on us
			var other = game.get_player(3 - id)
			if not other.queued_action in ["Undo", "Forfeit"] and brains[id].has_method("focus") and brains[id].focus({"action": other.queued_action, "data": other.queued_data, "extra": other.queued_extra}):
				info["focused"] = true # a second pass: done when it is (up to `safety`)
				info.erase("done")
			elif brains[id].get("sims_target"):
				pass # works to its target, then locks in (below)
			elif not brains[id].get("think_to_completion"):
				if brains[id].get("staged_screening"):
					brains[id].hurry()
				info["essential_deadline"] = min(info.deadline, now + int(Settings.get_float("essential_grace") * 1000000.0))
				info.deadline = min(info.deadline, now + int(Settings.get_float("ready_grace") * 1000000.0))
		var brain = brains[id]
		Log.trace("P%d step" % id)
		# The opponent is waiting on us: nothing is moving on screen, so more of each
		# frame goes to finishing the thought (Settings locked_budget_factor; 23% of the
		# AI's thinking time in v0.3.x reports came after the player locked in).
		var budget = share
		if info.get("opponent_ready", false) and brain.get("think_to_completion"):
			# Max finishes its thought while they wait: answer sooner, at a lower frame
			# rate on a paused screen (Settings complete_budget_factor).
			budget = max(share, int(base * Settings.get_float("complete_budget_factor")))
			boosted = true
		elif info.get("opponent_ready", false) and brain.get("staged_screening"):
			budget = max(share, int(base * Settings.get_float("locked_budget_factor")))
			boosted = true
		var step_start = OS.get_ticks_usec()
		var done = info.get("done", false) or brain.step(budget)
		info.frames[0] += 1
		info.frames[2] += OS.get_ticks_usec() - step_start
		info.frames[4] = max(info.frames[4], OS.get_ticks_usec() - step_start)
		Log.trace("P%d step done" % id)
		_adapt_next = not boosted and not info.get("done", false)
		var t = OS.get_ticks_usec()
		# Don't lock in before a human opponent does (up to the thinking deadline). A fast
		# lock-in is a tell: stunned with no burst coming, the brain finishes at once, and
		# players learned to block the burst only when it took a while (Workshop report).
		var human = not (3 - id) in controlled_ids and (_lab() == null or _lab().stand_in_human())
		if info.get("focused", false):
			if not done and t < info.safety:
				continue
		elif brain.get("sims_target"):
			# Work target: lock in once the target is met or the analysis complete, never on
			# a timer (a slow machine makes the player wait instead of weakening the AI), and
			# not before a human does. Done early, it keeps improving the answer while they
			# decide, until `deadline`; complete, it holds its lock-in until `cap_deadline`.
			var met = done or brain.work_done()
			var hold_until = min(info.deadline, info.cap_deadline) if done else info.deadline
			var waiting = human and not info.get("opponent_ready", false) and t < hold_until
			if t < info.safety and (not met or waiting):
				if done:
					info["done"] = true
				continue
		elif done and t < min(info.deadline, info.cap_deadline) and not info.get("opponent_ready", false) \
				and human:
			info["done"] = true
			continue
		elif not done and (t < info.deadline or (not brain.essential_done() and t < info.get("essential_deadline", 0))):
			continue
		_thinking.erase(id)
		var choice = brain.finish()
		var reasoning = brain.describe() # after finish(): it reports the final mix
		if Settings.get_bool("debug_logging"):
			reasoning += "; %d fps; %s" % [Engine.get_frames_per_second(), sandbox_audio_report()]
			Log.trace("P%d finish+submit" % id)
		var record = brain.record() if match_log and brain.has_method("record") else {}
		_submit(id, choice, info, reasoning, record)
		brain.settle()
		Log.crumb("P%d submitted" % id)

func _submit(id, choice, info, reasoning, record = null):
	var fighter = game.get_player(id)
	var panel = Network.action_button_panels.get(id)
	if not is_instance_valid(panel) or not fighter.state_interruptable or game.current_tick != info.tick:
		return # the turn moved on (undo, forfeit) while we were thinking
	# The game silently turns an unusable move into a forfeit (BaseChar.on_action_selected).
	var state = fighter.state_machine.get_state(choice.action)
	if state and not LegalMoves.usable_when_picked(fighter, state, choice.data, choice.extra):
		# The legal list said yes at turn start. Why not now? (126 holds in v0.2.0-v0.3.0
		# reports, all with modded characters; undos and lock-in order didn't explain them.)
		var why = "no data: %s; changed since turn start: %s" % [
			"usable" if state.is_usable() else "unusable", _snap_diff(info.get("snap", {}))]
		Log.warn("Tick %d P%d: chose unusable move %s; holding instead (%s)" % [game.current_tick, id, choice.action, why.left(600)])
		choice = {"action": "Continue", "data": null, "extra": catalogs[id].extra_for("Continue")}
	panel.on_action_submitted(choice.action, choice.data, choice.extra)
	_lock_panel(panel)
	_shown[id][game.current_tick] = choice.action
	Log.debug("Tick %d P%d [%s%s] %d legal -> %s data=%s extra=%s (thought %.0f ms: %s)" % [
		game.current_tick, id, fighter.current_state().state_name, " busy" if fighter.busy_interrupt else "",
		info.legal, choice.action, str(choice.data), str(choice.extra),
		(OS.get_ticks_usec() - info.started) / 1000.0, reasoning])
	if match_log and record != null:
		match_log.write({"e": "ai", "t": game.current_tick, "p": id, "state": fighter.current_state().state_name,
			"busy": fighter.busy_interrupt, "legal": info.legal, "move": choice.action,
			"data": MatchLog.plain(choice.data), "extra": MatchLog.plain(choice.extra),
			"ms": int((OS.get_ticks_usec() - info.started) / 1000), "brain": record,
			"wait_ms": int((OS.get_ticks_usec() - info.ready_at) / 1000) if info.has("ready_at") else 0,
			"target": brains[id].get("sims_target"), "setup_ms": info.get("setup_ms"), "frames": [info.frames[0], stepify(info.frames[1] / 1000.0 / max(info.frames[0] - 1, 1), 0.1),
				stepify(info.frames[2] / 1000.0 / max(info.frames[0], 1), 0.1),
				info.frames[3] / 1000, info.frames[4] / 1000, _budget_usec / 1000,
				stepify(info.frames[5] / 1000.0 / max(info.frames[0] - 1, 1), 0.1),
				stepify(info.frames[6] / 1000.0 / max(info.frames[0] - 1, 1), 0.1),
				stepify(info.frames[7] / 1000.0 / max(info.frames[0] - 1, 1), 0.1)]})

# Fighter `fid`'s category on the last turn before this one: "start" on the first turn,
# "-" if it didn't lock in then (the population model's context values).
func _prev_category(fid) -> String:
	var last = -1
	for tick in _turn_cats:
		if tick < game.current_tick and tick > last:
			last = tick
	return _turn_cats[last].get(fid, "-") if last >= 0 else "start"

# The evaluator's terms for the live turn start, P1's view, default weights (divide by
# Evaluator.DEFAULT_WEIGHTS to get the features back). For refitting the weights to how
# real matches go on; computed as the lab's PositionLog does.
func turn_terms() -> Dictionary:
	var ready = []
	for f in [game.p1, game.p2]:
		ready.append(Simulator._frames_left(f) if f.busy_interrupt else 0)
	var terms = _log_eval.terms(game, 1, {"ready": ready}, MatrixBrain.MAX_TICKS)
	terms.erase("hp")
	var out = {}
	for key in terms:
		if terms[key] != 0.0:
			out[key] = stepify(terms[key], 0.1)
	return out

# Both fighters' state variables (the game copies these into ghosts; mods add theirs).
func _snap(fighter) -> Dictionary:
	var out = {"state": fighter.current_state().state_name}
	for name in fighter.state_variables:
		var v = fighter.get(name)
		# plain() first: var2str serializes an object in full (host, game, ...) and crashes
		# the engine. Samuela Roto keeps her state node in a dictionary (state variable
		# Alpha): every match with her died on the AI's first turn in v0.3.1.
		out[name] = var2str(MatchLog.plain(v)) if v is Array or v is Dictionary else v
	return out

# "P2 supers_available 2->1, P1 state Wait->Roll" for what differs from the snapshots.
func _snap_diff(snaps) -> String:
	var parts = []
	for fid in snaps:
		var now = _snap(game.get_player(fid))
		for name in snaps[fid]:
			var a = snaps[fid][name]
			var b = now.get(name)
			if typeof(a) != typeof(b) or a != b:
				parts.append("P%d %s %s->%s" % [fid, name, str(a).left(40), str(b).left(40)])
	return PoolStringArray(parts).join(", ") if not parts.empty() else "nothing"

# Legal moves for fighter `id`, using the grounded/aerial input flags from our own
# private copy of the character's extra options (never the human's panel).
func legal_actions(id) -> Array:
	var extra = catalogs[id].extra_for("Continue")
	var fighter = game.get_player(id)
	var legal = LegalMoves.get_legal_actions(fighter, extra.get("input_grounded", false), extra.get("input_aerial", false))
	# Some mods give every character a move through their own panel button, outside the
	# character's action_cancels: ZaWarudo (134 times) and Dispel/Cycle* (62) were shown
	# but never considered in v0.2.0-v0.3.0 reports. Take a shown button if the fighter
	# has that state and the game would accept it ("Random", another mod's button, has
	# none). Only which buttons show is read, never their data or extras.
	# ponytail: root turn only; lookahead (MatrixBrain, ghosts have no panel) doesn't see them.
	var panel = Network.action_button_panels.get(id)
	if is_instance_valid(panel):
		for button in panel.buttons:
			if not is_instance_valid(button) or not button.visible or button.action_name in legal:
				continue
			var state = fighter.state_machine.get_state(button.action_name)
			if state != null and LegalMoves.usable_when_picked(fighter, state):
				catalogs[id].add_move(state)
				legal.append(button.action_name)
	# Moves a mod added to the live fighter mid-match can't be simulated, and once the
	# fighter is in one, no turn can be (Simulator.missing_states): never pick them.
	Log.crumb("P%d legal: ghost states" % id)
	var ghost_map = simulator.ghost().get_player(id).state_machine.states_map
	var out = []
	for action in legal:
		if ghost_map.has(action) or fighter.state_machine.get_state(action) == null:
			out.append(action)
	return out

# Panel-based context, used by the lab benchmark only (AI vs AI, no human panel).
# as_opponent strips move data and extras, which for a human would come from their
# own action panel and could reveal what they're setting up.
func turn_context(id, as_opponent = false) -> Dictionary:
	return panel_context(game, id, as_opponent)

static func panel_context(game, id, as_opponent = false) -> Dictionary:
	var fighter = game.get_player(id)
	var panel = Network.action_button_panels.get(id)
	var fighter_extra = panel.fighter_extra if is_instance_valid(panel) and not as_opponent else null
	var extra_flags = fighter_extra.get_extra() if fighter_extra else {}
	var legal = LegalMoves.get_legal_actions(fighter, extra_flags.get("input_grounded", false), extra_flags.get("input_aerial", false))
	var buttons = {}
	var needs_data = {}
	if is_instance_valid(panel):
		for button in panel.buttons:
			if not is_instance_valid(button):
				continue
			if button.data_node:
				needs_data[button.action_name] = true
			if not as_opponent:
				buttons[button.action_name] = button
	return {"fighter": fighter, "legal": legal, "buttons": buttons, "fighter_extra": fighter_extra, "needs_data": needs_data}

# Keeps the AI's panel viewable but not submittable. activate() resets locked_in and
# re-enables the lock-in button each turn, and clicking a move re-evaluates it via
# update_select_button(), so this is reapplied every frame (it's cheap).
func _lock_panel(panel):
	panel.modulate = AI_PANEL_TINT
	panel.locked_in = true
	var select_button = panel.get_node_or_null("%SelectButton")
	if select_button:
		select_button.disabled = true

# Validates our private extras (MoveCatalog.begin_turn) against the AI's own panel,
# which the game has just reset for this turn. Each distinct difference is logged once.
func _check_extras_against_panel(id, panel):
	if not is_instance_valid(panel) or panel.fighter_extra == null:
		return
	var theirs = panel.fighter_extra.get_extra()
	var ours = catalogs[id].extra_for("Continue")
	var diffs = []
	for key in theirs:
		# var2str: dictionaries (e.g. release_dir) compare by identity with !=.
		if var2str(ours.get(key)) != var2str(theirs[key]):
			diffs.append("%s: panel %s, ours %s" % [key, str(theirs[key]), str(ours.get(key))])
	if diffs.empty():
		return
	var key = "extras|" + PoolStringArray(diffs).join(";")
	if _reported_mismatches.has(key):
		return
	_reported_mismatches[key] = true
	Log.warn("Extras mismatch P%d tick %d: %s" % [id, game.current_tick, PoolStringArray(diffs).join(", ")])

# Validates LegalMoves against what the game's own panel shows. Any difference means
# our legality rules have drifted from the game's; each distinct one is logged once.
func _check_against_panel(id, fighter, legal, panel):
	var shown = [LegalMoves.CONTINUE]
	for button in panel.buttons:
		if is_instance_valid(button) and button != panel.continue_button and button.visible:
			shown.append(button.action_name)
	var missing = []
	var extra = []
	for action in shown:
		if not action in legal:
			missing.append(action)
	for action in legal:
		if not action in shown:
			extra.append(action)
	if missing.empty() and extra.empty():
		return
	var key = "%s|%s|%s" % [fighter.current_state().state_name, str(missing), str(extra)]
	if _reported_mismatches.has(key):
		return
	_reported_mismatches[key] = true
	Log.warn("Legality mismatch P%d tick %d in %s: panel shows but we don't %s; we allow but panel doesn't %s" % [
		id, game.current_tick, fighter.current_state().state_name, str(missing), str(extra)])
