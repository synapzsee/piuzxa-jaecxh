# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Builds the candidate inputs ({action, data, extra}) for one fighter's turn from its
# legal moves and its MoveCatalog. Used for the AI's own options and, symmetrically,
# for predicting the opponent (their catalog is a private copy, so nothing leaks).
#
# Candidate: {action, data, extra, combo, reverse, feint, key}
#   combo  widget values behind `data` (MoveCatalog.neighbors refines from it)
#   key    stable identity for dedupe/caching/logging

const MoveCatalog = preload("res://pzx/yomih/MoveCatalog.gd")
const Simulator = preload("res://pzx/yomih/Simulator.gd")
const LegalMoves = preload("res://pzx/yomih/LegalMoves.gd")

const SKIP_ACTIONS = ["Forfeit", "Undo"]
const DI_DIRECTIONS = 8
const PARRY_TIMING_WIDGET = "Melee Parry Timing"
const PARRY_PROBE_TICKS = 40

# Coarse candidates for a turn: every legal move's coarse data variants, plus the
# reversed and free-cancel version of each move's base variant. When the fighter is
# stuck (busy: only hold/burst/DI), each option is paired with DI directions instead,
# since DI is then the real decision.
static func coarse(fighter, catalog, legal: Array) -> Array:
	var out = []
	var stuck = fighter.busy_interrupt and fighter.is_in_hurt_state()
	for action in legal:
		if action in SKIP_ACTIONS or is_forfeit(fighter, action):
			continue
		# DI directions only for holding: bursting or cancelling doesn't need 9 copies.
		var dis = di_set() if stuck and action == "Continue" else [null]
		var variants = catalog.coarse(action, false)
		var made = []
		for v in variants:
			for di in dis:
				made.append(make(catalog, action, v, false, false, di))
		if not stuck and catalog.can_reverse(action):
			made.append(make(catalog, action, catalog.coarse(action, true)[0], true, false, null))
		if not stuck and catalog.can_feint(action):
			made.append(make(catalog, action, variants[0], false, true, null))
		for c in made:
			if usable(fighter, c):
				out.append(c)
	return out

# A mod's own styled forfeit: Hope (SSJ Goku)'s "No Escape (FORFEIT)" makes Hope
# invulnerable and freezes the opponent for 500 ticks, which simulations rate highly,
# then sets Hope's HP to 0 at frame 170, past their horizon. The AI picked it 33 times
# in v0.3.1 reports and lost every one of those matches.
static func is_forfeit(fighter, action) -> bool:
	var state = fighter.state_machine.get_state(action)
	var title = str(state.get("title")) if state != null else ""
	return "forfeit" in (title + " " + action).to_lower()

# Whether the game accepts this exact input once picked. The legal list only asks each
# move with no data; some Workshop moves answer by the data and extras chosen (a cost
# that depends on the strength picked, say), and the game turns those into a forfeit:
# 126 lock-ins held instead in the v0.2.0-v0.3.0 reports, every one with a modded
# character (Spellblade in 53).
static func usable(fighter, cand) -> bool:
	var state = fighter.state_machine.get_state(cand.action)
	return state == null or LegalMoves.usable_when_picked(fighter, state, cand.data, cand.extra)

# Refinements of one candidate's data (same action/reverse/feint/DI).
static func refine(catalog, cand) -> Array:
	var out = []
	for v in catalog.neighbors(cand.action, cand.combo, cand.reverse):
		out.append(make(catalog, cand.action, v, cand.reverse, cand.feint, cand.extra.DI))
	return out

static func make(catalog, action, variant, reverse, feint, di) -> Dictionary:
	var extra = catalog.extra_for(action, reverse, feint, di)
	var key = "%s|%s|r%d|f%d|%s" % [action, var2str(variant.data).replace("\n", ""), int(reverse), int(feint), var2str(extra.DI).replace("\n", "")]
	return {
		"action": action, "data": variant.data, "extra": extra,
		"combo": variant.combo, "reverse": reverse, "feint": feint, "key": key,
	}

static func di_set() -> Array:
	var out = [{"x": 0, "y": 0}]
	for i in range(DI_DIRECTIONS):
		var angle = TAU * i / DI_DIRECTIONS
		out.append({"x": int(round(cos(angle) * 100)), "y": int(round(sin(angle) * 100))})
	return out

static func input_of(cand) -> Dictionary:
	return {"action": cand.action, "data": _dup(cand.data), "extra": _dup(cand.extra)}

# Moves whose data includes a melee parry timing (ParryHigh and friends).
static func parry_actions(catalog, legal: Array) -> Array:
	var out = []
	for action in legal:
		var entry = catalog._entries.get(action)
		if entry == null:
			continue
		for w in entry.widgets:
			if w.name == PARRY_TIMING_WIDGET:
				out.append(action)
				break
	return out

# Parry timing probe, in two halves so it can run as a resumable job: simulate
# `parry_action` against one opponent input, then read the timing the game says would
# perfectly parry it ({count, low}), or null if it can't be perfect-parried here (no
# melee hit, or no initiative). Uses the game's own ghost detection
# (ghost_blocked_melee_attack / ghost_wrong_block).
static func parry_probe_spec(my_id, catalog, parry_action, opp_input) -> Dictionary:
	var inputs = {}
	var base = catalog.coarse(parry_action, false)[0]
	inputs[my_id] = {"action": parry_action, "data": _dup(base.data), "extra": catalog.extra_for(parry_action)}
	inputs[3 - my_id] = _dup(opp_input)
	return {"inputs": inputs, "max_ticks": PARRY_PROBE_TICKS, "stop": Simulator.Stop.WHEN_BOTH_READY}

static func read_parry_timing(g, my_id):
	var me = g.get_player(my_id)
	if me.ghost_blocked_melee_attack < 0:
		return null
	return {"count": me.ghost_blocked_melee_attack, "low": me.ghost_wrong_block == "Low"}

static func _dup(v):
	return v.duplicate(true) if v is Array or v is Dictionary else v
