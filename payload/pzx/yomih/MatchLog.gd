# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# One review file per match: user://yomih_ai/matches/<date>_<P1>_v_<P2>.jsonl, one JSON
# object per line, written as the match goes (a crash or quit keeps what was played).
# scripts/match_review.py turns it into a "why it won or lost" summary.
#
#   {"e": "start", "v", "time", "chars": [p1, p2], "mods": [char_mod(p1), char_mod(p2)], "ai": {id: {difficulty, personality, brain}}, "settings"}
#   {"e": "ai", "t", "p", "state", "busy", "legal", "move", "ms", "brain": MatrixBrain.record()}
#     brain (v0.4): "game": {rows, cols: action per row/column, M: my score row-major, x, y: solved mix %}
#                   "retry": {shown, shift, gain} on a turn retried after an undo
#   {"e": "turn", "t", "hp": [p1, p2], "bars": [p1, p2] (full super bars), "dist", "moves": {id: [action, category, situation]},
#    "terms": evaluator terms at turn start (P1's view, default weights, zeros left out), "retry": true after an undo,
#    "fighters": [p1, p2] {pos, vel, facing, state, state_tick, frames_left, grounded, hurt, stance,
#                vars: state variables that changed since the last turn line ("full": all of them)},
#    "objects": [{name, owner, pos, vel, state}]}
#   v0.4: "moves" entries carry [action, category, situation, data, extra, ms to decide];
#         "ai" events carry the AI's own "data" and "extra"; "start" carries "match" (rule settings)
#   v0.4: "ai" events carry "target" (the level's simulation target, 0/null = time-based),
#         "wait_ms" (after the opponent locked in), "setup_ms": [turn setup,
#         brain.begin] and "frames": [count, mean frame ms, mean step ms, longest frame ms,
#         longest step ms, budget ms at the end, mean physics ms, mean draw ms, mean _process ms]
#         (Controller._process); "start" settings add think_fps, vsync, refresh, target_fps;
#         "start" carries "trial" (Controller TRIAL_ARMS: the values this match drew);
#         brain "retry" adds "cats" ([their first try, ours] when the retry table was used)
#   v0.3.2: written for matches without the AI too (core/Recorder.gd). "start" adds "game_v"
#         (the game's version) and "mode": "ai", "local" (two humans, one PC) or "online"
#         ("local_id": the side this player had); "ai" is {} without the AI.
#         "moves" entries add a 7th field: the moves that fighter's panel offered.
#         "objects" entries add "state_tick" and "vars"/"full" (state variables, deltas per object name).
#         "terms" only with the AI.
#   {"e": "undo", "t"}
#   {"e": "end", "t", "winner" (0 = draw), "hp", "forfeit"}
#
# "turn" is written once the turn has played (the brain never sees it: the file is
# write-only) with the HP from when both locked in. An undo replays earlier turns: a
# reader keeps, for each tick, the events written last (see match_review.py).
#
# An undo restarts the game in playback, which builds a new Controller; the log lives
# in Engine metadata so the new one keeps writing to the same file.

const DIR = "user://yomih_ai/matches"
const KEEP = 50
const META = "yomih_ai_match_log"

var path = ""
var finished = false
var played = {}  # ticks with a turn line: a later lock-in there is a retry after an undo

# The match's open log, when the game restarted in playback (undo), else null.
static func resume():
	if Engine.has_meta(META):
		var open_log = Engine.get_meta(META)
		if open_log != null and not open_log.finished:
			return open_log
	return null

# Modded characters are named "F-<hash>__Name"; just the name.
static func char_name(match_data, id) -> String:
	if match_data.has("selected_characters") and match_data.selected_characters.has(id):
		var parts = str(match_data.selected_characters[id].get("name", "?")).split("__")
		return parts[parts.size() - 1]
	return "?"

# The mod a fighter comes from ({} for the base game's): its Workshop title and id, and
# its own folder, name and version. In-game names alone were ambiguous: "Samuela Roto"
# is the Workshop's "Samuela [Flareverse]", folder _Joker_SamaelaRoto.
static func char_mod(fighter) -> Dictionary:
	var path = str(fighter.filename)
	if not path.begins_with("res://") and fighter.get_script() != null:
		path = fighter.get_script().resource_path
	var folder = path.trim_prefix("res://").split("/")[0]
	var file = File.new()
	if file.open("res://%s/_metadata" % folder, File.READ) != OK:
		return {}
	var meta = parse_json(file.get_as_text())
	file.close()
	if not meta is Dictionary:
		return {"folder": folder}
	var out = {"folder": folder, "name": str(meta.get("friendly_name", meta.get("name", ""))), "version": str(meta.get("version", ""))}
	var zip = str(ModLoader.zips_by_name.get(meta.get("name"), ""))
	if zip != "" and file.open(zip.get_base_dir().plus_file("workshop_data.json"), File.READ) == OK:
		var data = parse_json(file.get_as_text())
		file.close()
		out["workshop_id"] = zip.get_base_dir().get_file()
		if data is Dictionary:
			out["workshop"] = str(data.get("name", ""))
	return out

func _init(start: Dictionary):
	var dir = Directory.new()
	if not dir.dir_exists(DIR):
		dir.make_dir_recursive(DIR)
	_prune(dir)
	var stamp = Time.get_datetime_string_from_system().replace(":", "-").replace("T", "_")
	var chars = start.get("chars", ["?", "?"])
	path = "%s/%s_%s_v_%s.jsonl" % [DIR, stamp, _safe(chars[0]), _safe(chars[1])]
	Engine.set_meta(META, self)
	write(start)

func write(event: Dictionary):
	if finished:
		return
	var file = File.new()
	var mode = File.READ_WRITE if file.file_exists(path) else File.WRITE
	if file.open(path, mode) != OK:
		return
	file.seek_end()
	file.store_line(JSON.print(event))
	file.close()

func finish(event: Dictionary):
	write(event)
	finished = true

# Keeps the newest KEEP - 1 files.
func _prune(dir: Directory):
	var names = _names()
	for i in range(names.size() - (KEEP - 1)):
		dir.remove(DIR + "/" + names[i])

# Path of the newest review file, or "" if there is none.
static func newest() -> String:
	var names = _names()
	return DIR + "/" + names[-1] if not names.empty() else ""

# Review file names, oldest first (names start with the date, so they sort by age).
static func _names() -> Array:
	var names = []
	var dir = Directory.new()
	if dir.open(DIR) != OK:
		return names
	dir.list_dir_begin(true, true)
	var name = dir.get_next()
	while name != "":
		if name.ends_with(".jsonl"):
			names.append(name)
		name = dir.get_next()
	dir.list_dir_end()
	names.sort()
	return names

# Any game value as plain JSON: containers recursed, objects (nodes, hitboxes) dropped,
# anything else (Vector2, fixed-point strings) as text, capped so one modded variable
# can't swamp the file. (Home-folder paths a mod's variable might hold are scrubbed when
# the file is uploaded: Uploader._scrub.)
const PLAIN_MAX = 200
static func plain(v):
	match typeof(v):
		TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_REAL:
			return v
		TYPE_STRING:
			return v.left(PLAIN_MAX)
		TYPE_OBJECT:
			return null
		TYPE_DICTIONARY:
			var out = {}
			for k in v:
				if out.size() >= 50:
					break
				out[str(k).left(60)] = plain(v[k])
			return out
		TYPE_ARRAY, TYPE_INT_ARRAY, TYPE_REAL_ARRAY, TYPE_STRING_ARRAY, TYPE_VECTOR2_ARRAY:
			var out = []
			for x in v:
				if out.size() >= 50:
					break
				out.append(plain(x))
			return out
	return str(v).left(PLAIN_MAX)

static func _safe(text) -> String:
	var out = ""
	for c in str(text):
		if (c >= "a" and c <= "z") or (c >= "A" and c <= "Z") or (c >= "0" and c <= "9"):
			out += c
	return out if out != "" else "char"
