# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Base class for brains: time-sliced, resumable simulation work.
#
# Work items go through a priority queue. Each item becomes one simulation job
# (restore a ghost, apply both inputs, tick to the next decision point). Jobs are
# resumable: a job can tick a few frames' worth now and continue next frame, so every
# frame's thinking stays close to its budget whatever a simulation costs, and the game
# keeps its frame rate. Each brain owns its own ghost, so paused jobs of different
# brains (or the verifier, which uses ghost 0) never interfere.
#
# Subclasses implement:
#   _prepare_task(task) -> {inputs, max_ticks, stop} or null (null = nothing to simulate);
#                          optional "ghost" (pool index, default ghost_index),
#                          "source" (game to copy from, default the live game) and
#                          "track" (record positions in result.track)
#   _finish_task(task, ghost, result)   the ghost holds the simulated end state
#   _on_idle() -> bool                  queue ran dry; queue more work and return true,
#                                       or return false when thinking is complete

const PriorityQueue = preload("res://pzx/yomih/PriorityQueue.gd")
const Log = preload("res://pzx/yomih/Log.gd")
const Settings = preload("res://pzx/yomih/Settings.gd")

var simulator = null
var ghost_index = 1
var queue = PriorityQueue.new()
var sims_run = 0
# Work target (Difficulty "sims"): the level locks in once it has run this many
# simulations this turn or its analysis is complete, however long that takes on this
# machine (Controller._think). 0 = time-based (think_cap).
var sims_target = 0

var _job = null                # {task, g, play}
var last_sim = ""              # lab diagnostics: inputs of the most recent simulation
var _avg_restore_usec = 5000.0 # moving averages, persist across turns
var _avg_tick_usec = 400.0
var job_usec = 0               # CPU time of the job being finished (restore + ticks), for profiling
# This turn: frame budget handed to step(), and how much of it was given back because
# the next restore wouldn't fit (docs/AUDIT-2026-11-14.md O2).
var budget_given_usec = 0
var budget_unused_usec = 0

func _init(simulator_, ghost_index_):
	simulator = simulator_
	ghost_index = ghost_index_

# Drops any queued or paused work (new turn, undo).
func reset_work():
	settle()
	queue.clear()
	sims_run = 0
	budget_given_usec = 0
	budget_unused_usec = 0

# Finishes a paused simulation (result discarded) so the ghost is left at a stable
# decision point. Resetting or freeing a ghost stopped mid-simulation (mid-grab,
# mid-hitlag, ...) crashed the engine now and then (the recurring access violation).
# Costs at most the rest of one simulation, a few ms.
func settle():
	if _job == null:
		return
	var g = _job.g
	if is_instance_valid(g) and g.is_inside_tree():
		last_sim += " (settled after being cut off)"
		simulator.continue_play(_job.play, 1 << 20)
	_job = null

# Runs work for about budget_usec. Returns true when thinking is complete. Always
# makes some progress, so a tiny budget can't stall thinking.
func step(budget_usec) -> bool:
	var stop_at = OS.get_ticks_usec() + budget_usec
	budget_given_usec += budget_usec
	var progressed = false
	# Reaching the work target ends the step, so the work doesn't depend on the frame
	# budget (lab copies use 200 ms slices; at 30 ms, 37% of decisions still overshot).
	# Already past it (improving while a human decides), the step runs as before.
	var was_done = work_done()
	while true:
		var now = OS.get_ticks_usec()
		if progressed and (now >= stop_at or (not was_done and work_done())):
			return false
		if _job == null:
			if queue.empty():
				if not _on_idle():
					return true
				progressed = true # a stage change (solves, queueing) is this frame's work too
				continue
			# Don't start a restore we can't finish in this frame's budget.
			if progressed and now + _avg_restore_usec > stop_at:
				budget_unused_usec += stop_at - now
				return false
			var task = queue.pop()
			var spec = _prepare_task(task)
			if spec == null:
				continue
			var g = simulator.ghost(spec.get("ghost", ghost_index))
			if Settings.get_bool("crumbs"):
				Log.crumb("g%d sim %s" % [ghost_index, _describe_inputs(spec.inputs)])
			if simulator.diagnose:
				last_sim = _describe_inputs(spec.inputs)
			Log.trace("  restore ghost %d for %s" % [ghost_index, str(task)])
			simulator.restore(g, spec.get("source"))
			Log.trace("  restored")
			var restored = OS.get_ticks_usec()
			_avg_restore_usec = 0.9 * _avg_restore_usec + 0.1 * (restored - now)
			job_usec = restored - now
			_job = {"task": task, "g": g, "play": simulator.begin_play(g, spec.inputs, spec.max_ticks, spec.stop, spec.get("track", false))}
			progressed = true
			continue
		var remaining = max(stop_at - now, 0)
		var steps = max(1, int(remaining / max(_avg_tick_usec, 50.0)))
		var before = _job.play.result.ticks
		var t0 = OS.get_ticks_usec()
		Log.trace("  play %d ticks from %d" % [steps, before])
		var done = simulator.continue_play(_job.play, steps)
		var ticked = _job.play.result.ticks - before
		job_usec += OS.get_ticks_usec() - t0 # every slice: a job can span several frames
		if ticked > 0:
			_avg_tick_usec = 0.9 * _avg_tick_usec + 0.1 * (float(OS.get_ticks_usec() - t0) / ticked)
		progressed = true
		if done:
			Log.crumb("g%d done" % ghost_index)
			var job = _job
			_job = null
			sims_run += 1
			Log.trace("  finish task")
			_finish_task(job.task, job.g, job.play.result)
	return false

static func _describe_inputs(inputs) -> String:
	var parts = []
	for id in inputs:
		var i = inputs[id]
		parts.append("P%d %s %s %s" % [id, i.action, str(i.data), str(i.extra)])
	return PoolStringArray(parts).join(" | ")

func work_done() -> bool:
	return sims_target > 0 and sims_run >= sims_target

# Whether the brain has done enough to decide well; until then it may keep thinking a
# little after the opponent locks in (see Controller._think).
func essential_done() -> bool:
	return true

func _prepare_task(_task):
	return null

func _finish_task(_task, _g, _result):
	pass

func _on_idle() -> bool:
	return false
