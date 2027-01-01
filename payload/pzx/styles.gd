extends Reference
# Playstyle personas for the agent — the "Styles" tab.
#
# A style is a profile of scoring modifiers layered on top of the base
# heuristics and the learned models (adapt.gd / neural.gd). Selecting a style
# does not change what the agent is capable of detecting or doing; it changes
# what it *prefers* to do with that knowledge.
#
# Styles can also be MIXED: the agent keeps a primary and a secondary style and
# a blend amount, and the effective profile is a weighted average of the two.
# An "omni" blend averages every style at once. The neural net receives the
# effective profile as input, so it adapts its value estimates to the mix.
#
# Profiles are plain numbers, so they stay readable and tunable. A missing key
# falls back to a neutral value.

const TAG := "PZX"
const DEFAULT_STYLE := "balanced"
# Pseudo-style that blends every real style equally ("mix it all").
const OMNI := "omni"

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
	"combo",
	"zealot",
	"lab",
	"mahoraga",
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
#   press   pressure/stagnation drive (rewards staying aggressive & advancing)
#   enemy_adapt  per-enemy adaptation weight (learns this opponent's habits and
#                what actually works against them; scales the enemy-specific
#                model and exact counter-play)
const PROFILES := {
	"balanced": {
		"aggr": 1.0, "def": 1.0, "dmg": 1.0, "super": 1.0, "proj": 1.0,
		"grab": 1.0, "reach": 1.0, "combo": 0.5, "flashy": 0.0,
		"explore": 0.0, "risk": 1.0, "press": 1.0,
	},
	"flamboyant": {
		"aggr": 1.4, "def": 0.75, "dmg": 1.8, "super": 2.4, "proj": 0.8,
		"grab": 0.9, "reach": 0.8, "combo": 1.2, "flashy": 2.0,
		"explore": 0.12, "risk": 1.3, "press": 1.3,
	},
	"rushdown": {
		"aggr": 1.6, "def": 0.7, "dmg": 1.0, "super": 1.0, "proj": 0.5,
		"grab": 1.0, "reach": 0.6, "combo": 1.0, "flashy": 0.3,
		"explore": 0.05, "risk": 1.3, "press": 1.5,
	},
	"turtleneck": {
		"aggr": 0.6, "def": 1.8, "dmg": 0.8, "super": 0.8, "proj": 1.2,
		"grab": 0.6, "reach": 1.2, "combo": 0.4, "flashy": 0.0,
		"explore": 0.0, "risk": 0.6, "press": 0.5,
	},
	"zoner": {
		"aggr": 0.8, "def": 1.2, "dmg": 1.0, "super": 1.0, "proj": 2.0,
		"grab": 0.4, "reach": 1.8, "combo": 0.4, "flashy": 0.2,
		"explore": 0.05, "risk": 0.8, "press": 0.8,
	},
	"grappler": {
		"aggr": 1.2, "def": 0.9, "dmg": 1.2, "super": 1.2, "proj": 0.4,
		"grab": 2.2, "reach": 0.5, "combo": 1.2, "flashy": 0.4,
		"explore": 0.05, "risk": 1.1, "press": 1.1,
	},
	"punisher": {
		"aggr": 1.0, "def": 1.3, "dmg": 1.3, "super": 1.2, "proj": 0.8,
		"grab": 0.8, "reach": 1.0, "combo": 1.0, "flashy": 0.3,
		"explore": 0.05, "risk": 0.9, "press": 0.9,
	},
	"precision": {
		"aggr": 1.1, "def": 1.1, "dmg": 1.4, "super": 1.0, "proj": 1.0,
		"grab": 1.0, "reach": 1.2, "combo": 0.8, "flashy": 0.0,
		"explore": 0.0, "risk": 0.7, "press": 1.0,
	},
	"combo": {
		"aggr": 1.2, "def": 0.9, "dmg": 1.5, "super": 1.3, "proj": 0.6,
		"grab": 1.0, "reach": 0.7, "combo": 2.2, "flashy": 0.6,
		"explore": 0.05, "risk": 1.1, "press": 1.2,
	},
	"zealot": {
		"aggr": 2.0, "def": 0.4, "dmg": 1.2, "super": 1.4, "proj": 0.6,
		"grab": 1.1, "reach": 0.6, "combo": 0.9, "flashy": 0.8,
		"explore": 0.08, "risk": 1.6, "press": 1.8,
	},
	"lab": {
		"aggr": 1.0, "def": 1.0, "dmg": 0.8, "super": 1.0, "proj": 1.0,
		"grab": 1.0, "reach": 1.0, "combo": 0.6, "flashy": 0.2,
		"explore": 0.60, "risk": 1.0, "press": 1.0,
	},
	"mahoraga": {
		"aggr": 1.15, "def": 1.35, "dmg": 1.35, "super": 1.1, "proj": 1.0,
		"grab": 1.0, "reach": 1.25, "combo": 0.9, "flashy": 0.1,
		"explore": 0.12, "risk": 0.75, "press": 1.05, "enemy_adapt": 1.85,
	},
}

const DESCRIPTIONS := {
	"balanced": "Well-rounded. Presses a little, respects threats, no extreme bias. The best starting point.",
	"flamboyant": "All flash, all finisher: hunts big damage, spends supers freely, and loves knockdowns, wall slams, launches, multi-hit combos and super-cinematics. Highest style, highest risk — but it closes kills fastest when it connects.",
	"rushdown": "Relentless pressure. Fast attacks, gets in face, walks you down. High risk, high reward, barely blocks.",
	"turtleneck": "Patience personified. Blocks and parries, zones a little, and waits for you to overextend before punishing.",
	"zoner": "Controls the space. Throws projectiles, keeps its distance, and pokes with reach so you can't get in.",
	"grappler": "Close the gap and smash. Lives for grabs, command grabs and the carries that follow them.",
	"punisher": "Bait-and-punish. Whiffs an attack on purpose, waits for your recovery, then hits with the biggest thing available.",
	"precision": "Efficiency engine. Maximizes safe damage, minimizes whiffs and risk, values plus-on-block and cancellable options.",
	"combo": "Combo carry. Chains hit-confirm follow-ups into the largest possible damage string; rewards routes that keep you grounded in a rotation.",
	"zealot": "Everything forward, nothing held back. Maximum aggression, minimum defense — it would rather trade than back down.",
	"lab": "The scientist. Deliberately tries rare moves to learn your habits and its own tools faster. Best for training the agent.",
	"mahoraga": "Precision + adaptation. Reads this specific enemy, keeps what works against them and discards what they block, parry or dodge. Every move they lean on gets countered by height, timing and type, so the same trick stops working on it.",
	"omni": "A blend of every style at once — flashy, safe, zoning, grabby, combo-heavy. The agent samples its whole toolbox; great for watching it adapt.",
}

func order() -> Array:
	return ORDER.duplicate()

# All selectable entries including the omni mix (for dropdowns).
func selectable() -> Array:
	var out := ORDER.duplicate()
	out.append(OMNI)
	return out

func is_valid(name: String) -> bool:
	return name == OMNI or PROFILES.has(name)

func default_style() -> String:
	return DEFAULT_STYLE

# Neutral fallback profile (also the base for blending).
func _neutral() -> Dictionary:
	return {
		"aggr": 1.0, "def": 1.0, "dmg": 1.0, "super": 1.0, "proj": 1.0,
		"grab": 1.0, "reach": 1.0, "combo": 0.5, "flashy": 0.0,
		"explore": 0.0, "risk": 1.0, "press": 1.0, "enemy_adapt": 1.0,
	}

func profile(name: String) -> Dictionary:
	if name == OMNI:
		return omni_profile()
	var base := _neutral()
	if PROFILES.has(name):
		var p = PROFILES[name]
		if typeof(p) == TYPE_DICTIONARY:
			for k in p:
				base[k] = p[k]
	return base

# Average of every real style — the "mix it all" profile.
func omni_profile() -> Dictionary:
	var neutral := _neutral()
	var acc := {}
	for k in neutral:
		acc[k] = 0.0
	var n := 0
	for nm in ORDER:
		var p = PROFILES[nm]
		if typeof(p) != TYPE_DICTIONARY:
			continue
		n += 1
		for k in neutral:
			acc[k] = float(acc[k]) + float(p.get(k, neutral[k]))
	if n > 0:
		for k in acc:
			acc[k] = float(acc[k]) / float(n)
	return acc

# Weighted average of two profiles. t=0 -> a, t=1 -> b.
func blend(a: Dictionary, b: Dictionary, t: float) -> Dictionary:
	t = clamp(t, 0.0, 1.0)
	var out := _neutral()
	for k in a:
		var av := float(a.get(k, 0.0))
		var bv := float(b.get(k, 0.0))
		out[k] = av * (1.0 - t) + bv * t
	# Make sure keys only in b are covered.
	for k in b:
		if not a.has(k):
			out[k] = float(b[k])
	return out

func describe(name: String) -> String:
	if DESCRIPTIONS.has(name):
		return String(DESCRIPTIONS[name])
	return ""

func title(name: String) -> String:
	if name == OMNI:
		return "Omni (mix of all)"
	return name.capitalize()