# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Static logger. Lines go to user://yomih_ai/ai.log (the game's user folder is
# %APPDATA%\YourOnlyMoveIsHUSTLE on Windows) and are echoed to Godot's own log.
# Mods can't use class_name, so callers preload this script.

const DIR = "user://yomih_ai"
const PATH = "user://yomih_ai/ai.log"
const PREV_PATH = "user://yomih_ai/ai.prev.log"
const PREFIX = "[YOMIH AI] "
const SESSION_ENDED = "Session ended" # last line of a log whose game quit normally (ModMain)

const Settings = preload("res://pzx/yomih/Settings.gd")

# Farm copy (scripts/farm.ps1 runs several game copies at once, each launched with
# "--yomih-farm=N"): every file a copy writes gets ".N" before its extension, so copies
# never share a job, results or log file. Unchanged for a normal launch.
static func tagged(path: String) -> String:
	for arg in OS.get_cmdline_args():
		if arg.begins_with("--yomih-farm="):
			return "%s.%s.%s" % [path.get_basename(), arg.trim_prefix("--yomih-farm="), path.get_extension()]
	return path

# Called once per game launch: keeps the previous session's log as ai.prev.log.
static func start_session(version):
	var dir = Directory.new()
	if not dir.dir_exists(DIR):
		dir.make_dir_recursive(DIR)
	var path = tagged(PATH)
	var prev = tagged(PREV_PATH)
	if dir.file_exists(path):
		if dir.file_exists(prev):
			dir.remove(prev)
		dir.rename(path, prev)
	_write("INFO", "YOMIH AI v%s, session started %s" % [version, Time.get_datetime_string_from_system()])

# The game's own log from the previous session: Godot renames godot.log to
# godot_<time>.log at startup, so it's the newest of those. Engine and script errors are
# written to it straight away, so they survive a crash. "" if there is none.
static func previous_godot_log() -> String:
	var dir = Directory.new()
	if dir.open("user://logs") != OK:
		return ""
	var newest = ""
	dir.list_dir_begin(true, true)
	var name = dir.get_next()
	while name != "":
		if name.begins_with("godot_") and name.ends_with(".log") and name > newest:
			newest = name
		name = dir.get_next()
	dir.list_dir_end()
	return "user://logs/" + newest if newest != "" else ""

static func info(msg):
	_write("INFO", msg)

static func warn(msg):
	_write("WARN", msg)

static func error(msg):
	_write("ERROR", msg)

# Only written when "Debug logging" is on in Mod Options.
static func debug(msg):
	if Settings.get_bool("debug_logging"):
		_write("DEBUG", msg)

# Step-by-step tracing for hunting crashes (lab-only "trace" setting). Every line is
# on disk before the next step runs, so the last line shows where a crash happened.
static func trace(msg):
	if Settings.get_bool("trace"):
		_write("TRACE", msg)

# Lighter crash breadcrumbs (lab-only "crumbs" setting): one line per simulation.
static func crumb(msg):
	if Settings.get_bool("crumbs"):
		_write("CRUMB", msg)

static func tracing() -> bool:
	return Settings.get_bool("trace")

static func _write(level, msg):
	var line = "%s %-5s %s" % [Time.get_time_string_from_system(), level, str(msg)]
	print(PREFIX + line)
	var file = File.new()
	var path = tagged(PATH)
	var mode = File.READ_WRITE if file.file_exists(path) else File.WRITE
	if file.open(path, mode) != OK:
		return
	file.seek_end()
	file.store_line(line)
	file.close()
