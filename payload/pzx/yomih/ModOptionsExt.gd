# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends "res://SoupModOptions/ModOptions.gd"

# Adds the "YOMIH AI" page to the Mod Options menu. Only installed when Mod Options
# is present (see ModMain.gd). Godot 3 calls _ready on every script level, so the
# base _ready must not be called again here.

const YSettings = preload("res://pzx/yomih/Settings.gd")

const NOTE = Color.slategray

var _page = null

func _ready():
	_migrate_flat_save()
	_page = generate_menu(YSettings.MENU, "YOMIH AI")
	var defaults = YSettings.DEFAULTS

	# Only notes wrap: option titles (checkboxes, sliders, dropdowns) are one line, and
	# one long title widens the whole page past the window (players had to scroll
	# sideways). So titles stay short and explanations go in a short note below.
	_page.add_label("note", "Changes apply from the next match. Never used online.", Label.ALIGN_LEFT, NOTE)

	_page.add_category("ai", "AI")
	_dropdown("ai_player", "AI controls", YSettings.AI_PLAYER_OPTIONS)
	_dropdown("difficulty", "Difficulty", YSettings.DIFFICULTY_OPTIONS)
	_note("difficulty", "Very Easy slips up on purpose. From Normal up it thinks while you do. Higher levels think more each turn, so they can take longer to answer.")
	_dropdown("personality", "Personality", YSettings.PERSONALITY_OPTIONS)
	_note("personality", "Rushdown stays close, Zoner keeps away, Turtle plays safe, Chaos is unpredictable.")

	_page.add_category("reports", "Match reports")
	_page.add_bool(_path("share_reports"), "Send match reports", defaults.share_reports)
	_note("share_reports", "On by default. After each match (and after a crash) sends its review and the AI's log to the developer to fix bugs, including matches against other players (local or online) to teach the AI how people play. No personal or Steam info; kept 10 days. Untick to stop.")
	_page.add_bool(_path("match_log"), "Save match reviews", defaults.match_log)
	_note("match_log", "Keeps the last 50 on this PC, in %APPDATA%\\YourOnlyMoveIsHUSTLE\\yomih_ai\\matches.")

	_collapse(_page.add_category("advanced", "Advanced"))
	_page.add_number_slider(_path("think_time"), "Thinking time (s)", defaults.think_time,
		{min_value = 0.5, max_value = 20.0, step = 0.5, rounded = false})
	_note("think_time", "How long it keeps improving its answer while you decide, once its level's work is done.")
	_page.add_number_slider(_path("frame_budget_ms"), "Thinking per frame (ms)", defaults.frame_budget_ms,
		{min_value = 4, max_value = 24, step = 1})
	_note("frame_budget_ms", "Lower = smoother game, longer waits for the AI to lock in (same strength). At 12 or more it also takes what keeps 30 fps.")
	_page.add_bool(_path("opponent_model"), "Learn my habits", defaults.opponent_model)
	_note("opponent_model", "Leans toward countering what you tend to do this match.")

	_collapse(_page.add_category("debug", "Debug"))
	_page.add_bool(_path("debug_logging"), "Debug logging", defaults.debug_logging)
	_note("debug_logging", "Writes every move's reasoning to yomih_ai/ai.log.")
	_page.add_bool(_path("verify_sim"), "Verify simulation", defaults.verify_sim)
	_note("verify_sim", "Logs where the AI's predictions didn't match what happened.")
	_page.add_bool(_path("exploit_check"), "Measure exploitability", defaults.exploit_check)
	_note("exploit_check", "Logs how much your best counter would win. Turns take a few seconds longer.")

	add_menu(_page)

func _path(key) -> String:
	return YSettings.MENU_PATHS[key]

func _dropdown(key, title, options):
	var menu = _page.add_dropdown_menu(_path(key), title, YSettings.DEFAULTS[key])
	for option in options:
		menu.add_item(option)

func _note(key, text):
	_page.add_label(_path(key) + "_note", text, Label.ALIGN_LEFT, NOTE)

func _collapse(category):
	category.button.pressed = false
	category.list_panel.visible = false

# Up to v0.2.0 every option sat at the top of the page, saved flat ("difficulty": 1).
# In sections Mod Options saves them nested ("ai": {"difficulty": 1}), so move an old
# save over before the page loads it; otherwise everyone's settings would reset.
func _migrate_flat_save():
	var path = get_file_path(YSettings.MENU)
	var file = File.new()
	if file.open(path, File.READ) != OK:
		return
	var parsed = JSON.parse(file.get_as_text())
	file.close()
	if parsed.error != OK or not parsed.result is Dictionary:
		return
	var data = parsed.result
	var moved = false
	# v0.3.0 added Very Easy below Easy and saves the level as "ai/level" instead of
	# "difficulty" (flat or under "ai"). Old Easy keeps its AI (now Very Easy); Normal and
	# up keep their names (index + 1). The new key means this runs once.
	var ai = data.get("ai") if data.get("ai") is Dictionary else {}
	var old = data.get("difficulty", ai.get("difficulty"))
	data.erase("difficulty")
	ai.erase("difficulty")
	if old != null and not ai.has("level"):
		ai["level"] = int(old) + (1 if int(old) >= 1 else 0)
	if old != null:
		data["ai"] = ai
		moved = true
	for key in YSettings.MENU_PATHS:
		if not data.has(key):
			continue
		var parts = YSettings.MENU_PATHS[key].split("/")
		if not data.get(parts[0]) is Dictionary:
			data[parts[0]] = {}
		if not data[parts[0]].has(parts[1]):
			data[parts[0]][parts[1]] = data[key]
		data.erase(key)
		moved = true
	if moved and file.open(path, File.WRITE) == OK:
		file.store_string(JSON.print(data, "\t"))
		file.close()

# The base ModOptions connects these signals by name for every menu; defining them
# avoids "method not found" errors.
func _YomihAI_opened(_page_node):
	pass

func _YomihAI_closed(_page_node):
	pass

func _YomihAI_late_init(_page_node):
	pass
