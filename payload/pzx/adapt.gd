extends Reference
# Adaptive layer: one linear model mapping match-context features to
# per-action value adjustments, learned online from combat events.
#
# Design rationale (the "neural network, without training" question):
# an untrained network is a random function; a pretrained one needs a dataset
# we do not have. A reward-updated linear scorer over features extracted from
# the game's own state is the honest adaptive core here — it learns from
# play, stays interpretable (weights live in user://pzx/adapt.json as plain
# numbers), and costs nothing at inference time.
#
# Update rule per observed outcome:
#   w[action] += lr * adaptivity * (reward - prediction) * features
# with an exploration bonus decaying as the action's sample count grows.

const TAG := "PZX"
const ADAPT_PATH := "user://pzx/adapt.json"
const ADAPT_DIR := "user://pzx"

const FEAT_NAMES := [
	"bias",
	"dist_far", "dist_mid", "dist_close",
	"hp_lead", "hp_behind", "hp_even",
	"threat_low", "threat_high",
	"counter_window",
	"meter_full", "meter_low",
	"is_punish",
]
const FEAT_COUNT := 16

var weights := {}        # action name -> Array[float] (FEAT_COUNT)
var counts := {}         # action name -> int selections
var total_count := 0
var rewards_sum := {}    # action name -> float accumulated reward
var lr := 0.06

func load_state():
	weights = {}
	counts = {}
	rewards_sum = {}
	total_count = 0
	var f = File.new()
	if f.file_exists(ADAPT_PATH):
		if f.open(ADAPT_PATH, File.READ) == OK:
			var parsed = JSON.parse(f.get_as_text())
			f.close()
			if parsed.error == OK and typeof(parsed.result) == TYPE_DICTIONARY:
				var r = parsed.result
				total_count = int(r.get("total_count", 0))
				var w = r.get("weights", {})
				if typeof(w) == TYPE_DICTIONARY:
					for k in w:
						var arr = w[k]
						if typeof(arr) == TYPE_ARRAY and arr.size() == FEAT_COUNT:
							var fv := []
							for x in arr:
								fv.append(float(x))
							weights[String(k)] = fv
				var c = r.get("counts", {})
				if typeof(c) == TYPE_DICTIONARY:
					for k in c:
						counts[String(k)] = int(c[k])
				var rs = r.get("rewards_sum", {})
				if typeof(rs) == TYPE_DICTIONARY:
					for k in rs:
						rewards_sum[String(k)] = float(rs[k])

func save_state():
	var d = Directory.new()
	if not d.dir_exists(ADAPT_DIR):
		d.make_dir_recursive(ADAPT_DIR)
	var out := {}
	out["total_count"] = total_count
	out["weights"] = weights
	out["counts"] = counts
	out["rewards_sum"] = rewards_sum
	var f = File.new()
	if f.open(ADAPT_PATH, File.WRITE) == OK:
		f.store_string(JSON.print(out, "  "))
		f.close()

func _w_for(action: String) -> Array:
	if not weights.has(action):
		var w := []
		for i in range(FEAT_COUNT):
			w.append(0.0)
		weights[action] = w
	return weights[action]

# ctx: Dictionary with keys:
#   dist: int pixels between fighters (0 if unknown)
#   hp_diff: int (self hp - opponent hp)
#   threat: int 0..2 (none / medium / high incoming)
#   counter: bool (opponent just committed a slow/recoverable move)
#   meter: int self super meter (0..100 scale unknown -> normalized by caller)
#   meter_max: int
#   punish: bool (opponent in recovery window per timing data)
func features(ctx: Dictionary) -> Array:
	var f := []
	for i in range(FEAT_COUNT):
		f.append(0.0)
	f[0] = 1.0
	var dist = int(ctx.get("dist", 0))
	if dist > 300:
		f[1] = 1.0
	elif dist > 120:
		f[2] = 1.0
	else:
		f[3] = 1.0
	var hp_diff = int(ctx.get("hp_diff", 0))
	if hp_diff > 10:
		f[4] = 1.0
	elif hp_diff < -10:
		f[5] = 1.0
	else:
		f[6] = 1.0
	var threat = int(ctx.get("threat", 0))
	if threat == 2:
		f[7] = 1.0
	elif threat == 1:
		f[8] = 1.0
	if bool(ctx.get("counter", false)):
		f[9] = 1.0
	var meter_max = max(int(ctx.get("meter_max", 1)), 1)
	var meter = float(ctx.get("meter", 0)) / float(meter_max)
	if meter >= 0.99:
		f[10] = 1.0
	elif meter <= 0.25:
		f[11] = 1.0
	if bool(ctx.get("punish", false)):
		f[12] = 1.0
	return f

func _prediction(action: String, f: Array) -> float:
	var w = _w_for(action)
	var s := 0.0
	for i in range(min(f.size(), w.size())):
		s += w[i] * f[i]
	return s

func _exploration(action: String) -> float:
	var n = counts.get(action, 0)
	if total_count <= 0:
		return 0.25
	return 0.5 / float(1 + n) * (1.0 / (1.0 + float(total_count) / 500.0)) + 0.05

# Returns the adjustment to add to the heuristic score for this action.
func score_adjust(action: String, ctx: Dictionary) -> float:
	var f = features(ctx)
	return _prediction(action, f) + _exploration(action)

# Record the outcome of a selection. reward in [-1, 1]:
#   +1 clean hit landed, +0.5 hit, 0 neutral, -0.3 whiffed/blocked,
#   -0.6 parried, -1 got counter-hit / lost the exchange, +2 match won.
func reward(action: String, ctx: Dictionary, r: float):
	var f = features(ctx)
	var pred = _prediction(action, f)
	var w = _w_for(action)
	var adaptivity = float(ctx.get("adaptivity", 0.5))
	var eff_lr = lr * (0.25 + adaptivity)
	var err = r - pred
	for i in range(min(f.size(), w.size())):
		w[i] = clamp(w[i] + eff_lr * err * f[i], -2.0, 2.0)
	counts[action] = counts.get(action, 0) + 1
	total_count += 1
	rewards_sum[action] = rewards_sum.get(action, 0.0) + r
	# Periodic save (every 16 selections) to bound I/O.
	if total_count % 16 == 0:
		save_state()

func action_stats(action: String) -> Dictionary:
	var n = counts.get(action, 0)
	var rs = rewards_sum.get(action, 0.0)
	return {"count": n, "avg_reward": (rs / float(n)) if n > 0 else 0.0}

func reset():
	weights = {}
	counts = {}
	rewards_sum = {}
	total_count = 0
	save_state()
