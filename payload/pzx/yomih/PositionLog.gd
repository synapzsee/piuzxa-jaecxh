# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Lab-only data for fitting the evaluator's weights (scripts/eval_fit.py). At every turn
# of a lab match it records the evaluator's terms for the live position (P1's view) and
# both fighters' HP; at the match end each sample gets what happened next: the change in
# P1's HP lead over the following turns, and the final lead. One JSON object per line in
# user://yomih_ai/position_samples.jsonl, appended across lab runs.

const Evaluator = preload("res://pzx/yomih/Evaluator.gd")
const Log = preload("res://pzx/yomih/Log.gd")
const Simulator = preload("res://pzx/yomih/Simulator.gd")
const PATH = "user://yomih_ai/position_samples.jsonl"
const HORIZONS = [1, 2, 4, 8] # turns ahead

var evaluator = Evaluator.new()
var matchup = ""
var _samples = []
var _last_tick = -1

func start_match(p1_name, p2_name, range_model, punish_model = null):
	matchup = "%s vs %s" % [p1_name, p2_name]
	_samples = []
	_last_tick = -1
	evaluator.range_model = range_model
	evaluator.punish_model = punish_model

func on_turn(game):
	if game.current_tick == _last_tick:
		return
	_last_tick = game.current_tick
	# A fighter still in its move recovers when that move ends, as the evaluator reads the
	# end of a simulated turn, so frame advantage and the free-turn term get fitted too.
	# Player data (docs/REVIEW-2026-11-20-v0.3.0.md, lead 9): with the opponent stuck the AI
	# expects about 3x the HP it gets. Hurt fighters count as ready (combo terms price that).
	var ready = []
	for f in [game.p1, game.p2]:
		ready.append(Simulator._frames_left(f) if f.busy_interrupt else 0) # busy: has a turn, can only Continue
	var terms = evaluator.terms(game, 1, {"ready": ready}, 60)
	terms.erase("hp")
	_samples.append({"matchup": matchup, "tick": game.current_tick, "hp": [game.p1.hp, game.p2.hp], "terms": terms})

func on_match_end(game):
	var final_lead = game.p1.hp - game.p2.hp
	var file = File.new()
	var path = Log.tagged(PATH)
	var mode = File.READ_WRITE if file.file_exists(path) else File.WRITE
	if file.open(path, mode) != OK:
		return
	file.seek_end()
	for i in range(_samples.size()):
		var s = _samples[i]
		var lead = s.hp[0] - s.hp[1]
		var ahead = {}
		for h in HORIZONS:
			var j = i + h
			var later = _samples[j].hp[0] - _samples[j].hp[1] if j < _samples.size() else final_lead
			ahead[str(h)] = later - lead
		s["ahead"] = ahead
		s["final"] = final_lead - lead
		s["ko"] = game.p1.hp <= 0 or game.p2.hp <= 0
		file.store_line(JSON.print(s))
	file.close()
	_samples = []
