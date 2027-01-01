extends Reference
# Personalities — the agent's whole playing character, in three depth tiers.
#
# A personality is a vector over eleven behavioral "drives" plus a name and a
# one-line description. The drives bias every decision (they feed the goals /
# motivation module and the arbiter), so picking a personality genuinely changes
# how the agent fights, not just a label.
#
# Tiers control how many presets you get to choose from:
#   Easy   -> the first 11 (broad, obvious archetypes)
#   Medium -> the first 26 (adds nuance and hybrids)
#   Hard   -> all 51 (the most thorough, finely-tuned set)
# The list is ordered broad -> fine-grained, so a higher tier is a superset.
#
# Drive scale: 0.0 = absent, 1.0 = neutral, 2.0 = extreme.

const TAG := "PZX"

# Drive order (index matters — every personality vector uses this order).
const DRIVES := [
	"aggr",     # aggression: pressure and attack
	"def",      # defense: block, parry, turtle
	"zone",     # zoning: projectiles and spacing
	"grab",     # grabs, throws, command grabs
	"combo",    # combo extensions and hit-confirm chains
	"risk",     # risk tolerance: big commitments
	"press",    # pressure / forward drive (anti-stagnation)
	"flashy",   # style: supers, big moves, drama
	"hitseek",  # hit-seeking: land hits, punish whiffs
	"adapt",    # adaptivity: explore and learn
	"patience", # patience: wait for the opening
]

const TIER_CUTOFFS := {"easy": 11, "medium": 26, "hard": 51}
const DEFAULT_PERSONALITY := "balanced"

# [name, description, drives[11]] — ordered broad -> fine-grained.
# Easy = entries 0..10, Medium = 0..25, Hard = 0..50.
const PERSONALITIES := [
	# ---- Easy (11): broad archetypes ----
	["balanced", "Fights evenly: attacks when safe, defends when threatened, no extreme habit.",
		[1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0]],
	["brawler", "Lives in your face. Heavy hits, grabs, and pressure; barely blocks.",
		[1.6, 0.6, 0.4, 1.4, 1.0, 1.3, 1.5, 1.1, 1.2, 0.8, 0.6]],
	["zoner", "Keeps you out with projectiles and pokes, then closes when you commit.",
		[0.8, 1.1, 1.8, 0.5, 0.7, 0.8, 0.8, 0.8, 1.0, 1.0, 1.3]],
	["turtler", "Blocks, parries, and waits. Makes you earn every approach.",
		[0.6, 1.8, 1.0, 0.6, 0.7, 0.6, 0.5, 0.6, 0.9, 0.9, 1.7]],
	["rushdown", "Fast attacks nonstop. Won't let you stand still or breathe.",
		[1.7, 0.5, 0.4, 0.8, 1.1, 1.4, 1.8, 0.9, 1.3, 0.8, 0.5]],
	["grappler", "Walks through fire to throw you. Command grabs carry the round.",
		[1.3, 0.9, 0.4, 1.9, 1.1, 1.2, 1.3, 1.0, 1.1, 0.8, 0.9]],
	["showboat", "Maximum style: supers, wall slams, and the biggest move on the button.",
		[1.3, 0.7, 0.7, 0.8, 1.2, 1.4, 1.2, 2.0, 1.1, 0.9, 0.7]],
	["counter", "Parks itself and waits. Eats your attack, returns it harder.",
		[0.9, 1.5, 0.8, 0.7, 1.0, 0.9, 0.6, 0.9, 1.2, 1.0, 1.8]],
	["comboartist", "One hit is never enough. Confirms into the longest route it can find.",
		[1.1, 0.9, 0.6, 0.8, 2.0, 1.0, 1.1, 1.2, 1.3, 0.9, 1.0]],
	["scientist", "Tries the unusual on purpose. Studies you and adapts mid-match.",
		[1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 0.9, 1.0, 2.0, 1.2]],
	["mahoraga", "Adapts until the same move never works twice. Reads this enemy's habits, counters them by height, timing and type, and drops whatever they block or parry.",
		[1.15, 1.35, 1.0, 1.0, 1.0, 0.75, 1.05, 0.6, 1.4, 1.95, 1.25]],

	# ---- Medium (12-26): nuance and hybrids ----
	["hitrun", "Strikes, backs off, repeats. You can't reach it and it keeps chipping.",
		[1.1, 1.2, 1.4, 0.6, 0.9, 0.9, 0.9, 0.8, 1.2, 1.1, 1.4]],
	["pressuremonster", "Total offense. Every second you're neutral is a second it's pressing.",
		[1.8, 0.4, 0.4, 0.9, 1.2, 1.5, 1.9, 1.0, 1.4, 0.8, 0.4]],
	["spacecontrol", "Owns neutral. Pokes keep you at the exact distance it wants.",
		[0.9, 1.2, 1.7, 0.6, 0.8, 0.9, 1.0, 0.8, 1.1, 1.1, 1.5]],
	["antiair", "Punishes every jump. The sky is closed to you.",
		[1.0, 1.3, 1.1, 0.6, 0.9, 0.9, 0.9, 0.9, 1.3, 1.0, 1.4]],
	["okizeme", "Controls your wake-up. Keeps you down and makes guessing lethal.",
		[1.3, 0.9, 0.8, 1.0, 1.4, 1.1, 1.3, 1.0, 1.4, 0.9, 1.0]],
	["pillar", "Wins the long war. Absorbs pressure and grinds you down with attrition.",
		[0.8, 1.6, 1.0, 0.7, 0.8, 0.7, 0.6, 0.7, 1.0, 1.0, 1.8]],
	["trickster", "Same timing, different result. Mixed-ups you can't read before they hit.",
		[1.2, 0.9, 0.9, 1.0, 1.1, 1.3, 1.1, 1.3, 1.1, 1.3, 1.0]],
	["purist", "Clean and efficient. No wasted motion, no greedy options.",
		[1.1, 1.2, 1.1, 0.8, 1.0, 0.7, 1.0, 0.6, 1.2, 1.0, 1.4]],
	["berserker", "Everything forward, nothing held back. Trades its health for your health.",
		[2.0, 0.3, 0.4, 0.9, 1.1, 1.8, 1.9, 1.2, 1.4, 0.7, 0.3]],
	["sentinel", "Disciplined guard. Takes nothing you haven't earned three times over.",
		[0.7, 1.7, 0.9, 0.6, 0.8, 0.6, 0.5, 0.6, 1.1, 1.0, 1.9]],
	["combobreaker", "Ends your strings before they start. Lives on the interrupt.",
		[1.2, 1.3, 0.9, 0.7, 0.9, 1.0, 1.1, 0.8, 1.4, 1.1, 1.4]],
	["puppeteer", "Herds you into the corner, then closes the exit.",
		[1.1, 1.1, 1.5, 0.8, 1.0, 1.0, 1.2, 0.9, 1.1, 1.1, 1.3]],
	["bursty", "Saves burst and reversals, then spends them exactly when it matters.",
		[1.0, 1.4, 0.9, 0.7, 0.9, 1.0, 0.9, 1.1, 1.1, 1.0, 1.5]],
	["meterbanker", "Builds super, waits, then ends you with it at the worst moment.",
		[1.0, 1.2, 1.0, 0.8, 1.0, 0.9, 0.8, 1.5, 1.0, 1.0, 1.6]],
	["adapter", "Watches what works on you and keeps doing exactly that.",
		[1.1, 1.1, 1.0, 0.9, 1.0, 1.0, 1.1, 0.9, 1.2, 1.8, 1.2]],

	# ---- Hard (27-51): thorough, finely tuned ----
	["duelist", "Optimal spacing and clean trades. Wins the individual exchanges on merit.",
		[1.2, 1.2, 1.2, 0.8, 1.0, 0.9, 1.1, 0.8, 1.3, 1.1, 1.4]],
	["storm", "Multi-hit overwhelm. Comes out in waves you can't establish against.",
		[1.5, 0.7, 0.6, 0.7, 1.6, 1.2, 1.5, 1.3, 1.4, 0.9, 0.7]],
	["bulwark", "Nearly impenetrable. Chips you down and punishes any overextend.",
		[0.7, 1.9, 1.0, 0.6, 0.8, 0.6, 0.6, 0.6, 1.1, 1.0, 1.9]],
	["lurker", "Hides its patterns, then punishes the smallest lapse in attention.",
		[1.0, 1.3, 1.0, 0.8, 1.0, 0.9, 0.8, 0.8, 1.4, 1.2, 1.7]],
	["meteor", "Compresses damage into single decisive bursts.",
		[1.3, 0.8, 0.7, 0.8, 1.4, 1.3, 1.2, 1.7, 1.2, 0.9, 0.9]],
	["phantom", "Slips through attacks. Uses invincibility and evasion instead of guarding.",
		[1.1, 1.0, 1.0, 0.8, 1.0, 1.2, 1.1, 1.0, 1.2, 1.2, 1.3]],
	["executioner", "Seals the kill. Turns any advantage into a finished round.",
		[1.3, 1.0, 0.9, 0.9, 1.2, 1.1, 1.3, 1.1, 1.6, 1.0, 1.1]],
	["savant", "Reads frame data like text. Wins on advantage others miss.",
		[1.1, 1.2, 1.1, 0.8, 1.2, 0.9, 1.1, 0.8, 1.3, 1.4, 1.4]],
	["wildcard", "Deliberately unpredictable. Hard to set a game plan against.",
		[1.2, 1.0, 1.0, 1.0, 1.1, 1.3, 1.2, 1.2, 1.1, 1.7, 1.0]],
	["grandmaster", "Technical perfection. Fundamentals executed without waste.",
		[1.2, 1.3, 1.2, 0.9, 1.1, 0.9, 1.2, 0.8, 1.3, 1.2, 1.5]],
	["ravager", "Relentless damage. Doesn't give you room to reset.",
		[1.7, 0.5, 0.5, 0.9, 1.3, 1.4, 1.7, 1.1, 1.4, 0.8, 0.5]],
	["oracle", "Pre-empts your options. Seems to act before you commit.",
		[1.1, 1.2, 1.1, 0.9, 1.0, 1.0, 1.0, 0.9, 1.3, 1.6, 1.4]],
	["vanguard", "Forward-most pressure. Lives at the distance where you're most uncomfortable.",
		[1.5, 0.8, 0.5, 0.9, 1.1, 1.3, 1.7, 1.0, 1.3, 0.9, 0.7]],
	["anchor", "Back-corner defense and the counter-punch that follows.",
		[0.9, 1.5, 1.1, 0.7, 0.9, 0.8, 0.7, 0.8, 1.2, 1.1, 1.6]],
	["alchemist", "Converts tiny advantages into rounds. Never throws one away.",
		[1.1, 1.2, 1.1, 0.8, 1.1, 0.8, 1.0, 0.7, 1.3, 1.2, 1.5]],
	["tempest", "Aerial game. Jump-ins and air-to-air control the overhead.",
		[1.3, 0.9, 0.8, 0.7, 1.2, 1.2, 1.3, 1.2, 1.2, 1.0, 1.0]],
	["wraith", "Elusive. Avoids trades it can't win and stays where it's hardest to hit.",
		[1.0, 1.3, 1.2, 0.7, 0.9, 1.0, 0.9, 0.9, 1.1, 1.3, 1.5]],
	["inquisitor", "Probes with safe options, then punishes the reaction you couldn't suppress.",
		[1.1, 1.2, 1.2, 0.8, 1.0, 0.9, 1.0, 0.8, 1.4, 1.3, 1.5]],
	["monarch", "Dictates the pace. You play at the speed it chooses.",
		[1.2, 1.2, 1.3, 0.9, 1.1, 1.0, 1.2, 1.0, 1.2, 1.2, 1.5]],
	["saboteur", "Breaks your rhythm and your combos. Disrupts more than it strikes.",
		[1.0, 1.3, 1.0, 0.8, 0.9, 1.0, 1.1, 0.8, 1.3, 1.3, 1.4]],
	["zenith", "Peak efficiency. Every action earns its place; nothing is wasted.",
		[1.2, 1.2, 1.2, 0.9, 1.1, 0.9, 1.1, 0.7, 1.3, 1.2, 1.5]],
	["juggernaut", "Armored and advancing. Trades through your best plan.",
		[1.6, 0.9, 0.5, 0.9, 1.1, 1.5, 1.5, 1.2, 1.2, 0.8, 0.7]],
	["mirage", "Ambiguous timing and mixed intent. The same input means different things.",
		[1.1, 1.0, 1.0, 0.9, 1.0, 1.2, 1.1, 1.2, 1.1, 1.4, 1.2]],
	["sentinelprime", "The perfect guard. Counts your attempts and ends the count.",
		[0.8, 1.8, 1.0, 0.7, 0.9, 0.7, 0.6, 0.7, 1.2, 1.1, 1.8]],
	["omnarch", "No weakness to exploit. Blends every tool at full strength.",
		[1.3, 1.3, 1.3, 1.2, 1.3, 1.2, 1.3, 1.3, 1.3, 1.3, 1.3]],
]

func tiers() -> Array:
	return ["easy", "medium", "hard"]

func count_for_tier(tier: String) -> int:
	if TIER_CUTOFFS.has(tier):
		return int(TIER_CUTOFFS[tier])
	return PERSONALITIES.size()

func is_valid(name: String) -> bool:
	for p in PERSONALITIES:
		if String(p[0]) == name:
			return true
	return false

func default_personality() -> String:
	return DEFAULT_PERSONALITY

# Preset names available at a tier (ordered).
func presets(tier: String) -> Array:
	var n := count_for_tier(tier)
	n = min(n, PERSONALITIES.size())
	var out := []
	for i in range(n):
		out.append(String(PERSONALITIES[i][0]))
	return out

func entry(name: String):
	for p in PERSONALITIES:
		if String(p[0]) == name:
			return p
	return null

func describe(name: String) -> String:
	var e = entry(name)
	if e == null:
		return ""
	return String(e[1])

func title(name: String) -> String:
	return name.capitalize()

# Drive vector for a personality, as a Dictionary keyed by drive name.
# Missing/invalid names fall back to neutral (1.0) so nothing breaks.
func drives(name: String) -> Dictionary:
	var out := {}
	for i in range(DRIVES.size()):
		out[DRIVES[i]] = 1.0
	var e = entry(name)
	if e != null and typeof(e[2]) == TYPE_ARRAY:
		var vals = e[2]
		for i in range(min(vals.size(), DRIVES.size())):
			out[DRIVES[i]] = float(vals[i])
	return out

# Blend two personalities' drive vectors by t (0 -> a, 1 -> b).
func blend_drives(a: Dictionary, b: Dictionary, t: float) -> Dictionary:
	t = clamp(t, 0.0, 1.0)
	var out := {}
	for d in DRIVES:
		var av := float(a.get(d, 1.0))
		var bv := float(b.get(d, 1.0))
		out[d] = av * (1.0 - t) + bv * t
	return out