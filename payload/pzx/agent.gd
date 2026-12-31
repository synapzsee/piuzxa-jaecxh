extends Reference
# PZX decision core: perception -> context -> candidates -> scoring -> submit.
#
# Motor path: the real UI submission (Network.action_button_panels[id]
# .on_action_submitted), with fighter.on_action_selected as fallback — the
# same code paths a human press flows through. Submissions are retried each
# tick until the panel accepts them (it guards with its own locked_in flag).
#
# Perception sources (all live, all null-guarded):
#   - GameHooks events (post_tick, player_actionable, player_acted, combat)
#   - fighter fields: hp, super_meter, supers_available, opponent, position
#   - state machine: current state name + observed duration statistics
#   - projectiles via object_spawned
#
# Move knowledge: discovered at match start from action_cancels via movedb,
# classified by name tokens, enriched online (state duration stats, adaptive
# weights). Nothing about specific characters is hardcoded.

const TAG := "PZX"

var engine = null
var cfg = null
var safety = null
var movedb = null
var adapt = null
var hooks = null

var game = null
var last_tick := -1
var turn_player := 0
var pending := {}          # pid -> {"action": String, "data", "ts": int}
var last_action := {}      # pid -> String (last submitted move)
var last_action_ctx := {}  # pid -> Dictionary (context at submit time)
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

var stats := {
	"turns": 0, "submitted": 0, "hits_landed": 0, "exchanges_lost": 0,
	"blocked": 0, "parried": 0, "clashes": 0, "matches": 0, "wins": 0,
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
	opp_last_action = ""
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
	}
	if adapt == null:
		var a = load("res://pzx/adapt.gd")
		if a != null:
			adapt = a.new()
			adapt.load_state()
	match_version = _game_version()
	if engine != null and engine.cfg != null:
		engine.cfg.set_flag("_game_version_cache", match_version)
	if not logged_moves:
		logged_moves = true
		_log_moves()

func on_game_ended(g, winner):
	stats.matches = stats.get("matches", 1)
	var w = int(winner)
	if w == 1 or w == 2:
		if last_action.has(w):
			_adapt_reward(String(last_action[w]), last_action_ctx.get(w, {}), 2.0)
		var loser = (w % 2) + 1
		if last_action.has(loser):
			_adapt_reward(String(last_action[loser]), last_action_ctx.get(loser, {}), -1.0)
	if adapt != null:
		adapt.save_state()
	pending = {}
	turn_player = 0

# ---------------------------------------------------------------- hooks

func on_player_actionable(player):
	if player == null or typeof(player) != TYPE_OBJECT:
		return
	var pid := _player_id(player)
	if pid == 0:
		return
	if not _should_drive(pid):
		print(TAG, ": actionable p", pid, " not driven")
		return
	print(TAG, ": actionable p", pid)
	turn_player = pid
	var opp = _field(player, "opponent", null)
	var ctx := _context(player, opp)
	var actions := _candidates(player)
	if actions.empty():
		_queue(pid, "Continue", null, ctx)
		return
	var best := _pick_best(actions, player, opp, ctx)
	if best == null:
		_queue(pid, "Continue", null, ctx)
		return
	_queue(pid, String(best.name), _data_for(best, ctx), ctx)

func on_player_acted(player, action, data, extra):
	var pid := _player_id(player)
	if pid == 0:
		return
	if pending.has(pid):
		pending.erase(pid)
	if turn_player == pid:
		turn_player = 0
	# Remember the opponent's pick for prediction features.
	var me := _local_ids()
	if not me.has(pid):
		opp_last_action = String(action)
		opp_last_ctx = last_action_ctx.get(pid, {})
	else:
		# In hotseat both sides are "local"; still track for punish stats.
		if opp_last_action == "":
			opp_last_action = String(action)

func on_combat_event(kind: String, a, b):
	match kind:
		"blocked":
			stats.blocked = int(stats.get("blocked", 0)) + 1
			_resolve_block(String(a), a, b)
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
		projectiles = projectiles.slice(projectiles.size() - 64)

# ---------------------------------------------------------------- tick loop

func tick(g):
	game = g
	var t := int(_field(g, "current_tick", last_tick))
	last_tick = t
	_track_hp(g)
	# Retry pending submissions until the panel accepts them.
	poll()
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
	# Drop dead projectiles.
	_prune_projectiles()

func _track_hp(g):
	# Cheap proxy for landed hits: opponent hp dropping while we hold the
	# initiative counts as a hit for the adaptive layer's stats.
	for pid in [1, 2]:
		var me = _player(g, pid)
		var opp = _player(g, (pid % 2) + 1)
		if me == null or opp == null:
			continue
		var hp := int(_field(opp, "hp", -1))
		var prev = _hp_seen.get(pid, hp)
		_hp_seen[pid] = hp
		if hp >= 0 and hp < prev and prev - hp >= 5 and last_action.has(pid):
			var cls := _classify_name(String(last_action[pid]))
			if cls == "offense":
				stats.hits_landed = int(stats.get("hits_landed", 0)) + 1
				_adapt_reward(String(last_action[pid]), last_action_ctx.get(pid, {}), 0.25)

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

func _pick_best(actions: Array, fighter, opp, ctx: Dictionary) -> Dictionary:
	var best = null
	var best_score := -1e9
	var aggression := float(cfg.get_flag("aggression", 0.5)) if cfg != null else 0.5
	var defense := float(cfg.get_flag("defense", 0.6)) if cfg != null else 0.6
	var threat := int(ctx.get("threat", 0))
	var punish := bool(ctx.get("punish", false))
	for a in actions:
		var s := 0.0
		var cls := _classify(a)
		if threat >= 2:
			if cls == "defense":
				s += 2.0 * defense
			elif cls == "movement":
				s += 0.6 * defense
			else:
				s -= 0.4
		elif threat == 1:
			if cls == "defense":
				s += 0.8 * defense
			elif cls == "movement":
				s += 0.5
		if punish:
			if cls == "offense":
				s += 1.2 + 1.6 * aggression
			elif cls == "movement":
				s += 0.4
		elif threat == 0:
			# Nothing incoming: prefer pressing offense over turtling.
			if cls == "offense":
				s += 0.3 * aggression
			elif cls == "defense":
				s -= 0.1
		# Spacing sense: at range, prefer projectiles/heavy; up close, prefer
		# fast attacks and throws over long whiffs.
		var dist := int(ctx.get("dist", 300))
		if dist > 260:
			if _is_projectile_like(a):
				s += 0.9 * aggression
			elif cls == "offense":
				s += 0.2
		elif dist < 90:
			if cls == "offense":
				s += 0.5 * aggression
			if _is_throw_like(a):
				s += 0.3
		# Meter: spend supers when ahead or finishing.
		var hp_diff := int(ctx.get("hp_diff", 0))
		if int(_field(fighter, "supers_available", 0)) > 0:
			if _is_super_like(a):
				if hp_diff >= 0 or threat >= 1:
					s += 0.8
				else:
					s += 0.2
		# Anti-spam: avoid repeating the exact same move twice in a row.
		var pid := _player_id(fighter)
		if pid != 0 and String(last_action.get(pid, "")) == String(a.name):
			s -= 0.35
		s += _adapt_score(a, ctx)
		if s > best_score:
			best_score = s
			best = a
	return best

func _adapt_score(a: Dictionary, ctx: Dictionary) -> float:
	if adapt == null:
		return 0.0
	return float(adapt.score_adjust(String(a.name), ctx)) * 0.5

func _adapt_reward(action: String, ctx: Dictionary, r: float):
	if adapt == null:
		return
	var c := ctx.duplicate()
	c["adaptivity"] = float(cfg.get_flag("adaptivity", 0.5)) if cfg != null else 0.5
	adapt.reward(action, c, r)

func _context(fighter, opp) -> Dictionary:
	var ctx := {
		"dist": 300, "hp_diff": 0, "threat": 0, "counter": false,
		"meter": 0, "meter_max": 100, "punish": false,
	}
	if fighter == null:
		return ctx
	ctx.hp_diff = int(_field(fighter, "hp", 0)) - int(_field(opp, "hp", 0))
	ctx.meter = int(_field(fighter, "super_meter", 0))
	var fp = _call(fighter, "get_pos", [])
	var op = _call(opp, "get_pos", [])
	if fp != null and op != null and typeof(fp) == TYPE_VECTOR2 and typeof(op) == TYPE_VECTOR2:
		ctx.dist = int(abs(fp.x - op.x))
	ctx.threat = _threat_level(fighter, opp, ctx)
	ctx.punish = _in_punish_window(opp)
	ctx.counter = opp_last_action != "" and _is_slow_move(opp_last_action)
	return ctx

func _threat_level(fighter, opp, ctx: Dictionary) -> int:
	if opp == null:
		return 0
	var cs = _call(opp, "current_state", [])
	var sname := ""
	if cs != null and typeof(cs) == TYPE_OBJECT:
		sname = String(_field(cs, "name", ""))
	var dist := int(ctx.get("dist", 300))
	var hostile := _classify_name(sname) == "offense"
	# Live projectiles aimed at us raise the threat.
	for p in projectiles:
		if p != null and _field(p, "host", null) == opp:
			return 2
	if hostile and dist < 220:
		return 2
	if hostile and dist < 420:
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

func _candidates(fighter) -> Array:
	var out := []
	if fighter == null or movedb == null:
		return out
	var ac = _field(fighter, "action_cancels", null)
	if typeof(ac) != TYPE_DICTIONARY:
		return out
	for category in ac:
		var list = ac[category]
		if typeof(list) != TYPE_ARRAY:
			continue
		for state in list:
			if state == null or typeof(state) != TYPE_OBJECT:
				continue
			if not bool(_field(state, "show_in_menu", true)):
				continue
			if not _usable(state):
				continue
			out.append({
				"name": String(_field(state, "name", "")),
				"category": String(category),
				"data_ui": _field(state, "data_ui_scene", null),
				"state": state,
			})
	return out

func _usable(state) -> bool:
	if state.has_method("is_usable"):
		return bool(state.call("is_usable"))
	return true

func _data_for(a: Dictionary, ctx: Dictionary):
	# Mirror the UI: moves with a data UI receive a direction payload; the
	# neutral direction is {"x": 0, "y": 0} (8Way's vector form). Moves without
	# one get null, exactly like the no-direction case.
	if a.data_ui != null:
		return {"x": 0, "y": 0}
	return null

# ---------------------------------------------------------------- motor

func _queue(pid: int, action: String, data, ctx: Dictionary):
	pending[pid] = {"action": action, "data": data, "ts": OS.get_ticks_msec()}
	last_action[pid] = action
	last_action_ctx[pid] = ctx
	stats.turns = int(stats.get("turns", 0)) + 1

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
	var d = {
		"msec": now,
		"game": g != null,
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
		"adapt_weights": adapt.weights.size() if adapt != null else 0,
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
	if _poll_n % 180 == 0 and game != null and _debug():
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
	if game != null:
		if not (bool(_field(game, "p1_turn", true)) and bool(_field(game, "p2_turn", true))):
			return
	for pid in pending.keys():
		var p = pending.get(pid, null)
		if p == null:
			continue
		if _submit(int(pid), String(p.action), p.data):
			continue
		# Panel missing entirely (UI not initialized?) -> fallback once stale.
		if _panel(int(pid)) == null and int(OS.get_ticks_msec()) - int(p.ts) > 500:
			var f = _player(game, int(pid))
			if f != null and f.has_method("on_action_selected"):
				f.callv("on_action_selected", [String(p.action), p.data, null])
				stats.submitted = int(stats.get("submitted", 0)) + 1
				if logged_submits < 12:
					logged_submits += 1
					print(TAG, ": submit(fallback) p", pid, " -> ", p.action)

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

func _submit(pid: int, action: String, data) -> bool:
	var panel = _panel(pid)
	if panel != null:
		if not panel.has_method("on_action_submitted"):
			return false
		# Panel exists but the UI has not opened it yet — stay pending and
		# retry from tick() once it is active, so the normal UI path runs.
		if not bool(_field(panel, "active", true)):
			return false
		panel.callv("on_action_submitted", [action, data])
		stats.submitted = int(stats.get("submitted", 0)) + 1
		if logged_submits < 12:
			logged_submits += 1
			print(TAG, ": submit p", pid, " -> ", action, " data=", data)
		return true
	# Fallback: direct fighter commit (same slot the panel signal feeds).
	var f = _player(game, pid)
	if f != null and f.has_method("on_action_selected"):
		f.callv("on_action_selected", [action, data, null])
		stats.submitted = int(stats.get("submitted", 0)) + 1
		if logged_submits < 12:
			logged_submits += 1
			print(TAG, ": submit(fallback) p", pid, " -> ", action)
		return true
	return false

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

# ---------------------------------------------------------------- helpers

func _resolve_block(blocker_name: String, blocker, attacker):
	# Our attack got blocked -> mild negative for the move we committed.
	var pid := _player_id(attacker)
	if pid != 0 and _local_ids().has(pid) and last_action.has(pid):
		_adapt_reward(String(last_action[pid]), last_action_ctx.get(pid, {}), -0.3)
		stats.exchanges_lost = int(stats.get("exchanges_lost", 0)) + 1

func _resolve_parry(parrier, attacker):
	var pid := _player_id(attacker)
	if pid != 0 and _local_ids().has(pid) and last_action.has(pid):
		_adapt_reward(String(last_action[pid]), last_action_ctx.get(pid, {}), -0.6)
		stats.exchanges_lost = int(stats.get("exchanges_lost", 0)) + 1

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
	var root = _tree_root()
	if root == null:
		return null
	return root.get_node_or_null("Network")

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

func _classify(a: Dictionary) -> String:
	return _classify_name(String(a.get("name", "")))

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

func _is_projectile_like(a: Dictionary) -> bool:
	var lower := String(a.get("name", "")).to_lower()
	for tok in ["ball", "blast", "bolt", "beam", "shot", "projectile", "gas", "bomb", "spike", "wave", "fire"]:
		if tok in lower:
			return true
	return false

func _is_throw_like(a: Dictionary) -> bool:
	var lower := String(a.get("name", "")).to_lower()
	return "grab" in lower or "throw" in lower or "bite" in lower or "pounce" in lower

func _is_super_like(a: Dictionary) -> bool:
	var lower := String(a.get("name", "")).to_lower()
	if "burst" in lower:
		return false
	return "super" in lower or "ultimate" in lower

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
	return s
