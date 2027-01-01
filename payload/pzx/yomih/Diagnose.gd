# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Lab-only crash hunting: finds script variables that still point at deleted (or
# about-to-be-deleted) objects. In release builds Godot doesn't check whether an
# object is still alive before calling a method on it, so such a reference crashes
# the engine the next time game code uses it. Each finding is logged once.

const Log = preload("res://pzx/yomih/Log.gd")
const SCRIPT_VARIABLE = PROPERTY_USAGE_SCRIPT_VARIABLE

var sandbox = null
var _reported = {}
var findings = 0
var orphans = 0

# Nodes found in a ghost's containers that the game's lists no longer tracked.
func note_orphans(n):
	orphans += n
	if orphans == n or orphans % 50 < n:
		Log.warn("Ghost cleanup found %d untracked nodes so far" % orphans)

func _init(sandbox_):
	sandbox = sandbox_

# Scans a game (ghost or live) including fighters, all their states and objects.
# ghost_refs_forbidden: flag references into the sandbox (for the live game).
func scan_game(g, label, ghost_refs_forbidden):
	if not is_instance_valid(g):
		return
	scan(g, label, ghost_refs_forbidden)
	for id in [1, 2]:
		var f = g.get_player(id)
		if not is_instance_valid(f):
			continue
		var fl = "%s.p%d" % [label, id]
		scan(f, fl, ghost_refs_forbidden)
		for state in f.state_machine.states_map.values():
			if is_instance_valid(state):
				scan(state, "%s.%s" % [fl, state.name], ghost_refs_forbidden)
	for obj in g.objects:
		if is_instance_valid(obj):
			var ol = "%s.obj(%s)" % [label, obj.get("obj_name")]
			scan(obj, ol, ghost_refs_forbidden)
			var sm = obj.get("state_machine")
			if sm and sm.get("states_map") is Dictionary:
				for state in sm.states_map.values():
					if is_instance_valid(state):
						scan(state, "%s.%s" % [ol, state.name], ghost_refs_forbidden)

func scan(root, label, ghost_refs_forbidden):
	for prop in root.get_property_list():
		if not (prop.usage & SCRIPT_VARIABLE):
			continue
		_check(root.get(prop.name), "%s.%s" % [label, prop.name], ghost_refs_forbidden, 0)

func _check(value, path, ghost_refs_forbidden, depth):
	if value is Array:
		if depth < 2:
			for i in range(min(value.size(), 64)):
				_check(value[i], "%s[%d]" % [path, i], ghost_refs_forbidden, depth + 1)
		return
	if value is Dictionary:
		if depth < 2:
			for key in value.keys():
				_check(value[key], "%s[%s]" % [path, str(key)], ghost_refs_forbidden, depth + 1)
		return
	if typeof(value) != TYPE_OBJECT or value == null:
		return
	var problem = ""
	if not is_instance_valid(value):
		problem = "FREED"
	elif value is Node:
		if value.is_queued_for_deletion():
			problem = "QUEUED FOR DELETION"
		elif ghost_refs_forbidden and sandbox and sandbox.is_a_parent_of(value):
			problem = "GHOST NODE"
		elif not value.is_inside_tree() and not ghost_refs_forbidden:
			# Detached nodes in a ghost: either disposed or never added.
			problem = "DETACHED (%s)" % value.get_class()
	if problem == "":
		return
	var key = path + problem
	if _reported.has(key):
		return
	_reported[key] = true
	findings += 1
	Log.warn("Dangling reference: %s -> %s" % [path, problem])
