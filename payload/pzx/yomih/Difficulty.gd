# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Phase 8: difficulty levels and personalities.
#
# Difficulty is how hard the AI thinks and how often it slips, never which moves it
# may use (hiding move types, General AI's approach, makes it play unlike a person):
#   sims          work target (v0.4): simulations it runs before locking in (sooner if its
#                 analysis is complete), however long this machine takes; a slow machine
#                 waits longer instead of playing weaker. Never before a human locks in.
#   think_cap     with "sims": how long a finished brain holds its lock-in while the
#                 player still decides; without (Max): seconds of thinking at most
#   top_k         opponent replies (and own options) weighed in the matrix
#   look_depth    turns followed through combos (0 = no lookahead)
#   timed_parries parries timed to the opponent's attacks by simulation
#   habits        learns and exploits the opponent's habits (if "Learn my habits" is on)
#   mistake_rate  chance per decision of a human-like slip: a move drawn by how good it
#   mistake_temp  looks (softmax, temperature in HP points), so near-misses are likely
#                 and blunders into a KO almost never
#   extra_probes  screening probes picked from the first screening stage: 1 = the
#                 opponent's most dangerous move (by result, not speed), 2 = also their
#                 block, 3 = also their best approach (dash, jump), 4 = also their best
#                 evasion (roll, dodge) (MatrixBrain._add_extra_probes)
#   matrix_first  with "sims": the target is met only once the matrix is solved
#                 (MatrixBrain.matrix_first)
#   look_budget, look_cells, punish_cells, punish_attacks
#                 how wide the lookahead searches (MatrixBrain's constants by default)
#   oracle_rounds double oracle rounds per turn: add the replies (every variant, free
#                 cancel, reverse) that beat the solved mix, re-solve (MatrixBrain ORACLE)
#   population    expects a human to play like the players in the reports (ai/PopulationModel.gd)
#   complete      think until the analysis is complete, however long the opponent takes
#                 to lock in (up to Settings complete_think_cap); the others answer
#                 within a short grace after the opponent locks in
# "Max" thinks to completion (since 2026-09-29), with a search narrow enough to finish.
#
# A personality tilts what the AI values (evaluator weights, see Evaluator) and, for
# Chaos, how loosely it plays. Values are overrides on top of Evaluator.DEFAULT_WEIGHTS.

const LEVELS = [
	# Very Easy (was Easy until v0.3.0)
	{"sims": 30, "think_cap": 1.5, "top_k": 4, "look_depth": 0, "timed_parries": false, "habits": false, "mistake_rate": 0.30, "mistake_temp": 150.0},
	# Easy (was Normal until v0.3.0): 3 s, its cap even against a human. No slips since
	# 2026-11-14 (was 15%), nor the levels above: only Very Easy (and Chaos) slip.
	{"sims": 45, "population": true, "think_cap": 3.0, "top_k": 5, "look_depth": 1, "timed_parries": true, "habits": false, "mistake_rate": 0.0, "mistake_temp": 100.0},
	# Normal: tuned for ~7 s, about how long players take to lock in on a real decision
	# (v0.2.1 reports: 18% within 3 s, 33% within 5 s; it thinks while they do).
	# Easy's search with a 7 s cap: 2026-11-15 A/Bs at 7 s found nothing better (look
	# depth 2: 53-47 in 100 games; Hard's and Expert's settings: 24-26 each in 50).
	# Habits on since v0.4 (most players play Normal): the population model plus this
	# match's habits predicts players better than the population alone (held-out log-loss
	# 1.140 vs 1.181, docs/REVIEW-2026-11-22-difficulty.md).
	{"sims": 75, "matrix_first": true, "population": true, "think_cap": 7.0, "top_k": 5, "look_depth": 1, "timed_parries": true, "habits": true, "mistake_rate": 0.0, "mistake_temp": 100.0},
	# Work targets (v0.4, the user's choice of three sets): Very Easy to Normal near the
	# median sims per decision in v0.3.x reports (31, 44, 69); Hard and Expert well above it
	# (68, 57), so their wider searches finish. Estimated waits after the player locks in,
	# median / 90th percentile turn: Normal 0.4 / 6.5 s, Hard 3.8 / 18 s, Expert 7.8 / 30 s.
	# Hard
	{"sims": 150, "matrix_first": true, "population": true, "think_cap": 5.0, "top_k": 6, "look_depth": 2, "timed_parries": true, "habits": true, "mistake_rate": 0.0, "mistake_temp": 60.0}, # no slips since 2026-11-14 (was 6%)
	# Expert
	{"sims": 200, "matrix_first": true, "population": true, "think_cap": 8.0, "top_k": 6, "look_depth": 3, "timed_parries": true, "habits": true, "mistake_rate": 0.0, "mistake_temp": 40.0, "extra_probes": 2, "oracle_rounds": 0}, # no slips since 2026-11-14 (was 2%); no oracle since v0.4.3: it ran before lookahead and used up the turn
	# Max: Expert's search, thought through until done (the others stop soon after the
	# player locks in), at most 15 s. Until v0.3.0 it searched wider (top 8, every movement
	# column, 4 probes, lookahead 400, 4 oracle rounds + 2 after lookahead) and never
	# finished within its 25 s: players waited ~9 s a turn and it won 1 of 19. Lab,
	# uncapped: that took a median 607 sims a turn (p90 1241); this takes ~350. The
	# oracle rounds after lookahead changed nothing (docs/REVIEW-2026-10-01.md), and one
	# sweep of every opponent variant could take 700+ sims, hence "oracle_sweep".
	{"population": true, "think_cap": 15.0, "top_k": 6, "look_depth": 3, "timed_parries": true, "habits": true, "mistake_rate": 0.0, "mistake_temp": 40.0, "complete": true, "extra_probes": 2,
		"oracle_rounds": 1, "oracle_post": 0, "oracle_sweep": 100, "focus": 0.7},
]

const PERSONALITIES = [
	# Balanced: the tuned defaults.
	{"weights": {}, "mistake_rate": 0.0},
	# Rushdown: wants to be close, presses initiative and the corner, a little reckless.
	{"weights": {"closeness": 80.0, "caution": -0.15, "initiative": 45.0, "corner": 120.0}, "mistake_rate": 0.0},
	# Zoner: keeps its distance and values its projectiles.
	{"weights": {"closeness": -80.0, "projectile": 35.0, "caution": 0.1}, "mistake_rate": 0.0},
	# Turtle: takes damage personally, likes safe frame advantage, stays back a bit.
	{"weights": {"caution": 0.4, "closeness": -20.0, "frame_adv": 4.0}, "mistake_rate": 0.0},
	# Chaos: balanced values, much looser choices (added to the level's slips).
	{"weights": {}, "mistake_rate": 0.2, "mistake_temp": 250.0},
]

static func level(index) -> Dictionary:
	return LEVELS[int(clamp(index, 0, LEVELS.size() - 1))]

static func personality(index) -> Dictionary:
	return PERSONALITIES[int(clamp(index, 0, PERSONALITIES.size() - 1))]

# Applies a level and personality to a MatrixBrain and its evaluator.
static func apply(brain, evaluator, level_index, personality_index):
	var lv = level(level_index)
	var pe = personality(personality_index)
	evaluator.set_weights(pe.weights)
	brain.top_k = lv.top_k
	brain.look_depth = lv.look_depth # never above MatrixBrain.MAX_LOOK_DEPTH (ghosts are allocated for that)
	if brain.look_depth <= 0:
		brain.lookahead = false
	brain.timed_parries = lv.timed_parries
	if not lv.habits:
		brain.opponent_model = null
	brain.mistake_rate = min(lv.mistake_rate + pe.mistake_rate, 0.6)
	brain.mistake_temp = max(lv.mistake_temp, pe.get("mistake_temp", 0.0))
	brain.think_cap = lv.think_cap
	brain.sims_target = lv.get("sims", 0)
	brain.matrix_first = lv.get("matrix_first", false)
	brain.think_to_completion = lv.get("complete", false)
	brain.extra_probes = lv.get("extra_probes", 0)
	brain.look_budget = lv.get("look_budget", brain.LOOK_SIM_BUDGET)
	brain.look_cells = lv.get("look_cells", brain.MAX_LOOK_CELLS)
	brain.punish_cells = lv.get("punish_cells", brain.PUNISH_CELLS)
	brain.punish_attacks = lv.get("punish_attacks", brain.PUNISH_ATTACKS)
	brain.all_movement_columns = lv.get("all_movement_columns", false)
	brain.oracle_rounds = lv.get("oracle_rounds", 0)
	brain.population = lv.get("population", false)
	brain.oracle_post_rounds = lv.get("oracle_post", brain.ORACLE_POST_ROUNDS)
	brain.oracle_sweep_sims = lv.get("oracle_sweep", 0)
	brain.focus_rate = lv.get("focus", 0.0)
