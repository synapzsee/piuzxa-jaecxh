extends Reference
# PZX neural component — an online-trained MLP, the agent's generalising value
# function. Toggleable from the menu (config "neural").
#
# Architecture: N_IN inputs -> N_HID tanh hidden units -> 1 linear output,
# trained online with one gradient-descent step per observed outcome. Small
# enough to cost nothing per frame, big enough to learn real structure.
#
# Why it works "without training data":
#   There is no pretrained dataset (and an untrained net is a random function).
#   Instead the net learns from the game's own feedback: each turn it is fed a
#   feature vector and, once the outcome is known, a reward; it nudges its
#   weights to predict that reward. Crucially the inputs are the move's actual
#   gameplay properties (damage, startup, reach, multi-hit, knockdown, combo
#   follow-up, projectile, grab, type...), the match context (distance, HP,
#   threat, meter, stagnation, momentum, opponent-prediction) and the ACTIVE
#   STYLE PROFILE — not move names. So the learned function generalises to
#   characters/moves it has never seen (including mods) AND adapts to whatever
#   style mix the player picks.
#
# It complements adapt.gd (per-action linear memorisation): adapt.gd remembers
# "move X is good in context C", neural.gd learns the general shape "moves with
# these properties are good in this kind of situation, under this style".
#
# Weights persist as plain numbers in user://pzx/neural.json.

const TAG := "PZX"
const NET_PATH := "user://pzx/neural.json"
const NET_DIR := "user://pzx"

const N_IN := 42
const N_HID := 14
const W_CLAMP := 4.0

# ---- feature layout (must match feature_vector below) ----
# context (0..15)
const F_BIAS := 0
const F_DIST_FAR := 1
const F_DIST_MID := 2
const F_DIST_CLOSE := 3
const F_HP_LEAD := 4
const F_HP_BEHIND := 5
const F_HP_EVEN := 6
const F_THREAT_LOW := 7
const F_THREAT_HIGH := 8
const F_METER_FULL := 9
const F_METER_LOW := 10
const F_PUNISH := 11
const F_COUNTER := 12
const F_STAGNANT := 13
const F_HP_RATIO := 14
const F_MOMENTUM := 15
# opponent prediction (16..18)
const F_PRED_ATTACK := 16
const F_PRED_DEFENSE := 17
const F_PRED_MOVEMENT := 18
# move properties (19..34)
const F_DAMAGE := 19
const F_STARTUP := 20
const F_REACH := 21
const F_PROJECTILE := 22
const F_GRAB := 23
const F_TYPE_OFFENSE := 24
const F_TYPE_DEFENSE := 25
const F_TYPE_MOVEMENT := 26
const F_SUPER := 27
const F_MULTIHIT := 28
const F_KNOCKDOWN := 29
const F_FOLLOWUP := 30
const F_LAUNCH := 31
const F_WALLSLAM := 32
const F_CANCELLABLE := 33
const F_GUARDBREAK := 34
# active style profile (35..41)
const F_ST_AGGR := 35
const F_ST_DEF := 36
const F_ST_DMG := 37
const F_ST_FLASHY := 38
const F_ST_COMBO := 39
const F_ST_PRESS := 40
const F_ST_RISK := 41

var w1 := []   # N_HID x N_IN
var b1 := []   # N_HID
var w2 := []   # N_HID
var b2 := 0.0
var samples := 0
var lr_base := 0.06

func _init():
	_init_weights()

func _init_weights():
	# Deterministic small init (no RNG dependency, reproducible fresh starts).
	w1 = []
	b1 = []
	for j in range(N_HID):
		var row := []
		for i in range(N_IN):
			row.append(0.06 * sin(float(j * N_IN + i) * 1.7 + float(j) * 0.3))
		w1.append(row)
		b1.append(0.0)
	w2 = []
	for j in range(N_HID):
		w2.append(0.06 * cos(float(j) * 2.3))
	b2 = 0.0

func load_state():
	_init_weights()
	samples = 0
	var f = File.new()
	if f.file_exists(NET_PATH):
		if f.open(NET_PATH, File.READ) == OK:
			var parsed = JSON.parse(f.get_as_text())
			f.close()
			if parsed.error == OK and typeof(parsed.result) == TYPE_DICTIONARY:
				var r = parsed.result
				samples = int(r.get("samples", 0))
				var lw1 = r.get("w1", [])
				if typeof(lw1) == TYPE_ARRAY and lw1.size() == N_HID:
					var ok := true
					for row in lw1:
						if typeof(row) != TYPE_ARRAY or row.size() != N_IN:
							ok = false
					if ok:
						w1 = lw1
					var lb1 = r.get("b1", [])
					if typeof(lb1) == TYPE_ARRAY and lb1.size() == N_HID:
						b1 = lb1
					var lw2 = r.get("w2", [])
					if typeof(lw2) == TYPE_ARRAY and lw2.size() == N_HID:
						w2 = lw2
					b2 = float(r.get("b2", 0.0))

func save_state():
	var d = Directory.new()
	if not d.dir_exists(NET_DIR):
		d.make_dir_recursive(NET_DIR)
	var out := {
		"samples": samples,
		"w1": w1,
		"b1": b1,
		"w2": w2,
		"b2": b2,
	}
	var f = File.new()
	if f.open(NET_PATH, File.WRITE) == OK:
		f.store_string(JSON.print(out))
		f.close()

# Build the feature vector from context + move properties + active style.
# All dictionaries are plain; missing keys fall back to neutral values.
func feature_vector(ctx: Dictionary, move: Dictionary, style: Dictionary) -> Array:
	var x := []
	for i in range(N_IN):
		x.append(0.0)
	x[F_BIAS] = 1.0
	# --- context ---
	var dist := int(ctx.get("dist", 300))
	if dist > 300:
		x[F_DIST_FAR] = 1.0
	elif dist > 120:
		x[F_DIST_MID] = 1.0
	else:
		x[F_DIST_CLOSE] = 1.0
	var hp_diff := int(ctx.get("hp_diff", 0))
	if hp_diff > 10:
		x[F_HP_LEAD] = 1.0
	elif hp_diff < -10:
		x[F_HP_BEHIND] = 1.0
	else:
		x[F_HP_EVEN] = 1.0
	var threat := int(ctx.get("threat", 0))
	if threat >= 2:
		x[F_THREAT_HIGH] = 1.0
	else:
		x[F_THREAT_LOW] = 1.0
	var meter_max = max(int(ctx.get("meter_max", 1)), 1)
	var meter := float(ctx.get("meter", 0)) / float(meter_max)
	if meter >= 0.99:
		x[F_METER_FULL] = 1.0
	elif meter <= 0.25:
		x[F_METER_LOW] = 1.0
	if bool(ctx.get("punish", false)):
		x[F_PUNISH] = 1.0
	if bool(ctx.get("counter", false)):
		x[F_COUNTER] = 1.0
	if bool(ctx.get("stagnant", false)):
		x[F_STAGNANT] = 1.0
	# Fractional HP lead in [-1, 1]: positive = we are ahead.
	var max_hp = max(int(ctx.get("max_hp", 1500)), 1)
	x[F_HP_RATIO] = clamp(float(hp_diff) / float(max_hp), -1.0, 1.0)
	# Momentum: recent damage advantage, normalised to [-1, 1].
	x[F_MOMENTUM] = clamp(float(ctx.get("momentum", 0)) / 200.0, -1.0, 1.0)
	# --- opponent prediction (one-hot over likely category) ---
	var pred := String(ctx.get("pred_category", ""))
	if pred == "offense":
		x[F_PRED_ATTACK] = 1.0
	elif pred == "defense":
		x[F_PRED_DEFENSE] = 1.0
	elif pred == "movement":
		x[F_PRED_MOVEMENT] = 1.0
	# --- move properties ---
	x[F_DAMAGE] = clamp(float(move.get("damage", 0)) / 100.0, 0.0, 1.5)
	var startup := int(move.get("startup", -1))
	x[F_STARTUP] = 0.5 if startup < 0 else clamp(float(startup) / 30.0, 0.0, 1.5)
	x[F_REACH] = clamp(float(move.get("reach", 0)) / 200.0, 0.0, 1.5)
	x[F_PROJECTILE] = 1.0 if bool(move.get("projectile", false)) else 0.0
	x[F_GRAB] = 1.0 if bool(move.get("is_grab", false)) else 0.0
	var mtype := int(move.get("type", 0))
	# ActionType: 0 Movement, 1 Attack, 2 Special, 3 Super, 4 Defense, 5 Hurt
	x[F_TYPE_OFFENSE] = 1.0 if (mtype >= 1 and mtype <= 3) else 0.0
	x[F_TYPE_DEFENSE] = 1.0 if mtype == 4 else 0.0
	x[F_TYPE_MOVEMENT] = 1.0 if mtype == 0 else 0.0
	x[F_SUPER] = clamp(float(move.get("super_level", 0)) / 3.0, 0.0, 1.0)
	x[F_MULTIHIT] = 1.0 if bool(move.get("multi_hit", false)) else 0.0
	x[F_KNOCKDOWN] = 1.0 if bool(move.get("knockdown", false)) else 0.0
	x[F_FOLLOWUP] = 1.0 if bool(move.get("followup", false)) else 0.0
	x[F_LAUNCH] = 1.0 if bool(move.get("launch", false)) else 0.0
	x[F_WALLSLAM] = 1.0 if bool(move.get("wall_slam", false)) else 0.0
	x[F_CANCELLABLE] = 1.0 if bool(move.get("cancellable", false)) else 0.0
	x[F_GUARDBREAK] = 1.0 if bool(move.get("is_guard_break", false)) else 0.0
	# --- active style profile (lets the net adapt to the chosen mix) ---
	x[F_ST_AGGR] = clamp(float(style.get("aggr", 1.0)) / 2.0, 0.0, 1.5)
	x[F_ST_DEF] = clamp(float(style.get("def", 1.0)) / 2.0, 0.0, 1.5)
	x[F_ST_DMG] = clamp(float(style.get("dmg", 1.0)) / 2.0, 0.0, 1.5)
	x[F_ST_FLASHY] = clamp(float(style.get("flashy", 0.0)) / 2.0, 0.0, 1.5)
	x[F_ST_COMBO] = clamp(float(style.get("combo", 0.5)) / 2.0, 0.0, 1.5)
	x[F_ST_PRESS] = clamp(float(style.get("press", 1.0)) / 2.0, 0.0, 1.5)
	x[F_ST_RISK] = clamp(float(style.get("risk", 1.0)) / 2.0, 0.0, 1.5)
	return x

func _forward(x: Array) -> Array:
	# Returns [output, hidden activations] for backprop.
	var h := []
	for j in range(N_HID):
		var s := float(b1[j])
		var row = w1[j]
		for i in range(min(x.size(), N_IN)):
			s += float(row[i]) * float(x[i])
		h.append(tanh(s))
	var y := float(b2)
	for j in range(N_HID):
		y += float(w2[j]) * float(h[j])
	return [y, h]

# Predicted value for a (context, move, style) triple, roughly [-1, 1].
func predict(ctx: Dictionary, move: Dictionary, style: Dictionary) -> float:
	var x = feature_vector(ctx, move, style)
	return float(_forward(x)[0])

# One online gradient step toward the observed reward.
func learn(ctx: Dictionary, move: Dictionary, style: Dictionary, reward: float, adaptivity: float):
	var x = feature_vector(ctx, move, style)
	var res = _forward(x)
	var y := float(res[0])
	var h = res[1]
	var lr := lr_base * (0.25 + adaptivity)
	var dy := y - reward
	# Output layer.
	for j in range(N_HID):
		w2[j] = clamp(float(w2[j]) - lr * dy * float(h[j]), -W_CLAMP, W_CLAMP)
	b2 = clamp(b2 - lr * dy, -W_CLAMP, W_CLAMP)
	# Hidden layer (tanh derivative = 1 - h^2).
	for j in range(N_HID):
		var dz := dy * float(w2[j]) * (1.0 - float(h[j]) * float(h[j]))
		if dz == 0.0:
			continue
		b1[j] = clamp(float(b1[j]) - lr * dz, -W_CLAMP, W_CLAMP)
		var row = w1[j]
		for i in range(min(x.size(), N_IN)):
			row[i] = clamp(float(row[i]) - lr * dz * float(x[i]), -W_CLAMP, W_CLAMP)
	samples += 1
	if samples % 16 == 0:
		save_state()

func reset():
	_init_weights()
	samples = 0
	save_state()