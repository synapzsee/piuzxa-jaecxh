extends Reference
# Trajectory prediction, aim validation and frame-race estimation (v0.7.1).
#
# Pure functions over plain dictionaries/numbers — no game objects, no move
# names, no character knowledge. The agent feeds these its observed state
# (positions, velocities, recorded move properties) and gets back the spatial
# and temporal answers that stop it from deciding against a frozen frame:
#
#   project()        where a point will be t ticks from now (velocity + gravity)
#   velocities()     velocity estimates from position history samples
#   gravity_from()   gravity estimate from observed airborne falls
#   aim_check()      is the chosen direction aimed at the PREDICTED target,
#                    and is the elevation aligned (no shots under floaters,
#                    no firing backwards into walls)
#   frame_race()     on overlapping trajectories, who connects FIRST —
#                    the simultaneous-turn counter-hit / late-arrival model
#   quantize8()      map a direction vector onto the 8-way grid mod data
#                    widgets accept (signs only; 0 = neutral)

const TAG := "PZX"

# Where a point ending up after `t` ticks, given velocity (px/tick) and an
# optional constant downward acceleration (px/tick^2).
static func project(pos_x, pos_y, vel_x, vel_y, gravity, t) -> Dictionary:
	var tt := float(t)
	return {
		"x": float(pos_x) + float(vel_x) * tt,
		"y": float(pos_y) + float(vel_y) * tt + 0.5 * float(gravity) * tt * tt,
	}

# Velocity estimates (px/tick) from a history of samples taken one tick apart.
# Uses up to `k` recent samples; returns {vx, vy}.
static func velocities(hist_x, hist_y, k: int) -> Dictionary:
	var out := {"vx": 0.0, "vy": 0.0}
	if typeof(hist_x) != TYPE_ARRAY or typeof(hist_y) != TYPE_ARRAY:
		return out
	var n = hist_x.size()
	if n < 2 or hist_y.size() != n:
		return out
	var back = min(k, int(n) - 1)
	if back < 1:
		return out
	out.vx = (float(hist_x[n - 1]) - float(hist_x[n - 1 - back])) / float(back)
	out.vy = (float(hist_y[n - 1]) - float(hist_y[n - 1 - back])) / float(back)
	return out

# Gravity estimate from observed vertical-velocity changes while airborne:
# each sample pair (vy_before, vy_after) one tick apart contributes the delta.
# Returns a clamped positive constant (px/tick^2); 0 when there is no data.
static func gravity_from(deltas) -> float:
	if typeof(deltas) != TYPE_ARRAY or deltas.empty():
		return 0.0
	var sum := 0.0
	var n := 0
	for d in deltas:
		var v := float(d)
		# Ignore absurd single-sample jumps (teleports, state changes).
		if abs(v) > 60.0:
			continue
		sum += v
		n += 1
	if n == 0:
		return 0.0
	return clamp(sum / float(n), 0.0, 40.0)

# Map a direction vector onto the 8-way grid used by the game's direction
# widgets: signs only, (0,0) = neutral.
static func quantize8(vx, vy) -> Dictionary:
	var qx := 0
	var qy := 0
	if float(vx) > 0.15:
		qx = 1
	elif float(vx) < -0.15:
		qx = -1
	if float(vy) > 0.15:
		qy = 1
	elif float(vy) < -0.15:
		qy = -1
	return {"x": qx, "y": qy}

# Aim + elevation validation for a committed action.
#   my_x/my_y          our position at commit
#   opp_x/opp_y        opponent position now
#   opp_vx/opp_vx      opponent velocity (px/tick)
#   gravity            px/tick^2
#   move_props         the move's recorded properties (startup/active/
#                      reach/coverage_*/projectile/is_grab/hit_height)
#   aim                the direction vector the agent intends to send
#                      {x, y} (signs); empty = "whatever the UI defaults to"
#   opp_airborne       confirmed airborne opponent
# Returns:
#   pred_x/pred_y      predicted opponent position at mid-active
#   dot                cosine between intended aim and target direction
#                      (1.0 when no explicit aim was given)
#   wrong_dir          aimed clearly away from the predicted target
#   elev_gap           pixels of elevation mismatch beyond the allowed band
#                      (<= 0 = aligned)
#   travel_ticks       ticks until the attack window opens (for races)
static func aim_check(my_x, my_y, opp_x, opp_y, opp_vx, opp_vy, gravity,
		move_props, aim, opp_airborne: bool) -> Dictionary:
	var out := {
		"pred_x": float(opp_x), "pred_y": float(opp_y),
		"dot": 1.0, "wrong_dir": false, "elev_gap": -999.0,
		"travel_ticks": 0,
	}
	var props: Dictionary = move_props if typeof(move_props) == TYPE_DICTIONARY else {}
	var startup := int(props.get("startup", 0))
	if startup < 0:
		startup = 0
	var active := int(props.get("active", 0))
	if active < 0:
		active = 0
	var t := float(startup + active / 2)
	out.travel_ticks = int(t)
	var pred = project(opp_x, opp_y, opp_vx, opp_vy, gravity, t)
	out.pred_x = float(pred.x)
	out.pred_y = float(pred.y)
	# Direction check: only meaningful when an explicit aim was supplied and
	# the move actually travels/aims (projectiles, directional commits).
	var aim_d: Dictionary = aim if typeof(aim) == TYPE_DICTIONARY else {}
	if not aim_d.empty():
		var ax := float(aim_d.get("x", 0))
		var ay := float(aim_d.get("y", 0))
		var tx := float(pred.x) - float(my_x)
		var ty := float(pred.y) - float(my_y)
		var al := sqrt(ax * ax + ay * ay)
		var tl := sqrt(tx * tx + ty * ty)
		if al > 0.01 and tl > 1.0:
			out.dot = (ax * tx + ay * ty) / (al * tl)
			out.wrong_dir = out.dot < -0.2
	# Elevation check: a flat, ground-typed threat cannot hit a confirmed
	# airborne target unless its recorded coverage says otherwise (or it is a
	# grab, which ignores elevation at close range). Grabs and moves with air
	# coverage are exempt.
	var is_grab := bool(props.get("is_grab", false))
	var has_air_cov := bool(props.get("coverage_air", false)) or bool(props.get("hits_otg", false))
	if opp_airborne and not is_grab and not has_air_cov:
		var dy := abs(float(pred.y) - float(my_y))
		# Allowed band scales with the move's own reach so long pokes and
		# short pokes are judged against their own geometry.
		var reach := float(props.get("reach", 0))
		var band := 60.0 + reach * 0.25
		out.elev_gap = dy - band
	return out

# Simultaneous-turn frame race: when both sides commit, who connects first?
#   my_startup/my_reach   our committed attack's first-damage tick and extent
#   opp_props              predicted opponent action's recorded properties
#   dist                   current spacing
# Returns:
#   opp_first       the opponent's action lands before ours
#   margin_ticks    how many ticks separate the two connections (ours - theirs)
#   counter_risk   0..1 likelihood our commitment is eaten first
#   reach_ok        their action can physically reach the current spacing
static func frame_race(my_startup, my_reach, opp_props, dist) -> Dictionary:
	var out := {"opp_first": false, "margin_ticks": 0, "counter_risk": 0.0, "reach_ok": false}
	var props: Dictionary = opp_props if typeof(opp_props) == TYPE_DICTIONARY else {}
	var opp_startup := int(props.get("startup", -1))
	if opp_startup < 0:
		return out
	var is_proj := bool(props.get("projectile", false))
	var opp_reach := int(props.get("reach", 0))
	var reach_ok := is_proj or (opp_reach <= 0) or (opp_reach >= int(dist) - 60)
	out.reach_ok = reach_ok
	var margin := int(my_startup) - opp_startup
	out.margin_ticks = margin
	out.opp_first = margin > 1 and reach_ok
	if out.opp_first:
		out.counter_risk = clamp(float(margin) / 12.0, 0.0, 1.0)
	return out