# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Mixed-strategy solver for two-player zero-sum matrix games (simultaneous moves).
#
# M is a flat PoolRealArray, row-major, m rows (my options) x n columns (the
# opponent's), holding MY payoff; the opponent's payoff is -M. Regret matching+ with
# linear averaging converges to a Nash equilibrium: neither side can do better by
# deviating, so the AI's mix can't be exploited by a fixed counter-strategy. Cost is
# O(iterations * m * n); for 8x8 and 400 iterations that's ~25k multiply-adds.
#
# Alternating updates (the CFR+ convention): the opponent's regrets are updated against
# our already-updated mix. scripts/solver_check.py: the mix loses ~0 HP to a perfect
# counter, vs a median ~2 HP with simultaneous updates (alternating = false, the
# pre-2026-09-30 solver, kept for the lab baseline "matrix_pre1").
#
# Returns {x: my mix (PoolRealArray, sums to 1), y: opponent mix, value: expected payoff}.

#
# tolerance > 0 stops early: every CHECK_EVERY iterations, once neither side's average
# mix can be beaten by more than `tolerance` in total (the duality gap), it is done.
# Game-like matrices need a median of 70-80 iterations for 1 HP instead of the full 400
# (docs/AUDIT-2026-11-14.md O1).
const CHECK_EVERY = 10

static func solve(M: PoolRealArray, m: int, n: int, iterations = 400, alternating = true, tolerance = 0.0) -> Dictionary:
	if m == 0 or n == 0:
		return {"x": PoolRealArray(), "y": PoolRealArray(), "value": 0.0}
	var reg_x = _zeros(m)
	var reg_y = _zeros(n)
	var sum_x = _zeros(m)
	var sum_y = _zeros(n)
	var x = _uniform(m)
	var y = _uniform(n)
	var row_val = _zeros(m)
	var col_val = _zeros(n)
	for t in range(1, iterations + 1):
		x = _from_regrets(reg_x, m)
		y = _from_regrets(reg_y, n)
		# Payoff of each pure row against y.
		var value = 0.0
		for i in range(m):
			var base = i * n
			var r = 0.0
			for j in range(n):
				r += M[base + j] * y[j]
			row_val[i] = r
			value += x[i] * r
		# RM+: regrets never go below zero.
		for i in range(m):
			reg_x[i] = max(reg_x[i] + row_val[i] - value, 0.0)
		if alternating:
			x = _from_regrets(reg_x, m)
		# Payoff of each pure column against x (our updated mix when alternating).
		value = 0.0
		for j in range(n):
			var c = 0.0
			for i in range(m):
				c += M[i * n + j] * x[i]
			col_val[j] = -c # the opponent's payoff
			value += c * y[j]
		for j in range(n):
			reg_y[j] = max(reg_y[j] + col_val[j] + value, 0.0)
		# Linear averaging: later (better) iterates count more.
		for i in range(m):
			sum_x[i] += t * x[i]
		for j in range(n):
			sum_y[j] += t * y[j]
		if tolerance > 0.0 and t % CHECK_EVERY == 0 and _gap(M, m, n, sum_x, sum_y) <= tolerance:
			break
	var avg_x = _normalized(sum_x, m)
	var avg_y = _normalized(sum_y, n)
	var v = 0.0
	for i in range(m):
		for j in range(n):
			v += avg_x[i] * avg_y[j] * M[i * n + j]
	return {"x": avg_x, "y": avg_y, "value": v}

# Duality gap of the average mixes (unnormalised sums): the best pure row against the
# opponent's average minus the best pure column against ours. 0 at an equilibrium.
static func _gap(M: PoolRealArray, m: int, n: int, sum_x: PoolRealArray, sum_y: PoolRealArray) -> float:
	var total_x = 0.0
	var total_y = 0.0
	for i in range(m):
		total_x += sum_x[i]
	for j in range(n):
		total_y += sum_y[j]
	if total_x <= 0.0 or total_y <= 0.0:
		return INF
	var best_row = -INF
	for i in range(m):
		var r = 0.0
		for j in range(n):
			r += M[i * n + j] * sum_y[j]
		best_row = max(best_row, r)
	var best_col = INF
	for j in range(n):
		var c = 0.0
		for i in range(m):
			c += M[i * n + j] * sum_x[i]
		best_col = min(best_col, c)
	return best_row / total_y - best_col / total_x

# Expected payoff of pure row i against the mix y.
static func row_value(M: PoolRealArray, n: int, i: int, y: PoolRealArray) -> float:
	var r = 0.0
	for j in range(n):
		r += M[i * n + j] * y[j]
	return r

# Fills unknown cells (known[k] == 0) with an additive estimate from the known ones:
# row effect + column effect - overall mean (a standard two-way model). Rows or columns
# with nothing known fall back to `prior_row` / `prior_col` (e.g. screening values).
#
# Known values count at most +-FILL_CAP in those means. A KO scores ~1,000,000
# (Evaluator.WIN), so without the cap one simulated KO in a row made every unsimulated
# cell of that row a near-certain KO too: in a playtest the AI went all in on a
# "92% kill" super that only killed against the DI directions it had simulated. A KO
# now counts only where it was simulated; elsewhere a row can look very good (the cap
# is about a full health bar) but not like a guaranteed win.
const FILL_CAP = 1500.0

static func fill_missing(M: PoolRealArray, known: PoolByteArray, m: int, n: int, prior_row: PoolRealArray, prior_col: PoolRealArray) -> PoolRealArray:
	var out = PoolRealArray(M)
	var total = 0.0
	var count = 0
	var row_sum = _zeros(m)
	var row_n = _zeros(m)
	var col_sum = _zeros(n)
	var col_n = _zeros(n)
	for i in range(m):
		for j in range(n):
			var k = i * n + j
			if known[k]:
				var v = clamp(M[k], -FILL_CAP, FILL_CAP)
				total += v
				count += 1
				row_sum[i] += v
				row_n[i] += 1
				col_sum[j] += v
				col_n[j] += 1
	var mean = total / count if count > 0 else 0.0
	for i in range(m):
		for j in range(n):
			var k = i * n + j
			if known[k]:
				continue
			var r = row_sum[i] / row_n[i] if row_n[i] > 0 else clamp(prior_row[i], -FILL_CAP, FILL_CAP)
			var c = col_sum[j] / col_n[j] if col_n[j] > 0 else clamp(prior_col[j], -FILL_CAP, FILL_CAP)
			out[k] = r + c - mean if count > 0 else (r + c) * 0.5
	return out

static func _from_regrets(reg: PoolRealArray, k: int) -> PoolRealArray:
	var total = 0.0
	for i in range(k):
		total += reg[i]
	if total <= 0.0:
		return _uniform(k)
	var out = PoolRealArray()
	out.resize(k)
	for i in range(k):
		out[i] = reg[i] / total
	return out

static func _normalized(v: PoolRealArray, k: int) -> PoolRealArray:
	var total = 0.0
	for i in range(k):
		total += v[i]
	var out = PoolRealArray()
	out.resize(k)
	for i in range(k):
		out[i] = v[i] / total if total > 0.0 else 1.0 / k
	return out

static func _zeros(k: int) -> PoolRealArray:
	var out = PoolRealArray()
	out.resize(k)
	for i in range(k):
		out[i] = 0.0
	return out

static func _uniform(k: int) -> PoolRealArray:
	var out = PoolRealArray()
	out.resize(k)
	for i in range(k):
		out[i] = 1.0 / k
	return out
