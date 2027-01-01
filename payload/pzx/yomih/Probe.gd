# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Captures the gameplay-relevant state of a game as a flat Array, so a predicted tick
# can be compared field by field with the real one. Used by the Verifier and by the
# lab's pool-vs-fresh check. Values are stringified so fixed-point strings, ints and
# bools compare exactly.

const FIGHTER_FIELDS = [
	"x", "y", "vel_x", "vel_y", "hp", "state", "state_tick", "facing",
	"combo_count", "hitlag_ticks", "blockstun_ticks", "super_meter", "supers_available",
	"burst_meter", "bursts_available", "feints", "air_movements_left",
	"state_interruptable", "state_hit_cancellable", "busy_interrupt", "penalty",
]

# Returns [labels, values] for a game. Labels are only built when want_labels is true
# (for diagnostics); the hot path only needs values.
static func capture(game, want_labels = false) -> Array:
	var labels = []
	var values = []
	values.append(str(game.current_tick))
	if want_labels:
		labels.append("tick")
	for id in [1, 2]:
		_fighter(game.get_player(id), "P%d." % id, values, labels, want_labels)
	var objects = []
	for obj in game.objects:
		if is_instance_valid(obj) and not obj.disabled:
			objects.append(obj)
	objects.sort_custom(ObjectSorter, "by_name")
	values.append(str(objects.size()))
	if want_labels:
		labels.append("objects")
	for obj in objects:
		var pos = obj.get_pos()
		var prefix = "obj[%s]." % str(obj.obj_name)
		for pair in [["name", obj.obj_name], ["x", pos.x], ["y", pos.y], ["state", obj.current_state().state_name], ["state_tick", obj.current_state().current_tick]]:
			values.append(str(pair[1]))
			if want_labels:
				labels.append(prefix + pair[0])
	return [labels, values]

static func _fighter(f, prefix, values, labels, want_labels):
	var pos = f.get_pos()
	var vel = f.get_vel()
	var state = f.current_state()
	var row = [pos.x, pos.y, vel.x, vel.y, f.hp, state.state_name, state.current_tick, f.get_facing_int(),
		f.combo_count, f.hitlag_ticks, f.blockstun_ticks, f.super_meter, f.supers_available,
		f.burst_meter, f.bursts_available, f.feints, f.air_movements_left,
		f.state_interruptable, f.state_hit_cancellable, f.busy_interrupt, f.penalty]
	for i in range(row.size()):
		values.append(str(row[i]))
		if want_labels:
			labels.append(prefix + FIGHTER_FIELDS[i])

# Human-readable list of differences between two captures ([labels, values] each).
static func diff(expected: Array, actual: Array, max_items = 8) -> String:
	var e_labels = expected[0]
	var e = expected[1]
	var a = actual[1]
	var out = []
	var n = int(min(e.size(), a.size()))
	for i in range(n):
		if e[i] != a[i]:
			var label = e_labels[i] if i < e_labels.size() else str(i)
			out.append("%s: predicted %s, actual %s" % [label, e[i], a[i]])
			if out.size() >= max_items:
				break
	if e.size() != a.size():
		out.append("field count: predicted %d, actual %d" % [e.size(), a.size()])
	return PoolStringArray(out).join("; ")

class ObjectSorter:
	static func by_name(a, b):
		return str(a.obj_name) < str(b.obj_name)
