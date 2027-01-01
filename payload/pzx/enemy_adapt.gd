extends Reference
# Per-enemy adaptation model — the "Mahoraga" core.
#
# Everything here is scoped to ONE enemy (keyed by the opposing character name)
# and persisted across matches in user://pzx/enemy_adapt.json. Global learning
# (adapt.gd / neural.gd) still generalises across everyone; this store remembers
# the specific opponent:
#
#   opp_actions   how often the enemy picks each exact move, plus how often it
#                 hit / got beaten / whiffed with it
#   opp_ctx       the same action counts split by spacing (close/mid/far)
#   opp_trans     first-order action sequences (what usually follows what)
#   recent_opp    rolling recency so adaptation is quick inside a match
#   my_moves      how each of OUR moves has fared against this enemy
#                 (hits, damage, blocked, parried, missed, interrupted)
#   responses     which of our defensive answers actually worked against each
#                 of the enemy's moves
#
# The prediction is a small Dirichlet-smoothed, context- and sequence-aware
# distribution over the enemy's exact next action. The agent turns that into
# exact counter-play: block height / parry timing, brace type, dodge direction,
# or a faster attack that beats the predicted startup.

const TAG := "PZX"
const EA_PATH := "user://pzx/enemy_adapt.json"
const EA_DIR := "user://pzx"
const VERSION := 1
const MAX_RECENT := 12
const MAX_TRANS := 600
const MAX_ACTIONS_STORED := 500
const SAVE_EVERY := 40

var data := {"version": VERSION, "enemies": {}}
var dirty := false
var _changes := 0

# ---------------------------------------------------------------- persistence

func load_state():
	data = {"version": VERSION, "enemies": {}}
	var f = File.new()
	if f.file_exists(EA_PATH):
		if f.open(EA_PATH, File.READ) == OK:
			var txt = f.get_as_text()
			f.close()
			var parsed = JSON.parse(txt)
			if parsed.error == OK and typeof(parsed.result) == TYPE_DICTIONARY:
				var r = parsed.result
				var en = r.get("enemies", null)
				if typeof(en) == TYPE_DICTIONARY:
					data["enemies"] = en
	if typeof(data.get("enemies", null)) != TYPE_DICTIONARY:
		data["enemies"] = {}

func save_state():
	if not dirty:
		return
	var d = Directory.new()
	if not d.dir_exists(EA_DIR):
		d.make_dir_recursive(EA_DIR)
	var out := {"version": VERSION, "enemies": data.get("enemies", {})}
	var f = File.new()
	if f.open(EA_PATH, File.WRITE) == OK:
		f.store_string(JSON.print(out, " "))
		f.close()
		dirty = false

func reset_all():
	data = {"version": VERSION, "enemies": {}}
	dirty = true
	save_state()

func _touch():
	dirty = true
	_changes += 1
	if _changes % SAVE_EVERY == 0:
		save_state()

# ---------------------------------------------------------------- entries

func _blank_entry() -> Dictionary:
	return {
		"rounds": 0,
		"opp_actions": {},
		"opp_ctx": {},
		"opp_cat": {},
		"opp_trans": {},
		"opp_last": "",
		"recent_opp": [],
		"my_moves": {},
		"responses": {},
		"counter_tries": {},
		"wins": 0,
		"losses": 0,
	}

func _normalize(e: Dictionary) -> Dictionary:
	if typeof(e.get("opp_actions", null)) != TYPE_DICTIONARY:
		e["opp_actions"] = {}
	if typeof(e.get("opp_ctx", null)) != TYPE_DICTIONARY:
		e["opp_ctx"] = {}
	if typeof(e.get("opp_cat", null)) != TYPE_DICTIONARY:
		e["opp_cat"] = {}
	if typeof(e.get("opp_trans", null)) != TYPE_DICTIONARY:
		e["opp_trans"] = {}
	if typeof(e.get("recent_opp", null)) != TYPE_ARRAY:
		e["recent_opp"] = []
	if typeof(e.get("my_moves", null)) != TYPE_DICTIONARY:
		e["my_moves"] = {}
	if typeof(e.get("responses", null)) != TYPE_DICTIONARY:
		e["responses"] = {}
	if typeof(e.get("counter_tries", null)) != TYPE_DICTIONARY:
		e["counter_tries"] = {}
	if e.get("opp_last", null) == null:
		e["opp_last"] = ""
	return e

func _entry(key: String, create: bool):
	if key == "":
		return null
	var enemies = data.get("enemies", null)
	if typeof(enemies) != TYPE_DICTIONARY:
		enemies = {}
		data["enemies"] = enemies
	var e = enemies.get(key, null)
	if typeof(e) == TYPE_DICTIONARY:
		return _normalize(e)
	if not create:
		return null
	var blank = _blank_entry()
	enemies[key] = blank
	return blank

# ---------------------------------------------------------------- helpers

func _bucket(ctx) -> String:
	var dist := 300
	if typeof(ctx) == TYPE_DICTIONARY:
		dist = int(ctx.get("dist", 300))
	if dist <= 110:
		return "close"
	if dist <= 280:
		return "mid"
	return "far"

func _cat_from_props(props, action: String) -> String:
	var lower := String(action).to_lower()
	if "burst" in lower:
		return "defense"
	if typeof(props) == TYPE_DICTIONARY:
		var title_low := String(props.get("title", "")).to_lower()
		if lower == "defensiveburst" or title_low == "burst":
			return "defense"
		if bool(props.get("is_brace", false)) or int(props.get("counter_type", -1)) >= 0:
			return "defense"
		var t = int(props.get("type", -1))
		if t == 4:
			return "defense"
		if t >= 1 and t <= 3:
			return "offense"
		if t == 0:
			return "movement"
	if "block" in lower or "parry" in lower or "shield" in lower or "dodge" in lower \
			or "roll" in lower or "brace" in lower or "getup" in lower or "burst" in lower \
			or "counter" in lower or "spot" in lower:
		return "defense"
	if "dash" in lower or "jump" in lower or "wait" in lower or "fall" in lower \
			or "taunt" in lower or "hustle" in lower or "charge" in lower or "walk" in lower \
			or "step" in lower or "move" in lower or "shift" in lower or "teleport" in lower:
		return "movement"
	return "offense"

func is_offense_action(action: String, props) -> bool:
	if _cat_from_props(props, action) != "offense":
		return false
	# Utility states that happen to use an attack type but are not real strikes.
	var lower := String(action).to_lower()
	if "burst" in lower or "store" in lower:
		return false
	if typeof(props) == TYPE_DICTIONARY:
		var t = int(props.get("type", -1))
		if t == 3:
			# Supers with no hitbox/damage are utility, not attacks.
			if int(props.get("damage", 0)) <= 0 and int(props.get("reach", 0)) <= 0 \
					and not bool(props.get("projectile", false)) \
					and not bool(props.get("is_grab", false)):
				return false
	return true

# ---------------------------------------------------------------- observe

# Record one action the enemy selected. `props` is that action's move data and
# `ctx` is the context dictionary at selection time (dist etc).
func observe_opponent(key: String, action: String, props, ctx):
	action = String(action)
	if action == "" or action == "Continue" or action == "Forfeit" \
			or action == "Undo" or action == "ContinueAuto":
		return
	var e = _entry(key, true)
	if e == null:
		return
	var bucket := _bucket(ctx)
	var actions = e["opp_actions"]
	if not actions.has(action) and actions.size() >= MAX_ACTIONS_STORED:
		return
	var a = actions.get(action, null)
	if typeof(a) != TYPE_DICTIONARY:
		a = {"n": 0, "hit": 0, "blocked": 0, "whiff": 0}
		actions[action] = a
	a["n"] = int(a.get("n", 0)) + 1
	var ctx_map = e["opp_ctx"].get(bucket, null)
	if typeof(ctx_map) != TYPE_DICTIONARY:
		ctx_map = {}
		e["opp_ctx"][bucket] = ctx_map
	ctx_map[action] = int(ctx_map.get(action, 0)) + 1
	var cat := _cat_from_props(props, action)
	e["opp_cat"][cat] = int(e["opp_cat"].get(cat, 0)) + 1
	var last := String(e.get("opp_last", ""))
	if last != "":
		var tk := last + ">" + action
		var trans = e["opp_trans"]
		if trans.has(tk) or trans.size() < MAX_TRANS:
			trans[tk] = int(trans.get(tk, 0)) + 1
	e["opp_last"] = action
	var recent = e["recent_opp"]
	recent.append(action)
	while recent.size() > MAX_RECENT:
		recent.remove(0)
	e["rounds"] = int(e.get("rounds", 0)) + 1
	_touch()

# Record the outcome of our own move against this enemy.
# outcome: "hit", "blocked", "parried", "miss", "taken"
# `bucket` (optional) is the spacing bucket at commit time ("close"/"mid"/"far"
# or ""); per-bucket counts let the adjustment learn WHERE a move works, with
# shrinkage back to the global rate so one lucky context does not own it.
func record_my_move(key: String, action: String, outcome: String, dmg: int = 0, bucket: String = ""):
	action = String(action)
	if action == "":
		return
	var e = _entry(key, true)
	if e == null:
		return
	var moves = e["my_moves"]
	var m = moves.get(action, null)
	if typeof(m) != TYPE_DICTIONARY:
		m = {"n": 0, "hit": 0, "dmg": 0, "blocked": 0, "parried": 0, "miss": 0, "taken": 0}
		moves[action] = m
	m["n"] = int(m.get("n", 0)) + 1
	if outcome == "hit":
		m["hit"] = int(m.get("hit", 0)) + 1
		m["dmg"] = int(m.get("dmg", 0)) + max(dmg, 0)
	elif outcome == "blocked":
		m["blocked"] = int(m.get("blocked", 0)) + 1
	elif outcome == "parried":
		m["parried"] = int(m.get("parried", 0)) + 1
	elif outcome == "miss":
		m["miss"] = int(m.get("miss", 0)) + 1
	elif outcome == "taken":
		m["taken"] = int(m.get("taken", 0)) + 1
	# Per-spacing refinement (optional layer; global counts above stay valid).
	var b := String(bucket)
	if b != "":
		if typeof(m.get("ctx", null)) != TYPE_DICTIONARY:
			m["ctx"] = {}
		var cm = m["ctx"].get(b, null)
		if typeof(cm) != TYPE_DICTIONARY:
			cm = {"n": 0, "hit": 0, "blocked": 0, "parried": 0, "miss": 0, "taken": 0}
			m["ctx"][b] = cm
		cm["n"] = int(cm.get("n", 0)) + 1
		if outcome == "hit":
			cm["hit"] = int(cm.get("hit", 0)) + 1
		elif outcome == "blocked":
			cm["blocked"] = int(cm.get("blocked", 0)) + 1
		elif outcome == "parried":
			cm["parried"] = int(cm.get("parried", 0)) + 1
		elif outcome == "miss":
			cm["miss"] = int(cm.get("miss", 0)) + 1
		elif outcome == "taken":
			cm["taken"] = int(cm.get("taken", 0)) + 1
	_touch()

# Record what happened when the enemy used `enemy_action` against us.
# kind: "hit" (it connected), "blocked" (our defense/punish beat it),
#       "whiff" (it missed on its own / out of range)
# our_action is what we had chosen that same turn; our_is_defense says whether
# it was a defensive state (used for the learned response table).
# `dmg` (optional) is the damage this enemy action did to us, accumulated per
# tactic so "what is this move actually costing me" is answerable.
# `our_class` (optional) is our action's class ("offense"/"defense"/"movement");
# when given, the counter-tries table learns answers from EVERY class — including
# evasive movement — instead of only from defensive states. That closes the
# cold-start hole where a counter (e.g. stepping over a grab) could never be
# learned because nothing ever suggested trying it.
func record_enemy_outcome(key: String, enemy_action: String, our_action: String,
		our_is_defense: bool, kind: String, dmg: int = 0, our_class: String = ""):
	enemy_action = String(enemy_action)
	if enemy_action == "" or enemy_action == "Continue":
		return
	var e = _entry(key, true)
	if e == null:
		return
	var a = e["opp_actions"].get(enemy_action, null)
	if typeof(a) != TYPE_DICTIONARY:
		a = {"n": 0, "hit": 0, "blocked": 0, "whiff": 0, "dmg": 0}
		e["opp_actions"][enemy_action] = a
	if kind == "hit":
		a["hit"] = int(a.get("hit", 0)) + 1
		a["dmg"] = int(a.get("dmg", 0)) + max(dmg, 0)
	elif kind == "blocked":
		a["blocked"] = int(a.get("blocked", 0)) + 1
	elif kind == "whiff":
		a["whiff"] = int(a.get("whiff", 0)) + 1
	# Keep the selection count consistent with resolved outcomes: if an outcome
	# arrives without a matching observation (a missed hook), n must still cover
	# it, or hit rates compute against too small a denominator.
	var outcomes := int(a.get("hit", 0)) + int(a.get("blocked", 0)) + int(a.get("whiff", 0))
	if int(a.get("n", 0)) < outcomes:
		a["n"] = outcomes
	var our_low := String(our_action).to_lower()
	var evasive := "roll" in our_low or "dodge" in our_low or "tech" in our_low
	if our_is_defense and our_action != "" \
			and (kind == "hit" or kind == "blocked" or (kind == "whiff" and evasive)):
		var resp = e["responses"]
		var per = resp.get(enemy_action, null)
		if typeof(per) != TYPE_DICTIONARY:
			per = {}
			resp[enemy_action] = per
		var r = per.get(our_action, null)
		if typeof(r) != TYPE_DICTIONARY:
			r = {"n": 0, "ok": 0, "fail": 0}
			per[our_action] = r
		r["n"] = int(r.get("n", 0)) + 1
		if kind == "hit":
			r["fail"] = int(r.get("fail", 0)) + 1
		else:
			r["ok"] = int(r.get("ok", 0)) + 1
	# Counter-tries: every class of answer, not just defensive states.
	if our_action != "" and our_action != "Continue":
		var cls := String(our_class)
		if cls == "":
			cls = "defense" if our_is_defense else "offense"
		var evasive_move := cls == "movement" or (cls == "" and evasive)
		var record := false
		if kind == "blocked":
			record = true          # whatever we picked stopped it
		elif kind == "hit":
			record = true          # whatever we picked failed to stop it
		elif kind == "whiff":
			# It missed on its own: movement that was elsewhere "evaded" it,
			# a defensive state held safely; a simultaneous whiff carries no
			# signal about answers and is not recorded.
			record = evasive_move or our_is_defense or cls == "defense"
		if record:
			var ct = e["counter_tries"]
			var cper = ct.get(enemy_action, null)
			if typeof(cper) != TYPE_DICTIONARY:
				cper = {}
				ct[enemy_action] = cper
			var c = cper.get(our_action, null)
			if typeof(c) != TYPE_DICTIONARY:
				c = {"n": 0, "ok": 0, "fail": 0, "evaded": 0}
				cper[our_action] = c
			c["n"] = int(c.get("n", 0)) + 1
			if kind == "blocked":
				c["ok"] = int(c.get("ok", 0)) + 1
			elif kind == "hit":
				c["fail"] = int(c.get("fail", 0)) + 1
			elif evasive_move:
				c["evaded"] = int(c.get("evaded", 0)) + 1
			elif our_is_defense or cls == "defense":
				c["ok"] = int(c.get("ok", 0)) + 1
	_touch()

func record_match_result(key: String, won: bool):
	var e = _entry(key, true)
	if e == null:
		return
	if won:
		e["wins"] = int(e.get("wins", 0)) + 1
	else:
		e["losses"] = int(e.get("losses", 0)) + 1
	_touch()

# ---------------------------------------------------------------- predict

# Distribution over the enemy's exact next action conditioned on the current
# context. Combines global prior counts, spacing-conditioned counts, last-action
# transitions and short-term recency. Returns a plain Dictionary:
#   action, category, confidence, probs{action:p}, cat_probs{cat:p}, top_p,
#   total, ready
func predict(key: String, ctx, props_by_name) -> Dictionary:
	var out := {
		"action": "", "category": "", "confidence": 0.0, "probs": {},
		"cat_probs": {}, "top_p": 0.0, "total": 0, "ready": false,
	}
	var e = _entry(key, false)
	if e == null:
		return out
	var total := int(e.get("rounds", 0))
	out["total"] = total
	if total <= 0:
		return out
	var bucket := _bucket(ctx)
	var priors = e["opp_actions"]
	var ctx_map = e["opp_ctx"].get(bucket, null)
	if typeof(ctx_map) != TYPE_DICTIONARY:
		ctx_map = {}
	var trans := {}
	var last := String(e.get("opp_last", ""))
	if last != "":
		var pref := last + ">"
		var all_trans = e["opp_trans"]
		for tk in all_trans:
			var k := String(tk)
			if k.begins_with(pref):
				var nxt := k.substr(pref.length())
				trans[nxt] = int(trans.get(nxt, 0)) + int(all_trans[tk])
	var recent_counts := {}
	var recent = e.get("recent_opp", [])
	if typeof(recent) == TYPE_ARRAY:
		var rsz := int(recent.size())
		for i in range(rsz):
			var ra := String(recent[i])
			var span := rsz - i
			recent_counts[ra] = float(recent_counts.get(ra, 0.0)) + 1.0 / float(span)
	var weights := {}
	if typeof(props_by_name) == TYPE_DICTIONARY:
		for a in props_by_name:
			weights[String(a)] = 0.025
	for a in priors:
		var pe = priors[a]
		var pn := 0.0
		if typeof(pe) == TYPE_DICTIONARY:
			pn = float(pe.get("n", 0))
		var ak := String(a)
		weights[ak] = float(weights.get(ak, 0.0)) + 0.55 * pn
	for a in ctx_map:
		var ak2 := String(a)
		weights[ak2] = float(weights.get(ak2, 0.0)) + 2.4 * float(ctx_map[a])
	for a in trans:
		var ak3 := String(a)
		weights[ak3] = float(weights.get(ak3, 0.0)) + 1.3 * float(trans[a])
	for a in recent_counts:
		var ak4 := String(a)
		weights[ak4] = float(weights.get(ak4, 0.0)) + 0.9 * float(recent_counts[a])
	var sum := 0.0
	for a in weights:
		if float(weights[a]) > 0.0:
			sum += float(weights[a])
	if sum <= 0.0:
		return out
	var probs := {}
	var cat_probs := {"offense": 0.0, "defense": 0.0, "movement": 0.0, "neutral": 0.0}
	var best := ""
	var best_p := 0.0
	var best_cat := ""
	for a in weights:
		var w := float(weights[a])
		if w <= 0.0:
			continue
		var p := w / sum
		probs[a] = p
		var pr = null
		if typeof(props_by_name) == TYPE_DICTIONARY:
			pr = props_by_name.get(a, null)
		var cat := _cat_from_props(pr, a)
		cat_probs[cat] = float(cat_probs.get(cat, 0.0)) + p
		if p > best_p:
			best_p = p
			best = a
			best_cat = cat
	out["action"] = best
	out["category"] = best_cat
	out["probs"] = probs
	out["cat_probs"] = cat_probs
	out["top_p"] = best_p
	var sample_trust := min(float(total), 24.0) / 24.0
	out["confidence"] = clamp(sample_trust * (best_p * 1.8 - 0.18), 0.0, 1.0)
	out["ready"] = best != "" and total >= 2
	return out

# Incoming-attack picture derived from predict(): total offensive mass, action
# mix (sorted), height/grab/guard-break/projectile/parriable probabilities, the
# most likely startup (for parry timing) and the best attack to expect.
func predict_incoming(key: String, ctx, props_by_name) -> Dictionary:
	var pred = predict(key, ctx, props_by_name)
	var out := {
		"mass": 0.0, "offense_p": 0.0, "defense_p": 0.0, "movement_p": 0.0,
		"low": 0.0, "high": 0.0, "grab": 0.0, "guard_break": 0.0,
		"projectile": 0.0, "parriable": 0.0, "fast_mass": 0.0,
		"top_action": "", "top_p": 0.0, "items": [], "pred": pred,
		"timing": 0, "height": 1, "conf": 0.0,
	}
	var cat_probs = pred.get("cat_probs", {})
	if typeof(cat_probs) == TYPE_DICTIONARY:
		out["offense_p"] = float(cat_probs.get("offense", 0.0))
		out["defense_p"] = float(cat_probs.get("defense", 0.0))
		out["movement_p"] = float(cat_probs.get("movement", 0.0))
	var probs = pred.get("probs", {})
	if typeof(probs) != TYPE_DICTIONARY or probs.empty():
		return out
	var items := []
	var mass := 0.0
	var low := 0.0
	var high := 0.0
	var grab := 0.0
	var gb := 0.0
	var proj := 0.0
	var parri := 0.0
	var fast_mass := 0.0
	var timing_w := {}
	for a in probs:
		var p := float(probs[a])
		if p <= 0.0:
			continue
		var pr = null
		if typeof(props_by_name) == TYPE_DICTIONARY:
			pr = props_by_name.get(a, null)
		if not is_offense_action(a, pr):
			continue
		if typeof(pr) != TYPE_DICTIONARY:
			pr = {}
		mass += p
		var is_grab := bool(pr.get("is_grab", false))
		if is_grab:
			grab += p
		if bool(pr.get("is_guard_break", false)):
			gb += p
		if bool(pr.get("projectile", false)):
			proj += p
		if bool(pr.get("parriable", false)) and not is_grab:
			parri += p
		var hh := int(pr.get("hit_height", 1))
		if hh == 2:
			low += p
		else:
			high += p
		var st := int(pr.get("startup", -1))
		var tm := 1
		if st > 0:
			tm = int(clamp(st, 1, 20))
			if tm <= 6:
				fast_mass += p
		timing_w[tm] = float(timing_w.get(tm, 0.0)) + p
		items.append({
			"action": String(a), "p": p, "props": pr,
			"startup": st, "height": hh, "grab": is_grab,
			"guard_break": bool(pr.get("is_guard_break", false)),
			"projectile": bool(pr.get("projectile", false)),
			"parriable": bool(pr.get("parriable", false)),
			"damage": int(pr.get("damage", 0)),
			"reach": int(pr.get("reach", 0)),
			"title": String(pr.get("title", "")),
		})
	# Insertion sort items by p descending.
	var sorted := []
	for it in items:
		var placed := false
		for i in range(sorted.size()):
			if float(it["p"]) > float(sorted[i]["p"]):
				sorted.insert(i, it)
				placed = true
				break
		if not placed:
			sorted.append(it)
	# Most likely parry timing among incoming attacks.
	var best_t := 0
	var best_tw := -1.0
	for t in timing_w:
		if float(timing_w[t]) > best_tw:
			best_tw = float(timing_w[t])
			best_t = int(t)
	var high_mid := high / max(mass, 0.0001)
	out["mass"] = mass
	out["low"] = low
	out["high"] = high
	out["grab"] = grab
	out["guard_break"] = gb
	out["projectile"] = proj
	out["parriable"] = parri
	out["fast_mass"] = fast_mass
	out["items"] = sorted
	out["timing"] = best_t
	out["height"] = 1 if high_mid < 0.5 else 0
	out["conf"] = float(pred.get("confidence", 0.0))
	if not sorted.empty():
		out["top_action"] = String(sorted[0]["action"])
		out["top_p"] = float(sorted[0]["p"])
	return out

# ---------------------------------------------------------------- scoring

# How well has `action` worked for us against this enemy? Negative = failing
# (blocked/parried/whiffed/taken), positive = reliable hits. Scaled by weight
# (the style's enemy_adapt multiplier).
#
# `bucket` (optional spacing bucket at decision time) refines the estimate with
# this spacing's own counts, shrunk toward the global rate (k=4 pseudo-counts),
# so a move that only works up close is not boosted at full range — and one
# lucky context cannot own the move. Evidence trust grows as n/(n+2.5) instead
# of saturating at n=2, which keeps early single outcomes from swinging the
# score (no overfitting to a fluke) while still moving within a handful of
# observations (smooth in-match adaptation, no oscillation: counts accumulate,
# they never reset).
func my_move_adjustment(key: String, action: String, weight: float, bucket: String = "") -> float:
	if weight <= 0.0:
		return 0.0
	var e = _entry(key, false)
	if e == null:
		return 0.0
	var m = e["my_moves"].get(String(action), null)
	if typeof(m) != TYPE_DICTIONARY:
		return 0.0
	var n := float(m.get("n", 0))
	if n <= 0.0:
		return 0.0
	var hit := float(m.get("hit", 0))
	var blocked := float(m.get("blocked", 0))
	var parried := float(m.get("parried", 0))
	var miss := float(m.get("miss", 0))
	var taken := float(m.get("taken", 0))
	# Blend in the spacing-specific counts with per-field shrinkage toward the
	# global rates (k pseudo-counts): one lucky context cannot own the move.
	var b := String(bucket)
	if b != "" and typeof(m.get("ctx", null)) == TYPE_DICTIONARY:
		var cm = m["ctx"].get(b, null)
		if typeof(cm) == TYPE_DICTIONARY:
			var cn := float(cm.get("n", 0))
			if cn > 0.0:
				var k := 4.0
				var g_hit_rate := hit / n
				var g_blocked := blocked / n
				var g_parried := parried / n
				var g_miss := miss / n
				var g_taken := taken / n
				hit = float(cm.get("hit", 0)) + k * g_hit_rate
				blocked = float(cm.get("blocked", 0)) + k * g_blocked
				parried = float(cm.get("parried", 0)) + k * g_parried
				miss = float(cm.get("miss", 0)) + k * g_miss
				taken = float(cm.get("taken", 0)) + k * g_taken
				n = cn + k
	var fail := blocked + parried + miss + taken
	var seen := clamp(n / (n + 2.5), 0.0, 1.0)
	var hit_rate := hit / max(n, 1.0)
	var fail_rate := fail / max(n, 1.0)
	var adj := 0.0
	adj += (hit_rate - 0.45) * 0.9 * seen
	adj -= fail_rate * 0.8 * seen
	if parried >= 1.0 and fail > 0.0 and parried / max(fail, 1.0) >= 0.34 and n >= 3.0:
		adj -= 1.2 * clamp(parried / 2.0, 0.5, 1.0)
	if blocked >= 1.0 and n >= 3.0 and blocked / n >= 0.5:
		adj -= 0.65 * clamp(blocked / 3.0, 0.5, 1.0)
	if miss >= 2.0 and hit <= 0.0:
		adj -= 0.7
	if taken >= 1.0 and hit <= 0.0:
		adj -= 0.5
	if hit >= 2.0 and hit_rate >= 0.55:
		adj += 0.45
	# The weighted product is capped at the heuristic scale (v0.7.1): a learned
	# adjustment may dominate individual heuristics, but it must never become
	# an unassailable dominant strategy that no penalty or alternative can
	# contest — that is how single-move collapse happens.
	return clamp(clamp(adj, -2.5, 1.2) * weight, -1.8, 1.8)

# Reliability of using `our_action` as an answer to `enemy_action` on this
# enemy. Smoothed success rate minus fail rate, in about [-1, 1].
func response_adjustment(key: String, enemy_action: String, our_action: String) -> float:
	var e = _entry(key, false)
	if e == null:
		return 0.0
	var per = e["responses"].get(String(enemy_action), null)
	if typeof(per) != TYPE_DICTIONARY:
		return 0.0
	var r = per.get(String(our_action), null)
	if typeof(r) != TYPE_DICTIONARY:
		return 0.0
	var n := float(r.get("n", 0))
	if n <= 0.0:
		return 0.0
	var ok := float(r.get("ok", 0))
	var fail := float(r.get("fail", 0))
	var rate := (ok + 0.5) / (n + 1.0)
	return clamp((rate - 0.5) * 1.6, -0.8, 0.8)

# How well has `our_action` worked as an answer to `enemy_action` on this enemy?
# Reads the counter-tries table (every class of answer, including evasive
# movement), smoothed and evidence-weighted, in about [-1, 1] * weight.
func counter_adjustment(key: String, enemy_action: String, our_action: String, weight: float) -> float:
	if weight <= 0.0:
		return 0.0
	var e = _entry(key, false)
	if e == null:
		return 0.0
	var ct = e.get("counter_tries", null)
	if typeof(ct) != TYPE_DICTIONARY:
		return 0.0
	var per = ct.get(String(enemy_action), null)
	if typeof(per) != TYPE_DICTIONARY:
		return 0.0
	var c = per.get(String(our_action), null)
	if typeof(c) != TYPE_DICTIONARY:
		return 0.0
	var n := float(c.get("n", 0))
	if n <= 0.0:
		return 0.0
	var good := float(c.get("ok", 0)) + 0.9 * float(c.get("evaded", 0))
	var rate := good / (n + 1.0)
	var trust := clamp(n / (n + 2.5), 0.0, 1.0)
	# Capped at the heuristic scale (v0.7.1), same reasoning as
	# my_move_adjustment: strong learned signal, never unassailable.
	return clamp(clamp((rate - 0.45) * 1.7, -1.0, 1.0) * trust * weight, -1.5, 1.5)

# Has a counter-try been recorded for (enemy_action, our_action)? False when
# this pairing is completely untested — the exploration trigger for trying
# new answers to a tactic that is hurting us.
func has_counter_data(key: String, enemy_action: String, our_action: String) -> bool:
	var e = _entry(key, false)
	if e == null:
		return false
	var ct = e.get("counter_tries", null)
	if typeof(ct) != TYPE_DICTIONARY:
		return false
	var per = ct.get(String(enemy_action), null)
	if typeof(per) != TYPE_DICTIONARY:
		return false
	return per.has(String(our_action))

# How much is `action` actually costing us? Hit rate against us plus accumulated
# damage, as a 0..1.5 pressure value. Tactics above ~0.5 should raise vigilance
# (and trigger counter-exploration when answers are untested).
func tactic_pressure(key: String, action: String) -> float:
	var e = _entry(key, false)
	if e == null:
		return 0.0
	var a = e["opp_actions"].get(String(action), null)
	if typeof(a) != TYPE_DICTIONARY:
		return 0.0
	var n := int(a.get("n", 0))
	if n <= 0:
		return 0.0
	var rate := float(a.get("hit", 0)) / float(n)
	var trust := clamp(float(n) / 4.0, 0.0, 1.0)
	var dmg_weight := clamp(float(a.get("dmg", 0)) / 260.0, 0.0, 0.5)
	return clamp(rate * trust + dmg_weight * trust, 0.0, 1.5)

# How often the enemy wins with a given action (hit rate vs us), in [0,1].
func enemy_action_hit_rate(key: String, action: String) -> float:
	var e = _entry(key, false)
	if e == null:
		return 0.0
	var a = e["opp_actions"].get(String(action), null)
	if typeof(a) != TYPE_DICTIONARY:
		return 0.0
	var n := int(a.get("n", 0))
	if n <= 0:
		return 0.0
	return float(a.get("hit", 0)) / float(n)

func summary(key: String) -> Dictionary:
	var e = _entry(key, false)
	if e == null:
		return {"seen": 0}
	var top := []
	for a in e["opp_actions"]:
		var pe = e["opp_actions"][a]
		if typeof(pe) == TYPE_DICTIONARY:
			top.append({"action": String(a), "n": int(pe.get("n", 0)), "hit": int(pe.get("hit", 0))})
	# keep at most top 8 by n
	top.sort_custom(self, "_sort_obs_desc")
	if top.size() > 8:
		top = top.slice(0, 8)
	return {
		"seen": int(e.get("rounds", 0)),
		"wins": int(e.get("wins", 0)),
		"losses": int(e.get("losses", 0)),
		"top_actions": top,
	}

func _sort_obs_desc(a: Dictionary, b: Dictionary) -> bool:
	return int(a.get("n", 0)) > int(b.get("n", 0))

func enemy_keys() -> Array:
	var out := []
	var en = data.get("enemies", {})
	if typeof(en) == TYPE_DICTIONARY:
		for k in en:
			out.append(String(k))
	return out
