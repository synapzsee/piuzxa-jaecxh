extends Reference
# Guarded dynamic calls + error budget.
#
# Godot 3 has no exceptions, so safety here means: never call into a
# null/missing target, count notable failures, and disable the agent for the
# session once the budget is exhausted. The game itself keeps running no
# matter what.

const TAG := "PZX"
var errors := 0
var max_errors := 25
var disabled := false

func allow() -> bool:
	return not disabled

func note_error(what: String) -> bool:
	errors += 1
	if errors <= 5 or errors == max_errors:
		print(TAG, ": error #", errors, ": ", what)
	if errors >= max_errors and not disabled:
		disabled = true
		print(TAG, ": error budget exhausted — agent disabled for this session")
	return false

func obj_has(obj, method: String) -> bool:
	return obj != null and typeof(obj) == TYPE_OBJECT and obj.has_method(method)

func call_or_null(obj, method: String, args = null):
	if args == null:
		args = []
	if not obj_has(obj, method):
		return null
	return obj.callv(method, args)

func field_or(obj, name: String, dflt):
	if obj == null or typeof(obj) != TYPE_OBJECT:
		return dflt
	var v = obj.get(name)
	if v == null:
		return dflt
	return v
