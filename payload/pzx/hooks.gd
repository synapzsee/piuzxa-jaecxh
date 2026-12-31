extends "res://GameHooks.gd"
# PZX hook extension for the Game node.
#
# Installed by the engine via ModLoader.installScriptExtension (or a direct
# take_over_path), so every Game instance — including ghost/prediction copies —
# runs this script. `game` is set by game.gd before any hook fires.
#
# Every route is null-guarded; prediction/ghost games are filtered out here so
# the agent only ever sees the real match.

var _engine = null

func _pzx_engine():
	if _engine == null and Engine.has_meta("pzx_engine"):
		_engine = Engine.get_meta("pzx_engine")
	return _engine

func _real() -> bool:
	return game != null and not game.is_ghost

func ready():
	if game == null:
		return
	if _real():
		print("PZX: hooks ready game=", game)
	var e = _pzx_engine()
	if e != null:
		e.on_hooks_ready(self)

func game_started(match_data):
	if _real():
		print("PZX: hooks game_started real=True")
	if _real():
		var e = _pzx_engine()
		if e != null:
			e.on_game_started(game, match_data)

func game_ended(winner):
	if _real():
		var e = _pzx_engine()
		if e != null:
			e.on_game_ended(game, winner)

func post_tick():
	if not _real():
		return
	var e = _pzx_engine()
	if e != null:
		e.on_post_tick(game)

func player_actionable(player):
	if not _real():
		return
	var e = _pzx_engine()
	if e != null:
		e.on_player_actionable(player)

func player_acted(player, action, data, extra):
	if not _real():
		return
	var e = _pzx_engine()
	if e != null:
		e.on_player_acted(player, action, data, extra)

func blocked(blocker, attacker):
	_pzx_combat("blocked", blocker, attacker)

func parried(parrier, attacker):
	_pzx_combat("parried", parrier, attacker)

func clashed(a, b):
	_pzx_combat("clashed", a, b)

func super_started(ticks, player):
	_pzx_combat("super", player, ticks)

func object_spawned(obj):
	if _real():
		var e = _pzx_engine()
		if e != null:
			e.on_object_spawned(game, obj)

func _pzx_combat(kind: String, a, b):
	if not _real():
		return
	var e = _pzx_engine()
	if e != null:
		e.on_combat_event(kind, a, b)
