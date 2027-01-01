# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Node

# Fast, reusable simulation of the live match. See docs/sim-design.md.
#
#   restore(ghost)            put a ghost into the live position   O(S + H + O)
#   play(ghost, inputs, ...)  apply both players' moves and tick   O(T)
#
# Ghosts are built once per match (the expensive part: instancing both characters)
# and reused for every simulation. A reused ghost is reset to a pristine snapshot
# before the game's own copy_to runs, so it behaves exactly like a freshly built one.

const Snapshot = preload("res://pzx/yomih/Snapshot.gd")
const Log = preload("res://pzx/yomih/Log.gd")

const GAME_SCENE = "res://Game.tscn"
const POOL_SIZE = 2
const TRACK_EVERY = 2     # ticks between recorded positions when a play tracks them
const AI_GHOST_META = "yomih_ai_ghost"

# SETTLED (lab measurement only, MatrixBrain super_probe): like WHEN_BOTH_READY, then
# keeps ticking with both fighters holding until no projectile or other object is left.
enum Stop { AT_TURN, WHEN_BOTH_READY, SETTLED }

var live = null
var sandbox = null # isolated Viewport the ghosts live in (see Controller._make_sandbox)
var ghosts = {}           # index -> ghost game, built on first use
var old_owner_side = 0    # lab A/B: this side's ghosts (pool index side + 2k) keep the pre-2026-11-26 projectile owner
var use_pristine = true
# Re-copy only the move states a simulation touched (see _narrow_state_maps).
var use_dirty_states = true

var _snapshots = {} # ghost instance id -> {game, p1, p2} Snapshots
# Dirty-state tracking: ghost id -> {1: {state name: true}, 2: {...}}. A state is dirty
# once a simulation has exited it; the ghost's current state is always treated as dirty.
var _dirty = {}
# ghost id -> source key of the last *full* copy. Dirty-only copies are valid only
# while the source is unchanged since then (same live tick, same generation).
var _full_copy_key = {}
var _generation = 0
var _versions = {}        # ghost instance id -> state version (see _source_key)
var diagnose = null # lab-only Diagnose; scans one restored ghost per turn
var sim_log = null # lab -Record only: lab/TickRecording.gd, logs every simulation (Rust step 6a)
var _diagnose_pending = false

# Cumulative profiling counters (microseconds / counts).
var stats = {"sims": 0, "restore_us": 0, "play_us": 0, "ticks": 0, "build_us": 0, "full_restores": 0}
var copy_unregistered = true # also copy modded scripts' unlisted plain variables (see _unregistered)
var _unregistered_cache = {} # script path -> [variable names]

func setup(live_game, sandbox_):
	live = live_game
	sandbox = sandbox_
	_extras_cache.clear() # keyed by instance id, which a new match can reuse
	name = "YomihAISimulator"

func ensure_pool(size = POOL_SIZE):
	for i in range(size):
		ghost(i)

func ghost(i = 0):
	if not ghosts.has(i):
		ghosts[i] = build_ghost()
		ghosts[i].set_meta("pool_index", i)
	return ghosts[i]

# Builds a ghost game in the live match's configuration. Expensive: instances both
# character scenes. Called POOL_SIZE times per match.
func build_ghost():
	var was = quiet_begin()
	var g = _build_ghost_impl()
	quiet_end(was)
	return g

func _build_ghost_impl():
	var started = OS.get_ticks_usec()
	Log.crumb("    build ghost: instance")
	var g = load(GAME_SCENE).instance()
	g.is_ghost = true
	g.set_meta(AI_GHOST_META, true) # tells our hooks this is ours, not the player's preview
	sandbox.add_child(g)
	Log.crumb("    build ghost: start_game")
	g.start_game(true, live.match_data)
	Log.crumb("    build ghost: quiesce")
	_quiesce(g)
	Log.crumb("    build ghost: done")
	var gid = g.get_instance_id()
	_snapshots[gid] = {
		"game": Snapshot.new(g),
		"p1": Snapshot.new(g.p1),
		"p2": Snapshot.new(g.p2),
	}
	_dirty[gid] = {1: {}, 2: {}}
	for id in [1, 2]:
		g.get_player(id).state_machine.connect("state_exited", self, "_on_ghost_state_exited", [gid, id])
	stats.build_us += OS.get_ticks_usec() - started
	return g

func _on_ghost_state_exited(state, gid, id):
	_dirty[gid][id][state.name] = true

# Call whenever the live game may have changed in ways the tick number doesn't show
# (undo). Forces the next restore of every ghost to be a full copy.
func invalidate():
	_generation += 1
	_diagnose_pending = true

# A ghost can also be a source (lookahead continues from a simulated position), so the
# key includes a version that changes whenever that ghost's state does.
func _source_key(source) -> String:
	var sid = source.get_instance_id()
	return "%d/%d/%d/%d" % [sid, source.current_tick, _generation, _versions.get(sid, 0)]

func _bump_version(g):
	var gid = g.get_instance_id()
	_versions[gid] = _versions.get(gid, 0) + 1

# Stop the engine from driving the ghost: it ticks only when we call tick().
# Runs simulation work in the game's own "resimulating" mode, the silent mode it uses to
# replay a match for undo and replays. Every branch on that flag in gameplay code is
# presentation only (sounds, particles, trails, tether lines, after-images; checked in
# the decompiled source), so results are unchanged. Without it, simulated hits played
# sounds and spawned visuals, some holding references to ghost objects we later delete:
# a dangling reference in a Godot 3 release build crashes the engine (the recurring
# access violation at the same address).
#
# The game's global sound registry (Global.active_sfx_overrides, filled by every
# VariableSound2D.play() with override flags) is also restored afterwards, so no
# reference to a ghost's sound player (soon deleted) can outlive the simulation.
static func quiet_begin() -> Array:
	var was = [ReplayManager.resimulating, Global.active_sfx_overrides.duplicate()]
	ReplayManager.resimulating = true
	return was

static func quiet_end(was):
	ReplayManager.resimulating = was[0]
	Global.active_sfx_overrides = was[1]

# Removes a node safely. We run inside _process, while Godot 3 walks a *copy* of the
# processing list; free() on a node later in that list leaves a dangling pointer and
# crashes the engine (access violation, seen 3 times in lab runs). Detaching makes the
# walk skip it; queue_free deletes it at the end of the frame.
# True while any spawned object (projectile, trap, summon) is still active.
static func _objects_live(g) -> bool:
	for obj in g.objects:
		if is_instance_valid(obj) and not obj.disabled:
			return true
	return false

func dispose(node):
	if not is_instance_valid(node):
		return
	var parent = node.get_parent()
	if parent:
		parent.remove_child(node)
	node.queue_free()

func _quiesce(g):
	g.prediction_enabled = true # tick() is a no-op in ghosts without this
	g.ghost_hidden = true       # otherwise tick() makes the ghost visible
	g.ghost_freeze = false
	g.hide()
	quiet_subtree(g)

# A ghost moves only when the simulator ticks it. Nothing in it may run on the engine's
# own clock: sprite animation, particles, sound players, debug labels, objects' _process.
# Besides wasting frames, that per-frame code ran against ghost state between our
# simulation steps, with a ghost's objects being freed and re-made underneath it.
static func quiet_subtree(node):
	node.set_process(false)
	node.set_physics_process(false)
	node.set_process_internal(false)
	node.set_physics_process_internal(false)
	for child in node.get_children():
		quiet_subtree(child)

# Live fighters' current states the ghosts lack ("P1 Nebula"): some mods add states to
# the live fighter mid-match, while ghosts are built from the character scene. copy_to
# looks the current state up in the ghost's map, and a miss crashes the engine (access
# violation 0x1ba69ba; most v0.3.1 crash reports). A state only in the history is safe.
func missing_states() -> Array:
	var out = []
	var g = ghost(0)
	for id in [1, 2]:
		var name = live.get_player(id).state_machine.state.name
		if not g.get_player(id).state_machine.states_map.has(name):
			out.append("P%d %s" % [id, name])
	return out

# Puts `g` into the same position as `source` (the live game by default).
func restore(g, source = null):
	var was = quiet_begin()
	_restore_impl(g, source)
	quiet_end(was)

func _restore_impl(g, source = null):
	var started = OS.get_ticks_usec()
	if source == null:
		source = live
	var gid = g.get_instance_id()
	var key = _source_key(source)
	var narrow = use_dirty_states and _full_copy_key.get(gid) == key
	Log.trace("    reset (narrow=%s, %d ghost objects)" % [narrow, g.objects.size()])
	if not narrow:
		Log.crumb("    restore: reset (%d ghost objects)" % g.objects.size())
	_reset(g)
	_mirror_state_stacks(g, source, true)
	var saved_maps = _narrow_state_maps(g, source) if narrow else []
	Log.trace("    copy_to (%d live objects)" % source.objects.size())
	if Log.tracing() and not narrow:
		_trace_state_copies(g, source)
	# copy_to looks up every state in the source's history (up to 32 per fighter) in the
	# ghost's states map, so a narrowed map had to include them all, and copying them
	# cost ~9 ms per restore by mid-match. They haven't changed since the full copy
	# (narrowing only happens within one live tick), so hide the history from copy_to;
	# _after_copy sets the ghost's history itself.
	var hidden = _hide_source_stacks(source) if narrow else []
	source.copy_to(g)
	_copy_state_extras(g, source) # while the narrowed maps (the states just copied) are in place
	for entry in hidden:
		entry[0].states_stack = entry[1]
	Log.trace("    after_copy")
	for entry in saved_maps:
		entry[0].states_map = entry[1]
	if not narrow:
		Log.crumb("    restore: after_copy")
	_after_copy(g, source)
	if not narrow:
		Log.crumb("    restore: done")
	_dirty[gid][1].clear()
	_dirty[gid][2].clear()
	_bump_version(g)
	if not narrow:
		_full_copy_key[gid] = key
		stats.full_restores += 1
	stats.restore_us += OS.get_ticks_usec() - started
	if sim_log:
		var locked = []
		for id in [1, 2]:
			if source.get_player(id).queued_action != null:
				locked.append(id)
		sim_log.on_sim({"ev": "restore", "g": gid, "src": -1 if source == live else source.get_instance_id(),
			"tick": source.current_tick, "locked": locked, "i": g.get_meta("pool_index") if g.has_meta("pool_index") else -1})
	if diagnose and _diagnose_pending:
		_diagnose_pending = false
		diagnose.scan_game(g, "ghost", false)

# The game's copy_to copies every move state of both fighters (100+ each) and scans
# all of them for hurtboxes. Between two restores from the same source, only states
# the simulation touched can differ, so we temporarily hand copy_to a states_map
# containing just those, plus whatever the source's state stack needs. This keeps
# the game's (and character mods') own copy logic while cutting O(all states) to
# O(touched states).
func _narrow_state_maps(g, source) -> Array:
	var saved = []
	var gid = g.get_instance_id()
	for id in [1, 2]:
		var sm = g.get_player(id).state_machine
		var full_map = sm.states_map
		var source_sm = source.get_player(id).state_machine
		var subset = {}
		for name in _dirty[gid][id]:
			if full_map.has(name):
				subset[name] = full_map[name]
		if sm.state:
			subset[sm.state.name] = sm.state
		subset[source_sm.state.name] = full_map[source_sm.state.name]
		sm.states_map = subset
		saved.append([sm, full_map])
	return saved

func _hide_source_stacks(source) -> Array:
	var hidden = []
	for id in [1, 2]:
		var sm = source.get_player(id).state_machine
		hidden.append([sm, sm.states_stack])
		sm.states_stack = []
	return hidden

# Fixes up what the game's copy_to gets wrong for simulation purposes.
func _after_copy(g, source):
	_mirror_state_stacks(g, source, false)
	for id in [1, 2]:
		var sf = source.get_player(id)
		var gf = g.get_player(id)
		# copy_to re-enters the current state, which re-runs its _enter side effects
		# (whiff-cancel burst cost, whiff meter gain, penalty, air options, ...) on
		# top of the already-copied values. Copy the variables again to undo that.
		sf._copy_state_variables_to(gf)
		if copy_unregistered:
			_copy_unregistered(sf, gf)
		gf.hp = sf.hp
		# Set by the game at turn start but not part of copy_to.
		gf.busy_interrupt = sf.busy_interrupt
		_copy_physics(sf, gf)
	for obj in g.objects:
		if not is_instance_valid(obj):
			continue
		var original = source.objs_map.get(obj.obj_name)
		if is_instance_valid(original):
			original._copy_state_variables_to(obj)
			if copy_unregistered:
				_copy_unregistered(original, obj)
			_copy_physics(original, obj)
			# Not in state_variables: a parried shuriken (can_stack false) became stackable
			# again in ghosts. Found by the Rust copy's simulation check (2026-12-03).
			if original.get("can_stack") != null:
				obj.can_stack = original.can_stack
			# A hitbox builds its copy list only outside ghosts (Hitbox.update_property_list),
			# so a projectile spawned during a simulation copied nothing when the lookahead
			# continued from that ghost: its hitbox came back inactive and couldn't hit.
			for k in range(min(original.hitboxes.size(), obj.hitboxes.size())):
				var h = original.hitboxes[k]
				if h.property_list.empty():
					h.property_list = Utils.get_copiable_properties(h)
					h.copy_to(obj.hitboxes[k])
		# The game's copy_to spawns each object before copying its id (default 1), so
		# P2's projectiles got P1 as fighter_owner: hits in P2's combos read P1's combo
		# count (0) and dealt full damage instead of damage_in_combo.
		if not (old_owner_side > 0 and g.has_meta("pool_index") and g.get_meta("pool_index") > 0 and g.get_meta("pool_index") % 2 == old_owner_side % 2):
			obj.fighter_owner = g.get_player(obj.id)
		obj.set_process(false)

# The game copies a fighter's or object's variables into a ghost only if they are
# listed in state_variables (a character mod adds its own via extra_state_variables).
# Mods that forget some simulate a slightly different character: lab runs of the
# Workshop roster found damage, meter and grab positions drifting (Xiao, Seigen,
# Carmen, Miko). So variables declared by non-base-game scripts in the object's script
# chain, and not listed, are copied too, if they hold plain values: numbers, strings,
# vectors, and arrays/dictionaries without objects in them. Object references are
# never copied, so a ghost can't reach into the live game through them. Base-game
# scripts are skipped (their state is fully listed).
const _BASE_GAME_DIRS = ["res://characters/", "res://obj/", "res://projectile", "res://game.gd", "res://ui/", "res://addons/"]
const _NEVER_COPY = ["is_ghost", "game", "opponent", "objs_map", "hooks", "creator", "chara", "state_machine"]

# A move state copies only the variables listed in its property_list, which the game
# builds from the live values at every turn start (Utils.get_copiable_properties: no
# arrays, dictionaries or nulls). The rest kept whatever the ghost's previous simulation
# left: a parry's interrupt_exceptions, an air fireball's speed_modifier (the fireball
# then flew at another speed), Substitution's target, a wall slam's direction. Found by
# the Rust copy's simulation check (2026-12-03). Copies them for the states copy_to just
# copied (all of them, or the narrowed set).
# Which ones: those missing from the source state's property_list (the live list, carried
# over by every copy). Choosing by the value when a state was first seen (until
# 2026-12-03) missed a lookahead ghost whose air fireball speed was set by then: the
# live list lacked it, so nobody copied it and the shuriken came from a stale state.
var _extras_cache = {} # state instance id -> names missing from its property_list this turn
var _extras_tick = -1  # the live list changes every turn
func _copy_state_extras(g, source):
	if _extras_tick != live.current_tick:
		_extras_tick = live.current_tick
		_extras_cache.clear()
	for id in [1, 2]:
		var gsm = g.get_player(id).state_machine
		var ssm = source.get_player(id).state_machine
		for name in gsm.states_map:
			var from = ssm.states_map.get(name)
			if from == null:
				continue
			var to = gsm.states_map[name]
			for prop in _state_extras(from):
				var v = from.get(prop)
				var t = typeof(v)
				if t == TYPE_OBJECT or t == TYPE_RID:
					continue
				if t == TYPE_ARRAY or t == TYPE_DICTIONARY:
					if not _holds_objects(v):
						to.set(prop, v.duplicate(true))
					continue
				to.set(prop, v)

func _state_extras(state) -> Array:
	var key = state.get_instance_id()
	if _extras_cache.has(key):
		return _extras_cache[key]
	var listed = {}
	for name in state.property_list:
		listed[name] = true
	var out = []
	var script = state.get_script()
	if script == null: # a native state: nothing the script lists
		return out
	for p in script.get_script_property_list():
		if not p.name in ["property_list", "data"] and not listed.has(p.name):
			out.append(p.name)
	_extras_cache[key] = out
	return out

func _copy_unregistered(from, to):
	var names = _unregistered(from)
	# Not a match block: in GDScript 3 "continue" inside match falls through to the next
	# pattern, so object references reached "_" and were copied (until v0.4). Ghosts then
	# held the live game's nodes: simulating the Roaring Knight played the live Knight's
	# particles (Workshop report: move effects spamming on screen while the AI thinks).
	for name in names:
		var v = from.get(name)
		var t = typeof(v)
		if t == TYPE_OBJECT or t == TYPE_RID or t == TYPE_NODE_PATH:
			continue
		if t == TYPE_ARRAY or t == TYPE_DICTIONARY:
			if not _holds_objects(v):
				to.set(name, v.duplicate(true))
			continue
		to.set(name, v)

static func _holds_objects(v) -> bool:
	var values = v.values() if v is Dictionary else v
	for x in values:
		var t = typeof(x)
		if t == TYPE_OBJECT or t == TYPE_RID:
			return true
		if (t == TYPE_ARRAY or t == TYPE_DICTIONARY) and _holds_objects(x):
			return true
	return false

func _unregistered(o) -> Array:
	var script = o.get_script()
	if script == null:
		return []
	var key = script.resource_path
	if _unregistered_cache.has(key):
		return _unregistered_cache[key]
	var listed = {}
	for name in o.state_variables:
		listed[name] = true
	var out = []
	# From the object's own script up to (not including) the first base-game script:
	# the character mod's variables, not those other mods add to the base classes.
	var s = script
	while s != null and not _is_base_game(s.resource_path):
		var base = s.get_base_script()
		var inherited = {}
		if base != null:
			for p in base.get_script_property_list():
				inherited[p.name] = true
		for p in s.get_script_property_list():
			if not inherited.has(p.name) and not listed.has(p.name) and not p.name in _NEVER_COPY and not p.name in out:
				out.append(p.name)
		s = base
	_unregistered_cache[key] = out
	if not out.empty():
		Log.debug("Simulator: copying %d unlisted variables of %s: %s" % [out.size(), key, PoolStringArray(out).join(", ")])
	return out

static func _is_base_game(path) -> bool:
	if path == "":
		return true
	for d in _BASE_GAME_DIRS:
		if path.begins_with(d):
			return true
	return false

# Gives each ghost fighter the source's state history (states_stack, the game's record
# of recent moves). copy_to switches the ghost into the source's current state, and
# some states' _enter look back at the previous state, e.g. Ninja's JumpKickLanding:
# _previous_state().get("had_invuln"). With an empty history that is a method call on
# null, which in the game's release build reads garbage instead of raising an error:
# the recurring engine crash (access violation at 0x1ba69ba). before_copy: everything
# but the current state, so the switch sees the real previous state. After copy_to
# (which appends the history again): exactly the source's history.
func _mirror_state_stacks(g, source, before_copy):
	for id in [1, 2]:
		var src_stack = source.get_player(id).state_machine.states_stack
		var sm = g.get_player(id).state_machine
		var count = src_stack.size() - (1 if before_copy else 0)
		var stack = []
		for i in range(max(count, 0)):
			var state = sm.states_map.get(src_stack[i].name)
			if state:
				stack.append(state)
		sm.states_stack = stack

# Crash hunting (trace mode only): copies every move state one at a time with a trace
# line before each, so a crash inside the game's copy_to names the state that caused it.
# Harmless: copy_to overwrites the same ghost states right afterwards.
func _trace_state_copies(g, source):
	for id in [1, 2]:
		var sf = source.get_player(id)
		var gf = g.get_player(id)
		Log.trace("      p%d current=%s stack=%d" % [id, sf.current_state().name, sf.state_machine.states_stack.size()])
		for sname in gf.state_machine.states_map:
			var src_state = sf.state_machine.states_map.get(sname)
			Log.trace("      p%d state %s (data %s)" % [id, sname, typeof(src_state.data) if src_state else -1])
			if src_state:
				src_state.copy_to(gf.state_machine.states_map[sname])
		Log.trace("      p%d states ok" % id)

# copy_to copies the exact native physics state (chara), then overwrites the velocity
# with set_vel(get_data().object_data.vel_x, ...), a rounded display value (e.g.
# 0.24336 vs the real 0.24335). That drifts positions by a pixel a tick later. Copy the
# exact state again.
func _copy_physics(from, to):
	if from.chara and to.chara:
		from.chara.copy_to(to.chara)
		to.update_data()

# Undo everything the previous simulation left behind in a reused ghost.
func _reset(g):
	# Detaching an object fires the game's tree_exited handlers, which erase it from
	# g.objects / g.effects while we'd be iterating them (skipping every other entry,
	# which then leaked inside the ghost). So collect first, from the lists and from
	# the node containers themselves (a ghost's containers start out empty).
	var doomed = {}
	for list in [g.objects, g.effects, g.detached_husks, g.objects_node.get_children(), g.fx_node.get_children()]:
		for node in list:
			doomed[node] = true
	if diagnose:
		var listed = g.objects.size() + g.effects.size() + g.detached_husks.size()
		if doomed.size() > listed:
			diagnose.note_orphans(doomed.size() - listed)
	for node in doomed:
		dispose(node)
	for key in g.objs_map.keys():
		if key != "P1" and key != "P2":
			g.objs_map.erase(key)

	g.objects.clear()
	g.active_objects.clear()
	g.effects.clear()
	g.detached_husks.clear()

	var snaps = _snapshots[g.get_instance_id()]
	if use_pristine:
		snaps.game.restore(g)

	for id in [1, 2]:
		var f = g.get_player(id)
		if use_pristine:
			snaps["p%d" % id].restore(f)
		f.state_machine.states_stack.clear()
		f.state_machine.queued_states.clear()
		f.state_machine.queued_data.clear()
		for hitbox in f.hitboxes:
			if hitbox.active:
				hitbox.deactivate()
		f.queued_action = null
		f.queued_data = null
		f.queued_extra = null

# Applies each player's move and ticks until the next decision point.
#   inputs: {1: {action, data, extra}, 2: {...}}; a missing id keeps its queued move.
# Returns {turn_tick, ready: [p1, p2], ticks, ko, stuck: [p1, p2]}. ready[i] is the first
# tick that fighter could act again (-1 if not within max_ticks); turn_tick is when the real
# game would pause for input (first tick either fighter is interruptable). stuck[i]: if it
# was still in its own move when max_ticks stopped the simulation, that move's frames still
# to run (else 0); Evaluator.ready_tick adds them.
func play(g, inputs: Dictionary, max_ticks = 90, stop = Stop.AT_TURN) -> Dictionary:
	var job = begin_play(g, inputs, max_ticks, stop)
	continue_play(job, max_ticks)
	return job.result

# Resumable version of play(): begin_play() applies the inputs, continue_play()
# advances up to max_steps ticks and returns true when finished (result in
# job.result). A ghost is only ever touched by us, so a simulation can be paused
# between frames and resumed later; that keeps each frame's thinking within budget.
# track: also record both fighters' positions every TRACK_EVERY ticks in
# result.track = [[tick, p1 Vector2, p2 Vector2], ...] (starting position included).
func begin_play(g, inputs: Dictionary, max_ticks = 90, stop = Stop.AT_TURN, track = false) -> Dictionary:
	var was = quiet_begin()
	var job = _begin_play_impl(g, inputs, max_ticks, stop, track)
	quiet_end(was)
	return job

func _begin_play_impl(g, inputs: Dictionary, max_ticks = 90, stop = Stop.AT_TURN, track = false) -> Dictionary:
	_bump_version(g)
	for id in inputs:
		var input = inputs[id]
		g.get_player(id).on_action_selected(input.action, input.data, input.extra)
	var result = {"turn_tick": -1, "ready": [-1, -1], "ticks": 0, "ko": false, "stuck": [0, 0]}
	if sim_log:
		var ins = {}
		for id in inputs:
			ins[str(id)] = {"action": inputs[id].action, "data": sim_log.enc(inputs[id].data), "extra": sim_log.enc(inputs[id].extra)}
		sim_log.on_sim({"ev": "play", "g": g.get_instance_id(), "inputs": ins, "max": max_ticks, "stop": stop, "track": track})
	if track:
		result["track"] = [[0, _pos(g.p1), _pos(g.p2)]]
	return {"g": g, "max_ticks": max_ticks, "stop": stop, "done": false, "result": result}

static func _pos(fighter) -> Vector2:
	var p = fighter.get_pos()
	return Vector2(float(p.x), float(p.y))

# What the live game does when a turn begins (game.gd, the "someone's turn" block of
# process_tick), applied to a ghost stopped at a decision point (Stop.AT_TURN): the
# fighter who can't act yet is marked busy_interrupt (stuck in a combo: only DI or
# burst) or released (its state's on_interrupt), and both get a turn. Needed before
# choosing moves from a simulated position.
func start_turn(g):
	if sim_log:
		sim_log.on_sim({"ev": "start_turn", "g": g.get_instance_id()})
	var was = quiet_begin()
	var p1 = g.p1
	var p2 = g.p2
	if p1.state_interruptable:
		p2.busy_interrupt = not p2.state_interruptable and not (p2.current_state().interruptible_on_opponent_turn or p2.feinting or g.negative_on_hit(p2))
		if not p2.busy_interrupt:
			p2.current_state().on_interrupt()
		p2.state_interruptable = true
	elif p2.state_interruptable:
		p1.busy_interrupt = not p1.state_interruptable and not (p1.current_state().interruptible_on_opponent_turn or p1.feinting or g.negative_on_hit(p1))
		if not p1.busy_interrupt:
			p1.current_state().on_interrupt()
		p1.state_interruptable = true
	_bump_version(g)
	quiet_end(was)

func continue_play(job, max_steps: int) -> bool:
	var was = quiet_begin()
	var done = _continue_play_impl(job, max_steps)
	quiet_end(was)
	return done

func _continue_play_impl(job, max_steps: int) -> bool:
	if job.done:
		return true
	var started = OS.get_ticks_usec()
	var g = job.g
	var p1 = g.p1
	var p2 = g.p2
	var r = job.result
	var steps = 0
	while steps < max_steps:
		if r.ticks >= job.max_ticks:
			job.done = true
			break
		g.tick()
		r.ticks += 1
		steps += 1
		if r.has("track") and r.ticks % TRACK_EVERY == 0:
			r.track.append([r.ticks, _pos(p1), _pos(p2)])
		if r.ready[0] < 0 and (p1.state_interruptable or p1.dummy_interruptable or p1.state_hit_cancellable):
			r.ready[0] = r.ticks
		if r.ready[1] < 0 and (p2.state_interruptable or p2.dummy_interruptable or p2.state_hit_cancellable):
			r.ready[1] = r.ticks
		if p1.hp <= 0 or p2.hp <= 0:
			r.ko = true
			job.done = true
			break
		if r.turn_tick < 0 and (p1.state_interruptable or p2.state_interruptable):
			r.turn_tick = r.ticks
			if job.stop == Stop.AT_TURN:
				job.done = true
				break
		if r.ready[0] >= 0 and r.ready[1] >= 0 and (job.stop != Stop.SETTLED or not _objects_live(g)):
			job.done = true
			break
	if r.ticks >= job.max_ticks:
		job.done = true
		for i in range(2):
			if r.ready[i] < 0:
				r.stuck[i] = _frames_left(p1 if i == 0 else p2)
	if steps > 0:
		_bump_version(g)
	stats.ticks += steps
	stats.play_us += OS.get_ticks_usec() - started
	if job.done:
		stats.sims += 1
		if sim_log:
			sim_log.on_sim_done(g, r)
	return job.done

# Frames until fighter `f` can act again in its current move, by the game's own rule
# (CharState.can_interrupt: iasa_at, interrupt_frames, the last frame). 0 in a hurt state
# (the evaluator's combo terms price that) or a state that doesn't end on its own.
# ponytail: only the current state; a move that chains into another busy state (landing
# recovery) counts until the chain. Follow fallback_state if those show up in reports.
static func _frames_left(f) -> int:
	var s = f.current_state()
	if s == null or s.get("iasa_at") == null or s.endless or f.is_in_hurt_state():
		return 0
	var t = s.current_tick
	var end = s.anim_length - 1
	if s.iasa_at > t:
		end = min(end, s.iasa_at)
	for frame in s.interrupt_frames:
		if frame > t:
			end = min(end, frame)
	return int(max(end - t, 0))

# Baseline for benchmarks and the pool-vs-fresh check: the way the game's preview
# does it, with a brand-new ghost per simulation. With skip_state_copy it mimics
# General AI's "fast copy", which skips copying the move states.
func fresh_ghost(skip_state_copy = false):
	var was = quiet_begin()
	var g = _fresh_ghost_impl(skip_state_copy)
	quiet_end(was)
	return g

func _fresh_ghost_impl(skip_state_copy = false):
	var started = OS.get_ticks_usec()
	var g = load(GAME_SCENE).instance()
	g.is_ghost = true
	g.set_meta(AI_GHOST_META, true) # tells our hooks this is ours, not the player's preview
	sandbox.add_child(g)
	g.start_game(true, live.match_data)
	_quiesce(g)
	var saved = []
	if skip_state_copy:
		for id in [1, 2]:
			var sm = g.get_player(id).state_machine
			var source_sm = live.get_player(id).state_machine
			var subset = {}
			for state in source_sm.states_stack:
				subset[state.name] = sm.states_map[state.name]
			subset[source_sm.state.name] = sm.states_map[source_sm.state.name]
			saved.append([sm, sm.states_map])
			sm.states_map = subset
	_mirror_state_stacks(g, live, true)
	live.copy_to(g)
	for entry in saved:
		entry[0].states_map = entry[1]
	_after_copy(g, live)
	stats.build_us += OS.get_ticks_usec() - started
	return g

# Times each part of a full restore, for the lab benchmark. Leaves `g` in an
# unspecified state and forces the next restore to be a full copy.
func profile_copy(g) -> Dictionary:
	var out = {}
	var t = OS.get_ticks_usec()
	_reset(g)
	out["reset_ms"] = (OS.get_ticks_usec() - t) / 1000.0
	_mirror_state_stacks(g, live, true)
	t = OS.get_ticks_usec()
	live.copy_to(g)
	out["copy_to_ms"] = (OS.get_ticks_usec() - t) / 1000.0
	var states = 0
	t = OS.get_ticks_usec()
	for id in [1, 2]:
		var source_map = live.get_player(id).state_machine.states_map
		var ghost_map = g.get_player(id).state_machine.states_map
		for name in ghost_map:
			source_map[name].copy_to(ghost_map[name])
			states += 1
	out["states_copy_ms"] = (OS.get_ticks_usec() - t) / 1000.0
	t = OS.get_ticks_usec()
	for id in [1, 2]:
		var source_map = live.get_player(id).state_machine.states_map
		var ghost_map = g.get_player(id).state_machine.states_map
		for name in ghost_map:
			source_map[name].copy_hurtbox_states(ghost_map[name])
	out["hurtbox_scan_ms"] = (OS.get_ticks_usec() - t) / 1000.0
	t = OS.get_ticks_usec()
	for id in [1, 2]:
		live.get_player(id)._copy_state_variables_to(g.get_player(id))
	out["state_vars_ms"] = (OS.get_ticks_usec() - t) / 1000.0
	var snaps = _snapshots[g.get_instance_id()]
	t = OS.get_ticks_usec()
	snaps.p1.restore(g.p1)
	snaps.p2.restore(g.p2)
	snaps.game.restore(g)
	out["pristine_ms"] = (OS.get_ticks_usec() - t) / 1000.0
	out["pristine_vars"] = snaps.p1.size() + snaps.p2.size() + snaps.game.size()
	out["states"] = states
	out["objects"] = live.objects.size()
	invalidate()
	return out

# Profiling only: replays Game.tick()'s steps for a ghost with a timer around each
# stage, accumulated into `acc` (microseconds). Must mirror game.gd tick() (ghost path);
# never used for real simulations.
func profile_ticks(g, inputs: Dictionary, max_ticks, acc: Dictionary):
	restore(g)
	for id in inputs:
		g.get_player(id).on_action_selected(inputs[id].action, inputs[id].data, inputs[id].extra)
	for i in range(max_ticks):
		var t = OS.get_ticks_usec()
		g.frame_passed = true
		g.hooks.pre_tick()
		g.clean_objects()
		for object in g.active_objects:
			if object.disabled:
				continue
			if not object.initialized:
				object.init()
				object._fire_init_hook()
			object.tick()
			var pos = object.get_pos()
			if pos.x < -g.stage_width:
				object.set_pos(-g.stage_width, pos.y)
			elif pos.x > g.stage_width:
				object.set_pos(g.stage_width, pos.y)
			if g.has_ceiling and pos.y <= -g.ceiling_height:
				object.set_y(-g.ceiling_height)
				object.on_hit_ceiling()
		g.process_fx()
		g.current_tick += 1
		g.p1.current_tick = g.current_tick
		g.p2.current_tick = g.current_tick
		g.p1.lowest_tick = -1
		g.p2.lowest_tick = -1
		var players = g.resolve_port_priority()
		var t1 = OS.get_ticks_usec()
		players[0].tick_before()
		players[1].tick_before()
		players[0].update_advantage()
		players[1].update_advantage()
		var t2 = OS.get_ticks_usec()
		players[0].tick()
		players[1].tick()
		var t3 = OS.get_ticks_usec()
		g.resolve_same_x_coordinate()
		g.initialize_objects()
		g.p1_data = g.p1.data
		g.p2_data = g.p2.data
		g.resolve_collisions(players[0], players[1])
		var t4 = OS.get_ticks_usec()
		g.apply_hitboxes(players)
		var t5 = OS.get_ticks_usec()
		g.p1_data = g.p1.data
		g.p2_data = g.p2.data
		if (g.p1.state_interruptable or g.p1.dummy_interruptable) and not g.p1.busy_interrupt:
			g.p2.reset_combo()
		if (g.p2.state_interruptable or g.p2.dummy_interruptable) and not g.p2.busy_interrupt:
			g.p1.reset_combo()
		g.hooks.post_tick()
		var t6 = OS.get_ticks_usec()
		acc["objects_setup"] = acc.get("objects_setup", 0) + (t1 - t)
		acc["tick_before"] = acc.get("tick_before", 0) + (t2 - t1)
		acc["fighter_tick"] = acc.get("fighter_tick", 0) + (t3 - t2)
		acc["collisions"] = acc.get("collisions", 0) + (t4 - t3)
		acc["hitboxes"] = acc.get("hitboxes", 0) + (t5 - t4)
		acc["post"] = acc.get("post", 0) + (t6 - t5)
		acc["ticks"] = acc.get("ticks", 0) + 1
		if g.p1.hp <= 0 or g.p2.hp <= 0 or g.p1.state_interruptable or g.p2.state_interruptable:
			break

# Profiling only: replays BaseObj.copy_to + BaseChar.copy_to (obj/BaseObj.gd:324,
# characters/BaseChar.gd:1204) for P1 with a timer per step, on a narrowed states map
# like a dirty restore. Returns microseconds per step. Leaves the ghost dirty.
func profile_fighter_copy(g) -> Dictionary:
	var out = {}
	var src = live.p1
	var o = g.p1
	var sm = o.state_machine
	var full_map = sm.states_map
	var subset = {}
	for state in src.state_machine.states_stack:
		subset[state.name] = full_map[state.name]
	subset[src.state_machine.state.name] = full_map[src.state_machine.state.name]
	subset[sm.state.name] = sm.state
	var marks = []
	var t = OS.get_ticks_usec()
	var current_state = src.current_state()
	o.state_machine.starting_state = current_state.name
	o.spawn_data = current_state.copy_data()
	o.set_pos(src.get_pos().x, src.get_pos().y)
	o.init()
	o._fire_init_hook()
	o.update_data()
	marks.append(["init_and_pos", OS.get_ticks_usec()])
	src._copy_state_variables_to(o)
	marks.append(["state_vars", OS.get_ticks_usec()])
	sm.states_map = subset
	o.change_state(current_state.state_name, current_state.data)
	marks.append(["change_state", OS.get_ticks_usec()])
	for state in sm.states_map:
		src.state_machine.states_map[state].copy_to(sm.states_map[state])
	sm.states_stack.clear()
	for state in src.state_machine.states_stack:
		sm.states_stack.append(full_map[state.name])
	o.current_state().current_tick = current_state.current_tick
	marks.append(["states_narrow_%d" % subset.size(), OS.get_ticks_usec()])
	o.stage_width = src.stage_width
	o.chara.update_grounded()
	o.update_data()
	o.sprite.rotation = src.sprite.rotation
	o.set_facing(src.get_facing_int())
	marks.append(["misc", OS.get_ticks_usec()])
	var pos = src.get_pos()
	for i in range(src.hitboxes.size()):
		o.hitboxes[i].hit_objects = src.hitboxes[i].hit_objects.duplicate()
		if src.hitboxes[i].active:
			o.hitboxes[i].activate()
			o.hitboxes[i].tick = src.hitboxes[i].tick
			o.hitboxes[i].enabled = src.hitboxes[i].enabled
			src.hitboxes[i].copy_to(o.hitboxes[i])
			o.hitboxes[i].update_position(pos.x, pos.y)
	marks.append(["hitboxes_%d" % src.hitboxes.size(), OS.get_ticks_usec()])
	src.hurtbox.copy_to(o.hurtbox)
	src.chara.copy_to(o.chara)
	o.set_facing(src.get_facing_int())
	var live_object_data = src.get_data().object_data
	o.set_vel(live_object_data.vel_x, live_object_data.vel_y)
	o.update_data()
	marks.append(["hurtbox_chara_vel", OS.get_ticks_usec()])
	for state in sm.states_map:
		src.state_machine.states_map[state].copy_hurtbox_states(sm.states_map[state])
	marks.append(["hurtbox_states", OS.get_ticks_usec()])
	o.logic_rng = BetterRng.new()
	o.logic_rng_static = BetterRng.new()
	o.logic_rng.seed = src.logic_rng_seed
	o.logic_rng_static.seed = src.logic_rng_static_seed
	o.logic_rng.state = src.logic_rng.state
	o.logic_rng_static.state = src.logic_rng_static.state
	marks.append(["rng", OS.get_ticks_usec()])
	sm.states_map = full_map
	var prev = t
	for mark in marks:
		out[mark[0]] = mark[1] - prev
		prev = mark[1]
	out["total"] = prev - t
	invalidate()
	return out

# Profiling only: cost of individual per-tick fighter operations (microseconds/call).
func profile_fighter_ops(g, reps = 200) -> Dictionary:
	var f = g.p1
	var out = {}
	var t = OS.get_ticks_usec()
	for i in range(reps):
		f.update_data()
	out["update_data_us"] = float(OS.get_ticks_usec() - t) / reps
	t = OS.get_ticks_usec()
	for i in range(reps):
		f.update_collision_boxes()
	out["update_collision_boxes_us"] = float(OS.get_ticks_usec() - t) / reps
	t = OS.get_ticks_usec()
	for i in range(reps):
		g.hooks.post_tick()
	out["game_hook_call_us"] = float(OS.get_ticks_usec() - t) / reps
	t = OS.get_ticks_usec()
	for i in range(reps):
		f.get_pos()
	out["get_pos_us"] = float(OS.get_ticks_usec() - t) / reps
	return out

func reset_stats():
	for key in stats:
		stats[key] = 0

func summary() -> String:
	var n = max(stats.sims, 1)
	return "%d sims, restore %.2f ms/sim (%d full), play %.2f ms/sim (%.1f ticks/sim, %.3f ms/tick)" % [
		stats.sims, stats.restore_us / 1000.0 / n, stats.full_restores, stats.play_us / 1000.0 / n,
		float(stats.ticks) / n, stats.play_us / 1000.0 / max(stats.ticks, 1)]
