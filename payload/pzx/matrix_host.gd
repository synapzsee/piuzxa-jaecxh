extends Reference
# PZX-native host for the vendored YomihAI brain (v0.7.4).
#
# The idea: PZX stays the sole host and the clicker. Its proven, MP-safe
# submission path (_ui_select_move -> on_action_submitted, the same path human
# clicks take) stays exactly as it is; the vendored YomihAI stack (Simulator +
# MatrixBrain + Nash solver) becomes a pure decision LIBRARY that PZX calls
# each turn. No hook extensions, no Controller, no script-chain surgery — the
# brain never touches the game's hook chain or the UI panels; it simulates on
# ghost copies inside its own sandbox viewport and hands PZX a
# {action, data, extra} choice to click.
#
# Per driven seat:
#   turn start  -> catalog.begin_turn(), brain.reset_work()
#   each frame  -> brain.step(budget_usec)   (time-sliced, resumable — the
#                  game keeps its frame rate no matter how deep the thought)
#   when done   -> brain.finish() -> PZX clicks the choice
#   opponent's lock-in is fed to the habit model after the turn plays.

const Simulator = preload("res://pzx/yomih/Simulator.gd")
const MatrixBrain = preload("res://pzx/yomih/MatrixBrain.gd")
const MoveCatalog = preload("res://pzx/yomih/MoveCatalog.gd")
const Evaluator = preload("res://pzx/yomih/Evaluator.gd")
const Difficulty = preload("res://pzx/yomih/Difficulty.gd")
const OpponentModel = preload("res://pzx/yomih/OpponentModel.gd")
const RangeModel = preload("res://pzx/yomih/RangeModel.gd")
const LegalMoves = preload("res://pzx/yomih/LegalMoves.gd")

var game = null
var root_node = null      # a Node in the scene tree (PZX engine) — parents the sandbox/catalogs
var cfg = null
var seats := []           # fighter ids the brain decides for
var simulator = null
var sandbox = null
var catalogs := {}        # id -> MoveCatalog
var brains := {}          # id -> MatrixBrain
var habits := {}          # fighter id -> OpponentModel (theirs, learned)
var range_model = null    # shared threat-range model
var enabled := false
var build_error := ""

# Per-seat turn state: id -> {"start_usec": int, "deadline_usec": int, "done": bool}
var _turns := {}
var _handled_tick := {}      # pid -> tick of the last begin_turn (dedup)
var _cat_turn_tick := 0      # tick both catalogs were last reset on

# Append one line to user://pzx/brain.log. The godot file logger proved
# unreliable under load (it froze mid-line once, blinding a whole session),
# so the brain's own trace goes to a plain file with an explicit flush —
# always readable, even when godot.log is dead.
# Many optional params: call sites pass pre-split pieces (GDScript 3 has no
# varargs, and extra args to a 1-param func are dropped, not concatenated).
# store_string takes exactly ONE argument — a multi-arg call errors and the
# line is lost (that bug made this trace silently empty for a whole match).
func blog(a = "", b = "", c = "", d = "", e = "", f = "", g = "", h = "", i = "", j = "", k = "", l = ""):
	var path := "user://pzx/brain.log"
	var file = File.new()
	var err = file.open(path, File.READ_WRITE)
	if err == OK:
		file.seek_end()
	else:
		err = file.open(path, File.WRITE)
	if err != OK:
		print("PZX: brain.log open failed err=", err)
		return
	file.store_string(str(OS.get_system_time_msecs()) + "  "
		+ str(a) + str(b) + str(c) + str(d) + str(e) + str(f) + str(g)
		+ str(h) + str(i) + str(j) + str(k) + str(l) + "\n")
	file.flush()
	file.close()

# Build the ghost pool a frame after match start (engine._warm_host defers
# here). A failure lands in godot.log and leaves no turn armed, so the agent
# watchdog degrades the seat; success is traced here.
func warm_ghosts():
	if not enabled or simulator == null:
		return
	var t0 = OS.get_ticks_usec()
	simulator.ensure_pool()
	blog("ghost pool ready: ", simulator.ghosts.size(), " ghosts in ",
		(OS.get_ticks_usec() - t0) / 1000.0, " ms")

# Watchdog support: does this seat have a live turn in the host? False means
# begin_turn died before arming it — agent.gd then degrades that seat.
func has_turn(pid: int) -> bool:
	return _turns.has(pid)

func setup(game_, root, cfg_, seats_):
	game = game_
	root_node = root
	cfg = cfg_
	seats = seats_
	if game == null or root == null or seats.empty():
		build_error = "missing game/root/seats"
		return false
	sandbox = _make_sandbox()
	root.add_child(sandbox)
	simulator = Simulator.new()
	simulator.setup(game, sandbox)
	range_model = RangeModel.new()
	for id in [1, 2]:
		habits[id] = OpponentModel.new()
	var difficulty := int(cfg.get_flag("ai_mod_difficulty", 5))
	var personality := int(cfg.get_flag("ai_mod_personality", 0))
	for id in seats:
		var fighter = game.get_player(id)
		if fighter == null:
			build_error = "no player " + str(id)
			return false
		var catalog = MoveCatalog.new()
		root.add_child(catalog)
		catalog.setup(fighter, sandbox)
		catalogs[id] = catalog
		var evaluator = Evaluator.new()
		# int() casts: `id` is an untyped loop var, and `Variant * int` defeats
		# the static inference the game's custom 3.5.1 build enforces on `:=`.
		var seed_v := int(OS.get_ticks_usec()) + int(id) * 7919
		var brain = MatrixBrain.new(seed_v, simulator, catalogs, id, evaluator)
		Difficulty.apply(brain, evaluator, difficulty, personality)
		brain.range_model = range_model
		# Habits gate (their contract): only levels whose table has "habits" get
		# the learned habit model — Difficulty.apply nulls opponent_model for
		# the low levels, so re-assigning it unconditionally would re-enable it.
		if bool(Difficulty.level(difficulty).get("habits", false)):
			brain.opponent_model = habits.get(3 - id, null)
		brains[id] = brain
	# Diagnostics: catalog size proves the move list was discoverable at setup.
	for id2 in seats:
		var cat2 = catalogs.get(id2, null)
		var n2 := 0
		if cat2 != null and cat2.get("_entries") != null:
			n2 = int(cat2.get("_entries").size())
		print("PZX: yomih catalog P", id2, " entries=", n2)
	enabled = true
	# Warm the ghost pool a frame later (deferred): the first ghost build is
	# the risky part; keeping it out of the first turn means a failure there
	# degrades per-turn (agent watchdog) instead of wedging the match.
	root_node.call_deferred("_warm_host")
	blog("host setup ok, seats=", seats, " difficulty=", difficulty,
		" personality=", personality)
	return true

func controls(pid: int) -> bool:
	return enabled and seats.has(pid)

# ---- turn lifecycle -------------------------------------------------------

func begin_turn(pid: int):
	if not enabled or not brains.has(pid):
		return
	# Their contract: one turn start per seat per tick — the actionable hook
	# can fire twice, and a second begin() would reset the brain mid-thought.
	var tick = 0
	if game != null:
		tick = int(game.get("current_tick"))
	if int(_handled_tick.get(pid, -1)) == tick:
		return
	_handled_tick[pid] = tick
	# Their contract: the live game moved on since any earlier restore.
	simulator.invalidate()
	# Catalogs reset once per game tick, for both fighters, before anything
	# reads their extras (their _start_turn does this for all catalogs).
	if _cat_turn_tick != tick:
		_cat_turn_tick = tick
		for cid in catalogs:
			catalogs[cid].begin_turn()
	var brain = brains[pid]
	if brain.has_method("reset_work"):
		brain.reset_work()
	var t0 = OS.get_ticks_usec()
	# Crash safety (their contract): if a ghost lacks the live state, simulating
	# from it would crash the game — hold this turn without thinking.
	var missing = simulator.missing_states() if simulator != null else []
	if missing != null and not missing.empty():
		blog("P", pid, " tick ", tick, ": hold — ghosts lack ", str(missing))
		_turns[pid] = {"hold": true, "done": true,
			"start_usec": t0, "deadline_usec": 0}
		return
	# Kick off the turn's work — their Controller's contract:
	# brain.begin(my_id, my_legal, opp_legal). Without this the brain's work
	# queue stays empty and it "completes" instantly with a hold.
	var legal = _legal_actions(pid)
	var opp_legal = _legal_actions(3 - pid)
	brain.begin(pid, legal, opp_legal)
	var think_time := float(cfg.get_flag("ai_mod_think_time", 8.0))
	var complete := bool(brain.get("think_to_completion"))
	# Untyped: ternary inference is a trap on the game's custom 3.5.1 build.
	var cap = float(cfg.get_flag("ai_mod_complete_cap", 60.0)) if complete else think_time
	if complete:
		cap = min(cap, 60.0)
	_turns[pid] = {
		"start_usec": t0,
		"deadline_usec": OS.get_ticks_usec() + int(cap * 1000000.0),
		"done": false,
	}
	blog("P", pid, " tick ", tick, ": begin ok, legal=", legal.size(), "/",
		opp_legal.size(), " in ", (OS.get_ticks_usec() - t0) / 1000.0, " ms")

# The brain's legal-move list for a seat (their Controller.legal_actions core):
# Continue's extras carry the character's input_grounded/input_aerial stance
# flags, which LegalMoves needs for aerial/grounded usability.
func _legal_actions(pid: int) -> Array:
	var fighter = game.get_player(pid) if game != null else null
	if fighter == null:
		return []
	var extra = {}
	var cat = catalogs.get(pid, null)
	if cat != null and cat.has_method("extra_for"):
		var e = cat.extra_for("Continue")
		if typeof(e) == TYPE_DICTIONARY:
			extra = e
	return LegalMoves.get_legal_actions(fighter,
		bool(extra.get("input_grounded", false)), bool(extra.get("input_aerial", false)))

# Step every pending brain within this frame's budget. Returns the ids whose
# brains are ready to be finished (PZX clicks them right after).
func step_pending() -> Array:
	var ready := []
	if not enabled:
		return ready
	var base_budget := int(float(cfg.get_flag("ai_mod_frame_budget_ms", 12)) * 1000.0)
	var locked_factor := float(cfg.get_flag("ai_mod_locked_budget_factor", 3.0))
	var now = OS.get_ticks_usec()
	for pid in _turns.keys():
		var t = _turns.get(pid, null)
		if t == null:
			continue
		if bool(t.get("hold", false)):
			ready.append(pid)  # held turns (ghost safety) resolve immediately
			continue
		if bool(t.get("done", false)):
			continue
		var brain = brains.get(pid, null)
		if brain == null:
			_turns.erase(pid)
			continue
		# The opponent has locked in? More of each frame goes to finishing the
		# thought (the screen is paused while they wait).
		var budget := base_budget
		var other = game.get_player(3 - pid) if game != null else null
		if other != null and other.get("queued_action") != null:
			budget = max(base_budget, int(base_budget * locked_factor))
		var done := bool(brain.step(budget))
		if done or now >= int(t.get("deadline_usec", 0)):
			t["done"] = true
			ready.append(pid)
			blog("P", pid, ": thought done, ",
				(now - int(t.get("start_usec", 0))) / 1000.0, " ms")
	return ready

# The finished choice for a seat ({"action", "data", "extra"}), or null.
func take_choice(pid: int):
	var t0 = _turns.get(pid, null)
	if t0 != null and bool(t0.get("hold", false)):
		_turns.erase(pid)
		var chold = catalogs.get(pid, null)
		var exhold = null
		if chold != null and chold.has_method("extra_for"):
			exhold = chold.extra_for("Continue")
		blog("P", pid, ": choice Continue (held)")
		return {"action": "Continue", "data": null, "extra": exhold}
	var brain = brains.get(pid, null)
	if brain == null:
		return null
	var choice = brain.finish()
	if brain.has_method("settle"):
		brain.settle()
	_turns.erase(pid)
	if typeof(choice) == TYPE_DICTIONARY:
		blog("P", pid, ": choice ", String(choice.get("action", "?")))
	return choice

# Feed one played lock-in to the habit models (their OpponentModel contract:
# bucket + coarse category + action + previous). Called by PZX after the turn
# plays, so a brain never learns the move it is currently answering.
func observe_played(pid: int, action: String, bucket: String, category: String):
	var m = habits.get(pid, null)
	if m == null:
		return
	if m.has_method("observe"):
		m.observe(bucket, category, action, "")

# Usability re-check at pick time (their LegalMoves contract: some mod moves
# answer is_usable differently once picked — the game turns those into
# Forfeits). Returns the action to actually submit (possibly "Continue").
func safe_action_for(pid: int, choice):
	var fighter = game.get_player(pid) if game != null else null
	if fighter == null or choice == null:
		return "Continue"
	var state = fighter.state_machine.get_state(String(choice.get("action", "")))
	if state != null and not LegalMoves.usable_when_picked(fighter, state, choice.get("data"), choice.get("extra")):
		return "Continue"
	return String(choice.get("action", ""))

func describe(pid: int) -> String:
	var brain = brains.get(pid, null)
	if brain != null and brain.has_method("describe"):
		return String(brain.describe())
	return ""

func shutdown():
	for pid in brains.keys():
		var brain = brains.get(pid, null)
		if brain != null and brain.has_method("settle"):
			brain.settle()
	brains = {}
	catalogs = {}
	_turns = {}
	_handled_tick = {}
	_cat_turn_tick = 0
	if sandbox != null and is_instance_valid(sandbox):
		sandbox.queue_free()
	sandbox = null
	simulator = null
	enabled = false

# Their sandbox: a tiny viewport that never renders, hears nothing and takes no
# input — ghost Camera2Ds would otherwise hijack the view, and simulated
# sounds would play out loud.
func _make_sandbox() -> Viewport:
	var v = Viewport.new()
	v.name = "PZXSandbox"
	v.size = Vector2(4, 4)
	v.usage = Viewport.USAGE_2D
	v.disable_3d = true
	v.render_target_update_mode = Viewport.UPDATE_DISABLED
	v.audio_listener_enable_2d = false
	v.audio_listener_enable_3d = false
	v.gui_disable_input = true
	v.handle_input_locally = true
	return v