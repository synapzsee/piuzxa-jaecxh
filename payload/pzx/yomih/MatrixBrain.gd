# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends "res://pzx/yomih/Thinker.gd"

# The real brain: plays each turn as the simultaneous-move game it is.
#
# Both players choose at once, so the right answer is a *mix* over moves (like rock-
# paper-scissors), not "the best move against one guess". Each turn:
#
#   1. SCREEN   one representative per move, for BOTH sides, simulated against a few
#               principled probes from the other side (hold, their fastest attack,
#               their defence). O(A + B) simulations instead of O(A * B).
#   2. MATRIX   our rows: the best answer to each probe (so the answer to their fastest
#               attack, usually a block, is always considered), the best defensive
#               option, then the best on average; their top K by screening. Every cell
#               simulated, most promising first, with screening results reused. Parries
#               timed to each attack column are added as rows.
#   3. REFINE   the moves the solution actually mixes get their data variants (aim,
#               distance, reverse, free cancel, refinement neighbours) as extra rows,
#               plus (6c) aims led to where the opponent's likely moves take them.
#   3a. ORACLE  double oracle (McMahan et al. 2003): every opponent candidate (all data
#               variants, free cancels, reverses) is simulated against the moves we'd
#               play, and every one of ours against their likely moves. Any that beats
#               the solution by more than ORACLE_EPS joins the matrix, which is re-solved;
#               repeat until none does (then no candidate counters the mix) or
#               oracle_rounds. Screening only picks where this starts.
#   3b. LOOKAHEAD (Phase 6) cells are scored when both fighters can act again, capped
#               at MAX_TICKS. Mid-combo the defender can't act, so that scores the
#               attacker as if it stopped after one hit. For the most likely cells we
#               simulate to the next decision point instead; if someone is stuck in a
#               combo there, a small next-turn matrix (attacker: hold + fastest attacks;
#               defender: a few DI directions + burst) is solved from that position and
#               its value replaces the cell's. Then (6b) the most likely line of each
#               such combo is followed further, up to MAX_LOOK_DEPTH turns, and values
#               are backed up along it.
#   4. SOLVE    regret matching+ gives both sides' mixed strategies; we sample our move
#               from ours. Unpredictable where it's a real guessing game, decisive where
#               one option dominates, and it re-rolls after an undo.
#   5. CHECK    (measurement only, Settings exploit_check) every opponent candidate (all
#               data variants, free cancels, reverses) is simulated against the moves we
#               would play, and the best counter's gain over the solved value is logged
#               ("CHECK {...}", scripts/exploit_report.py). The decision doesn't change.
#
# One simulation serves both sides (the evaluation is zero-sum). It's all anytime: if
# thinking time runs out, missing cells are estimated from screening and the current
# matrix is solved anyway.

const Simulator = preload("res://pzx/yomih/Simulator.gd")
const LegalMoves = preload("res://pzx/yomih/LegalMoves.gd")
const Candidates = preload("res://pzx/yomih/Candidates.gd")
const MatrixSolver = preload("res://pzx/yomih/MatrixSolver.gd")
const OpponentModel = preload("res://pzx/yomih/OpponentModel.gd")
const PopulationModel = preload("res://pzx/yomih/PopulationModel.gd")

const MAX_TICKS = 60
const TOP_K = 6
const SOLVER_ITERATIONS = 400
const SOLVER_GAP = 1.0          # ...or until the mix is within this many HP of unexploitable
const SUPPORT = 0.08            # mix weight above which a move counts as "played"
const PURIFY = 0.10             # moves below this share of the mix are dropped (solver residue;
                                # vs Cowboy, Cyborg rolled an 8% ClapJump over a 68% parry and took 296)...
const PURIFY_SLACK = 5.0        # ...only if that leaves the mix at most this many HP easier to counter
                                # (an unconditional cut cost a median 14-23 HP per decision)
const MAX_REFINE_ROWS = 8       # variant rows added in refinement
const SCREEN_TEMPERATURE = 12.0 # fallback pick when thinking stopped mid-screening
const SCREEN_PROBES_MINE = 2    # opponent probes each of our moves is screened against
const SCREEN_PROBES_THEIRS = 1  # our probes each of their moves is screened against
const MAX_TIMED_PARRIES = 4     # timed-parry rows per parry move (one per distinct timing)
const MAX_LEAD_ROWS = 4         # lead aims: extra rows aimed at the opponent's predicted position
const LEAD_COLUMNS = 2          # lead aims: opponent moves (most likely first) to lead toward
const LEAD_MIN_ANGLE = 8.0      # lead aims: skip leads within this many degrees of the plain aim
const LEAD_BASES = 3            # lead aims: aimed moves to lead (played ones first, then best expected)
const MAX_LOOK_CELLS = 3        # lookahead: most likely cells continued past their turn
const MAX_LOOK_DEPTH = 3        # lookahead: turns past the current one along a combo line
const LOOK_SIM_BUDGET = 100     # lookahead: simulations per turn at most (starts no new line past it)
const PUNISH_CELLS = 3          # lookahead: cells where one side recovers first, continued too
const PUNISH_ATTACKS = 3        # ...the side that recovered first tries its fastest attacks (+ hold)
const PUNISH_MIN_GAP = 5        # ...when it recovers at least this many frames before the other
const LOOK_ATTACKS = 4          # lookahead: attacker's fastest attacks considered (+ hold)
const LOOK_MAX_OTHER = 2        # lookahead: stuck defender's non-hold options (bursts)
const LOOK_DI = [[0, 0], [100, 0], [-100, 0], [0, -100], [0, 100]] # stuck defender's DI
const MODEL_COLUMNS = 2         # opponent model: extra columns for habits outside the top K
const MODEL_COLUMN_SHARE = 0.25 # ...for categories with at least this share of observations
const MODEL_COLUMN_MIN_OBS = 3.0
const RISK_HP = 80.0            # exploiting may cost at most this much per turn (x confidence)
                                # against a perfect counter to our shifted mix
const MIN_EXPLOIT_GAIN = 15.0   # ...and only if it gains at least this much vs the prediction,
const EXPLOIT_RISK_PER_GAIN = 1.0 # ...and risks (worst case) at most this many HP per HP gained
# Undo retries (docs/REVIEW-2026-11-22-difficulty.md): the player has seen the move we
# played here before. On 8.5k retries they changed move 88% of the time, toward its
# counters, while we repeated it 65%; retried turns lost 22 HP each. So we expect a
# counter to the shown move (softmax over their gain against it) and shift toward the
# answer to that, within a risk budget like the habit model's.
const RETRY_TEMP = 40.0         # HP: how sharply players find the best counter
const RETRY_RISK_HP = 120.0     # shifting may cost at most this much vs a perfect counter
# Population model (ai/PopulationModel.gd, scripts/population_fit.py): how humans in the
# reports played in this situation. It's the opponent model's prior, worth this many
# observations (held-out players: 30 best, ahead of 10 and 100; the old prior weight 3 did
# worse than the population alone). Calibrated, so it's trusted from the first turn:
const POP_PRIOR_WEIGHT = 30.0
# How far to bet on it before the player has shown anything (x RISK_HP = 40 HP of
# worst-case risk per turn). v0.4.0-0.4.2 matches drew 0.3, 0.5 or 0.8 at random and 0.5
# won most (docs/REVIEW-2026-12-13-v0.4.md).
const POP_CONFIDENCE = 0.5
var pop_confidence = POP_CONFIDENCE
const POP_COLUMN_SHARE = 0.08   # categories humans play at least this often get a column...
const POP_COLUMNS = 2           # ...at most this many added
const HABIT_PROBE_MIN_OBS = 4.0 # opponent model: screen our moves against their habitual move
const HABIT_PROBE_SHARE = 0.4   # ...once it is this share of what they do in this situation
const HABIT_RATE = 0.7          # lab habit bot: how often it plays its habit when it can
const SCREEN2_SHARE = 0.5       # staged screening: share of our moves tested vs the 2nd+ probes
const SCREEN2_MIN = 8           # ...but at least this many (plus every defensive move)
const ORACLE_EPS = 10.0         # double oracle: a reply joins the matrix if it beats the solution by this (HP)
const ORACLE_ADD = 3            # ...at most this many new rows and columns per round
const ORACLE_Y_MIN = 0.03       # ...our replies are tested against their columns played at least this much
const ORACLE_POST_ROUNDS = 2    # ...and up to this many more rounds after lookahead rescored the matrix
const ORACLE_PRE_ROUNDS = 1     # fast oracle: rounds before lookahead (the rest after it)
const ORACLE_LIKELY_MASS = 0.9  # fast oracle: our replies face their columns covering this much of their mix
const ORACLE_LIKELY_MAX = 4     # ...at most this many

enum Stage { SCREEN, MATRIX, REFINE, ORACLE, LOOKAHEAD, CHECK, DONE }
enum Task { SIM, PARRY, REPLAY, CONT, SCREEN2, CHECK }

var rng = RandomNumberGenerator.new()
var catalogs = null
var evaluator = null
var range_model = null

var my_id = 0
var opp_id = 0
var stage = Stage.DONE
var mine = []                 # my candidates
var theirs = []               # opponent candidates
var my_reps = []              # indices into mine: one per move (per DI when stuck)
var their_reps = []
var _their_probes = []        # theirs indices our moves were screened against
var _screen_mine = {}         # mine index -> [sum of my score, n]
var _screen_theirs = {}       # theirs index -> [sum of THEIR score, n]
var rows = []                 # matrix rows: indices into mine
var cols = []                 # matrix columns: indices into theirs
var _cache = {}               # _key(mi, tj) -> my score
var _spent_bar = {}           # mi -> true: a root simulation of it ended with less super meter
var _gap = {}                 # _key(mi, tj) -> frames we were actionable before them (negative: after)
var _free_turn = {}           # _key(mi, tj) -> the cell's free_turn term (Evaluator.last_free_turn)
var _punish_roots = {}        # cell keys whose lookahead is a punish search (teaches the PunishModel)
var _parry_pending = 0
var _parry_timings = {}       # parry action -> [{count, low}]
var _refine_rows_added = 0
var _start_hp = [0, 0]
var _start_distance = 0.0
var last_solution = null      # {x, y, value} of the last solve, for describe()

var lookahead = true          # Phase 6 continuation values (off for A/B baselines)
var lead_aims = false         # Phase 6c aims at predicted positions (brain kind "matrix_lead")
var punish_lookahead = true   # continue cells where one side recovers first (off: "matrix_nopunish")
var old_projectile_owner = false # lab A/B: simulate with the projectile owner bug (before 2026-11-26)
var midmove_nodes = true       # ...and where one side is still 5+ frames into its move (lab A/B: false = before 2026-11-26)
# 2026-09-30 solver fixes: alternating RM+, safe purify (and Evaluator.WIN 3000, set by
# the controller). Off: lab baseline "matrix_pre1".
var solver_fixes = true
# 2026-11-13: blocks screened against the attack first, fallback pick weighs it (see
# _fallback_value). Off: lab baseline "matrix_oldfallback".
var safe_fallback = true
var _my_hold = -1            # mine index of our hold probe (their moves are screened vs it)
var _their_paths = {}         # theirs index -> opponent positions while we hold: [[tick, Vector2]]
var _lead_rows = []           # mine indices of the lead-aim rows added this turn
var look_catalogs = []        # per lookahead level: fighter id -> MoveCatalog bound to that level's ghost
var _look_jobs = []           # lines waiting to be expanded, breadth-first
var _look_nodes = {}          # var2str(line) -> solved node
var _look_active = null       # {line, node?}: the line being replayed / expanded
var _look_original = {}       # cell key -> its one-turn score, for stats
var _look_stats = {"cells": 0, "combos": 0, "punishes": 0, "updated": 0, "delta": 0.0, "depth": 0}
var _look_sims = 0            # lookahead simulations this turn (capped by LOOK_SIM_BUDGET)

var opponent_model = null     # Phase 7: OpponentModel of the opponent (null = play equilibrium)

# Phase 8 difficulty (ai/Difficulty.gd sets these; the defaults are full strength).
var top_k = TOP_K             # opponent replies / own options weighed in the matrix
var look_budget = LOOK_SIM_BUDGET # lookahead simulations per turn at most
var look_cells = MAX_LOOK_CELLS   # most likely cells continued
var punish_cells = PUNISH_CELLS   # cells where one side recovers first, continued
var punish_attacks = PUNISH_ATTACKS # fastest attacks (and as many best-rated) the side that recovered first tries
var all_movement_columns = false  # Max: every opponent movement option is a matrix column
var look_depth = MAX_LOOK_DEPTH
var timed_parries = true
var mistake_rate = 0.0        # chance per decision of a softmax slip (see _slip)
var mistake_temp = 40.0       # its temperature, HP points
var think_cap = 1000.0        # seconds; the Controller applies it
var use_slider_time = false   # Controller: while the opponent decides, think up to think_time, past think_cap
var think_to_completion = false # Max: don't cut thinking short when the opponent locks in
# Difficulty "matrix_first": the work target is met only once the matrix is solved. By
# count alone, a turn with many moves could reach it mid-screening and play the
# fallback: 26% of v0.3.2 neutral turns, -18.8 HP each vs +2 (REVIEW-2026-11-28).
var matrix_first = false
var extra_probes = 0          # screening probes chosen from first-stage results (see _add_extra_probes)
var _slipped = ""

# Throughput (weakness: thinking cut short). Staged screening tests every move against
# the first probe (hold) and only the promising ones against the others; hurry() (the
# opponent locked in) drops the rest of screening so the matrix gets simulated.
var staged_screening = true
var _hurry = false
var habits = {}               # lab habit bot: bucket -> category it plays HABIT_RATE of the time
var _bucket = ""              # the opponent's situation this turn (OpponentModel.bucket)
var _col_category = {}        # theirs index -> OpponentModel.category
var _last_M = null            # the filled matrix of the last _solve()
var _exploit = null           # this turn's exploitation, for describe()
var retry_shown = ""          # set by the Controller: the move we played on this tick before an undo
var retry_cats = []           # ...and [their category, ours] on that try (the population model's retry context)
var super_bonus = 0.0         # Settings super_use: HP points added to our supers when solving (0 = none)
var population = false        # Difficulty "population": expect human-like play (vs humans only)
var prev_mine = "start"       # set by the Controller: last turn's categories (population context)
var opp_char = ""             # the opponent's character, as match reports name it (Controller)
var prev_theirs = "start"
var _pop = {}                 # this turn's population prediction {category: p}
var _retry = null             # this turn's retry shift {t, gain, x}, for describe()/record()
var _committed = false        # we're mid-move this turn (the opponent sees what we're doing)
var _habit_played = ""
var _timed_parry_rows = {}    # mine indices of parries timed from parry probes
var _retimed = ""             # describe(): how finish() retimed an untimed parry

# Exploitability check (measurement only; the Controller sets it from Settings).
var exploit_check = false
# Measurement (Settings stage_report): after each batch of thinking, the mix we'd play if
# we stopped there; at the decision each is scored against the final matrix, so the log
# says how much every stage was worth ("STAGES", scripts/stage_report.py).
var stage_report = false
var _stage_snaps = []         # [label, sims so far, usec so far, mix by row]
var _check_scores = {}        # _key(mi, tj) -> my score, cells outside the matrix (kept out of _cache
                              # so the check can't change the solve it is measuring)
var check_result = null       # this turn's measurement (see _report_check)

var oracle_rounds = 0         # double oracle rounds per turn (Difficulty; 0 = off)
var oracle_post_rounds = ORACLE_POST_ROUNDS # ...more after lookahead (Difficulty "oracle_post")
var oracle_sweep_sims = 0     # ...simulations per sweep of their candidates at most (0 = all)
var fast_oracle = true        # pruned our side + danger order + lookahead first (off: "matrix_fulloracle")
var _oracle = {}              # this turn: {rounds, cols, rows, done} for describe()/record()
var _looked = false           # lookahead has run this turn (it runs once; the oracle re-checks after it)
var _prof = {}                # this turn: stage name -> [simulations, CPU usec] (describe/record)
var _solve_prof = [0, 0]      # this turn: [solver runs, CPU usec], main matrix and lookahead nodes
var _dirty = true             # the matrix changed since the last _solve()
var _unknown = 0              # cells the last _solve() had to estimate

# 2026-11-15 (docs/AUDIT-2026-11-14.md), each a brain field so a lab "level" override
# can switch it off for an A/B:
var partial_oracle = true     # L1: a cut-short oracle sweep still adds the counters it found
var spread_refine = true      # L3: refinement rows are shared among the moves we play
var carry_over = true         # L2: screening order and the fallback pick use `history`
var old_reach = false         # lab A/B baseline: this brain's RangeModel forgets as before B3 (Controller)
# L2: how each of our moves usually screens, kept across turns (the Controller keeps it
# across undo): situation (OpponentModel.bucket of us) -> move -> [vs hold, n, vs their
# attack probe, n], running averages relative to that turn's baseline (_turn_baseline).
var history = {}
var _my_bucket = ""
var _base_now = 0.0           # this turn's baseline, for reading `history`
var use_idle_time = true      # L4: analysis complete and the opponent still deciding: carry on (_more_work)
var _bonus = 0                # ...how many times this turn
var focus_rate = 0.0          # Difficulty "focus"
var _focus = -1               # theirs index of this turn's focus column, or -1
var _focus_at = 0             # sims_run when it started
var _terms = {}               # cell key -> its one-turn evaluator terms (focus record)
const BONUS_MAX = 3

func _init(seed_value, simulator_, catalogs_, ghost_index_, evaluator_).(simulator_, ghost_index_):
	rng.seed = seed_value
	catalogs = catalogs_
	evaluator = evaluator_

func begin(my_id_, my_legal: Array, opp_legal: Array):
	reset_work()
	my_id = my_id_
	opp_id = 3 - my_id
	var live = simulator.live
	_start_hp = [live.p1.hp, live.p2.hp]
	var a = live.p1.get_pos()
	var b = live.p2.get_pos()
	_start_distance = Vector2(float(a.x) - float(b.x), float(a.y) - float(b.y)).length()
	_cache.clear()
	_spent_bar.clear()
	_gap.clear()
	_free_turn.clear()
	_punish_roots.clear()
	_screen_mine.clear()
	_screen_theirs.clear()
	_parry_timings.clear()
	_parry_pending = 0
	_refine_rows_added = 0
	_their_probes = []
	rows = []
	cols = []
	last_solution = null
	_look_jobs = []
	_look_nodes.clear()
	_look_active = null
	_look_original.clear()
	_look_stats = {"cells": 0, "combos": 0, "punishes": 0, "updated": 0, "delta": 0.0, "depth": 0}
	_look_sims = 0
	_my_hold = -1
	_their_paths.clear()
	_lead_rows = []
	_col_category.clear()
	_exploit = null
	_retry = null
	_habit_played = ""
	_timed_parry_rows.clear()
	_retimed = ""
	_slipped = ""
	_hurry = false
	_check_scores.clear()
	check_result = null
	_oracle = {"rounds": 0, "cols": [], "rows": [], "done": false}
	_looked = false
	_prof = {}
	_solve_prof = [0, 0]
	_dirty = true
	_bonus = 0
	_focus = -1
	_terms.clear()
	_stage_snaps = []
	_bucket = OpponentModel.bucket(live, live.get_player(opp_id))
	var me = live.get_player(my_id)
	_my_bucket = OpponentModel.bucket(live, me)
	_committed = me.busy_interrupt and not me.is_in_hurt_state()
	_pop = PopulationModel.predict(PopulationModel.keys(_bucket, prev_theirs, _start_distance, prev_mine, opp_char)) if population else {}

	mine = Candidates.coarse(live.get_player(my_id), catalogs[my_id], my_legal)
	theirs = Candidates.coarse(live.get_player(opp_id), catalogs[opp_id], opp_legal)
	my_reps = _representatives(mine)
	their_reps = _representatives(theirs)
	if my_reps.size() <= 1 or theirs.empty():
		stage = Stage.DONE
		return

	stage = Stage.SCREEN
	# Screening budget: our moves vs the opponent's two most telling probes (hold, their
	# fastest attack); their moves only need a rough ranking, so they face our hold only.
	# About (2A + B) simulations. More probes cost more than they help within a turn's
	# time; the matrix stage then tests the promising pairs directly.
	var their_probes = _first(_probes(theirs, their_reps, live.get_player(opp_id)), SCREEN_PROBES_MINE)
	var my_probes = _first(_probes(mine, my_reps, live.get_player(my_id)), SCREEN_PROBES_THEIRS)
	# Screening only tests our moves against a couple of stock replies, so the answer
	# to a habit might never make the matrix. A confident habit becomes a probe too.
	var habit = _habit_probe()
	if habit >= 0 and not habit in their_probes:
		their_probes.append(habit)
	# Against a human, the attack probe is the attack players of this character pick most
	# here (PopulationModel.moves), not the fastest one: blocks and the rest are then
	# screened against what's coming. Same number of probes.
	var likely = _likely_move("attack") if not _pop.empty() else -1
	if likely >= 0 and their_probes.size() >= 2 and not likely in their_probes and _category_of(their_probes[1]) == "attack":
		their_probes[1] = likely
	_their_probes = their_probes
	_my_hold = my_probes[0] if mine[my_probes[0]].action == "Continue" else -1
	# Blocks look poor against someone holding; their worth is against the attack. Test
	# them (and standing still) against it before anything else, a few sims, so a turn
	# that runs out of time during screening still knows what blocking is worth (see
	# _fallback_value). Queued after the sweep below, they rarely ran on short turns.
	var attack = _their_attack_probe() if safe_fallback else -1
	var early = {} # cells queued here; the sweeps below skip them (a repeat counts twice)
	if attack >= 0:
		for mi in _defensive(my_reps):
			# A block whose usual worth is known needs no head start: the fallback reads
			# it from `history`, and these few sims go to moves that have none yet.
			var e = _history_of(mi) if carry_over else null
			if e != null and e[1] > 0 and e[3] > 0:
				continue
			early[_key(mi, their_probes[0])] = [mi, their_probes[0]]
			early[_key(mi, attack)] = [mi, attack]
		if _my_hold >= 0:
			early[_key(_my_hold, attack)] = [_my_hold, attack]
		for key in early:
			queue.push([Task.SIM, early[key][0], early[key][1]], -1.0)
	# Moves never screened in this situation first, then the usually best ones: a turn cut
	# short has then covered the moves most worth knowing about, not the first in the list.
	var order = _history_order(my_reps) if carry_over else my_reps
	for k in range(order.size()):
		if not early.has(_key(order[k], their_probes[0])):
			queue.push([Task.SIM, order[k], their_probes[0]], k * 0.0001)
	for tj in their_reps:
		if not early.has(_key(my_probes[0], tj)):
			queue.push([Task.SIM, my_probes[0], tj], 0.5)
	if staged_screening and (their_probes.size() > 1 or extra_probes > 0):
		# Once every move has faced the first probe, pick which face the others (and,
		# on higher levels, add probes chosen from the first stage's results).
		queue.push([Task.SCREEN2], 0.9)
	else:
		for p in range(1, their_probes.size()):
			for mi in my_reps:
				queue.push([Task.SIM, mi, their_probes[p]], float(p))
	for p in range(1, my_probes.size()):
		for tj in their_reps:
			queue.push([Task.SIM, my_probes[p], tj], float(p) + 0.5)

# The opponent has locked in: little time is left, so skip the rest of screening and
# get to the matrix (its cells are what the decision is made from).
func hurry():
	_hurry = true
	if _bonus > 0: # only extra work is left (_more_work): drop it and lock in
		queue.clear()
		_look_jobs = []

# Max: a second pass once the opponent is ready, on focus_rate of turns. Starts over
# with one column, every candidate of ours as a row, timed parries, refinement and
# lookahead on the best cells; no oracle. Returns true if it took the pass.
func focus(input) -> bool:
	if focus_rate <= 0.0 or my_reps.size() <= 1 or theirs.empty() or rng.randf() >= focus_rate:
		return false
	var extra = input.extra if input.extra is Dictionary else {}
	var c = {"action": input.action, "data": input.data, "extra": extra, "combo": [],
		"reverse": bool(extra.get("reverse", false)), "feint": bool(extra.get("feint", false))}
	c["key"] = "%s|%s|r%d|f%d|%s" % [c.action, var2str(c.data).replace("\n", ""), int(c.reverse), int(c.feint),
		var2str(extra.get("DI", {"x": 0, "y": 0})).replace("\n", "")]
	_focus = -1
	for k in range(theirs.size()):
		if theirs[k].key == c.key:
			_focus = k
			break
	if _focus < 0:
		theirs.append(c)
		_focus = theirs.size() - 1
	_focus_at = sims_run
	_exploit = null # the earlier pass's: describe()/record() would report it
	settle()
	queue.clear()
	_look_jobs = []
	_look_active = null
	_look_sims = 0
	_looked = false
	_parry_pending = 0
	cols = [_focus]
	rows = range(mine.size())
	_dirty = true
	_queue_missing_cells(rows, cols, 10.0)
	if timed_parries:
		_queue_parry_probes(8.0)
	stage = Stage.MATRIX
	return true

# The three best rows of the focus pass: [move, final value, its one-turn evaluator
# terms (HP, rounded)]. The value differs from the terms' sum when lookahead rescored it
# or a super bonus applies.
func _focus_top() -> Array:
	# The values the solver used (super bonus included) when they're current, so the
	# pick is among them.
	var solved = _last_M != null and _last_M.size() == rows.size() and cols.size() == 1
	var ranked = []
	for i in range(rows.size()):
		var key = _key(rows[i], _focus)
		if _cache.has(key):
			ranked.append([_last_M[i] if solved else _cache[key], rows[i], key])
	ranked.sort_custom(self, "_by_value_desc")
	var out = []
	for n in range(min(3, ranked.size())):
		var terms = {}
		var t = _terms.get(ranked[n][2], {})
		for name in t:
			if abs(t[name]) >= 0.5:
				terms[name] = int(round(t[name]))
		out.append([_cand_text(mine[ranked[n][1]]), int(round(ranked[n][0])), terms])
	return out

# Staged screening, second stage: the best half of our moves by their result against
# the first probe (at least SCREEN2_MIN), plus every defensive move (a block is poor
# against hold and exactly the answer to an attack, so it must face the attack probe).
func _queue_screen2():
	if _hurry:
		return
	_add_extra_probes()
	var keep = _top(my_reps, _screen_mine, int(max(SCREEN2_MIN, ceil(my_reps.size() * SCREEN2_SHARE))))
	for mi in _defensive(my_reps):
		if not mi in keep:
			keep.append(mi)
	for p in range(1, _their_probes.size()):
		for mi in keep:
			if not _cache.has(_key(mi, _their_probes[p])): # blocks vs the attack ran first
				queue.push([Task.SIM, mi, _their_probes[p], true], float(p))

# Extra probes (Expert: 2, Max: 4), picked from how the opponent's moves did against our
# hold in the first stage, i.e. by what they achieve, not by speed (a slower move
# with more reach, armour or a disjoint can beat a faster one):
#   1. their most dangerous move that isn't a probe yet;
#   2. their best block (holding doesn't block in this game: blocking is its own move,
#      so a move that's safe against hold can still be blocked and punished);
#   3. their best approach (dash, jump) and 4. their best evasion (roll, dodge), so our
#      moves are also tested against them moving rather than only holding or attacking.
func _add_extra_probes():
	if extra_probes <= 0:
		return
	var ranked = _top(their_reps, _screen_theirs, their_reps.size())
	for tj in ranked:
		if not tj in _their_probes and theirs[tj].action != "Continue" and _mean(_screen_theirs, tj) != -INF:
			_their_probes.append(tj)
			break
	# Approaching (dash, jump) and evading (roll, dodge) are separate probes: one slot
	# for both went to Roll, and the dash in that punished Lariat was never tested.
	var kinds = [["block"], ["move", "jump"], ["dodge"]]
	for k in range(min(extra_probes - 1, kinds.size())):
		for tj in ranked:
			if tj in _their_probes or _mean(_screen_theirs, tj) == -INF:
				continue
			if _category_of(tj) in kinds[k]:
				_their_probes.append(tj)
				break

# True once the essentials are done (the matrix, timed parries included, is simulated).
# The controller lets us keep thinking a little after the opponent locks in until then.
func essential_done() -> bool:
	return stage >= Stage.REFINE

func work_done() -> bool:
	return .work_done() and (not matrix_first or essential_done())

func finish() -> Dictionary:
	_learn_punishes()
	if my_reps.size() <= 1:
		return Candidates.input_of(mine[0]) if not mine.empty() else _hold()
	_update_history()
	if not habits.empty():
		var habit = _habit_pick()
		if habit >= 0:
			return Candidates.input_of(mine[habit])
	if rows.empty():
		return _retime_parry(_pick_from_screening(), null)
	_use_partial_sweep()
	var solution = _solve()
	var x = _played_mix(solution)
	if exploit_check:
		_report_check(solution, x)
	if stage_report:
		_report_stages(x)
	var pick = _sample(x)
	if mistake_rate > 0.0 and rng.randf() < mistake_rate:
		pick = _slip(solution, pick)
	if super_probe:
		_probe_supers(rows[pick])
	return _retime_parry(rows[pick], solution)

# --- Super probe (Settings super_probe; lab measurement only) -----------------------
# Supers are almost never played even when they reach the matrix. Suspected: their
# payoff (missiles, lasers, traps) lands after a cell is scored, while the meter is
# charged at once. Each legal super and the move actually picked are simulated against
# the opponent holding, scored as usual and again once every object is gone
# ([action, usual, settled, settled ticks]). Runs after deciding, on its own ghost.
var super_probe = false
var _super_probe_result = []

func _probe_supers(pick_mi):
	_super_probe_result = []
	if _their_probes.empty():
		return
	var fighter = simulator.live.get_player(my_id)
	var probe_rows = [pick_mi]
	for mi in my_reps:
		var state = fighter.state_machine.get_state(mine[mi].action)
		var level = state.get("super_level_") if state != null else null
		if level != null and int(level) > 0 and not "InstantCancel" in mine[mi].action and not mi in probe_rows:
			probe_rows.append(mi)
	if probe_rows.size() <= 1:
		return
	var g = simulator.ghost(20 + my_id)
	for mi in probe_rows:
		var inputs = {}
		inputs[my_id] = Candidates.input_of(mine[mi])
		inputs[opp_id] = Candidates.input_of(theirs[_their_probes[0]])
		simulator.restore(g)
		var usual = _score(g, simulator.play(g, inputs, MAX_TICKS, Simulator.Stop.WHEN_BOTH_READY))
		simulator.restore(g)
		var r = simulator.play(g, inputs, 240, Simulator.Stop.SETTLED)
		_super_probe_result.append([mine[mi].action, int(round(usual)), int(round(_score(g, r))), r.ticks])

# The mix finish() samples from: the equilibrium, shifted toward a habit's counter if
# the opponent model says so, minus solver residue.
func _played_mix(solution) -> PoolRealArray:
	var x = solution.x
	if _focus >= 0:
		return _purified(x)
	var retry = _retry_solution(solution)
	if retry != null:
		x = retry.x
	elif opponent_model != null or not _pop.empty():
		var exploiting = _exploit_solution(solution)
		if exploiting != null:
			x = exploiting.x
	return _purified(x)

# --- Stage report (Settings stage_report; measurement only) --------------------------

func _snap_stage():
	var label = Stage.keys()[stage]
	if stage == Stage.ORACLE:
		label += str(_oracle.rounds) # rounds after lookahead continue the count
	var sims = 0
	var usec = 0
	for name in _prof:
		sims += _prof[name][0]
		usec += _prof[name][1]
	var x = _played_mix(_solve())
	if not _stage_snaps.empty() and _stage_snaps[-1][0] == label:
		_stage_snaps[-1] = [label, sims, usec, x]
	else:
		_stage_snaps.append([label, sims, usec, x])

# How much worse each snapshot's mix does than the final one, against a perfect counter
# in the final matrix (rows added later count as 0 in earlier mixes).
func _report_stages(x_final: PoolRealArray):
	var final_worst = _worst_case(x_final, -1, 0.0)
	var out = []
	for snap in _stage_snaps:
		var xs = PoolRealArray()
		xs.resize(rows.size())
		for i in range(rows.size()):
			xs[i] = snap[3][i] if i < snap[3].size() else 0.0
		out.append([snap[0], snap[1], int(snap[2] / 1000), int(round(final_worst - _worst_case(xs, -1, 0.0)))])
	var sims = 0
	var usec = 0
	for name in _prof:
		sims += _prof[name][0]
		usec += _prof[name][1]
	Log.info("STAGES " + JSON.print({"p": my_id, "t": simulator.live.current_tick, "final": [sims, int(usec / 1000)], "stages": out}))

# --- Exploitability check (Settings exploit_check; measurement only) -----------------
#
# A local best response (Lisý & Bowling 2017, docs/AUDIT-2026-09-29.md): the matrix
# only holds the opponent's top moves, each as one data variant. Here every candidate
# they have (every variant, free cancel and reverse) is simulated against each move we
# would play, and the best counter's expected score is compared with the solved value.
# gap  = how much a perfect counter among all their candidates takes from us beyond
#        what we expect; blind = the part of it from counters outside the matrix.
# Outside the matrix cells are one-turn scores (no lookahead), so this is a lower bound.

func _queue_check() -> bool:
	var x = _played_mix(last_solution)
	var queued = 0
	for i in range(rows.size()):
		if x[i] <= 0.0:
			continue
		for tj in range(theirs.size()):
			if not _cache.has(_key(rows[i], tj)):
				# Each move's base variant first, so a cut-short check covers every move.
				queue.push([Task.CHECK, rows[i], tj], 70.0 if tj in their_reps else 71.0)
				queued += 1
	return queued > 0

func _check_cell(mi, tj):
	var key = _key(mi, tj)
	if _cache.has(key):
		return _cache[key]
	return _check_scores.get(key)

func _report_check(solution, x: PoolRealArray):
	var n = cols.size()
	var worst_matrix = INF
	for j in range(n):
		var v = 0.0
		for i in range(rows.size()):
			v += x[i] * _last_M[i * n + j]
		worst_matrix = min(worst_matrix, v)
	var counters = []
	var known = 0
	for tj in range(theirs.size()):
		var v = 0.0
		var complete = true
		for i in range(rows.size()):
			if x[i] <= 0.0:
				continue
			var s = _check_cell(rows[i], tj)
			if s == null:
				complete = false
				break
			v += x[i] * s
		if complete:
			known += 1
			counters.append([-v, tj]) # descending by -v = ascending by our score
	if counters.empty():
		return
	counters.sort_custom(self, "_by_value_desc")
	var worst_all = -counters[0][0]
	var top = []
	for k in range(min(3, counters.size())):
		var tj = counters[k][1]
		top.append({"move": _cand_text(theirs[tj]), "kind": _counter_kind(tj), "score": int(round(-counters[k][0]))})
	check_result = {
		"p": my_id, "t": simulator.live.current_tick, "stage": Stage.keys()[stage],
		"value": int(round(solution.value)), "worst_matrix": int(round(worst_matrix)),
		"worst_all": int(round(worst_all)), "gap": int(round(solution.value - worst_all)),
		"blind": int(round(worst_matrix - worst_all)), "checked": known, "candidates": theirs.size(),
		"matrix": [rows.size(), n], "mix": _mix_list(rows, mine, x), "counters": top,
		"oracle": [_oracle.rounds, _oracle.done],
	}
	Log.info("CHECK " + JSON.print(check_result))

# Why a counter was (or wasn't) weighed in the matrix.
func _counter_kind(tj) -> String:
	if tj in cols:
		return "in matrix"
	if theirs[tj].feint:
		return "free cancel"
	if theirs[tj].reverse:
		return "reversed"
	if tj in their_reps:
		return "move not in matrix"
	return "other variant"

func _cand_text(c) -> String:
	var di = c.extra.get("DI", {"x": 0, "y": 0})
	var data = str(c.data) if c.data != null else ""
	if data.length() > 50:
		data = data.substr(0, 50) + "..."
	return "%s%s%s%s%s" % [c.action, " R" if c.reverse else "", " FC" if c.feint else "",
		" DI(%d,%d)" % [di.x, di.y] if di.x != 0 or di.y != 0 else "", (" " + data) if data != "" else ""]

# A human-like slip (lower difficulties, Chaos): instead of the solved mix, a move drawn
# by how well it does against what we expect them to do, softmax with temperature
# mistake_temp. Close runner-ups are likely picks; a move that loses by several times
# the temperature (e.g. walking into a KO) practically never is.
func _slip(solution, pick) -> int:
	var n = cols.size()
	if _last_M == null or _last_M.size() != rows.size() * n or solution.y.size() != n:
		return pick
	var values = []
	var best = -INF
	for i in range(rows.size()):
		var v = MatrixSolver.row_value(_last_M, n, i, solution.y)
		values.append(v)
		best = max(best, v)
	var weights = []
	var total = 0.0
	for v in values:
		var w = exp((v - best) / max(mistake_temp, 1.0))
		weights.append(w)
		total += w
	var r = rng.randf() * total
	for i in range(weights.size()):
		r -= weights[i]
		if r <= 0.0:
			if i != pick:
				_slipped = "%s instead of %s (%+.0f HP)" % [mine[rows[i]].action, mine[rows[pick]].action, values[i] - values[pick]]
			return i
	return pick

# Parry timing only matters for a perfect parry, and the parry probes time parries
# only where the simulation says one is possible (it needs initiative). Other parries
# are plain blocks whatever their timing, so the untimed coarse variants (1f, mid,
# max) score the same and the pick among them is arbitrary: players saw "1f" parries.
# Those get the timing of the likeliest attack's first active frame instead, like the
# game's own UI default. The block plays out the same; if the simulation was wrong
# about the chance of a perfect parry, this timing is the one that could land it.
func _retime_parry(mi, solution) -> Dictionary:
	var input = Candidates.input_of(mine[mi])
	if _timed_parry_rows.has(mi) or not input.data is Dictionary or not input.data.has("Melee Parry Timing"):
		return input
	# Their likeliest attack: by the solved mix, or (thinking stopped before the matrix)
	# the attacking screening probe.
	var options = []
	if solution != null:
		for j in range(cols.size()):
			options.append([solution.y[j], cols[j]])
	else:
		for tj in _their_probes:
			options.append([1.0, tj])
	var them = simulator.live.get_player(opp_id)
	var best = -1
	var best_w = -1.0
	var frame = -1
	for o in options:
		if o[0] <= best_w:
			continue
		var f = null
		if theirs[o[1]].action == "Continue":
			# Holding while mid-move: the hit to parry is their current move's, if it
			# hasn't come out yet.
			var current = them.current_state()
			var first = current.get("earliest_hitbox") if current else null
			if first != null and first > current.current_tick:
				f = first - current.current_tick
		else:
			var state = them.state_machine.get_state(theirs[o[1]].action)
			f = state.get("earliest_hitbox") if state else null
		if f != null and f > 0:
			best = o[1]
			best_w = o[0]
			frame = f
	if best < 0:
		return input
	var height = input.data.get("Block Height")
	var low = height is Dictionary and height.get("y", 0) != 0
	var variants = catalogs[my_id].parry_variants(input.action, [{"count": frame, "low": low}])
	if variants.empty():
		return input
	var target = theirs[best].action if theirs[best].action != "Continue" else "their ongoing " + str(them.current_state().state_name)
	_retimed = "%s timed to %s (%df)" % [input.action, target, variants[0].data["Melee Parry Timing"].count]
	input.data = variants[0].data.duplicate(true)
	return input

func describe() -> String:
	if my_reps.size() <= 1:
		return "only one option"
	var reach = (" | " + range_model.describe()) if range_model != null else ""
	if evaluator.punish_model != null:
		reach += " | " + evaluator.punish_model.describe()
	reach += " | restore %.1f ms, tick %.2f ms, budget %d ms (%d unused)" % [_avg_restore_usec / 1000.0, _avg_tick_usec / 1000.0,
		budget_given_usec / 1000, budget_unused_usec / 1000]
	if last_solution == null:
		return "%d sims, stopped while screening %d vs %d moves%s" % [sims_run, my_reps.size(), their_reps.size(), reach]
	var mix = _mix_text(rows, mine, last_solution.x)
	var expect = _mix_text(cols, theirs, last_solution.y)
	var look = ""
	if _look_stats.cells > 0:
		look = " | lookahead %d cells, %d combo nodes, %d punish nodes, depth %d, %d rescored (mean change %.0f)" % [
			_look_stats.cells, _look_stats.combos, _look_stats.punishes, _look_stats.depth, _look_stats.updated,
			_look_stats.delta / max(_look_stats.updated, 1)]
	if not _lead_rows.empty():
		var share = 0.0
		for i in range(min(rows.size(), last_solution.x.size())):
			if rows[i] in _lead_rows:
				share += last_solution.x[i]
		var known = 0
		for k in _lead_rows:
			for tj in cols:
				if _cache.has(_key(k, tj)):
					known += 1
		look += " | %d lead aims (%d/%d cells simulated, %.0f%% of mix)" % [
			_lead_rows.size(), known, _lead_rows.size() * cols.size(), share * 100.0]
	if _exploit != null and _exploit.t > 0.0:
		look += " | model %s, confidence %.2f -> shifted %.0f%% toward the counter, my mix: %s (+%.0f HP vs the prediction)" % [
			(opponent_model.describe(_bucket) if opponent_model != null else "population " + _bucket), _exploit.confidence, _exploit.t * 100.0, _mix_text(rows, mine, _exploit.x), _exploit.gain]
	elif opponent_model != null and opponent_model.totals.get(_bucket, 0.0) > 0.0:
		look += " | model " + opponent_model.describe(_bucket)
	if retry_shown != "":
		look += " | RETRY (showed %s): %s" % [retry_shown, "shifted %.0f%% toward the answer to its counters, my mix: %s (+%.0f HP)" % [
			_retry.t * 100.0, _mix_text(rows, mine, _retry.x), _retry.gain] if _retry != null and _retry.t > 0.0 else "no shift"]
	if _habit_played != "":
		look = " | HABIT " + _habit_played + look
	if _retimed != "":
		look += " | untimed parry: " + _retimed
	if _slipped != "":
		look += " | SLIP " + _slipped
	if _focus >= 0:
		look += " | k%d" % _focus_at
		for t in _focus_top():
			look += " | %s %+d %s" % t
	if _oracle.get("rounds", 0) > 0 or _oracle.get("done", false) or _oracle.has("partial"):
		look += " | oracle %d rounds%s, added theirs [%s], mine [%s]" % [_oracle.rounds,
			" (no counter left)" if _oracle.done else (" (cut short, partial sweep used)" if _oracle.has("partial") else ""),
			PoolStringArray(_oracle.cols).join(", "), PoolStringArray(_oracle.rows).join(", ")]
	if check_result != null:
		var best = check_result.counters[0]
		look += " | check: best counter %s (%s) takes %d HP beyond the expected %+d (%d/%d candidates)" % [
			best.move, best.kind, check_result.gap, check_result.value, check_result.checked, check_result.candidates]
	return "%d sims, %dx%d matrix, stage %s | my mix: %s | expecting: %s | value %+.0f%s%s | cost %s" % [
		sims_run, rows.size(), cols.size(), Stage.keys()[stage], mix, expect, last_solution.value, look, reach, _cost_text()]

# Where this turn's thinking went: simulations and CPU seconds per stage.
func _cost_text() -> String:
	var parts = []
	for name in Stage.keys():
		if _prof.has(name):
			parts.append("%s %d/%.1fs" % [name, _prof[name][0], _prof[name][1] / 1000000.0])
	parts.append("%d solves/%.2fs" % [_solve_prof[0], _solve_prof[1] / 1000000.0])
	if _bonus > 0:
		parts.append("%d extra passes" % _bonus)
	return PoolStringArray(parts).join(", ")

# The same decision as data, for the match review file (core/MatchLog.gd). Call after
# finish(). Mixes are summed per move (variants merged), percent, largest first.
func record() -> Dictionary:
	var r = {"sims": sims_run, "stage": Stage.keys()[stage]}
	if matrix_first:
		r["mf"] = 1 # the work target waited for the solved matrix
	var cost = {}
	for name in _prof:
		cost[name] = [_prof[name][0], int(_prof[name][1] / 1000)]
	r["cost"] = cost # stage -> [simulations, CPU ms]
	r["solve"] = [_solve_prof[0], int(_solve_prof[1] / 1000)] # solver runs, CPU ms
	if _bonus > 0:
		r["bonus"] = _bonus # extra passes after the analysis was complete (a stage short of DONE is then not a cut-short turn)
	r["budget"] = [int(budget_given_usec / 1000), int(budget_unused_usec / 1000)] # frame budget given, left unused (ms)
	if retry_shown != "":
		r["retry"] = {"shown": retry_shown, "shift": _retry.t if _retry != null else 0.0,
			"gain": int(round(_retry.gain)) if _retry != null else 0, "cats": _retry.get("cats", []) if _retry != null else []}
	if my_reps.size() <= 1 or last_solution == null:
		return r
	r["value"] = int(round(last_solution.value))
	r["mix"] = _mix_list(rows, mine, last_solution.x)
	r["expect"] = _mix_list(cols, theirs, last_solution.y)
	r["matrix"] = [rows.size(), cols.size()]
	if _look_stats.cells > 0:
		r["look"] = {"combos": _look_stats.combos, "punishes": _look_stats.punishes, "rescored": _look_stats.updated,
			"predicted": _look_stats.get("predicted", 0)} # lookahead nodes valued against the human's predicted mix
	if _exploit != null and _exploit.t > 0.0:
		r["exploit"] = {"shift": _exploit.t, "gain": int(round(_exploit.gain)), "mix": _mix_list(rows, mine, _exploit.x)}
	# The whole solved game (docs/REVIEW-2026-11-22-difficulty.md): with the human's actual
	# move from the turn line, a reader can tell whether it was a column and what each of
	# our rows would have scored against it. M is my score, row-major; x and y in %.
	if _last_M != null and _last_M.size() == rows.size() * cols.size() and last_solution.y.size() == cols.size():
		var mvals = []
		for v in _last_M:
			mvals.append(int(round(v)))
		var xs = []
		for v in last_solution.x:
			xs.append(int(round(v * 100.0)))
		var ys = []
		for v in last_solution.y:
			ys.append(int(round(v * 100.0)))
		var row_names = []
		for mi in rows:
			row_names.append(mine[mi].action)
		var col_names = []
		for tj in cols:
			col_names.append(theirs[tj].action)
		r["game"] = {"rows": row_names, "cols": col_names, "M": mvals, "x": xs, "y": ys}
	if not _pop.empty():
		var pop = {}
		for c in _pop:
			if _pop[c] >= 0.01:
				pop[c] = int(round(_pop[c] * 100.0))
		r["pop"] = pop # the population model's prediction, % (before this match's habits)
	if _habit_played != "":
		r["habit"] = _habit_played
	if _slipped != "":
		r["slip"] = _slipped
	if _focus >= 0:
		r["k"] = _focus_at
		r["kt"] = _focus_top()
	if _oracle.get("rounds", 0) > 0 or _oracle.get("done", false) or _oracle.has("partial"):
		r["oracle"] = {"rounds": _oracle.rounds, "done": _oracle.done, "cols": _oracle.cols.size(), "rows": _oracle.rows.size(), "partial": _oracle.has("partial")}
	if check_result != null:
		r["check"] = {"gap": check_result.gap, "blind": check_result.blind, "counter": check_result.counters[0]}
	var supers = _supers_record()
	if not supers.empty():
		r["supers"] = supers
	if super_probe and not _super_probe_result.empty():
		r["super_probe"] = _super_probe_result # first entry is the move played
	return r

# Where each legal super ended up this turn (the AI hoards meter; this shows whether
# supers lose in screening, miss the matrix or lose in the solve):
# [action, screening rank of my_reps.size(), vs each probe (null = not simulated), in rows, mix %].
func _supers_record() -> Array:
	var out = []
	var fighter = simulator.live.get_player(my_id)
	var ranked = _top(my_reps, _screen_mine, my_reps.size())
	var shares = {}
	for pair in _mix_list(rows, mine, last_solution.x):
		shares[pair[0]] = pair[1]
	for mi in my_reps:
		var state = fighter.state_machine.get_state(mine[mi].action)
		if state == null or state.get("type") != CharacterState.ActionType.Super:
			continue
		var vs = []
		for p in _their_probes:
			var v = _cache.get(_key(mi, p))
			vs.append(int(round(v)) if v != null else null)
		var in_rows = false
		for ri in rows:
			if mine[ri].action == mine[mi].action:
				in_rows = true
		out.append([mine[mi].action, "%d/%d" % [ranked.find(mi) + 1, ranked.size()], vs, in_rows, shares.get(mine[mi].action, 0)])
	return out

func _mix_list(indices: Array, cands: Array, weights: PoolRealArray) -> Array:
	var by_action = {}
	for i in range(min(indices.size(), weights.size())):
		var action = cands[indices[i]].action
		by_action[action] = by_action.get(action, 0.0) + weights[i]
	var order = []
	for action in by_action:
		if by_action[action] >= 0.05:
			order.append([int(round(by_action[action] * 100)), action])
	order.sort_custom(self, "_by_value_desc")
	var out = []
	for pair in order:
		out.append([pair[1], pair[0]])
	return out

# --- Thinker hooks ----------------------------------------------------------------

func _prepare_task(task):
	if _bonus > 0 and _hurry and (task[0] == Task.REPLAY or task[0] == Task.CONT):
		return null # extra lookahead, dropped by hurry()
	if task[0] == Task.SCREEN2:
		_queue_screen2()
		return null
	if task[0] == Task.SIM and task.size() > 3 and _hurry:
		return null # second-stage screening, dropped by hurry()
	if task[0] == Task.PARRY:
		return Candidates.parry_probe_spec(my_id, catalogs[my_id], task[1], Candidates.input_of(theirs[task[2]]))
	if task[0] == Task.REPLAY:
		if _look_active == null:
			return null
		var k = task[1]
		# Step k of the active line runs in lookahead ghost k, from ghost k-1 (or live).
		return {"inputs": _line_inputs(_look_active.line, k), "max_ticks": MAX_TICKS,
			"stop": Simulator.Stop.AT_TURN, "ghost": _ghost_at(k),
			"source": null if k == 0 else simulator.ghost(_ghost_at(k - 1))}
	if task[0] == Task.CONT:
		if _look_active == null or not _look_active.has("node"):
			return null
		var node = _look_active.node
		var level = node.line.size()
		var cont_inputs = {}
		cont_inputs[my_id] = Candidates.input_of(node.mine[task[1]])
		cont_inputs[opp_id] = Candidates.input_of(node.theirs[task[2]])
		# The node's position is held in ghost level-1; continuations run one ghost on.
		return {"inputs": cont_inputs, "max_ticks": MAX_TICKS, "stop": Simulator.Stop.WHEN_BOTH_READY,
			"ghost": _ghost_at(level), "source": simulator.ghost(_ghost_at(level - 1))}
	var key = _key(task[1], task[2])
	if task[0] == Task.CHECK:
		if _cache.has(key) or _check_scores.has(key):
			return null
	elif _cache.has(key):
		_record(task[1], task[2], _cache[key])
		return null
	var inputs = {}
	inputs[my_id] = Candidates.input_of(mine[task[1]])
	inputs[opp_id] = Candidates.input_of(theirs[task[2]])
	# While we hold, the opponent's path shows where each of their moves takes them.
	var track = lead_aims and task[0] == Task.SIM and task[1] == _my_hold
	return {"inputs": inputs, "max_ticks": MAX_TICKS, "stop": Simulator.Stop.WHEN_BOTH_READY, "track": track}

func _finish_task(task, g, result):
	var stage_name = Stage.keys()[stage]
	var cost = _prof.get(stage_name, [0, 0])
	_prof[stage_name] = [cost[0] + 1, cost[1] + job_usec]
	if task[0] == Task.CHECK:
		_check_scores[_key(task[1], task[2])] = _score(g, result)
		return
	if task[0] == Task.REPLAY:
		_look_sims += 1
		_finish_replay(task[1], g, result)
		return
	if task[0] == Task.CONT:
		_look_sims += 1
		_finish_cont(task[1], task[2], g, result)
		return
	if task[0] == Task.PARRY:
		var timing = Candidates.read_parry_timing(g, my_id)
		if timing != null:
			_parry_timings[task[1]].append(timing)
		_parry_pending -= 1
		if _parry_pending == 0:
			_add_timed_parries()
		return
	if result.has("track") and task[1] == _my_hold:
		var path = []
		for sample in result.track:
			path.append([sample[0], sample[1] if opp_id == 1 else sample[2]])
		_their_paths[task[2]] = path
	# Total meter, not bars: Wizard's Orb drains it little by little.
	# ponytail: a cost earned back within one simulation is missed; the move's other
	# simulations (less meter gained) still mark it.
	if _meter(g.get_player(my_id)) < _meter(simulator.live.get_player(my_id)):
		_spent_bar[task[1]] = true
	var score = _score(g, result)
	_cache[_key(task[1], task[2])] = score
	_terms[_key(task[1], task[2])] = evaluator.last_terms
	if evaluator.last_free_turn != null:
		_free_turn[_key(task[1], task[2])] = evaluator.last_free_turn
	var my_ready = evaluator.ready_tick(result, my_id, MAX_TICKS)
	var their_ready = evaluator.ready_tick(result, opp_id, MAX_TICKS)
	_gap[_key(task[1], task[2])] = their_ready - my_ready
	_learn_ranges(g)
	_record(task[1], task[2], score)

func _on_idle() -> bool:
	if stage_report and stage != Stage.SCREEN and stage != Stage.CHECK and not rows.empty():
		_snap_stage()
	if _bonus > 0 and _hurry and stage != Stage.CHECK:
		return _solved()
	match stage:
		Stage.SCREEN:
			_build_matrix()
			stage = Stage.MATRIX
			return true
		Stage.MATRIX:
			stage = Stage.REFINE
			_queue_refinement()
			return true
		Stage.REFINE, Stage.ORACLE:
			if _oracle_step():
				stage = Stage.ORACLE
				return true
			if lookahead and not _looked:
				_looked = true
				if _queue_lookahead():
					stage = Stage.LOOKAHEAD
					return true
			return _more_work() or _solved()
		Stage.LOOKAHEAD:
			if _next_look_job():
				return true
			# Lookahead rescored cells, so the mix may have moved: check it again.
			_oracle.done = false
			if _oracle_step():
				stage = Stage.ORACLE
				return true
			return _more_work() or _solved()
		Stage.CHECK:
			stage = Stage.DONE
	return false

# The analysis is complete within this level's limits and the opponent is still deciding
# (24% of turns in the v0.2.1 reports, which the AI then spent idle). Up to BONUS_MAX
# times, carry on where the limits cut it off: the lookahead lines its budget left
# over, then one more oracle round on the levels that have the oracle. hurry() (they
# locked in) drops whatever is left of it. Max already thinks to completion.
func _more_work() -> bool:
	if not use_idle_time or _hurry or think_to_completion or _bonus >= BONUS_MAX:
		return false
	_bonus += 1
	if lookahead and _looked and _next_look_job():
		stage = Stage.LOOKAHEAD
		return true
	if oracle_rounds > 0 and _oracle_step():
		stage = Stage.ORACLE
		return true
	return false

# Thinking is complete: final solve, then (if measuring) the exploitability check.
func _solved() -> bool:
	_solve()
	if exploit_check and _queue_check():
		stage = Stage.CHECK
		return true
	stage = Stage.DONE
	return false

# Double oracle, one step. Queues the best-response cells it still needs (returns true
# to be called again once they're simulated); with all of them known, adds the replies
# that beat the solution and queues their matrix cells (true), or stops (false) when
# none does or the rounds are used up.
func _oracle_step() -> bool:
	# After lookahead, up to ORACLE_POST_ROUNDS more (its rescoring can move the mix).
	var cap = oracle_rounds + (oracle_post_rounds if _looked and oracle_rounds > 0 else 0) + _bonus
	if fast_oracle and not _looked:
		cap = min(cap, ORACLE_PRE_ROUNDS) # lookahead first, then the rest of the rounds
	if _focus >= 0 or _oracle.done or _oracle.rounds >= cap or rows.empty() or cols.empty():
		return false
	var solution = _solve()
	var x = _played_mix(solution)
	var played = []
	for i in range(rows.size()):
		if x[i] > 0.0:
			played.append([rows[i], x[i]])
	# Their likely columns, most played first (fast: the ones covering ORACLE_LIKELY_MASS
	# of their mix, ORACLE_LIKELY_MAX at most).
	var by_y = []
	for j in range(cols.size()):
		if solution.y[j] >= ORACLE_Y_MIN:
			by_y.append([solution.y[j], cols[j]])
	by_y.sort_custom(self, "_by_value_desc")
	var likely = []
	var y_total = 0.0
	for pair in by_y:
		if fast_oracle and (likely.size() >= ORACLE_LIKELY_MAX or y_total >= ORACLE_LIKELY_MASS):
			break
		likely.append([pair[1], pair[0]])
		y_total += pair[0]
	# Their side stays exhaustive (every variant, reverse and free cancel: that's where
	# the counters were, docs/AUDIT-2026-09-29.md 4.9), most dangerous moves first so a
	# time cut drops the least likely. Our side: one per move plus every variant of the
	# moves we play (fast), not all ~90 candidates.
	var their_order = _danger_order() if fast_oracle else range(theirs.size())
	# Max: at most oracle_sweep_sims simulations against their candidates, most dangerous
	# first (lab: median 107 but p90 718 sims, ~25 ms each, so the tail set its think time).
	if oracle_sweep_sims > 0 and played.size() * their_order.size() > oracle_sweep_sims:
		their_order = their_order.slice(0, max(oracle_sweep_sims / played.size(), ORACLE_ADD) - 1)
	var my_pool = _oracle_mine_pool(played) if fast_oracle else range(mine.size())
	var queued = {}
	for p in played:
		for r in range(their_order.size()):
			_queue_cell(p[0], their_order[r], queued, 20.0 + r * 0.001)
	for l in likely:
		for mi in my_pool:
			_queue_cell(mi, l[0], queued, 21.0)
	if not queued.empty():
		return true
	# Their best replies to what we'd play, and ours to what they'd play.
	var theirs_better = []
	for tj in their_order:
		if tj in cols:
			continue
		var v = 0.0
		for p in played:
			v += p[1] * _cache[_key(p[0], tj)]
		if v < solution.value - ORACLE_EPS:
			theirs_better.append([solution.value - v, tj])
	var mine_better = []
	for mi in my_pool:
		if mi in rows:
			continue
		var v = 0.0
		for l in likely:
			v += l[1] / y_total * _cache[_key(mi, l[0])]
		if v > solution.value + ORACLE_EPS:
			mine_better.append([v - solution.value, mi])
	if theirs_better.empty() and mine_better.empty():
		_oracle.done = true # no candidate counters the mix by more than ORACLE_EPS
		return false
	theirs_better.sort_custom(self, "_by_value_desc")
	mine_better.sort_custom(self, "_by_value_desc")
	for k in range(min(ORACLE_ADD, theirs_better.size())):
		cols.append(theirs_better[k][1])
		_oracle.cols.append(_cand_text(theirs[theirs_better[k][1]]))
	for k in range(min(ORACLE_ADD, mine_better.size())):
		rows.append(mine_better[k][1])
		_oracle.rows.append(_cand_text(mine[mine_better[k][1]]))
	_oracle.rounds += 1
	_queue_missing_cells(rows, cols, 20.0)
	return true

# The turn ended inside an oracle sweep (61% of Expert's oracle turns in the v0.2.1
# reports): _oracle_step only acts on a complete one, so those simulations were lost.
# The sweep runs candidate by candidate, most dangerous first, so the ones it finished
# are fully known against every move we play. Those that beat the mix become columns,
# and the matrix shrinks to the moves we play, so every cell of the re-solve is a
# simulated one: the new mix is no worse against the old columns than the old mix
# (which is still one of its options) and now answers the counters too.
func _use_partial_sweep():
	if not partial_oracle or stage != Stage.ORACLE or _oracle.done or stage_report:
		return
	var solution = _solve()
	var x = _played_mix(solution)
	var played = []
	for i in range(rows.size()):
		if x[i] > 0.0:
			played.append([rows[i], x[i]])
	if played.size() < 2:
		return # one move played: nothing to re-weigh, and no other row has faced the counters
	var better = []
	for tj in range(theirs.size()):
		if tj in cols:
			continue
		var v = 0.0
		for p in played:
			var s = _cache.get(_key(p[0], tj))
			if s == null:
				v = INF # not swept yet
				break
			v += p[1] * s
		if v < solution.value - ORACLE_EPS:
			better.append([solution.value - v, tj])
	if better.empty():
		return
	better.sort_custom(self, "_by_value_desc")
	rows = []
	for p in played:
		rows.append(p[0])
	for k in range(min(ORACLE_ADD, better.size())):
		cols.append(better[k][1])
		_oracle.cols.append(_cand_text(theirs[better[k][1]]))
	_oracle["partial"] = true
	_dirty = true

# Queues one uncached cell once (queued: key -> true).
func _queue_cell(mi, tj, queued: Dictionary, priority = 20.0):
	var key = _key(mi, tj)
	if not _cache.has(key) and not queued.has(key):
		queued[key] = true
		queue.push([Task.SIM, mi, tj], priority)

# Every opponent candidate, those of their best-screening moves first.
func _danger_order() -> Array:
	var ratings = _ratings(theirs, _screen_theirs)
	var ranked = []
	for tj in range(theirs.size()):
		ranked.append([ratings.get(theirs[tj].action, -INF), tj])
	ranked.sort_custom(self, "_by_value_desc")
	var out = []
	for r in ranked:
		out.append(r[1])
	return out

# Our candidates the oracle tries against their likely moves: one per move, plus every
# variant of the moves we play.
func _oracle_mine_pool(played: Array) -> Array:
	var actions = {}
	for p in played:
		actions[mine[p[0]].action] = true
	var out = my_reps.duplicate()
	for k in range(mine.size()):
		if actions.has(mine[k].action) and not k in out:
			out.append(k)
	return out

# --- Stages --------------------------------------------------------------------------

func _record(mi, tj, score):
	# Screening means only reach the solve as estimates for cells not simulated yet.
	if _unknown > 0 or (mi in rows and tj in cols):
		_dirty = true
	var s = _screen_mine.get(mi, [0.0, 0])
	_screen_mine[mi] = [s[0] + score, s[1] + 1]
	var t = _screen_theirs.get(tj, [0.0, 0])
	_screen_theirs[tj] = [t[0] - score, t[1] + 1]

func _build_matrix():
	rows = _choose_rows()
	cols = _top(their_reps, _screen_theirs, top_k)
	# The probes are always columns: ranked by how they do against our hold, a dash
	# scores next to nothing (its value is the punish it sets up), so it never made
	# the top K and Cyborg's Lariat was never weighed against a dash in (players
	# punished it on turn 1 twice).
	for tj in _their_probes:
		if not tj in cols and _mean(_screen_theirs, tj) != -INF:
			cols.append(tj)
	# Max: every movement option too, not just the best-screened one (the approach
	# probe picked Jump, and Lariat still went unweighed against the dash in).
	if all_movement_columns:
		for tj in their_reps:
			if not tj in cols and _category_of(tj) in ["move", "jump", "dodge"]:
				cols.append(tj)
	_add_model_columns()
	# Retry: the shown move is a row, so we know what counters it.
	for mi in my_reps:
		if mine[mi].action == retry_shown and not mi in rows:
			rows.append(mi)
			break
	_queue_missing_cells(rows, cols, 10.0)
	if timed_parries:
		_queue_parry_probes(8.0)

# Ranking by average alone drops situational answers: a block is poor against hold and
# great against an attack, so its average is middling and it never made the matrix
# (players saw an AI that almost never blocked). So rows are, in order: the best
# answer to each probe (double-oracle style), the best defensive option against their
# attacking probes, then the best by average up to TOP_K.
func _choose_rows() -> Array:
	var chosen = []
	for p in _their_probes:
		var best = _best_against([p], my_reps)
		if best >= 0 and not best in chosen:
			chosen.append(best)
	var attacks = []
	for p in _their_probes:
		if theirs[p].action != "Continue" and not _category_of(p) in ["move", "jump", "dodge", "block"]:
			attacks.append(p)
	var defence = _best_against(attacks, _defensive(my_reps))
	if defence < 0:
		var options = _defensive(my_reps)
		defence = options[0] if not options.empty() else -1
	if defence >= 0 and not defence in chosen:
		chosen.append(defence)
	for mi in _top(my_reps, _screen_mine, my_reps.size()):
		if chosen.size() >= top_k:
			break
		if not mi in chosen:
			chosen.append(mi)
	# Super use above 0: the best-screened super is always a row, or the bonus in _solve
	# could never pick one (players asked for more supers; the AI supers on 2% of turns,
	# players on 5%).
	if super_bonus > 0.0:
		for mi in _top(my_reps, _screen_mine, my_reps.size()):
			if _is_super(mi):
				if not mi in chosen:
					chosen.append(mi)
				break
	return chosen

# Bursts and instant cancels are typed Super too, but they spend burst, not super meter:
# with the bonus, Expert burst in neutral and got punished (playtest 2026-11-25).
# And only if a simulation of it spent meter: a character mod can swap in a free move
# under a Super's name (King of Curses' Air slash aimed up-forward plays "Air slash2";
# the AI repeated it for the bonus), whatever the move's own cost fields say.
func _is_super(mi) -> bool:
	var action = mine[mi].action
	if "Burst" in action or "InstantCancel" in action or not _spent_bar.has(mi):
		return false
	var state = simulator.live.get_player(my_id).state_machine.get_state(action)
	return state != null and state.get("type") == CharacterState.ActionType.Super

static func _meter(fighter) -> int:
	return fighter.supers_available * fighter.MAX_SUPER_METER + fighter.super_meter

# Our candidate (from `options`) with the best mean simulated score against the given
# opponent candidates; -1 if none has been simulated against them.
func _best_against(opponents: Array, options: Array) -> int:
	var best = -1
	var best_v = -INF
	for mi in options:
		var total = 0.0
		var n = 0
		for tj in opponents:
			var key = _key(mi, tj)
			if _cache.has(key):
				total += _cache[key]
				n += 1
		if n > 0 and total / n > best_v:
			best_v = total / n
			best = mi
	return best

# Blocks and parries (moves with a parry timing), then other Defense-type moves.
func _defensive(indices: Array) -> Array:
	var parry = Candidates.parry_actions(catalogs[my_id], _actions_of(indices))
	var fighter = simulator.live.get_player(my_id)
	var out = []
	var other = []
	for k in indices:
		if mine[k].action in parry:
			out.append(k)
		else:
			var state = fighter.state_machine.get_state(mine[k].action)
			if state and state.get("type") == CharacterState.ActionType.Defense:
				other.append(k)
	return out + other

# Parry timing probes against every attacking column, so correctly timed parries
# (perfect parries when we hold initiative) are real options in the matrix.
# Every column is probed, "Continue" included: when the opponent is already mid-attack,
# continuing it is exactly the hit to parry (skipping it left those parries untimed).
# A probe that sees no parriable hit just returns no timing.
#
# Except their blocks, dodges and movement with no hitbox of their own: nothing there to
# parry, and these probes run ahead of the matrix cells (an attack whose state has no
# hitbox is still probed: the hit may come from a follow-up state).
func _queue_parry_probes(priority):
	var them = simulator.live.get_player(opp_id)
	var probe_cols = []
	for tj in cols:
		var state = them.state_machine.get_state(theirs[tj].action)
		var hits = state != null and state.get("earliest_hitbox") != null and state.get("earliest_hitbox") > 0
		if theirs[tj].action == "Continue" or hits or not _category_of(tj) in ["block", "dodge", "move", "jump"]:
			probe_cols.append(tj)
	for action in Candidates.parry_actions(catalogs[my_id], _actions_of(my_reps)):
		_parry_timings[action] = []
		for tj in probe_cols:
			queue.push([Task.PARRY, action, tj], priority)
			_parry_pending += 1

# Queues every uncached (row, col) cell; better-ranked pairs first.
func _queue_missing_cells(row_list, col_list, base_priority):
	for i in range(row_list.size()):
		for j in range(col_list.size()):
			if not _cache.has(_key(row_list[i], col_list[j])):
				queue.push([Task.SIM, row_list[i], col_list[j]], base_priority + i + j)

func _queue_refinement():
	var solution = _solve()
	var support_rows = []
	for i in range(rows.size()):
		if solution.x[i] >= SUPPORT:
			support_rows.append(rows[i])
	# Variants of the moves we actually play: other data variants, reverse and free
	# cancel versions (already among the coarse candidates), then refinement neighbours.
	# Taken in turn from each played move, most played first: move by move, the first
	# one's variants used up MAX_REFINE_ROWS and the others got none.
	var by_weight = []
	for i in range(rows.size()):
		if solution.x[i] >= SUPPORT:
			by_weight.append([solution.x[i], rows[i]])
	if spread_refine:
		by_weight.sort_custom(self, "_by_value_desc")
	var lists = []
	var longest = 0
	for pair in by_weight:
		var mi = pair[1]
		var base = mine[mi]
		var variants = []
		for k in range(mine.size()):
			if k != mi and mine[k].action == base.action and var2str(mine[k].extra.DI) == var2str(base.extra.DI):
				variants.append(k)
		for c in Candidates.refine(catalogs[my_id], base):
			variants.append(_add_mine(c))
		lists.append(variants)
		longest = int(max(longest, variants.size()))
	var new_rows = []
	if spread_refine:
		for depth in range(longest):
			for list in lists:
				if depth < list.size():
					new_rows.append(list[depth])
	else:
		for list in lists:
			new_rows += list
	var added = 0
	for k in new_rows:
		if added >= MAX_REFINE_ROWS:
			break
		if k < 0 or k in rows:
			continue
		rows.append(k)
		added += 1
		for tj in cols:
			if not _cache.has(_key(k, tj)):
				queue.push([Task.SIM, k, tj], 50.0 + added)
	_refine_rows_added = added
	if lead_aims:
		_add_lead_aims(_lead_bases(support_rows, solution), solution)

# Aimed moves worth leading: the ones we play, then the others by expected value against
# the opponent's mix (a move aimed where they are now can look bad only because it
# misses them, so it needn't be in the mix already). One row per move.
func _lead_bases(support_rows: Array, solution) -> Array:
	var ranked = []
	for i in range(rows.size()):
		var mi = rows[i]
		if mine[mi].combo.empty() or not catalogs[my_id].has_aim(mine[mi].action):
			continue
		var total = 0.0
		var weight = 0.0
		for j in range(cols.size()):
			var key = _key(mi, cols[j])
			if _cache.has(key):
				total += solution.y[j] * _cache[key]
				weight += solution.y[j]
		if mi in support_rows:
			ranked.append([INF, mi])
		elif weight >= 0.5:
			ranked.append([total / weight, mi])
	ranked.sort_custom(self, "_by_value_desc")
	var out = []
	var actions = []
	for r in ranked:
		var action = mine[r[1]].action
		if out.size() >= LEAD_BASES:
			break
		if action in actions:
			continue
		actions.append(action)
		out.append(r[1])
	return out

# 6c: the plain aim points at where the opponent is now. For each aimed move we play
# (or might, see _lead_bases), add aims at where the opponent's most likely moves put them when our attack comes
# out (its first active frame), from the screening sims where we held. Each lead is
# simulated against every column like any other row, so a bad lead just loses.
func _add_lead_aims(bases: Array, solution):
	var ranked_cols = []
	for j in range(cols.size()):
		ranked_cols.append([solution.y[j], cols[j]])
	ranked_cols.sort_custom(self, "_by_value_desc")
	var me = simulator.live.get_player(my_id)
	var my_pos = Simulator._pos(me)
	var added = 0
	var why = {"no_path": 0, "near_plain": 0, "dup": 0}
	for mi in bases:
		var base = mine[mi]
		var state = me.state_machine.get_state(base.action)
		var arrive = state.get("earliest_hitbox") if state else null
		if arrive == null or arrive <= 0:
			arrive = 10
		var plain = _plain_aim(my_pos)
		var directions = []
		for c in range(min(LEAD_COLUMNS, ranked_cols.size())):
			var target = _predicted_position(ranked_cols[c][1], arrive)
			if typeof(target) != TYPE_VECTOR2:
				why.no_path += 1
				continue
			var d = target - my_pos
			if d.length() < 1.0 or rad2deg(abs(d.angle_to(plain))) < LEAD_MIN_ANGLE:
				why.near_plain += 1
				continue
			directions.append(d)
		for v in catalogs[my_id].aim_variants(base.action, base.combo, directions, base.reverse):
			if added >= MAX_LEAD_ROWS:
				break
			var k = _add_mine(Candidates.make(catalogs[my_id], base.action, v, base.reverse, base.feint, base.extra.DI))
			if k < 0 or k in rows:
				why.dup += 1
				continue
			rows.append(k)
			_lead_rows.append(k)
			added += 1
			for tj in cols:
				if not _cache.has(_key(k, tj)):
					# Interleaved with the refinement rows (50 + their count): a lead is
					# as likely to help as a refinement neighbour.
					queue.push([Task.SIM, k, tj], 50.5 + added)
	Log.debug("P%d lead aims: %d rows added for %d aimed moves | leads skipped: %d near the plain aim, %d no path, %d duplicate" % [
		my_id, added, bases.size(), why.near_plain, why.no_path, why.dup])

# Where the plain aim points: the opponent's current position.
func _plain_aim(my_pos: Vector2) -> Vector2:
	var d = Simulator._pos(simulator.live.get_player(opp_id)) - my_pos
	return d if d.length() > 0.001 else Vector2(simulator.live.get_player(my_id).get_opponent_dir(), 0)

# The opponent's position `tick` ticks into their move tj (while we hold), or null if
# that sim hasn't run. Past the end of the recorded path, the last position.
func _predicted_position(tj, tick):
	var path = _their_paths.get(tj)
	if path == null or path.empty():
		return null
	var best = path[0][1]
	for sample in path:
		if sample[0] > tick:
			break
		best = sample[1]
	return best

func _add_timed_parries():
	for action in _parry_timings:
		var added = 0
		for v in catalogs[my_id].parry_variants(action, _parry_timings[action]):
			if added >= MAX_TIMED_PARRIES:
				break
			var k = _add_mine(Candidates.make(catalogs[my_id], action, v, false, false, null))
			if k < 0:
				continue
			_timed_parry_rows[k] = true
			if k in rows:
				continue
			rows.append(k)
			added += 1
			for tj in cols:
				if not _cache.has(_key(k, tj)):
					queue.push([Task.SIM, k, tj], 12.0 + added)

# --- Lookahead (Phase 6a/6b) -------------------------------------------------------
#
# A line is a sequence of input pairs from the current position: the root cell
# [mi, tj], then [a, b] indices into the options of each node along it. A node is the
# small next-turn matrix at the end of a line, built when someone is stuck in a combo
# there. Work is breadth-first: every likely cell one turn deep (6a), then each combo
# node's most likely continuation one turn deeper (6b), up to MAX_LOOK_DEPTH. Lookahead
# ghost k (_ghost_at(k)) holds the position after step k; a node at the end of an
# L-step line runs its continuations in ghost L, restored from ghost L-1. Lines are
# replayed from the live position (a simulation or two) rather than keeping every
# position alive, so a few ghosts serve any number of lines.

func _ghost_at(level) -> int:
	return ghost_index + 2 * level

# Picks the most likely cells (supported rows x supported columns). Returns false if
# there's nothing worth continuing.
func _queue_lookahead() -> bool:
	if look_catalogs.empty():
		return false
	var solution = _solve()
	var cells = []
	for i in range(rows.size()):
		for j in range(cols.size()):
			var ck = _key(rows[i], cols[j])
			if _focus >= 0 and _cache.has(ck):
				cells.append([_cache[ck], rows[i], cols[j]]) # best first
			elif solution.x[i] >= SUPPORT and solution.y[j] >= SUPPORT and _cache.has(ck):
				cells.append([solution.x[i] * solution.y[j], rows[i], cols[j]])
	cells.sort_custom(self, "_by_value_desc")
	_look_jobs = []
	var queued = {}
	for k in range(min(look_cells, cells.size())):
		_look_jobs.append([[cells[k][1], cells[k][2]]])
		queued[_key(cells[k][1], cells[k][2])] = true
		_look_stats.cells += 1
	# Cells where one side recovers well before the other: a landed parry, a dodged
	# attack, a long move the other side can punish. The one-turn score only sees the
	# frame advantage (the simulated opponent just waits it out), not the punish, so
	# parries looked no better than a block and long moves looked safe. Either side
	# playing it is enough: a parry we barely play still gets its real value.
	var punish = []
	for i in range(rows.size()):
		for j in range(cols.size()):
			var key = _key(rows[i], cols[j])
			if not punish_lookahead or queued.has(key) or abs(_gap.get(key, 0)) < PUNISH_MIN_GAP:
				continue
			var weight = _cache.get(key, -INF) if _focus >= 0 else max(solution.x[i], solution.y[j])
			if _focus >= 0 or weight >= SUPPORT:
				punish.append([weight, rows[i], cols[j]])
	punish.sort_custom(self, "_by_value_desc")
	for k in range(min(punish_cells, punish.size())):
		_look_jobs.append([[punish[k][1], punish[k][2]]])
		_look_stats.cells += 1
	return _next_look_job()

func _next_look_job() -> bool:
	# Budget: each combo node is ~35 simulations (hold + attacks x DI + bursts), and a
	# turn with 8 nodes took 20+ s at Max's think-to-completion. The most likely lines
	# go first, so the budget cuts the least likely ones.
	if _look_jobs.empty() or _look_sims >= look_budget * (1 + _bonus):
		return false
	_look_active = {"line": _look_jobs.pop_front()}
	queue.push([Task.REPLAY, 0], 60.0)
	return true

# The inputs of step k of a line: the root cell, or options of the node before it.
func _line_inputs(line, k) -> Dictionary:
	var inputs = {}
	if k == 0:
		inputs[my_id] = Candidates.input_of(mine[line[0][0]])
		inputs[opp_id] = Candidates.input_of(theirs[line[0][1]])
	else:
		var parent = _look_nodes[var2str(_first(line, k))]
		inputs[my_id] = Candidates.input_of(parent.mine[line[k][0]])
		inputs[opp_id] = Candidates.input_of(parent.theirs[line[k][1]])
	return inputs

func _finish_replay(k, g, result):
	var line = _look_active.line
	if result.ko or result.turn_tick < 0:
		_look_active = null
		return
	if k < line.size() - 1:
		queue.push([Task.REPLAY, k + 1], 60.0)
		return
	var node = _expand(g, line)
	if node == null:
		_look_active = null
		return
	_look_active["node"] = node
	for a in range(node.mine.size()):
		for b in range(node.theirs.size()):
			queue.push([Task.CONT, a, b], 61.0)

# A node at the end of `line` (position held in g), or null if nobody is stuck in a
# combo there (neutral: the one-turn score stands).
func _expand(g, line):
	var me = g.get_player(my_id)
	var them = g.get_player(opp_id)
	if me.state_interruptable == them.state_interruptable:
		return null
	var me_free = me.state_interruptable
	simulator.start_turn(g)
	var me_stuck = me.busy_interrupt and me.is_in_hurt_state()
	var them_stuck = them.busy_interrupt and them.is_in_hurt_state()
	# Not in a combo: one side is still in its own move while the other can act.
	var me_committed = not me_free and not me_stuck
	var them_committed = me_free and not them_stuck
	# Punish nodes only where the gap is worth a punish (every turn starts with one side
	# a frame or two ahead). At any depth: the punish after a parry is a turn past the
	# parry (a parried Impale still scored +243 when the line stopped at the parry).
	# Also where the committed side still has PUNISH_MIN_GAP frames of its move to run: the
	# free side decides before it lands. Gated on the cell's gap alone, an attack that hit
	# a few frames after a held opponent was free scored as a hit (+210), and the player
	# rolled out of it (playtest; the same Nunchuk with another aim, checked, was -219).
	var busy = Simulator._frames_left(me if me_committed else them) if midmove_nodes and (me_committed or them_committed) else 0
	if not (me_stuck or them_stuck) and (not punish_lookahead or (abs(_line_gap(line)) < PUNISH_MIN_GAP and busy < PUNISH_MIN_GAP)):
		return null
	if not (me_stuck or them_stuck) and abs(_line_gap(line)) < PUNISH_MIN_GAP and Settings.get_bool("debug_logging"):
		Log.debug("  mid-move node: %s still %d frames in (gap %d)" % ["we're" if me_committed else "they're", busy, _line_gap(line)])
	var catalogs_here = look_catalogs[line.size() - 1]
	for id in catalogs_here:
		catalogs_here[id].begin_turn()
	var attacks = LOOK_ATTACKS if me_stuck or them_stuck else punish_attacks
	var my_opts = _look_options(me, catalogs_here[my_id], me_stuck, me_committed, attacks, them if them_committed else null, _ratings(mine, _screen_mine))
	var their_opts = _look_options(them, catalogs_here[opp_id], them_stuck, them_committed, attacks, me if me_committed else null, _ratings(theirs, _screen_theirs))
	if my_opts.empty() or their_opts.empty():
		return null
	if me_stuck or them_stuck:
		_look_stats.combos += 1
	else:
		_look_stats.punishes += 1
		if line.size() == 1:
			_punish_roots[_key(line[0][0], line[0][1])] = true
	_look_stats.depth = max(_look_stats.depth, line.size())
	# Against a human every node expects what people do there (v0.4: DI nodes first, then
	# all of them): their DI when stuck in our combo, their follow-up when we're stuck in
	# theirs, their punish (or not) at a punish gap.
	var pred = null
	if not _pop.empty():
		pred = _predicted_mix(g, line, their_opts)
		if pred != null and them_stuck:
			var kept = _likely_di(their_opts, pred.q)
			pred.spare = 0.0 # DI: every option is here (diagonals renormalised)
			their_opts = kept.opts
			pred.q = kept.q
	var node = {"line": line, "mine": my_opts, "theirs": their_opts, "scores": {}, "gaps": {}, "combo": me_stuck or them_stuck,
		"pending": my_opts.size() * their_opts.size(), "value": 0.0, "x": null, "y": null}
	if pred != null:
		node["q"] = pred
	if Settings.get_bool("debug_logging") and (me_stuck or them_stuck):
		Log.debug("  combo node opened, depth %d: %d x %d options (%s stuck)%s" % [line.size(), my_opts.size(), their_opts.size(),
			"they're" if them_stuck else "we're", ", predicted" if node.get("q") != null else ""])
	return node

# A DI node is the costliest kind (5 DI directions x our follow-ups, ~30 simulations), and
# lab logs showed most never finished within the turn. DI directions predicted under
# DI_PRUNE are left out (the likeliest stays, and bursts always do): a direction players
# pick 1% of the time cost as much to simulate as one they pick 90%.
const DI_PRUNE = 0.10
func _likely_di(opts: Array, q: PoolRealArray) -> Dictionary:
	var top = -1
	for j in range(opts.size()):
		if opts[j].action == "Continue" and (top < 0 or q[j] > q[top]):
			top = j
	var kept = []
	var kq = PoolRealArray()
	var total = 0.0
	for j in range(opts.size()):
		if opts[j].action != "Continue" or j == top or q[j] >= DI_PRUNE:
			kept.append(opts[j])
			kq.append(q[j])
			total += q[j]
	if total > 0.000001:
		for j in range(kq.size()):
			kq[j] /= total
	return {"opts": kept, "q": kq}

# What a human does at the position at the end of `line`, like people do there rather than
# like a perfect player (comboed players don't DI 57% of the time and repeat their last
# DI). The population model and this player's habits by category, spread within a
# category by how often players of this character pick each move (PopulationModel.moves,
# evenly if unknown): {q: PoolRealArray over their_opts, confidence}, or null.
func _predicted_mix(g, line, their_opts: Array):
	var me = g.get_player(my_id)
	var them = g.get_player(opp_id)
	var last = _line_inputs(line, line.size() - 1)
	var their_prev = OpponentModel.category(g, them, last[opp_id].action, last[opp_id].extra)
	var my_prev = OpponentModel.category(g, me, last[my_id].action, last[my_id].extra)
	var a = me.get_pos()
	var b = them.get_pos()
	var dist = Vector2(float(a.x) - float(b.x), float(a.y) - float(b.y)).length()
	var bucket = OpponentModel.bucket(g, them)
	var pop = PopulationModel.predict(PopulationModel.keys(bucket, their_prev, dist, my_prev, opp_char))
	if pop.empty():
		return null
	var pred = {"dist": pop, "confidence": pop_confidence}
	if opponent_model != null:
		pred = opponent_model.predict_layered(bucket, their_prev, pop, POP_PRIOR_WEIGHT)
		pred.confidence = max(pop_confidence, pred.confidence)
	# A move's real share of its category (split among its variants), not its share of the
	# options here: renormalised, the few moves a node tries took the whole category's
	# share. Categories without a move table split evenly among their options.
	var cats = []
	var weights = []
	var per = {}
	var tables = {}
	var variants = {}
	for c in their_opts:
		var cat = OpponentModel.category(g, them, c.action, c.extra)
		if not tables.has(cat):
			tables[cat] = PopulationModel.moves(opp_char, cat, bucket)
		variants[cat + "|" + c.action] = variants.get(cat + "|" + c.action, 0) + 1
		var w = max(tables[cat].get(c.action, 0.0), MOVE_FLOOR) if not tables[cat].empty() else 1.0
		cats.append(cat)
		weights.append(w)
		per[cat] = per.get(cat, 0.0) + w
	var q = PoolRealArray()
	q.resize(their_opts.size())
	var total = 0.0
	for j in range(cats.size()):
		var share = weights[j] / variants[cats[j] + "|" + their_opts[j].action] if not tables[cats[j]].empty() else weights[j] / per[cats[j]]
		q[j] = pred.dist.get(cats[j], 0.0) * min(share, 1.0)
		total += q[j]
	if total <= 0.000001:
		return null
	for j in range(q.size()):
		q[j] /= total
	# The rest: moves players pick here that aren't options (_solve_node).
	return {"q": q, "confidence": pred.confidence, "spare": clamp(1.0 - total, 0.0, 1.0)}

# How many frames before the other side we could act at the end of `line`'s last step
# (negative: after): the root cell's, or the continuation's in the node above.
func _line_gap(line) -> int:
	if line.size() == 1:
		return _gap.get(_key(line[0][0], line[0][1]), 0)
	var parent = _look_nodes.get(var2str(_first(line, line.size() - 1)))
	if parent == null:
		return 0
	var pair = line[line.size() - 1]
	return parent.gaps.get(pair[0] * parent.theirs.size() + pair[1], 0)

func _finish_cont(a, b, g, result):
	if _look_active == null or not _look_active.has("node"):
		return
	var node = _look_active.node
	node.scores[a * node.theirs.size() + b] = _score(g, result)
	var my_ready = evaluator.ready_tick(result, my_id, MAX_TICKS)
	var their_ready = evaluator.ready_tick(result, opp_id, MAX_TICKS)
	node.gaps[a * node.theirs.size() + b] = their_ready - my_ready
	node.pending -= 1
	if node.pending > 0:
		return
	_solve_node(node)
	_look_nodes[var2str(node.line)] = node
	if Settings.get_bool("debug_logging"):
		_log_node(node)
	_back_up(node.line)
	# 6b: follow this combo's most likely continuation one turn further. With one column
	# (focus), combos only: a guessed reply followed deeper rescored that one row alone, and
	# the single best row was the one whose guess happened to favour it.
	if node.line.size() < look_depth and (_focus < 0 or node.combo):
		var deeper = node.line.duplicate()
		deeper.append([_argmax(node.x), _argmax(node.y)])
		_look_jobs.append(deeper)
	_look_active = null

# Debug: a root node's cell, its one-turn score, and each option's scores.
func _log_node(node):
	var root = node.line[0]
	var parts = []
	for b in range(node.theirs.size()):
		var row = []
		for a in range(node.mine.size()):
			row.append("%.0f" % node.scores[a * node.theirs.size() + b])
		parts.append("%s[%s]" % [node.theirs[b].action, PoolStringArray(row).join(",")])
	var pred = ""
	if node.get("q") != null:
		var shares = []
		for b in range(node.theirs.size()):
			shares.append("%d" % round(node.q.q[b] * 100.0))
		pred = " | predicted %% [%s]" % PoolStringArray(shares).join(",")
	Log.debug("  node d%d %s vs %s: cell %.0f -> %.0f | mine %s | theirs %s%s" % [node.line.size(),
		mine[root[0]].action, theirs[root[1]].action, _cache.get(_key(root[0], root[1]), 0.0), node.value,
		PoolStringArray(_actions_of_cands(node.mine)).join(","), PoolStringArray(parts).join(" "), pred])

func _actions_of_cands(cands: Array) -> Array:
	var out = []
	for c in cands:
		out.append(c.action)
	return out

func _solve_node(node):
	var m = node.mine.size()
	var n = node.theirs.size()
	var M = PoolRealArray()
	M.resize(m * n)
	for i in range(m * n):
		M[i] = node.scores[i]
	var solution = _run_solver(M, m, n)
	node.value = solution.value
	node.x = solution.x
	node.y = solution.y
	var pred = node.get("q")
	if pred != null:
		# Our next turn will lean toward the answer to their likely DI (within the risk
		# cap, as at the root), and that's what this position is worth against it. The
		# line then follows their likeliest DI rather than the equilibrium's.
		# Moves players pick here that aren't options of this node (pred.spare) are
		# expected to be as good for them as the node's equilibrium.
		var q = pred.q
		var spare = pred.get("spare", 0.0)
		if spare > 0.0:
			q = PoolRealArray()
			for j in range(n):
				q.append((1.0 - spare) * pred.q[j] + spare * solution.y[j])
		var s = _shift(M, m, n, solution.x, q, RISK_HP * pred.confidence)
		node.value = s.value
		node.x = s.x
		node.y = q
		_look_stats.predicted = _look_stats.get("predicted", 0) + 1

# A node's value replaces its cell in the node above, re-solved, up to the root cell,
# whose score in the main matrix it then replaces.
func _back_up(line):
	var child = _look_nodes[var2str(line)]
	for steps in range(line.size() - 1, 0, -1):
		var parent = _look_nodes.get(var2str(_first(line, steps)))
		if parent == null:
			return
		var pair = line[steps]
		parent.scores[pair[0] * parent.theirs.size() + pair[1]] = child.value
		_solve_node(parent)
		child = parent
	var key = _key(line[0][0], line[0][1])
	if not _look_original.has(key):
		_look_original[key] = _cache.get(key, 0.0)
		_look_stats.updated += 1
		_look_stats.delta += abs(child.value - _look_original[key])
	if Settings.get_bool("debug_logging"):
		Log.debug("  backup depth %d %s vs %s: %.0f -> %.0f (line %s)" % [line.size(), _cand_text(mine[line[0][0]]),
			_cand_text(theirs[line[0][1]]), _cache.get(key, 0.0), child.value, var2str(line).replace("\n", "")])
	_cache[key] = child.value
	_dirty = true

# Each punish search this turn says what the free action in its root cell was worth:
# its backed-up value minus the cell's one-turn score without the free_turn estimate.
func _learn_punishes():
	var model = evaluator.punish_model
	if model == null:
		return
	for key in _punish_roots:
		var info = _free_turn.get(key)
		if info == null or not _look_original.has(key) or not _cache.has(key):
			continue
		var raw = _look_original[key] - info[3]
		var searched = _cache[key]
		if abs(raw) >= evaluator.win * 0.5 or abs(searched) >= evaluator.win * 0.5:
			continue # a KO either way: no free-action value to learn
		var delta = searched - raw # for us
		var observed = delta if info[0] == my_id else -delta
		model.record(info[0], info[1], info[2], observed)
		Log.debug("PUNISHOBS attacker=%d gap=%d near=%s observed=%.0f" % [info[0], info[1], info[2], observed])
	_punish_roots.clear()

# Options from a simulated position, using catalogs bound to that position's ghost.
# Stuck in a combo: hold with a few DI directions, plus bursts. Still in its own move:
# carry on, or cancel it. Otherwise (the attacker, or the side that recovered first):
# hold plus the fastest attacks, which are what can extend a combo or punish. Facing a
# `threat` (the other side committed to a move still to hit), also parries timed to
# that hit, both heights, and dodges: a player who got up in front of an Impale
# parried it, which attacks alone never showed (the AI thought the Impale was safe).
func _look_options(fighter, catalog, stuck, committed = false, attacks = LOOK_ATTACKS, threat = null, ratings = {}) -> Array:
	var extra = catalog.extra_for("Continue")
	var legal = []
	for action in LegalMoves.get_legal_actions(fighter, extra.get("input_grounded", false), extra.get("input_aerial", false)):
		if not Candidates.is_forfeit(fighter, action):
			legal.append(action)
	var out = []
	if stuck or committed:
		var others = 0
		for action in legal:
			if action == "Continue":
				var base = catalog.coarse(action, false)[0]
				for di in (LOOK_DI if stuck else [null]):
					out.append(Candidates.make(catalog, action, base, false, false, {"x": di[0], "y": di[1]} if di != null else null))
			elif others < LOOK_MAX_OTHER and not action in Candidates.SKIP_ACTIONS:
				out.append(Candidates.make(catalog, action, catalog.coarse(action, false)[0], false, false, null))
				others += 1
		return out
	var ranked = []
	for action in legal:
		if action == "Continue":
			out.append(Candidates.make(catalog, action, catalog.coarse(action, false)[0], false, false, null))
			continue
		var state = fighter.state_machine.get_state(action)
		if state == null:
			continue
		var t = state.get("type")
		var frame = state.get("earliest_hitbox")
		if (t == CharacterState.ActionType.Attack or t == CharacterState.ActionType.Special or t == CharacterState.ActionType.Super) and frame != null and frame > 0:
			ranked.append([-frame, action])
	ranked.sort_custom(self, "_by_value_desc")
	for k in range(min(attacks, ranked.size())):
		var action = ranked[k][1]
		out.append(Candidates.make(catalog, action, catalog.coarse(action, false)[0], false, false, null))
	if threat != null:
		# The fastest attacks can lose to an active hitbox (Cowboy's jabs into Cyborg's
		# spinning Lariat); the punish is often a slower move (HAirSlash, Downward
		# Cleave). So also the attacks this turn's screening rated best.
		var by_rating = []
		for r in ranked:
			if ratings.has(r[1]):
				by_rating.append([ratings[r[1]], r[1]])
		by_rating.sort_custom(self, "_by_value_desc")
		var added = 0
		for r in by_rating:
			if added >= attacks:
				break
			if not r[1] in _actions_of_cands(out):
				out.append(Candidates.make(catalog, r[1], catalog.coarse(r[1], false)[0], false, false, null))
				added += 1
		out += _defenses(fighter, catalog, legal, threat)
	return out

# Best screening score per action (for the side the candidates belong to).
func _ratings(cands: Array, screen: Dictionary) -> Dictionary:
	var out = {}
	for idx in screen:
		var v = _mean(screen, idx)
		var action = cands[idx].action
		if v != -INF and v > out.get(action, -INF):
			out[action] = v
	return out

# Parries timed to the threat's ongoing move (both heights) and dodges, a few of each.
func _defenses(fighter, catalog, legal: Array, threat) -> Array:
	var out = []
	var current = threat.current_state()
	var first = current.get("earliest_hitbox") if current else null
	if first != null and first > current.current_tick:
		var timings = [{"count": first - current.current_tick, "low": false}, {"count": first - current.current_tick, "low": true}]
		var parries = Candidates.parry_actions(catalog, legal)
		for k in range(min(LOOK_MAX_OTHER, parries.size())):
			var keys = {}
			for variant in catalog.parry_variants(parries[k], timings):
				var c = Candidates.make(catalog, parries[k], variant, false, false, null)
				if not keys.has(c.key): # no height widget: both heights are the same input
					keys[c.key] = true
					out.append(c)
	var dodges = 0
	for action in legal:
		if dodges >= LOOK_MAX_OTHER:
			break
		var state = fighter.state_machine.get_state(action)
		if state != null and state.get("type") == CharacterState.ActionType.Defense and OpponentModel.category(null, fighter, action, null) == "dodge":
			# Both ways where it can be reversed: a roll's direction decides whether it
			# escapes (one direction rolled into an Impale that the other escaped).
			out.append(Candidates.make(catalog, action, catalog.coarse(action, false)[0], false, false, null))
			if catalog.can_reverse(action):
				out.append(Candidates.make(catalog, action, catalog.coarse(action, true)[0], true, false, null))
			dodges += 1
	return out

static func _argmax(values) -> int:
	var best = 0
	for i in range(values.size()):
		if values[i] > values[best]:
			best = i
	return best

# The solver, timed (a 17x19 matrix is ~400k inner steps per 400 iterations, on the
# main thread). The pre-2026-09-30 baseline keeps the full iteration count.
func _run_solver(M: PoolRealArray, m: int, n: int) -> Dictionary:
	var t0 = OS.get_ticks_usec()
	var solution = MatrixSolver.solve(M, m, n, SOLVER_ITERATIONS, solver_fixes, SOLVER_GAP if solver_fixes else 0.0)
	_solve_prof = [_solve_prof[0] + 1, _solve_prof[1] + OS.get_ticks_usec() - t0]
	return solution

# Solves the current matrix, estimating any cells not simulated yet. Nothing changed
# since the last solve (same rows and columns, no new result in them): that solution.
func _solve() -> Dictionary:
	var m = rows.size()
	var n = cols.size()
	if not _dirty and last_solution != null and last_solution.x.size() == m and last_solution.y.size() == n:
		return last_solution
	_dirty = false
	_unknown = 0
	var M = PoolRealArray()
	var known = PoolByteArray()
	M.resize(m * n)
	known.resize(m * n)
	for i in range(m):
		for j in range(n):
			var key = _key(rows[i], cols[j])
			M[i * n + j] = _cache.get(key, 0.0)
			known[i * n + j] = 1 if _cache.has(key) else 0
			_unknown += 1 - known[i * n + j]
	var prior_row = PoolRealArray()
	var prior_col = PoolRealArray()
	for mi in rows:
		var v = _mean(_screen_mine, mi)
		prior_row.append(v if v != -INF else 0.0)
	for tj in cols:
		var v = _mean(_screen_theirs, tj)
		prior_col.append(-v if v != -INF else 0.0) # back to my perspective
	M = MatrixSolver.fill_missing(M, known, m, n, prior_row, prior_col)
	# ponytail: root matrix only; lookahead nodes solve without the bonus.
	if super_bonus > 0.0:
		for i in range(m):
			if _is_super(rows[i]):
				for j in range(n):
					M[i * n + j] += super_bonus
	_last_M = M
	last_solution = _run_solver(M, m, n)
	return last_solution

# --- Opponent model (Phase 7) -------------------------------------------------------

# Index (in theirs) of the opponent's habitual move in this situation, or -1.
func _habit_probe() -> int:
	if opponent_model == null:
		return -1
	var action = opponent_model.habit_action(_bucket, HABIT_PROBE_MIN_OBS, HABIT_PROBE_SHARE)
	if action == "":
		return -1
	# Same move, and its most frequent kind (for "Continue" that's the DI direction).
	var top = ""
	var top_n = 0.0
	var counts = opponent_model.counts.get(_bucket, {})
	for c in counts:
		if counts[c] > top_n:
			top = c
			top_n = counts[c]
	var found = -1
	for tj in their_reps:
		if theirs[tj].action == action:
			if _category_of(tj) == top:
				return tj
			if found < 0:
				found = tj
	return found

func _category_of(tj) -> String:
	if not _col_category.has(tj):
		var live = simulator.live
		_col_category[tj] = OpponentModel.category(live, live.get_player(opp_id), theirs[tj].action, theirs[tj].extra)
	return _col_category[tj]

# A habit can only be exploited if one of its moves is a column: the top K by screening
# may miss it (their best-looking moves aren't what they actually do). Adds the
# best-screened move of each frequent category that has no column yet.
func _add_model_columns():
	if not _pop.empty():
		_add_population_columns()
		return
	if opponent_model == null:
		return
	var n = opponent_model.totals.get(_bucket, 0.0)
	if n < MODEL_COLUMN_MIN_OBS:
		return
	var have = {}
	for tj in cols:
		have[_category_of(tj)] = true
	var counts = opponent_model.counts.get(_bucket, {})
	var added = 0
	for category in counts:
		if added >= MODEL_COLUMNS or have.has(category) or counts[category] / n < MODEL_COLUMN_SHARE:
			continue
		for tj in _top(their_reps, _screen_theirs, their_reps.size()):
			if not tj in cols and _category_of(tj) == category:
				cols.append(tj)
				have[category] = true
				added += 1
				break

# With the population model: a column for each category the prediction (population plus
# this match's habits) gives at least POP_COLUMN_SHARE, most likely first. The top K by
# our own screening rates jumps that humans rarely make and misses their blocks and holds.
func _add_population_columns():
	var pred = _predict_opponent({})
	var have = {}
	for tj in cols:
		have[_category_of(tj)] = true
	var ranked = []
	for category in pred.dist:
		if pred.dist[category] >= POP_COLUMN_SHARE and not have.has(category):
			ranked.append([pred.dist[category], category])
	ranked.sort_custom(self, "_by_value_desc")
	var added = 0
	for pair in ranked:
		if added >= POP_COLUMNS:
			break
		var likely = PopulationModel.moves(opp_char, pair[1], _bucket)
		var pick = -1
		for tj in _top(their_reps, _screen_theirs, their_reps.size()):
			if not tj in cols and _category_of(tj) == pair[1]:
				if pick < 0 or likely.get(theirs[tj].action, 0.0) > likely.get(theirs[pick].action, 0.0):
					pick = tj # best-screened first, then the one players pick most
		if pick >= 0:
			cols.append(pick)
			added += 1

# The opponent's predicted category mix {dist, confidence, n}, or null if there's no
# basis for one. With the population model it's the prior (habits on top); without it,
# the habit model alone, with the equilibrium's mix (`prior`) as its prior.
func _predict_opponent(prior: Dictionary):
	if _pop.empty():
		if opponent_model == null:
			return null
		var p = opponent_model.predict(_bucket, prior)
		return p if p.n >= MODEL_COLUMN_MIN_OBS else null
	if opponent_model == null:
		return {"dist": _pop, "confidence": pop_confidence, "n": 0.0}
	var pred = opponent_model.predict_layered(_bucket, prev_theirs, _pop, POP_PRIOR_WEIGHT)
	pred.confidence = max(pop_confidence, pred.confidence)
	return pred

# Safe exploitation. q = the predicted column mix (the model's category prediction,
# spread within each category like the equilibrium, or onto the category's
# best-screened column if the equilibrium never plays it). Our mix moves from the
# equilibrium toward the best answer to q: x = (1 - t) * x_eq + t * best, with the
# largest t whose worst case (a perfect counter) is at most RISK_HP x confidence below
# the equilibrium's. Gains grow linearly in t, so this is the most we can take within
# the risk budget. (A restricted Nash response was tried first: at the trust levels a
# match produces, it barely moved from the equilibrium.)
func _exploit_solution(solution):
	var n = cols.size()
	var m = rows.size()
	if _last_M == null or _last_M.size() != m * n or solution.y.size() != n:
		return null
	# Mid-move, the opponent answers what they can see we're doing: their habits from
	# open play say nothing about that, and the equilibrium already weighs their best
	# answer (a player saw it carry on into their counter when it had meant to cancel).
	if _committed:
		return null
	var prior = {}
	var mass = {}
	var count = {}
	for j in range(n):
		var c = _category_of(cols[j])
		prior[c] = prior.get(c, 0.0) + solution.y[j]
		mass[c] = mass.get(c, 0.0) + solution.y[j]
		count[c] = count.get(c, 0) + 1
	var pred = _predict_opponent(prior)
	if pred == null:
		return null
	# Where the equilibrium never plays a category, its mass goes to the column of that
	# category the opponent's screening rates best (what a player would pick).
	var fallback = {}
	for j in range(n):
		var c = _category_of(cols[j])
		if mass[c] <= 0.000001 and (not fallback.has(c) or _mean(_screen_theirs, cols[j]) > _mean(_screen_theirs, cols[fallback[c]])):
			fallback[c] = j
	var by_move = _move_shares(n) if not _pop.empty() else []
	var q = PoolRealArray()
	q.resize(n)
	var total = 0.0
	for j in range(n):
		var c = _category_of(cols[j])
		var share = solution.y[j] / mass[c] if mass[c] > 0.000001 else (1.0 if fallback[c] == j else 0.0)
		if not by_move.empty() and by_move[j] >= 0.0:
			share = by_move[j]
		q[j] = pred.dist.get(c, 0.0) * share
		total += q[j]
	if total <= 0.000001:
		return null
	# Moves players pick here that aren't columns (by_move shares are real shares, not
	# shares of the columns): expected to be as good for them as the equilibrium.
	var spare = max(0.0, 1.0 - total)
	for j in range(n):
		q[j] = (q[j] + spare * solution.y[j]) / (total + spare)
	var s = _shift_toward(solution, q, RISK_HP * pred.confidence)
	if s.t <= 0.0 or s.gain < MIN_EXPLOIT_GAIN:
		_exploit = {"t": 0.0, "confidence": pred.confidence, "gain": 0.0, "x": solution.x}
		return null
	_exploit = {"t": s.t, "confidence": pred.confidence, "gain": s.gain, "x": s.x}
	return {"x": s.x}

# Each column's share of its category by how often players of this character pick that
# move there (PopulationModel.moves; held-out: the right move first 51% of the time, the
# equilibrium's guess 28%): the move's real share, not renormalised over the columns (that
# gave Impale 22% of the opening where players pick it 5%). Moves the table lacks get
# MOVE_FLOOR; a move with several columns (variants) splits its share evenly. -1 for a
# category the table doesn't know.
const MOVE_FLOOR = 0.01
func _move_shares(n: int) -> Array:
	var weights = []
	var per_action = {}
	var known = {}
	for j in range(n):
		var key = _category_of(cols[j]) + "|" + theirs[cols[j]].action
		per_action[key] = per_action.get(key, 0) + 1
	for j in range(n):
		var c = _category_of(cols[j])
		if not known.has(c):
			known[c] = PopulationModel.moves(opp_char, c, _bucket)
		var w = -1.0
		if not known[c].empty():
			w = max(known[c].get(theirs[cols[j]].action, 0.0), MOVE_FLOOR) / per_action[c + "|" + theirs[cols[j]].action]
		weights.append(w)
	return weights

# The equilibrium shifted toward the best answer to q (a predicted mix over cols), as
# far as a perfect counter would cost at most `budget` more: {t, gain vs q, x}.
func _shift_toward(solution, q: PoolRealArray, budget: float) -> Dictionary:
	return _shift(_last_M, rows.size(), cols.size(), solution.x, q, budget)

# The same for any m x n matrix M (my score) and equilibrium mix x_eq; also returns the
# shifted mix's expected value against q ("value").
static func _shift(M: PoolRealArray, m: int, n: int, x_eq: PoolRealArray, q: PoolRealArray, budget: float) -> Dictionary:
	var best = 0
	var best_v = -INF
	for i in range(m):
		var v = MatrixSolver.row_value(M, n, i, q)
		if v > best_v:
			best = i
			best_v = v
	var eq_v = 0.0
	for i in range(m):
		eq_v += x_eq[i] * MatrixSolver.row_value(M, n, i, q)
	var eq_worst = _worst(M, m, n, x_eq, -1, 0.0)
	var t = 0.0
	for step in range(10, 0, -1): # largest t in 0.1 steps within the budget
		var tt = step / 10.0
		var risk = eq_worst - _worst(M, m, n, x_eq, best, tt)
		if risk <= budget and risk <= EXPLOIT_RISK_PER_GAIN * tt * (best_v - eq_v):
			t = tt
			break
	var x = PoolRealArray()
	x.resize(m)
	for i in range(m):
		x[i] = (1.0 - t) * x_eq[i] + (t if i == best else 0.0)
	return {"t": t, "gain": t * (best_v - eq_v), "x": x, "value": eq_v + t * (best_v - eq_v)}

# Undo retry: the player saw `retry_shown` here and most likely counters it. q = softmax
# (RETRY_TEMP) of their gain against the shown move's rows; null = play as usual.
func _retry_solution(solution):
	var n = cols.size()
	var m = rows.size()
	if retry_shown == "" or _committed or _last_M == null or _last_M.size() != m * n or solution.y.size() != n:
		return null
	var shown = []
	for i in range(m):
		if mine[rows[i]].action == retry_shown:
			shown.append(i)
	if shown.empty():
		_retry = {"t": 0.0, "gain": 0.0, "x": solution.x, "why": "not a row"}
		return null
	var gains = []
	var top = -INF
	for j in range(n):
		var g = 0.0
		for i in shown:
			g -= _last_M[i * n + j]
		g /= shown.size()
		gains.append(g)
		top = max(top, g)
	var q = PoolRealArray()
	q.resize(n)
	var total = 0.0
	for j in range(n):
		q[j] = exp((gains[j] - top) / RETRY_TEMP)
		total += q[j]
	for j in range(n):
		q[j] /= total
	# With the population model: what players pick on a retry, by category (situation, their
	# first try, what we showed; held-out log-loss 1.50 vs 1.88 for first tries), and the
	# softmax only within each category, toward its best counters.
	var pc = {}
	if population and retry_cats.size() == 2:
		pc = PopulationModel.predict(PopulationModel.retry_keys(_bucket, retry_cats[0], retry_cats[1]))
	if not pc.empty():
		var in_cat = {}
		for j in range(n):
			var c = _category_of(cols[j])
			in_cat[c] = in_cat.get(c, 0.0) + q[j]
		var by_cat = PoolRealArray()
		by_cat.resize(n)
		var mass = 0.0
		for j in range(n):
			var c = _category_of(cols[j])
			by_cat[j] = pc.get(c, 0.0) * q[j] / max(in_cat[c], 1e-12)
			mass += by_cat[j]
		if mass > 0.0:
			for j in range(n):
				q[j] = by_cat[j] / mass
	_retry = _shift_toward(solution, q, RETRY_RISK_HP)
	_retry["cats"] = retry_cats if not pc.empty() else [] # the retry table was used
	if _retry.gain < 1.0: # we already play the answer (shifting toward it changes nothing)
		_retry = {"t": 0.0, "gain": 0.0, "x": solution.x}
		return null
	return _retry

# Our worst case (the opponent's best column) with mix x shifted by t toward row `best`.
func _worst_case(x: PoolRealArray, best: int, t: float) -> float:
	return _worst(_last_M, rows.size(), cols.size(), x, best, t)

static func _worst(M: PoolRealArray, m: int, n: int, x: PoolRealArray, best: int, t: float) -> float:
	var worst = INF
	for j in range(n):
		var v = 0.0
		for i in range(m):
			var w = (1.0 - t) * x[i] + (t if i == best else 0.0)
			v += w * M[i * n + j]
		worst = min(worst, v)
	return worst

# Lab habit bot: in a bucket with a habit, plays that category HABIT_RATE of the time
# (its best-screened move of the category), otherwise normally. -1 = no habit now.
func _habit_pick() -> int:
	var live = simulator.live
	var me = live.get_player(my_id)
	var category = habits.get(OpponentModel.bucket(live, me), "")
	if category == "" or rng.randf() >= HABIT_RATE:
		return -1
	var best = -1
	var best_v = -INF
	for mi in range(mine.size()):
		if OpponentModel.category(live, me, mine[mi].action, mine[mi].extra) != category:
			continue
		var v = _mean(_screen_mine, mi)
		if best < 0 or v > best_v:
			best = mi
			best_v = v
	if best >= 0:
		_habit_played = category
	return best

# --- Helpers ------------------------------------------------------------------------

# One candidate per move: its base variant (no reverse/free cancel). While stuck in
# hitstun each DI direction is its own option, since DI is the real decision then.
# One candidate per move (and DI direction) to screen: its first variant. Screening a
# spread of dash/jump variants and the opponent's reverses and feints too was tried on
# 2026-10-01: at Hard it cost -452 HP per match (thinking finished the matrix 67% of the
# time instead of 87%) and was neutral at Max, where it only made thinking longer.
func _representatives(cands: Array) -> Array:
	var seen = {}
	var reps = []
	for k in range(cands.size()):
		var c = cands[k]
		if c.reverse or c.feint:
			continue
		var id = c.action + "|" + var2str(c.extra.DI)
		if seen.has(id):
			continue
		seen[id] = true
		reps.append(k)
	return reps

# Probes: hold, the fastest attack and a defensive option; or everything if the fighter
# only has a few options (e.g. stuck in hitstun).
func _probes(cands: Array, reps: Array, fighter) -> Array:
	if reps.size() <= 3:
		return reps.duplicate()
	var probes = []
	var fastest = -1
	var fastest_frame = 1000000
	var defence = -1
	for k in reps:
		var action = cands[k].action
		if action == "Continue" and probes.empty():
			probes.append(k)
			continue
		var state = fighter.state_machine.get_state(action)
		if state == null:
			continue
		var t = state.get("type")
		var frame = state.get("earliest_hitbox")
		if (t == CharacterState.ActionType.Attack or t == CharacterState.ActionType.Special) and frame != null and frame > 0 and frame < fastest_frame:
			fastest = k
			fastest_frame = frame
		elif t == CharacterState.ActionType.Defense and defence < 0:
			defence = k
	for k in [fastest, defence]:
		if k >= 0 and not k in probes:
			probes.append(k)
	if probes.empty():
		probes.append(reps[0])
	return probes

func _top(reps: Array, screen: Dictionary, k: int) -> Array:
	var ranked = []
	for idx in reps:
		ranked.append([_mean(screen, idx), idx])
	ranked.sort_custom(self, "_by_value_desc")
	var out = []
	for j in range(min(k, ranked.size())):
		out.append(ranked[j][1])
	return out

func _by_value_desc(a, b):
	return a[0] > b[0]

func _mean(screen: Dictionary, idx) -> float:
	var s = screen.get(idx, [0.0, 0])
	return s[0] / s[1] if s[1] > 0 else -INF

func _pick_from_screening() -> int:
	var best = -INF
	for mi in my_reps:
		best = max(best, _fallback_value(mi))
	if best == -INF:
		return my_reps[0]
	var weights = []
	var total = 0.0
	for mi in my_reps:
		var v = _fallback_value(mi)
		var w = exp((v - best) / SCREEN_TEMPERATURE) if v != -INF else 0.0
		weights.append(w)
		total += w
	var pick = rng.randf() * total
	for i in range(my_reps.size()):
		pick -= weights[i]
		if pick <= 0.0:
			return my_reps[i]
	return my_reps[0]

# A move's worth for the fallback pick (thinking stopped mid-screening): the mean of
# its result against the opponent holding and against their attack probe. By then every
# move has faced the hold, but only some (blocks first) the attack. Comparing whatever
# each had faced favoured attacks, which look fine against someone standing still, so
# the fallback almost never blocked ("random moves, anything but blocking", Workshop).
# A move not yet tested against the attack is assumed to do no better there than
# standing still would. -INF if it hasn't faced the hold yet.
#
# With `history` (carry_over), a result missing this turn is the move's usual one in
# this situation. Without it, a turn with only a dozen simulations knew nothing but the
# blocks it tests first, and could only block (custom characters at 70-370 ms per sim).
func _fallback_value(mi) -> float:
	if not safe_fallback:
		return _mean(_screen_mine, mi)
	var vs_hold = _usual(mi, _their_probes[0], 0) if not _their_probes.empty() else null
	if vs_hold == null:
		return _mean(_screen_mine, mi)
	var attack = _their_attack_probe()
	if attack < 0:
		return vs_hold
	var vs_attack = _usual(mi, attack, 2)
	if vs_attack == null:
		var standing = _usual(_my_hold, attack, 2) if _my_hold >= 0 else null
		vs_attack = min(vs_hold, standing) if standing != null else vs_hold
	return (vs_hold + vs_attack) / 2.0

# Our move mi against their candidate tj: this turn's result, else its usual one from
# `history` (slot 0 = vs their first probe, 2 = vs their attack probe), else null.
func _usual(mi, tj, slot):
	var v = _cache.get(_key(mi, tj))
	if v != null or not carry_over:
		return v
	var e = _history_of(mi)
	return _base_now + e[slot] if e != null and e[slot + 1] > 0 else null

func _hist_key(mi) -> String:
	return mine[mi].action + "|" + var2str(mine[mi].extra.DI)

func _history_of(mi):
	return history.get(_my_bucket, {}).get(_hist_key(mi))

# Moves with no history in this situation first (as listed), then by their usual result.
func _history_order(reps: Array) -> Array:
	var out = []
	var known = []
	for mi in reps:
		var e = _history_of(mi)
		if e == null or e[1] == 0:
			out.append(mi)
		else:
			known.append([(e[0] + (e[2] if e[3] > 0 else e[0])) / 2.0, mi])
	known.sort_custom(self, "_by_value_desc")
	for pair in known:
		out.append(pair[1])
	return out

# Scores carry the whole position (the HP lead above all), so `history` keeps each
# result relative to its turn's baseline: the mean of what our moves got against their
# first probe, minus what those moves usually get (so testing only our best moves on a
# short turn doesn't read as a better position).
func _turn_baseline() -> float:
	if _their_probes.empty():
		return 0.0
	var rel = 0.0
	var rel_n = 0
	var raw = 0.0
	var raw_n = 0
	for mi in my_reps:
		var s = _cache.get(_key(mi, _their_probes[0]))
		if s == null:
			continue
		s = clamp(s, -MatrixSolver.FILL_CAP, MatrixSolver.FILL_CAP) # a KO is not a baseline
		raw += s
		raw_n += 1
		var e = _history_of(mi)
		if e != null and e[1] > 0:
			rel += s - e[0]
			rel_n += 1
	if rel_n >= 2:
		return rel / rel_n
	return raw / raw_n if raw_n > 0 else 0.0

# End of turn: this turn's screening results join the running averages (the last few
# turns count most).
func _update_history():
	_base_now = _turn_baseline()
	if not carry_over or _their_probes.empty():
		return
	if not history.has(_my_bucket):
		history[_my_bucket] = {}
	var bucket = history[_my_bucket]
	var probes = [_their_probes[0], _their_attack_probe()]
	for mi in my_reps:
		var e = bucket.get(_hist_key(mi), [0.0, 0, 0.0, 0])
		for k in range(2):
			var s = _cache.get(_key(mi, probes[k])) if probes[k] >= 0 else null
			if s != null:
				e[2 * k + 1] += 1
				e[2 * k] += (clamp(s - _base_now, -MatrixSolver.FILL_CAP, MatrixSolver.FILL_CAP) - e[2 * k]) / min(e[2 * k + 1], 4)
		if e[1] > 0 or e[3] > 0:
			bucket[_hist_key(mi)] = e

# Their attack probe (the fastest attack, second after hold), or -1 if they have none.
# Their representative in `category` that players of this character pick most here
# (at least 5% of that category), or -1.
func _likely_move(category: String) -> int:
	var table = PopulationModel.moves(opp_char, category, _bucket)
	var best = -1
	var best_p = 0.05
	for tj in their_reps:
		var p = table.get(theirs[tj].action, 0.0)
		if p > best_p and _category_of(tj) == category:
			best = tj
			best_p = p
	return best

func _their_attack_probe() -> int:
	if _their_probes.size() < 2:
		return -1
	var p = _their_probes[1]
	if theirs[p].action == "Continue" or _category_of(p) in ["move", "jump", "dodge", "block"]:
		return -1
	return p

# The solver's average mix keeps a little weight on moves it has all but ruled out
# (a player saw it play a move worth a few percent instead of its 33% parry).
# Per move, not per variant: a move's share is often split over several aims/timings.
func _purified(x: PoolRealArray) -> PoolRealArray:
	var share = {}
	for i in range(x.size()):
		share[mine[rows[i]].action] = share.get(mine[rows[i]].action, 0.0) + x[i]
	var out = PoolRealArray()
	out.resize(x.size())
	var total = 0.0
	for i in range(x.size()):
		out[i] = x[i] if share[mine[rows[i]].action] >= PURIFY else 0.0
		total += out[i]
	if total <= 0.0:
		return x
	for i in range(x.size()):
		out[i] /= total
	if solver_fixes and _worst_case(out, -1, 0.0) < _worst_case(x, -1, 0.0) - PURIFY_SLACK:
		return x
	return out

func _sample(x: PoolRealArray) -> int:
	var pick = rng.randf()
	for i in range(x.size()):
		pick -= x[i]
		if pick <= 0.0:
			return i
	return x.size() - 1

func _add_mine(c) -> int:
	for k in range(mine.size()):
		if mine[k].key == c.key:
			return k
	if not Candidates.usable(simulator.live.get_player(my_id), c):
		return -1 # callers skip it
	mine.append(c)
	return mine.size() - 1

func _actions_of(indices: Array) -> Array:
	var out = []
	for k in indices:
		if not mine[k].action in out:
			out.append(mine[k].action)
	return out

# Cell key: our candidate and theirs in one int (a turn has a few hundred candidates).
func _key(mi, tj) -> int:
	return mi * 65536 + tj

func _score(g, result) -> float:
	return evaluator.evaluate(g, my_id, result, MAX_TICKS)

func _learn_ranges(g):
	if range_model == null:
		return
	if g.get_player(opp_id).hp < _start_hp[opp_id - 1]:
		range_model.record_hit(my_id, _start_distance)
	if g.get_player(my_id).hp < _start_hp[my_id - 1]:
		range_model.record_hit(opp_id, _start_distance)

func _hold() -> Dictionary:
	return {"action": "Continue", "data": null, "extra": catalogs[my_id].extra_for("Continue")}

func _mix_text(indices: Array, cands: Array, weights: PoolRealArray) -> String:
	var parts = []
	var order = []
	for i in range(indices.size()):
		order.append([weights[i], i])
	order.sort_custom(self, "_by_value_desc")
	for pair in order:
		if pair[0] < 0.05:
			break
		var c = cands[indices[pair[1]]]
		var di = c.extra.get("DI", {"x": 0, "y": 0})
		var di_text = " DI(%d,%d)" % [di.x, di.y] if di.x != 0 or di.y != 0 else ""
		parts.append("%s%s%s%s %d%%" % [c.action, " R" if c.reverse else "", " FC" if c.feint else "", di_text, int(round(pair[0] * 100))])
	return PoolStringArray(parts).join(", ")

static func _first(values: Array, n: int) -> Array:
	var out = []
	for i in range(min(n, values.size())):
		out.append(values[i])
	return out
