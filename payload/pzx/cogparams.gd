extends Reference
# Canonical cognitive parameters — the structural levers of the decision core.
#
# Styles (styles.gd) and personalities (personality.gd) are identity layers:
# they carry the flavor text and the legacy preference weights. This module
# derives a small set of *cognitive* parameters from them, and the agent's
# structural mechanisms (planning horizon, resource opportunity cost, spacing
# preference, mobility intent, learning plasticity, ...) read THOSE instead of
# re-interpreting legacy weights term by term. That is what makes two profiles
# play structurally differently instead of nudging the same handful of small
# score terms.
#
# Every parameter is on a 0..2 scale with 1.0 = neutral. The mapping is a pure
# deterministic function of (style profile, personality drives) — no randomness,
# no game-specific knowledge. Two seats running the same profile still diverge
# in a mirror through their own observation streams, per-seat learning and the
# initiative order; the parameters guarantee that DIFFERENT profiles behave
# differently, and that the new mechanisms are actually personality-driven.

const TAG := "PZX"

# Parameter names (ordered for stable dumps).
const PARAMS := [
	"risk",         # risk tolerance: how much counter-risk a commit may carry
	"horizon",      # planning weight: conversion/oki value vs pure immediate value
	"thrift",       # resource thriftiness: opportunity cost of scarce resources
	"initiative",   # initiative bias: taking space and the first move in neutral
	"spacing",      # spacing preference: 0 = in their face, 1 = mid, 2 = keep away
	"plasticity",   # learning rate: how fast in-match adaptation shifts decisions
	"defense_bias", # first-class defense weight
	"mobility",     # mobility intent: purposeful repositioning vs idle movement
	"combo",        # conversion appetite: follow-up/oki value weight
	"explore",      # exploration: trying untested answers and rare tools
	"patience",     # patience: waiting for the opening instead of forcing it
	"flash",        # style/drama preference (kept from the legacy layers)
]

# Derive the canonical parameter vector from a style profile dictionary (the
# merged/blend result of styles.gd) and a personality drive dictionary
# (personality.gd via goals.gd). Missing keys fall back to neutral.
func derive(style: Dictionary, drv: Dictionary) -> Dictionary:
	var s_aggr := float(style.get("aggr", 1.0))
	var s_def := float(style.get("def", 1.0))
	var s_risk := float(style.get("risk", 1.0))
	var s_combo := float(style.get("combo", 0.5))
	var s_flash := float(style.get("flashy", 0.0))
	var s_explore := float(style.get("explore", 0.0))
	var s_press := float(style.get("press", 1.0))
	var s_reach := float(style.get("reach", 1.0))
	var s_proj := float(style.get("proj", 1.0))
	var s_ea := float(style.get("enemy_adapt", 1.0))
	var d_aggr := float(drv.get("aggr", 1.0))
	var d_def := float(drv.get("def", 1.0))
	var d_zone := float(drv.get("zone", 1.0))
	var d_risk := float(drv.get("risk", 1.0))
	var d_press := float(drv.get("press", 1.0))
	var d_combo := float(drv.get("combo", 1.0))
	var d_hitseek := float(drv.get("hitseek", 1.0))
	var d_adapt := float(drv.get("adapt", 1.0))
	var d_patience := float(drv.get("patience", 1.0))
	# Effective (style x personality) quantities.
	var aggr_eff := s_aggr * d_aggr
	var def_eff := s_def * d_def
	var risk_eff := max(s_risk * d_risk, 0.2)
	var press_eff := s_press * d_press
	# Risk tolerance: the combined stance toward committing.
	var risk := clamp(risk_eff, 0.25, 2.0)
	# Planning horizon: combo appetite and patience pull toward valuing what a
	# move SETS UP; pure aggression pulls toward the immediate hit.
	var horizon := clamp(0.55 + 0.45 * s_combo * d_combo + 0.25 * (d_patience - 1.0)
			- 0.20 * (aggr_eff - 1.0), 0.3, 1.6)
	# Resource thriftiness: risk-averse, patient, defensive profiles hold scarce
	# resources; bold ones spend. Bounded so it modulates, never vetoes.
	var thrift := clamp(0.7 + 0.55 * (1.0 - risk) + 0.35 * (d_patience - 1.0)
			+ 0.25 * (def_eff - 1.0) - 0.20 * (aggr_eff - 1.0), 0.3, 2.0)
	# Initiative bias: who pushes neutral. Aggression/pressure forward; zoning
	# and patience hold ground.
	var initiative := clamp(0.6 * aggr_eff + 0.4 * press_eff - 0.3 * (d_zone - 1.0)
			- 0.25 * (d_patience - 1.0), 0.3, 2.0)
	# Spacing preference: 0 = close, 1 = mid, 2 = far. Zoning/reach/styles that
	# prize distance push it out; pressure pushes it in.
	var spacing := clamp(1.0 + 0.45 * (d_zone - 1.0) + 0.30 * (s_reach - 1.0)
			+ 0.20 * (s_proj - 1.0) - 0.45 * (aggr_eff - 1.0) - 0.25 * (press_eff - 1.0),
			0.35, 1.9)
	# Plasticity: how hard learned signals move this seat's decisions. The
	# adaptation-focused profiles (and the per-enemy model weight) drive it.
	var plasticity := clamp(0.55 * s_ea * d_adapt + 0.45 * d_adapt, 0.3, 2.2)
	# Defense bias: first-class weight on blocking/evasion/counter-play.
	var defense_bias := clamp(def_eff, 0.3, 2.0)
	# Mobility intent: purposeful movement. Pressure and zoning both move;
	# turtling less so.
	var mobility := clamp(0.5 * press_eff + 0.3 * (1.0 + 0.4 * (d_zone - 1.0))
			+ 0.2 * initiative - 0.25 * (def_eff - 1.0), 0.3, 2.0)
	# Conversion appetite: follow-up and oki value.
	var combo_app := clamp(s_combo * d_combo, 0.2, 2.4)
	# Exploration: the lab/scientist flavor plus adaptive drives.
	var explore := clamp(s_explore * (0.5 + 0.5 * d_adapt) + 0.15 * max(d_adapt - 1.0, 0.0),
			0.0, 1.2)
	# Patience passthrough (bounded).
	var patience := clamp(d_patience, 0.3, 2.0)
	# Flash passthrough.
	var flash := clamp(s_flash, 0.0, 2.5)
	return {
		"risk": risk, "horizon": horizon, "thrift": thrift, "initiative": initiative,
		"spacing": spacing, "plasticity": plasticity, "defense_bias": defense_bias,
		"mobility": mobility, "combo": combo_app, "explore": explore,
		"patience": patience, "flash": flash,
	}

# The preferred spacing band in pixels for a parameter vector. Derived from the
# spacing preference alone (no game constants beyond the band edges the agent
# already uses for its close/mid/far buckets): close <= 110, mid <= 280.
func preferred_dist(cog: Dictionary, dist: int) -> int:
	var sp := float(cog.get("spacing", 1.0))
	if sp <= 0.7:
		return 80   # wants to be in face
	if sp <= 1.3:
		return 190  # mid range
	return 330      # wants them far

# Score alignment of a resulting distance with the preferred band, in about
# [-1, 1]: 1.0 exactly on target, fading out over 220px.
func spacing_alignment(cog: Dictionary, new_dist: int) -> float:
	var target := preferred_dist(cog, new_dist)
	var d := abs(float(new_dist) - float(target))
	return clamp(1.0 - d / 220.0, -1.0, 1.0)