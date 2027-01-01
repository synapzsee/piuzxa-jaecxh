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

func _opp_key(pid: int, opp = null) -> String:
	if movedb == null:
		return ""
	var f = opp
	if f == null and game != null:
		f = _player(game, (pid % 2) + 1)
	if f == null:
		return ""
	var nm = _call(movedb, "char_name", [f])
	return String(nm) if nm != null else ""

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
	var opp = _field(player, "opponent", null)
	var ctx := _context(player, opp)
	# GPACA cycle: fill the workspace, then propose / arbitrate / shield below.
	_fill_workspace(player, opp, ctx)
	var actions := _candidates(player, pid)
	if actions.empty():
		_queue(pid, "Continue", null, ctx, {}, null)
		return
	var best = _pick_best(actions, player, opp, ctx)
	if best == null:
		_queue(pid, "Continue", null, ctx, {}, null)
		return
	var plan = _plan_for(best, ctx, player, opp)
	_queue(pid, String(best.name), _data_for(best, plan), ctx, best.get("props", {}), plan)

func on_player_acted(player, action, data, extra):
	var pid := _player_id(player)
	if pid == 0:
		return
	if pending.has(pid):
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
	_track_my_commit(pid, act, ctx_actor, props)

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

# Record recent horizontal position so we can tell when we are standing around.
func _track_position(g):
	for pid in [1, 2]:
		var f = _player(g, pid)
		if f == null:
			continue
		var p = _call(f, "get_pos", [])
		if p == null or typeof(p) != TYPE_VECTOR2:
			continue
		var hist = _pos_hist.get(pid, [])
		hist.append(float(p.x))
		if hist.size() > 120:
			hist = hist.slice(hist.size() - 120, hist.size())
		_pos_hist[pid] = hist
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

func _track_my_commit(pid: int, act: String, ctx: Dictionary, props: Dictionary):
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
		enemy.record_my_move(key, act, outcome)
	if outcome == "miss":
		_adapt_reward(act, ctx, -0.22, pid)
		if learner != null:
			learner.record("skills", -0.3)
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
func _finish_pending_off(pid: int, kind: String, match_action: String = "") -> bool:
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
		enemy.record_enemy_outcome(key, action, our, our_def, kind)
	_pending_off.erase(pid)
	return true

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
		var dmg_ratio := float(dmg) / 180.0
		if dmg_ratio > 1.6:
			dmg_ratio = 1.6
		var reward := clamp(0.22 + 0.55 * dmg_ratio, 0.22, 1.1)
		_adapt_reward(act, ctx_a, reward, attacker_pid)
		if learner != null:
			learner.record("skills", clamp(0.35 + float(dmg) / 200.0, 0.35, 1.0))
		if enemy != null:
			if key_a != "":
				enemy.record_my_move(key_a, act, "hit", dmg)
			if vkey != "":
				if not _finish_pending_off(victim_pid, "hit", act):
					enemy.record_enemy_outcome(vkey, act, vact, vdef, "hit")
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
			enemy.record_my_move(vkey, vp_act, "taken")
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
	var scored := []
	var best_score := -1e9
	for a in actions:
		var s := 0.0
		var nm := String(a.get("name", ""))
		var cls := _classify_cand(a)
		var props: Dictionary = a.get("props", {})
		if threat >= 2:
			if cls == "defense":
				s += 2.0 * defense
			elif cls == "movement":
				s += 0.6 * defense
			else:
				# Risk tolerance: bolder styles eat less of a penalty for attacking.
				s -= 0.4 / risk
		elif threat == 1:
			if cls == "defense":
				s += 0.8 * defense
			elif cls == "movement":
				s += 0.5
		if punish:
			if cls == "offense":
				s += 1.2 + 1.6 * aggression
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
		if advantage and cls == "offense":
			# Frame advantage after a block/parry: press the punish.
			s += 0.5 + 0.4 * aggression
		# Spacing sense driven by the move's real reach, weighted by style.
		var reach := int(props.get("reach", 0))
		if dist > 260:
			if bool(props.get("projectile", false)):
				s += 0.9 * aggression * proj_w
			elif reach >= dist - 40:
				s += 0.3 * reach_w
			elif cls == "offense":
				# Out of range: don't throw attacks into empty space.
				s -= 0.35 if reach > 0 else 0.15
			elif cls == "movement":
				s += 0.2 * (0.5 + aggression) * press
		elif dist < 90:
			if cls == "offense":
				s += 0.5 * aggression
			if bool(props.get("is_grab", false)):
				s += 0.3 * grab_w
		# A melee move that cannot physically reach is a liability.
		if reach > 0 and dist > reach + 70 and not bool(props.get("projectile", false)):
			s -= 0.65
		# Meter: spend supers when ahead or finishing.
		if int(props.get("super_level", 0)) > 0:
			if supers > 0:
				if hp_diff >= 0 or threat >= 1:
					s += 0.8 * super_w
				else:
					s += 0.2 * super_w
			else:
				s -= 1.0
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
		if enemy != null and key != "":
			var mj = enemy.my_move_adjustment(key, nm, enemy_w)
			s += float(mj)
			if pred_action != "":
				var radj = enemy.response_adjustment(key, pred_action, nm)
				if float(radj) != 0.0:
					s += float(radj) * (0.8 + 0.45 * enemy_w)
		# Exact counter-play against the predicted / live incoming attack
		# (block height + parry timing, roll direction, brace type, push block).
		s += _defense_score(a, ctx, st, drv, defense, enemy_w, key)
		# Same-move penalty (history-based, recency-weighted) + usage balance.
		s -= _repetition_penalty(pid, nm)
		s -= _usage_penalty(pid, nm)
		s += _learned_score(a, ctx, st)
		# Tiny random tie-break removes first-in-dict-order bias.
		s += rand_range(-0.04, 0.04)
		scored.append({"cand": a, "score": s})
		if s > best_score:
			best_score = s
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
	if nm.begins_with("Parry") or title == "Block" or title == "Block Low" or nm == "ParryAir":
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
		if parri > 0.2 and timing > 0:
			score += 0.6 * parri * dw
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
	}
	if fighter == null:
		return ctx
	var pid := _player_id(fighter)
	ctx.hp_diff = int(_field(fighter, "hp", 0)) - int(_field(opp, "hp", 0))
	ctx.max_hp = max(int(_field(fighter, "MAX_HEALTH", 1500)), 1)
	ctx.meter = int(_field(fighter, "super_meter", 0))
	ctx.supers = int(_field(fighter, "supers_available", 0))
	var fp = _call(fighter, "get_pos", [])
	var op = _call(opp, "get_pos", [])
	if fp != null and op != null and typeof(fp) == TYPE_VECTOR2 and typeof(op) == TYPE_VECTOR2:
		ctx.dist = int(abs(fp.x - op.x))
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
	# Frame advantage: opponent stuck in recovery, or we just parried.
	var now_tick := int(_field(game, "current_tick", 0))
	if now_tick - int(_last_guard_tick.get(pid, -999)) <= 12:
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
				if not bool(pr.get("projectile", false)) and not bool(pr.get("is_grab", false)) \
						and reach > 0 and reach < dist - 60:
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
	var grounded := bool(_call(fighter, "is_grounded", []))
	var props_by_name_pid: Dictionary = last_move_props.get(pid, {})
	var broad := []
	for category in ac:
		var list = ac[category]
		if typeof(list) != TYPE_ARRAY:
			continue
		var cat_allowed := cancel_into.empty() or cancel_into.has(category)
		for state in list:
			if state == null or typeof(state) != TYPE_OBJECT:
				continue
			if not bool(_field(state, "show_in_menu", true)):
				continue
			if not _state_available(state):
				continue
			var nm := String(_field(state, "name", ""))
			var cand := {
				"name": nm,
				"category": String(category),
				"data_ui": _field(state, "data_ui_scene", null),
				"state": state,
				"props": props_by_name_pid.get(nm, {}),
			}
			if cat_allowed:
				out.append(cand)
			else:
				broad.append(cand)
	if out.empty():
		return broad
	return out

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

func _state_available(state) -> bool:
	if state.has_method("is_usable_with_grounded_check"):
		if not bool(state.callv("is_usable_with_grounded_check", [false, false])):
			return false
	elif state.has_method("is_usable"):
		if not bool(state.call("is_usable")):
			return false
	if state.has_method("allowed_in_stance"):
		if not bool(state.call("allowed_in_stance")):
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
	if kind == "block":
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

func _queue(pid: int, action: String, data, ctx: Dictionary, props: Dictionary, plan = null):
	var pl = plan if typeof(plan) == TYPE_DICTIONARY else {}
	pending[pid] = {"action": action, "data": data, "ts": OS.get_ticks_msec(), "plan": pl}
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

# Usage balancing: nudge away from moves that have dominated this match's picks.
func _usage_penalty(pid: int, name: String) -> float:
	var u = _usage.get(pid, null)
	if typeof(u) != TYPE_DICTIONARY:
		return 0.0
	var n := int(u.get(name, 0))
	if n <= 1:
		return 0.0
	return min(0.38, 0.075 * float(n - 1))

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
	var d = {
		"msec": now,
		"game": g != null,
		"over": _game_over(g),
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
	}
	var f = File.new()
	if f.open("user://pzx/status.json", File.WRITE) == OK:
		f.store_string(JSON.print(d))
		f.close()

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
		if _submit(int(pid), String(p.action), p.data, p.get("plan", {})):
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
		var f = _player(game, pid)
		if f == null:
			continue
		if not bool(_field(f, "state_interruptable", false)):
			continue
		if _field(f, "queued_action", null) != null:
			continue
		on_player_actionable(f)

# Submit through the real UI panel. Returns true if the action was committed.
func _submit(pid: int, action: String, data, plan = null) -> bool:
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
		data = _real_data(panel, action, fighter, data, plan)
		panel.callv("on_action_submitted", [action, data])
		stats.submitted = int(stats.get("submitted", 0)) + 1
		if logged_submits < 12:
			logged_submits += 1
			print(TAG, ": submit p", pid, " -> ", action, " data=", data)
		return true
	# Fallback: direct fighter commit (same slot the panel signal feeds).
	if fighter != null and fighter.has_method("on_action_selected"):
		action = _safe_action(fighter, action)
		fighter.callv("on_action_selected", [action, data, null])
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
func _real_data(panel, action: String, fighter, fallback, plan = null):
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
	if dn != null and typeof(dn) == TYPE_OBJECT:
		if dn.has_method("set_facing"):
			dn.callv("set_facing", [dir])
		var kind := String(pl.get("kind", ""))
		if kind == "block":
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
	var d = _call(button, "get_data", [])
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
						enemy.record_enemy_outcome(bk, act, b_act, b_def, "blocked")
	if bpid != 0 and b_act != "":
		var b_ctx = last_action_ctx.get(bpid, {})
		if typeof(b_ctx) != TYPE_DICTIONARY:
			b_ctx = {}
		_adapt_reward(b_act, b_ctx, 0.35, bpid)
		if learner != null:
			learner.record("skills", 0.2)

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
						enemy.record_enemy_outcome(bk, act, b_act, b_def, "blocked")
	if bpid != 0 and b_act != "":
		var b_ctx = last_action_ctx.get(bpid, {})
		if typeof(b_ctx) != TYPE_DICTIONARY:
			b_ctx = {}
		_adapt_reward(b_act, b_ctx, 0.55, bpid)
		if learner != null:
			learner.record("skills", 0.35)
		_last_guard_tick[bpid] = int(_field(game, "current_tick", 0))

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
func _classify_cand(a: Dictionary) -> String:
	var props: Dictionary = a.get("props", {})
	var mtype := int(props.get("type", -1))
	if mtype == 4:
		return "defense"
	if mtype >= 1 and mtype <= 3:
		return "offense"
	if mtype == 0:
		return "movement"
	return _classify_name(String(a.get("name", "")))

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