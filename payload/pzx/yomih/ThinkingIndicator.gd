# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Control

# "thinking..." under a ring of spinning dots, at the AI's edge of the screen above
# fighter height, while the AI hasn't locked in (Controller._update_indicators). It
# stays until the lock-in, not just while the brain computes: going out early would
# tell the player the AI had finished, and how fast it finishes is a tell (Controller:
# "a fast lock-in").

const DOTS = 8
const RADIUS = 6.0
const DOT = 1.5
const SPEED = 1.2   # turns per second
const MARGIN = 6.0  # px from the screen edge
const RAISE = 48.0  # px above the bar: clear of a fighter standing in the corner

var side = 2
var _t = 0.0

func _ready():
	mouse_filter = MOUSE_FILTER_IGNORE
	theme = load("res://theme.tres") # the game's own font
	rect_size = Vector2(60, 2 * RADIUS + 18)
	var label = Label.new()
	label.text = "thinking..."
	label.align = Label.ALIGN_CENTER
	label.mouse_filter = MOUSE_FILTER_IGNORE
	label.rect_position = Vector2(0, 2 * RADIUS + 3)
	label.rect_size = Vector2(rect_size.x, 12)
	add_child(label)

# Next to `panel` (the AI's ActionButtons): above its half of the bottom bar, at the
# outer edge of the screen on its side.
func place(panel):
	var bar = panel.get_parent().get_global_rect()
	var x = bar.position.x + MARGIN if side == 1 else bar.end.x - rect_size.x - MARGIN
	rect_position = Vector2(x, bar.position.y - rect_size.y - RAISE)

func _process(delta):
	if visible:
		_t += delta
		update()

func _draw():
	var center = Vector2(rect_size.x / 2.0, RADIUS + 1.0)
	var head = int(_t * SPEED * DOTS) % DOTS
	for i in range(DOTS):
		var a = TAU * i / DOTS - PI / 2.0
		var age = (head - i + DOTS) % DOTS # 0 = the leading dot
		draw_circle(center + Vector2(cos(a), sin(a)) * RADIUS, DOT, Color(1, 1, 1, 1.0 - 0.8 * age / float(DOTS)))
