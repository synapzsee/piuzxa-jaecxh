# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Phase 7: what one fighter tends to do, by situation, learned from the moves it has
# already played this match.
#
# Every turn both fighters lock in a move (a fighter stuck in hitstun picks DI or
# burst). Each lock-in is filed under the situation it was made in (bucket()) and a
# coarse kind of move (category()). Observations are only recorded after the turn has
# started playing (Controller flushes them on the next live tick), so a brain never
# learns anything about the move it is currently answering. That is the same as a
# human remembering what their opponent did.
#
# predict() blends the counts with a prior (the equilibrium's own category mix, so an
# unknown opponent is treated as optimal) and says how far to trust the result
# (confidence 0..1). MatrixBrain then shifts its mix toward the best answer to the
# prediction, as far as it can while a perfect counter to the shifted mix would cost
# at most RISK_HP x confidence per turn (MatrixBrain._exploit_solution).

const PRIOR_WEIGHT = 3.0      # pseudo-observations of the prior per bucket
const DECAY = 0.95            # per observation in a bucket: recent moves count more (memory ~20)
const CONFIDENCE_HALF = 6.0   # effective observations for confidence 0.5 (max ~0.77 at DECAY 0.95)
const CLOSE = 150.0           # px: neutral close vs far

var counts = {}               # bucket -> {category: decayed count}
var actions = {}              # bucket -> {action name: decayed count}
var totals = {}               # bucket -> decayed total
var observed = 0              # lock-ins recorded, for logs
# Context-aware habits (with the population model): counts also per "bucket|their previous
# category", the population model's first context level, layered on top of the bucket's.
# Held-out players (docs/REVIEW-2026-11-22-difficulty.md): log-loss 1.1449 -> 1.1401 at
# weight 20 (95% interval of the gain 0.0037..0.0059); adding distance too gained 0.0008.
const CONTEXT_WEIGHT = 20.0
var ctx_counts = {}           # "bucket|prev" -> {category: decayed count}
var ctx_totals = {}

# The situation fighter `f` decides in (live game state at its turn start).
static func bucket(game, f) -> String:
	var o = f.opponent
	if f.busy_interrupt:
		return "comboed" if f.is_in_hurt_state(false) else "busy"
	if o.busy_interrupt and o.is_in_hurt_state():
		return "comboing"
	if f.is_in_hurt_state():
		return "wakeup"
	var a = f.get_pos()
	var b = o.get_pos()
	var dist = Vector2(float(a.x) - float(b.x), float(a.y) - float(b.y)).length()
	return "close" if dist < CLOSE else "far"

# Coarse kind of a move: hold, di_*, burst, super, grab, attack, block, dodge, jump,
# move, other. DI is relative to the opponent (away/toward, up/down), since habits
# like "always DI away" are relative.
static func category(game, f, action, extra) -> String:
	if action == "Continue":
		if f.busy_interrupt and f.is_in_hurt_state(false):
			return _di_category(f, extra)
		return "hold"
	if "Burst" in action:
		return "burst"
	var state = f.state_machine.get_state(action)
	var t = state.get("type") if state else null
	if t == CharacterState.ActionType.Super:
		return "super"
	if "Grab" in action or "Throw" in action:
		return "grab"
	if t == CharacterState.ActionType.Attack or t == CharacterState.ActionType.Special:
		return "attack"
	if t == CharacterState.ActionType.Defense:
		for word in ["Roll", "Dodge", "Sway", "Evade"]:
			if word in action:
				return "dodge"
		return "block"
	if t == CharacterState.ActionType.Movement:
		return "jump" if "Jump" in action else "move"
	return "other"

static func _di_category(f, extra) -> String:
	var di = extra.get("DI") if extra is Dictionary else null
	if not di is Dictionary:
		return "di_none"
	var v = Vector2(float(di.get("x", 0)), float(di.get("y", 0)))
	if v.length() < 30.0:
		return "di_none"
	var toward = sign(float(f.opponent.get_pos().x) - float(f.get_pos().x))
	if toward == 0:
		toward = f.get_facing_int()
	var x = v.x * toward # > 0: toward the opponent
	var parts = []
	if abs(x) > 0.38 * v.length():
		parts.append("toward" if x > 0 else "away")
	if abs(v.y) > 0.38 * v.length():
		parts.append("up" if v.y < 0 else "down")
	return "di_" + PoolStringArray(parts).join("_")

# prev: the fighter's own category last turn ("start", "-" or a category; "" = unknown).
func observe(bucket_name, category_name, action = "", prev = ""):
	if prev != "":
		var key = bucket_name + "|" + prev
		var cc = ctx_counts.get(key, {})
		for k in cc:
			cc[k] *= DECAY
		cc[category_name] = cc.get(category_name, 0.0) + 1.0
		ctx_counts[key] = cc
		ctx_totals[key] = ctx_totals.get(key, 0.0) * DECAY + 1.0
	var c = counts.get(bucket_name, {})
	for key in c:
		c[key] *= DECAY
	c[category_name] = c.get(category_name, 0.0) + 1.0
	counts[bucket_name] = c
	var a = actions.get(bucket_name, {})
	for key in a:
		a[key] *= DECAY
	if action != "":
		a[action] = a.get(action, 0.0) + 1.0
	actions[bucket_name] = a
	totals[bucket_name] = totals.get(bucket_name, 0.0) * DECAY + 1.0
	observed += 1

# Predicted category mix in a bucket, blended with `prior` ({category: probability}),
# and how far to trust it (confidence 0..1, from the effective number of observations).
# prior_weight: pseudo-observations of the prior (30 for the population model, whose
# prior is worth far more than the equilibrium's: scripts/population_fit.py).
func predict(bucket_name, prior: Dictionary, prior_weight = PRIOR_WEIGHT) -> Dictionary:
	var n = totals.get(bucket_name, 0.0)
	var c = counts.get(bucket_name, {})
	var dist = {}
	for key in prior:
		dist[key] = prior_weight * prior[key]
	for key in c:
		dist[key] = dist.get(key, 0.0) + c[key]
	var total = n + prior_weight
	for key in dist:
		dist[key] /= total
	return {"dist": dist, "confidence": n / (n + CONFIDENCE_HALF), "n": n}

# predict() on a population prior, then this fighter's counts after the same previous
# category layered on top (CONTEXT_WEIGHT). Confidence stays the bucket's.
func predict_layered(bucket_name, prev: String, prior: Dictionary, prior_weight) -> Dictionary:
	var pred = predict(bucket_name, prior, prior_weight)
	var key = bucket_name + "|" + prev
	var n = ctx_totals.get(key, 0.0)
	if n <= 0.0:
		return pred
	var c = ctx_counts.get(key, {})
	var dist = {}
	for k in pred.dist:
		dist[k] = CONTEXT_WEIGHT * pred.dist[k]
	for k in c:
		dist[k] = dist.get(k, 0.0) + c[k]
	for k in dist:
		dist[k] /= n + CONTEXT_WEIGHT
	pred.dist = dist
	return pred

# The single move this fighter plays most in a bucket, if it's a habit: at least
# `min_obs` effective observations and `min_share` of them. "" otherwise.
func habit_action(bucket_name, min_obs, min_share) -> String:
	var n = totals.get(bucket_name, 0.0)
	if n < min_obs:
		return ""
	var best = ""
	var best_n = 0.0
	var a = actions.get(bucket_name, {})
	for key in a:
		if a[key] > best_n:
			best = key
			best_n = a[key]
	return best if best_n / n >= min_share else ""

func describe(bucket_name) -> String:
	var c = counts.get(bucket_name, {})
	var ranked = []
	for key in c:
		ranked.append([c[key], key])
	ranked.sort_custom(self, "_desc")
	var parts = []
	for r in ranked:
		if parts.size() >= 3:
			break
		parts.append("%s %.0f%%" % [r[1], 100.0 * r[0] / max(totals.get(bucket_name, 1.0), 0.001)])
	return "%s: %.1f obs (%s)" % [bucket_name, totals.get(bucket_name, 0.0), PoolStringArray(parts).join(", ")]

func _desc(a, b):
	return a[0] > b[0]
