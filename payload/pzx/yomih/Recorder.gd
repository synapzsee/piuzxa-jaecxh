# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Node

# Writes the match review file (core/MatchLog.gd) for every live match this player plays:
# against the AI, and since v0.3.2 also human against human, local or online, so a model
# can learn from how people play. Read-only: it never touches the game, so it's safe
# online. Added to the Game by GameHooksExt, which forwards the game's hooks here.
#
# Per turn (written once the turn has played, from when the first fighter locked in):
# HP, super bars, distance, both fighters' full state (MatchLog's header lists it), the
# objects in play, and each fighter's lock-in with its data, extras, time to decide and
# the moves its panel offered (what it could have picked instead).

const Log = preload("res://pzx/yomih/Log.gd")
const Settings = preload("res://pzx/yomih/Settings.gd")
const MatchLog = preload("res://pzx/yomih/MatchLog.gd")
const OpponentModel = preload("res://pzx/yomih/OpponentModel.gd")
const Simulator = preload("res://pzx/yomih/Simulator.gd")
const ModMain = preload("res://pzx/yomih/ModMain.gd")
const Uploader = preload("res://pzx/yomih/Uploader.gd")
const LAB_META = "yomih_ai_lab"
# Not logged: last turn's input (the turn line's "moves" already has it) and the cosmetic
# style-aura timers. Together a fifth of a turn line.
const SKIP_VARS = ["last_input"]

var game = null
var match_log = null      # null = off (setting, lab run, replay)
var share_reports = false # "Send match reports" at match start (the menu is gone when leaving)
var terms_source = null   # the AI's Controller (turn_terms()), or null without the AI
var _pending_turn = {}
var _pending_moves = {}   # fighter id -> [action, category, situation, data, extra, ms, legal]
var _last_vars = {}       # key -> state variables as last written (deltas; fighters 1/2, objects by name)
var _clock_tick = -1      # the tick the game last stopped on, and since when
var _clock_usec = 0

# start: what the caller adds to the "start" line (the AI's levels, or the mode).
func open(game_, match_data, start: Dictionary):
	game = game_
	name = "YomihAIRecorder"
	share_reports = Settings.menu_available() and Settings.get_bool("share_reports")
	if ReplayManager.playback:
		match_log = MatchLog.resume() # undo: keep writing to the match's open file
		return
	if not Settings.get_bool("match_log"):
		return
	if Engine.has_meta(LAB_META) and is_instance_valid(Engine.get_meta(LAB_META)) and not Settings.get_bool("lab_match_log"):
		return
	# The match's settings (stage width, gravity, clashing, ...): numbers and switches
	# only, so no player or file names can come along.
	var rules = {}
	for key in match_data:
		if typeof(match_data[key]) in [TYPE_BOOL, TYPE_INT, TYPE_REAL]:
			rules[str(key)] = match_data[key]
	var hotfix = Global.get("HOTFIX") # " hotfix 1"; older games have none
	var line = {"e": "start", "v": ModMain.VERSION, "game_v": str(Global.VERSION) + (str(hotfix) if hotfix != null else ""), "time": Time.get_datetime_string_from_system(),
		"chars": [MatchLog.char_name(match_data, 1), MatchLog.char_name(match_data, 2)],
		"mods": [MatchLog.char_mod(game.p1), MatchLog.char_mod(game.p2)], "match": rules}
	for key in start:
		line[key] = start[key]
	match_log = MatchLog.new(line)

func _blocked():
	return match_log == null or ReplayManager.playback or ReplayManager.resimulating or game.game_finished

func _process(_delta):
	if is_instance_valid(game) and not ReplayManager.playback and game.current_tick != _clock_tick:
		_clock_tick = game.current_tick
		_clock_usec = OS.get_ticks_usec()

func on_player_acted(player, action):
	if _blocked() or action == "Undo":
		return
	if _pending_turn.empty():
		var a = game.p1.get_pos()
		var b = game.p2.get_pos()
		_pending_turn = {"t": game.current_tick, "hp": [game.p1.hp, game.p2.hp],
			"bars": [game.p1.supers_available, game.p2.supers_available],
			"dist": int(Vector2(float(a.x) - float(b.x), float(a.y) - float(b.y)).length()),
			"fighters": [_fighter_log(game.p1), _fighter_log(game.p2)], "objects": _objects_log()}
		if terms_source != null:
			_pending_turn["terms"] = terms_source.turn_terms()
		if match_log.played.has(game.current_tick):
			_pending_turn["retry"] = true # after an undo: they've seen how this turn went
	_pending_moves[str(player.id)] = [action, OpponentModel.category(game, player, action, player.queued_extra),
		OpponentModel.bucket(game, player), MatchLog.plain(player.queued_data), MatchLog.plain(player.queued_extra),
		int((OS.get_ticks_usec() - _clock_usec) / 1000) if _clock_tick == game.current_tick else -1,
		_offered(player.id)]

func on_live_post_tick():
	if _pending_turn.empty() or match_log == null:
		return
	var turn = _pending_turn
	turn["e"] = "turn"
	turn["moves"] = _pending_moves
	for t in match_log.played.keys():
		if t > turn.t:
			match_log.played.erase(t) # an undo's abandoned line
	match_log.played[turn.t] = true
	match_log.write(turn)
	_pending_turn = {}
	_pending_moves = {}

func on_undo():
	_pending_turn = {}
	_pending_moves = {}
	if match_log:
		match_log.write({"e": "undo", "t": game.current_tick})

func on_game_ended(winner):
	if match_log == null or ReplayManager.playback:
		return
	match_log.finish({"e": "end", "t": game.current_tick, "winner": winner if winner else 0,
		"hp": [game.p1.hp, game.p2.hp], "forfeit": bool(game.forfeit)})
	Uploader.send(get_tree(), "match", [match_log.path, Log.PATH])

# Left mid-match (menu, restart): send what was played, once we're actually freed. Not
# on leaving the tree: some character mods take the game node out and put it back at
# the start of a match, and doing it there sent a report 1 s in and stopped recording,
# so full matches (18+ in v0.2.0 reports, up to 45 min) arrived as one-line "left early"
# files. An undo or replay also frees us, but the game sets playback first; a finished
# match was sent at its end. Quitting the game from a match tries too, but the game
# closes before the upload can finish.
func _notification(what):
	if what != NOTIFICATION_PREDELETE:
		return
	if match_log == null or match_log.finished or ReplayManager.playback:
		return
	match_log.finished = true # no more writes, and never sent twice
	Log.info("Left mid-match") # the report's ai.log then shows how long the match ran (log-worker)
	Uploader.send(Engine.get_main_loop(), "match", [match_log.path, Log.PATH], share_reports)

# The moves fighter `id`'s panel showed this turn: the choice they made it from. Read
# from the panel (the game's own list), so mods' extra buttons count too.
func _offered(id) -> Array:
	var out = []
	var panel = Network.action_button_panels.get(id)
	if is_instance_valid(panel):
		for button in panel.buttons:
			if is_instance_valid(button) and button.visible and button.get("disabled") != true:
				out.append(button.action_name)
	return out

# A fighter at turn start: position, velocity, state, and the game's state variables
# (HP trail, meter, bursts, free cancels, air options, DI, combo and penalty state, and
# whatever mods add). Variables are written in full the first time (and after an undo,
# which builds a new Recorder), then only those that changed: a reader applies them in
# file order.
func _fighter_log(f) -> Dictionary:
	var state = f.current_state()
	var out = {"pos": MatchLog.plain(f.get_pos()), "vel": MatchLog.plain(f.get_vel()), "facing": f.get_facing_int(),
		"state": state.state_name, "state_tick": state.current_tick, "frames_left": Simulator._frames_left(f),
		"grounded": f.is_grounded(), "hurt": f.is_in_hurt_state(), "stance": MatchLog.plain(f.get("stance"))}
	_add_vars(out, f, f.id)
	return out

# Projectiles and other objects in play at turn start, with their state variables like
# a fighter's (deltas per object name).
func _objects_log() -> Array:
	var out = []
	for obj in game.objects:
		if is_instance_valid(obj) and not obj.disabled:
			var state = obj.current_state() if obj.has_method("current_state") else null
			var o = {"name": str(obj.get("obj_name")), "owner": obj.get("id"), "pos": MatchLog.plain(obj.get_pos()),
				"vel": MatchLog.plain(obj.get_vel()), "state": state.state_name if state != null else "",
				"state_tick": state.current_tick if state != null else 0}
			_add_vars(o, obj, "o" + o.name)
			out.append(o)
	return out

func _add_vars(out, obj, key):
	if not _last_vars.has(key):
		_last_vars[key] = {}
	var last = _last_vars[key]
	var changed = {}
	for name in (obj.get("state_variables") if obj.get("state_variables") is Array else []):
		if name in SKIP_VARS or "_aura" in name:
			continue
		var v = MatchLog.plain(obj.get(name))
		if not last.has(name) or var2str(last[name]) != var2str(v):
			changed[name] = v
			last[name] = v
	out["vars"] = changed
	if last.size() == changed.size():
		out["full"] = true
