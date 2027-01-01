extends Reference
# GPACA learner (section 14) + the arbiter's trust model.
#
# The learner does two jobs:
#   1. Trust — track how reliably each proposer (the fast "skills" path, the
#      reasoner, the planner) has produced good outcomes, and feed those weights
#      to the arbiter so it leans on whichever source is actually working.
#   2. Consolidate — persist the learned stores (adapt, neural, episodes) and
#      expose reversible resets, because every change must be rollback-able.
#
# Trust update is a simple bounded learner: after each observed outcome r in
# [-1, 1] for the source that proposed the chosen action,
#   trust[s] <- clamp(trust[s] + lr * (r - trust[s]), lo, hi)
# so a source that keeps delivering settles near the average reward it earns.

const TAG := "PZX"

const SOURCES := ["skills", "reasoner", "planner"]
const TRUST_LO := 0.2
const TRUST_HI := 2.5

var trust := {}        # source -> weight
var uses := {}         # source -> times its proposal was chosen
var wins := {}         # source -> summed outcome of chosen proposals
var lr := 0.10

var adapt = null       # adapt.gd (procedural memory) — for consolidation
var neural = null      # neural.gd
var memory = null      # memory.gd

func _init():
	for s in SOURCES:
		trust[s] = 1.0
		uses[s] = 0
		wins[s] = 0.0

func reset_trust():
	for s in SOURCES:
		trust[s] = 1.0
		uses[s] = 0
		wins[s] = 0.0

func set_stores(a, n, m):
	adapt = a
	neural = n
	memory = m

# Record that `source` proposed the action that was taken, and how it turned out.
# outcome in [-1, 1]: +1 clean hit / win, 0 neutral, -1 whiff / blocked / parried / loss.
func record(source: String, outcome: float):
	if not trust.has(source):
		trust[source] = 1.0
	outcome = clamp(outcome, -1.0, 1.0)
	var t := float(trust[source])
	trust[source] = clamp(t + lr * (outcome - t), TRUST_LO, TRUST_HI)
	uses[source] = int(uses.get(source, 0)) + 1
	wins[source] = float(wins.get(source, 0.0)) + outcome

func weight(source: String) -> float:
	return float(trust.get(source, 1.0))

func trust_summary() -> String:
	var parts := []
	for s in SOURCES:
		parts.append(str(s) + " " + "%.2f" % float(trust.get(s, 1.0)))
	return "trust[" + ", ".join(parts) + "]"

# Consolidation: persist the learned stores. Called when idle / on a schedule.
func consolidate():
	if adapt != null:
		adapt.save_state()
	if neural != null:
		neural.save_state()
	if memory != null:
		memory.consolidate()

# Reversible resets (design rule 5: everything learned can be rolled back).
func reset_adapt():
	if adapt != null:
		adapt.reset()

func reset_neural():
	if neural != null:
		neural.reset()

func reset_memory():
	if memory != null:
		memory.reset()