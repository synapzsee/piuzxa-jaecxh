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

# Styles tab
var _styles_menu = null     # styles.gd instance (list + descriptions)
var style_option = null     # OptionButton: primary playstyle
var style_mix_option = null # OptionButton: secondary style to mix toward
var sl_blend = null         # HSlider: primary<->secondary blend amount
var lbl_style_desc = null   # description of the selected style / mix

# Personality tab
var _personality_menu = null       # personality.gd instance
var personality_tier_option = null # OptionButton: easy / medium / hard depth
var personality_option = null      # OptionButton: the preset itself
var lbl_personality_desc = null    # description of the selected personality

# Humanizer
var sw_humanize = null   # CheckButton: humanize submissions
var sl_hmin = null       # HSlider: min deliberation delay (seconds)
var sl_hmax = null       # HSlider: max deliberation delay (seconds)

# Hide menu
var restore_dot = null   # small tap target that brings the menu back

func _styles_mod():
	if _styles_menu == null:
		var s = load("res://pzx/styles.gd")
		if s != null:
			_styles_menu = s.new()
	return _styles_menu

func _personality_mod():
	if _personality_menu == null:
		var p = load("res://pzx/personality.gd")
		if p != null:
			_personality_menu = p.new()
	return _personality_menu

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

	# --- settings panel (tabbed: Agent / Styles) ---
	panel = PanelContainer.new()
	panel.name = "PZXPanel"
	panel.rect_min_size = Vector2(560, 250)
	panel.rect_position = Vector2(8, 104)
	panel.visible = false
	add_child(panel)

	var tabs := TabContainer.new()
	tabs.name = "PZXTabs"
	tabs.rect_min_size = Vector2(548, 234)
	tabs.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	panel.add_child(tabs)

	# Tab 1: Agent — the existing controls.
	var agent_scroll := ScrollContainer.new()
	agent_scroll.name = "Agent"
	agent_scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	agent_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	tabs.add_child(agent_scroll)

	var root := VBoxContainer.new()
	root.rect_min_size = Vector2(520, 0)
	root.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	root.add_constant_override("separation", 2)
	agent_scroll.add_child(root)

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

	# Tab 2: Styles — pick the agent's playstyle persona, and optionally mix it.
	var styles_scroll := ScrollContainer.new()
	styles_scroll.name = "Styles"
	styles_scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	styles_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	tabs.add_child(styles_scroll)

	var sroot := VBoxContainer.new()
	sroot.rect_min_size = Vector2(520, 0)
	sroot.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sroot.add_constant_override("separation", 5)
	styles_scroll.add_child(sroot)

	var stitle := Label.new()
	stitle.text = "PZX — playstyle"
	sroot.add_child(stitle)

	# Description updates to explain whichever style / mix is selected.
	lbl_style_desc = Label.new()
	lbl_style_desc.autowrap = true
	lbl_style_desc.text = ""
	lbl_style_desc.rect_min_size = Vector2(0, 64)
	sroot.add_child(lbl_style_desc)

	var prim_label := Label.new()
	prim_label.text = "Primary style"
	sroot.add_child(prim_label)

	style_option = OptionButton.new()
	style_option.name = "PZXStyleOption"
	style_option.focus_mode = Control.FOCUS_NONE
	style_option.rect_min_size = Vector2(0, 44)
	style_option.connect("item_selected", self, "_on_style_selected")
	sroot.add_child(style_option)

	var mix_label := Label.new()
	mix_label.text = "Mix toward (0% = pure primary)"
	sroot.add_child(mix_label)

	style_mix_option = OptionButton.new()
	style_mix_option.name = "PZXStyleMixOption"
	style_mix_option.focus_mode = Control.FOCUS_NONE
	style_mix_option.rect_min_size = Vector2(0, 40)
	style_mix_option.connect("item_selected", self, "_on_style_mix_selected")
	sroot.add_child(style_mix_option)

	var blend_box := HBoxContainer.new()
	sroot.add_child(blend_box)
	var blend_lbl := Label.new()
	blend_lbl.text = "Blend"
	blend_lbl.rect_min_size = Vector2(110, 0)
	blend_box.add_child(blend_lbl)
	sl_blend = HSlider.new()
	sl_blend.min_value = 0.0
	sl_blend.max_value = 1.0
	sl_blend.step = 0.05
	sl_blend.rect_min_size = Vector2(280, 32)
	sl_blend.focus_mode = Control.FOCUS_NONE
	sl_blend.connect("value_changed", self, "_on_style_blend")
	blend_box.add_child(sl_blend)

	_populate_styles()

	# Tab 3: Personality — the agent's whole character, plus pacing and display.
	var pers_scroll := ScrollContainer.new()
	pers_scroll.name = "Personality"
	pers_scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	pers_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	tabs.add_child(pers_scroll)

	var proot := VBoxContainer.new()
	proot.rect_min_size = Vector2(520, 0)
	proot.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	proot.add_constant_override("separation", 5)
	pers_scroll.add_child(proot)

	var ptitle := Label.new()
	ptitle.text = "PZX — personality"
	proot.add_child(ptitle)

	lbl_personality_desc = Label.new()
	lbl_personality_desc.autowrap = true
	lbl_personality_desc.text = ""
	lbl_personality_desc.rect_min_size = Vector2(0, 52)
	proot.add_child(lbl_personality_desc)

	# Depth tier: how many personality choices are offered.
	var tier_label := Label.new()
	tier_label.text = "Depth (how many choices)"
	proot.add_child(tier_label)
	personality_tier_option = OptionButton.new()
	personality_tier_option.name = "PZXPersonalityTier"
	personality_tier_option.focus_mode = Control.FOCUS_NONE
	personality_tier_option.rect_min_size = Vector2(0, 40)
	personality_tier_option.connect("item_selected", self, "_on_personality_tier")
	proot.add_child(personality_tier_option)

	var pers_label := Label.new()
	pers_label.text = "Personality"
	proot.add_child(pers_label)
	personality_option = OptionButton.new()
	personality_option.name = "PZXPersonalityOption"
	personality_option.focus_mode = Control.FOCUS_NONE
	personality_option.rect_min_size = Vector2(0, 44)
	personality_option.connect("item_selected", self, "_on_personality_selected")
	proot.add_child(personality_option)

	proot.add_child(_spacer())

	# Humanizer: a variable "deliberation" pause before committing, so play does
	# not look instant / robotic.
	var htitle := Label.new()
	htitle.text = "Humanizer (deliberation pause)"
	proot.add_child(htitle)
	sw_humanize = _check(proot, "Humanize submissions", "humanize", true)
	var hmin_box := HBoxContainer.new()
	proot.add_child(hmin_box)
	var hmin_lbl := Label.new()
	hmin_lbl.text = "Min delay"
	hmin_lbl.rect_min_size = Vector2(110, 0)
	hmin_box.add_child(hmin_lbl)
	sl_hmin = HSlider.new()
	sl_hmin.min_value = 0.0
	sl_hmin.max_value = 10.0
	sl_hmin.step = 0.5
	sl_hmin.rect_min_size = Vector2(280, 30)
	sl_hmin.focus_mode = Control.FOCUS_NONE
	sl_hmin.connect("value_changed", self, "_on_hmin")
	hmin_box.add_child(sl_hmin)
	var hmax_box := HBoxContainer.new()
	proot.add_child(hmax_box)
	var hmax_lbl := Label.new()
	hmax_lbl.text = "Max delay"
	hmax_lbl.rect_min_size = Vector2(110, 0)
	hmax_box.add_child(hmax_lbl)
	sl_hmax = HSlider.new()
	sl_hmax.min_value = 0.0
	sl_hmax.max_value = 12.0
	sl_hmax.step = 0.5
	sl_hmax.rect_min_size = Vector2(280, 30)
	sl_hmax.focus_mode = Control.FOCUS_NONE
	sl_hmax.connect("value_changed", self, "_on_hmax")
	hmax_box.add_child(sl_hmax)

	proot.add_child(_spacer())
	proot.add_child(_button(proot, "Hide menu", "_on_hide_menu"))

	_populate_personalities()

	# Restore dot: a small, unobtrusive tap target that brings the menu back when
	# it is hidden, so hiding it never traps the player.
	restore_dot = Button.new()
	restore_dot.name = "PZXRestore"
	restore_dot.text = "PZX"
	restore_dot.rect_min_size = Vector2(48, 26)
	restore_dot.rect_position = Vector2(8, 326)
	restore_dot.focus_mode = Control.FOCUS_NONE
	restore_dot.modulate = Color(1, 1, 1, 0.35)
	restore_dot.connect("pressed", self, "_on_show_menu")
	restore_dot.visible = false
	add_child(restore_dot)

	_apply_menu_visibility()

func _version_line() -> String:
	var v := "payload 0.7.3"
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

# --- Styles tab ---

func _style_names() -> Array:
	var sm = _styles_mod()
	if sm == null:
		return []
	return sm.selectable()

func _populate_styles():
	if style_option == null:
		return
	var sm = _styles_mod()
	if sm == null:
		return
	# Primary: every real style plus the omni mix.
	style_option.clear()
	for nm in sm.selectable():
		style_option.add_item(sm.title(String(nm)))
	# Mix: "(none)" first, then the same choices.
	if style_mix_option != null:
		style_mix_option.clear()
		style_mix_option.add_item("(none)")
		for nm in sm.selectable():
			style_mix_option.add_item(sm.title(String(nm)))
	_refresh_styles()

func _on_style_selected(idx: int):
	if cfg == null:
		return
	var names := _style_names()
	if idx < 0 or idx >= names.size():
		return
	var nm := String(names[idx])
	cfg.set_flag("style", nm)
	print(TAG, ": style -> ", nm)
	_refresh_styles()

func _on_style_mix_selected(idx: int):
	if cfg == null:
		return
	var names := _style_names()
	# Index 0 is "(none)" -> no mix.
	var nm := "" if idx <= 0 else String(names[idx - 1])
	cfg.set_flag("style_mix", nm)
	_refresh_styles()

func _on_style_blend(value: float):
	if cfg == null:
		return
	cfg.set_flag("style_blend", clamp(value, 0.0, 1.0))
	_refresh_styles()

func _refresh_styles():
	if style_option == null or cfg == null:
		return
	var sm = _styles_mod()
	if sm == null:
		return
	var names := _style_names()
	# Primary selection.
	var cur := String(cfg.get_flag("style", sm.default_style()))
	if not sm.is_valid(cur):
		cur = sm.default_style()
	for i in range(names.size()):
		if String(names[i]) == cur:
			style_option.select(i)
			break
	# Mix selection + blend amount.
	var mix := String(cfg.get_flag("style_mix", ""))
	if style_mix_option != null:
		var mi := 0
		for i in range(names.size()):
			if String(names[i]) == mix:
				mi = i + 1
				break
		style_mix_option.select(mi)
	if sl_blend != null:
		sl_blend.set_value_no_signal(clamp(float(cfg.get_flag("style_blend", 0.0)), 0.0, 1.0))
	# The description explains whichever style / mix is active.
	if lbl_style_desc != null:
		lbl_style_desc.text = _style_desc_text(sm, cur, mix,
			float(cfg.get_flag("style_blend", 0.0)))

func _style_desc_text(sm, primary: String, mix: String, blend: float) -> String:
	var pct := int(round(blend * 100.0))
	if mix == "" or blend <= 0.0:
		return sm.title(primary) + " — " + sm.describe(primary)
	var head := "%s %d%% + %s %d%%" % [sm.title(primary), 100 - pct, sm.title(mix), pct]
	return head + "\n" + sm.describe(primary) + "\n" + sm.describe(mix)

# --- Personality tab ---

func _personality_tier_current() -> String:
	if cfg != null:
		var t := String(cfg.get_flag("personality_tier", "easy"))
		if t == "easy" or t == "medium" or t == "hard":
			return t
	return "easy"

func _populate_personalities():
	var pm = _personality_mod()
	if pm == null:
		return
	if personality_tier_option != null:
		personality_tier_option.clear()
		for t in pm.tiers():
			personality_tier_option.add_item(String(t).capitalize())
	if personality_option != null:
		personality_option.clear()
		for nm in pm.presets(_personality_tier_current()):
			personality_option.add_item(pm.title(String(nm)))
	_refresh_personality()

func _on_personality_tier(idx: int):
	if cfg == null:
		return
	var pm = _personality_mod()
	if pm == null:
		return
	var tiers = pm.tiers()
	if idx < 0 or idx >= tiers.size():
		return
	var t := String(tiers[idx])
	cfg.set_flag("personality_tier", t)
	if personality_option != null:
		personality_option.clear()
		for nm in pm.presets(t):
			personality_option.add_item(pm.title(String(nm)))
	_refresh_personality()

func _on_personality_selected(idx: int):
	if cfg == null:
		return
	var pm = _personality_mod()
	if pm == null:
		return
	var names = pm.presets(_personality_tier_current())
	if idx < 0 or idx >= names.size():
		return
	var nm := String(names[idx])
	cfg.set_flag("personality", nm)
	print(TAG, ": personality -> ", nm)
	# Apply live so the current match changes character immediately.
	if agent != null and agent.goals != null:
		agent.goals.set_personality(nm)
	_refresh_personality()

func _refresh_personality():
	if personality_option == null or cfg == null:
		return
	var pm = _personality_mod()
	if pm == null:
		return
	if personality_tier_option != null:
		var tiers = pm.tiers()
		var cur_t := _personality_tier_current()
		for i in range(tiers.size()):
			if String(tiers[i]) == cur_t:
				personality_tier_option.select(i)
				break
	var cur := String(cfg.get_flag("personality", pm.default_personality()))
	if not pm.is_valid(cur):
		cur = pm.default_personality()
	var names = pm.presets(_personality_tier_current())
	var found := false
	for i in range(names.size()):
		if String(names[i]) == cur:
			personality_option.select(i)
			found = true
			break
	if not found and names.size() > 0:
		cur = String(names[0])
	if lbl_personality_desc != null:
		lbl_personality_desc.text = pm.title(cur) + " — " + pm.describe(cur)

func _on_hmin(value: float):
	if cfg == null:
		return
	cfg.set_flag("humanize_min_ms", int(value * 1000.0))

func _on_hmax(value: float):
	if cfg == null:
		return
	cfg.set_flag("humanize_max_ms", int(value * 1000.0))

func _refresh_humanize():
	if cfg == null:
		return
	if sw_humanize != null:
		sw_humanize.set_pressed_no_signal(bool(cfg.get_flag("humanize", true)))
	if sl_hmin != null:
		sl_hmin.set_value_no_signal(clamp(float(cfg.get_flag("humanize_min_ms", 3000)) / 1000.0, 0.0, 10.0))
	if sl_hmax != null:
		sl_hmax.set_value_no_signal(clamp(float(cfg.get_flag("humanize_max_ms", 5500)) / 1000.0, 0.0, 12.0))

# --- Hide menu ---

func _on_hide_menu():
	if cfg == null:
		return
	cfg.set_flag("hide_menu", true)
	panel_open = false
	_apply_menu_visibility()

func _on_show_menu():
	if cfg == null:
		return
	cfg.set_flag("hide_menu", false)
	_apply_menu_visibility()

func _apply_menu_visibility():
	var hidden := false
	if cfg != null:
		hidden = bool(cfg.get_flag("hide_menu", false))
	if toggle != null:
		toggle.visible = not hidden
	if btn_panel != null:
		btn_panel.visible = not hidden
	if panel != null:
		panel.visible = (not hidden) and panel_open
	if restore_dot != null:
		restore_dot.visible = hidden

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
	_refresh_styles()
	_refresh_personality()
	_refresh_humanize()
	_apply_menu_visibility()
	if sw_master != null and cfg != null:
		sw_master.set_pressed_no_signal(bool(cfg.get_flag("agent_enabled", true)))
