class_name MatchSampler
extends RefCounted

const CORRECTION_TIME := 0.05

class Motion:
	var pos: Vector2
	var velocity: Vector2
	var generation: int
	var offset := Vector2.ZERO
	var corrected_at := 0.0

	func _init(at: Vector2, speed := Vector2.INF, version := 0) -> void:
		pos = at
		velocity = speed
		generation = version

	func residual(now: float) -> Vector2:
		return offset * clampf(1.0 - (now - corrected_at) / CORRECTION_TIME, 0.0, 1.0)

var _size: Vector2
var _groups := {}
var _tick := -1
var _shown := false
var _ahead := 0.0
var _now := 0.0

func _init(size: Vector2) -> void:
	_size = size

## 同一 tick 是对原轨迹的修订。缺少正向速度的运动用相邻模拟步的实际位移外推。
func accept(tick: int, groups: Dictionary) -> void:
	var steps := tick - _tick
	for kind: String in groups:
		var previous: Dictionary = _groups.get(kind, {})
		for id: int in groups[kind]:
			var next: Motion = groups[kind][id]
			var old: Motion = previous.get(id)
			if old == null or old.generation != next.generation:
				if next.velocity == Vector2.INF: next.velocity = Vector2.ZERO
				continue
			var travel := ToroidalGrid.toroidal_delta_px(old.pos, next.pos, _size)
			if next.velocity == Vector2.INF:
				next.velocity = Vector2.ZERO
				if steps == 1: next.velocity = travel / ActorStep.DT
				elif steps == 0 and travel.is_zero_approx(): next.velocity = old.velocity
			next.offset = old.offset
			next.corrected_at = old.corrected_at
			if not _shown: continue
			var error := _error(old, next, travel, steps)
			if not error.is_zero_approx():
				next.offset = old.residual(_now) + error
				next.corrected_at = _now
	_groups = groups
	if steps != 0:
		_shown = false
		_ahead = 0.0
	_tick = tick

func _error(old: Motion, next: Motion, travel: Vector2, steps: int) -> Vector2:
	var projected := old.velocity * _ahead
	if steps != 1:
		var phase := _ahead if steps == 0 else 0.0
		return ToroidalGrid.toroidal_delta_px(next.pos + next.velocity * phase, old.pos + projected, _size)
	# 连续步只补偿已经画过、实际一步还没走到的外推位移。
	return (projected - travel).clamp(projected.min(Vector2.ZERO), projected.max(Vector2.ZERO))

func sample(now: float, ahead: float) -> void:
	_now = now
	_ahead = clampf(ahead, 0.0, ActorStep.DT)
	_shown = true

func rebase(kind: String, id: int, shown: Vector2, generation: int) -> void:
	var motion: Motion = _groups[kind][id]
	motion.offset = ToroidalGrid.toroidal_delta_px(motion.pos + motion.velocity * _ahead, shown, _size) \
			if motion.generation == generation else Vector2.ZERO
	motion.corrected_at = _now

func position(kind: String, id: int) -> Vector2:
	var motion: Motion = _groups[kind][id]
	return ToroidalGrid.wrap_to_range(motion.pos + motion.velocity * _ahead + motion.residual(_now), _size)
