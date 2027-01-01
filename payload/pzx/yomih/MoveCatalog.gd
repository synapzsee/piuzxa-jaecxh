# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Node

# Generates move data (aim, distance, direction, counts, toggles...) for one fighter
# without touching anyone's action panel.
#
# For every move that has a data UI, we instance our own private copy of that UI
# once per match and drive its widgets directly, then read the result with the node's
# own get_data(). The game's widget code then does all the clamping (angle limits,
# snapping, minimum lengths, custom get_data like Super Jump's "homing"), so the AI
# can never produce data a human couldn't, and modded moves built from the standard
# widgets work automatically. Reading the human's panel would leak what they're
# setting up; these private copies can't.
#
# Candidate data comes in two resolutions:
#   coarse(state)          a handful of variants per move, for screening
#   neighbors(candidate)   small perturbations of one variant, for refinement
# Combinations across widgets vary one widget at a time from a base: O(sum of values)
# variants instead of O(product), taken in turn from each widget and capped at
# MAX_VARIANTS distinct results.

const MAX_VARIANTS = 10
# Aim directions in eighths of a turn (screen space): right, left, up, down, then the
# diagonals, so a list cut short by the cap still covers every side.
const XY_COARSE_ORDER = [0, 4, 6, 2, 7, 5, 1, 3]
const XY_MAGNITUDES = [1.0, 0.5]
const XY_REFINE_DEGREES = [-20.0, -8.0, 8.0, 20.0]
const XY_REFINE_SCALES = [0.7, 1.3]

enum Kind { XY, EIGHT_WAY, SLIDER, COUNT, CHECK, OPTION, BLOCK_HEIGHT, FIXED }

var fighter = null
var _host = null         # lives in the sandbox viewport; freed with it
var _entries = {}        # state name -> {node, state, widgets: [{kind, node, name}]}
var _extra_node = null   # our own PlayerExtra for this fighter
# Per-turn caches (cleared in begin_turn). The character's extras only depend on the
# selected move, and update_selected_move can be costly: Cowboy's prints a debug line
# every call, which ran to thousands of lines per turn when called per candidate.
var _char_extra_cache = {} # state name -> character extras Dictionary
var _can_feint_cache = {}  # state name -> PlayerExtra.can_feint with that move selected

func setup(fighter_, sandbox):
	fighter = fighter_
	name = "MoveCatalog%d" % fighter.id
	# Widgets must count as visible (8Way reports Neutral when invisible), so the host
	# stays visible, inside the sandbox viewport that never renders or takes input.
	_host = Control.new()
	_host.name = "MoveCatalogHost%d" % fighter.id
	_host.mouse_filter = Control.MOUSE_FILTER_IGNORE
	sandbox.add_child(_host)
	var seen = {}
	for category in fighter.action_cancels:
		for state in fighter.action_cancels[category]:
			if not state.show_in_menu or seen.has(state.name):
				continue
			seen[state.name] = true
			if state.data_ui_scene:
				_entries[state.name] = _build_entry(state)
	if fighter.get("player_extra_params_scene"):
		_extra_node = fighter.player_extra_params_scene.instance()
		_extra_node.set_fighter(fighter)
		_host.add_child(_extra_node)

# A move found later, outside action_cancels (a mod's own panel button, see
# Controller.legal_actions): give it a data entry like the rest.
func add_move(state):
	if state.data_ui_scene and not _entries.has(state.name):
		_entries[state.name] = _build_entry(state)

func has_data(state_name) -> bool:
	return _entries.has(state_name)

# Call at the start of every turn, before generating candidates. Mirrors what
# ActionButtons.activate() does to the real panel's extras each turn: without the
# reset, the character's extra toggles (Cowboy's Draw/Hindsight/shift/detonate,
# Ninja's bomb/pull/release, ...) keep their scene defaults and get submitted with
# every move.
func begin_turn():
	_char_extra_cache.clear()
	_can_feint_cache.clear()
	if _extra_node == null:
		return
	_extra_node.hide()
	if not fighter.busy_interrupt:
		_extra_node.show()
		_extra_node.show_options()
	_extra_node.reset()

# --- Public API ---------------------------------------------------------------

# Coarse data variants for a move: Array of {data, combo}. `combo` records the widget
# values that produced the data, so neighbors() can perturb it. Moves without a data
# UI return [{data: null, combo: []}].
func coarse(state_name, reverse = false) -> Array:
	var entry = _entries.get(state_name)
	if entry == null:
		return [{"data": null, "combo": []}]
	_prepare(entry, reverse)
	var lists = []
	for widget in entry.widgets:
		lists.append(_coarse_values(widget))
	return _realize(entry, _combine(lists), MAX_VARIANTS)

# Small perturbations of one candidate's data, one widget at a time.
func neighbors(state_name, combo: Array, reverse = false) -> Array:
	var entry = _entries.get(state_name)
	if entry == null or combo.empty():
		return []
	_prepare(entry, reverse)
	var combos = []
	for i in range(entry.widgets.size()):
		for value in _refine_values(entry.widgets[i], combo[i]):
			var c = combo.duplicate()
			c[i] = value
			combos.append(c)
	return _realize(entry, combos)

# Variants of one candidate's data with every aim (XY) widget pointed along each of
# `directions` (screen space), keeping the aim's length. The widget clamps as usual.
# Returns [] if the move has no aim widget.
func aim_variants(state_name, combo: Array, directions: Array, reverse = false) -> Array:
	var entry = _entries.get(state_name)
	if entry == null or combo.empty() or directions.empty() or not has_aim(state_name):
		return []
	_prepare(entry, reverse)
	var combos = []
	for d in directions:
		if d.length() < 0.001:
			continue
		var c = combo.duplicate()
		for i in range(entry.widgets.size()):
			var w = entry.widgets[i]
			if w.kind != Kind.XY:
				continue
			var length = c[i].length() if c[i] is Vector2 and c[i].length() > 0.001 else w.node.panel_radius
			c[i] = d.normalized() * length
		combos.append(c)
	return _realize(entry, combos)

# True if the move's data has an aim (XY) widget.
func has_aim(state_name) -> bool:
	var entry = _entries.get(state_name)
	if entry == null:
		return false
	for w in entry.widgets:
		if w.kind == Kind.XY:
			return true
	return false

# Parry data for specific timings: timings = [{count, low}], e.g. from simulating the
# opponent's likely attacks. Widgets are found by the names the game's parry UI uses.
func parry_variants(state_name, timings: Array) -> Array:
	var entry = _entries.get(state_name)
	if entry == null:
		return []
	_prepare(entry, false)
	var count_i = -1
	var height_i = -1
	for i in range(entry.widgets.size()):
		var w = entry.widgets[i]
		if w.kind == Kind.COUNT and w.name == "Melee Parry Timing":
			count_i = i
		elif w.kind == Kind.BLOCK_HEIGHT:
			height_i = i
	if count_i < 0:
		return []
	var base = []
	for w in entry.widgets:
		base.append(_coarse_values(w)[0])
	var combos = []
	for timing in timings:
		var c = base.duplicate()
		var slider = entry.widgets[count_i].node.get_node("HSlider")
		c[count_i] = int(clamp(timing.count, slider.min_value, slider.max_value))
		if height_i >= 0:
			c[height_i] = not timing.get("low", false)
		combos.append(c)
	return _realize(entry, combos)

# The extra dictionary submitted with a move (DI, reverse, feint, prediction, plus the
# character's own extras from our private PlayerExtra).
func extra_for(state_name, reverse = false, feint = false, di = null) -> Dictionary:
	var extra = {
		"DI": di if di != null else {"x": 0, "y": 0},
		"reverse": reverse,
		"feint": feint,
		"prediction": -1,
	}
	if _extra_node:
		extra.merge(_char_extras(state_name))
	return extra

func can_feint(state_name) -> bool:
	var state = fighter.state_machine.get_state(state_name)
	if state == null or not state.can_feint():
		return false
	if _extra_node == null:
		return true
	if not _can_feint_cache.has(state_name):
		_select_move(state_name)
	return _can_feint_cache[state_name] # the PlayerExtra's own can_feint for this move

func _char_extras(state_name) -> Dictionary:
	if not _char_extra_cache.has(state_name):
		_select_move(state_name)
	return _char_extra_cache[state_name].duplicate(true)

# Selects a move on our PlayerExtra once per turn and caches what depends on it.
func _select_move(state_name):
	var state = fighter.state_machine.get_state(state_name)
	if state:
		_extra_node.update_selected_move(state)
	_char_extra_cache[state_name] = _extra_node.get_extra()
	_can_feint_cache[state_name] = _extra_node.can_feint

func can_reverse(state_name) -> bool:
	var state = fighter.state_machine.get_state(state_name)
	return state != null and state.reversible and state.flip_allowed()

# --- Internals ------------------------------------------------------------------

class StubPanel:
	extends Reference
	var current_button = null
	var opponent_action_buttons = null

func _build_entry(state):
	var node = state.data_ui_scene.instance()
	# Data UIs may read the panel (the parry UI reads the opponent's *selected* move
	# to preset its timing). Give them an empty stand-in so nothing leaks.
	var stub = StubPanel.new()
	stub.opponent_action_buttons = StubPanel.new()
	node.action_buttons = stub
	node.state = state
	node.fighter = fighter
	_host.add_child(node)
	node.init()
	return {"node": node, "state": state, "widgets": _find_widgets(node)}

func _find_widgets(node) -> Array:
	var widgets = []
	for child in node.get_children():
		if not child.has_method("get_data"):
			continue
		widgets.append({"kind": _classify(child), "node": child, "name": child.name})
	return widgets

func _classify(w) -> int:
	if w is XYPlot:
		return Kind.XY
	if w.has_method("set_dir") and w.get("DIRS") != null:
		return Kind.EIGHT_WAY
	if w.has_method("set_height"):
		return Kind.BLOCK_HEIGHT
	if w.get("min_value") != null and w.has_node("Direction"):
		return Kind.SLIDER
	if w.get("min_value") != null and w.has_node("HSlider"):
		return Kind.COUNT
	if w is CheckButton:
		return Kind.CHECK
	if w is OptionButton:
		return Kind.OPTION
	return Kind.FIXED

# Mirrors what the UI does before a move's data is read: facing toward the opponent
# (flipped when reversed), then the data node's own per-turn update.
func _prepare(entry, reverse):
	var facing = fighter.get_opponent_dir()
	if facing == 0:
		facing = fighter.get_facing_int()
	if reverse:
		facing = -facing
	entry.node.set_facing(facing)
	entry.node.fighter_update()

func _coarse_values(w) -> Array:
	match w.kind:
		Kind.XY:
			var plot = w.node
			var r = plot.panel_radius
			var points = []
			var to_opp = _to_opponent()
			var magnitudes = [1.0] if plot.always_max else XY_MAGNITUDES
			for m in magnitudes:
				points.append(to_opp * r * m)
			for i in XY_COARSE_ORDER:
				points.append(Vector2.RIGHT.rotated(TAU * i / 8.0) * r)
			return points
		Kind.EIGHT_WAY:
			var dirs = []
			for d in w.node.DIRS:
				if w.node.get(d):
					dirs.append(d)
			return dirs if not dirs.empty() else ["Neutral"]
		Kind.SLIDER:
			var s = w.node.get_node("Direction")
			return _unique([s.min_value, (s.min_value + s.max_value) / 2.0, s.max_value])
		Kind.COUNT:
			var s = w.node.get_node("HSlider")
			var lo = int(s.min_value)
			var hi = int(s.max_value)
			if hi - lo <= 4:
				return range(lo, hi + 1)
			return _unique([lo, (lo + hi) / 2, hi])
		Kind.CHECK:
			return [w.node.pressed, not w.node.pressed]
		Kind.OPTION:
			var items = []
			for i in range(w.node.get_item_count()):
				if not w.node.is_item_disabled(i):
					items.append(i)
			return items if not items.empty() else [w.node.selected]
		Kind.BLOCK_HEIGHT:
			return [true, false]
	return [null]

func _refine_values(w, value) -> Array:
	match w.kind:
		Kind.XY:
			var out = []
			for deg in XY_REFINE_DEGREES:
				out.append(value.rotated(deg2rad(deg)))
			if not w.node.always_max:
				for s in XY_REFINE_SCALES:
					out.append(value * s)
			return out
		Kind.SLIDER:
			var s = w.node.get_node("Direction")
			var step = max((s.max_value - s.min_value) / 8.0, s.step)
			return [clamp(value - step, s.min_value, s.max_value), clamp(value + step, s.min_value, s.max_value)]
		Kind.COUNT:
			var s = w.node.get_node("HSlider")
			return [int(clamp(value - 1, s.min_value, s.max_value)), int(clamp(value + 1, s.min_value, s.max_value))]
	return []

func _apply(w, value):
	match w.kind:
		Kind.XY:
			# Game 1.11.1 cut update_value to two arguments; the three-argument call failed
			# silently and left every aim at its default. (1.10 has no _update_value_impl.)
			if w.node.has_method("_update_value_impl"):
				w.node._update_value_impl(value, false, true)
			else:
				w.node.update_value(value, false, true)
		Kind.EIGHT_WAY:
			w.node.set_dir(value, true)
		Kind.SLIDER:
			w.node.get_node("Direction").value = value
		Kind.COUNT:
			w.node.get_node("HSlider").value = value
		Kind.CHECK:
			w.node.pressed = value
		Kind.OPTION:
			w.node.select(value)
		Kind.BLOCK_HEIGHT:
			w.node.set_height(value)

# One-at-a-time combinations: the base (first value of every widget), then every
# widget's second value with the rest at base, then every widget's third, and so on.
# In turn rather than widget by widget, so the cap in coarse() keeps some of each:
# widget by widget, an aim plot (10 values) used the cap up, and Quick Slash's attack
# choice or Chainsaw's end point behind it was never varied.
func _combine(lists: Array) -> Array:
	var base = []
	var longest = 0
	for values in lists:
		base.append(values[0])
		longest = int(max(longest, values.size()))
	var combos = [base]
	for j in range(1, longest):
		for i in range(lists.size()):
			if j < lists[i].size():
				var c = base.duplicate()
				c[i] = lists[i][j]
				combos.append(c)
	return combos

# Applies each combo to the widgets and reads the node's data; drops duplicates
# (clamping often maps different inputs to the same data). Stops at `limit` distinct
# results (0 = no limit).
func _realize(entry, combos: Array, limit = 0) -> Array:
	var out = []
	var seen = {}
	for combo in combos:
		for i in range(entry.widgets.size()):
			_apply(entry.widgets[i], combo[i])
		var data = entry.node.get_data()
		var key = var2str(data)
		if seen.has(key):
			continue
		seen[key] = true
		out.append({"data": _dup(data), "combo": combo})
		if limit > 0 and out.size() >= limit:
			break
	return out

func _to_opponent() -> Vector2:
	var me = fighter.get_pos()
	var them = fighter.opponent.get_pos()
	var v = Vector2(float(them.x) - float(me.x), float(them.y) - float(me.y))
	return v.normalized() if v.length() > 0.001 else Vector2(fighter.get_opponent_dir(), 0)

static func _unique(values: Array) -> Array:
	var out = []
	for v in values:
		if not v in out:
			out.append(v)
	return out

static func _dup(v):
	return v.duplicate(true) if v is Array or v is Dictionary else v
