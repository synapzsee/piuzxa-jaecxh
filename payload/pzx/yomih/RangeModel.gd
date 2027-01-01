# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Learns each fighter's threat range: the distances from which they actually land hits.
#
# Every simulation the AI runs starts from the live position; when one ends with a
# fighter having dealt damage, the starting distance is evidence that this fighter can
# hit from *at least* that far (melee reach, lunges, projectiles, teleports: whatever
# the moves really do, modded characters included). Hits are only ever observed from
# distances where fighting happened, so the reach is the largest distance seen, never
# below the default, and kept for the whole match. A distance counts once a second hit
# from it is seen: a single simulation can be a fluke.
#
# Two things that didn't work. A percentile underestimated badly: after a long
# close-range exchange every sample was ~35 px. A window of the last 200 hits forgot
# within a few turns: one turn adds dozens of hits, all from the same distance.
#
# Shared by both brains for a match (the simulations are the same physics).

const DEFAULT_RANGE = 110.0

var _range = {1: DEFAULT_RANGE, 2: DEFAULT_RANGE}
var _last = {1: -1.0, 2: -1.0} # the distance of each fighter's latest hit
var _hits = {1: 0, 2: 0}
var windowed = false # lab A/B baseline: the pre-2026-11-14 reach (last 200 hits, second largest)
var _window = {1: [], 2: []}

func record_hit(fighter_id: int, distance: float):
	_hits[fighter_id] += 1
	if windowed:
		var s = _window[fighter_id]
		s.append(distance)
		if s.size() > 200:
			s.pop_front()
		var sorted = s.duplicate()
		sorted.sort()
		_range[fighter_id] = max(DEFAULT_RANGE, sorted[-2] if sorted.size() >= 5 else sorted[-1])
		return
	if distance == _last[fighter_id]:
		_range[fighter_id] = max(_range[fighter_id], distance)
	_last[fighter_id] = distance

func get_range(fighter_id: int) -> float:
	return _range[fighter_id]

func describe() -> String:
	return "reach P1 %.0f (%d hits seen), P2 %.0f (%d)" % [_range[1], _hits[1], _range[2], _hits[2]]
