# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# What a free action is worth: when one fighter can act `gap` frames before the other
# (the other is still in its own move), how many HP-equivalent points can it make of
# that, beyond what the one-turn evaluation already credits (frame_adv)?
#
# The one-turn score stops at the next decision point, where the simulated opponent
# just waits; a long recovery looked nearly free. In playtests ~75% of the HP the AI
# lost in its worst exchanges came from turns it spent stuck in a move it had
# committed to. The full punish search (MatrixBrain's punish lookahead) only covers a
# few cells per turn; this estimate prices every cell, and is learned from those
# searches: each one says what the free action was really worth there.
#
# Per attacking fighter, by gap bucket and whether the defender ended inside the
# attacker's reach (RangeModel). Starts from PRIOR (fitted on lab games, base cast),
# shrunk toward the fighter's own observations as they come in. Shared by both brains.

const MIN_GAP = 5                  # same as MatrixBrain.PUNISH_MIN_GAP
const GAPS = [5, 10, 20, 40, 80]   # bucket lower bounds (frames)
# Lab, 2026-09-30 (scripts/punish_fit.py, 135 searches, base cast at Hard): means near
# 139/93/86/321, far 56/72/39/154 by bucket, noisy and skewed by combos. Smoothed so
# more time is never worth less; a fighter's own observations take over as they come.
# 80+ (2026-11-14): gaps past the 60-tick simulation cap are measured since then; player
# reports cost the AI 305 HP near (n 20) when stuck that long, the lab's raw 40+ was 321.
const PRIOR = {true: [100.0, 110.0, 120.0, 200.0, 320.0], false: [55.0, 60.0, 60.0, 100.0, 160.0]} # near / far
const PRIOR_WEIGHT = 6.0           # observations the prior counts as
const CLAMP = 1000.0               # one observation counts at most this much

var _sum = {}
var _n = {}

func _init():
	for id in [1, 2]:
		_sum[id] = {true: [0.0, 0.0, 0.0, 0.0, 0.0], false: [0.0, 0.0, 0.0, 0.0, 0.0]}
		_n[id] = {true: [0, 0, 0, 0, 0], false: [0, 0, 0, 0, 0]}

static func bucket(gap: int) -> int:
	for b in range(GAPS.size() - 1, -1, -1):
		if gap >= GAPS[b]:
			return b
	return -1

# Expected extra value for `attacker_id` of acting `gap` frames early.
func value(attacker_id: int, gap: int, near: bool) -> float:
	var b = bucket(gap)
	if b < 0:
		return 0.0
	return (PRIOR[near][b] * PRIOR_WEIGHT + _sum[attacker_id][near][b]) / (PRIOR_WEIGHT + _n[attacker_id][near][b])

func record(attacker_id: int, gap: int, near: bool, observed: float):
	var b = bucket(gap)
	if b < 0:
		return
	_sum[attacker_id][near][b] += clamp(observed, -CLAMP, CLAMP)
	_n[attacker_id][near][b] += 1

func describe() -> String:
	var parts = []
	for id in [1, 2]:
		var cells = []
		for near in [true, false]:
			for b in range(GAPS.size()):
				cells.append("%.0f/%d" % [value(id, GAPS[b], near), _n[id][near][b]])
		parts.append("P%d %s" % [id, PoolStringArray(cells).join(" ")])
	return "free turn (near 5+ 10+ 20+ 40+ | far ...): " + PoolStringArray(parts).join("; ")
