extends Reference
# PZX decision core: perception -> world-model -> candidates -> scoring -> motor.
#
# This is the agent's "cognitive" core. It is general-purpose by construction:
# it never hardcodes a character, a move, or a roster. Everything it knows about
# a move is read from the game's own state data at match start (see movedb.gd),
# so mod/custom characters are understood the moment they appear.
#
# Motor path: submit through the real UI (Network.action_button_panels[id]
# .on_action_submitted) using the move's actual button data, with the fighter's
# on_action_selected as a fallback — the same code paths a human press flows
# through. Two guards make this safe:
#   - the action is re-checked for usability at submit time, because the game
#     converts an unusable action into a "Forfeit" (BaseChar.on_action_selected);
#   - submissions are retried each frame until the panel is active and accepts.
#
# Scoring blends three layers:
#   1. hand-built heuristics over the move's real properties (damage, startup,
#      reach, projectile, grab, super cost, true ActionType) + match context;
#   2. adapt.gd — a per-action online linear model (memorises specific moves);
#   3. neural.gd — an optional online MLP over move properties (generalises to
#      unseen characters/moves), toggleable from the menu.

const TAG := "PZX"

var engine = null
var cfg = null
var safety = null
var movedb = null
var adapt = null
var neural = null      # optional, toggle "neural"
var _styles = null     # playstyle profiles (styles.gd), lazily loaded
var hooks = null

var game = null
var last_tick := -1
var turn_player := 0
var pending := {}          # pid -> {"action": String, "data", "ts": int}
var last_action := {}      # pid -> String (last submitted move)
var last_action_ctx := {}  # pid -> Dictionary (context at submit time)
var last_move_props := {}  # pid -> Dictionary (move properties at submit time)
var props_by_name := {}    # action name -> props (merged across both fighters)
var opp_last_action := ""
var opp_last_ctx := {}
var match_version := ""
var logged_moves := false
var logged_submits := 0
var _dbg_last := -999
var projectiles := []      # live projectile refs (opponent-owned)
var _hp_seen := {}         # pid -> last observed opponent hp (hit tracking)

var state_dur := {}        # state name -> {"count": int, "total": int, "max": int}
var _st_key := {1: "", 2: ""}   # pid -> current state name
var _st_start := {1: 0, 2: 0}   # pid -> ms when the current state started

# Lightweight opponent model: how often the non-driven side picks each move,
# and by category — used to predict what it will do next.
var opp_counts := {}
var opp_cat_counts := {}
var opp_total := 0

# Reward-shaping / cognition state:
var momentum := {1: 0.0, 2: 0.0}   # pid -> recent damage dealt (decays over time)
var _pos_hist := {}                # pid -> recent x positions (stagnation sense)
var _stagnant := {1: false, 2: false}
var combo_pid := 0                 # pid whose last connected move can be continued
var combo_tick := -999             # game tick that combo was last confirmed
var match_start_msec := 0          # for kill-fast reward shaping
var recent_moves := {}             # pid -> recent move names (same-move penalty)

# GPACA modules (the cognitive architecture). See worldmodel/workspace/goals/
# memory/learner/personality. The agent below is the orchestrator that runs the
# cognitive cycle around them.
var worldmodel = null      # p1's world model (legacy alias; prefer _wm(pid))
var _wm_script = null      # worldmodel.gd script
var _worldmodels := {}     # observer pid -> worldmodel.gd (each seat models the OTHER)
var workspace = null       # workspace.gd  — bounded scratchpad
var goals = null           # goals.gd      — goals, constraints, personality drives
var episodic = null        # memory.gd     — episodic store
var learner = null         # learner.gd    — proposer trust + consolidation

# Per-enemy adaptation (the "Mahoraga" core): learns THIS opponent's exact
# habits and what works against them, persisted across matches.
var enemy = null           # enemy_adapt.gd

# Per-perspective opponent bookkeeping (observer pid -> its view of the enemy).
var _opp_state := {}       # pid -> {counts, cat_counts, total, last_action, last_ctx}
var _pending_off := {}     # pid -> opponent's committed offense awaiting outcome
var _pending_my := {}      # pid -> our committed offense awaiting outcome
var _pending_proj := {}    # pid -> list of unresolved projectile offenses
var _usage := {}           # pid -> move name -> uses this match
var last_plan_data := {}   # pid -> defensive plan (block height/parry timing/dodge dir)
var _last_guard_tick := {} # pid -> game tick of our last successful block/parry
var _last_guard_kind := {} # pid -> "block"/"parry" of that guard (window length)
var _def_streak := {}      # pid -> {"kind": String, "n": int} same-kind defense runs

# --- v0.7.0 cognitive overhaul state -------------------------------------
var _cog_script = null       # cogparams.gd script (canonical cognitive params)
# Conversion learning: pid -> action -> {hits, followed} — when one of our hits
# is followed by another hit inside the combo window, the initiator earns credit.
var _conv := {}
# The hit that could still be followed up (for conversion credit assignment).
var _conv_pending := {}      # pid -> {"action": String, "tick": int}
# Recent damage taken per seat (tick, amount) — the "being comboed" signal.
var _dmg_recent := {}        # pid -> Array of [tick, dmg]
# Utility/escape tracking: last candidate utility names per seat (availability
# diffing), and last-used tick per utility action (spend recency).
var _last_cand_util := {}    # pid -> Array of utility action names
var _util_last_used := {}    # pid -> action -> tick
# Pending effect evaluation: pid -> snapshot dict (set at commit, measured a
# few ticks later in tick()). Replaces the old movement-only watch — every
# action's real effect (displacement, resources, damage) is observed.
var _pending_eval := {}
# Last defensive kind chosen per seat under threat (counter-shift metric).
var _last_def_kind := {}
# Match metrics (per seat, event-log based; analysed at match end).
var _metrics := {}
# Last turn's scored candidates (diagnostics hook; cheap, always updated).
var _last_scores := []

# --- v0.7.1 universal-discovery + trajectory state ------------------------
# Learned per-action EFFECTS from observed state deltas (works for any mod:
# what an action DOES is measured, never assumed from its type/name):
#   pid -> char -> action -> {n, dx, dy, ddist, disp, dmeter, dsupers, dhp_dealt, dhp_taken}
var _action_effects := {}
# Pre-commit fighter snapshots for effect measurement: pid -> Dictionary.
var _commit_snap := {}
# Vertical position history per seat (px, one sample per sim tick).
var _y_hist := {}
# Observed airborne vy deltas per seat (gravity estimation feed).
var _grav_deltas := {}
# Last airborne vy per seat (for delta sampling).
var _last_air_vy := {}
# Per (char, action) data-widget inventory cache: has_8way, has_slider, ...
# Introspected once per action per match (scene walks are not free).
var _widget_cache := {}
# Per-turn decision latency: samples ring buffer + aggregates (usec).
var _lat_n := 0
var _lat_sum := 0
var _lat_max := 0
var _lat_ring := []
# YomihAI brain host (v0.7.4): PZX clicks, the vendored MatrixBrain thinks.
var matrix_host = null        # pzx/matrix_host.gd (null = classic heuristic brain)
var _brain_turns := {}        # pid -> {"tick": int, "t0": msec} while a brain thought is pending
var _brain_bypass := {}       # pid -> tick: the brain failed to start this tick; classic decides
# Per-seat non-event counters (cap turns, skipped actions, defaulted params).
var _seat_counters := {}
# Combo chain tracking: pid -> {"len": int, "tick": int, "last": String}.
var _chain := {}
# Turn index per seat (for opening-turn diagnostics).
var _seat_turn := {}
# Trajectory script (static helpers).
var _traj_script = null

# Humanizer: variable "deliberation" delay so submissions don't look instant.
# Grounded in how long a person actually takes to weigh options in a fighting
# game (seconds, not the ~230ms simple-reflex figure). Tunable, randomized.
var human_delay_until := {}    # pid -> ms epoch when the delayed submit may fire
var human_deliberating := {}   # pid -> bool (a human-like pause is in progress)

var stats := {
	"turns": 0, "submitted": 0, "hits_landed": 0, "exchanges_lost": 0,
	"blocked": 0, "parried": 0, "clashes": 0, "matches": 0, "wins": 0,
	"damage_dealt": 0, "damage_taken": 0,
}

const DEFENSE_TOKENS := ["block", "parry", "roll", "getup", "burst", "escape", "shield", "dodge", "reversal"]
const OFFENSE_TOKENS := ["attack", "slash", "swipe", "kick", "punch", "blast", "shot", "bomb", "spike", "strike", "smash", "grab", "throw", "beam", "claw", "bite", "shred", "pounce", "gas", "acid", "caustic", "shock", "ground", "overhead", "jump", "dash", "drive", "grenade", "backhand"]

# ---------------------------------------------------------------- lifecycle

func on_game_started(g, match_data):
	print(TAG, ": agent match start")
	game = g
	last_tick = -1
	turn_player = 0
	pending = {}
	last_action = {}
	last_action_ctx = {}
	last_move_props = {}
	opp_last_action = ""
	opp_counts = {}
	opp_cat_counts = {}
	opp_total = 0
	_opp_state = {}
	_pending_off = {}
	_pending_my = {}
	_pending_proj = {}
	_usage = {}
	last_plan_data = {}
	_last_guard_tick = {1: -999, 2: -999}
	_last_guard_kind = {1: "", 2: ""}
	_def_streak = {}
	momentum = {1: 0.0, 2: 0.0}
	_pos_hist = {}
	_stagnant = {1: false, 2: false}
	combo_pid = 0
	combo_tick = -999
	match_start_msec = OS.get_ticks_msec()
	recent_moves = {}
	human_delay_until = {}
	human_deliberating = {}
	logged_submits = 0
	projectiles = []
	_hp_seen = {}
	state_dur = {}
	_st_key = {1: "", 2: ""}
	_st_start = {1: 0, 2: 0}
	stats = {
		"turns": 0, "submitted": 0, "hits_landed": 0, "exchanges_lost": 0,
		"blocked": 0, "parried": 0, "clashes": 0, "matches": stats.get("matches", 0) + 1,
		"wins": stats.get("wins", 0),
		"damage_dealt": 0, "damage_taken": 0,
	}
	_conv = {}
	_conv_pending = {}
	_pending_eval = {}
	_last_def_kind = {1: "", 2: ""}
	_dmg_recent = {1: [], 2: []}
	_last_cand_util = {1: [], 2: []}
	_util_last_used = {1: {}, 2: {}}
	_metrics = _blank_metrics()
	_action_effects = {}
	_commit_snap = {}
	_y_hist = {}
	_grav_deltas = {}
	_last_air_vy = {}
	_widget_cache = {}
	_lat_n = 0
	_lat_sum = 0
	_lat_max = 0
	_lat_ring = []
	_seat_counters = {
		1: {"cap_turns": 0, "skipped": 0, "param_defaulted": 0, "max_supers": 0},
		2: {"cap_turns": 0, "skipped": 0, "param_defaulted": 0, "max_supers": 0},
	}
	_seat_turn = {1: 0, 2: 0}
	_chain = {}
	_brain_turns = {}
	_brain_bypass = {}
	# YomihAI brain host: rebuilt per match (ghosts and catalogs are per-match).
	if matrix_host != null:
		matrix_host.shutdown()
		matrix_host = null
	if cfg != null and bool(cfg.get_flag("ai_mod", true)):
		var mh_script = load("res://pzx/matrix_host.gd")
		if mh_script != null:
			var mh = mh_script.new()
			var brain_seats := []
			var net_h = _network()
			# Untyped on purpose: `Variant != null and bool(...)` defeats the
			# static inference the game's custom 3.5.1 build enforces on `:=`.
			var online_h = net_h != null and bool(_field(net_h, "multiplayer_active", false))
			if online_h:
				# ai_mod_online gate: when off, online matches stay on the
				# classic brain (no brain seat is created at all).
				if bool(cfg.get_flag("ai_mod_online", true)):
					brain_seats.append(int(_field(net_h, "player_id", 1)))
			else:
				if bool(cfg.get_flag("drive_p1", true)):
					brain_seats.append(1)
				if bool(cfg.get_flag("drive_p2", true)):
					brain_seats.append(2)
			var root_h = engine if engine != null else null
			if mh != null and root_h != null and not brain_seats.empty() and mh.setup(g, root_h, cfg, brain_seats):
				matrix_host = mh
				print(TAG, ": yomih brain host ready (seats=", brain_seats, ")")
			else:
				print(TAG, ": yomih brain host unavailable (", mh.build_error, ") — classic brain")
				mh.shutdown()
	if adapt == null:
		var a = load("res://pzx/adapt.gd")
		if a != null:
			adapt = a.new()
			adapt.load_state()
	if enemy == null:
		var ea = load("res://pzx/enemy_adapt.gd")
		if ea != null:
			enemy = ea.new()
			enemy.load_state()
	# Neural component is opt-in; loading is cheap and cached on disk.
	if cfg != null and bool(cfg.get_flag("neural", false)):
		if neural == null:
			var n = load("res://pzx/neural.gd")
			if n != null:
				neural = n.new()
				neural.load_state()
	else:
		neural = null
	_install_gpaca()
	_reset_models()
	match_version = _game_version()
	if engine != null and engine.cfg != null:
		engine.cfg.set_flag("_game_version_cache", match_version)
	_build_move_knowledge()
	# Warm the lazily-loaded scripts NOW (v0.7.1 latency budget): first-turn
	# script loads used to spike the decision latency; match start absorbs them.
	_traj_get()
	_cog_params()
	if not logged_moves:
		logged_moves = true
		_log_moves()

# Index every move's real properties by name for this match.
func _build_move_knowledge():
	props_by_name = {}
	for pid in [1, 2]:
		var f = _player(game, pid)
		if f == null or movedb == null:
			continue
		var actions = movedb.actions_for(f, match_version)
		var by_name := {}
		for a in actions:
			if typeof(a) != TYPE_DICTIONARY:
				continue
			var nm := String(a.get("name", ""))
			if nm != "" and not by_name.has(nm):
				by_name[nm] = a
		last_move_props[pid] = by_name
		for nm in by_name:
			if not props_by_name.has(nm):
				props_by_name[nm] = by_name[nm]

# Live toggle for the neural component (menu switch). Loads/unloads the online
# MLP without waiting for the next match.
func set_neural(enabled: bool):
	if enabled:
		if neural == null:
			var n = load("res://pzx/neural.gd")
			if n != null:
				neural = n.new()
				neural.load_state()
	else:
		if neural != null:
			neural.save_state()
		neural = null

# Build (once) and reset the GPACA modules for a new match, and apply the
# personality the player picked. Idempotent across matches.
func _install_gpaca():
	if _wm_script == null:
		_wm_script = load("res://pzx/worldmodel.gd")
	if enemy == null:
		var ea = load("res://pzx/enemy_adapt.gd")
		if ea != null:
			enemy = ea.new()
			enemy.load_state()
	if workspace == null:
		var ws = load("res://pzx/workspace.gd")
		if ws != null:
			workspace = ws.new()
	if goals == null:
		var gl = load("res://pzx/goals.gd")
		if gl != null:
			goals = gl.new()
	if episodic == null:
		var em = load("res://pzx/memory.gd")
		if em != null:
			episodic = em.new()
			episodic.load_state()
	if learner == null:
		var ln = load("res://pzx/learner.gd")
		if ln != null:
			learner = ln.new()
	if workspace != null:
		workspace.reset()
	if learner != null:
		learner.set_stores(adapt, neural, episodic)
	# Personality: the player's chosen whole-character preset (personality.gd),
	# applied through the goals/motivation module so it drives every decision.
	if goals != null:
		var pname := String(cfg.get_flag("personality", "balanced")) if cfg != null else "balanced"
		goals.set_personality(pname)

# Fresh per-match perspective models (each seat learns the OTHER seat's habits).
func _reset_models():
	_worldmodels = {}
	if _wm_script != null:
		_worldmodels[1] = _wm_script.new()
		_worldmodels[2] = _wm_script.new()
	worldmodel = _worldmodels.get(1, null)
	_opp_state = {1: _blank_opp(), 2: _blank_opp()}

func _blank_opp() -> Dictionary:
	return {"counts": {}, "cat_counts": {}, "total": 0, "last_action": "", "last_ctx": {}}

func _wm(pid: int):
	var w = _worldmodels.get(pid, null)
	if w != null:
		return w
	if _wm_script == null:
		_wm_script = load("res://pzx/worldmodel.gd")
	if _wm_script != null:
		var nw = _wm_script.new()
		_worldmodels[pid] = nw
		if pid == 1:
			worldmodel = nw
		return nw
	return null

func _obs(pid: int) -> Dictionary:
	var o = _opp_state.get(pid, null)
	if typeof(o) != TYPE_DICTIONARY:
		o = _blank_opp()
		_opp_state[pid] = o
	if typeof(o.get("counts", null)) != TYPE_DICTIONARY:
		o["counts"] = {}
	if typeof(o.get("cat_counts", null)) != TYPE_DICTIONARY:
		o["cat_counts"] = {}
	if typeof(o.get("last_ctx", null)) != TYPE_DICTIONARY:
		o["last_ctx"] = {}
	return o

# Enemy-model key for the perspective of seat `pid`. Seat-scoped on purpose:
# in a mirror (or any self-play) both seats face the same character name, and a
# name-only key pools the two seats' observations into one contradictory model
# — nobody adapts to anybody. "1:SwordGuy" / "2:SwordGuy" keep each observer's
# in-match adaptation cleanly its own, while the generalising layers
# (adapt/neural) still pool everything across seats and matches.
func _opp_key(pid: int, opp = null) -> String:
	if movedb == null:
		return ""
	var f = opp
	if f == null and game != null:
		f = _player(game, (pid % 2) + 1)
	if f == null:
		return ""
	var nm = _call(movedb, "char_name", [f])
	var name_str := String(nm) if nm != null else ""
	if name_str == "":
		return ""
	return String(pid) + ":" + name_str

func on_game_ended(g, winner):
	stats.matches = stats.get("matches", 1)
	var w = int(winner)
	var dur_sec := float(OS.get_ticks_msec() - match_start_msec) / 1000.0
	if w == 1 or w == 2:
		# Kill-fast shaping: the objective is to win, so reward closing the match
		# quickly and apply a small penalty for dragging it out. The penalty is
		# paired with the speed reward (and kept minor) so it nudges, not punishes.
		var speed := clamp((90.0 - dur_sec) / 90.0, -0.5, 1.0)
		if last_action.has(w):
			_adapt_reward(String(last_action[w]), last_action_ctx.get(w, {}), 2.2 + speed, w)
		var loser = (w % 2) + 1
		if last_action.has(loser):
			_adapt_reward(String(last_action[loser]), last_action_ctx.get(loser, {}), -1.25, loser)
		# Learner: credit the proposer behind the winning/losing decision.
		if learner != null:
			learner.record("skills", clamp(speed, -0.5, 1.0))
		# Per-enemy adaptation: remember the result against this opponent.
		for pid in [1, 2]:
			var ekey := _opp_key(pid)
			if ekey != "" and enemy != null:
				enemy.record_match_result(ekey, pid == w)
			_finish_pending_my(pid, "miss")
			_finish_pending_off(pid, "whiff")
	if adapt != null:
		adapt.save_state()
	if neural != null:
		neural.save_state()
	if enemy != null:
		enemy.dirty = true
		enemy.save_state()
	# Free the YomihAI brain's ghosts/sandbox for this match (v0.7.4).
	if matrix_host != null:
		matrix_host.shutdown()
		matrix_host = null
	_brain_turns = {}
	_brain_bypass = {}
	# Flush open combo chains before the metrics write (v0.7.1).
	for cpid in [1, 2]:
		var chf = _chain.get(cpid, null)
		if typeof(chf) == TYPE_DICTIONARY and int(chf.get("len", 0)) >= 2:
			_metric_event(cpid, "combo", String(chf.get("last", "")), int(chf.get("len", 0)))
	_chain = {}
	# Persist the match's diagnostic analysis (early vs late windows, entropy,
	# divergence, waste/whiff/conversion rates) for text inspection.
	_write_match_metrics()
	# GPACA: record the episode, then consolidate the learned stores.
	if episodic != null:
		episodic.log_episode({
			"winner": w,
			"duration_sec": dur_sec,
			"personality": goals.personality() if goals != null else "",
			"style": String(cfg.get_flag("style", "balanced")) if cfg != null else "",
			"turns": int(stats.get("turns", 0)),
			"hits": int(stats.get("hits_landed", 0)),
		})
	if learner != null:
		learner.consolidate()
	pending = {}
	turn_player = 0
	combo_pid = 0

# ---------------------------------------------------------------- hooks

func on_player_actionable(player):
	if player == null or typeof(player) != TYPE_OBJECT:
		return
	var pid := _player_id(player)
	if pid == 0:
		return
	if not _should_drive(pid):
		return
	if _game_over(game):
		return
	turn_player = pid
	# YomihAI brain seat: hand the turn to the vendored MatrixBrain — it
	# simulates on ghost copies across frames; poll() clicks the finished
	# choice through the exact same submission path as every other pick.
	# A seat the watchdog bypassed this tick (the brain never started) falls
	# through to the classic decision below instead.
	var brain_tick := int(_field(game, "current_tick", 0))
	if matrix_host != null and matrix_host.controls(pid) and int(_brain_bypass.get(pid, -1)) != brain_tick:
		_brain_turns[pid] = {"tick": brain_tick, "t0": OS.get_ticks_msec()}
		matrix_host.begin_turn(pid)
		return
	# Observed super ceiling per seat (overflow-discipline reference, v0.7.1).
	var sup_now := int(_field(player, "supers_available", 0))
	var sc_m = _seat_counters.get(pid, null)
	if typeof(sc_m) == TYPE_DICTIONARY:
		if sup_now > int(sc_m.get("max_supers", 0)):
			sc_m["max_supers"] = sup_now
		if sup_now >= int(sc_m.get("max_supers", 0)) and sup_now >= 3:
			sc_m["cap_turns"] = int(sc_m.get("cap_turns", 0)) + 1
	var t_dec0 := OS.get_ticks_usec()
	var opp = _field(player, "opponent", null)
	var ctx := _context(player, opp)
	# GPACA cycle: fill the workspace, then propose / arbitrate / shield below.
	_fill_workspace(player, opp, ctx)
	var actions := _candidates(player, pid)
	# Utility availability diffing (v0.7.0): a state-escape utility that was
	# selectable last turn and is not now means the game took it away (spent or
	# locked). Record the spend so a scarce resource is not double-dipped —
	# discovered empirically, no game-specific knowledge involved.
	var cur_utils := []
	for a in actions:
		if _escape_utility(a):
			cur_utils.append(String(a.get("name", "")))
	var prev_utils = _last_cand_util.get(pid, null)
	if typeof(prev_utils) == TYPE_ARRAY:
		var tick_now := int(_field(game, "current_tick", 0))
		for pu in prev_utils:
			if not cur_utils.has(String(pu)):
				var ulu = _util_last_used.get(pid, null)
				if typeof(ulu) != TYPE_DICTIONARY:
					ulu = {}
					_util_last_used[pid] = ulu
				ulu[String(pu)] = tick_now
	_last_cand_util[pid] = cur_utils
	if actions.empty():
		_latency_record(OS.get_ticks_usec() - t_dec0)
		_queue(pid, "Continue", null, ctx, {}, null, null)
		return
	var best = _pick_best(actions, player, opp, ctx)
	_latency_record(OS.get_ticks_usec() - t_dec0)
	if best == null:
		_queue(pid, "Continue", null, ctx, {}, null, null)
		return
	var plan = _plan_for(best, ctx, player, opp)
	_queue(pid, String(best.name), _data_for(best, plan), ctx, best.get("props", {}), plan, best)

# Per-turn decision latency telemetry (v0.7.1): running aggregates plus a
# 256-sample ring for the p95 in the match analysis. Bounded memory, no cost.
func _latency_record(usec: int):
	_lat_n += 1
	_lat_sum += usec
	if usec > _lat_max:
		_lat_max = usec
	_lat_ring.append(usec)
	if _lat_ring.size() > 256:
		_lat_ring.remove(0)

func on_player_acted(player, action, data, extra):
	var pid := _player_id(player)
	if pid == 0:
		return
	var feas_at := 0.75
	var aimchk_at: Dictionary = {}
	var race_at := 0.0
	if pending.has(pid):
		var pnd = pending.get(pid, null)
		if typeof(pnd) == TYPE_DICTIONARY:
			feas_at = float(pnd.get("feas", 0.75))
			aimchk_at = pnd.get("aimchk", {}) if typeof(pnd.get("aimchk", {})) == TYPE_DICTIONARY else {}
			race_at = float(pnd.get("race_risk", 0.0))
		pending.erase(pid)
	if turn_player == pid:
		turn_player = 0
	var act := String(action)
	if act == "" or act == "Continue" or act == "Forfeit" or act == "Undo" or act == "ContinueAuto":
		_finish_pending_my(pid, "miss")
		return
	var props: Dictionary = props_by_name.get(act, {})
	if props.empty():
		var per = last_move_props.get(pid, {})
		if typeof(per) == TYPE_DICTIONARY:
			props = per.get(act, {})
	var ctx_actor: Dictionary = last_action_ctx.get(pid, {})
	var other := (pid % 2) + 1
	# Every pick is an observation of the opponent for the other seat's model.
	_observe_opponent(other, pid, act, ctx_actor, props)
	_track_my_commit(pid, act, ctx_actor, props, feas_at, aimchk_at, race_at)

func on_combat_event(kind: String, a, b):
	match kind:
		"blocked":
			stats.blocked = int(stats.get("blocked", 0)) + 1
			_resolve_block(a, b)
		"parried":
			stats.parried = int(stats.get("parried", 0)) + 1
			_resolve_parry(a, b)
		"clashed":
			stats.clashes = int(stats.get("clashes", 0)) + 1
		"super":
			pass

func on_object_spawned(g, obj):
	if obj == null or typeof(obj) != TYPE_OBJECT:
		return
	projectiles.append(obj)
	if projectiles.size() > 64:
		projectiles = projectiles.slice(projectiles.size() - 64, projectiles.size())

# ---------------------------------------------------------------- tick loop

func tick(g):
	game = g
	var t := int(_field(g, "current_tick", last_tick))
	last_tick = t
	if _game_over(g):
		pending = {}
		return
	_track_hp(g)
	_expire_projectiles(t)
	# Debug: periodic state snapshot while testing on device.
	if t != _dbg_last and (t <= 0 or t % 120 == 0) and _debug():
		_dbg_last = t
		var a = _player(g, 1)
		var b = _player(g, 2)
		print(TAG, ": tick=", t, " paused=", _field(g, "game_paused", "?"),
			" p1=", _state_name(a), " int=", _field(a, "state_interruptable", "?"),
			" q=", _field(a, "queued_action", "?"), " hp=", _field(a, "hp", "?"),
			" | p2=", _state_name(b), " int=", _field(b, "state_interruptable", "?"),
			" q=", _field(b, "queued_action", "?"), " hp=", _field(b, "hp", "?"),
			" pending=", pending.keys())
	# Track opponent state durations for punish-window detection.
	_track_states(g)
	# Position history (stagnation sense) + momentum decay.
	_track_position(g)
	_decay_momentum()
	# Drop dead projectiles.
	_prune_projectiles()
	# Measure pending action effects (universal capability discovery, v0.7.1).
	_evaluate_pending(g)

# A few ticks after ANY commit, measure what it actually did — displacement,
# meter/super changes, damage dealt and taken — and fold the deltas into the
# per-action effect model (EMA). This is the universal capability discovery:
# what an action IS is measured from state deltas, so modded dashes,
# teleports, stance shifts and custom resource moves are understood exactly
# like vanilla ones — no names, no types, no assumptions.
func _evaluate_pending(g):
	if _pending_eval.empty():
		return
	for pid in _pending_eval.keys().duplicate():
		var pe = _pending_eval.get(pid, null)
		if pe == null or typeof(pe) != TYPE_DICTIONARY:
			_pending_eval.erase(pid)
			continue
		var t_now := int(_field(g, "current_tick", 0))
		if t_now - int(pe.get("tick", 0)) < 8:
			continue
		_pending_eval.erase(pid)
		var f = _player(g, pid)
		if f == null:
			continue
		var o = _player(g, (pid % 2) + 1)
		var fp2 = _fighter_pos(f)
		if fp2 == null:
			continue
		var dx = float(fp2.x) - float(pe.get("x", float(fp2.x)))
		var dy = float(fp2.y) - float(pe.get("y", float(fp2.y)))
		var hp_now := int(_field(f, "hp", int(pe.get("hp", 0))))
		var meter_now := int(_field(f, "super_meter", int(pe.get("meter", 0))))
		var supers_now := int(_field(f, "supers_available", int(pe.get("supers", 0))))
		var opp_hp_now := int(_field(o, "hp", int(pe.get("opp_hp", 0))))
		var dhp_dealt := int(pe.get("opp_hp", opp_hp_now)) - opp_hp_now
		var dhp_taken := int(pe.get("hp", hp_now)) - hp_now
		var dmeter := meter_now - int(pe.get("meter", meter_now))
		var dsupers := supers_now - int(pe.get("supers", supers_now))
		var per = _action_effects.get(pid, null)
		if typeof(per) != TYPE_DICTIONARY:
			per = {}
			_action_effects[pid] = per
		var nm := String(pe.get("action", ""))
		var e2 = per.get(nm, null)
		if typeof(e2) != TYPE_DICTIONARY:
			e2 = {"n": 0, "dx": 0.0, "dy": 0.0, "disp": 0.0, "dmeter": 0.0,
				"dsupers": 0.0, "dhp_dealt": 0.0, "dhp_taken": 0.0}
			per[nm] = e2
		var alpha := 0.35
		e2["dx"] = float(e2.get("dx", 0.0)) * (1.0 - alpha) + dx * alpha
		e2["dy"] = float(e2.get("dy", 0.0)) * (1.0 - alpha) + dy * alpha
		e2["disp"] = float(e2.get("disp", 0.0)) * (1.0 - alpha) + (abs(dx) + abs(dy)) * alpha
		e2["dmeter"] = float(e2.get("dmeter", 0.0)) * (1.0 - alpha) + float(dmeter) * alpha
		e2["dsupers"] = float(e2.get("dsupers", 0.0)) * (1.0 - alpha) + float(dsupers) * alpha
		e2["dhp_dealt"] = float(e2.get("dhp_dealt", 0.0)) * (1.0 - alpha) + float(dhp_dealt) * alpha
		e2["dhp_taken"] = float(e2.get("dhp_taken", 0.0)) * (1.0 - alpha) + float(dhp_taken) * alpha
		e2["n"] = int(e2.get("n", 0)) + 1
		# Movement metric: distance change caused by a repositioning action.
		if String(pe.get("cls", "")) == "movement":
			_metric_event(pid, "meval", nm, int(dx))

# Learned effect lookup for an action (zeroed when unobserved).
func _effect_delta(pid: int, action: String) -> Dictionary:
	var blank := {"n": 0, "dx": 0.0, "dy": 0.0, "disp": 0.0, "dmeter": 0.0,
		"dsupers": 0.0, "dhp_dealt": 0.0, "dhp_taken": 0.0}
	var per = _action_effects.get(pid, null)
	if typeof(per) != TYPE_DICTIONARY:
		return blank
	var e = per.get(String(action), null)
	if typeof(e) != TYPE_DICTIONARY:
		return blank
	return e

# Record recent horizontal position so we can tell when we are standing around.
func _track_position(g):
	for pid in [1, 2]:
		var f = _player(g, pid)
		if f == null:
			continue
		var p = _fighter_pos(f)
		if p == null:
			continue
		var hist = _pos_hist.get(pid, [])
		hist.append(float(p.x))
		if hist.size() > 120:
			hist = hist.slice(hist.size() - 120, hist.size())
		_pos_hist[pid] = hist
		# v0.7.1: vertical history + gravity estimation feed. While airborne,
		# the change in per-tick vertical speed IS the gravity — learned from
		# observation, never assumed, so any mod's physics get modelled.
		var yhist = _y_hist.get(pid, null)
		if typeof(yhist) != TYPE_ARRAY:
			yhist = []
		yhist.append(float(p.y))
		if yhist.size() > 120:
			yhist = yhist.slice(yhist.size() - 120, yhist.size())
		_y_hist[pid] = yhist
		var grounded = _call(f, "is_grounded", [])
		if grounded != null and not bool(grounded):
			if yhist.size() >= 2:
				var dy = float(yhist[yhist.size() - 1]) - float(yhist[yhist.size() - 2])
				var last_dy = _last_air_vy.get(pid, null)
				if last_dy != null:
					var gd = _grav_deltas.get(pid, null)
					if typeof(gd) != TYPE_ARRAY:
						gd = []
						_grav_deltas[pid] = gd
					gd.append(dy - float(last_dy))
					while gd.size() > 60:
						gd.remove(0)
				_last_air_vy[pid] = dy
		else:
			_last_air_vy.erase(pid)
		if hist.size() >= 40:
			var mn := float(hist[0])
			var mx := float(hist[0])
			for v in hist:
				var fv := float(v)
				if fv < mn:
					mn = fv
				if fv > mx:
					mx = fv
			# Barely any horizontal movement over the window => stagnant.
			_stagnant[pid] = (mx - mn) < 28.0

func _decay_momentum():
	for pid in [1, 2]:
		var m := float(momentum.get(pid, 0.0))
		if m > 0.0:
			momentum[pid] = m * 0.995
		elif m < 0.0:
			momentum[pid] = m * 0.995

func _track_hp(g):
	# HP deltas are the ground-truth hit signal. Each drop is attributed to the
	# attacker's committed action and learned from BOTH sides: the hit rewarded
	# (scaled by damage), the victim's failed choice penalised, and per-enemy
	# adaptation updated for the specific opponent.
	for pid in [1, 2]:
		var me = _player(g, pid)
		var opp = _player(g, (pid % 2) + 1)
		if me == null or opp == null:
			continue
		var hp := int(_field(opp, "hp", -1))
		var prev := int(_hp_seen.get(pid, hp))
		_hp_seen[pid] = hp
		if hp >= 0 and hp < prev and prev - hp >= 5:
			var victim = (pid % 2) + 1
			# Recent-damage history powers the "being comboed" signal.
			var dr = _dmg_recent.get(victim, null)
			if typeof(dr) != TYPE_ARRAY:
				dr = []
				_dmg_recent[victim] = dr
			dr.append([int(_field(g, "current_tick", 0)), prev - hp])
			while dr.size() > 24:
				dr.remove(0)
			_on_damage_dealt(pid, victim, prev - hp, g, int(_field(g, "current_tick", 0)))

# ---------------------------------------------------------------- outcome tracking

func _classify_props(action: String, props) -> String:
	var mtype := -1
	if typeof(props) == TYPE_DICTIONARY:
		mtype = int(props.get("type", -1))
		var lower := String(action).to_lower()
		var title_low := String(props.get("title", "")).to_lower()
		if lower == "defensiveburst" or title_low == "burst" \
				or bool(props.get("is_brace", false)) or int(props.get("counter_type", -1)) >= 0:
			return "defense"
		# v0.7.1: defensive IDENTITY beats the action-type enum. States that
		# are recognizably defensive tools (block/parry/push/roll/getup/burst
		# shapes, including super-typed parries like a ParrySuper) are defense —
		# classifying them by their raw type let defensive supers earn
		# aggression bonuses and get spent at zero threat.
		if _defense_kind(String(action), props) != "":
			return "defense"
	if mtype == 4:
		return "defense"
	if mtype >= 1 and mtype <= 3:
		return "offense"
	if mtype == 0:
		return "movement"
	return _classify_name(String(action))

func _props_for(pid: int, action: String) -> Dictionary:
	var per = last_move_props.get(pid, {})
	if typeof(per) == TYPE_DICTIONARY:
		var p = per.get(action, null)
		if typeof(p) == TYPE_DICTIONARY:
			return p
	var g = props_by_name.get(action, {})
	return g if typeof(g) == TYPE_DICTIONARY else {}

func _is_offense_name(action: String, props) -> bool:
	if action == "" or action == "Continue":
		return false
	if enemy != null:
		return bool(enemy.is_offense_action(action, props))
	return _classify_props(action, props) == "offense"

func _is_defense_name(action: String, props) -> bool:
	if action == "" or action == "Continue":
		return false
	if _defense_kind(action, props) != "":
		return true
	if _classify_props(action, props) == "defense":
		return true
	var lower := String(action).to_lower()
	return "block" in lower or "parry" in lower or "roll" in lower \
		or "dodge" in lower or "guard" in lower or "burst" in lower

# Observe one action by `actor` as an opponent pick from `observer`'s seat.
func _observe_opponent(observer: int, actor: int, act: String, ctx_actor, props: Dictionary):
	if act == "" or act == "Continue" or act == "Forfeit" or act == "Undo" or act == "ContinueAuto":
		return
	var o = _obs(observer)
	o["last_action"] = act
	o["last_ctx"] = ctx_actor if typeof(ctx_actor) == TYPE_DICTIONARY else {}
	var cat := _classify_props(act, props)
	var wm = _wm(observer)
	if wm != null:
		wm.update(cat, act)
	o["counts"][act] = int(o["counts"].get(act, 0)) + 1
	o["cat_counts"][cat] = int(o["cat_counts"].get(cat, 0)) + 1
	o["total"] = int(o.get("total", 0)) + 1
	# Keep the legacy single-perspective vars mirroring p1's view.
	if observer == 1:
		opp_last_action = act
		opp_last_ctx = o["last_ctx"]
		opp_counts = o["counts"]
		opp_cat_counts = o["cat_counts"]
		opp_total = int(o.get("total", 0))
	var actor_f = _player(game, actor)
	var key := _opp_key(observer, actor_f)
	# Per-enemy persistence: how often this opponent picks each exact action.
	if enemy != null and key != "":
		enemy.observe_opponent(key, act, props, o["last_ctx"])
	# The opponent's previous offense (if any) resolved without hit/block/parry.
	var prev = _pending_off.get(observer, null)
	if typeof(prev) == TYPE_DICTIONARY and not bool(prev.get("resolved", false)):
		if bool(prev.get("is_projectile", false)):
			_pending_off.erase(observer)
		else:
			_finish_pending_off(observer, "whiff")
	if enemy != null and key != "" and _is_offense_name(act, props):
		var our_act = String(last_action.get(observer, ""))
		var our_props = _props_for(observer, our_act)
		_pending_off[observer] = {
			"action": act, "props": props, "key": key,
			"our_action": our_act, "our_is_def": _is_defense_name(our_act, our_props),
			"tick": int(_field(game, "current_tick", 0)), "resolved": false,
			"is_projectile": bool(props.get("projectile", false)),
		}

func _track_my_commit(pid: int, act: String, ctx: Dictionary, props: Dictionary,
		feas: float = 0.75, aimchk: Dictionary = {}, race_risk: float = 0.0):
	var prev = _pending_my.get(pid, null)
	if typeof(prev) == TYPE_DICTIONARY:
		if not bool(prev.get("resolved", false)):
			if bool(prev.get("is_projectile", false)):
				var arr = _pending_proj.get(pid, [])
				if typeof(arr) != TYPE_ARRAY:
					arr = []
				arr.append(prev)
				_pending_proj[pid] = arr
			else:
				_finish_pending_my(pid, "miss")
		_pending_my.erase(pid)
	if _is_offense_name(act, props):
		_pending_my[pid] = {
			"action": act, "props": props, "ctx": ctx,
			"tick": int(_field(game, "current_tick", 0)),
			"resolved": false, "key": _opp_key(pid),
			"is_projectile": bool(props.get("projectile", false)),
			"feas": feas,
			"aimchk": aimchk,
			"race_risk": race_risk,
		}

# Resolve our pending offensive action (not for hits: damage carries the amount).
func _finish_pending_my(pid: int, outcome: String, forced = null):
	var item = forced
	if item == null:
		var p = _pending_my.get(pid, null)
		if typeof(p) != TYPE_DICTIONARY:
			return
		if bool(p.get("resolved", false)):
			_pending_my.erase(pid)
			return
		item = p
		_pending_my.erase(pid)
	elif typeof(item) != TYPE_DICTIONARY:
		return
	if bool(item.get("resolved", false)):
		return
	item["resolved"] = true
	var act := String(item.get("action", ""))
	if act == "" or act == "Continue":
		return
	var ctx = item.get("ctx", {})
	if typeof(ctx) != TYPE_DICTIONARY:
		ctx = {}
	var key := String(item.get("key", _opp_key(pid)))
	if enemy != null and key != "":
		enemy.record_my_move(key, act, outcome, 0, String(ctx.get("bucket", "")))
	if outcome == "miss":
		_adapt_reward(act, ctx, -0.22, pid)
		if learner != null:
			learner.record("skills", -0.3)
		# Whiff metrics: a miss whose feasibility prior said it should connect
		# (and where the opponent did not cleanly evade) is an unforced error —
		# the number the spatial gate is supposed to drive down over a match.
		_metric_event(pid, "whiff", act)
		var feas_at := float(item.get("feas", 0.75))
		if feas_at >= 0.55:
			_metric_event(pid, "unforced_whiff", act)
		# Attribution (v0.7.1): why did it miss? Elevation mismatch, wrong
		# direction, or losing the simultaneous-turn frame race.
		var achk2 = item.get("aimchk", null)
		if typeof(achk2) == TYPE_DICTIONARY:
			if float(achk2.get("elev_gap", -999.0)) > 0.0:
				_metric_event(pid, "elev_miss", act)
			if bool(achk2.get("wrong_dir", false)):
				_metric_event(pid, "wrong_dir", act)
		if float(item.get("race_risk", 0.0)) >= 0.3:
			_metric_event(pid, "late_arrival", act)
	elif outcome == "blocked":
		_adapt_reward(act, ctx, -0.4, pid)
		if learner != null:
			learner.record("skills", -0.25)
	elif outcome == "parried":
		_adapt_reward(act, ctx, -0.7, pid)
		if learner != null:
			learner.record("skills", -0.45)

# Resolve the opponent's pending offense from `pid`'s perspective. Returns true
# when the pending action matched and was consumed.
func _finish_pending_off(pid: int, kind: String, match_action: String = "", dmg: int = 0) -> bool:
	var p = _pending_off.get(pid, null)
	if typeof(p) != TYPE_DICTIONARY:
		return false
	if bool(p.get("resolved", false)):
		_pending_off.erase(pid)
		return false
	var action := String(p.get("action", ""))
	if match_action != "" and action != match_action:
		return false
	p["resolved"] = true
	var our := String(p.get("our_action", ""))
	var our_def := bool(p.get("our_is_def", false))
	var key := String(p.get("key", _opp_key(pid)))
	if enemy != null and key != "" and action != "":
		var our_props := _props_for(pid, our)
		enemy.record_enemy_outcome(key, action, our, our_def, kind, dmg, _class_of(our, our_props))
	_pending_off.erase(pid)
	return true

# Classify an action name + props for the counter-tries table (defense /
# offense / movement / neutral), same source of truth as candidate scoring.
func _class_of(name: String, props) -> String:
	return _classify_props(name, props)

# Pick and consume the action whose hit just landed for `attacker_pid`.
func _consume_attacker_action(pid: int, t: int) -> Dictionary:
	var p = _pending_my.get(pid, null)
	if typeof(p) == TYPE_DICTIONARY and not bool(p.get("resolved", false)):
		p["resolved"] = true
		_pending_my.erase(pid)
		return p
	var arr = _pending_proj.get(pid, [])
	if typeof(arr) == TYPE_ARRAY and not arr.empty():
		for i in range(arr.size() - 1, -1, -1):
			var it = arr[i]
			if typeof(it) == TYPE_DICTIONARY and not bool(it.get("resolved", false)):
				it["resolved"] = true
				arr.remove(i)
				_pending_proj[pid] = arr
				return it
	var act := String(last_action.get(pid, ""))
	return {
		"action": act, "props": _props_for(pid, act),
		"ctx": last_action_ctx.get(pid, {}), "key": _opp_key(pid),
		"resolved": true, "tick": t,
	}

func _expire_projectiles(t: int):
	for pid in [1, 2]:
		var arr = _pending_proj.get(pid, [])
		if typeof(arr) != TYPE_ARRAY or arr.empty():
			continue
		var keep = []
		for it in arr:
			if typeof(it) == TYPE_DICTIONARY and not bool(it.get("resolved", false)):
				if t - int(it.get("tick", 0)) > 220:
					_finish_pending_my(pid, "miss", it)
				else:
					keep.append(it)
		_pending_proj[pid] = keep

func _on_damage_dealt(attacker_pid: int, victim_pid: int, dmg: int, g, t: int):
	var item = _consume_attacker_action(attacker_pid, t)
	var act := String(item.get("action", ""))
	var props = item.get("props", {})
	if typeof(props) != TYPE_DICTIONARY:
		props = {}
	var ctx_a = item.get("ctx", {})
	if typeof(ctx_a) != TYPE_DICTIONARY:
		ctx_a = {}
	var key_a := String(item.get("key", _opp_key(attacker_pid)))
	var off := _is_offense_name(act, props)
	var vact := String(last_action.get(victim_pid, ""))
	var vprops = _props_for(victim_pid, vact)
	var vctx = last_action_ctx.get(victim_pid, {})
	if typeof(vctx) != TYPE_DICTIONARY:
		vctx = {}
	var vkey := _opp_key(victim_pid)
	var vdef := _is_defense_name(vact, vprops)
	momentum[attacker_pid] = float(momentum.get(attacker_pid, 0.0)) + float(dmg)
	momentum[victim_pid] = float(momentum.get(victim_pid, 0.0)) - float(dmg) * 0.5
	if off and act != "":
		stats.hits_landed = int(stats.get("hits_landed", 0)) + 1
		stats.damage_dealt = int(stats.get("damage_dealt", 0)) + int(dmg)
		stats.damage_taken = int(stats.get("damage_taken", 0)) + int(dmg)
		# Conversion learning (v0.7.0): this hit either continues a chain (the
		# previous initiator earns follow-up credit) or starts a new one.
		var now_t := int(t)
		var pend = _conv_pending.get(attacker_pid, null)
		if typeof(pend) == TYPE_DICTIONARY and now_t - int(pend.get("tick", 0)) <= 45 \
				and String(pend.get("action", "")) != act:
			var prev_act := String(pend.get("action", ""))
			var cvv = _conv.get(attacker_pid, null)
			if typeof(cvv) != TYPE_DICTIONARY:
				cvv = {}
				_conv[attacker_pid] = cvv
			var pe = cvv.get(prev_act, null)
			if typeof(pe) != TYPE_DICTIONARY:
				pe = {"hits": 0, "followed": 0}
				cvv[prev_act] = pe
			pe["followed"] = int(pe.get("followed", 0)) + 1
			_metric_event(attacker_pid, "conv", prev_act)
		var cv2 = _conv.get(attacker_pid, null)
		if typeof(cv2) != TYPE_DICTIONARY:
			cv2 = {}
			_conv[attacker_pid] = cv2
		var ce2 = cv2.get(act, null)
		if typeof(ce2) != TYPE_DICTIONARY:
			ce2 = {"hits": 0, "followed": 0}
			cv2[act] = ce2
		ce2["hits"] = int(ce2.get("hits", 0)) + 1
		_conv_pending[attacker_pid] = {"action": act, "tick": now_t}
		_metric_event(attacker_pid, "hit", act)
		_metric_event(attacker_pid, "dmg", act, int(dmg))
		# Combo chain tracking (v0.7.1): consecutive hits inside the window.
		var chain = _chain.get(attacker_pid, null)
		if typeof(chain) != TYPE_DICTIONARY or now_t - int(chain.get("tick", 0)) > 45:
			if typeof(chain) == TYPE_DICTIONARY and int(chain.get("len", 0)) >= 2:
				_metric_event(attacker_pid, "combo", String(chain.get("last", "")),
						int(chain.get("len", 0)))
			chain = {"len": 1, "tick": now_t, "last": act}
		else:
			chain["len"] = int(chain.get("len", 0)) + 1
			chain["tick"] = now_t
			chain["last"] = act
		_chain[attacker_pid] = chain
		var dmg_ratio := float(dmg) / 180.0
		if dmg_ratio > 1.6:
			dmg_ratio = 1.6
		var reward := clamp(0.22 + 0.55 * dmg_ratio, 0.22, 1.1)
		_adapt_reward(act, ctx_a, reward, attacker_pid)
		if learner != null:
			learner.record("skills", clamp(0.35 + float(dmg) / 200.0, 0.35, 1.0))
		if enemy != null:
			if key_a != "":
				enemy.record_my_move(key_a, act, "hit", dmg, String(ctx_a.get("bucket", "")))
			if vkey != "":
				if not _finish_pending_off(victim_pid, "hit", act, int(dmg)):
					enemy.record_enemy_outcome(vkey, act, vact, vdef, "hit", int(dmg), _class_of(vact, vprops))
		if bool(props.get("followup", false)):
			combo_pid = attacker_pid
			combo_tick = t
		# Victim's own pending offense was interrupted / counter-hit.
		var vp = _pending_my.get(victim_pid, null)
		var vp_act := ""
		if typeof(vp) == TYPE_DICTIONARY and not bool(vp.get("resolved", false)):
			vp_act = String(vp.get("action", ""))
			vp["resolved"] = true
			_pending_my.erase(victim_pid)
		elif _is_offense_name(vact, vprops):
			vp_act = vact
		if enemy != null and vkey != "" and vp_act != "":
			enemy.record_my_move(vkey, vp_act, "taken", 0, String(vctx.get("bucket", "")))
		if vact != "" and vact != "Continue":
			var pen := clamp(0.12 + 0.45 * float(dmg) / 180.0, 0.12, 0.75)
			_adapt_reward(vact, vctx, -pen, victim_pid)
			if learner != null:
				learner.record("skills", -pen * 0.6)

func _track_states(g):
	var now := int(OS.get_ticks_msec())
	for pid in [1, 2]:
		var f = _player(g, pid)
		if f == null:
			continue
		var cs = _call(f, "current_state", [])
		var sname := "?"
		if cs != null and typeof(cs) == TYPE_OBJECT:
			sname = String(_field(cs, "name", "?"))
		if _st_key[pid] != sname:
			if _st_key[pid] != "":
				var dur := now - int(_st_start[pid])
				var d = state_dur.get(_st_key[pid], null)
				if d == null or typeof(d) != TYPE_DICTIONARY:
					d = {"count": 0, "total": 0, "max": 0}
				d["count"] = int(d["count"]) + 1
				d["total"] = int(d["total"]) + dur
				d["max"] = max(int(d["max"]), dur)
				state_dur[_st_key[pid]] = d
			_st_key[pid] = sname
			_st_start[pid] = now

# ---------------------------------------------------------------- decision

func _pick_best(actions: Array, fighter, opp, ctx: Dictionary):
	var best = null
	# The active playstyle re-biases every term below.
	var st := _style_profile()
	var base_aggr := float(cfg.get_flag("aggression", 0.5)) if cfg != null else 0.5
	var base_def := float(cfg.get_flag("defense", 0.6)) if cfg != null else 0.6
	var aggression := base_aggr * float(st.get("aggr", 1.0))
	var defense := base_def * float(st.get("def", 1.0))
	var risk := max(float(st.get("risk", 1.0)), 0.2)
	var dmg_w := float(st.get("dmg", 1.0))
	var super_w := float(st.get("super", 1.0))
	var proj_w := float(st.get("proj", 1.0))
	var grab_w := float(st.get("grab", 1.0))
	var reach_w := float(st.get("reach", 1.0))
	var combo_w := float(st.get("combo", 0.5))
	var flashy_w := float(st.get("flashy", 0.0))
	# The active personality (the agent's whole character) modulates the tactical
	# style above. Drives are 0..2 with 1.0 neutral, so a personality genuinely
	# re-shapes every preference rather than just renaming it.
	var drv := _personality_drives()
	aggression *= float(drv.get("aggr", 1.0))
	defense *= float(drv.get("def", 1.0))
	proj_w *= float(drv.get("zone", 1.0))
	grab_w *= float(drv.get("grab", 1.0))
	combo_w *= float(drv.get("combo", 1.0))
	flashy_w *= float(drv.get("flashy", 1.0))
	risk = max(risk * float(drv.get("risk", 1.0)), 0.2)
	var hitseek_w := float(drv.get("hitseek", 1.0))
	var patience_w := float(drv.get("patience", 1.0))
	var enemy_w := float(st.get("enemy_adapt", 1.0)) * float(drv.get("adapt", 1.0))
	var threat := int(ctx.get("threat", 0))
	var punish := bool(ctx.get("punish", false))
	var advantage := bool(ctx.get("advantage", false))
	var dist := int(ctx.get("dist", 300))
	var hp_diff := int(ctx.get("hp_diff", 0))
	# Comeback pressure (v0.7.2): how far behind this seat is (0..1). A deficit
	# discounts static turtling and amplifies punish/counterattack value — the
	# passive "block forever while losing" loop is exactly what this breaks.
	var deficit := clamp(float(-hp_diff) / 300.0, 0.0, 1.0)
	var supers := int(_field(fighter, "supers_available", 0))
	var pid := _player_id(fighter)
	var key := String(ctx.get("enemy_key", ""))
	var pred_action := String(ctx.get("pred_action", ""))
	# A combo window is open if our last connected move has a follow-up and the
	# opponent is still inside the combinable window.
	var combo_active := (combo_pid == pid
		and (int(_field(game, "current_tick", 0)) - combo_tick) < 40)
	var stagnant := bool(ctx.get("stagnant", false))
	var press := float(st.get("press", 1.0))
	var pred_cat := String(ctx.get("pred_category", ""))
	var deliberate := bool(ctx.get("deliberate", false))
	# v0.7.0: canonical cognitive levers + per-turn precomputes.
	var cog: Dictionary = ctx.get("cog", {})
	if typeof(cog) != TYPE_DICTIONARY:
		cog = {}
	var cog_risk := max(float(cog.get("risk", 1.0)), 0.2)
	var cog_horizon := float(cog.get("horizon", 1.0))
	var cog_thrift := float(cog.get("thrift", 1.0))
	var cog_init := float(cog.get("initiative", 1.0))
	var cog_plast := float(cog.get("plasticity", 1.0))
	var cog_defb := float(cog.get("defense_bias", 1.0))
	var cog_mob := float(cog.get("mobility", 1.0))
	var cog_explore := float(cog.get("explore", 0.3))
	var stuck := bool(ctx.get("stuck", false))
	var recent_dmg := int(ctx.get("recent_dmg", 0))
	var bucket := String(ctx.get("bucket", "mid"))
	var opp_pid := _player_id(opp)
	var fast_off := _fastest_offense(opp_pid, dist) if opp_pid != 0 else {"startup": 9999, "reach": 0, "proj": false}
	# The predicted incoming action's properties (for vigilance / counter-relevance).
	var threat_props: Dictionary = {}
	if pred_action != "":
		var tp = props_by_name.get(pred_action, null)
		if typeof(tp) == TYPE_DICTIONARY:
			threat_props = tp
	var pred_pressure := 0.0
	if enemy != null and key != "" and pred_action != "":
		pred_pressure = float(enemy.tactic_pressure(key, pred_action))
	# Frame-race reference (v0.7.1): the predicted incoming action when it is
	# an attack, otherwise the opponent's fastest reachable offense. This is
	# the "who connects FIRST" yardstick for simultaneous turns.
	var race_props: Dictionary = {}
	if not threat_props.empty():
		var rtp := int(threat_props.get("type", -1))
		if rtp >= 1 and rtp <= 3 and int(threat_props.get("damage", 0)) > 0:
			race_props = threat_props
	if race_props.empty() and int(fast_off.get("startup", 9999)) < 9999:
		race_props = {
			"startup": int(fast_off.get("startup", 0)),
			"reach": int(fast_off.get("reach", 0)),
			"projectile": bool(fast_off.get("proj", false)),
		}
	# Our own fastest offense reach (for follow-up-from-new-position checks).
	var my_fast_reach := 0
	var my_props_pid = last_move_props.get(pid, {})
	if typeof(my_props_pid) == TYPE_DICTIONARY:
		for omn in my_props_pid:
			var op = my_props_pid[omn]
			if typeof(op) != TYPE_DICTIONARY:
				continue
			var ot := int(op.get("type", -1))
			if ot < 1 or ot > 3 or int(op.get("damage", 0)) <= 0:
				continue
			if bool(op.get("projectile", false)):
				my_fast_reach = 9999
				continue
			var orr := int(op.get("reach", 0))
			if orr > my_fast_reach:
				my_fast_reach = orr
	# Candidate pruning for giant mod movesets (v0.7.1): when the list is
	# oversized, a cheap pre-pass keeps the most promising candidates while
	# guaranteeing class diversity (movement/defense/utility are never pruned
	# into oblivion by a wall of attacks). Bounded and deterministic.
	var work := actions
	if actions.size() > 48:
		var cheap := []
		for a0 in actions:
			var p0: Dictionary = a0.get("props", {})
			var c0 := _classify_cand(a0)
			var q := 0.0
			if c0 == "offense":
				# Feasibility is computed once per candidate per turn and
				# cached on the candidate dict (v0.7.1 latency budget).
				var fq := _feasibility(a0, ctx)
				a0["_feas_c"] = fq
				q = fq * 0.5 + float(p0.get("damage", 0)) / 200.0
			elif c0 == "movement":
				q = 0.35
			elif c0 == "defense":
				q = 0.3
			if _escape_utility(a0):
				q += 0.1
			cheap.append({"cand": a0, "q": q})
		cheap.sort_custom(self, "_sort_q_desc")
		var kept := []
		var per_class := {"offense": 0, "movement": 0, "defense": 0}
		for row in cheap:
			if kept.size() >= 48:
				break
			var cc := _classify_cand(row.cand)
			if per_class.has(cc) and int(per_class[cc]) >= 16:
				continue
			if per_class.has(cc):
				per_class[cc] = int(per_class[cc]) + 1
			kept.append(row.cand)
		# Top-ups for classes the cap starved.
		for row in cheap:
			if kept.size() >= 56:
				break
			var cc2 := _classify_cand(row.cand)
			var already := false
			for k2 in kept:
				if k2 == row.cand:
					already = true
					break
			if not already:
				kept.append(row.cand)
		work = kept
	# Offense-feasibility ceiling over ALL candidates (not just kept ones):
	# when no attack can credibly connect, movement/setup must outscore them.
	var best_off_feas := 0.0
	for a1 in actions:
		if _classify_cand(a1) == "offense":
			var f1 := float(a1.get("_feas_c", -1.0))
			if f1 < 0.0:
				f1 = _feasibility(a1, ctx)
				a1["_feas_c"] = f1
			if f1 > best_off_feas:
				best_off_feas = f1
	# Movement-availability counter (v0.7.1): how many repositioning options
	# were actually on the table this turn — compared against movement commits
	# in the metrics, this separates "never offered" from "outscored".
	var move_c := 0
	for a2 in work:
		if _classify_cand(a2) == "movement":
			move_c += 1
	var sc_mc = _seat_counters.get(pid, null)
	if typeof(sc_mc) == TYPE_DICTIONARY:
		sc_mc["move_cands"] = int(sc_mc.get("move_cands", 0)) + move_c
	var scored := []
	var best_score := -1e9
	for a in work:
		var s := 0.0
		var nm := String(a.get("name", ""))
		var cls := _classify_cand(a)
		var props: Dictionary = a.get("props", {})
		# Per-candidate precomputes (v0.7.0). Feasibility reads the per-turn
		# cache when present (v0.7.1 latency budget).
		var feas := 1.0
		if cls == "offense":
			feas = float(a.get("_feas_c", -1.0))
			if feas < 0.0:
				feas = _feasibility(a, ctx)
				a["_feas_c"] = feas
		var is_util := _escape_utility(a)
		# v0.7.1: damage-less "attack"-typed candidates (mod dashes/teleports/
		# utility states filed under attack types) are scored as repositioning —
		# the effect model later confirms what they actually DO.
		var dmgless_off := cls == "offense" \
				and int(props.get("damage", 0)) <= 0 \
				and not bool(props.get("projectile", false)) \
				and not bool(props.get("is_grab", false))
		if dmgless_off:
			cls = "movement"
		# Broad-tagged candidates sit outside the current cancel graph — small
		# usability-risk penalty; the submit path re-checks them anyway.
		if bool(a.get("_broad", false)):
			s -= 0.25
		# Per-candidate aim + trajectory check (v0.7.1): aimed actions point at
		# the PREDICTED position (velocity + gravity), movement aims at the
		# desired spacing change. The vector is stored for the submit path to
		# push into whatever directional widget the move's data UI has.
		var tsx = _traj_get()
		if tsx != null and (cls == "offense" or cls == "movement" \
				or bool(props.get("projectile", false))):
			var predp = tsx.project(ctx.get("opp_x", 0.0), ctx.get("opp_y", 0.0),
					ctx.get("opp_vx", 0.0), ctx.get("opp_vy", 0.0),
					ctx.get("gravity", 0.0),
					float(max(int(props.get("startup", 0)), 0) + int(props.get("active", 0)) / 2))
			var aim_vec := {}
			if cls == "offense":
				aim_vec = tsx.quantize8(float(predp.x) - float(ctx.get("my_x", 0.0)),
						float(predp.y) - float(ctx.get("my_y", 0.0)))
			else:
				var pref_d := 190
				if _cog_inst != null:
					pref_d = int(_cog_inst.preferred_dist(cog, dist))
				var toward_d := 1.0 if float(ctx.get("opp_x", 0.0)) >= float(ctx.get("my_x", 0.0)) else -1.0
				var dx_des := toward_d * 0.5
				if dist > pref_d + 40:
					dx_des = toward_d
				elif dist < pref_d - 40 and threat >= 1:
					dx_des = -toward_d
				aim_vec = tsx.quantize8(dx_des, 0.0)
			var aimchk = tsx.aim_check(ctx.get("my_x", 0.0), ctx.get("my_y", 0.0),
					ctx.get("opp_x", 0.0), ctx.get("opp_y", 0.0),
					ctx.get("opp_vx", 0.0), ctx.get("opp_vy", 0.0),
					ctx.get("gravity", 0.0), props, aim_vec,
					bool(ctx.get("opp_airborne", false)))
			a["_aim"] = aim_vec
			a["_aimchk"] = aimchk if typeof(aimchk) == TYPE_DICTIONARY else {}
		if threat >= 2:
			if cls == "defense":
				s += 2.0 * defense * (1.0 - 0.35 * deficit)
			elif cls == "movement":
				s += 0.6 * defense
			else:
				# Risk tolerance: bolder styles eat less of a penalty for attacking.
				s -= 0.4 / risk
		elif threat == 1:
			if cls == "defense":
				s += 0.8 * defense * (1.0 - 0.3 * deficit)
			elif cls == "movement":
				s += 0.5
		if punish:
			if cls == "offense":
				s += (1.2 + 1.6 * aggression) * (1.0 + 0.4 * deficit)
				# Fast moves are better punishers.
				var startup := int(props.get("startup", -1))
				if startup >= 0 and startup <= 8:
					s += 0.5
				s += dmg_w * 0.5 * float(props.get("damage", 0)) / 100.0
			elif cls == "movement":
				s += 0.4
		elif threat == 0:
			# Nothing incoming: prefer pressing offense over turtling.
			if cls == "offense":
				s += 0.3 * aggression
				s += 0.4 * dmg_w * float(props.get("damage", 0)) / 100.0 * aggression
			elif cls == "defense":
				s -= 0.1
		if advantage:
			if cls == "offense":
				# Counterattack window (v0.7.2): the attack we just stopped left
				# the opponent in recovery — pressing it beats any further
				# defense, and it scales with how far behind we are.
				s += 0.8 + 0.5 * aggression
			elif cls == "defense":
				# Stacking more block inside our own free-hit window wastes it.
				s -= 0.45
		# Spacing sense driven by the move's real reach, weighted by style.
		var reach := int(props.get("reach", 0))
		if dist > 260:
			if bool(props.get("projectile", false)):
				s += 0.9 * aggression * proj_w
			elif reach >= dist - 40:
				s += 0.3 * reach_w
			elif cls == "movement":
				s += 0.2 * (0.5 + aggression) * press
		elif dist < 90:
			if cls == "offense":
				s += 0.5 * aggression
			if bool(props.get("is_grab", false)):
				s += 0.3 * grab_w
		# Spatial-temporal feasibility gate (v0.7.0): an attack whose hit
		# envelope misses the opponent's reachable space during its active
		# window is a liability. Gate strength fades with in-match evidence for
		# this move, so proven connectors keep their value and learned
		# adjustments can always out-argue the geometry prior.
		if cls == "offense":
			var gate_scale := 1.0
			var uu = _usage.get(pid, null)
			if typeof(uu) == TYPE_DICTIONARY:
				gate_scale = 1.0 / (1.0 + float(int(uu.get(nm, 0))) / 3.0)
			var g := (feas - 0.45) * 1.5
			if g < 0.0:
				s += g * 1.15 * gate_scale
			else:
				s += g * 0.4 * gate_scale
			# Recovery exposure: a slow commit the opponent's fastest reachable
			# attack can punish before our recovery ends is eaten alive. Bold
			# profiles (high risk lever) accept more of it.
			var anim_len := int(props.get("anim_length", 0))
			var c_startup := int(props.get("startup", -1))
			if anim_len > 0 and c_startup >= 0:
				var exposure := anim_len - c_startup
				var f_start := int(fast_off.get("startup", 9999))
				if f_start < 9999 and (bool(fast_off.get("proj", false)) \
						or int(fast_off.get("reach", 0)) >= dist - 40) \
						and exposure > f_start + 4:
					var sev := clamp(float(exposure - f_start) / 24.0, 0.0, 1.4)
					s -= sev * (1.35 - 0.35 * cog_risk)
			# Simultaneous-turn frame race (v0.7.1): on overlapping trajectories,
			# whoever connects FIRST wins the exchange. If the predicted incoming
			# action (or the opponent's fastest reachable offense) starts before
			# us and can reach, our commitment is eaten — counter-hit risk scales
			# with the tick margin. This is the "stop being late" term.
			if not race_props.empty() and tsx != null:
				var race = tsx.frame_race(c_startup if c_startup >= 0 else 0,
						int(props.get("reach", 0)), race_props, dist)
				a["_race_risk"] = float(race.get("counter_risk", 0.0))
				if bool(race.get("opp_first", false)):
					s -= float(race.get("counter_risk", 0.0)) * (1.5 - 0.4 * cog_risk)
		# Meter: spend supers when ahead or finishing. Thrift scales the eager
		# branch and turns the reluctant one into an actual holding penalty.
		# Overflow discipline (v0.7.1): at the observed ceiling, further holding
		# is expiring value — spending beats hoarding (fixes level-9 hoarding);
		# below the ceiling, patience still wins unless ahead or threatened.
		if int(props.get("super_level", 0)) > 0:
			var sc_o = _seat_counters.get(pid, null)
			var at_cap := false
			if typeof(sc_o) == TYPE_DICTIONARY:
				at_cap = supers >= int(sc_o.get("max_supers", 0)) and supers >= 3
			if supers > 0:
				if cls == "defense":
					# Defensive supers (super-typed parries, invuln reversals)
					# follow threat discipline EVEN WHEN AHEAD — burning meter
					# on a defensive super in empty neutral is waste, not
					# pressure. (v0.7.1: the ParrySuper-at-zero-threat leak.)
					if threat >= 2 or stuck:
						s += 0.7 * defense
					else:
						s -= 0.45 * cog_thrift
				elif hp_diff >= 0 or threat >= 1:
					s += 0.8 * super_w
				elif at_cap:
					s += 0.45 * super_w
				else:
					s += 0.2 * super_w - 0.35 * cog_thrift
			else:
				s -= 1.0
		# State-escape utilities (burst-style resets): scarce by nature, valued
		# by the threat they actually answer. Holding has an explicit opportunity
		# cost (thrift lever); spending in empty neutral is a loss, spending
		# under real pressure or mid-combo is the point.
		if is_util:
			var urgency := clamp(float(recent_dmg) / 70.0, 0.0, 1.0)
			if threat >= 2 or stuck:
				s += (0.85 + 0.55 * urgency) * defense
			else:
				s -= 0.55 * cog_thrift
				# Opening-turn leak fix (v0.7.1): in the first turns of a round
				# with zero threat there is no case to answer — a consumable
				# reset held now is worth more than one spent on nothing.
				if int(ctx.get("turn", 0)) <= 5:
					s -= 0.45 * cog_thrift
			var ulu = _util_last_used.get(pid, null)
			if typeof(ulu) == TYPE_DICTIONARY and ulu.has(nm) \
					and int(_field(game, "current_tick", 0)) - int(ulu.get(nm, -999)) <= 25:
				s -= 0.5 * cog_thrift
		# Style-weighted preferences over the detected move properties.
		if bool(props.get("projectile", false)):
			s += 0.2 * proj_w
		if bool(props.get("is_grab", false)):
			s += 0.2 * grab_w
		if bool(props.get("followup", false)):
			s += 0.3 * combo_w
		if flashy_w > 0.0:
			s += flashy_w * _flashiness(props)
		# Safe + advantageous moves are efficient (precision / punisher value these).
		if bool(props.get("cancellable", false)) and int(props.get("plus_frames", -99)) >= 0:
			s += 0.15 * dmg_w
		# Exploration: rarer moves get a bonus under exploratory styles.
		s += _style_explore(a, st)
		# Combo continuation: with a window open, favour moves that keep the
		# string alive (follow-ups and offense), scaling with the combo style.
		if combo_active:
			if bool(props.get("followup", false)):
				s += 0.6 * combo_w + 0.3
			elif cls == "offense":
				s += 0.3 * combo_w
		# Conversion value (v0.7.0): when this move hits, does a follow-up hit
		# land inside the combo window? Learned per action (a hit that gets
		# followed earns credit for the initiator), plus structural priors from
		# recorded properties (follow-up states, launches/knockdowns that create
		# wake-up pressure, multi-hit). Weighted by the planning-horizon lever:
		# greedy profiles stay immediate, planning profiles value what a move
		# SETS UP instead of collapsing onto the fastest single hit.
		if cls == "offense":
			var conv_rate := 0.0
			var cv = _conv.get(pid, null)
			if typeof(cv) == TYPE_DICTIONARY:
				var ce = cv.get(nm, null)
				if typeof(ce) == TYPE_DICTIONARY:
					var ch := int(ce.get("hits", 0))
					if ch > 0:
						conv_rate = clamp(float(ce.get("followed", 0)) / float(ch), 0.0, 1.0)
			if conv_rate > 0.0:
				s += cog_horizon * float(cog.get("combo", 1.0)) * conv_rate * 0.85
			if bool(props.get("followup", false)):
				s += 0.12 * cog_horizon
			if bool(props.get("launch", false)) or bool(props.get("knockdown", false)):
				s += 0.10 * cog_horizon
			if bool(props.get("multi_hit", false)):
				s += 0.06 * cog_horizon
		# Stagnation / pressure: standing around is penalised (passive defense is
		# docked) and advancing/attacking is rewarded — a paired nudge, scaled by
		# the style's pressure drive. This keeps the agent hunting the KO.
		if stagnant:
			if cls == "movement":
				s += 0.4 * press
			elif cls == "offense":
				s += 0.3 * press * aggression
			elif cls == "defense":
				s -= 0.25 * press
		# Prediction: pre-empt the opponent's likely category. If it tends to
		# attack, prep a defense even before the threat registers; if it tends to
		# reposition, take the initiative.
		if pred_cat == "offense" and threat == 0 and cls == "defense":
			s += 0.3
		elif pred_cat == "movement" and threat == 0 and cls == "offense":
			s += 0.2 * aggression
		# If the opponent tends to block/parry, mix in throws and guard breaks.
		if pred_cat == "defense":
			if bool(props.get("is_grab", false)):
				s += 0.22 * grab_w
			if bool(props.get("is_guard_break", false)):
				s += 0.18
		# New detections: reversals / invulnerable dodges when pressured, and
		# counter-hit pokes inside a punish window.
		if threat >= 2 and (bool(props.get("backdash_iasa", false))
				or bool(props.get("beats_backdash", false))):
			s += 0.4 * defense
		if threat >= 1 and bool(props.get("no_collision", false)):
			s += 0.2
		if punish and bool(props.get("can_counter_hit", false)):
			s += 0.2
		# Hit-seeking ("goes for hits"): favour moves that reliably connect and
		# punish recovery over inert options. Only kicks in above neutral drive.
		if hitseek_w > 1.0:
			var hs := hitseek_w - 1.0
			if punish and cls == "offense":
				s += 0.4 * hs
			var hs_reach := int(props.get("reach", 0))
			if hs_reach > 0 and dist <= hs_reach + 60 and cls == "offense":
				s += 0.25 * hs
			var hs_startup := int(props.get("startup", -1))
			if hs_startup >= 0 and hs_startup <= 10 and cls == "offense":
				s += 0.2 * hs
		# Patience: value the counter-play option when nothing is incoming, and
		# shy away from slow reckless commits.
		if patience_w > 1.0 and threat == 0:
			if cls == "defense":
				s += 0.15 * (patience_w - 1.0)
			elif cls == "offense" and int(props.get("startup", 99)) > 20:
				s -= 0.1 * (patience_w - 1.0)
		# Metacognition: when the world model is surprised or its belief is shaky,
		# lean careful — favour defense and avoid slow, reckless commits.
		if deliberate:
			if cls == "defense":
				s += 0.2
			elif cls == "offense" and int(props.get("startup", 99)) > 14:
				s -= 0.15
		# Per-enemy adaptation (Mahoraga): keep what actually works against THIS
		# opponent and suppress what they reliably block, parry or whiff.
		# Spacing-bucket aware (a move that works up close is not boosted at
		# range), and the learned answer table now covers every class of
		# response — including evasive movement — not just defensive states.
		if enemy != null and key != "":
			var mj = enemy.my_move_adjustment(key, nm, enemy_w, bucket)
			s += float(mj)
			if pred_action != "":
				var cadj = enemy.counter_adjustment(key, pred_action, nm, cog_plast)
				if float(cadj) != 0.0:
					s += float(cadj) * (0.8 + 0.45 * enemy_w)
			# Vigilance + counter-exploration (v0.7.0): when the predicted
			# tactic is actually hurting us (hit rate x damage pressure) and a
			# candidate answers it by recorded property, weight that answer;
			# completely untested pairings get an exploration push so counters
			# can be DISCOVERED, not just reinforced after the fact.
			if pred_pressure >= 0.4 and pred_action != "" and not threat_props.empty():
				var rel := _counter_relevance(a, threat_props)
				if rel > 0.0:
					var cw := rel * (0.35 + 0.5 * clamp(pred_pressure, 0.0, 1.2))
					if not enemy.has_counter_data(key, pred_action, nm):
						cw += cog_explore * (0.5 + 0.5 * cog_plast) * rel
					s += cw * (0.6 + 0.4 * cog_defb)
		# Exact counter-play against the predicted / live incoming attack
		# (block height + parry timing, roll direction, brace type, push block).
		s += _defense_score(a, ctx, st, drv, defense, enemy_w, key)
		# Intentional mobility (v0.7.1): movement is a first-class decision,
		# scored by the NEXT-TURN STATE it produces — learned displacement (what
		# this exact move actually does, observed online via the effect model),
		# the resulting spacing alignment, elevation alignment, escape corridors
		# when threatened, momentum control, and follow-up options unlocked.
		# Damage-less "attack"-typed mod actions (dashes/teleports/repositioning
		# states) are routed here too — the effect model decides what they are,
		# not their type label. This is what keeps a modded character from
		# standing still and attacking into the void.
		if cls == "movement":
			var effd := _effect_delta(pid, nm)
			var eff_n := int(effd.get("n", 0))
			var align_now := _spacing_align(cog, dist)
			# Direction-agnostic prior: misaligned spacing makes repositioning
			# valuable even before this move's effect is known.
			s += 0.22 * cog_mob * clamp(1.0 - align_now, 0.0, 1.5)
			if eff_n > 0:
				var trust_e := clamp(float(eff_n) / 4.0, 0.0, 1.0)
				var dx_eff := float(effd.get("dx", 0.0)) * trust_e
				var dy_eff := float(effd.get("dy", 0.0)) * trust_e
				var dxs := float(ctx.get("opp_x", 0.0)) - float(ctx.get("my_x", 0.0))
				var new_dist := abs(dxs - dx_eff)
				var align_new := _spacing_align(cog, int(new_dist))
				s += cog_mob * clamp(align_new - align_now, -1.0, 1.0) * 0.9
				# Elevation alignment with the predicted foe.
				var achk: Dictionary = a.get("_aimchk", {})
				var opp_py := float(achk.get("pred_y", ctx.get("opp_y", 0.0)))
				var new_y := float(ctx.get("my_y", 0.0)) + dy_eff
				s += 0.18 * cog_mob * (1.0 - clamp(abs(new_y - opp_py) / 260.0, 0.0, 1.0))
				# Escape corridor: threatened + spacing-increasing = valuable.
				if threat >= 1 and new_dist > float(dist) + 10.0:
					s += 0.35 * cog_mob * cog_defb
				# Momentum control: braking a fast drift is control; being
				# carried helplessly while threatened is not.
				var my_vx := _vel_estimate(pid)
				if abs(my_vx) > 9.0:
					if dx_eff * my_vx < 0.0:
						s += 0.2 * cog_mob
					elif threat >= 1:
						s -= 0.25 * (1.0 + float(threat))
				# Follow-up options unlocked from the new position.
				if my_fast_reach > 0 and new_dist <= float(my_fast_reach) + 60.0:
					s += 0.15 * cog_mob
			# "No credible offense" pressure: when no attack can credibly
			# connect from here, movement/setup MUST outscore whiffing attacks
			# in place.
			if best_off_feas < 0.4:
				s += 0.55 * cog_mob * (1.0 - best_off_feas / 0.4)
			# Escape/losing pressure (v0.7.1): when the seat is behind or eating
			# recent damage, repositioning gets an explicit nudge — trading from
			# a losing position without changing spacing is how collapse looks.
			# This also breaks the movement cold-start: untried movement earns
			# its learned data here instead of never being sampled.
			if hp_diff < -60 or recent_dmg >= 40:
				s += 0.3 * cog_mob
			# Recovery safety: a slow reposition inside the foe's punish window.
			var f_start_mv := int(fast_off.get("startup", 9999))
			if f_start_mv < 9999 and (bool(fast_off.get("proj", false)) \
					or int(fast_off.get("reach", 0)) >= dist - 40):
				var m_anim := int(props.get("anim_length", 0))
				if m_anim > f_start_mv + 6:
					s -= clamp(float(m_anim - f_start_mv) / 30.0, 0.0, 1.0) \
							* (1.2 - 0.3 * cog_risk)
		# Same-answer repetition (v0.7.2): blocking the same way over and over
		# is the predictable turtle an opponent learns to beat — repeated
		# identical defensive answers get penalized so the agent shifts guard
		# height, parries, or evades instead of locking into one block.
		var dsx = _def_streak.get(pid, null)
		if typeof(dsx) == TYPE_DICTIONARY and int(dsx.get("n", 0)) >= 3:
			var dkx := _defense_kind(nm, props)
			if dkx != "" and dkx == String(dsx.get("kind", "")):
				s -= min(0.6, 0.15 * float(int(dsx.get("n", 0)) - 2))
		# Same-move penalty (history-based, recency-weighted) + usage balance.
		s -= _repetition_penalty(pid, nm)
		s -= _usage_penalty(pid, nm)
		s += _learned_score(a, ctx, st)
		# Tiny random tie-break removes first-in-dict-order bias.
		s += rand_range(-0.04, 0.04)
		# Carry the decision's extra facts on the candidate for outcome
		# tracking and metrics (candidates are rebuilt fresh every turn).
		a["_cls"] = cls
		a["_feas"] = feas
		a["_util"] = is_util
		scored.append({"cand": a, "score": s})
		if s > best_score:
			best_score = s
	_last_scores = scored
	if scored.empty():
		return null
	# Stochastic selection: when the top options are genuinely close, sample
	# among them with a softmax (temperature by threat) instead of always
	# taking the first argmax. A clear winner still wins deterministically.
	var top = scored[0]
	var second = null
	for i in range(1, scored.size()):
		var item = scored[i]
		if float(item["score"]) > float(top["score"]):
			second = top
			top = item
		elif second == null or float(item["score"]) > float(second["score"]):
			second = item
	if scored.size() == 1 or second == null:
		return top["cand"]
	var margin := float(top["score"]) - float(second["score"])
	if margin >= 1.0:
		return top["cand"]
	var temp := 0.26
	if threat >= 2:
		temp = 0.18
	elif threat == 0:
		temp = 0.30
	var cutoff := float(top["score"]) - 1.1
	var total := 0.0
	var pool := []
	for it in scored:
		if float(it["score"]) < cutoff:
			continue
		var w := exp((float(it["score"]) - float(top["score"])) / temp)
		if w < 0.002:
			continue
		pool.append({"cand": it["cand"], "w": w})
		total += w
	if total <= 0.0 or pool.empty():
		return top["cand"]
	var r := randf() * total
	var acc := 0.0
	for it in pool:
		acc += float(it["w"])
		if r <= acc:
			return it["cand"]
	return top["cand"]

# Classify a defensive candidate for exact counter-play planning.
func _defense_kind(name: String, props) -> String:
	var nm := String(name)
	if typeof(props) != TYPE_DICTIONARY:
		props = {}
	var title := String(props.get("title", ""))
	if bool(props.get("push_block", false)) or nm == "ParrySuper" or title == "Push Block":
		return "push"
	if bool(props.get("is_brace", false)) or int(props.get("counter_type", -1)) >= 0:
		var ct := int(props.get("counter_type", -1))
		if ct == 2:
			return "brace_grab"
		if ct == 1:
			return "brace_low"
		if ct == 0:
			return "brace_high"
		var low := (nm + " " + title).to_lower()
		if "throw" in low or "grab" in low:
			return "brace_grab"
		if "low" in low:
			return "brace_low"
		return "brace_high"
	# Parries and plain blocks are DISTINCT answers (v0.7.2): a well-timed
	# parry costs no chip damage and opens the biggest counterattack window,
	# while a block is the reliable-but-chippy fallback. They used to share
	# one kind, which is why the agent contented itself with blocking forever.
	if nm.begins_with("Parry") or nm == "ParryAir":
		return "parry"
	if title == "Block" or title == "Block Low":
		return "block"
	if nm.begins_with("Roll") or nm == "TechRoll" or nm == "SpotDodge" or "dodge" in title.to_lower():
		return "roll"
	if nm.begins_with("Getup"):
		return "getup"
	if "burst" in nm.to_lower() or title.to_lower() == "burst":
		return "burst"
	return ""

# Score a defensive option against the threat profile built in _context.
func _defense_score(a: Dictionary, ctx: Dictionary, st: Dictionary, drv: Dictionary,
		defense_w: float, enemy_w: float, key: String) -> float:
	var prof = ctx.get("profile", {})
	if typeof(prof) != TYPE_DICTIONARY:
		return 0.0
	var p := float(prof.get("p", 0.0))
	if p <= 0.01:
		return 0.0
	var kind := _defense_kind(String(a.get("name", "")), a.get("props", {}))
	if kind == "":
		return 0.0
	var high := float(prof.get("high", 0.0))
	var low := float(prof.get("low", 0.0))
	var grab := float(prof.get("grab", 0.0))
	var gb := float(prof.get("guard_break", 0.0))
	var proj := float(prof.get("projectile", 0.0))
	var parri := float(prof.get("parriable", 0.0))
	var timing := int(prof.get("timing", 0))
	var total_h := high + low
	var score := 0.0
	var dw := defense_w * p
	if kind == "block":
		var high_ok := high >= low
		var matched := high if high_ok else low
		var miss := total_h - matched
		score += (0.8 + 1.9 * matched) * dw
		score -= 2.4 * miss * dw
		score -= 2.4 * grab * dw
		score -= 1.0 * gb * dw
		if matched < 0.2:
			score -= 0.6 * dw
	elif kind == "parry":
		# Perfect-parry preference (v0.7.2): a parry timed to a PARRIABLE,
		# readable attack is the best answer — no chip damage, and the biggest
		# counterattack window. Without readable timing a mistimed parry is a
		# free hit, so the reliable block becomes the better answer instead.
		var conf := float(ctx.get("pred_confidence", 0.0))
		var parry_read := parri >= 0.22 and timing > 0
		var matched_p := high if high >= low else low
		var miss_p := total_h - matched_p
		if parry_read:
			score += (1.05 + 1.25 * parri + 0.55 * conf) * dw
			# Grabs beat parries like they beat blocks — a parry timed at a
			# grab is a free hit, so the grab mass must dominate the bonus.
			score -= 3.4 * grab * dw
			score -= 1.0 * gb * dw
			score -= 1.4 * miss_p * dw
		else:
			score += 0.3 * dw
			score -= 1.3 * dw
			score -= 2.6 * grab * dw
			score -= 1.4 * miss_p * dw
	elif kind == "push":
		var supers := int(ctx.get("supers", 0))
		if supers <= 0:
			return -1.5
		score += (1.35 + 1.45 * (1.0 - grab)) * dw
		if gb + total_h > 0.6:
			score += 0.35 * dw
		score -= 0.35
	elif kind == "roll":
		var escape := 0.8 + 0.8 * grab + 0.7 * proj + 0.3 * gb
		score += escape * dw
		if total_h > 0.3:
			score += 0.25 * dw
		if proj > 0.35:
			score += 0.35 * dw
		score -= 0.2 * (1.0 - p)
	elif kind == "brace_high":
		score += (1.7 * high * (1.0 + 0.8 * gb) + 0.35) * dw
		score -= 0.6 * (low + grab) * dw
	elif kind == "brace_low":
		score += (1.8 * low * (1.0 + 0.8 * gb) + 0.3) * dw
		score -= 0.6 * (high + grab) * dw
	elif kind == "brace_grab":
		score += (2.4 * grab + (0.35 if grab > 0.15 else -0.75)) * dw
	elif kind == "burst":
		if int(ctx.get("threat", 0)) >= 2:
			score += 0.7 * defense_w
	elif kind == "getup":
		if int(ctx.get("threat", 0)) >= 2:
			score += 0.5 * defense_w
	# Learned response reliability against this specific enemy's predicted action.
	if enemy != null and key != "" and String(ctx.get("pred_action", "")) != "" and kind != "":
		var r = enemy.response_adjustment(key, String(ctx.pred_action), String(a.get("name", "")))
		score += float(r) * 0.35 * (0.6 + 0.4 * enemy_w)
	return score

# Active playstyle profile (styles.gd), with a safe neutral fallback. Supports
# mixing: a primary style blended toward a secondary style (or "omni") by the
# configured blend amount, so e.g. flamboyant+zealot or "mix it all" works.
func _style_profile() -> Dictionary:
	if _styles == null:
		var s = load("res://pzx/styles.gd")
		if s != null:
			_styles = s.new()
	if _styles == null:
		return {}
	var primary := String(cfg.get_flag("style", "balanced")) if cfg != null else "balanced"
	if not _styles.is_valid(primary):
		primary = _styles.default_style()
	var base: Dictionary = _styles.profile(primary)
	var secondary := String(cfg.get_flag("style_mix", "")) if cfg != null else ""
	var blend := float(cfg.get_flag("style_blend", 0.0)) if cfg != null else 0.0
	if secondary != "" and _styles.is_valid(secondary) and blend > 0.0:
		base = _styles.blend(base, _styles.profile(secondary), blend)
	return base

# How "dramatic" a move is — what the flamboyant styles reward.
func _flashiness(props: Dictionary) -> float:
	var f := 0.3 * clamp(float(props.get("damage", 0)) / 100.0, 0.0, 1.5)
	if bool(props.get("knockdown", false)):
		f += 0.4
	if bool(props.get("wall_slam", false)):
		f += 0.5
	if bool(props.get("super_effect", false)):
		f += 0.5
	if bool(props.get("multi_hit", false)):
		f += 0.3
	if bool(props.get("launch", false)):
		f += 0.3
	return f

# Exploratory styles bonus rarer (less-learned) moves to speed up adaptation.
func _style_explore(a: Dictionary, st: Dictionary) -> float:
	var e := float(st.get("explore", 0.0))
	if e <= 0.0:
		return 0.0
	# The personality's adaptiveness drive scales exploration too.
	var drv := _personality_drives()
	e *= float(drv.get("adapt", 1.0))
	if e <= 0.0:
		return 0.0
	var n := 0
	if adapt != null:
		n = int(adapt.counts.get(String(a.get("name", "")), 0))
	return e * (1.0 / (1.0 + float(n)))

# The active personality's drive vector (from the goals/motivation module), or
# an empty dict (callers treat missing drives as neutral 1.0).
func _personality_drives() -> Dictionary:
	if goals != null:
		return goals.drives()
	return {}

# Humanizer: how long to "deliberate" before committing this turn, in ms.
# A person playing a fighting game doesn't lock in instantly — they weigh
# options for a couple of seconds. This returns a randomized pause in
# [min, max] with the occasional longer hesitation, so the timing never looks
# patterned. Returns 0 when humanising is off. Kept well under the 30s turn
# timer so it can never stall a turn.
func _human_delay_ms() -> int:
	if cfg == null or not bool(cfg.get_flag("humanize", true)):
		return 0
	var lo: int = int(cfg.get_flag("humanize_min_ms", 3000))
	var hi: int = int(cfg.get_flag("humanize_max_ms", 5500))
	if hi < lo:
		hi = lo
	if lo < 0:
		lo = 0
	var span: int = hi - lo + 1
	if span < 1:
		span = 1
	var d: int = lo + randi() % span
	# ~12% of the time, hesitate a little longer (the "+" past the base range).
	if randf() < 0.12:
		d += 400 + randi() % 2100
	if d > 12000:
		d = 12000
	return d

# Combined learned adjustment: per-action linear model + optional neural net.
func _learned_score(a: Dictionary, ctx: Dictionary, st: Dictionary) -> float:
	var s := 0.0
	if adapt != null:
		s += float(adapt.score_adjust(String(a.name), ctx)) * 0.5
	if neural != null:
		s += float(neural.predict(ctx, a.get("props", {}), st)) * 0.65
	return s

func _adapt_reward(action: String, ctx: Dictionary, r: float, pid: int = 0):
	var adaptivity := float(cfg.get_flag("adaptivity", 0.5)) if cfg != null else 0.5
	if adapt != null:
		var c := ctx.duplicate()
		c["adaptivity"] = adaptivity
		adapt.reward(action, c, r)
	if neural != null:
		var props: Dictionary = {}
		if pid != 0:
			props = last_move_props.get(pid, {}).get(action, {})
		if props.empty():
			props = props_by_name.get(action, {})
		# The net learns under the active style mix, so it adapts to the persona.
		neural.learn(ctx, props, _style_profile(), r, adaptivity)

func _context(fighter, opp) -> Dictionary:
	var ctx := {
		"dist": 300, "hp_diff": 0, "threat": 0, "counter": false,
		"meter": 0, "meter_max": 100, "punish": false,
		"stagnant": false, "momentum": 0.0, "max_hp": 1500, "pred_category": "",
		"deliberate": false, "surprise": 0.0, "supers": 0,
		"enemy_key": "", "pred_action": "", "pred_confidence": 0.0,
		"pred_probs": {}, "pred_cat_probs": {}, "incoming": {}, "profile": {},
		"advantage": false,
		# v0.7.0 spatial-temporal + cognitive context:
		"my_x": 0.0, "my_y": 0.0, "opp_x": 0.0, "opp_y": 0.0,
		"opp_vx": 0.0, "opp_airborne": false, "bucket": "mid",
		"cog": {}, "stuck": false, "recent_dmg": 0,
		# v0.7.1 trajectory context:
		"opp_vy": 0.0, "gravity": 0.0, "turn": 0,
	}
	if fighter == null:
		return ctx
	var pid := _player_id(fighter)
	ctx.hp_diff = int(_field(fighter, "hp", 0)) - int(_field(opp, "hp", 0))
	ctx.max_hp = max(int(_field(fighter, "MAX_HEALTH", 1500)), 1)
	ctx.meter = int(_field(fighter, "super_meter", 0))
	ctx.supers = int(_field(fighter, "supers_available", 0))
	var fp = _fighter_pos(fighter)
	var op = _fighter_pos(opp)
	if fp != null and op != null:
		ctx.dist = int(abs(float(fp.x) - float(op.x)))
		ctx.my_x = float(fp.x)
		ctx.my_y = float(fp.y)
		ctx.opp_x = float(op.x)
		ctx.opp_y = float(op.y)
	# Airborne only when confirmed (is_grounded false); unknown => treated as
	# grounded so missing data never fabricates a vertical mismatch.
	var gr = _call(opp, "is_grounded", [])
	ctx.opp_airborne = gr != null and not bool(gr)
	# Opponent velocity in px per sim tick (position history is sampled once
	# per tick, so it composes directly with startup in ticks) + the learned
	# gravity of this opponent's airborne arcs (v0.7.1).
	var opp_seat := (pid % 2) + 1
	var opp_vel = _traj_velocities(opp_seat)
	ctx.opp_vx = float(opp_vel.vx)
	ctx.opp_vy = float(opp_vel.vy)
	ctx.gravity = _traj_gravity(opp_seat)
	ctx.turn = int(_seat_turn.get(pid, 0))
	# Spacing bucket (same thresholds the enemy model conditions on).
	var d0 := int(ctx.get("dist", 300))
	ctx.bucket = "close" if d0 <= 110 else ("mid" if d0 <= 280 else "far")
	# Canonical cognitive parameters (style x personality -> structural levers).
	ctx.cog = _cog_params()
	# "Being comboed": recent damage + hostile opponent state + not actionable.
	ctx.recent_dmg = _recent_dmg(pid)
	ctx.stuck = _being_comboed(pid)
	var o = _obs(pid)
	var last_opp := String(o.get("last_action", ""))
	ctx.counter = last_opp != "" and _is_slow_move(last_opp)
	ctx.stagnant = bool(_stagnant.get(pid, false))
	ctx.momentum = float(momentum.get(pid, 0.0))
	var wm = _wm(pid)
	if wm != null:
		ctx.surprise = wm.surprise()
		ctx.deliberate = _metacognition_deliberate(pid)
	var key := _opp_key(pid, opp)
	ctx.enemy_key = key
	if enemy != null and key != "":
		var pred = enemy.predict(key, ctx, props_by_name)
		ctx.pred_probs = pred.get("probs", {})
		ctx.pred_action = String(pred.get("action", ""))
		ctx.pred_confidence = float(pred.get("confidence", 0.0))
		ctx.pred_category = String(pred.get("category", ""))
		ctx.pred_cat_probs = pred.get("cat_probs", {})
		var inc = enemy.predict_incoming(key, ctx, props_by_name)
		ctx.incoming = inc
		# Conditional incoming profile: among predicted attacks, what heights /
		# properties do they have? p is the probability mass on offense, damped
		# by how much evidence the per-enemy model has (so one stray move nudges,
		# a confirmed habit drives the defense).
		var mass := float(inc.get("mass", 0.0))
		if mass > 0.001:
			var inv := 1.0 / mass
			var trust := clamp(float(int(pred.get("total", 0))) / 4.0, 0.35, 1.0)
			var p_eff := clamp(mass * (0.55 + 0.45 * trust), 0.0, 1.0)
			ctx.profile = {
				"p": p_eff,
				"high": float(inc.get("high", 0.0)) * inv,
				"low": float(inc.get("low", 0.0)) * inv,
				"grab": float(inc.get("grab", 0.0)) * inv,
				"guard_break": float(inc.get("guard_break", 0.0)) * inv,
				"projectile": float(inc.get("projectile", 0.0)) * inv,
				"parriable": float(inc.get("parriable", 0.0)) * inv,
				"timing": int(inc.get("timing", 0)),
				"fast": float(inc.get("fast_mass", 0.0)) * inv,
			}
	if String(ctx.pred_category) == "":
		ctx.pred_category = _predict_opp_category(pid)
	# Frame advantage: opponent stuck in recovery, or we just guarded. A perfect
	# parry opens a longer counterattack window than a plain block (v0.7.2).
	var now_tick := int(_field(game, "current_tick", 0))
	var guard_w := 10
	if String(_last_guard_kind.get(pid, "")) == "parry":
		guard_w = 14
	if now_tick - int(_last_guard_tick.get(pid, -999)) <= guard_w:
		ctx.advantage = true
	ctx.punish = _in_punish_window(opp)
	ctx.threat = _threat_level(fighter, opp, ctx)
	return ctx

# Metacognition (GPACA section 15): decide whether this turn is worth extra
# care. True when the opponent did something the belief did not expect, or the
# belief itself is not yet trustworthy. The learner can never switch this off.
func _metacognition_deliberate(pid: int) -> bool:
	var wm = _wm(pid)
	if wm == null:
		return false
	# Needs some history before surprise means anything.
	if wm.sample_count() < 5:
		return false
	# High surprise (a big jump over the running baseline) => deliberate.
	if wm.surprise() > 3.0:
		return true
	# A recently-detected pattern change => re-evaluate carefully.
	if wm.change_count() > 0 and wm.confidence() < 0.5:
		return true
	# Low confidence overall => be cautious.
	if wm.confidence() < 0.25:
		return true
	return false

# GPACA workspace: drop the items that matter for this decision into the bounded
# scratchpad so the reasoning/proposal stages read from one place.
func _fill_workspace(fighter, opp, ctx: Dictionary):
	if workspace == null:
		return
	workspace.reset()
	var pid := _player_id(fighter)
	# Goals and constraints are pinned (never evicted).
	if goals != null:
		workspace.put("goal", "goal", goals.goal, 1.0, true)
		for c in goals.constraints:
			workspace.put("constraint:" + String(c.id), "constraint", c.rule, 1.0, true)
	# Percepts with salience.
	workspace.put("threat", "percept", ctx.get("threat", 0), 0.5 + 0.3 * float(ctx.get("threat", 0)))
	workspace.put("punish", "percept", bool(ctx.get("punish", false)), 0.9 if bool(ctx.get("punish", false)) else 0.2)
	workspace.put("dist", "percept", ctx.get("dist", 300), 0.4)
	workspace.put("prediction", "percept", String(ctx.get("pred_category", "")), 0.6)
	workspace.put("pred_action", "percept", String(ctx.get("pred_action", "")), 0.55)
	workspace.put("stagnant", "percept", bool(ctx.get("stagnant", false)), 0.7 if bool(ctx.get("stagnant", false)) else 0.2)
	workspace.put("surprise", "percept", float(ctx.get("surprise", 0.0)), 0.6)
	# Active drives (the personality).
	if goals != null:
		workspace.put("drives", "drive", goals.drives(), 0.8, true)

# Predict the opponent's next move category from its observed habit. Returns ""
# when there isn't enough data or no clear dominant pattern. Prefers the world
# model's belief (which also tracks surprise and pattern changes).
func _predict_opp_category(pid: int) -> String:
	var wm = _wm(pid)
	if wm != null:
		return wm.dominant_category()
	var o = _obs(pid)
	var total := int(o.get("total", 0))
	if total < 4:
		return ""
	var best := ""
	var best_n := 0
	var cc = o.get("cat_counts", {})
	if typeof(cc) != TYPE_DICTIONARY:
		return ""
	for cat in cc:
		var n := int(cc[cat])
		if n > best_n:
			best_n = n
			best = String(cat)
	# Only commit to a prediction when it is a clear habit (>= 40% of samples).
	if best == "" or best_n * 5 < total * 2:
		return ""
	return best

func _threat_level(fighter, opp, ctx: Dictionary) -> int:
	if opp == null:
		return 0
	var cs = _call(opp, "current_state", [])
	var sname := ""
	if cs != null and typeof(cs) == TYPE_OBJECT:
		sname = String(_field(cs, "name", ""))
	var dist := int(ctx.get("dist", 300))
	var hostile := _classify_action(sname) == "offense"
	# Live projectiles aimed at us raise the threat.
	for p in projectiles:
		if p != null and _field(p, "host", null) == opp:
			return 2
	if hostile and dist < 220:
		return 2
	if hostile and dist < 420:
		return 1
	# Incoming prediction: the per-enemy model's probability mass on attacks.
	# Selection is simultaneous, so the opponent's CURRENT state is stale — the
	# predicted next action is the real threat signal.
	var inc = ctx.get("incoming", null)
	if typeof(inc) == TYPE_DICTIONARY:
		var mass := float(inc.get("mass", 0.0))
		var prof = ctx.get("profile", null)
		var p_eff := mass
		if typeof(prof) == TYPE_DICTIONARY:
			p_eff = float(prof.get("p", mass))
		if mass > 0.001:
			var fast_ratio := float(inc.get("fast_mass", 0.0)) / mass
			var top_a := String(inc.get("top_action", ""))
			var top_p := float(inc.get("top_p", 0.0))
			var reach_ok := true
			var pr = props_by_name.get(top_a, null)
			if typeof(pr) == TYPE_DICTIONARY:
				var reach := int(pr.get("reach", 0))
				# Reachability applies to EVERY non-projectile threat, grabs
				# included: a predicted grab from across the stage is not a
				# threat-2 event. Grabs with no recorded reach fall back to the
				# close-spacing band (they cannot be verified as long-range).
				if not bool(pr.get("projectile", false)):
					if reach > 0:
						if reach < dist - 60:
							reach_ok = false
					elif bool(pr.get("is_grab", false)) and dist > 110:
						reach_ok = false
			if p_eff >= 0.40 and (top_p >= 0.14 or fast_ratio >= 0.5):
				if reach_ok or p_eff >= 0.58:
					return 2
				return 1
			if p_eff >= 0.22:
				return 1
	return 0

func _in_punish_window(opp) -> bool:
	if opp == null:
		return false
	var pid := _player_id(opp)
	if pid == 0 or not _st_key.has(pid) or _st_key[pid] == "":
		return false
	var st = state_dur.get(_st_key[pid], null)
	if st == null or typeof(st) != TYPE_DICTIONARY:
		return false
	var avg := float(st.get("total", 0)) / max(float(st.get("count", 0)), 1.0)
	if avg < 6.0:
		return false
	var cur := float(OS.get_ticks_msec() - int(_st_start[pid]))
	return cur > avg * 1.4

func _is_slow_move(action: String) -> bool:
	var st = state_dur.get(action, null)
	if st == null or typeof(st) != TYPE_DICTIONARY:
		return false
	var avg := float(st.get("total", 0)) / max(float(st.get("count", 0)), 1.0)
	return avg > 18.0

# ---------------------------------------------------------------- v0.7.0 helpers

# Horizontal velocity estimate for a seat, in px per sim tick, from the sampled
# position history (negative = moving left). Clamped to sane bounds.
func _vel_estimate(pid: int) -> float:
	var hist = _pos_hist.get(pid, [])
	if typeof(hist) != TYPE_ARRAY or hist.size() < 3:
		return 0.0
	var n = hist.size()
	var back = min(6, int(n) - 1)
	var a := float(hist[n - 1])
	var b := float(hist[n - 1 - back])
	return clamp((a - b) / float(back), -24.0, 24.0)

# Fighter position read that works across position representations: this
# game's BaseObj.get_pos() returns a {x, y} Dictionary (fixed-point data
# model), while other builds/versions may expose a Vector2 (get_pos or
# get_pos_visual). The old code checked `typeof == TYPE_VECTOR2` everywhere
# and therefore NEVER saw a position — dist defaulted to 300, positions to 0,
# velocities to 0, and every spatial mechanism ran on phantom data. All read
# sites now normalize through this helper; null when genuinely unreadable.
func _fighter_pos(f):
	if f == null or typeof(f) != TYPE_OBJECT:
		return null
	var p = _call(f, "get_pos", [])
	if p != null and typeof(p) == TYPE_DICTIONARY:
		return {"x": float(p.get("x", 0)), "y": float(p.get("y", 0))}
	if p != null and typeof(p) == TYPE_VECTOR2:
		return {"x": float(p.x), "y": float(p.y)}
	var pv = _call(f, "get_pos_visual", [])
	if pv != null and typeof(pv) == TYPE_VECTOR2:
		return {"x": float(pv.x), "y": float(pv.y)}
	return null

# trajectory.gd accessors (static helpers; lazily loaded once).
func _traj_get():
	if _traj_script == null:
		_traj_script = load("res://pzx/trajectory.gd")
	return _traj_script

func _traj_velocities(pid: int) -> Dictionary:
	var ts = _traj_get()
	if ts == null:
		return {"vx": 0.0, "vy": 0.0}
	return ts.velocities(_pos_hist.get(pid, []), _y_hist.get(pid, []), 6)

func _traj_gravity(pid: int) -> float:
	var ts = _traj_get()
	if ts == null:
		return 0.0
	return float(ts.gravity_from(_grav_deltas.get(pid, [])))

# Canonical cognitive parameter vector for the current style/personality mix.
var _cog_inst = null

func _cog_params() -> Dictionary:
	var base := {
		"risk": 1.0, "horizon": 1.0, "thrift": 1.0, "initiative": 1.0,
		"spacing": 1.0, "plasticity": 1.0, "defense_bias": 1.0, "mobility": 1.0,
		"combo": 1.0, "explore": 0.3, "patience": 1.0, "flash": 0.3,
	}
	if _cog_inst == null:
		var cs = load("res://pzx/cogparams.gd")
		if cs != null:
			_cog_inst = cs.new()
	if _cog_inst != null:
		var d = _cog_inst.derive(_style_profile(), _personality_drives())
		if typeof(d) == TYPE_DICTIONARY:
			return d
	return base

# Damage taken by `pid` in the last 60 sim ticks (the "under pressure" signal).
func _recent_dmg(pid: int) -> int:
	var arr = _dmg_recent.get(pid, [])
	if typeof(arr) != TYPE_ARRAY:
		return 0
	var now := int(_field(game, "current_tick", 0))
	var sum := 0
	for e in arr:
		if typeof(e) == TYPE_ARRAY and e.size() >= 2 and now - int(e[0]) <= 60:
			sum += int(e[1])
	return sum

# True when we are visibly being comboed: recent chip damage, the opponent is
# in an offensive state, and we are not interruptible. All observable through
# generic state — no move or character knowledge involved.
func _being_comboed(pid: int) -> bool:
	if _recent_dmg(pid) < 8:
		return false
	var me = _player(game, pid)
	if me == null:
		return false
	if bool(_field(me, "state_interruptable", true)):
		return false
	var opp = _player(game, (pid % 2) + 1)
	if opp == null:
		return false
	return _classify_action(_state_name(opp)) == "offense"

# The opponent's fastest offense that can reach the current spacing (projectiles
# count regardless of distance). One pass over their move list per decision.
func _fastest_offense(opp_pid: int, dist: int) -> Dictionary:
	var out := {"startup": 9999, "reach": 0, "proj": false}
	var per = last_move_props.get(opp_pid, {})
	if typeof(per) != TYPE_DICTIONARY:
		return out
	for nm in per:
		var p = per[nm]
		if typeof(p) != TYPE_DICTIONARY:
			continue
		var t := int(p.get("type", -1))
		if t < 1 or t > 3:
			continue
		if int(p.get("damage", 0)) <= 0:
			continue
		if String(p.get("change_stance_to", "")) != "" and int(p.get("damage", 0)) <= 0:
			continue  # utility state, not an attack
		var is_proj := bool(p.get("projectile", false))
		var reach := int(p.get("reach", 0))
		if not is_proj and reach > 0 and reach < dist - 80:
			continue  # cannot reach from here
		var st := int(p.get("startup", 9999))
		if st < 0:
			continue
		if st < int(out.get("startup", 9999)):
			out = {"startup": st, "reach": reach, "proj": is_proj}
	return out

# Spatial-temporal feasibility prior for an offensive candidate, in [0,1]:
# how likely its hit envelope intersects the opponent's reachable space during
# the move's active window. Horizontal: recorded reach (+ self-propelled travel)
# vs the opponent's PREDICTED position at mid-active (velocity extrapolation,
# clamped). Vertical: the move's recorded coverage flags vs the opponent's
# confirmed elevation — a ground-only sweep under a confirmed-airborne foe (or
# an anti-air used on a grounded foe) scores near zero. Projectiles travel, so
# only the vertical check applies. Missing data never fabricates a mismatch.
func _feasibility(a: Dictionary, ctx: Dictionary) -> float:
	var props: Dictionary = a.get("props", {})
	if props.empty():
		return 0.75  # no data: neutral prior, let learning decide
	var is_proj := bool(props.get("projectile", false))
	var is_grab := bool(props.get("is_grab", false))
	var startup = max(int(props.get("startup", 0)), 0)
	var active = max(int(props.get("active", 0)), 0)
	var reach = max(int(props.get("reach", 0)), 0)
	var travel = max(int(props.get("force_speed", 0)), 0)
	var t = float(startup + active / 2)
	# Predicted opponent position at mid-active (velocity + learned gravity).
	var pred_x = float(ctx.get("opp_x", 0.0))
	var pred_y = float(ctx.get("opp_y", 0.0))
	var ts = _traj_get()
	if ts != null:
		var pr = ts.project(ctx.get("opp_x", 0.0), ctx.get("opp_y", 0.0),
				ctx.get("opp_vx", 0.0), ctx.get("opp_vy", 0.0),
				ctx.get("gravity", 0.0), t)
		var base_ox = float(ctx.get("opp_x", 0.0))
		pred_x = clamp(float(pr.x), base_ox - 260.0, base_ox + 260.0)
		pred_y = float(pr.y)
	var p := 1.0
	if not is_proj:
		var dist_at = abs(pred_x - float(ctx.get("my_x", 0.0)))
		var eff = float(reach + travel)
		# Soft horizontal overlap: full credit when the envelope covers the
		# predicted position plus a body allowance; fades out over 70px.
		p = clamp((eff + 26.0 - dist_at) / 70.0, 0.0, 1.0)
	# Vertical coverage flags (recorded geometry beats estimation)...
	var has_cov := bool(props.get("coverage_air", false)) \
			or bool(props.get("coverage_ground", false)) \
			or bool(props.get("coverage_stand", false))
	if has_cov:
		if bool(ctx.get("opp_airborne", false)):
			if not bool(props.get("coverage_air", false)) and not bool(props.get("hits_otg", false)):
				p *= 0.12
		else:
			if not bool(props.get("coverage_ground", false)) and not bool(props.get("coverage_stand", false)):
				p *= 0.12
	# ...then the elevation band: a flat move with no air coverage cannot
	# reach a confirmed-airborne target outside its band — PROJECTILES
	# INCLUDED (this is what kills shots fired straight under floaters, which
	# the old flat "projectiles always feasible" rule waved through).
	if bool(ctx.get("opp_airborne", false)) and not is_grab \
			and not bool(props.get("coverage_air", false)) \
			and not bool(props.get("hits_otg", false)):
		var dy = abs(pred_y - float(ctx.get("my_y", 0.0)))
		var band = 60.0 + float(reach) * 0.25
		if dy > band:
			p *= clamp(1.0 - (dy - band) / 160.0, 0.08, 1.0)
	return p

# Structural (property-level) relevance of a candidate as an answer to the
# predicted incoming action. Pure relation between the two moves' recorded
# properties — no move names, no characters. Returns a bonus weight in [0,1].
func _counter_relevance(a: Dictionary, threat_props) -> float:
	var props: Dictionary = a.get("props", {})
	var tp: Dictionary = threat_props if typeof(threat_props) == TYPE_DICTIONARY else {}
	if tp.empty():
		return 0.0
	var cls := _classify_cand(a)
	var t_startup := int(tp.get("startup", -1))
	var t_grab := bool(tp.get("is_grab", false))
	var t_proj := bool(tp.get("projectile", false))
	var t_fast := t_startup >= 0 and t_startup <= 6
	var my_startup := int(props.get("startup", -1))
	var my_fast := my_startup >= 0 and (t_startup < 0 or my_startup <= t_startup)
	var r := 0.0
	if t_grab:
		# Grabs are beaten by grab-immune tools, displacement, or a faster hit.
		# Evasive rolls/dodges count even when their raw type says otherwise
		# (they are defense-class tools that create distance).
		if bool(props.get("beats_grab", false)):
			r += 0.5
		if (cls == "movement" and int(props.get("force_speed", 0)) != 0) \
				or _defense_kind(String(a.get("name", "")), props) == "roll":
			r += 0.35
		if cls == "offense" and my_fast:
			r += 0.25
	elif t_proj:
		if bool(props.get("no_collision", false)):
			r += 0.5
		if bool(props.get("hits_projectiles", false)):
			r += 0.4
		if cls == "offense" and my_fast:
			r += 0.2
	else:
		if t_fast:
			# Fast incoming: evasive/invulnerable tools and faster pokes.
			if bool(props.get("no_collision", false)) or bool(props.get("backdash_iasa", false)):
				r += 0.45
			if cls == "offense" and my_fast:
				r += 0.2
			if cls == "defense":
				r += 0.25
		else:
			# Slow/heavy incoming: punish the recovery, or don't be there.
			if cls == "offense" and my_fast:
				r += 0.4
			if cls == "movement":
				r += 0.2
			if cls == "defense":
				r += 0.2
	if r <= 0.0 and cls == "defense":
		r = 0.15  # generic defensive readiness beats nothing in particular
	return clamp(r, 0.0, 1.0)

# Spacing alignment of a distance with the profile's preferred band, via
# cogparams (falls back to neutral when the module is unavailable).
func _spacing_align(cog, d: int) -> float:
	if _cog_inst != null:
		return float(_cog_inst.spacing_alignment(cog if typeof(cog) == TYPE_DICTIONARY else {}, d))
	return 0.0

# ---------------------------------------------------------------- metrics

func _blank_metrics() -> Dictionary:
	return {
		"start_tick": int(_field(game, "current_tick", 0)),
		"seats": {1: {"events": []}, 2: {"events": []}},
	}

# One metric event: [tick, type, action, value?]. Types: commit, whiff,
# unforced_whiff, res_use, res_waste, hit, conv, dmg, def, def_shift.
func _metric_event(pid: int, typ: String, action: String = "", value: int = 0):
	var m = _metrics
	if typeof(m) != TYPE_DICTIONARY or m.empty():
		return
	var seats = m.get("seats", null)
	if typeof(seats) != TYPE_DICTIONARY:
		return
	var se = seats.get(pid, null)
	if typeof(se) != TYPE_DICTIONARY:
		return
	var ev = se.get("events", null)
	if typeof(ev) != TYPE_ARRAY:
		ev = []
		se["events"] = ev
	if ev.size() < 4000:
		if value != 0:
			ev.append([int(_field(game, "current_tick", 0)), typ, action, value])
		else:
			ev.append([int(_field(game, "current_tick", 0)), typ, action])

func _entropy(dist: Dictionary) -> float:
	var total := 0
	for k in dist:
		total += int(dist[k])
	if total <= 0:
		return 0.0
	var h := 0.0
	for k in dist:
		var p := float(int(dist[k])) / float(total)
		if p > 0.0:
			h -= p * log(p)
	return h

# Jensen-Shannon divergence (nats, 0..ln2) between two count distributions.
func _js_div(a: Dictionary, b: Dictionary) -> float:
	var ta := 0
	var tb := 0
	for k in a:
		ta += int(a[k])
	for k in b:
		tb += int(b[k])
	if ta <= 0 or tb <= 0:
		return 0.0
	var keys := {}
	for k in a:
		keys[String(k)] = true
	for k in b:
		keys[String(k)] = true
	var js := 0.0
	for k in keys:
		var p := float(int(a.get(k, 0))) / float(ta)
		var q := float(int(b.get(k, 0))) / float(tb)
		var m := 0.5 * (p + q)
		if p > 0.0:
			js += 0.5 * p * log(p / m)
		if q > 0.0:
			js += 0.5 * q * log(q / m)
	return max(js, 0.0)

# Full early/late analysis of the match event logs. The split point is the
# median tick of all events, so both windows carry equal observation weight.
func _analyse_metrics() -> Dictionary:
	var all_ticks := []
	for pid in [1, 2]:
		var seats = _metrics.get("seats", null)
		if typeof(seats) != TYPE_DICTIONARY:
			continue
		var se = seats.get(pid, null)
		if typeof(se) != TYPE_DICTIONARY:
			continue
		var ev = se.get("events", null)
		if typeof(ev) != TYPE_ARRAY:
			continue
		for e in ev:
			if typeof(e) == TYPE_ARRAY and e.size() >= 1:
				all_ticks.append(int(e[0]))
	if all_ticks.empty():
		return {}
	all_ticks.sort()
	var mid := int(all_ticks[all_ticks.size() / 2])
	var out := {"mid_tick": mid, "seats": {}}
	for pid in [1, 2]:
		var seat_out := {}
		for window in ["early", "late"]:
			var stats := {
				"commits": {}, "dmg_by": {}, "whiffs": 0, "unforced": 0,
				"res_uses": 0, "res_waste": 0, "hits": 0, "convs": 0,
				"def_shifts": 0, "def_repeats": 0, "events": 0,
				# v0.7.1 additions:
				"move_evals": 0, "move_dx_sum": 0, "late": 0, "wrong_dir": 0,
				"elev_miss": 0, "res_open": 0, "mspends": 0,
				"combos": 0, "combo_len_sum": 0, "combo_len_max": 0,
			}
			var seats = _metrics.get("seats", null)
			var se = seats.get(pid, null)
			var ev = se.get("events", null) if typeof(se) == TYPE_DICTIONARY else null
			if typeof(ev) == TYPE_ARRAY:
				for e in ev:
					if typeof(e) != TYPE_ARRAY or e.size() < 3:
						continue
					var tick := int(e[0])
					var typ := String(e[1])
					var act := String(e[2])
					var early := tick < mid
					if (window == "early") != early:
						continue
					stats["events"] = int(stats["events"]) + 1
					if typ == "commit":
						var cd = stats["commits"]
						cd[act] = int(cd.get(act, 0)) + 1
					elif typ == "dmg":
						var val := int(e[3]) if e.size() >= 4 else 0
						var db = stats["dmg_by"]
						db[act] = int(db.get(act, 0)) + val
					elif typ == "whiff":
						stats["whiffs"] = int(stats["whiffs"]) + 1
					elif typ == "unforced_whiff":
						stats["unforced"] = int(stats["unforced"]) + 1
					elif typ == "res_use":
						stats["res_uses"] = int(stats["res_uses"]) + 1
					elif typ == "res_waste":
						stats["res_waste"] = int(stats["res_waste"]) + 1
					elif typ == "hit":
						stats["hits"] = int(stats["hits"]) + 1
					elif typ == "conv":
						stats["convs"] = int(stats["convs"]) + 1
					elif typ == "def_shift":
						stats["def_shifts"] = int(stats["def_shifts"]) + 1
					elif typ == "def":
						# Every threatened defense counts; a shift is also a
						# "def", so repeats = def_total - shifts (computed below).
						stats["def_repeats"] = int(stats["def_repeats"]) + 1
					elif typ == "meval":
						stats["move_evals"] = int(stats["move_evals"]) + 1
						var mv := int(e[3]) if e.size() >= 4 else 0
						stats["move_dx_sum"] = int(stats["move_dx_sum"]) + abs(mv)
					elif typ == "late_arrival":
						stats["late"] = int(stats["late"]) + 1
					elif typ == "wrong_dir":
						stats["wrong_dir"] = int(stats["wrong_dir"]) + 1
					elif typ == "elev_miss":
						stats["elev_miss"] = int(stats["elev_miss"]) + 1
					elif typ == "res_open":
						stats["res_open"] = int(stats["res_open"]) + 1
					elif typ == "mspend":
						stats["mspends"] = int(stats["mspends"]) + 1
					elif typ == "combo":
						stats["combos"] = int(stats["combos"]) + 1
						var cl := int(e[3]) if e.size() >= 4 else 0
						stats["combo_len_sum"] = int(stats["combo_len_sum"]) + cl
						if cl > int(stats["combo_len_max"]):
							stats["combo_len_max"] = cl
			var commits: Dictionary = stats["commits"]
			var dmg_by: Dictionary = stats["dmg_by"]
			var dmg_total := 0
			var dmg_top := 0
			for k in dmg_by:
				dmg_total += int(dmg_by[k])
				dmg_top = max(dmg_top, int(dmg_by[k]))
			var whiffs := int(stats["whiffs"])
			var offenses := 0
			for k in commits:
				# offense-ish commits = everything that is not defense/movement
				offenses += int(commits[k])
			seat_out[window] = {
				"entropy": round(_entropy(commits) * 1000.0) / 1000.0,
				"top1_damage_share": round(float(dmg_top) / float(max(dmg_total, 1)) * 1000.0) / 1000.0,
				"whiff_rate": round(float(whiffs) / float(max(offenses, 1)) * 1000.0) / 1000.0,
				"unforced_whiff_rate": round(float(int(stats["unforced"])) / float(max(offenses, 1)) * 1000.0) / 1000.0,
				"resource_waste_rate": round(float(int(stats["res_waste"])) / float(max(int(stats["res_uses"]), 1)) * 1000.0) / 1000.0,
				"conversion_rate": round(float(int(stats["convs"])) / float(max(int(stats["hits"]), 1)) * 1000.0) / 1000.0,
				"counter_shift_rate": round(float(int(stats["def_shifts"])) / float(max(int(stats["def_repeats"]), 1)) * 1000.0) / 1000.0,
				"commits_total": int(stats["events"]),
				# v0.7.1: movement health, late-arrival, aim correctness,
				# opening waste, meter spending, combo length.
				"movement_ratio": round(float(int(stats["move_evals"])) / float(max(int(stats["events"]), 1)) * 1000.0) / 1000.0,
				"avg_distance_change": round(float(int(stats["move_dx_sum"])) / float(max(int(stats["move_evals"]), 1))),
				"late_arrivals": int(stats["late"]),
				"wrong_dir_misses": int(stats["wrong_dir"]),
				"elev_misses": int(stats["elev_miss"]),
				"opening_resource_waste": int(stats["res_open"]),
				"meter_spends": int(stats["mspends"]),
				"avg_combo_len": round(float(int(stats["combo_len_sum"])) / float(max(int(stats["combos"]), 1)) * 100.0) / 100.0,
				"max_combo_len": int(stats["combo_len_max"]),
				"top_actions": _top_n(commits, 5),
				"dmg_by_action": dmg_by,
			}
		# Non-event counters (match-wide): filtered/skipped mod actions and
		# data-UI parameters the widgets rejected or defaulted.
		var scw = _seat_counters.get(pid, null)
		if typeof(scw) == TYPE_DICTIONARY:
			var sn_raw = scw.get("skip_names", {})
			var sr_raw = scw.get("skip_reasons", {})
			seat_out["matchwide"] = {
				"skipped_actions": int(scw.get("skipped", 0)),
				"top_skipped": _top_n(sn_raw if typeof(sn_raw) == TYPE_DICTIONARY else {}, 8),
				"skip_reasons": sr_raw if typeof(sr_raw) == TYPE_DICTIONARY else {},
				"move_cands": int(scw.get("move_cands", 0)),
				"param_defaulted": int(scw.get("param_defaulted", 0)),
				"cap_turns": int(scw.get("cap_turns", 0)),
				"max_supers": int(scw.get("max_supers", 0)),
			}
		out["seats"][pid] = seat_out
	# Per-turn decision latency (v0.7.1): avg / p95 / max in ms.
	if _lat_n > 0:
		var ring_sorted = _lat_ring.duplicate()
		ring_sorted.sort()
		var p95_idx := int(float(ring_sorted.size()) * 0.95)
		if p95_idx >= ring_sorted.size():
			p95_idx = ring_sorted.size() - 1
		out["latency_ms"] = {
			"avg": round(float(_lat_sum) / float(_lat_n) / 1000.0 * 100.0) / 100.0,
			"p95": round(float(ring_sorted[p95_idx]) / 1000.0 * 100.0) / 100.0 if not ring_sorted.empty() else 0.0,
			"max": round(float(_lat_max) / 1000.0 * 100.0) / 100.0,
			"samples": _lat_n,
		}
	# Live whole-match divergence between the seats' pick distributions.
	var c1 := {}
	var c2 := {}
	for pid in [1, 2]:
		var seats = _metrics.get("seats", null)
		var se = seats.get(pid, null)
		var ev = se.get("events", null) if typeof(se) == TYPE_DICTIONARY else null
		var dst = c1 if pid == 1 else c2
		if typeof(ev) == TYPE_ARRAY:
			for e in ev:
				if typeof(e) == TYPE_ARRAY and e.size() >= 3 and String(e[1]) == "commit":
					dst[String(e[2])] = int(dst.get(String(e[2]), 0)) + 1
	out["js_divergence"] = round(_js_div(c1, c2) * 10000.0) / 10000.0
	return out

func _top_n(dist: Dictionary, n: int) -> Array:
	var arr := []
	for k in dist:
		arr.append({"action": String(k), "n": int(dist[k])})
	arr.sort_custom(self, "_sort_count_desc")
	if arr.size() > n:
		arr = arr.slice(0, n)
	return arr

func _sort_count_desc(a: Dictionary, b: Dictionary) -> bool:
	return int(a.get("n", 0)) > int(b.get("n", 0))

func _sort_q_desc(a: Dictionary, b: Dictionary) -> bool:
	return float(a.get("q", 0.0)) > float(b.get("q", 0.0))

# Persist the match analysis as text (user://pzx/metrics/last_match.json).
func _write_match_metrics():
	var ana = _analyse_metrics()
	if typeof(ana) != TYPE_DICTIONARY or ana.empty():
		return
	var d := Directory.new()
	if not d.dir_exists("user://pzx/metrics"):
		d.make_dir_recursive("user://pzx/metrics")
	var f = File.new()
	if f.open("user://pzx/metrics/last_match.json", File.WRITE) == OK:
		f.store_string(JSON.print(ana, " "))
		f.close()

# State-escape utilities: zero-damage, stance-changing states that are not
# grabs/projectiles (burst-style resets, reversal escapes). Detected purely from
# recorded properties, so mod characters get the same treatment.
func _escape_utility(a: Dictionary) -> bool:
	var props: Dictionary = a.get("props", {})
	if props.empty():
		return false
	if int(props.get("damage", 0)) > 0:
		return false
	if bool(props.get("is_grab", false)) or bool(props.get("projectile", false)):
		return false
	if String(props.get("change_stance_to", "")) == "":
		return false
	var cls := _classify_cand(a)
	if cls == "offense":
		return false
	var t := int(props.get("type", -1))
	return cls == "defense" or t >= 3 or t == 4

# ---------------------------------------------------------------- candidates

# Moves actually selectable right now. Mirrors ActionButtons.update_buttons:
# only categories the current state can cancel into, passing the grounded/
# aerial usability check and the stance check. Falls back to the full move list
# if that filter yields nothing (defensive against unusual states/mods).
func _candidates(fighter, pid: int) -> Array:
	var out := []
	if fighter == null:
		return out
	var ac = _field(fighter, "action_cancels", null)
	if typeof(ac) != TYPE_DICTIONARY:
		return out
	var cancel_into := _cancel_into(fighter)
	var props_by_name_pid: Dictionary = last_move_props.get(pid, {})
	for category in ac:
		var list = ac[category]
		if typeof(list) != TYPE_ARRAY:
			continue
		var cat_allowed := cancel_into.empty() or cancel_into.has(category)
		for state in list:
			if state == null or typeof(state) != TYPE_OBJECT:
				continue
			if not bool(_field(state, "show_in_menu", true)):
				# Hidden states are counted AND named, never silently lost —
				# modded characters with unusual UI flags stay diagnosable.
				_note_skipped(pid, String(_field(state, "name", "?")), "hidden")
				continue
			var skip_reason := [""]
			if not _state_available(state, skip_reason):
				_note_skipped(pid, String(_field(state, "name", "?")), String(skip_reason[0]))
				continue
			var nm := String(_field(state, "name", ""))
			var cand := {
				"name": nm,
				"category": String(category),
				"data_ui": _field(state, "data_ui_scene", null),
				"state": state,
				"props": props_by_name_pid.get(nm, {}),
				# v0.7.1: actions the current state's cancel graph does not
				# list are NO LONGER dropped — they ride along tagged "_broad"
				# (scored with a penalty, re-checked for usability at submit
				# time). This is what keeps modded dashes/teleports/stances in
				# unusual categories from vanishing while attacks remain.
				"_broad": not cat_allowed,
			}
			if cand.size() > 200:
				break
			out.append(cand)
			if out.size() >= 220:
				break
	return out

func _note_skipped(pid: int, name: String = "?", reason: String = "?"):
	var sc = _seat_counters.get(pid, null)
	if typeof(sc) == TYPE_DICTIONARY:
		sc["skipped"] = int(sc.get("skipped", 0)) + 1
		var sn = sc.get("skip_names", null)
		if typeof(sn) != TYPE_DICTIONARY:
			sn = {}
			sc["skip_names"] = sn
		sn[name] = int(sn.get(name, 0)) + 1
		var sr = sc.get("skip_reasons", null)
		if typeof(sr) != TYPE_DICTIONARY:
			sr = {}
			sc["skip_reasons"] = sr
		sr[reason] = int(sr.get(reason, 0)) + 1

func _cancel_into(fighter) -> Array:
	var st = _call(fighter, "current_state", [])
	if st == null or typeof(st) != TYPE_OBJECT:
		return []
	var into = []
	if bool(_field(fighter, "busy_interrupt", false)):
		into = _field(st, "busy_interrupt_into", [])
	elif bool(_field(fighter, "state_hit_cancellable", false)):
		into = _field(st, "hit_cancel_into", [])
	else:
		into = _field(st, "interrupt_into", [])
	if typeof(into) != TYPE_ARRAY:
		return []
	return into

# Usability gate with REASON reporting (v0.7.1): "" = usable, "hidden" /
# "usable" / "stance" = the gate that blocked it. Modded characters whose kits
# are gated behind stances/resources stay diagnosable instead of looking like
# the bot simply ignores them.
func _state_available(state, reason: Array = []) -> bool:
	if state.has_method("is_usable_with_grounded_check"):
		if not bool(state.callv("is_usable_with_grounded_check", [false, false])):
			if reason != null and not reason.empty():
				reason[0] = "usable"
			return false
	elif state.has_method("is_usable"):
		if not bool(state.call("is_usable")):
			if reason != null and not reason.empty():
				reason[0] = "usable"
			return false
	if state.has_method("allowed_in_stance"):
		if not bool(state.call("allowed_in_stance")):
			if reason != null and not reason.empty():
				reason[0] = "stance"
			return false
	return true

# Mirror the UI's data payload: moves with a data UI get a direction from their
# real button node at submit time; this is only the pre-submit placeholder.
func _data_for(a: Dictionary, plan = null):
	if typeof(plan) == TYPE_DICTIONARY:
		var kind := String(plan.get("kind", ""))
		if kind == "block":
			return {"x": 0, "y": 0 if bool(plan.get("block_high", true)) else 1}
		if kind == "roll":
			return {"x": int(plan.get("dir", 1)), "y": 0}
	if a.data_ui != null:
		var aim0 = a.get("_aim", null)
		if typeof(aim0) == TYPE_DICTIONARY and not aim0.empty():
			return {"x": int(aim0.get("x", 0)), "y": int(aim0.get("y", 0))}
		return {"x": 0, "y": 0}
	return null

# Build the concrete defensive parameter plan for the chosen move (block height,
# parry timing, dodge direction) from the predicted incoming attack.
func _plan_for(a: Dictionary, ctx: Dictionary, fighter, opp) -> Dictionary:
	var nm := String(a.get("name", ""))
	var props = a.get("props", {})
	var kind := _defense_kind(nm, props)
	if kind == "":
		return {}
	var prof = ctx.get("profile", {})
	if typeof(prof) != TYPE_DICTIONARY:
		prof = {}
	var plan := {"name": nm, "kind": kind}
	var high := float(prof.get("high", 0.0))
	var low := float(prof.get("low", 0.0))
	if kind == "block" or kind == "parry":
		var use_high := high >= low
		var inc = ctx.get("incoming", {})
		if typeof(inc) == TYPE_DICTIONARY:
			var top_a := String(inc.get("top_action", ""))
			var top_p := float(inc.get("top_p", 0.0))
			if top_a != "" and top_p >= 0.22:
				use_high = int(inc.get("height", 1)) != 2
		plan["block_high"] = use_high
		var tm := int(prof.get("timing", 0))
		if tm <= 0:
			# Unknown timing: a late parry (>=20) still parries per the game rule.
			tm = 20
		plan["timing"] = int(clamp(tm, 1, 20))
	elif kind == "roll":
		var dir = _call(fighter, "get_opponent_dir", [])
		if dir == null:
			dir = 1
		dir = int(dir)
		# Retreat from predicted melee/grab pressure unless we want to roll in.
		var retreat := false
		if float(prof.get("p", 0.0)) > 0.05:
			var close_mass := float(prof.get("high", 0.0)) + float(prof.get("low", 0.0)) \
				+ float(prof.get("grab", 0.0))
			if close_mass >= 0.35:
				retreat = true
		plan["dir"] = -dir if retreat else dir
		plan["retreat"] = retreat
	return plan

# ---------------------------------------------------------------- motor

func _queue(pid: int, action: String, data, ctx: Dictionary, props: Dictionary, plan = null, cand = null, extra = null, brain = false):
	var pl = plan if typeof(plan) == TYPE_DICTIONARY else {}
	var cd: Dictionary = cand if typeof(cand) == TYPE_DICTIONARY else {}
	var feas := float(cd.get("_feas", 0.75))
	pending[pid] = {
		"action": action, "data": data, "ts": OS.get_ticks_msec(), "plan": pl,
		"feas": feas,
		# v0.7.1: the targeting decision travels with the commit so the submit
		# path can push it into the move's data UI, and the whiff path can
		# attribute misses (elevation / wrong direction / lost frame race).
		"aim": cd.get("_aim", {}),
		"aimchk": cd.get("_aimchk", {}),
		"race_risk": float(cd.get("_race_risk", 0.0)),
		# v0.7.4: YomihAI-brain choices carry their own simulated data/extra.
		"extra": extra, "brain": brain,
	}
	last_action[pid] = action
	last_action_ctx[pid] = ctx
	# Humanizer: hold this commit behind a variable "thinking" pause.
	human_delay_until[pid] = OS.get_ticks_msec() + _human_delay_ms()
	# Remember the pick (most recent first) for the same-move penalty.
	var hist = recent_moves.get(pid, [])
	if typeof(hist) != TYPE_ARRAY:
		hist = []
	hist.insert(0, action)
	if hist.size() > 8:
		hist = hist.slice(0, 8)
	recent_moves[pid] = hist
	# Per-match usage counts (usage balancing).
	if action != "" and action != "Continue":
		var u = _usage.get(pid, null)
		if typeof(u) != TYPE_DICTIONARY:
			u = {}
			_usage[pid] = u
		u[action] = int(u.get(action, 0)) + 1
		# --- commit telemetry (v0.7.0) ---
		var cls := String(cd.get("_cls", ""))
		var is_util := bool(cd.get("_util", false))
		_metric_event(pid, "commit", action)
		if is_util or int(props.get("super_level", 0)) > 0:
			_metric_event(pid, "res_use", action)
			var thr := int(ctx.get("threat", 0))
			if thr <= 1 and not bool(ctx.get("stuck", false)):
				_metric_event(pid, "res_waste", action)
		if is_util:
			var ulu = _util_last_used.get(pid, null)
			if typeof(ulu) != TYPE_DICTIONARY:
				ulu = {}
				_util_last_used[pid] = ulu
			ulu[action] = int(_field(game, "current_tick", 0))
		if cls == "defense":
			var dk := _defense_kind(action, props)
			if dk != "":
				# Same-answer streak tracking (v0.7.2): repeated identical
				# defensive answers feed the variety penalty in scoring.
				var ds = _def_streak.get(pid, null)
				if typeof(ds) == TYPE_DICTIONARY and String(ds.get("kind", "")) == dk:
					ds["n"] = int(ds.get("n", 0)) + 1
				else:
					_def_streak[pid] = {"kind": dk, "n": 1}
				if int(ctx.get("threat", 0)) >= 1:
					_metric_event(pid, "def", dk)
					var last_k := String(_last_def_kind.get(pid, ""))
					if last_k != "" and dk != last_k:
						_metric_event(pid, "def_shift", dk)
					_last_def_kind[pid] = dk
		# Effect-model watch (v0.7.1): measure what this action ACTUALLY did —
		# displacement, resource cost/gain, damage dealt/taken — a few ticks
		# from now. This is the universal capability discovery: every modded
		# action's real behavior is learned from observed state deltas, never
		# assumed from its type label or name.
		var f_snap = _player(game, pid)
		var o_snap = _player(game, (pid % 2) + 1)
		var fp_s = _fighter_pos(f_snap)
		_pending_eval[pid] = {
			"action": action,
			"tick": int(_field(game, "current_tick", 0)),
			"cls": cls,
			"x": float(fp_s.x) if fp_s != null else 0.0,
			"y": float(fp_s.y) if fp_s != null else 0.0,
			"hp": int(_field(f_snap, "hp", -1)),
			"meter": int(_field(f_snap, "super_meter", 0)),
			"supers": int(_field(f_snap, "supers_available", 0)),
			"opp_hp": int(_field(o_snap, "hp", -1)),
		}
		# Meter-spend + opening-waste diagnostics (v0.7.1).
		if is_util or int(props.get("super_level", 0)) > 0:
			if int(_seat_turn.get(pid, 0)) <= 5 and int(ctx.get("threat", 0)) <= 1:
				_metric_event(pid, "res_open", action)
			if int(props.get("super_level", 0)) > 0:
				_metric_event(pid, "mspend", action,
						int(_field(_player(game, pid), "supers_available", 0)))
	_seat_turn[pid] = int(_seat_turn.get(pid, 0)) + 1
	stats.turns = int(stats.get("turns", 0)) + 1

# Same-move penalty: the more recently (and more often) a move has been used,
# the harder it is penalised. Repeating the exact last move costs the most and
# the penalty decays for older uses, so the agent keeps its options open instead
# of machine-gunning one button.
func _repetition_penalty(pid: int, name: String) -> float:
	var hist = recent_moves.get(pid, [])
	if typeof(hist) != TYPE_ARRAY or hist.empty():
		return 0.0
	var p := 0.0
	for i in range(hist.size()):
		if String(hist[i]) == name:
			# i == 0 is the most recent use -> strongest, decaying each step back.
			p += 0.85 * pow(0.68, float(i))
	return p

# Usage balancing: nudge away from moves that have dominated this match's
# picks. Super-linear past 5 uses (v0.7.1): a move that has become the whole
# strategy pays exponentially more the harder it is leaned on — the
# diminishing-returns force that stops one tool (grab, projectile, ...) from
# silently replacing another as the dominant spam.
func _usage_penalty(pid: int, name: String) -> float:
	var u = _usage.get(pid, null)
	if typeof(u) != TYPE_DICTIONARY:
		return 0.0
	var n := int(u.get(name, 0))
	if n <= 1:
		return 0.0
	var p := 0.075 * float(n - 1)
	if n > 5:
		var over := float(n - 5)
		p += 0.05 * over * over
	return min(1.4, p)

# Called every frame by the engine node while the agent is active. Lets a
# queued action wait for the UI panel to open (it does so a frame after the
# actionable hook) without depending on simulation ticks, which are paused
# while the game waits for input.
var _poll_n := 0
var _status_msec := 0

# Debug telemetry: a snapshot in user://pzx/status.json, flushed on close, so
# device runs can be inspected without relying on buffered stdout logs.
func write_status():
	var now := int(OS.get_ticks_msec())
	if now - _status_msec < 500:
		return
	_status_msec = now
	var g = game
	var a = null
	var b = null
	if g != null:
		a = _player(g, 1)
		b = _player(g, 2)
	var enemy_keys_out = []
	var enemy_p1_out = {}
	if enemy != null and g != null:
		enemy_keys_out = enemy.enemy_keys()
		enemy_p1_out = enemy.summary(_opp_key(1))
	# Exact positions + guard state (v0.7.2): "where are they right now" as
	# inspectable text — no visuals needed.
	var p1p = _fighter_pos(a)
	var p2p = _fighter_pos(b)
	var gs1 = _def_streak.get(1, null)
	var gs2 = _def_streak.get(2, null)
	var d = {
		"msec": now,
		"game": g != null,
		"over": _game_over(g),
		"p1_pos": [round(float(p1p.x)), round(float(p1p.y))] if p1p != null else null,
		"p2_pos": [round(float(p2p.x)), round(float(p2p.y))] if p2p != null else null,
		"guards": {
			"1": gs1 if typeof(gs1) == TYPE_DICTIONARY else {},
			"2": gs2 if typeof(gs2) == TYPE_DICTIONARY else {},
		},
		"tick": _field(g, "current_tick", -1) if g != null else -1,
		"paused": _field(g, "game_paused", null),
		"p1t": _field(g, "p1_turn", null),
		"p2t": _field(g, "p2_turn", null),
		"wait": _call(g, "is_waiting_on_player", []),
		"p1": _state_name(a), "p1_int": _field(a, "state_interruptable", null),
		"p1_q": _field(a, "queued_action", null), "p1_hp": _field(a, "hp", null),
		"p2": _state_name(b), "p2_int": _field(b, "state_interruptable", null),
		"p2_q": _field(b, "queued_action", null), "p2_hp": _field(b, "hp", null),
		"pending": pending.keys(),
		"turns": int(stats.get("turns", 0)),
		"submitted": int(stats.get("submitted", 0)),
		"hits": int(stats.get("hits_landed", 0)),
		"adapt_count": adapt.total_count if adapt != null else 0,
		"neural_samples": neural.samples if neural != null else 0,
		"enemy_keys": enemy_keys_out,
		"enemy_p1": enemy_p1_out,
		"damage_dealt": int(stats.get("damage_dealt", 0)),
		"damage_taken": int(stats.get("damage_taken", 0)),
		"last": last_action.duplicate(),
		"poll_n": _poll_n,
		"metrics": _metrics_live(),
		# Brain visibility (v0.7.4): godot.log can die under load, so the
		# brain state travels in status.json too — on/off, seats, turns
		# currently thinking, seats the watchdog bypassed.
		"brain": {
			"on": matrix_host != null,
			"seats": matrix_host.seats if matrix_host != null else [],
			"active": _brain_turns.keys(),
			"bypass": _brain_bypass,
		},
	}
	var f = File.new()
	if f.open("user://pzx/status.json", File.WRITE) == OK:
		f.store_string(JSON.print(d))
		f.close()

# Compact live metrics snapshot for status.json (the full early/late analysis
# is written at match end to user://pzx/metrics/last_match.json).
func _metrics_live() -> Dictionary:
	var c1 := {}
	var c2 := {}
	var whiff := {1: 0, 2: 0}
	var unforced := {1: 0, 2: 0}
	var res := {1: 0, 2: 0}
	var waste := {1: 0, 2: 0}
	var hits := {1: 0, 2: 0}
	var convs := {1: 0, 2: 0}
	var seats = _metrics.get("seats", null)
	if typeof(seats) == TYPE_DICTIONARY:
		for pid in [1, 2]:
			var se = seats.get(pid, null)
			if typeof(se) != TYPE_DICTIONARY:
				continue
			var ev = se.get("events", null)
			if typeof(ev) != TYPE_ARRAY:
				continue
			var dst = c1 if pid == 1 else c2
			for e in ev:
				if typeof(e) != TYPE_ARRAY or e.size() < 3:
					continue
				var typ := String(e[1])
				if typ == "commit":
					dst[String(e[2])] = int(dst.get(String(e[2]), 0)) + 1
				elif typ == "whiff":
					whiff[pid] = int(whiff[pid]) + 1
				elif typ == "unforced_whiff":
					unforced[pid] = int(unforced[pid]) + 1
				elif typ == "res_use":
					res[pid] = int(res[pid]) + 1
				elif typ == "res_waste":
					waste[pid] = int(waste[pid]) + 1
				elif typ == "hit":
					hits[pid] = int(hits[pid]) + 1
				elif typ == "conv":
					convs[pid] = int(convs[pid]) + 1
	var seat_out := {}
	for pid in [1, 2]:
		var cd = c1 if pid == 1 else c2
		seat_out[pid] = {
			"top": _top_n(cd, 4),
			"whiffs": whiff[pid], "unforced": unforced[pid],
			"res": res[pid], "waste": waste[pid],
			"hits": hits[pid], "convs": convs[pid],
		}
	return {
		"js": round(_js_div(c1, c2) * 10000.0) / 10000.0,
		"seats": seat_out,
		"lat_ms": round(float(_lat_sum) / float(max(_lat_n, 1)) / 1000.0 * 100.0) / 100.0,
	}

func _debug() -> bool:
	return cfg != null and bool(cfg.get_flag("debug", false))

func poll():
	_poll_n += 1
	if game == null:
		return
	if _game_over(game):
		if not pending.empty():
			pending = {}
		return
	if _poll_n % 180 == 0 and _debug():
		var a = _player(game, 1)
		var b = _player(game, 2)
		print(TAG, ": POLL tick=", _field(game, "current_tick", "?"),
			" paused=", _field(game, "game_paused", "?"),
			" p1t=", _field(game, "p1_turn", "?"), " p2t=", _field(game, "p2_turn", "?"),
			" wait=", _call(game, "is_waiting_on_player", []),
			" p1=", _state_name(a), " int=", _field(a, "state_interruptable", "?"),
			" q=", _field(a, "queued_action", "?"),
			" | p2=", _state_name(b), " int=", _field(b, "state_interruptable", "?"),
			" q=", _field(b, "queued_action", "?"),
			" panels=", _field(_network(), "action_button_panels", "?"))
	# Recover turns opened while the agent was toggled off (or any turn whose
	# actionable hook was missed): if the game is waiting on a driven player
	# who has no pending pick and no queued action, decide now.
	_resume_waiting()
	# Brain watchdog (v0.7.4): if begin_turn died before arming the host's
	# turn (the godot log proved unreliable, so the trace lives in
	# pzx/brain.log), the seat would wait forever. After 2.5 s without a host
	# turn, degrade this seat to the classic brain for the current tick; the
	# brain is offered the next turn again.
	if matrix_host != null and not _brain_turns.empty():
		var bw_now := OS.get_ticks_msec()
		for bpid in _brain_turns.keys():
			var bti = _brain_turns.get(bpid, null)
			if bti == null or matrix_host.has_turn(int(bpid)):
				continue
			if bw_now - int(bti.get("t0", 0)) < 2500:
				continue
			var btick := int(_field(game, "current_tick", 0))
			_brain_bypass[int(bpid)] = btick
			_brain_turns.erase(int(bpid))
			matrix_host.blog("P", int(bpid), ": brain never started tick ", btick,
				" — classic fallback for this turn")
			var bf = _player(game, int(bpid))
			if bf != null:
				on_player_actionable(bf)
	# YomihAI brain: step pending thoughts within this frame's budget; click
	# the finished ones through the normal submission pipeline (v0.7.4).
	if matrix_host != null and not _brain_turns.empty():
		var ready_brains = matrix_host.step_pending()
		for bpid in ready_brains:
			_submit_brain(int(bpid))
	if pending.empty():
		return
	# The game opens P1's turn and then P2's turn on the following physics
	# frame; the P2 branch re-arms P1's state_interruptable. Wait until both
	# turn flags are set before committing, or an early P1 submit is undone.
	if not (bool(_field(game, "p1_turn", true)) and bool(_field(game, "p2_turn", true))):
		return
	for pid in pending.keys():
		var p = pending.get(pid, null)
		if p == null:
			continue
		# Humanizer: wait out the variable deliberation pause before committing.
		if OS.get_ticks_msec() < int(human_delay_until.get(pid, 0)):
			continue
		if _submit(int(pid), String(p.action), p.data, p.get("plan", {}), p.get("aim", {}),
				p.get("extra"), bool(p.get("brain", false))):
			continue
		# Panel missing entirely (UI not initialized?) -> fallback once stale.
		if _panel(int(pid)) == null and int(OS.get_ticks_msec()) - int(p.ts) > 500:
			var f = _player(game, int(pid))
			if f != null and f.has_method("on_action_selected"):
				var act := _safe_action(f, String(p.action))
				f.callv("on_action_selected", [act, p.data, null])
				stats.submitted = int(stats.get("submitted", 0)) + 1
				if logged_submits < 12:
					logged_submits += 1
					print(TAG, ": submit(fallback) p", pid, " -> ", act)

func _resume_waiting():
	if game == null:
		return
	if not bool(_call(game, "is_waiting_on_player", [])):
		return
	if not bool(_field(game, "game_paused", false)):
		return
	if not (bool(_field(game, "p1_turn", false)) and bool(_field(game, "p2_turn", false))):
		return
	for pid in [1, 2]:
		if pending.has(pid) or not _should_drive(pid):
			continue
		# A brain seat with a pending thought is not "waiting unrecovered" —
		# re-firing the actionable hook here would restart begin_turn every
		# poll (a hot loop that once burned a match for 7 minutes).
		if _brain_turns.has(pid):
			continue
		var f = _player(game, pid)
		if f == null:
			continue
		if not bool(_field(f, "state_interruptable", false)):
			continue
		if _field(f, "queued_action", null) != null:
			continue
		on_player_actionable(f)

# Click a finished YomihAI-brain choice through the normal pipeline (v0.7.4):
# the choice carries the exact data/extra the brain simulated, so the panel's
# widget defaults are NOT re-read; the selection step still runs for online
# commit/reveal fidelity, and a usability re-check degrades unsafe mod picks
# to a hold instead of a Forfeit.
func _submit_brain(pid: int):
	if matrix_host == null or not _brain_turns.has(pid):
		return
	var choice = matrix_host.take_choice(pid)
	_brain_turns.erase(pid)
	# Untyped: Dictionary.get() is Variant — the game's custom 3.5.1 build
	# rejects `:=` on it (the official 3.5.1 parser does not).
	var ctx = last_action_ctx.get(pid, {})
	if choice == null or typeof(choice) != TYPE_DICTIONARY:
		_queue(pid, "Continue", null, ctx, {}, null, null)
		return
	var action := String(choice.get("action", "Continue"))
	var data = choice.get("data")
	var extra = choice.get("extra")
	action = matrix_host.safe_action_for(pid, {"action": action, "data": data, "extra": extra})
	if action == "Continue":
		data = null
		extra = null
	# Diagnostics: what the brain chose, and whether it actually simulated.
	var brain_dbg = matrix_host.brains.get(pid, null)
	var sims_dbg := -1
	if brain_dbg != null and brain_dbg.get("sims_run") != null:
		sims_dbg = int(brain_dbg.get("sims_run"))
	if logged_submits < 12:
		logged_submits += 1
		print(TAG, ": brain submit p", pid, " -> ", action, " sims=", sims_dbg)
	var props: Dictionary = props_by_name.get(action, {})
	_queue(pid, action, data, ctx, props, null, null, extra, true)

# Submit through the real UI panel. Returns true if the action was committed.
func _submit(pid: int, action: String, data, plan = null, aim = null, extra = null, brain = false) -> bool:
	var panel = _panel(pid)
	var fighter = _player(game, pid)
	if panel != null:
		if not panel.has_method("on_action_submitted"):
			return false
		# Panel exists but the UI has not opened it yet — stay pending and
		# retry once it is active, so the normal UI path runs.
		if not bool(_field(panel, "active", true)):
			return false
		action = _safe_action(fighter, action)
		# Click the move's button first, exactly like a human selecting it, so the
		# panel reaches the real "move selected" state (current_button set,
		# fighter_extra updated, data node shown). on_action_submitted then commits
		# a complete get_extra() — the online commit/reveal replays that extra, so
		# skipping the selection step desyncs multiplayer.
		_ui_select_move(panel, action)
		if brain:
			# The brain's choice carries its own simulated data/extra — submit
			# them verbatim (re-reading the panel widgets would replace the
			# simulated parameters with the widget defaults).
			panel.callv("on_action_submitted", [action, data, extra])
		else:
			data = _real_data(panel, action, fighter, data, plan, aim)
			panel.callv("on_action_submitted", [action, data])
		stats.submitted = int(stats.get("submitted", 0)) + 1
		if logged_submits < 12:
			logged_submits += 1
			print(TAG, ": submit p", pid, " -> ", action, " data=", data)
		return true
	# Fallback: direct fighter commit (same slot the panel signal feeds).
	if fighter != null and fighter.has_method("on_action_selected"):
		action = _safe_action(fighter, action)
		var fb_extra = extra if brain else null
		fighter.callv("on_action_selected", [action, data, fb_extra])
		stats.submitted = int(stats.get("submitted", 0)) + 1
		if logged_submits < 12:
			logged_submits += 1
			print(TAG, ": submit(fallback) p", pid, " -> ", action)
		return true
	return false

# The game turns an action whose state is no longer usable into a "Forfeit"
# (BaseChar.on_action_selected). Re-check at submit time and degrade to
# "Continue" instead of handing the match away.
func _safe_action(fighter, action: String) -> String:
	if action == "" or action == "Continue" or action == "Forfeit" \
			or action == "Undo" or action == "ContinueAuto":
		return action
	if fighter == null:
		return action
	var sm = _field(fighter, "state_machine", null)
	var st = _call(sm, "get_state", [action])
	if st != null and typeof(st) == TYPE_OBJECT:
		if not bool(_call(st, "is_usable", [])):
			return "Continue"
	return action

# Use the move's real UI data (direction/params) from its button, exactly as a
# human click would: set the data node's facing to the opponent, then apply the
# planned defensive parameters (block height, parry timing, dodge direction)
# and read the node's data back.
func _real_data(panel, action: String, fighter, fallback, plan = null, aim = null):
	var button = _button_for(panel, action)
	if button == null:
		return fallback
	var dn = _field(button, "data_node", null)
	var dir = _call(fighter, "get_opponent_dir", [])
	if dir == null:
		dir = 1
	dir = int(dir)
	var pl = {}
	if typeof(plan) == TYPE_DICTIONARY:
		pl = plan
	var aim_d: Dictionary = aim if typeof(aim) == TYPE_DICTIONARY else {}
	if dn != null and typeof(dn) == TYPE_OBJECT:
		if dn.has_method("set_facing"):
			dn.callv("set_facing", [dir])
		var kind := String(pl.get("kind", ""))
		if kind == "block" or kind == "parry":
			# Override AFTER ParryActionUIData.on_button_selected() auto-read the
			# opponent's currently selected button.
			var bh = dn.get_node_or_null("Block Height")
			if bh != null and bh.has_method("set_height"):
				bh.callv("set_height", [bool(pl.get("block_high", true))])
			var slider = dn.get_node_or_null("Melee Parry Timing/HSlider")
			if slider != null:
				var tm := int(pl.get("timing", 20))
				var lo := int(_field(slider, "min_value", 1))
				var hi := int(_field(slider, "max_value", 20))
				if tm < lo:
					tm = lo
				if tm > hi:
					tm = hi
				slider.set("value", tm)
		elif kind == "roll" and dn.has_method("set_dir_from_data"):
			dn.callv("set_dir_from_data", [{"x": int(pl.get("dir", dir)), "y": 0}])
		# v0.7.1 — the universal parameter fix: push the targeting decision into
		# whatever directional widget this move's data UI carries (duck-typed on
		# set_dir_from_data, so 8-way pads and any mod equivalent qualify). The
		# game's widgets default to Neutral/zero, which is exactly why modded
		# dashes/teleports/aimed shots used to fire pointlessly; now they fire
		# with the direction the decision actually chose.
		elif not aim_d.empty() and dn.has_method("set_dir_from_data"):
			dn.callv("set_dir_from_data", [
				{"x": int(aim_d.get("x", 0)), "y": int(aim_d.get("y", 0))}])
	var d = _call(button, "get_data", [])
	# v0.7.1 diagnostics: did the data UI accept the chosen direction? Widgets
	# with disabled directions fall back to their own default — count those so
	# weird mod UIs stay diagnosable instead of silently misfiring.
	if not aim_d.empty() and typeof(d) == TYPE_DICTIONARY:
		if int(d.get("x", 0)) != int(aim_d.get("x", 0)) \
				or int(d.get("y", 0)) != int(aim_d.get("y", 0)):
			var pid_r := _player_id(fighter)
			var sc_r = _seat_counters.get(pid_r, null)
			if typeof(sc_r) == TYPE_DICTIONARY:
				sc_r["param_defaulted"] = int(sc_r.get("param_defaulted", 0)) + 1
	if d != null:
		return d
	return fallback

func _button_for(panel, action_name: String):
	var buttons = _field(panel, "buttons", null)
	if typeof(buttons) != TYPE_ARRAY:
		return null
	for b in buttons:
		if b != null and typeof(b) == TYPE_OBJECT:
			if String(_field(b, "action_name", "")) == action_name:
				return b
	return null

# Simulate clicking the move's button (the panel's real selection handler) so the
# UI holds the same state a human click leaves behind: current_button set,
# fighter_extra updated with the selected move, data node shown. This is what
# makes get_extra() complete for the online commit/reveal. No-op when there is
# no button for this action or it isn't currently clickable.
func _ui_select_move(panel, action: String):
	if not panel.has_method("on_action_selected"):
		return
	var button = _button_for(panel, action)
	if button == null:
		return
	if bool(_call(button, "get_disabled", [])):
		return
	panel.callv("on_action_selected", [action, button])

func _panel(pid: int):
	var net = _network()
	if net == null:
		return null
	var panels = _field(net, "action_button_panels", null)
	if typeof(panels) != TYPE_DICTIONARY:
		return null
	return panels.get(pid, null)

func _should_drive(pid: int) -> bool:
	if cfg == null:
		return false
	if pid == 1 and not bool(cfg.get_flag("drive_p1", true)):
		return false
	if pid == 2 and not bool(cfg.get_flag("drive_p2", true)):
		return false
	var net = _network()
	if net != null and bool(_field(net, "multiplayer_active", false)):
		# Online: only ever drive our own seat; the remote player is human.
		var mine := int(_field(net, "player_id", 1))
		return pid == mine
	return true

func _local_ids() -> Array:
	# Ids the agent is allowed to drive right now.
	var out := []
	if _should_drive(1):
		out.append(1)
	if _should_drive(2):
		out.append(2)
	return out

func _game_over(g) -> bool:
	if g == null:
		return false
	if bool(_field(g, "game_finished", false)):
		return true
	if _field(g, "forfeit_player", null) != null:
		return true
	if bool(_field(g, "forfeit", false)):
		return true
	return false

# ---------------------------------------------------------------- helpers

func _current_commit_action(pid: int) -> String:
	if pid == 0:
		return ""
	var p = _pending_my.get(pid, null)
	if typeof(p) == TYPE_DICTIONARY and not bool(p.get("resolved", false)):
		return String(p.get("action", ""))
	return String(last_action.get(pid, ""))

# Attacker's strike was blocked by `blocker`'s defense: resolve both seats'
# pending outcomes and reward the successful defense.
func _resolve_block(blocker, attacker):
	var bpid := _player_id(blocker)
	var apid := _player_id(attacker)
	var act := _current_commit_action(apid)
	var b_act := _current_commit_action(bpid)
	var b_props := _props_for(bpid, b_act)
	var b_def := _is_defense_name(b_act, b_props)
	if apid != 0:
		stats.exchanges_lost = int(stats.get("exchanges_lost", 0)) + 1
		if _pending_my.has(apid):
			_finish_pending_my(apid, "blocked")
		elif act != "" and enemy != null:
			var ak := _opp_key(apid)
			if ak != "":
				enemy.record_my_move(ak, act, "blocked")
		if bpid != 0:
			if not _finish_pending_off(bpid, "blocked", act):
				if enemy != null and act != "":
					var bk := _opp_key(bpid)
					if bk != "":
						enemy.record_enemy_outcome(bk, act, b_act, b_def, "blocked", 0, _class_of(b_act, b_props))
	if bpid != 0 and b_act != "":
		var b_ctx = last_action_ctx.get(bpid, {})
		if typeof(b_ctx) != TYPE_DICTIONARY:
			b_ctx = {}
		_adapt_reward(b_act, b_ctx, 0.35, bpid)
		if learner != null:
			learner.record("skills", 0.2)
		# A successful block ALSO opens the counterattack window (v0.7.2):
		# the attacker is in recovery after being stopped — the defender's
		# offense should press it instead of stacking more block.
		_last_guard_tick[bpid] = int(_field(game, "current_tick", 0))
		_last_guard_kind[bpid] = "block"

func _resolve_parry(parrier, attacker):
	var bpid := _player_id(parrier)
	var apid := _player_id(attacker)
	var act := _current_commit_action(apid)
	var b_act := _current_commit_action(bpid)
	var b_props := _props_for(bpid, b_act)
	var b_def := _is_defense_name(b_act, b_props)
	if apid != 0:
		stats.exchanges_lost = int(stats.get("exchanges_lost", 0)) + 1
		if _pending_my.has(apid):
			_finish_pending_my(apid, "parried")
		elif act != "" and enemy != null:
			var ak := _opp_key(apid)
			if ak != "":
				enemy.record_my_move(ak, act, "parried")
		if bpid != 0:
			if not _finish_pending_off(bpid, "blocked", act):
				if enemy != null and act != "":
					var bk := _opp_key(bpid)
					if bk != "":
						enemy.record_enemy_outcome(bk, act, b_act, b_def, "blocked", 0, _class_of(b_act, b_props))
	if bpid != 0 and b_act != "":
		var b_ctx = last_action_ctx.get(bpid, {})
		if typeof(b_ctx) != TYPE_DICTIONARY:
			b_ctx = {}
		_adapt_reward(b_act, b_ctx, 0.55, bpid)
		if learner != null:
			learner.record("skills", 0.35)
		_last_guard_tick[bpid] = int(_field(game, "current_tick", 0))
		_last_guard_kind[bpid] = "parry"

func _state_name(f) -> String:
	if f == null:
		return "-"
	var cs = _call(f, "current_state", [])
	if cs != null and typeof(cs) == TYPE_OBJECT:
		return String(_field(cs, "name", "?"))
	return "?"

func _player(g, id: int):
	if g == null or not g.has_method("get_player"):
		return null
	return g.callv("get_player", [id])

func _player_id(fighter) -> int:
	var net = _network()
	if net != null:
		var objs = _field(net, "player_objects", null)
		if typeof(objs) == TYPE_DICTIONARY:
			for id in objs:
				if objs[id] == fighter:
					return int(id)
	if game != null:
		if _player(game, 1) == fighter:
			return 1
		if _player(game, 2) == fighter:
			return 2
	return 0

var _net_cache = null

func _tree_root():
	var ml = Engine.get_main_loop()
	if ml == null or typeof(ml) != TYPE_OBJECT:
		return null
	if ml.has_method("get_root"):
		return ml.call("get_root")
	if ml is Node:
		return ml
	return null

func _network():
	# Network is an autoload singleton; cache the lookup (it is hit every frame).
	if _net_cache != null and is_instance_valid(_net_cache):
		return _net_cache
	var root = _tree_root()
	if root == null:
		return null
	_net_cache = root.get_node_or_null("Network")
	return _net_cache

func _game_version() -> String:
	var root = _tree_root()
	if root == null:
		return "?"
	var gl = root.get_node_or_null("Global")
	if gl == null:
		return "?"
	return str(_field(gl, "VERSION", "?")) + str(_field(gl, "HOTFIX", ""))

func _field(obj, name: String, dflt):
	if obj == null or typeof(obj) != TYPE_OBJECT:
		return dflt
	var v = obj.get(name)
	if v == null:
		return dflt
	return v

func _call(obj, method: String, args):
	if obj == null or typeof(obj) != TYPE_OBJECT or not obj.has_method(method):
		return null
	return obj.callv(method, args)

# Classification prefers the move's real ActionType; name tokens are only a
# fallback for records without properties.
# Classify a candidate. Delegates to the single source of truth (_classify_props)
# so the defensive-identity checks (burst / brace / counter-type / title) can
# never disagree with the rest of the engine. The old version read only the raw
# ActionType enum, which classified state-escape utilities typed as supers
# (e.g. a zero-damage burst) as OFFENSE — the scoring engine then handed them
# aggression bonuses in neutral and never gated them as defensive resources.
func _classify_cand(a: Dictionary) -> String:
	return _classify_props(String(a.get("name", "")), a.get("props", {}))

func _classify_action(name: String) -> String:
	var props: Dictionary = props_by_name.get(name, {})
	var mtype := int(props.get("type", -1))
	if mtype == 4:
		return "defense"
	if mtype >= 1 and mtype <= 3:
		return "offense"
	if mtype == 0:
		return "movement"
	return _classify_name(name)

func _classify_name(name: String) -> String:
	var lower := name.to_lower()
	for tok in DEFENSE_TOKENS:
		if tok in lower:
			return "defense"
	for tok in OFFENSE_TOKENS:
		if tok in lower:
			return "offense"
	if "dash" in lower or "jump" in lower or "roll" in lower or "move" in lower:
		return "movement"
	return "neutral"

func _prune_projectiles():
	var alive := []
	for p in projectiles:
		if p != null and typeof(p) == TYPE_OBJECT and is_instance_valid(p):
			alive.append(p)
	projectiles = alive

func _log_moves():
	if movedb == null or game == null:
		return
	for pid in [1, 2]:
		var f = _player(game, pid)
		if f != null:
			print(TAG, ": moves[", pid, "] ", movedb.describe(f, match_version))

func summary() -> String:
	var s := "PZX agent — matches %d, wins %d, turns %d, hits %d, blocked %d, parried %d" % [
		int(stats.get("matches", 0)), int(stats.get("wins", 0)), int(stats.get("turns", 0)),
		int(stats.get("hits_landed", 0)), int(stats.get("blocked", 0)), int(stats.get("parried", 0)),
	]
	if adapt != null:
		s += " | adapt samples %d" % int(adapt.total_count)
	if neural != null:
		s += " | neural samples %d" % int(neural.samples)
	return s