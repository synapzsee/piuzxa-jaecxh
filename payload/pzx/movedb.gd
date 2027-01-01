extends Reference
# Runtime move database — the agent's "move knowledge".
#
# Every fighter's action set is discovered live from `action_cancels`
# (populated by BaseChar at match setup from state_machine children grouped
# by `interrupt_from` categories), plus each state's metadata AND its hitbox
# geometry. Results are cached per (game version, character, schema) in
# user://pzx/movedb.json so repeat matches don't rescan. New characters/moves
# added by the game or by other mods show up automatically on the next match —
# nothing about any specific character is hardcoded here.
#
# The extracted properties are what make the agent general-purpose: instead of
# guessing a move's role from its name, we read the game's own data for it —
#   type / air_type      the real ActionType enum + grounded/aerial requirement
#   damage               max hitbox damage (the move's actual reward)
#   startup              earliest damaging hitbox frame (how fast it comes out)
#   active               longest active window (how long it stays dangerous)
#   reach                horizontal extent of the hitbox (can it even connect?)
#   knockback            launch power (spacing / KO potential)
#   plus_frames          frame advantage on hit
#   hitstun              how long the victim is locked
#   projectile           spawns a ranged object
#   grab / guard_break   special hit properties
#   super_level          meter cost
#   anim_length          total move length (recovery proxy)
#   force_speed          self-propelled travel distance
#
# All optional fields go through _field() (Object.get with a default), the safe
# access pattern across game versions and mod characters.

const TAG := "PZX"
const CACHE_PATH := "user://pzx/movedb.json"
const CACHE_DIR := "user://pzx"
# Bump when the action-dict shape or derived values change so stale caches are
# not reused. (s4: reach uses the true forward far-edge. s5: hitbox scan now
# keys off `hitbox_type` so body hurtboxes no longer pollute the attack stats.)
const SCHEMA := 6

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
	return game_version + "|" + char_name(fighter) + "|s" + str(SCHEMA)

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
			actions.append(_describe_state(state, category))
	return actions

# Build one move record from a CharacterState node, reading its hitbox children
# and the state's own metadata. Everything here is read from the game's data, so
# mod/custom characters are described with the same depth as the base roster.
func _describe_state(state, category: String) -> Dictionary:
	var hb := _hitbox_stats(state)
	var a := {
		"name": String(_field(state, "name", "")),
		"title": String(_field(state, "title", "")),
		"category": String(category),
		"has_data_ui": _field(state, "data_ui_scene", null) != null,
		"reversible": bool(_field(state, "reversible", false)),
		# Real gameplay classification (ActionType enum), not name guesses.
		"type": int(_field(state, "type", 0)),
		"air_type": int(_field(state, "air_type", 0)),
		"super_level": int(_field(state, "super_level_", 0)),
		"anim_length": int(_field(state, "anim_length", 1)),
		"has_hitboxes": bool(_field(state, "has_hitboxes", false)),
		"is_grab": bool(_field(state, "is_grab", false)),
		"is_guard_break": bool(_field(state, "is_guard_break", false)),
		# Defense-state identity (s6): brace/counter type, push-block, reblock.
		"counter_type": int(_field(state, "counter_type", -1)),
		"is_brace": bool(_field(state, "is_brace", false)) or _field(state, "counter_type", null) != null,
		"push_block": bool(_field(state, "push", false)),
		"reblock": bool(_field(state, "reblock", false)),
		"projectile": _field(state, "projectile_scene", null) != null,
		"force_speed": _fixed_to_f(_field(state, "force_speed", "0.0")),
		"enter_force_speed": _fixed_to_f(_field(state, "enter_force_speed", "0.0")),
		# State-level tactical flags.
		"combo_only": bool(_field(state, "combo_only", false)),
		"neutral_only": bool(_field(state, "neutral_only", false)),
		"beats_backdash": bool(_field(state, "beats_backdash", false)),
		"super_effect": bool(_field(state, "super_effect_", false)) or int(_field(state, "super_level_", 0)) > 0,
		"initiative_effect": bool(_field(state, "initiative_effect", false)),
		"change_stance_to": String(_field(state, "change_stance_to", "")),
		"fallback_state": String(_field(state, "fallback_state", "")),
		"interruptible_on_opponent_turn": bool(_field(state, "interruptible_on_opponent_turn", false)),
		"can_feint": bool(_field(state, "can_feint_if_possible", false)),
		# More state-level frame/behaviour data.
		"iasa_at": int(_field(state, "iasa_at", -1)),
		"backdash_iasa": bool(_field(state, "backdash_iasa", false)),
		"no_collision": int(_field(state, "no_collision_start_frame", -1)) >= 0 or int(_field(state, "no_collision_end_frame", -1)) >= 0,
		"land_cancel": bool(_field(state, "land_cancel", false)),
		"endless": bool(_field(state, "endless", false)),
		"hold_restart": String(_field(state, "hold_restart", "")),
		"next_state_on_hold": bool(_field(state, "next_state_on_hold", false)),
		"burst_cancellable": bool(_field(state, "burst_cancellable", false)),
		"burstable": bool(_field(state, "burstable", false)),
		"instant_cancellable": bool(_field(state, "instant_cancellable", false)),
		"force_feintable": bool(_field(state, "force_feintable", false)),
		"can_be_counterhit": bool(_field(state, "can_be_counterhit", true)),
		"ticks_per_frame": int(_field(state, "ticks_per_frame", 1)),
		# Hitbox-derived combat stats.
		"damage": int(hb.get("damage", 0)),
		"startup": int(hb.get("startup", 0)),
		"active": int(hb.get("active", 0)),
		"reach": int(hb.get("reach", 0)),
		"knockback": hb.get("knockback", 0.0),
		"plus_frames": int(hb.get("plus", 0)),
		"hitstun": int(hb.get("hitstun", 0)),
		"hitbox_count": int(hb.get("hitbox_count", 0)),
		"multi_hit": bool(hb.get("multi_hit", false)),
		"followup": bool(hb.get("followup", false)),
		"knockdown": bool(hb.get("knockdown", false)),
		"wall_slam": bool(hb.get("wall_slam", false)),
		"launch": bool(hb.get("launch", false)),
		"hits_projectiles": bool(hb.get("hits_projectiles", false)),
		"coverage_air": bool(hb.get("coverage_air", false)),
		"coverage_ground": bool(hb.get("coverage_ground", false)),
		"coverage_stand": bool(hb.get("coverage_stand", false)),
		"parriable": bool(hb.get("parriable", false)),
		"cancellable": bool(hb.get("cancellable", false)),
		"hit_height": int(hb.get("hit_height", 1)),
		"can_clash": bool(hb.get("can_clash", false)),
		"beats_grab": bool(hb.get("beats_grab", false)),
		"hits_otg": bool(hb.get("hits_otg", false)),
		"ignore_armor": bool(hb.get("ignore_armor", false)),
		"can_counter_hit": bool(hb.get("can_counter_hit", false)),
		"hitlag": int(hb.get("hitlag", 0)),
		"is_swept": bool(hb.get("is_swept", false)),
	}
	return a

# Scan a state's Hitbox children for damage/frame/geometry/stats. Hitboxes are
# scene children, present whether or not the state has been initialised. This
# is the "detect everything" pass: beyond damage/startup/reach it also reads the
# more hidden properties the styles and scoring care about — multi-hit loops,
# combo follow-ups, knockdown / wall-slam, launches, projectile interaction,
# coverage (vs grounded/aerial/standing), parriable / cancellable, and height.
func _hitbox_stats(state) -> Dictionary:
	var out := {
		"damage": 0, "startup": 999999, "active": 0, "reach": 0,
		"knockback": 0.0, "plus": 0, "hitstun": 0,
		"hitbox_count": 0, "multi_hit": false, "followup": false,
		"knockdown": false, "wall_slam": false, "launch": false,
		"hits_projectiles": false, "coverage_air": false,
		"coverage_ground": false, "coverage_stand": false,
		"parriable": false, "cancellable": false, "hit_height": 1,
		"can_clash": false, "beats_grab": false, "hits_otg": false,
		"ignore_armor": false, "can_counter_hit": false, "hitlag": 0,
		"is_swept": false,
	}
	var children = state.get_children()
	var seen_damage_box := false
	for child in children:
		if child == null or typeof(child) != TYPE_OBJECT:
			continue
		# Duck-type a REAL Hitbox via a property only the Hitbox class defines
		# (`hitbox_type`). HurtboxState and LimbHurtbox also extend CollisionBox
		# and carry active_ticks/x/y/width, so keying off those folded the
		# fighter's own body hurtboxes into the attack stats — which is what made
		# reach read too large and inconsistent. SweptHitbox extends Hitbox, so
		# it is correctly included here.
		if child.get("hitbox_type") == null:
			continue
		var dmg := int(_field(child, "damage", 0))
		var start := int(_field(child, "start_tick", 0))
		var act := int(_field(child, "active_ticks", 0))
		var w := int(_field(child, "width", 0))
		var x := int(_field(child, "x", 0))
		var hb_type := int(_field(child, "hitbox_type", 0))
		# HitboxType.Detect (6) is a sensor, not a damaging box.
		var is_danger := hb_type != 6
		if is_danger:
			out.hitbox_count = int(out.hitbox_count) + 1
			if dmg > int(out.damage):
				out.damage = dmg
				seen_damage_box = true
			if start >= 0 and start < int(out.startup):
				out.startup = start
			if act > int(out.active):
				out.active = act
			# Forward reach = the far edge of the hitbox from the fighter's
			# centre (x is the forward offset, width the half-width). Using the
			# true far edge instead of the maximum extent avoids over-reporting
			# reach for boxes that sit off-centre or behind the fighter — which
			# is what made some (mod) hitboxes read a little larger than they
			# actually play.
			var reach := x + w
			if reach < 0:
				reach = 0
			if reach > int(out.reach):
				out.reach = reach
			var kb := _fixed_to_f(_field(child, "knockback", "0.0"))
			if kb > float(out.knockback):
				out.knockback = kb
			var pf := int(_field(child, "plus_frames", 0))
			if pf > int(out.plus):
				out.plus = pf
			var hs := int(_field(child, "hitstun_ticks", 0))
			if hs > int(out.hitstun):
				out.hitstun = hs
			# Hidden / secondary properties.
			if bool(_field(child, "looping", false)):
				out.multi_hit = true
			if String(_field(child, "followup_state", "")) != "":
				out.followup = true
			if bool(_field(child, "knockdown", false)) or bool(_field(child, "hard_knockdown", false)):
				out.knockdown = true
			if bool(_field(child, "wall_slam", false)):
				out.wall_slam = true
			# Knockback dir_y is a fixed-point string; negative = launched upward.
			if _fixed_to_f(_field(child, "dir_y", "0.0")) < 0.0:
				out.launch = true
			if bool(_field(child, "hits_projectiles", false)):
				out.hits_projectiles = true
			if bool(_field(child, "hits_vs_aerial", false)):
				out.coverage_air = true
			if bool(_field(child, "hits_vs_grounded", false)):
				out.coverage_ground = true
			if bool(_field(child, "hits_vs_standing", false)):
				out.coverage_stand = true
			if bool(_field(child, "parriable", false)):
				out.parriable = true
			if bool(_field(child, "cancellable", false)):
				out.cancellable = true
			var hh := int(_field(child, "hit_height", 1))
			if hh < int(out.hit_height):
				out.hit_height = hh
			# Extra combat properties.
			if bool(_field(child, "can_clash", false)):
				out.can_clash = true
			if bool(_field(child, "beats_grab", false)):
				out.beats_grab = true
			if bool(_field(child, "hits_otg", false)):
				out.hits_otg = true
			if bool(_field(child, "ignore_armor", false)):
				out.ignore_armor = true
			if bool(_field(child, "can_counter_hit", false)):
				out.can_counter_hit = true
			var hl := int(_field(child, "victim_hitlag", _field(child, "hitlag_ticks", 0)))
			if hl > int(out.hitlag):
				out.hitlag = hl
			if bool(child.get("IS_SWEPT") == true):
				out.is_swept = true
	if int(out.startup) == 999999:
		out.startup = 0 if seen_damage_box else -1
	if int(out.hitbox_count) > 1:
		out.multi_hit = true
	return out

# The game stores many numeric tunables as fixed-point strings ("10.0").
func _fixed_to_f(v) -> float:
	if v == null:
		return 0.0
	if typeof(v) == TYPE_STRING:
		return float(String(v))
	return float(v)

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