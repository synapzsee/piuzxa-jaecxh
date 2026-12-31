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
var btn_panel = null
var panel_open := false
var sw_master = null

var sw_p1 = null
var sw_p2 = null
var sw_selfplay = null
var sw_neural = null
var sl_aggr = null
var sl_def = null
var sl_adapt = null
var lbl_status = null
var lbl_versions = null
var notice_lbl = null

func _ready():
	layer = 96
	_build()

func _build():
	# --- master switch (always present): tap toggles autoplay on/off ---
	toggle = Button.new()
	toggle.name = "PZXToggle"
	toggle.toggle_mode = true
	toggle.rect_min_size = Vector2(124, 44)
	toggle.rect_position = Vector2(8, 56)
	toggle.align = Button.ALIGN_CENTER
	toggle.focus_mode = Control.FOCUS_NONE
	toggle.connect("pressed", self, "_on_toggle")
	add_child(toggle)
	_refresh_toggle()

	btn_panel = Button.new()
	btn_panel.name = "PZXMenuBtn"
	btn_panel.text = "MENU"
	btn_panel.rect_min_size = Vector2(88, 44)
	btn_panel.rect_position = Vector2(140, 56)
	btn_panel.focus_mode = Control.FOCUS_NONE
	btn_panel.connect("pressed", self, "_on_menu_btn")
	add_child(btn_panel)

	# --- settings panel ---
	panel = PanelContainer.new()
	panel.name = "PZXPanel"
	panel.rect_min_size = Vector2(560, 250)
	panel.rect_position = Vector2(8, 104)
	panel.visible = false
	add_child(panel)

	var scroll := ScrollContainer.new()
	scroll.rect_min_size = Vector2(544, 234)
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	panel.add_child(scroll)

	var root := VBoxContainer.new()
	root.rect_min_size = Vector2(520, 0)
	root.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	root.add_constant_override("separation", 2)
	scroll.add_child(root)

	var title := Label.new()
	title.text = "PZX — autoplay"
	root.add_child(title)

	if auto_disabled_notice != "":
		notice_lbl = Label.new()
		notice_lbl.text = auto_disabled_notice
		notice_lbl.autowrap = true
		root.add_child(notice_lbl)

	sw_master = _check(root, "Autoplay enabled (master)", "agent_enabled", true)
	sw_p1 = _check(root, "Drive player 1", "drive_p1", true)
	sw_p2 = _check(root, "Drive player 2", "drive_p2", true)
	sw_selfplay = _check(root, "Self-play both sides (singleplayer)", "self_play", true)
	sw_neural = _check(root, "Neural network (online-learned, experimental)", "neural", false)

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
	row.add_child(_button(row, "Reset neural", "_on_reset_neural"))
	row.add_child(_button(row, "Hide panel", "_on_hide"))

func _version_line() -> String:
	var v := "payload 0.2.0"
	if engine != null and engine.cfg != null:
		v += " | game " + str(engine.cfg.get_flag("_game_version_cache", "?"))
	return v

func _check(parent: Node, text: String, key: String, dflt: bool) -> CheckButton:
	var c := CheckButton.new()
	c.text = text
	c.focus_mode = Control.FOCUS_NONE
	c.rect_min_size = Vector2(0, 30)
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
	s.rect_min_size = Vector2(260, 28)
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
	b.rect_min_size = Vector2(0, 34)
	b.connect("pressed", self, method)
	return b

# --- callbacks ---

func _on_toggle():
	if cfg == null:
		return
	var on := bool(toggle.pressed)
	cfg.set_flag("agent_enabled", on)
	print(TAG, ": toggle ", "ON" if on else "OFF")
	_refresh_toggle()
	if sw_master != null:
		sw_master.set_pressed_no_signal(bool(toggle.pressed))

func _on_menu_btn():
	panel_open = not panel_open
	panel.visible = panel_open
	if panel_open:
		_refresh()

func _refresh_toggle():
	if toggle == null or cfg == null:
		return
	var on := bool(cfg.get_flag("agent_enabled", true))
	toggle.set_pressed_no_signal(on)
	toggle.text = "PZX: ON" if on else "PZX: OFF"

func _on_check_toggled(on: bool, key: String):
	if cfg == null:
		return
	cfg.set_flag(key, on)
	if key == "agent_enabled":
		_refresh_toggle()
	if key == "self_play" and on:
		# Shortcut: drive both local sides.
		cfg.set_flag("drive_p1", true)
		cfg.set_flag("drive_p2", true)
		if sw_p1 != null:
			sw_p1.set_pressed_no_signal(true)
		if sw_p2 != null:
			sw_p2.set_pressed_no_signal(true)
	if key == "drive_p1" or key == "drive_p2":
		_refresh_toggle()
	if key == "neural" and agent != null:
		# Apply immediately so the toggle works mid-session, not just next match.
		agent.set_neural(on)
		if lbl_status != null:
			lbl_status.text = "neural network " + ("enabled" if on else "disabled")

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

func _on_reset_neural():
	if agent != null and agent.neural != null:
		agent.neural.reset()
		if lbl_status != null:
			lbl_status.text = "neural network reset"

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
	_refresh_toggle()
	if sw_master != null and cfg != null:
		sw_master.set_pressed_no_signal(bool(cfg.get_flag("agent_enabled", true)))
