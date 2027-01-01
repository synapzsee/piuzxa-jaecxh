extends CanvasLayer
# PZX overlay menu — built entirely in code (no scene files).
#
# A small floating toggle sits above everything at all times: that is the
# master autoplay on/off switch. Tapping it opens the settings panel.
# Everything is touch-sized for mobile and reads/writes the same config the
# agent consults live, so changes apply from the next turn.

const TAG := "PZX"

# Brain level names (index = YomihAI difficulty 0-5) and what each really does,
# taken from yomih/Difficulty.gd's LEVELS table.
const BRAIN_LEVELS := ["Super low", "Low", "Medium", "High", "Super high", "Max"]
const BRAIN_LEVEL_NOTES := [
	"≈30 simulations, 1.5 s cap — slips like a human on purpose (~30% of decisions). Warm-up level.",
	"≈45 simulations, 3 s — shallow 1-turn lookahead, timed parries, no slips.",
	"≈75 simulations, 7 s — thinks while you decide, matrix-first, learns your habits.",
	"≈150 simulations, 5 s — 2-turn combo lookahead, wider screening.",
	"≈200 simulations, 8 s — 3-turn lookahead, probes your best answers.",
	"Thinks until the analysis is complete — ~350 simulations/turn, up to 60 s, full search + oracle. The strongest; recommended.",
]
const BRAIN_PERS := ["Balanced", "Rushdown", "Zoner", "Turtle", "Chaos"]
const BRAIN_PERS_NOTES := [
	"Tuned defaults — no tilt.",
	"Wants to be close, presses initiative and the corner, a little reckless.",
	"Keeps its distance and values its projectiles.",
	"Takes damage personally, likes safe frame advantage, stays back.",
	"Balanced values, much looser choices (adds slips on top of the level's).",
]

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
var in_aggr = null    # LineEdit: aggression (0-1, typed; doubles as value indicator)
var in_def = null     # LineEdit: defense (0-1, typed)
var in_adapt = null   # LineEdit: adaptivity (0-1, typed)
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
var in_hmin = null       # LineEdit: min deliberation delay (ms, typed)
var in_hmax = null       # LineEdit: max deliberation delay (ms, typed)

# Brain tab (YomihAI simulation + Nash brain)
var sw_brain = null           # CheckButton: ai_mod
var brain_lvl_option = null   # OptionButton: level 0-5 (super low .. max)
var brain_pers_option = null  # OptionButton: personality 0-4
var lbl_brain_desc = null     # what the selected level does
var lbl_brain_pers_desc = null
var sw_brain_online = null    # CheckButton: ai_mod_online
var in_think = null           # LineEdit: think time (s)
var in_budget = null          # LineEdit: frame budget (ms)
var lbl_blend_val = null      # live value of the style blend slider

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

	# --- settings panel (tabbed: Agent / Brain / Styles / Personality) ---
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

	in_aggr = _num_row(root, "Aggression", "aggression", 0.5, 0.0, 1.0, false,
		"0–1 · how hard it presses. Recommended: 1.0 with the Max brain.")
	in_def = _num_row(root, "Defense", "defense", 0.6, 0.0, 1.0, false,
		"0–1 · how much it guards. Recommended: 1.0.")
	in_adapt = _num_row(root, "Adaptivity", "adaptivity", 0.5, 0.0, 1.0, false,
		"0–1 · how fast it learns your patterns. Recommended: 1.0.")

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

	# Tab 2: Brain — the YomihAI simulation + Nash-solver brain (v0.7.4+).
	var brain_scroll := ScrollContainer.new()
	brain_scroll.name = "Brain"
	brain_scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	brain_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	tabs.add_child(brain_scroll)

	var broot := VBoxContainer.new()
	broot.rect_min_size = Vector2(520, 0)
	broot.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	broot.add_constant_override("separation", 5)
	brain_scroll.add_child(broot)

	var btitle := Label.new()
	btitle.text = "PZX — Brain (YomihAI)"
	broot.add_child(btitle)
	_note(broot, "The brain simulates the match on ghost copies and solves a game-theory mix over its options. PZX clicks every choice — the same path human input takes, so online works. Level and personality apply at the next match.")

	sw_brain = _check(broot, "YomihAI brain (off = classic PZX brain)", "ai_mod", true)

	var lvl_label := Label.new()
	lvl_label.text = "Level"
	broot.add_child(lvl_label)
	brain_lvl_option = OptionButton.new()
	brain_lvl_option.name = "PZXBrainLevel"
	brain_lvl_option.focus_mode = Control.FOCUS_NONE
	brain_lvl_option.rect_min_size = Vector2(0, 44)
	brain_lvl_option.connect("item_selected", self, "_on_brain_lvl")
	for nm in BRAIN_LEVELS:
		brain_lvl_option.add_item(nm)
	broot.add_child(brain_lvl_option)

	lbl_brain_desc = Label.new()
	lbl_brain_desc.autowrap = true
	lbl_brain_desc.text = ""
	lbl_brain_desc.rect_min_size = Vector2(0, 40)
	broot.add_child(lbl_brain_desc)

	var bpers_label := Label.new()
	bpers_label.text = "Personality"
	broot.add_child(bpers_label)
	brain_pers_option = OptionButton.new()
	brain_pers_option.name = "PZXBrainPersonality"
	brain_pers_option.focus_mode = Control.FOCUS_NONE
	brain_pers_option.rect_min_size = Vector2(0, 40)
	brain_pers_option.connect("item_selected", self, "_on_brain_pers")
	for nm in BRAIN_PERS:
		brain_pers_option.add_item(nm)
	broot.add_child(brain_pers_option)

	lbl_brain_pers_desc = Label.new()
	lbl_brain_pers_desc.autowrap = true
	lbl_brain_pers_desc.text = ""
	lbl_brain_pers_desc.rect_min_size = Vector2(0, 32)
	broot.add_child(lbl_brain_pers_desc)

	sw_brain_online = _check(broot, "Use the brain in online matches", "ai_mod_online", true)

	in_think = _num_row(broot, "Think time (s)", "ai_mod_think_time", 8.0, 1.0, 60.0, false,
		"How long a finished brain keeps thinking before locking in. Recommended: 8. Max thinks until done (up to 60 s).")
	in_budget = _num_row(broot, "Frame budget (ms)", "ai_mod_frame_budget_ms", 12, 1.0, 50.0, true,
		"Thinking work per frame — lower keeps the game smoother. Recommended: 12. Applies from the next turn.")

	_refresh_brain()

	# Tab 3: Styles — pick the agent's playstyle persona, and optionally mix it.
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
	lbl_blend_val = Label.new()
	lbl_blend_val.text = "0%"
	lbl_blend_val.rect_min_size = Vector2(52, 0)
	blend_box.add_child(lbl_blend_val)

	_populate_styles()

	# Tab 4: Personality — the agent's whole character, plus pacing and display.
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
	in_hmin = _num_row(proot, "Min delay (ms)", "humanize_min_ms", 9500, 0.0, 60000.0, true,
		"Deliberation pause range, in milliseconds. Recommended: 9500. Keep min ≤ max.")
	in_hmax = _num_row(proot, "Max delay (ms)", "humanize_max_ms", 12000, 0.0, 60000.0, true,
		"Recommended: 12000.")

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
	var v := "payload 0.7.5"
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

# Small dim note under a control (recommended values, range explanations).
func _note(parent: Node, text: String) -> Label:
	var l := Label.new()
	l.text = text
	l.autowrap = true
	l.modulate = Color(1, 1, 1, 0.6)
	parent.add_child(l)
	return l

# Label + typed numeric input + note row. The input doubles as the value
# indicator: it shows the stored value and accepts a typed one — Enter or
# focus-out commits, clamped to [vmin, vmax], rounded for ints.
func _num_row(parent: Node, label_text: String, key: String, dflt, vmin: float, vmax: float, is_int: bool, note: String) -> LineEdit:
	var box := HBoxContainer.new()
	parent.add_child(box)
	var l := Label.new()
	l.text = label_text
	l.rect_min_size = Vector2(180, 0)
	box.add_child(l)
	var e := LineEdit.new()
	e.rect_min_size = Vector2(96, 36)
	var cur = float(dflt)
	if cfg != null:
		cur = float(cfg.get_flag(key, dflt))
	e.text = _fmt_num(cur, is_int)
	e.connect("text_entered", self, "_on_num_entered", [e, key, vmin, vmax, is_int])
	e.connect("focus_exited", self, "_on_num_exited", [e, key, vmin, vmax, is_int])
	box.add_child(e)
	if note != "":
		_note(parent, note)
	return e

func _on_num_entered(text: String, e: LineEdit, key: String, vmin: float, vmax: float, is_int: bool):
	_commit_num(e, key, vmin, vmax, is_int)

func _on_num_exited(e: LineEdit, key: String, vmin: float, vmax: float, is_int: bool):
	_commit_num(e, key, vmin, vmax, is_int)

func _commit_num(e: LineEdit, key: String, vmin: float, vmax: float, is_int: bool):
	if cfg == null or e == null:
		return
	var raw := String(e.text).strip_edges()
	if raw == "":
		# Nothing typed: fall back to the stored value.
		e.text = _fmt_num(float(cfg.get_flag(key, 0.0)), is_int)
		return
	var val := clamp(float(raw), vmin, vmax)
	if is_int:
		val = round(val)
		cfg.set_flag(key, int(val))
		e.text = str(int(val))
	else:
		cfg.set_flag(key, val)
		e.text = _fmt_num(val, is_int)
	print(TAG, ": ", key, " = ", e.text)

func _fmt_num(v: float, is_int: bool) -> String:
	if is_int:
		return str(int(v))
	# Untyped: keep away from the custom build's strict `:=` inference.
	var s = "%.2f" % v
	# Trim trailing zeros ("1.00" -> "1", "0.85" -> "0.85"); String has no
	# trim_zeros in Godot 3.
	while s.ends_with("0"):
		s = s.substr(0, s.length() - 1)
	if s.ends_with("."):
		s = s.substr(0, s.length() - 1)
	return s if s != "" else "0"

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

# --- Brain tab ---

func _on_brain_lvl(idx: int):
	if cfg == null:
		return
	if idx < 0 or idx >= BRAIN_LEVELS.size():
		return
	cfg.set_flag("ai_mod_difficulty", idx)
	print(TAG, ": brain level -> ", BRAIN_LEVELS[idx])
	_refresh_brain()

func _on_brain_pers(idx: int):
	if cfg == null:
		return
	if idx < 0 or idx >= BRAIN_PERS.size():
		return
	cfg.set_flag("ai_mod_personality", idx)
	print(TAG, ": brain personality -> ", BRAIN_PERS[idx])
	_refresh_brain()

func _refresh_brain():
	if cfg == null:
		return
	var lvl = clamp(int(cfg.get_flag("ai_mod_difficulty", 5)), 0, BRAIN_LEVELS.size() - 1)
	if brain_lvl_option != null:
		brain_lvl_option.select(int(lvl))
	if lbl_brain_desc != null:
		lbl_brain_desc.text = BRAIN_LEVEL_NOTES[int(lvl)]
	var pers = clamp(int(cfg.get_flag("ai_mod_personality", 0)), 0, BRAIN_PERS.size() - 1)
	if brain_pers_option != null:
		brain_pers_option.select(int(pers))
	if lbl_brain_pers_desc != null:
		lbl_brain_pers_desc.text = BRAIN_PERS_NOTES[int(pers)]
	if sw_brain != null:
		sw_brain.set_pressed_no_signal(bool(cfg.get_flag("ai_mod", true)))
	if sw_brain_online != null:
		sw_brain_online.set_pressed_no_signal(bool(cfg.get_flag("ai_mod_online", true)))
	if in_think != null:
		in_think.text = _fmt_num(float(cfg.get_flag("ai_mod_think_time", 8.0)), false)
	if in_budget != null:
		in_budget.text = _fmt_num(float(cfg.get_flag("ai_mod_frame_budget_ms", 12)), true)

func _refresh_agent_nums():
	if cfg == null:
		return
	if in_aggr != null:
		in_aggr.text = _fmt_num(float(cfg.get_flag("aggression", 0.5)), false)
	if in_def != null:
		in_def.text = _fmt_num(float(cfg.get_flag("defense", 0.6)), false)
	if in_adapt != null:
		in_adapt.text = _fmt_num(float(cfg.get_flag("adaptivity", 0.5)), false)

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
	if lbl_blend_val != null:
		lbl_blend_val.text = str(int(round(clamp(value, 0.0, 1.0) * 100.0))) + "%"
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
		# Godot 3's HSlider has no set_value_no_signal (the old call errored
		# on every refresh and never set the value): block signals around the
		# assignment instead.
		sl_blend.set_block_signals(true)
		sl_blend.value = clamp(float(cfg.get_flag("style_blend", 0.0)), 0.0, 1.0)
		sl_blend.set_block_signals(false)
	if lbl_blend_val != null:
		lbl_blend_val.text = str(int(round(clamp(float(cfg.get_flag("style_blend", 0.0)), 0.0, 1.0) * 100.0))) + "%"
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

func _refresh_humanize():
	if cfg == null:
		return
	if sw_humanize != null:
		sw_humanize.set_pressed_no_signal(bool(cfg.get_flag("humanize", true)))
	if in_hmin != null:
		in_hmin.text = _fmt_num(float(cfg.get_flag("humanize_min_ms", 9500)), true)
	if in_hmax != null:
		in_hmax.text = _fmt_num(float(cfg.get_flag("humanize_max_ms", 12000)), true)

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
	_refresh_agent_nums()
	_refresh_brain()
	_refresh_styles()
	_refresh_personality()
	_refresh_humanize()
	_apply_menu_visibility()
	if sw_master != null and cfg != null:
		sw_master.set_pressed_no_signal(bool(cfg.get_flag("agent_enabled", true)))
