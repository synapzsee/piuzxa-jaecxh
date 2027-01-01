extends Reference
# GPACA world model + belief (section 9, non-neural build).
#
# The world model predicts what the opponent does next and keeps a belief about
# them; everything that looks ahead (reasoner, planner, pre-emption) depends on
# it. Built without neural networks, per the doc's [S] path: a Dirichlet-smoothed
# count over the opponent's observed actions and action categories, plus a
# Page-Hinkley-style surprise watch that notices when the opponent changes
# pattern (so the agent can re-learn rather than trust stale counts).
#
# Contract: update(opponent_action, category) -> new belief; predict() -> a
# distribution over the opponent's next category; surprise() -> how unexpected
# the latest observation was; confidence() -> how much to trust the prediction.

const TAG := "PZX"

# Smoothed counts over the opponent's behaviour.
var cat_counts := {}        # category -> count
var action_counts := {}     # exact action name -> count
var total := 0

# Prediction confidence and recent surprise.
var _surprise := 0.0
var _surprise_ema := 0.0    # running mean of surprise (Page-Hinkley baseline)
var _ph_m := 0.0            # Page-Hinkley cumulative sum
var _ph_min := 0.0
var _change_count := 0      # how many times we've flagged a pattern change
var alpha := 1.0            # Dirichlet smoothing prior

# Last observation, for surprise computation.
var _last_cat := ""
var _last_action := ""

func reset():
	cat_counts = {}
	action_counts = {}
	total = 0
	_surprise = 0.0
	_surprise_ema = 0.0
	_ph_m = 0.0
	_ph_min = 0.0
	_change_count = 0
	_last_cat = ""
	_last_action = ""

# Fold one observed opponent action into the belief and measure surprise.
# Returns the surprise value for this observation.
func update(category: String, action: String) -> float:
	category = String(category)
	action = String(action)
	# Surprise = how unexpected this category was under the current belief.
	var p := category_probability(category)
	_surprise = -log(max(p, 1e-6))
	# Page-Hinkley change detection on surprise.
	_surprise_ema = 0.9 * _surprise_ema + 0.1 * _surprise
	_ph_m += _surprise - _surprise_ema
	if _ph_m < _ph_min:
		_ph_min = _ph_m
	var changed := false
	if total > 8 and (_ph_m - _ph_min) > 6.0:
		# Pattern changed: shrink old counts and re-learn, per section 9.
		_shrink(0.5)
		_ph_m = 0.0
		_ph_min = 0.0
		_change_count += 1
		changed = true
	# Update counts.
	if category != "":
		cat_counts[category] = int(cat_counts.get(category, 0)) + 1
	if action != "":
		action_counts[action] = int(action_counts.get(action, 0)) + 1
	total += 1
	_last_cat = category
	_last_action = action
	return _surprise if not changed else _surprise + 2.0

func _shrink(factor: float):
	for k in cat_counts:
		cat_counts[k] = int(float(cat_counts[k]) * factor)
	for k in action_counts:
		action_counts[k] = int(float(action_counts[k]) * factor)
	total = 0
	for k in cat_counts:
		total += cat_counts[k]

# Probability the opponent next uses a given category, under the smoothed belief.
func category_probability(category: String) -> float:
	if total <= 0:
		return 1.0 / 3.0  # uniform over offense/defense/movement before any data
	var n := float(cat_counts.get(category, 0))
	var denom := float(total) + alpha * 3.0  # three categories
	return (n + alpha) / denom

# Predicted distribution over categories (for pre-emption and the NN feature).
func predict() -> Dictionary:
	var out := {"offense": 0.0, "defense": 0.0, "movement": 0.0}
	for c in out:
		out[c] = category_probability(c)
	return out

# The single most likely category, or "" when there isn't enough data or no
# clear dominant habit (mirrors the doc's "uncertainty travels with the estimate").
func dominant_category() -> String:
	if total < 4:
		return ""
	var best := ""
	var best_n := 0
	for c in cat_counts:
		var n := int(cat_counts[c])
		if n > best_n:
			best_n = n
			best = String(c)
	if best == "" or float(best_n) < float(total) * 0.4:
		return ""
	return best

# The opponent's most-used exact action (a habit the agent can bait or punish).
func dominant_action() -> String:
	if total < 4:
		return ""
	var best := ""
	var best_n := 0
	for a in action_counts:
		var n := int(action_counts[a])
		if n > best_n:
			best_n = n
			best = String(a)
	if best == "" or float(best_n) < float(total) * 0.35:
		return ""
	return best

func surprise() -> float:
	return _surprise

func change_count() -> int:
	return _change_count

# How much to trust the belief, 0..1 (grows with samples, drops after a change).
func confidence() -> float:
	if total <= 0:
		return 0.0
	var base := clamp(float(total) / 40.0, 0.0, 1.0)
	# Recent pattern changes erode trust.
	return clamp(base - 0.15 * float(_change_count), 0.0, 1.0)

func sample_count() -> int:
	return total