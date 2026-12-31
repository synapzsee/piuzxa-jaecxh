extends Reference
# Playstyle personas for the agent — the "Styles" tab.
#
# A style is a profile of scoring modifiers layered on top of the base
# heuristics and the learned models (adapt.gd / neural.gd). Selecting a style
# does not change what the agent is capable of detecting or doing; it changes
# what it *prefers* to do with that knowledge. Every decision is re-biased by
# the active profile, so the same move database can produce a reckless
# showboat, a patient turtle, or a projectile zoner.
#
# Profiles are plain numbers (see apply in agent.gd), so they stay readable and
# tunable. A missing key falls back to a neutral 1.0 / 0.0.

const TAG := "PZX"
const DEFAULT_STYLE := "balanced"

# Ordered so the menu lists them stably (Godot 3 dict order is not guaranteed).
const ORDER := [
	"balanced",
	"flamboyant",
	"rushdown",
	"turtleneck",
	"zoner",
	"grappler",
	"punisher",
	"precision",
	"lab",
]

# Modifier keys:
#   aggr    aggression multiplier (scales offense bonuses)
#   def     defense multiplier (scales defense bonuses)
#   dmg     weight on a move's expected damage
#   super   willingness to spend supers
#   proj    projectile preference
#   grab    grab/throw preference
#   reach   spacing/reach suitability weight
#   combo   follow-up (combo continuation) preference
#   flashy  dramatic-move preference (knockdown, wall slam, super flash,
#           multi-hit, launch, big damage)
#   explore exploration bonus (variety / faster learning)
#   risk    risk tolerance (low = more defensive when threatened)
const PROFILES := {
	"balanced": {
		"aggr": 1.0, "def": 1.0, "dmg": 1.0, "super": 1.0, "proj": 1.0,
		"grab": 1.0, "reach": 1.0, "combo": 0.5, "flashy": 0.0,
		"explore": 0.0, "risk": 1.0,
	},
	"flamboyant": {
		"aggr": 1.3, "def": 0.8, "dmg": 1.6, "super": 2.0, "proj": 0.8,
		"grab": 0.8, "reach": 0.8, "combo": 1.0, "flashy": 1.5,
		"explore": 0.10, "risk": 1.2,
	},
	"rushdown": {
		"aggr": 1.6, "def": 0.7, "dmg": 1.0, "super": 1.0, "proj": 0.5,
		"grab": 1.0, "reach": 0.6, "combo": 1.0, "flashy": 0.3,
		"explore": 0.05, "risk": 1.3,
	},
	"turtleneck": {
		"aggr": 0.6, "def": 1.8, "dmg": 0.8, "super": 0.8, "proj": 1.2,
		"grab": 0.6, "reach": 1.2, "combo": 0.4, "flashy": 0.0,
		"explore": 0.0, "risk": 0.6,
	},
	"zoner": {
		"aggr": 0.8, "def": 1.2, "dmg": 1.0, "super": 1.0, "proj": 2.0,
		"grab": 0.4, "reach": 1.8, "combo": 0.4, "flashy": 0.2,
		"explore": 0.05, "risk": 0.8,
	},
	"grappler": {
		"aggr": 1.2, "def": 0.9, "dmg": 1.2, "super": 1.2, "proj": 0.4,
		"grab": 2.2, "reach": 0.5, "combo": 1.2, "flashy": 0.4,
		"explore": 0.05, "risk": 1.1,
	},
	"punisher": {
		"aggr": 1.0, "def": 1.3, "dmg": 1.3, "super": 1.2, "proj": 0.8,
		"grab": 0.8, "reach": 1.0, "combo": 1.0, "flashy": 0.3,
		"explore": 0.05, "risk": 0.9,
	},
	"precision": {
		"aggr": 1.1, "def": 1.1, "dmg": 1.4, "super": 1.0, "proj": 1.0,
		"grab": 1.0, "reach": 1.2, "combo": 0.8, "flashy": 0.0,
		"explore": 0.0, "risk": 0.7,
	},
	"lab": {
		"aggr": 1.0, "def": 1.0, "dmg": 0.8, "super": 1.0, "proj": 1.0,
		"grab": 1.0, "reach": 1.0, "combo": 0.6, "flashy": 0.2,
		"explore": 0.60, "risk": 1.0,
	},
}

const DESCRIPTIONS := {
	"balanced": "Well-rounded. Presses a little, respects threats, no extreme bias.",
	"flamboyant": "All flash: big damage, supers, knockdowns, wall slams, multi-hit combos and launches. Style over safety.",
	"rushdown": "Relentless pressure. Fast attacks, gets in face, high risk high reward.",
	"turtleneck": "Patience. Blocks and parries, zones a little, waits for you to slip.",
	"zoner": "Controls space. Throws projectiles, keeps distance, pokes with reach.",
	"grappler": "Close the gap and throw. Grabs, command grabs and combo carries.",
	"punisher": "Waits for a whiff, then hits you with the biggest thing available.",
	"precision": "Efficiency. Maximizes safe damage, minimizes whiffs and risk.",
	"lab": "Experiments. Tries rare moves to learn your habits faster. Great for training the agent.",
}

func order() -> Array:
	return ORDER.duplicate()

func is_valid(name: String) -> bool:
	return PROFILES.has(name)

func default_style() -> String:
	return DEFAULT_STYLE

# Full profile with neutral fallbacks for any missing key.
func profile(name: String) -> Dictionary:
	var base := {
		"aggr": 1.0, "def": 1.0, "dmg": 1.0, "super": 1.0, "proj": 1.0,
		"grab": 1.0, "reach": 1.0, "combo": 0.5, "flashy": 0.0,
		"explore": 0.0, "risk": 1.0,
	}
	if PROFILES.has(name):
		var p = PROFILES[name]
		if typeof(p) == TYPE_DICTIONARY:
			for k in p:
				base[k] = p[k]
	return base

func describe(name: String) -> String:
	if DESCRIPTIONS.has(name):
		return String(DESCRIPTIONS[name])
	return ""

# Friendly title for the menu.
func title(name: String) -> String:
	return name.capitalize()