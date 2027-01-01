extends Reference
# GPACA long-term memory (section 8, non-neural build).
#
# Three stores, per the doc and CoALA/Soar:
#   Episodic   — what happened: a bounded log of recent matches and key events,
#                sampled fairly (reservoir sampling, Theorem 7) so no single
#                era crowds out the rest.
#   Semantic   — what is true: the move database (movedb.gd). Facts about moves,
#                read from the game's own data. Referenced, not duplicated here.
#   Procedural — how to do things: the learned models (adapt.gd linear +
#                neural.gd), the agent's skills and policies. Referenced here.
#
# This module owns the episodic store and the consolidation hooks; the other two
# stores live in their own modules and are reached through the agent.

const TAG := "PZX"
const EP_PATH := "user://pzx/episodes.json"
const EP_DIR := "user://pzx"
const EP_MAX := 64          # reservoir capacity

var episodes := []          # bounded, fairly-sampled match/event log
var _seen := 0              # total episodes ever written (for reservoir rate)
var loaded := false

func load_state():
	if loaded:
		return
	loaded = true
	episodes = []
	_seen = 0
	var f = File.new()
	if f.file_exists(EP_PATH):
		if f.open(EP_PATH, File.READ) == OK:
			var parsed = JSON.parse(f.get_as_text())
			f.close()
			if parsed.error == OK and typeof(parsed.result) == TYPE_DICTIONARY:
				var e = parsed.result.get("episodes", [])
				if typeof(e) == TYPE_ARRAY:
					episodes = e
				_seen = int(parsed.result.get("seen", episodes.size()))

func save_state():
	var d = Directory.new()
	if not d.dir_exists(EP_DIR):
		d.make_dir_recursive(EP_DIR)
	var out := {"seen": _seen, "episodes": episodes}
	var f = File.new()
	if f.open(EP_PATH, File.WRITE) == OK:
		f.store_string(JSON.print(out))
		f.close()

# Write an episode. Uses reservoir sampling so a fixed-size log stays a fair
# sample of all history: after N writes every episode is kept with prob N/t.
func log_episode(record: Dictionary):
	_seen += 1
	record["t"] = OS.get_ticks_msec()
	if episodes.size() < EP_MAX:
		episodes.append(record)
		return
	# With probability EP_MAX / t, replace a uniformly random slot.
	var slot := randi() % _seen
	if slot < EP_MAX:
		episodes[slot] = record

# Retrieve recent episodes (most recent last). cue is unused in the [S] build
# beyond optional filtering; kept for contract symmetry with the neural build.
func retrieve(cue: Dictionary = {}, k: int = 8) -> Array:
	var start: int = episodes.size() - k
	if start < 0:
		start = 0
	var out := []
	for i in range(start, episodes.size()):
		out.append(episodes[i])
	return out

# Most recent match outcome summary, or {} if none.
func last_match() -> Dictionary:
	if episodes.empty():
		return {}
	return episodes[episodes.size() - 1]

func episode_count() -> int:
	return episodes.size()

func total_seen() -> int:
	return _seen

# Consolidation hook (called when idle): persist the episodic log. The semantic
# and procedural stores save themselves (movedb on scan, adapt/neural on update).
func consolidate():
	save_state()

func reset():
	episodes = []
	_seen = 0
	save_state()