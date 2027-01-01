# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Live determinism check. Once both players have locked in, predict the coming turn
# tick by tick on a ghost; then, as the real game plays the turn, compare every tick
# field by field. The first mismatch per turn is reported with the differing fields.
#
# Cost when enabled: one extra simulation per turn plus a Probe per live tick.
# deep (lab runs with -DebugLog) also compares every plain variable of the fighters,
# their states, hitboxes and objects each tick, and logs the first one that differed:
# it found the projectile owner bug (2026-11-26) the Probe only showed as damage.

const Probe = preload("res://pzx/yomih/Probe.gd")
const Log = preload("res://pzx/yomih/Log.gd")

const MAX_TICKS = 120

var simulator = null
var expected = {}     # live tick -> capture (labels + values)
var turn_start = -1
var turns_checked = 0
var turns_diverged = 0
var ticks_checked = 0
var deep = false
var expected_full = {} # live tick -> {name: value} (deep)
var _start_keys = {}  # deep: names that already differed at the turn's start (logged, then ignored)
var start_diff = []
var first_hidden = "" # deep: the first tick a variable differed

func _init(simulator_):
	simulator = simulator_

# Call when both fighters have queued their moves, before the live game ticks.
func predict(live):
	expected.clear()
	turn_start = live.current_tick
	var g = simulator.ghost(0)
	simulator.restore(g)
	start_diff = []
	var inputs = {}
	for id in [1, 2]:
		var f = live.get_player(id)
		inputs[id] = {"action": f.queued_action, "data": _dup(f.queued_data), "extra": _dup(f.queued_extra)}
	expected_full.clear()
	first_hidden = ""
	_start_keys = {}
	if deep:
		var a = _flat_game(live)
		var b = _flat_game(g)
		for k in a:
			if b.get(k) != a[k]:
				_start_keys[k] = true
				start_diff.append("%s live %s ghost %s" % [k, a[k].left(50), str(b.get(k)).left(50)])
	var was = simulator.quiet_begin()
	g.p1.on_action_selected(inputs[1].action, inputs[1].data, inputs[1].extra)
	g.p2.on_action_selected(inputs[2].action, inputs[2].data, inputs[2].extra)
	for i in range(MAX_TICKS):
		g.tick()
		expected[g.current_tick] = Probe.capture(g, true)
		if deep:
			expected_full[g.current_tick] = _flat_game(g)
		if g.p1.hp <= 0 or g.p2.hp <= 0:
			break
		if g.p1.state_interruptable or g.p2.state_interruptable:
			break
	simulator.quiet_end(was)
	turns_checked += 1

# Call after every live tick (GameHooks.post_tick).
func check(live):
	if expected.empty() or not expected.has(live.current_tick):
		return
	var predicted = expected[live.current_tick]
	var actual = Probe.capture(live, false)
	ticks_checked += 1
	if deep and first_hidden.empty() and expected_full.has(live.current_tick):
		var want = expected_full[live.current_tick]
		var got = _flat_game(live)
		var d = []
		for k in got:
			if not _start_keys.has(k) and want.get(k) != got[k]:
				d.append("%s live %s ghost %s" % [k, got[k].left(50), str(want.get(k)).left(50)])
		if not d.empty():
			first_hidden = "%d ticks in: %s" % [live.current_tick - turn_start, PoolStringArray(d.slice(0, 11)).join("; ")]
	if predicted[1] == actual[1]:
		if live.p1.state_interruptable or live.p2.state_interruptable:
			expected.clear()
		return
	turns_diverged += 1
	Log.warn("Simulation diverged %d ticks into the turn starting at tick %d (P1 %s, P2 %s): %s" % [
		live.current_tick - turn_start, turn_start,
		live.p1.current_state().state_name, live.p2.current_state().state_name,
		Probe.diff(predicted, actual)])
	if not start_diff.empty():
		Log.warn("  at the turn's start the ghost differed: " + PoolStringArray(start_diff).join("; "))
	if not first_hidden.empty():
		Log.warn("  first hidden difference: " + first_hidden)
	expected.clear()

func clear():
	expected.clear()

func summary() -> String:
	return "%d turns verified, %d diverged, %d ticks compared" % [turns_checked, turns_diverged, ticks_checked]

const SKIP = {"name": 1, "objs_map": 1, "opponent": 1, "hooks": 1, "is_ghost": 1}
const NOISE = ["previous_input", "actions", "ghost_got_hit", "any_available_actions", "touch_of_death",
	"was_projectiles_active_for_aura", "was_being_comboed_for_aura", "_aura_rising_edge_initialized",
	"was_combo_active_for_aura", "ghost_was_in_air", "ghost_reverse", "played_whiff_sound", "spawn_data", "HOLD_RESTARTS"]
static func _re():
	var r = RegEx.new()
	r.compile("\\[[A-Za-z0-9_]+:[0-9]+\\]")
	return r
var _node_ref = _re()

# Every plain script variable of both fighters, objects, their states and hitboxes, as strings.
func _flat_game(g) -> Dictionary:
	var out = {}
	for id in [1, 2]:
		var f = g.get_player(id)
		_flat(f, "P%d." % id, out)
		_flat(f.current_state(), "P%d.state." % id, out)
		for h in f.hitboxes:
			_flat(h, "P%d.%s." % [id, h.name], out)
	for obj in g.objects:
		if is_instance_valid(obj) and not obj.disabled:
			var p = "obj[%s]." % str(obj.obj_name)
			_flat(obj, p, out)
			out[p + "fighter_owner"] = str(obj.fighter_owner.id) if is_instance_valid(obj.fighter_owner) else "none"
			if obj.current_state():
				_flat(obj.current_state(), p + "state.", out)
			for i in range(obj.hitboxes.size()):
				_flat(obj.hitboxes[i], p + "HB%d." % i, out)
	return out

func _flat(obj, prefix, out):
	for prop in obj.get_property_list():
		if not (prop.usage & PROPERTY_USAGE_SCRIPT_VARIABLE) or SKIP.has(prop.name) or prop.name.begins_with("style_aura") or prop.name in NOISE:
			continue
		var v = obj.get(prop.name)
		if v is Object:
			continue
		var sv = str(v)
		if not _node_ref.search(sv):
			out[prefix + prop.name] = sv

static func _dup(v):
	return v.duplicate(true) if v is Array or v is Dictionary else v
