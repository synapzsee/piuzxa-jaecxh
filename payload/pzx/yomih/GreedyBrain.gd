# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends "res://pzx/yomih/Thinker.gd"

# Interim brain: exercises the simulator, candidate generation and time-sliced
# thinking in real matches. It simulates its candidate moves against a few likely
# opponent replies and picks one with a crude score (damage traded + frame advantage).
# Phases 4-5 replace the score with a real evaluation and the pick with an RPS solver.
#
# Work (all through the Thinker's priority queue, so a partial result is usable):
#   1. parry probes   simulate each parry vs each attacking reply to learn the exact
#                     timing that would perfectly parry it -> extra parry candidates
#   2. screening      every candidate vs every reply, breadth-first (all candidates vs
#                     reply 0 before any vs reply 1)
#   3. refinement     neighbours of the best few candidates' data (aim, distance, ...)

const Simulator = preload("res://pzx/yomih/Simulator.gd")
const Candidates = preload("res://pzx/yomih/Candidates.gd")

const MAX_REPLIES = 4        # hold + up to 3 sampled opponent candidates
const MAX_TICKS = 60
const REFINE_TOP = 3
const FRAME_ADVANTAGE_WEIGHT = 8.0
const TEMPERATURE = 12.0     # softmax randomness over moves' scores (higher = more random)

enum Task { PARRY, EVAL }
const PRIORITY_PARRY = -1.0
const PRIORITY_REFINE = 100.0

var rng = RandomNumberGenerator.new()
var catalogs = null          # id -> MoveCatalog
var evaluator = null         # Evaluator; null = the old crude score (lab A/B tests)
var term_stats = {}          # term -> [sum of |value|, count], when tracking is on
var track_terms = false
var _terms_sum = []          # per candidate: term -> summed value (for describe())

var my_id = 0
var my_fighter = null
var cands = []               # my candidates
var replies = []             # opponent candidates tested against
var score_sum = []
var score_count = []
var _keys = {}
var _parry_timings = {}      # parry action -> Array of {count, low}
var _parry_pending = 0
var _refined = false
var _start_hp = [0, 0]
var _start_distance = 0.0
var range_model = null       # RangeModel shared by both brains; fed from every simulation

func _init(seed_value, simulator_, catalogs_, ghost_index_, evaluator_).(simulator_, ghost_index_):
	rng.seed = seed_value
	catalogs = catalogs_
	evaluator = evaluator_

func begin(my_id_, my_legal: Array, opp_legal: Array):
	reset_work()
	my_id = my_id_
	my_fighter = simulator.live.get_player(my_id)
	var opp_id = 3 - my_id
	_start_hp = [simulator.live.p1.hp, simulator.live.p2.hp]
	var a = simulator.live.p1.get_pos()
	var b = simulator.live.p2.get_pos()
	_start_distance = Vector2(float(a.x) - float(b.x), float(a.y) - float(b.y)).length()
	cands = []
	score_sum = []
	score_count = []
	_terms_sum = []
	_keys.clear()
	_parry_timings.clear()
	_parry_pending = 0
	_refined = false
	for c in Candidates.coarse(my_fighter, catalogs[my_id], my_legal):
		_add(c)

	var opp_cands = Candidates.coarse(simulator.live.get_player(opp_id), catalogs[opp_id], opp_legal)
	replies = []
	var sampled_actions = {}
	for c in opp_cands:
		if c.action == "Continue" and not c.reverse and not c.feint:
			replies.append(c)
			sampled_actions[c.action] = true
			break
	var pool = []
	for c in opp_cands:
		if not sampled_actions.has(c.action):
			pool.append(c)
	while replies.size() < MAX_REPLIES and not pool.empty():
		var pick = pool[rng.randi_range(0, pool.size() - 1)]
		replies.append(pick)
		sampled_actions[pick.action] = true
		var rest = []
		for c in pool:
			if not sampled_actions.has(c.action):
				rest.append(c)
		pool = rest

	# Nothing to decide with a single option (typically hold while being comboed).
	if cands.size() <= 1:
		_refined = true
		return
	for action in Candidates.parry_actions(catalogs[my_id], my_legal):
		_parry_timings[action] = []
		for r in range(replies.size()):
			if replies[r].action != "Continue":
				queue.push([Task.PARRY, action, r], PRIORITY_PARRY)
				_parry_pending += 1
	for r in range(replies.size()):
		for m in range(cands.size()):
			queue.push([Task.EVAL, m, r], float(r))

# Picks among *moves*, not candidates: each move is represented by its best-scoring
# variant (aim, timing, reverse, free cancel...), then a softmax over those. Sampling
# over raw candidates let a mediocre move with many variants (4+ parry timings, 8 lasso
# aims) outweigh a better move with one, which made the AI pick nonsense.
func finish() -> Dictionary:
	var best_per_action = {} # action -> candidate index
	for i in range(cands.size()):
		if score_count[i] == 0:
			continue
		var action = cands[i].action
		if not best_per_action.has(action) or _avg(i) > _avg(best_per_action[action]):
			best_per_action[action] = i
	if best_per_action.empty():
		if cands.empty():
			return {"action": "Continue", "data": null, "extra": catalogs[my_id].extra_for("Continue")}
		return Candidates.input_of(cands[0])
	var top = -INF
	for action in best_per_action:
		top = max(top, _avg(best_per_action[action]))
	var total = 0.0
	var weights = {}
	for action in best_per_action:
		var w = exp((_avg(best_per_action[action]) - top) / TEMPERATURE)
		weights[action] = w
		total += w
	var pick = rng.randf() * total
	for action in best_per_action:
		pick -= weights[action]
		if pick <= 0.0:
			return Candidates.input_of(cands[best_per_action[action]])
	return Candidates.input_of(cands[best_per_action.values()[0]])

func _avg(i) -> float:
	return score_sum[i] / score_count[i]

func describe() -> String:
	if cands.size() <= 1:
		return "only one option"
	var ranked = []
	for i in range(cands.size()):
		if score_count[i] > 0:
			ranked.append([score_sum[i] / score_count[i], i])
	ranked.sort_custom(self, "_by_score_desc")
	var parts = []
	for j in range(min(6, ranked.size())):
		var c = cands[ranked[j][1]]
		parts.append("%s%s%s %.0f" % [c.action, " R" if c.reverse else "", " FC" if c.feint else "", ranked[j][0]])
	var timed = 0
	for action in _parry_timings:
		timed += _parry_timings[action].size()
	var why = ""
	if not ranked.empty() and evaluator != null:
		var i = ranked[0][1]
		var term_parts = []
		for key in _terms_sum[i]:
			var avg = _terms_sum[i][key] / score_count[i]
			if abs(avg) >= 1.0:
				term_parts.append("%s %+.0f" % [key, avg])
		why = " | best because: " + PoolStringArray(term_parts).join(", ")
	var reach = (" | " + range_model.describe()) if range_model != null else ""
	return "%d sims, %d candidates x %d replies, %d parry timings found, top: %s%s%s" % [
		sims_run, cands.size(), replies.size(), timed, PoolStringArray(parts).join(", "), why, reach]

# --- Thinker hooks ----------------------------------------------------------------

func _prepare_task(task):
	if task[0] == Task.PARRY:
		return Candidates.parry_probe_spec(my_id, catalogs[my_id], task[1], Candidates.input_of(replies[task[2]]))
	var inputs = {}
	inputs[my_id] = Candidates.input_of(cands[task[1]])
	inputs[3 - my_id] = Candidates.input_of(replies[task[2]])
	return {"inputs": inputs, "max_ticks": MAX_TICKS, "stop": Simulator.Stop.WHEN_BOTH_READY}

func _finish_task(task, g, result):
	if task[0] == Task.PARRY:
		var timing = Candidates.read_parry_timing(g, my_id)
		if timing != null:
			_parry_timings[task[1]].append(timing)
		_parry_pending -= 1
		if _parry_pending == 0:
			_add_timed_parries()
		return
	var m = task[1]
	score_count[m] += 1
	if range_model != null:
		# Whoever dealt damage in this simulation can hit from the starting distance.
		if g.get_player(3 - my_id).hp < _start_hp[2 - my_id]:
			range_model.record_hit(my_id, _start_distance)
		if g.get_player(my_id).hp < _start_hp[my_id - 1]:
			range_model.record_hit(3 - my_id, _start_distance)
	if evaluator == null:
		score_sum[m] += _crude_score(g, result)
		return
	var terminal = evaluator._terminal(g.get_player(my_id), g.get_player(3 - my_id))
	if terminal != null:
		score_sum[m] += terminal
		return
	var parts = evaluator.terms(g, my_id, result, MAX_TICKS)
	for key in parts:
		score_sum[m] += parts[key]
		_terms_sum[m][key] = _terms_sum[m].get(key, 0.0) + parts[key]
		if track_terms:
			var s = term_stats.get(key, [0.0, 0])
			s[0] += abs(parts[key])
			s[1] += 1
			term_stats[key] = s

func _on_idle() -> bool:
	if _refined:
		return false
	_queue_refinement()
	return not queue.empty()

# --- Internals ----------------------------------------------------------------------

func _by_score_desc(a, b):
	return a[0] > b[0]

func _add(c) -> int:
	if _keys.has(c.key):
		return -1
	_keys[c.key] = cands.size()
	cands.append(c)
	score_sum.append(0.0)
	score_count.append(0)
	_terms_sum.append({})
	return cands.size() - 1

func _add_timed_parries():
	for parry_action in _parry_timings:
		for v in catalogs[my_id].parry_variants(parry_action, _parry_timings[parry_action]):
			var i = _add(Candidates.make(catalogs[my_id], parry_action, v, false, false, null))
			if i >= 0:
				for r in range(replies.size()):
					queue.push([Task.EVAL, i, r], float(r))

func _queue_refinement():
	_refined = true
	var ranked = []
	for i in range(cands.size()):
		if score_count[i] > 0 and cands[i].data != null:
			ranked.append([score_sum[i] / score_count[i], i])
	ranked.sort_custom(self, "_by_score_desc")
	for j in range(min(REFINE_TOP, ranked.size())):
		for c in Candidates.refine(catalogs[my_id], cands[ranked[j][1]]):
			var i = _add(c)
			if i >= 0:
				for r in range(replies.size()):
					queue.push([Task.EVAL, i, r], PRIORITY_REFINE + r)

# The Phase 2-3 placeholder score, kept only as the baseline for A/B tests.
func _crude_score(g, result) -> float:
	var me = g.get_player(my_id)
	var them = me.opponent
	if them.hp <= 0:
		return 100000.0
	if me.hp <= 0:
		return -100000.0
	var my_ready = result.ready[my_id - 1] if result.ready[my_id - 1] >= 0 else MAX_TICKS
	var their_ready = result.ready[2 - my_id] if result.ready[2 - my_id] >= 0 else MAX_TICKS
	var advantage = clamp(their_ready - my_ready, -20, 20)
	var damage_dealt = _start_hp[2 - my_id] - them.hp
	var damage_taken = _start_hp[my_id - 1] - me.hp
	return damage_dealt - damage_taken + advantage * FRAME_ADVANTAGE_WEIGHT
