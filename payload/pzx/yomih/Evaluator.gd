# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Position evaluation: how good is a simulated end position for fighter `my_id`?
#
# The score is in HP-equivalent points, zero-sum (my value minus the opponent's), so
# the same number serves both players' views. Every term reads the game's own state and
# formulas (combo staling, DI scaling, meter, burst, ...) rather than re-deriving them.
# Weights live in DEFAULT_WEIGHTS; user://yomih_ai/weights.json overrides them (for
# tuning, Phase 9) and personalities will tweak them (Phase 8).
#
# See docs/game-knowledge.md for the mechanics behind each term.

# A KO: worth more than any position short of one (a full health bar plus every other
# term stays under ~2,000), but not so much that the solver can't tell a few HP apart in
# a matrix with KO cells. At 1,000,000 its mix lost a median 70-100 HP to a perfect
# counter in such matrices (scripts/solver_check.py), right when the match is decided,
# and any sliver of a KO chance outweighed everything else.
const WIN = 3000.0
const WIN_PRE1 = 1000000.0 # before 2026-09-30 (lab baseline "matrix_pre1")
var win = WIN
const MAX_SUPER_METER = 125.0    # per bar (BaseChar.MAX_SUPER_METER)
const MAX_BURST_METER = 1500.0   # BaseChar.MAX_BURST_METER
const WEIGHTS_PATH = "user://yomih_ai/weights.json"

const DEFAULT_WEIGHTS = {
	"hp": 1.0,                 # per HP point
	"meter_bar": 90.0,         # per super bar for the first two bars...
	"meter_extra_bar": 45.0,   # ...and per bar beyond that
	# Burst halved (2026-10-01; was 220 / 70). A playtest: stuck in a move it had
	# committed to, the AI took a ~200 HP combo rather than WhiffInstantCancel out, because
	# the cancel's 75% of a burst meter cost ~200 points here. In lab positions a held
	# burst was worth ~0.15-0.26x its old weight in HP (docs/REVIEW-2026-10-01.md); 0.3x
	# measured -170 HP/match at Max in AI vs AI (not significant), so half, not a quarter.
	"burst_ready": 110.0,      # holding a burst
	"burst_progress": 35.0,    # a full burst meter's worth of progress toward one
	"free_cancel": 35.0,       # per free cancel held
	"air_option": 12.0,        # per air option, while airborne
	"air_stranded": 25.0,      # airborne with no air options left
	# Frame advantage is only worth what it can be converted into (about one hit), so it's
	# capped low. At 6/frame x 30 frames (180) the AI kept an opponent grabbed forever
	# (Cowboy's lasso) rather than cashing the grab in for damage.
	"frame_adv": 3.0,          # per frame of advantage at point-blank range
	"frame_adv_cap": 20.0,     # frames beyond this don't count extra
	# What the side that recovers first can make of its free action, beyond frame_adv:
	# learned per fighter (ai/PunishModel.gd). 0 = off (the pre-2026-09-30 evaluation).
	"free_turn": 1.0,
	# Combo terms fit to what combos actually went on to deal in lab games (lab/ComboLog.gd,
	# scripts/combo_fit.py; 697 samples, 2026-09-28): ~95 HP in hitstun, burst made no
	# measurable difference, ~27 once knocked down. Before that fit: combo 250, burst
	# factor 0.45 and no down factor, which overrated combo positions by ~45 HP on average.
	"combo": 95.0,             # value of an ongoing combo at full damage potential
	"combo_burst_factor": 0.9, # victim holds burst: combo is worth this fraction
	"combo_down_factor": 0.3,  # victim knocked down or getting up (not in hitstun)
	"knockdown": 40.0,         # opponent knocked down (on top of their frame disadvantage)
	"corner": 90.0,            # fully cornered with the opponent close
	"corner_range": 160.0,     # distance from the wall where cornering starts to matter
	"initiative": 30.0,
	# Sadness (penalty 0..75, only when the match has it on). See BaseChar add_penalty,
	# get_penalty_damage_modifier, meter_gain_modified. Priced from the first point so the
	# gradual build-up from backing off is visible within a single simulated turn.
	"sadness_linear": 1.5,     # per penalty point (reduced meter gain)
	"sadness_damage": 5.0,     # per point above 20 (take up to +50% damage at 75)
	"sadness_danger": 0.3,     # per point^2 above 50 (approaching the 75 lockout)
	"sadness_relief": 1.0,     # per point below 0 (bonus meter gain)
	"sadness_lockout": 300.0,  # lockout active: meter gone, no defence, +50% damage
	"projectile": 15.0,        # per active projectile owned
	# Spacing: being within your own reach (learned by RangeModel) and outside theirs.
	"threat": 60.0,
	"threat_softness": 40.0,   # px over which "in range" fades from 1 to 0
	"near": 120.0,             # distance at which proximity-scaled terms are at full weight
	"far": 500.0,              # ...fading to far_factor at this distance
	"far_factor": 0.3,
	# Personality terms (Phase 8, ai/Difficulty.gd); 0 = off, as in Balanced.
	"closeness": 0.0,          # per unit of proximity (0.3 far .. 1 close): + likes close, - likes range
	"caution": 0.0,            # own HP counts (1 + caution) times: + careful, - reckless
}

var w = {}
var range_model = null # RangeModel; without one the threat term is skipped
var punish_model = null # PunishModel; without one the free_turn term is skipped
# The last evaluate()'s free_turn term: [attacker id, gap, near, value], or null. The
# brain keeps it per cell so its punish lookahead can teach the PunishModel.
var last_free_turn = null
var last_terms = {} # the last evaluate()'s terms ({} for a KO)
# 2026-11-14: a fighter still in its move at the simulation cap is ready when that move
# ends (Simulator stuck), not at the cap. Off: lab baseline "matrix_shortstuck".
var full_recovery = true

func _init(overrides = null):
	w = DEFAULT_WEIGHTS.duplicate()
	if overrides == null:
		overrides = load_overrides()
	set_weights(overrides)

# Overrides some weights (unknown keys are ignored).
func set_weights(overrides):
	if not overrides is Dictionary:
		return
	for key in overrides:
		if w.has(key):
			w[key] = float(overrides[key])

static func load_overrides() -> Dictionary:
	var file = File.new()
	if not file.file_exists(WEIGHTS_PATH):
		return {}
	file.open(WEIGHTS_PATH, File.READ)
	var parsed = JSON.parse(file.get_as_text())
	file.close()
	return parsed.result if parsed.error == OK and parsed.result is Dictionary else {}

# Score of ghost `g`'s current position for `my_id`. `result` is Simulator.play()'s
# result (for ready ticks), max_ticks the simulation cap.
func evaluate(g, my_id, result, max_ticks) -> float:
	var me = g.get_player(my_id)
	var opp = me.opponent
	last_free_turn = null
	last_terms = {}
	var terminal = _terminal(me, opp)
	if terminal != null:
		return terminal
	var total = 0.0
	var parts = terms(g, my_id, result, max_ticks)
	last_terms = parts
	for key in parts:
		total += parts[key]
	return total

# Per-term contributions (HP points), for explaining and tuning. Sums to evaluate().
func terms(g, my_id, result, max_ticks) -> Dictionary:
	var me = g.get_player(my_id)
	var opp = me.opponent
	var t = {}
	var dist = _distance(me, opp)
	var prox = _proximity(dist)

	t["hp"] = w.hp * ((1.0 + w.caution) * me.hp - opp.hp)
	t["meter"] = _meter_value(me) - _meter_value(opp)
	t["burst"] = _burst_value(me) - _burst_value(opp)
	t["free_cancels"] = w.free_cancel * (me.feints - opp.feints)
	t["air"] = _air_value(me) - _air_value(opp)

	var my_ready = ready_tick(result, my_id, max_ticks)
	var their_ready = ready_tick(result, 3 - my_id, max_ticks)
	var adv = clamp(their_ready - my_ready, -w.frame_adv_cap, w.frame_adv_cap)
	t["frame_adv"] = w.frame_adv * adv * prox
	last_free_turn = null
	var gap = their_ready - my_ready
	if punish_model != null and w.free_turn != 0.0 and abs(gap) >= punish_model.MIN_GAP:
		var attacker = me if gap > 0 else opp
		var near = _in_range(attacker.id, dist) >= 0.5 if range_model != null else dist <= w.near
		var v = w.free_turn * punish_model.value(attacker.id, int(abs(gap)), near)
		t["free_turn"] = v if gap > 0 else -v
		last_free_turn = [attacker.id, int(abs(gap)), near, t.free_turn]

	t["combo"] = _combo_value(me, opp, prox) - _combo_value(opp, me, prox)
	t["knockdown"] = w.knockdown * (_flag(opp.get("on_the_ground")) - _flag(me.get("on_the_ground")))
	t["corner"] = w.corner * prox * (_cornered(g, opp, me) - _cornered(g, me, opp))
	t["initiative"] = w.initiative * (_flag(me.initiative) - _flag(opp.initiative))
	t["sadness"] = _sadness_value(me) - _sadness_value(opp)
	t["projectiles"] = w.projectile * (_projectiles(g, me.id) - _projectiles(g, opp.id))
	if range_model != null:
		t["threat"] = w.threat * (_in_range(me.id, dist) - _in_range(opp.id, dist))
	if w.closeness != 0.0:
		t["closeness"] = w.closeness * prox
	return t

# When fighter `id` can act again after a simulation: the tick it became ready, or, if
# still in its own move when the simulation stopped at max_ticks, the cap plus that move's
# frames still to run. Counting it as ready at the cap priced a move that locks the
# fighter up for 150 frames like one that ends at 61; in player reports, stuck 80+ frames
# while the human could act cost the AI 292 HP on average (40-80: 143, under 40: ~0).
func ready_tick(result, id: int, max_ticks: int) -> int:
	var r = result.ready[id - 1]
	if r >= 0:
		return r
	return max_ticks + (result.stuck[id - 1] if full_recovery and result.has("stuck") else 0)

# 0..1: how much fighter `id` threatens at this distance (1 well inside its reach).
func _in_range(id, dist) -> float:
	return clamp((range_model.get_range(id) - dist) / w.threat_softness + 0.5, 0.0, 1.0)

static func _flag(v) -> float:
	return 1.0 if v else 0.0

func _terminal(me, opp):
	if me.hp <= 0 and opp.hp <= 0:
		return 0.0
	if opp.hp <= 0:
		return win + me.hp
	if me.hp <= 0:
		return -win - opp.hp
	return null

func _meter_value(f) -> float:
	var bars = (f.supers_available * MAX_SUPER_METER + f.super_meter) / MAX_SUPER_METER
	return w.meter_bar * min(bars, 2.0) + w.meter_extra_bar * max(bars - 2.0, 0.0)

func _burst_value(f) -> float:
	if f.bursts_available > 0:
		return w.burst_ready
	return w.burst_progress * clamp(f.burst_meter / MAX_BURST_METER, 0.0, 1.0)

func _air_value(f) -> float:
	if f.is_grounded():
		return 0.0
	if f.air_movements_left <= 0:
		return -w.air_stranded
	return w.air_option * f.air_movements_left

# Value of `attacker` having an ongoing combo on `victim`: what a continued combo could
# still deal, discounted by the game's own damage staling (MAX_STALES, proration), the
# victim's growing DI strength, their burst, and distance.
func _combo_value(attacker, victim, prox) -> float:
	if attacker.combo_count <= 0 or not victim.is_in_hurt_state():
		return 0.0
	var count = attacker.combo_count + (attacker.combo_proration if attacker.combo_count > 1 else 0) - 1
	var stale = float(victim.get_combo_stale(max(count, 0)))
	var di_scaling = max(float(victim.get_di_scaling(false)), 1.0)
	var value = w.combo * stale / sqrt(di_scaling) * prox
	if victim.bursts_available > 0:
		value *= w.combo_burst_factor
	if not victim.is_in_hurt_state(false):
		value *= w.combo_down_factor # Knockdown/Getup count as hurt, but little follows
	return value

# 0..1: how cornered `f` is, i.e. close to a wall with `other` on the open side.
func _cornered(g, f, other) -> float:
	var x = float(f.get_pos().x)
	var margin = g.stage_width - abs(x)
	if margin >= w.corner_range:
		return 0.0
	var toward_center = -sign(x)
	if sign(float(other.get_pos().x) - x) != toward_center:
		return 0.0
	return 1.0 - max(margin, 0.0) / w.corner_range

func _sadness_value(f) -> float:
	if not f.get("sadness_enabled"):
		return 0.0
	var p = float(f.penalty)
	var value = -w.sadness_linear * max(p, 0.0)
	value -= w.sadness_damage * max(p - 20.0, 0.0)
	value -= w.sadness_danger * pow(max(p - 50.0, 0.0), 2)
	value += w.sadness_relief * max(-p, 0.0)
	if f.penalty_ticks > 0:
		value -= w.sadness_lockout
	return value

func _projectiles(g, owner_id) -> int:
	var n = 0
	for obj in g.objects:
		if is_instance_valid(obj) and not obj.disabled and obj.get("id") == owner_id:
			n += 1
	return n

func _distance(a, b) -> float:
	var pa = a.get_pos()
	var pb = b.get_pos()
	return Vector2(float(pa.x) - float(pb.x), float(pa.y) - float(pb.y)).length()

# 1 at point-blank (<= near), fading linearly to far_factor at `far` and beyond.
func _proximity(dist) -> float:
	if dist <= w.near:
		return 1.0
	if dist >= w.far:
		return w.far_factor
	return lerp(1.0, w.far_factor, (dist - w.near) / (w.far - w.near))
