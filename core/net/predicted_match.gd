class_name PredictedMatch
extends RefCounted

const KEEP := 64
const MAX_REPLAY := InputBuffer.FUTURE_TICKS
const REMOTE_MOVEMENT := ActorInput.BIT_UP | ActorInput.BIT_DOWN
const Actor := preload("res://core/sim/player_state_schema.gd")

signal sampled(state: Dictionary)

var world: MatchWorld
var role: int
var current: Dictionary
var latest_authority: Dictionary = {}
var last_input_target := 0
var replay_ticks := 0
var _pending: Dictionary[int, Dictionary] = {}
var _terrain_patches: Dictionary[int, Dictionary] = {}
var _confirmed_terrain := 0
var _prediction := InputBuffer.new()
var _predicted: Dictionary[int, Dictionary] = {}
var _clock := InputClock.new()
var _seq := 0
var _history: Array = []
var _actions: Array = []
var _discarded := 0

func _init(baseline: Dictionary, ping_ms: int) -> void:
	var config := WorldSpec.arena(baseline["map"], baseline["mode"], baseline["roles"],
			baseline["teams"], baseline["options"], baseline["seed"])
	world = MatchWorld.new(config)
	role = baseline["role"]
	install(baseline, ping_ms)

func install(baseline: Dictionary, ping_ms: int) -> void:
	var frame: Dictionary = baseline["frame"]
	_pending.clear()
	_terrain_patches.clear()
	var terrain := world.terrain
	terrain.reset()
	_confirmed_terrain = terrain.apply_at(terrain.version, baseline["sub_hp"])
	_adopt(frame, ping_ms, true)

func receive_state(frame: Dictionary) -> void:
	var state: Dictionary = frame["checkpoint"]
	var version: int = state["terrain"]
	var previous: Dictionary = _pending.get(version, latest_authority)
	if state["tick"] > previous["checkpoint"]["tick"]:
		_pending[version] = frame

func receive_terrain(patch: Dictionary) -> void:
	_terrain_patches[patch["version"]] = patch["cells"]

func predict(record: Array) -> Array:
	_record_input(record)
	var limit: int = latest_authority["checkpoint"]["tick"] + MAX_REPLAY
	_advance_prediction(_clock.advance(ActorStep.DT, world.tick, limit), true)
	return [_history.slice(-InputBuffer.REDUNDANCY), _actions]

## 用最新可用的权威快照校正预测。回滚后重放仍有效的未确认输入，复活时从新状态开始。
func reconcile(ping_ms: int) -> void:
	replay_ticks = 0
	var anchor := _take_anchor()
	if anchor.is_empty():
		return
	var started := PerformanceStats.begin()
	var old_end := world.tick
	var old_local: Array = current["players"][role]
	var auth: Array = anchor["checkpoint"]["players"][role]
	var life_changed: bool = auth[Actor.LIFE] != latest_authority["checkpoint"]["players"][role][Actor.LIFE]
	if _adopt(anchor, ping_ms):
		var start := world.tick
		if not life_changed:
			_advance_prediction(old_end, false)
		replay_ticks = world.tick - start
		PerformanceStats.replayed(replay_ticks)
		PerformanceStats.end(PerformanceStats.REPLAY, started)
		var new_local: Array = current["players"][role]
		if old_local[Actor.POS] != new_local[Actor.POS] and old_end == world.tick and PerformanceStats.is_enabled():
			var distance := ToroidalGrid.toroidal_delta_px(old_local[Actor.POS], new_local[Actor.POS], world.terrain.map_size).length()
			var reason := "respawn" if life_changed else ("rewind" if auth[Actor.REWIND] or old_local[Actor.REWIND] else "state")
			PerformanceStats.record_correction(role, start, world.tick, reason, distance)
	PerformanceStats.end(PerformanceStats.CLIENT_AUTHORITY, started)
	sampled.emit(current)

func _take_anchor() -> Dictionary:
	var adopted: int = latest_authority["checkpoint"]["tick"]
	var confirmed_version: int = latest_authority["checkpoint"]["terrain"]
	var chosen := {}
	var newest := adopted
	for version: int in _pending:
		var frame := _pending[version]
		if (version == confirmed_version or _terrain_patches.has(version)) and frame["checkpoint"]["tick"] > newest:
			newest = frame["checkpoint"]["tick"]
			chosen = frame
	for version: int in _pending.keys():
		if _pending[version]["checkpoint"]["tick"] <= newest:
			_pending.erase(version)
	return chosen

## 返回是否从快照恢复了模拟。
func _adopt(anchor: Dictionary, ping_ms: int, initial := false) -> bool:
	var state: Dictionary = anchor["checkpoint"]
	var meta: Array = anchor["inputs"][role]
	var epoch: int = meta[0]
	var action_ack: int = meta[1]
	var held := meta.slice(2)
	var seq: int = held[InputBuffer.SEQ]
	var at: int = state["tick"]
	var reset := initial or epoch != _prediction.epoch or seq > _seq or seq < _discarded
	if reset:
		_seq = maxi(seq, action_ack) if initial or epoch != _prediction.epoch else maxi(_seq, maxi(seq, action_ack))
		_history.clear()
		_actions.clear()
		_discarded = 0
		_clock.reset(at, _seq, ping_ms, anchor["input_feedback"])
	else:
		_clock.synchronize(at, _seq, anchor["input_feedback"])
		_history = _history.filter(func(row: Array) -> bool: return row[InputBuffer.SEQ] > seq)
		_actions = _actions.filter(func(row: Array) -> bool:
			return row[InputBuffer.SEQ] > action_ack and at - row[InputBuffer.TARGET_TICK] < InputBuffer.ACTION_TICKS)
	var cells := {}
	for version: int in _terrain_patches.keys():
		if version > state["terrain"]:
			break
		cells.merge(_terrain_patches[version], true)
		_terrain_patches.erase(version)
	var rules: Array = state["rules"]
	var keep: bool = not reset and cells.is_empty() and world.terrain.version == _confirmed_terrain \
			and rules[MatchRules.State.PHASE] == world.rules.phase \
			and rules[MatchRules.State.NUMBER] == world.rules.round_number \
			and state["players"].size() == world.players.size() \
			and _matches(anchor)
	latest_authority = anchor
	if keep:
		_prediction.acknowledge(action_ack, held)
		for tick: int in _predicted.keys():
			if tick <= at:
				_predicted.erase(tick)
		return false
	_predicted.clear()
	_prediction.restore_authority(epoch, action_ack, held)
	var terrain := world.terrain
	_confirmed_terrain = terrain.apply_at(_confirmed_terrain, cells)
	terrain.forget_before(_confirmed_terrain)
	var local_state := state.duplicate()
	local_state["terrain"] = _confirmed_terrain
	world.restore(local_state)
	current = world.sample(role)
	return true

func _matches(anchor: Dictionary) -> bool:
	var state: Dictionary = anchor.checkpoint
	var sample: Dictionary = _predicted.get(state.tick, {})
	if sample.is_empty(): return false
	return sample.players[role] == state.players[role] \
			and sample.rules[MatchRules.State.SCORES] == state.rules[MatchRules.State.SCORES] \
			and sample.rules[MatchRules.State.WINS] == state.rules[MatchRules.State.WINS]

static func _remote_input(anchor: Dictionary, id: int, tick: int) -> Array:
	var meta: Array = anchor.inputs[id]
	var until := mini(anchor.checkpoint.tick, meta[2 + InputBuffer.TARGET_TICK]) + InputBuffer.HOLD_TICKS
	return [meta[2 + InputBuffer.FRAME_AX] if tick <= until else 0.0,
		int(meta[2 + InputBuffer.FRAME_HELD]) & REMOTE_MOVEMENT if tick <= until else 0,
		0, 0, 0, meta[2 + InputBuffer.FRAME_AIM]]

func _record_input(record: Array) -> void:
	_seq += 1
	last_input_target = _clock.sample(_seq, record)
	var epoch := _prediction.epoch
	var pressed: int = record[ActorInput.PRESSED]
	var released: int = record[ActorInput.RELEASED]
	var inst: int = record[ActorInput.WINST]
	var aim: Vector2 = record[ActorInput.AIM]
	_actions = _actions.filter(func(row: Array) -> bool:
		return _seq - row[InputBuffer.SEQ] <= InputBuffer.FUTURE_TICKS + InputBuffer.ACTION_TICKS)
	if pressed != 0 or released != 0 or inst != 0:
		if inst == 0 and (pressed | released) & (ActorInput.BIT_ATTACK | ActorInput.BIT_RELOAD | ActorInput.BIT_DROP):
			inst = world.players[role].weapons.current_inst()
		_actions.append([_seq, epoch, last_input_target, pressed, released, inst, aim])
	_history.append([_seq, epoch, last_input_target, record[ActorInput.AX], record[ActorInput.HELD], aim])
	if _history.size() > KEEP:
		_discarded = _history.pop_front()[InputBuffer.SEQ]

func _advance_prediction(end: int, publish: bool) -> void:
	if end <= world.tick or world.finished: return
	_prediction.push([_history, _actions], world.tick)
	while world.tick < end and not world.finished:
		var next := world.tick + 1
		var inputs := {role: _prediction.take(next)}
		for id: int in world.players:
			if id != role: inputs[id] = _remote_input(latest_authority, id, next)
		world.advance(inputs)
		current = world.sample(role)
		_predicted[world.tick] = current
		if publish: sampled.emit(current)
