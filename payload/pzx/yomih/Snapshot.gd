# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Pristine snapshot of an object's script variables, taken right after a ghost game is
# built. Restoring it makes a reused ghost fighter indistinguishable from a freshly
# built one, including character-specific variables a modder never registered in
# state_variables (which the game's copy_to would silently leave stale).
#
# Stored as parallel arrays for a tight restore loop: O(V) per restore.
# Containers of plain data are deep-copied on restore so simulations can't mutate
# the snapshot. Containers holding nodes (hitbox lists, action_cancels, ...) are
# structural: built once and never changed by gameplay, so they're skipped.

const SCRIPT_VARIABLE = PROPERTY_USAGE_SCRIPT_VARIABLE
const ALWAYS_SKIP = ["objs_map", "opponent", "state_variables", "hooks"]

var names = PoolStringArray()
var values = []
var deep = PoolByteArray() # 1 = restore with duplicate(true)

func _init(obj):
	# Variables in state_variables are overwritten from the source by copy_to anyway.
	var copied = obj.get("state_variables")
	var skip = {}
	for name in ALWAYS_SKIP:
		skip[name] = true
	if copied is Array:
		for name in copied:
			skip[name] = true
	for prop in obj.get_property_list():
		if not (prop.usage & SCRIPT_VARIABLE):
			continue
		var name = prop.name
		if skip.has(name):
			continue
		var value = obj.get(name)
		var is_container = value is Array or value is Dictionary
		if is_container and _holds_objects(value):
			continue
		names.append(name)
		values.append(value.duplicate(true) if is_container else value)
		deep.append(1 if is_container else 0)

func restore(obj):
	for i in range(names.size()):
		if deep[i]:
			obj.set(names[i], values[i].duplicate(true))
		else:
			obj.set(names[i], values[i])

func size():
	return names.size()

static func _holds_objects(container) -> bool:
	var items = container.values() if container is Dictionary else container
	for item in items:
		if item is Object:
			return true
		if (item is Array or item is Dictionary) and _holds_objects(item):
			return true
	return false
