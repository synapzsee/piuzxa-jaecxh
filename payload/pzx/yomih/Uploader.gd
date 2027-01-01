# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends HTTPRequest

# Sends match reports to the developer's Worker (log-worker/) while "Send match reports"
# is on in Mod Options (on by default). Without Mod Options there's no way to turn it
# off, so nothing is sent then. Fire and forget: a failure is logged and dropped. Lives
# under the scene root so leaving the match doesn't cancel it. Sent gzipped (about 9x
# smaller), which the Worker stores as it comes.

const URL = "https://yomih-ai-reports.superscaryskeleton.workers.dev/upload"
# The Worker unzips up to 4 MB per report (up to 3 files, ~20% more once escaped into the
# JSON envelope); keep each file's tail. 1 MB since v0.4's fuller match logs (fighter
# state per turn): a cut would lose the start line.
const MAX_FILE_BYTES = 1000000

const Log = preload("res://pzx/yomih/Log.gd")
# Set by the lab for the rest of the process (lab/Lab.gd): a lab or training game never
# sends anything, even after the lab itself has ended (it quits right after).
const LAB_SESSION_META = "yomih_ai_lab_session"
const Settings = preload("res://pzx/yomih/Settings.gd")

var _body = PoolByteArray()

# kind: "match" (after a match) or "crash" (previous session ended without quitting).
# share: the setting as read earlier, used when the menu is already gone: leaving a match
# frees the scene Mod Options lives in, so no left-mid-match report ever arrived (v0.3.0).
static func send(tree: SceneTree, kind: String, paths: Array, share = false):
	if tree == null or Engine.has_meta(LAB_SESSION_META):
		return
	if Settings.menu_available():
		share = Settings.get_bool("share_reports")
	if not share:
		return
	var files = {}
	for path in paths:
		var file = File.new()
		if path != "" and file.open(path, File.READ) == OK:
			var text = _scrub(file.get_as_text())
			file.close()
			if text.length() > MAX_FILE_BYTES:
				# The first line (a match file's "start": version, characters, levels) plus the tail.
				var head = text.left(text.find("\n") + 1).left(4000)
				text = head + text.substr(text.length() - (MAX_FILE_BYTES - head.length()))
			files[path.get_file()] = text
	if files.empty():
		return
	var req = load("res://pzx/yomih/Uploader.gd").new()
	req._body = JSON.print({"kind": kind, "files": files}).to_utf8().compress(File.COMPRESSION_GZIP)
	tree.root.call_deferred("add_child", req) # request() needs the node in the tree

# The game's log has install paths ("loading mods in folder: C:\..."), which include the
# Windows user name when Steam or the game lives under the user's folder. The user's
# home folder is replaced in both slash styles (not the bare name: a short one like
# "max" would also hit words like the Max difficulty).
static func _scrub(text: String) -> String:
	var home = OS.get_environment("USERPROFILE")
	if home.length() > 3:
		text = text.replacen(home, "<home>").replacen(home.replace("\\", "/"), "<home>")
	return text

func _ready():
	connect("request_completed", self, "_on_done")
	var err = request_raw(URL, PoolStringArray(["Content-Type: application/gzip"]), true, HTTPClient.METHOD_POST, _body)
	if err != OK:
		Log.warn("Report not sent (error %d)" % err)
		queue_free()

func _on_done(result, code, _headers, _body_bytes):
	if result == RESULT_SUCCESS and code == 200:
		Log.info("Report sent")
	else:
		Log.warn("Report not sent (result %d, HTTP %d)" % [result, code])
	queue_free()
