extends Reference
# PZX neural component — a small fully-connected MLP trained online.
#
# This is the toggleable "neural network" the menu exposes. It is deliberately
# tiny so it costs nothing per frame: 20 inputs -> 8 tanh hidden units -> 1
# linear output, trained with one gradient-descent step per observed outcome.
#
# Why it can work "without training data":
#   The network is NOT pretrained on a dataset (we have none, and an untrained
#   net is a random function). Instead it learns online from the game's own
#   feedback: every turn we feed it a feature vector (match context + the move's
#   real properties) and, once the outcome is known, a reward. It nudges its
#   weights to predict that reward. Because the inputs are the move's actual
#   gameplay properties (damage, startup, reach, projectile, grab, type...) and
#   not its name, the learned function generalises to characters and moves the
#   agent has never seen — including mod/custom characters.
#
# It complements the per-action linear model in adapt.gd: adapt.gd memorises
# "move X is good in context C", neural.gd learns the general shape "moves with
# these properties are good in this kind of situation".
#
# Weights persist as plain numbers in user://pzx/neural.json.

const TAG := "PZX"
const NET_PATH := "user://pzx/neural.json"
const NET_DIR := "user://pzx"

const N_IN := 20
const N_HID := 8

# Feature layout (must match feature_vector() and the agent's move features).
const F_BIAS := 0
const F_DIST_FAR := 1
const F_DIST_MID := 2
const F_DIST_CLOSE := 3
const F_HP_LEAD := 4
const F_HP_BEHIND := 5
const F_HP_EVEN := 6
const F_THREAT_HIGH := 7
const F_THREAT_MID := 8
const F_METER_FULL := 9
const F_PUNISH := 10
const F_COUNTER := 11
const F_DAMAGE := 12
const F_STARTUP := 13
const F_REACH := 14
const F_PROJECTILE := 15
const F_GRAB := 16
const F_TYPE_OFFENSE := 17
const F_TYPE_DEFENSE := 18
const F_SUPER := 19

var w1 := []   # N_HID x N_IN
var b1 := []   # N_HID
var w2 := []   # N_HID
var b2 := 0.0
var samples := 0
var lr_base := 0.05

func _init():
	_init_weights()

func _init_weights():
	# Deterministic small init (no RNG dependency, reproducible fresh starts).
	w1 = []
	b1 = []
	for j in range(N_HID):
		var row := []
		for i in range(N_IN):
			# Small varied values so units break symmetry from the start.
			row.append(0.05 * sin(float(j * N_IN + i) * 1.7))
		w1.append(row)
		b1.append(0.0)
	w2 = []
	for j in range(N_HID):
		w2.append(0.05 * cos(float(j) * 2.3))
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

# Build the feature vector from a context dict + a move-properties dict.
# Both are plain Dictionaries; missing keys fall back to neutral values.
func feature_vector(ctx: Dictionary, move: Dictionary) -> Array:
	var x := []
	for i in range(N_IN):
		x.append(0.0)
	x[F_BIAS] = 1.0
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
	elif threat == 1:
		x[F_THREAT_MID] = 1.0
	var meter_max = max(int(ctx.get("meter_max", 1)), 1)
	if float(ctx.get("meter", 0)) / float(meter_max) >= 0.99:
		x[F_METER_FULL] = 1.0
	if bool(ctx.get("punish", false)):
		x[F_PUNISH] = 1.0
	if bool(ctx.get("counter", false)):
		x[F_COUNTER] = 1.0
	# Move properties (normalised to roughly [0,1]).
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
	x[F_SUPER] = clamp(float(move.get("super_level", 0)) / 3.0, 0.0, 1.0)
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

# Predicted value for a (context, move) pair, in roughly [-1, 1].
func predict(ctx: Dictionary, move: Dictionary) -> float:
	var x = feature_vector(ctx, move)
	return float(_forward(x)[0])

# One online gradient step toward the observed reward.
func learn(ctx: Dictionary, move: Dictionary, reward: float, adaptivity: float):
	var x = feature_vector(ctx, move)
	var res = _forward(x)
	var y := float(res[0])
	var h = res[1]
	var lr := lr_base * (0.25 + adaptivity)
	var dy := y - reward
	# Output layer.
	for j in range(N_HID):
		w2[j] = float(w2[j]) - lr * dy * float(h[j])
	b2 = b2 - lr * dy
	# Hidden layer (tanh derivative = 1 - h^2).
	for j in range(N_HID):
		var dz := dy * float(w2[j]) * (1.0 - float(h[j]) * float(h[j]))
		if dz == 0.0:
			continue
		b1[j] = float(b1[j]) - lr * dz
		var row = w1[j]
		for i in range(min(x.size(), N_IN)):
			row[i] = float(row[i]) - lr * dz * float(x[i])
	samples += 1
	if samples % 16 == 0:
		save_state()

func reset():
	_init_weights()
	samples = 0
	save_state()