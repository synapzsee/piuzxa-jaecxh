# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Lab-only data for calibrating the evaluator's combo term (Evaluator._combo_value).
# At every AI turn where someone is mid-combo, it records the combo's state and what
# the evaluator thinks the rest of the combo is worth; when the combo ends it adds
# what actually happened (the victim's further HP loss, and the attacker's, e.g. from
# a burst punish). One JSON object per line in user://yomih_ai/combo_samples.jsonl,
# appended across lab runs; analysed offline (scripts/combo_fit.py).

const Evaluator = preload("res://pzx/yomih/Evaluator.gd")
const Log = preload("res://pzx/yomih/Log.gd")
const PATH = "user://yomih_ai/combo_samples.jsonl"

var evaluator = Evaluator.new()
var matchup = ""
var _open = []        # samples waiting for their combo to end

func start_match(p1_name, p2_name):
	matchup = "%s vs %s" % [p1_name, p2_name]
	_open = []

# At the start of an AI turn (live game).
func on_turn(game):
	for attacker in [game.p1, game.p2]:
		var victim = attacker.opponent
		if attacker.combo_count <= 0 or not victim.is_in_hurt_state():
			continue
		var dist = evaluator._distance(attacker, victim)
		var prox = evaluator._proximity(dist)
		var count = attacker.combo_count + (attacker.combo_proration if attacker.combo_count > 1 else 0) - 1
		_open.append({
			"matchup": matchup,
			"tick": game.current_tick,
			"attacker": attacker.id,
			"combo_count": attacker.combo_count,
			"visible_count": attacker.visible_combo_count,
			"proration": attacker.combo_proration,
			"combo_damage": attacker.combo_damage,
			"stale": float(victim.get_combo_stale(max(count, 0))),
			"di_scaling": float(victim.get_di_scaling(false)),
			"victim_burst": victim.bursts_available,
			"victim_hp": victim.hp,
			"attacker_hp": attacker.hp,
			"attacker_bars": attacker.supers_available,
			"attacker_meter": attacker.super_meter,
			"attacker_feints": attacker.feints,
			"dist": dist,
			"prox": prox,
			"victim_cornered": evaluator._cornered(game, victim, attacker),
			"victim_grounded": victim.is_grounded(),
			"victim_state": victim.current_state().state_name,
			"model": evaluator._combo_value(attacker, victim, prox),
		})

# After every live tick: close samples whose combo has ended.
func on_tick(game):
	if _open.empty():
		return
	var still_open = []
	for s in _open:
		var attacker = game.get_player(s.attacker)
		if attacker.combo_count > 0 and attacker.combo_count >= s.combo_count:
			still_open.append(s)
			continue
		_close(s, game, "ended")
	_open = still_open

func on_match_end(game):
	for s in _open:
		_close(s, game, "match_end")
	_open = []

func _close(s, game, how):
	var attacker = game.get_player(s.attacker)
	s["realized"] = s.victim_hp - attacker.opponent.hp
	s["attacker_lost"] = s.attacker_hp - attacker.hp
	s["ticks_left"] = game.current_tick - s.tick
	s["end"] = how
	var file = File.new()
	var path = Log.tagged(PATH)
	var mode = File.READ_WRITE if file.file_exists(path) else File.WRITE
	if file.open(path, mode) != OK:
		return
	file.seek_end()
	file.store_line(JSON.print(s))
	file.close()
