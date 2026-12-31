extends CanvasLayer
# PZX overlay menu — built entirely in code (no scene files).
#
# A small floating toggle sits above everything at all times: that is the
# master autoplay on/off switch. Tapping it opens the settings panel.
# Everything is touch-sized for mobile and reads/writes the same config the
# agent consults live, so changes apply from the next turn.

const TAG := "PZX"

var engine = null
var cfg = null
var safety = null
var agent = null
var auto_disabled_notice := ""

var panel = null
var toggle = null
var panel_open := false

var sw_p1 = null
var sw_p2 = null
var sw_selfplay = null
var sl_aggr = null
var sl_def = null
var sl_adapt = null
var lbl_status = null
var lbl_versions = null
var notice_lbl = null

func _ready():
	layer = 96
	_build()
	visible = true

func _build():
	# --- master toggle (always present) ---
	toggle = Button.new()
	toggle.name = "PZXToggle"
	toggle.text = "PZX"
	toggle.rect_min_size = Vector2(88, 52)
	toggle.rect_position = Vector2(8, 8)
	toggle.align = Button.ALIGN_CENTER
	toggle.focus_mode = Control.FOCUS_NONE
	toggle.connect("pressed", self, "_on_toggle")
	toggle.pressed = _agent_on()
	add_child(toggle)

	# --- settings panel ---
	panel = PanelContainer.new()
	panel.name = "PZXPanel"
	panel.rect_min_size = Vector2(560, 420)
	panel.rect_position = Vector2(8, 68)
	panel.visible = false
	add_child(panel)

	var root := VBoxContainer.new()
	root.rect_min_size = Vector2(540, 400)
	panel.add_child(root)

	var title := Label.new()
	title.text = "PZX — autoplay"
	root.add_child(title)

	if auto_disabled_notice != "":
		notice_lbl = Label.new()
		notice_lbl.text = auto_disabled_notice
		notice_lbl.autowrap = true
		root.add_child(notice_lbl)

	sw_p1 = _check(root, "Drive player 1", "drive_p1", true)
	sw_p2 = _check(root, "Drive player 2", "drive_p2", true)
	sw_selfplay = _check(root, "Self-play both sides (singleplayer)", "self_play", true)

	root.add_child(_spacer())

	sl_aggr = _slider(root, "Aggression", "aggression")
	sl_def = _slider(root, "Defense", "defense")
	sl_adapt = _slider(root, "Adaptivity", "adaptivity")

	root.add_child(_spacer())

	lbl_status = Label.new()
	lbl_status.autowrap = true
	lbl_status.text = "no match yet"
	root.add_child(lbl_status)

	lbl_versions = Label.new()
	lbl_versions.text = _version_line()
	root.add_child(lbl_versions)

	var row := HBoxContainer.new()
	root.add_child(row)
	row.add_child(_button(row, "Rebuild move DB", "_on_rebuild"))
	row.add_child(_button(row, "Reset adaptive model", "_on_reset_adapt"))
	row.add_child(_button(row, "Hide panel", "_on_hide"))

func _version_line() -> String:
	var v := "payload 0.1.0"
	if engine != null and engine.cfg != null:
		v += " | game " + str(engine.cfg.get_flag("_game_version_cache", "?"))
	return v

func _check(parent: Node, text: String, key: String, dflt: bool) -> CheckButton:
	var c := CheckButton.new()
	c.text = text
	c.focus_mode = Control.FOCUS_NONE
	c.rect_min_size = Vector2(0, 48)
	c.pressed = bool(cfg.get_flag(key, dflt)) if cfg != null else dflt
	c.connect("toggled", self, "_on_check_toggled", [key])
	parent.add_child(c)
	return c

func _slider(parent: Node, text: String, key: String) -> HSlider:
	var box := HBoxContainer.new()
	parent.add_child(box)
	var l := Label.new()
	l.text = text
	l.rect_min_size = Vector2(180, 0)
	box.add_child(l)
	var s := HSlider.new()
	s.min_value = 0.0
	s.max_value = 1.0
	s.step = 0.05
	s.rect_min_size = Vector2(260, 40)
	s.focus_mode = Control.FOCUS_NONE
	var val := 0.5
	if cfg != null:
		val = clamp(float(cfg.get_flag(key, 0.5)), 0.0, 1.0)
	s.value = val
	s.connect("value_changed", self, "_on_slider", [key])
	box.add_child(s)
	return s

func _spacer() -> Control:
	var c := Control.new()
	c.rect_min_size = Vector2(0, 8)
	return c

func _button(parent: Node, text: String, method: String) -> Button:
	var b := Button.new()
	b.text = text
	b.focus_mode = Control.FOCUS_NONE
	b.rect_min_size = Vector2(0, 52)
	b.connect("pressed", self, method)
	return b

# --- callbacks ---

func _on_toggle():
	panel_open = not panel_open
	panel.visible = panel_open
	toggle.pressed = _agent_on()
	if panel_open:
		_refresh()

func _on_check_toggled(on: bool, key: String):
	if cfg == null:
		return
	cfg.set_flag(key, on)
	if key == "self_play" and on:
		# Shortcut: drive both local sides.
		cfg.set_flag("drive_p1", true)
		cfg.set_flag("drive_p2", true)
		if sw_p1 != null:
			sw_p1.set_pressed_no_signal(true)
		if sw_p2 != null:
			sw_p2.set_pressed_no_signal(true)
	if key == "drive_p1" or key == "drive_p2":
		# Keep the master toggle in sync with whether anything is driven.
		toggle.pressed = _agent_on()

func _on_slider(value: float, key: String):
	if cfg != null:
		cfg.set_flag(key, value)

func _on_rebuild():
	if engine != null and engine.movedb != null:
		engine.movedb.invalidate()
		print(TAG, ": move DB invalidated; rebuilds on next match")
		if lbl_status != null:
			lbl_status.text = "move DB cleared — rebuilds at next match start"

func _on_reset_adapt():
	if agent != null and agent.adapt != null:
		agent.adapt.reset()
		if lbl_status != null:
			lbl_status.text = "adaptive model reset"

func _on_hide():
	panel_open = false
	panel.visible = false

func _agent_on() -> bool:
	if cfg == null:
		return false
	if not bool(cfg.get_flag("agent_enabled", true)):
		return false
	return bool(cfg.get_flag("drive_p1", true)) or bool(cfg.get_flag("drive_p2", true))

func _refresh():
	if agent != null and lbl_status != null:
		lbl_status.text = agent.summary()
	if toggle != null:
		toggle.pressed = _agent_on()
