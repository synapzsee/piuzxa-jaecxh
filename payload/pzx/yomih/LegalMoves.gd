# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Which actions a fighter may pick right now. Mirrors
# ActionButtons.update_buttons() (ui/ActionSelector/ActionButtons.gd) without touching
# the UI, so it also works inside ghost games. "Continue" (hold) is always legal.
#
# force_grounded / force_aerial come from the character's PlayerExtra
# ("input_grounded" / "input_aerial"); most characters never set them.

const CONTINUE = "Continue"

static func get_legal_actions(fighter, force_grounded = false, force_aerial = false) -> Array:
	var state = fighter.state_machine.state
	var menu_names = _menu_state_names(fighter)
	var legal = [CONTINUE]

	if fighter.extremely_turbo_mode and not fighter.busy_interrupt:
		return legal + menu_names

	var cancel_into = _cancel_categories(fighter, state)
	for i in range(cancel_into.size()):
		if force_grounded:
			cancel_into[i] = cancel_into[i].replace("Aerial", "Grounded")
		if force_aerial:
			cancel_into[i] = cancel_into[i].replace("Grounded", "Aerial")

	for category in cancel_into:
		if not fighter.action_cancels.has(category):
			continue
		for cancel_state in fighter.action_cancels[category]:
			var name = cancel_state.state_name
			if not name in menu_names or name in legal:
				continue
			if _can_cancel_into(fighter, state, cancel_state, force_grounded, force_aerial):
				legal.append(name)
	return legal

# States that get a button in the action menu (the only ones a player can pick).
static func _menu_state_names(fighter) -> Array:
	var names = []
	for category in fighter.action_cancels:
		for state in fighter.action_cancels[category]:
			if state.show_in_menu and not state.name in names:
				names.append(state.name)
	return names

static func _cancel_categories(fighter, state) -> Array:
	var cancel_into
	if fighter.busy_interrupt:
		return state.busy_interrupt_into.duplicate(true)
	cancel_into = (state.interrupt_into if not fighter.state_hit_cancellable else state.hit_cancel_into).duplicate(true)
	var opponent_state = fighter.opponent.current_state()
	if fighter.turbo_mode and opponent_state.state_name != "Grabbed":
		cancel_into.append("Grounded" if fighter.is_grounded() else "Aerial")
	if fighter.feinting and fighter.should_free_cancel_allow_grounded_and_aerial_states() \
			and opponent_state.busy_interrupt_type != CharacterState.BusyInterrupt.Hurt:
		cancel_into.append("Grounded")
		cancel_into.append("Aerial")
	return cancel_into

# Whether the game accepts `state` once it's picked. BaseChar.on_action_selected first
# queues the move and clears state_interruptable / state_hit_cancellable, then asks
# is_usable(), and turns a move that says no into a Forfeit. Some Workshop moves answer
# differently by then: Hope (SSJ Goku)'s No Escape killed the AI (and the players who
# picked it) on the spot, while our sims, where nothing forfeits, rated it highly.
static func usable_when_picked(fighter, state, data = null, extra = null) -> bool:
	var saved = [fighter.queued_action, fighter.queued_data, fighter.queued_extra,
			fighter.state_interruptable, fighter.state_hit_cancellable]
	fighter.queued_action = state.state_name
	fighter.queued_data = data
	fighter.queued_extra = extra
	fighter.state_interruptable = false
	fighter.state_hit_cancellable = false
	var ok = state.is_usable()
	fighter.queued_action = saved[0]
	fighter.queued_data = saved[1]
	fighter.queued_extra = saved[2]
	fighter.state_interruptable = saved[3]
	fighter.state_hit_cancellable = saved[4]
	return ok

static func _can_cancel_into(fighter, state, cancel_state, force_grounded, force_aerial) -> bool:
	if not (cancel_state.is_usable_with_grounded_check(force_aerial, force_grounded) and cancel_state.allowed_in_stance()):
		return false
	if not usable_when_picked(fighter, cancel_state):
		return false
	var turbo = fighter.turbo_mode
	if cancel_state.state_name == state.state_name:
		if fighter.state_hit_cancellable and not state.self_hit_cancellable and not turbo:
			return false
		elif not fighter.state_hit_cancellable and not state.self_interruptable and not turbo:
			return false
	if fighter.state_hit_cancellable and cancel_state.state_name in state.hit_cancel_exceptions:
		return false
	elif fighter.state_interruptable and cancel_state.state_name in state.interrupt_exceptions:
		return false
	if fighter.state_hit_cancellable:
		for c in state.hit_cancel_exceptions:
			if c in cancel_state.interrupt_from:
				return false
	if fighter.state_interruptable:
		for c in state.interrupt_exceptions:
			if c in cancel_state.interrupt_from:
				return false
	return true
