# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends "res://GameHooks.gd"

# Extends the game's official hook object (a "Hooks" node inside every Game,
# including ghost/preview games). Each override must call the parent so other mods
# that extend GameHooks keep working, and must return fast in ghost games because
# the AI will simulate thousands of them.

const YLog = preload("res://pzx/yomih/Log.gd")
const YSettings = preload("res://pzx/yomih/Settings.gd")
const YController = preload("res://pzx/yomih/Controller.gd")
const YMatchLog = preload("res://pzx/yomih/MatchLog.gd")
const YRecorder = preload("res://pzx/yomih/Recorder.gd")
const YSimulator = preload("res://pzx/yomih/Simulator.gd")

var controller = null
var recorder = null # every live match's review file, with or without the AI

func game_started(match_data):
	.game_started(match_data)
	for id in [1, 2]:
		_add_jh_fields(game.get_player(id))
	if not _is_live_game():
		return
	var matchup = "P1=%s P2=%s" % [_char_name(match_data, 1), _char_name(match_data, 2)]
	if game.spectating or SteamLobby.SPECTATING:
		YLog.debug("Spectating: " + matchup)
		return
	recorder = YRecorder.new()
	game.add_child(recorder)
	if not _ai_allowed() or YSettings.get_int("ai_player") == 0:
		_record_humans(match_data, matchup)
		return
	# "P2 Dummy" ticked: the game plays that fighter (ContinueAuto every turn). 151 v0.3.0
	# reports were such matches, logged and sent as AI losses (docs/REVIEW-2026-11-20-v0.3.0.md).
	if not _controls_a_fighter():
		YLog.debug("AI's fighter is a training dummy: " + matchup)
		_record_humans(match_data, matchup)
		return
	# Undo and post-match replays also start a game (in playback); the controller
	# waits out playback, so an undo hands control straight back to the AI.
	if ReplayManager.playback:
		YLog.debug("Game started in playback (replay or undo): " + matchup)
	else:
		YLog.info("Match started: " + matchup)
		YLog.info("Settings: " + YSettings.summary())
	controller = YController.new()
	controller.recorder = recorder
	game.add_child(controller)
	controller.setup(game, match_data)

# Human against human (local or online): only the review file, no AI. Not against the
# training dummy (the game plays it).
func _record_humans(match_data, matchup):
	if game.p1.dummy or game.p2.dummy:
		recorder.queue_free()
		recorder = null
		return
	var online = Network.multiplayer_active or not game.singleplayer
	if ReplayManager.playback:
		YLog.debug("Game started in playback (replay or undo), no AI: " + matchup)
	else:
		YLog.info("Match started (%s, no AI): %s" % ["online" if online else "local", matchup]) # log-worker times matches from this line
	var start = {"mode": "online" if online else "local", "ai": {}}
	if online:
		start["local_id"] = Network.player_id
	recorder.open(game, match_data, start)

func undo():
	.undo()
	if _is_live_game() and is_instance_valid(controller):
		controller.on_undo()
	if _is_live_game() and is_instance_valid(recorder):
		recorder.on_undo()

# post_tick and player_acted also run in every ghost tick the AI simulates, so the
# ghost check comes first and costs one comparison.
func post_tick():
	.post_tick()
	if game.is_ghost:
		return
	if controller != null:
		controller.on_live_post_tick()
	if recorder != null:
		recorder.on_live_post_tick()

# Objects and effects spawned inside the AI's ghost games (projectiles, hit sparks, ...).
# Ghost objects don't need per-frame processing (it's debug text and visuals), and it
# would put them in Godot's processing list, where freeing them later is unsafe. Particle
# effects are purely visual, so they're dropped from ghosts right away.
# Only the AI's ghosts: the player's move preview is a ghost game too, and stripping it
# made particles, hit sparks and projectiles vanish from predictions (Workshop reports).
func object_spawned(obj):
	.object_spawned(obj)
	if _is_ai_ghost():
		# Game.copy_to re-instances objects without copying is_ghost, so copied
		# projectiles believed they were live: they grabbed the LIVE camera's focus,
		# registered sounds globally, etc. We then delete them, leaving the camera (or
		# the sound registry) holding a dangling reference, which crashed the engine
		# (the recurring access violation; Cowboy spawns the most objects). The game's
		# own preview does the same fix (main.gd fix_ghost_objects), only deferred.
		# This hook runs inside on_object_spawned, before the copy starts.
		obj.is_ghost = true
		YSimulator.quiet_subtree(obj)

func particle_effect_spawned(fx):
	.particle_effect_spawned(fx)
	if _is_ai_ghost() and is_instance_valid(fx):
		game.effects.erase(fx)
		var parent = fx.get_parent()
		if parent:
			parent.remove_child(fx)
		fx.queue_free()

func player_acted(player, action, data, extra):
	.player_acted(player, action, data, extra)
	if game.is_ghost:
		return
	if controller != null:
		controller.on_player_acted(player, action)
	if recorder != null:
		recorder.on_player_acted(player, action)

func game_ended(winner):
	.game_ended(winner)
	if not _is_live_game() or ReplayManager.playback or (controller == null and recorder == null):
		return
	YLog.info("Match ended at tick %d, winner: %s" % [game.current_tick, ("P%d" % winner) if winner else "draw"])
	if recorder != null:
		recorder.on_game_ended(winner)
	if controller != null:
		controller.on_game_ended(winner)

# W Corp. Janitor (JH_Janitor) and the other JokingHydra "Limbus" characters read their
# own fields (jh_Smears, blocked, ...) from whatever move of theirs gets blocked. Base-game
# moves such as Burst don't have them, and this game build crashes outright (access
# violation) on reading a missing field. Our sims block Janitor's Burst thousands of
# times, so every Janitor match crashed (2026-11-15). Live play crashes the same way, only
# rarely. Moves without the fields get them with empty values, so Janitor skips its effects.
const JH_FIELDS = {"jh_Smears": "[]", "smear_particle_in_array": "false", "blocked": "false",
		"has_cosmetic_hitstun": "false", "cosmetic_hitstun": "0"}

static func _add_jh_fields(fighter):
	if fighter == null or fighter.get("uses_JH_Limbus_Status") == null:
		return
	if not Engine.has_meta("yomih_jh_scripts"):
		Engine.set_meta("yomih_jh_scripts", {}) # base script -> patched script (or null)
	var patched = Engine.get_meta("yomih_jh_scripts")
	for state in fighter.state_machine.states_map.values():
		var base = state.get_script()
		if base == null or state.get("jh_Smears") != null:
			continue
		var saved = {}
		for p in state.get_property_list():
			if p.usage & PROPERTY_USAGE_SCRIPT_VARIABLE:
				saved[p.name] = state.get(p.name)
		if not patched.has(base):
			patched[base] = null
			if not ("::" in base.resource_path): # a script built into a scene can't be extended by path
				var src = 'extends "%s"\n' % base.resource_path
				for field in JH_FIELDS:
					if not saved.has(field):
						src += "var %s = %s\n" % [field, JH_FIELDS[field]]
				var script = GDScript.new()
				script.source_code = src
				if script.reload() == OK:
					patched[base] = script
		if patched[base] == null:
			continue
		state.set_script(patched[base])
		for field in saved:
			state.set(field, saved[field])

func _is_live_game():
	return game != null and not game.is_ghost

func _is_ai_ghost():
	return game != null and game.has_meta(YSimulator.AI_GHOST_META)

func _ai_allowed():
	# PZX integration: online matches are valid targets when the PZX host opts in
	# (config "ai_mod_online" -> Engine meta "pzx_allow_online_ai"). The brain
	# simulates locally on ghost copies and submits through the panel's own
	# lock-in path, so there is no netcode impact; which seat is controlled is
	# gated by PZX (own seat only online). Spectating and region locks stay.
	if Engine.has_meta("pzx_allow_online_ai") and bool(Engine.get_meta("pzx_allow_online_ai")):
		if game == null or game.spectating or SteamLobby.SPECTATING:
			return false
		if SteamHustle.STARTED and Steam.getIPCountry() == "RU":
			YLog.info("AI disabled in this region")
			return false
		return true
	if not game.singleplayer or game.spectating:
		return false
	if Network.multiplayer_active or SteamLobby.SPECTATING:
		return false
	# No AI where Steam places the player's IP in Russia.
	# ponytail: IP-based, a VPN gets around it.
	if SteamHustle.STARTED and Steam.getIPCountry() == "RU":
		YLog.info("AI disabled in this region")
		return false
	return true

func _controls_a_fighter():
	for id in [1, 2]:
		if YSettings.controls_player(id) and not game.get_player(id).dummy:
			return true
	return false

func _char_name(match_data, id):
	return YMatchLog.char_name(match_data, id)
