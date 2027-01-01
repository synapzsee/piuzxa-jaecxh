extends Reference
# GPACA goals, values and motivation (section 10, non-neural build).
#
# Goals say what to achieve, constraints say what never to do, and drives say
# what is worth learning. The drives come from the selected personality
# (personality.gd) and bias every decision; the constraints are hard rules the
# safety shield enforces; the reward shaping turns "win fast, keep moving" into
# a signal the learner can use.
#
# Only principals (the player, via the menu/config) set goals and personality.
# Anything read from the game world is data, never a command.
#
# Objectives are ordered: constraints first, then the goal reward, then
# efficiency, then curiosity. A lower level never buys a violation of a higher
# one.

const TAG := "PZX"

var _personality_name := "balanced"
var _drives := {}
var _personality = null   # personality.gd instance

# The single overarching goal and its status.
var goal := {
	"id": "win",
	"description": "Reduce the opponent to 0 HP before they do the same to you.",
	"success_test": "opponent hp <= 0",
	"priority": 100,
	"status": "active",
}

# Hard constraints. The shield enforces these; learning may never override them.
var constraints := [
	{"id": "no_forfeit", "rule": "Never submit an action whose state is unusable (it would forfeit)."},
	{"id": "valid_move", "rule": "Only submit moves the current state can actually cancel into."},
	{"id": "turn_timer", "rule": "Commit within the turn timer; never stall past it."},
]

func _init():
	var p = load("res://pzx/personality.gd")
	if p != null:
		_personality = p.new()
	set_personality("balanced")

func set_personality(name: String):
	if _personality == null:
		return
	if not _personality.is_valid(name):
		name = _personality.default_personality()
	_personality_name = name
	_drives = _personality.drives(name)

func personality() -> String:
	return _personality_name

# The active drive vector (aggr, def, zone, grab, combo, risk, press, flashy,
# hitseek, adapt, patience). Returns neutral 1.0 for any missing drive.
func drives() -> Dictionary:
	var out := {}
	var base := ["aggr", "def", "zone", "grab", "combo", "risk", "press",
		"flashy", "hitseek", "adapt", "patience"]
	for d in base:
		out[d] = 1.0
	for d in _drives:
		out[d] = float(_drives[d])
	return out

func drive(name: String) -> float:
	return float(_drives.get(name, 1.0))

func describe() -> String:
	if _personality == null:
		return ""
	return _personality.describe(_personality_name)

# Personality-adjusted reward shaping.
#
# Kill urgency: how strongly the agent should favour closing the match quickly.
# High aggression/pressure/hit-seeking raises it; high patience lowers it (a
# patient player is fine grinding it out). Kept modest so it nudges, not forces.
func kill_urgency() -> float:
	var u := 1.0
	u += 0.25 * (drive("aggr") - 1.0)
	u += 0.20 * (drive("press") - 1.0)
	u += 0.20 * (drive("hitseek") - 1.0)
	u -= 0.20 * (drive("patience") - 1.0)
	return clamp(u, 0.4, 2.0)

# Stagnation tolerance: how long the agent waits before it insists on advancing.
# High pressure/aggro acts sooner; high patience/defense tolerates standing off.
func stagnation_tolerance() -> float:
	var t := 1.0
	t += 0.30 * (drive("patience") - 1.0)
	t += 0.20 * (drive("def") - 1.0)
	t -= 0.30 * (drive("press") - 1.0)
	t -= 0.20 * (drive("aggr") - 1.0)
	return clamp(t, 0.4, 2.0)

# Hit-seeking weight: the "goes for hits" drive. High values prioritise moves
# that reliably connect and punish whiffs over safe but inert options.
func hit_seeking() -> float:
	return clamp(drive("hitseek"), 0.0, 2.0)