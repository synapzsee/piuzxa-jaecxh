# Vendored from YomihAI v0.4.3 by "Super Scary Skeleton" (Mod.io workshop mod,
# modio_6592815_yomihai-8jzc). Copied into PZX verbatim except res:// path rewrites
# (res://YomihAI/<sub>/ -> res://pzx/yomih/). All credit belongs to the original
# author. PZX hosts this brain (incl. Max mode) in every match type, online included,
# through PZX's own MP-safe submission path; PZX forces share_reports=false so no
# match data leaves the device.
extends Reference

# Binary min-heap: push/pop O(log n), peek O(1). Lower priority value comes out first;
# ties come out in insertion order (a sequence number breaks them), which keeps
# searches deterministic for a given seed.

var _prio = PoolRealArray()
var _seq = PoolIntArray()
var _items = []
var _next_seq = 0

func size() -> int:
	return _items.size()

func empty() -> bool:
	return _items.empty()

func clear():
	_prio = PoolRealArray()
	_seq = PoolIntArray()
	_items.clear()
	_next_seq = 0

func push(item, priority: float):
	_prio.append(priority)
	_seq.append(_next_seq)
	_next_seq += 1
	_items.append(item)
	_sift_up(_items.size() - 1)

func peek():
	return _items[0] if not _items.empty() else null

func pop():
	if _items.empty():
		return null
	var top = _items[0]
	var last = _items.size() - 1
	_swap(0, last)
	_prio.remove(last)
	_seq.remove(last)
	_items.remove(last)
	if not _items.empty():
		_sift_down(0)
	return top

func _less(a: int, b: int) -> bool:
	if _prio[a] != _prio[b]:
		return _prio[a] < _prio[b]
	return _seq[a] < _seq[b]

func _swap(a: int, b: int):
	var p = _prio[a]
	_prio[a] = _prio[b]
	_prio[b] = p
	var s = _seq[a]
	_seq[a] = _seq[b]
	_seq[b] = s
	var item = _items[a]
	_items[a] = _items[b]
	_items[b] = item

func _sift_up(i: int):
	while i > 0:
		var parent = (i - 1) >> 1
		if not _less(i, parent):
			return
		_swap(i, parent)
		i = parent

func _sift_down(i: int):
	var n = _items.size()
	while true:
		var left = 2 * i + 1
		if left >= n:
			return
		var smallest = left
		var right = left + 1
		if right < n and _less(right, left):
			smallest = right
		if not _less(smallest, i):
			return
		_swap(i, smallest)
		i = smallest
