extends Reference
# GPACA working memory + attention (section 7, non-neural build).
#
# A small, bounded scratchpad where everything relevant to the current decision
# meets: fresh percepts, the active goals, retrieved memories, and the candidate
# proposals. Bounded on purpose — cost grows with what is held, irrelevant items
# mislead, and a limit forces a choice about what matters. Items compete by
# salience; goals and safety constraints are pinned and never evicted.
#
# This is the [S] "blackboard of typed facts with activation values" build: a
# list of items scored by salience, evicting the least salient unpinned item
# when over capacity.

const TAG := "PZX"

const CAPACITY := 14

# Each item: {"key": String, "kind": String, "value", "salience": float,
#             "pinned": bool, "time": int}
var items := []
var _now := 0

func reset():
	items = []
	_now = OS.get_ticks_msec()

func _tick():
	_now = OS.get_ticks_msec()

# Insert an item. kind is one of: "percept", "goal", "constraint", "memory",
# "proposal", "drive". pinned items (goals/constraints) are never evicted.
func put(key: String, kind: String, value, salience: float, pinned: bool = false):
	_tick()
	# Replace an existing item with the same key.
	for i in range(items.size()):
		if String(items[i].key) == key:
			items[i].value = value
			items[i].salience = salience
			items[i].time = _now
			items[i].pinned = pinned
			_enforce()
			return
	items.append({
		"key": key, "kind": kind, "value": value,
		"salience": salience, "pinned": pinned, "time": _now,
	})
	_enforce()

func _enforce():
	while items.size() > CAPACITY:
		# Evict the least-salient unpinned item.
		var worst := -1
		var worst_s := 1e18
		for i in range(items.size()):
			if bool(items[i].pinned):
				continue
			# Recency decay: older items lose salience.
			var age := float(_now - int(items[i].time)) / 1000.0
			var s := float(items[i].salience) - 0.05 * age
			if s < worst_s:
				worst_s = s
				worst = i
		if worst < 0:
			# Everything is pinned (shouldn't happen); drop the oldest anyway.
			worst = 0
		items.remove(worst)

# Read an item's value by key, or null.
func get_value(key: String):
	for it in items:
		if String(it.key) == key:
			return it.value
	return null

# All items of a given kind.
func of_kind(kind: String) -> Array:
	var out := []
	for it in items:
		if String(it.kind) == kind:
			out.append(it)
	return out

func size() -> int:
	return items.size()

func clear_kind(kind: String):
	var kept := []
	for it in items:
		if String(it.kind) != kind:
			kept.append(it)
	items = kept