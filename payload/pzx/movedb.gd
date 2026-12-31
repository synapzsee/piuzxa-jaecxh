extends Reference
# Runtime move database.
#
# Every fighter's action set is discovered live from `action_cancels`
# (populated by BaseChar at match setup from state_machine children grouped
# by `interrupt_from` categories), plus each state's metadata. Results are
# cached per (game version, character) in user://pzx/movedb.json so repeat
# matches don't rescan. New characters/moves added by the game or by other
# mods show up automatically on the next match — nothing is hardcoded here.
#
# All optional fields go through _field() (Object.get with a default), which
# is the safe access pattern across game versions.

const TAG := "PZX"
const CACHE_PATH := "user://pzx/movedb.json"
const CACHE_DIR := "user://pzx"

var cache := {}          # key -> {"actions": Array, "ts": int}
var loaded := false

func load_cache():
	if loaded:
		return
	loaded = true
	cache = {}
	var f = File.new()
	if f.file_exists(CACHE_PATH):
		if f.open(CACHE_PATH, File.READ) == OK:
			var parsed = JSON.parse(f.get_as_text())
			f.close()
			if parsed.error == OK and typeof(parsed.result) == TYPE_DICTIONARY:
				cache = parsed.result

func save_cache():
	var d = Directory.new()
	if not d.dir_exists(CACHE_DIR):
		d.make_dir_recursive(CACHE_DIR)
	var f = File.new()
	if f.open(CACHE_PATH, File.WRITE) == OK:
		f.store_string(JSON.print(cache, "  "))
		f.close()

func char_name(fighter) -> String:
	# Map the fighter's scene filename back to the roster name via the game's
	# own Global.name_paths (scene basenames differ from roster names, e.g.
	# NinjaGuy.tscn -> "Ninja"). Mod characters use the "mod__Name" convention.
	var path := ""
	if fighter != null:
		path = String(fighter.filename)
	var root = Engine.get_main_loop()
	if root != null and typeof(root) == TYPE_OBJECT:
		var gl = root.get_node_or_null("/root/Global")
		if gl != null:
			var np = gl.get("name_paths")
			if typeof(np) == TYPE_DICTIONARY and path != "":
				for key in np:
					var target = String(np[key])
					if target != "" and path.ends_with(target.get_file()):
						return String(key)
	# Fallback: basename, applying the mod naming convention.
	var display = path.get_file().get_basename()
	if display == "" and fighter != null:
		display = String(fighter.name)
	if "__" in display:
		display = display.split("__")[1]
	return display if display != "" else "?"

func cache_key(fighter, game_version: String) -> String:
	return game_version + "|" + char_name(fighter)

func actions_for(fighter, game_version: String) -> Array:
	load_cache()
	var key := cache_key(fighter, game_version)
	if cache.has(key):
		var entry = cache[key]
		if typeof(entry) == TYPE_DICTIONARY and entry.has("actions"):
			return entry["actions"]
	var actions := _scan(fighter)
	cache[key] = {"actions": actions, "ts": OS.get_ticks_msec()}
	save_cache()
	return actions

func _scan(fighter) -> Array:
	var actions := []
	if fighter == null:
		return actions
	var ac = fighter.get("action_cancels")
	if typeof(ac) != TYPE_DICTIONARY:
		return actions
	for category in ac:
		var list = ac[category]
		if typeof(list) != TYPE_ARRAY:
			continue
		for state in list:
			if state == null or typeof(state) != TYPE_OBJECT:
				continue
			if not bool(_field(state, "show_in_menu", true)):
				continue
			var a := {
				"name": String(_field(state, "name", "")),
				"title": String(_field(state, "title", "")),
				"category": String(category),
				"has_data_ui": _field(state, "data_ui_scene", null) != null,
				"reversible": bool(_field(state, "reversible", false)),
				"timings": String(_field(state, "animation_timings", "")),
				"ticks_per_frame": int(_field(state, "ticks_per_frame", 1)),
			}
			actions.append(a)
	return actions

func describe(fighter, game_version: String) -> String:
	var actions := actions_for(fighter, game_version)
	var by_cat := {}
	for a in actions:
		var cat_key = String(a.category)
		if not by_cat.has(cat_key):
			by_cat[cat_key] = []
		by_cat[cat_key].append(String(a.name))
	var parts := []
	for cat in by_cat:
		parts.append(str(cat) + ": " + str(by_cat[cat].size()))
	return char_name(fighter) + " (" + str(actions.size()) + " moves) [" + ", ".join(parts) + "]"

func invalidate():
	cache = {}
	save_cache()

func _field(obj, name: String, dflt):
	if obj == null or typeof(obj) != TYPE_OBJECT:
		return dflt
	var v = obj.get(name)
	if v == null:
		return dflt
	return v
