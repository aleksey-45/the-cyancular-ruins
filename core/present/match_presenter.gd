class_name MatchPresenter
extends RefCounted

const TCFG: TimeConfig = preload("res://core/config/time_config.tres")

const Actor := preload("res://core/sim/player_state_schema.gd")
const Enemy := MatchWorld.EnemyView
const Motion := MatchSampler.Motion
const CFG: PlayerConfig = preload("res://core/config/player_config.tres")
const WCFG: WorldConfig = preload("res://core/config/world_config.tres")

class ShownPlayer:
	var row: Array
	var position: Vector2
	var at := 0.0
	var frozen := false
	var shot: Vector2i

	func _init(initial: Array) -> void:
		row = initial
		position = row[Actor.POS]
		shot = Vector2i(row[Actor.LIFE], row[Actor.SHOT_SERIAL])

var frame := MatchFrame.new()
var preview_minute := -1.0
var names := {}
var hues := {}
var grace := {}
var _spec: WorldSpec
var _terrain: Terrain
var _role: int
var _account: GrainAccount
var _sample: Dictionary
var _confirmed_down: Dictionary[int, int] = {}
var _shown_players: Dictionary[int, ShownPlayer] = {}
var _pending: Array[Array] = []
var _splash_after := {}
var sampler: MatchSampler
var world: WorldView
var camera := MatchCamera.new()
var hud := Hud.State.new()
var feedback := CombatFeedback.State.new()
var watch: WatchHud.State
var post := PostProcess.State.new()
var _score: RoundProjection
var radar := false
var watch_offset := Vector2.ZERO
var sounds: Array = []
var pitch := 1.0
var _now := 0.0
var _walls := PackedByteArray()
var _wall_changes := {}
var _world_draw: Dictionary

func _init(spec: WorldSpec, terrain: Terrain, role: int, account: GrainAccount) -> void:
	_spec = spec
	_terrain = terrain
	_role = role
	world = WorldView.new(terrain.map_size)
	sampler = MatchSampler.new(terrain.map_size)
	_walls.resize((spec.map.size.x * spec.map.size.y + 7) >> 3)
	var cells := terrain.get_modified()
	for cell: Vector2i in cells:
		if cells[cell] == 0:
			var index := terrain.sub_index(cell)
			_walls[index >> 3] |= 1 << (index & 7)
	terrain.take_wall_changes()
	_account = account
	frame.mode = spec.mode
	if spec.mode != WorldSpec.SOLO:
		_score = RoundProjection.new(spec, role)
	if account != null:
		watch = WatchHud.State.new()
		frame.clock = MatchFrame.Clock.new()

func accept(sample: Dictionary) -> void:
	var walls := _terrain.take_wall_changes()
	for index: int in walls:
		if not _wall_changes.erase(index): _wall_changes[index] = walls[index]
	sampler.accept(sample.tick, _motions(sample))
	_observe(sample)
	_sample = sample

func confirm_down(id: int, life: int) -> void:
	_confirmed_down[id] = life

func _motions(sample: Dictionary) -> Dictionary:
	var actors := {}
	var projectiles := {}
	var pickups := {}
	for id: int in sample.players:
		var row: Array = sample.players[id]
		var rewind: bool = sample.time_mode == WorldTime.Mode.REWIND or row[Actor.REWIND]
		var speed: Vector2 = Vector2.INF if rewind else row[Actor.VEL] + row[Actor.KNOCK_VEL]
		actors[id] = Motion.new(row[Actor.POS], speed, row[Actor.LIFE])
	for row: Array in sample.enemies:
		if not row[Enemy.ACTIVE]: continue
		var teleport: bool = row[Enemy.ACTIVITY] == EnemyBase.Activity.TELEPORT
		actors[-1 - int(row[Enemy.SLOT])] = Motion.new(row[Enemy.POS], Vector2.ZERO if teleport else Vector2.INF, int(teleport))
	for id: int in sample.projectiles:
		var row: Array = sample.projectiles[id]
		var owner: Array = sample.players.get(ShotRules.shooter_role(id), [])
		var historical: bool = sample.time_mode != WorldTime.Mode.NONE or (not owner.is_empty() and owner[Actor.REWIND])
		projectiles[id] = Motion.new(row[BulletBody.MOTION_POS], Vector2.INF if historical else row[BulletBody.MOTION_VEL], row[BulletBody.SNAP_TYPE])
	for id: int in sample.pickups:
		var row: Array = sample.pickups[id]
		var speed: Vector2 = row[WeaponPickup.VEL] if sample.time_mode == WorldTime.Mode.NONE else Vector2.INF
		pickups[id] = Motion.new(row[WeaponPickup.POS], speed, row[WeaponPickup.TYPE])
	return {"actors": actors, "projectiles": projectiles, "pickups": pickups}

func _observe(sample: Dictionary) -> void:
	var world_rewind: bool = sample.time_mode == WorldTime.Mode.REWIND
	for id: int in sample.players:
		var row: Array = sample.players[id]
		if not _shown_players.has(id): _shown_players[id] = ShownPlayer.new(row)
		_shot_cue(id, row, world_rewind or row[Actor.REWIND])
	var enemies: Array = _sample.get("enemies", [])
	for row: Array in sample.enemies:
		var slot: int = row[Enemy.SLOT]
		if slot < enemies.size() and row[Enemy.ACTIVE] and (not world_rewind or row[Enemy.ELITE]):
			_enemy_cues(-1 - slot, row, enemies[slot])
	if not _sample.is_empty() and not world_rewind:
		for id: int in sample.blasts:
			if not _sample.blasts.has(id):
				var blast: Array = sample.blasts[id]
				_pending.append(["blast", blast[CombatSimulator.Blast.POS], blast[CombatSimulator.Blast.TYPE]])
	if frame.clock and not _sample.is_empty():
		if sample.account[GrainAccount.BALANCE] > _sample.account[GrainAccount.BALANCE]:
			_pending.append(["grain_received"])
		if sample.account[GrainAccount.LOCKED] and not _sample.account[GrainAccount.LOCKED]:
			_pending.append(["loan_locked"])

func _show_player(id: int) -> ShownPlayer:
	var row: Array = _sample.players[id]
	var shown := _shown_players[id]
	var life: int = row[Actor.LIFE]
	if frame.mode != WorldSpec.SOLO and row[Actor.DOWNED] and _confirmed_down.get(id) != life:
		shown.frozen = true
		return shown
	if shown.frozen and life == shown.row[Actor.LIFE]:
		sampler.rebase("actors", id, shown.position)
	if not is_same(row, shown.row):
		_player_cues(id, row, shown.row, _sample.time_mode == WorldTime.Mode.REWIND or row[Actor.REWIND])
	shown.row = row
	shown.position = sampler.position("actors", id)
	shown.at = _now
	shown.frozen = false
	return shown

## 世界时间可暂停。反馈、后期及联机倒计时使用界面时间。
func advance(world_delta: float, ui_delta: float, ahead: float, drop: float) -> DrawFrame:
	sounds.clear()
	feedback.now += ui_delta
	if not _world_draw.is_empty():
		post.elapse(frame, world_delta, ui_delta, sounds)
		hud.elapse(frame, world_delta)
		if watch: watch.elapse(frame.clock, world_delta)
	camera.elapse(world_delta)
	if world_delta > 0.0 or _world_draw.is_empty():
		_now += world_delta
		sampler.sample(_now, ahead)
		var changes := _wall_changes
		_wall_changes = {}
		_compose(drop, changes)
		if not changes.is_empty():
			_walls = _walls.duplicate()
			for index: int in changes:
				var bit := 1 << (index & 7)
				if changes[index]:
					_walls[index >> 3] &= ~bit
				else:
					_walls[index >> 3] |= bit
		_apply_cues()
		var local := _shown_players[_role]
		var speed: float = 0.0 if local.frozen else local.row[Actor.VEL].x + local.row[Actor.KNOCK_VEL].x
		camera.advance(world_delta, frame.focus, _terrain.map_size, -speed if frame.clock and frame.clock.rewind else speed)
		_world_draw = world.build(frame, camera.position + watch_offset / CFG.cam_zoom)
	var panel := hud.snapshot(frame)
	panel.feedback = feedback.snapshot()
	if frame.clock:
		panel.watch = watch.advance(frame.clock, world_delta, _now, frame.mode == WorldSpec.SOLO)
	if frame.mode == WorldSpec.SOLO:
		panel.day = Daylight.time_text(frame.day_minute)
		pitch = clampf(1.0 + TCFG.LOAN_PITCH_RANGE * frame.clock.loan_depth
				+ (0.12 if frame.clock.haste else -0.15 if frame.clock.rewind else 0.0), 0.7, 1.8)
	else:
		panel.score = _score.advance(_sample, names, frame.actors, grace, ui_delta)
	if radar:
		panel.radar = Minimap.project(frame, _terrain.map_size)
	var screen := post.snapshot(frame)
	var terrain_film := 0.0
	if frame.mode != WorldSpec.SOLO:
		terrain_film = screen.rewind_film
		screen.rewind_film = 0.0
	return DrawFrame.new(_now, camera.position, _walls, Vector2(_now, terrain_film), _world_draw, panel, screen)

func _apply_cues() -> void:
	for cue: Array in _pending:
		match cue[0]:
			"hurt":
				var ratio: float = cue[1]
				camera.shake(CFG.hit_cam_shake * ratio / 0.25 if ratio > 0.25 else 6.0, CFG.hit_cam_shake_time if ratio > 0.25 else 0.15)
				post.hit = maxf(post.hit, clampf(ratio * 2.0, 0.5, 1.0))
			"clear_motion":
				world.clear_motion(cue[1])
				if cue[1] == _role: camera.reset_follow()
			"motion": world.motion(cue[1], cue[2], frame.now, cue[3])
			"splash": world.splash(cue[1], cue[2], frame.now)
			"debris": world.debris(cue[1], cue[2], frame.now)
			"number": world.hit(cue[1], cue[2], cue[3], cue[4])
			"sound": sounds.append([cue[1], 0.0])
			"hit": feedback.hit_at = feedback.now
			"kill":
				feedback.kill(cue[1])
				sounds.append(["kill", 0.0])
			"streak_reset": feedback.streak = 0
			"grain": world.grain(cue[1], frame.now, TCFG.ELITE_GRAIN_DELAY_TICKS * ActorStep.DT)
			"grain_received": watch.tremble = WatchHud.TREMBLE_TIME
			"loan_locked": watch.flash = WatchHud.LOCK_FLASH_TIME
			"fire":
				if not _shown_players[cue[1]].frozen: world.fire(cue[1], cue[2], frame.now)
				var weapon := WeaponRegistry.definition(cue[2])
				sounds.append([weapon.shot_sound, 0.0])
				if cue[3] and weapon.has("shake"):
					camera.shake(weapon.shake, weapon.get("shake_time", 0.1))
			"blast":
				world.blast(cue[1], frame.now)
				var distance := ToroidalGrid.toroidal_delta_px(frame.focus, cue[1], _terrain.map_size).length()
				var reach := maxf(WeaponRegistry.blast_definition(cue[2]).radius * 2.5, 400.0)
				if distance <= reach:
					camera.shake(CFG.explosion_cam_shake * (1.0 - distance / reach), CFG.explosion_cam_shake_time)
	_pending.clear()

func _compose(drop: float, walls: Dictionary) -> void:
	var local := _show_player(_role)
	var own := local.row
	frame.begin(_now, local.position)
	frame.tick = _sample.tick
	frame.day_minute = preview_minute if preview_minute >= 0.0 else Daylight.minute_at(_sample.elapsed)
	frame.kills = _sample.kills
	frame.trajectories = Settings.pvp_show_trajectories
	frame.radar_players = Settings.pvp_minimap_show_enemy
	var haste: bool = own[Actor.HASTE_MULT] > 1.0 or _sample.time_mode == WorldTime.Mode.HASTE
	var rewind: bool = own[Actor.REWIND] or _sample.time_mode == WorldTime.Mode.REWIND
	if frame.clock: _clock(_sample.account, rewind, haste)
	_player_pose(_role, local, haste, rewind)
	if not local.frozen:
		var body := Transform2D(0.0, Vector2.ONE * CFG.body_scale, 0.0, own[Actor.POS])
		var hull := CFG.crouched_hull if own[Actor.SQUAT] or own[Actor.DOWNED] else CFG.standing_hull
		_splash(_role, body * hull, own[Actor.VEL])
		frame.aim_guide = _aim_guide(own, frame.actors[0], _sample.time_mode == WorldTime.Mode.HASTE)
		frame.drop_progress = drop if frame.actors[0].weapon != 0 and frame.actors[0].reload_left <= 0.0 else 0.0
	_sample_hud(own)
	for id: int in _sample.players:
		if id == _role: continue
		var remote := _show_player(id)
		_player_pose(id, remote, remote.row[Actor.HASTE_MULT] > 1.0, remote.row[Actor.REWIND])
	_sample_enemies(_sample.enemies, haste, rewind)
	_sample_objects(own, rewind, walls)

func _player_pose(id: int, shown: ShownPlayer, haste: bool, rewind: bool) -> void:
	var row := shown.row
	var pose := MatchFrame.Pose.new(shown.at)
	pose.id = id
	pose.anchor = _near(shown.position)
	pose.facing = row[Actor.FACING]
	pose.state = row[Actor.STATE]
	pose.downed = row[Actor.DOWNED]
	pose.haste = haste
	pose.rewind = rewind
	pose.remote = id != _role
	pose.hit_left = row[Actor.IFRAMES]
	pose.air_speed = row[Actor.VEL].y if not (row[Actor.GROUNDED] or row[Actor.IN_WATER] or row[Actor.CLIMB_LATCHED]) else 0.0
	pose.weapon = Actor.equipped_type(row)
	if pose.weapon != 0:
		var weapon := WeaponRegistry.definition(pose.weapon)
		var gun: Array = row[Actor.EQUIPMENT]
		var facing: int = gun[GunBody.StateSlot.SHOT_FACING]
		pose.aim = GunBody.aim_transform(row[Actor.AIM] if row[Actor.AIM] != Vector2.ZERO else Vector2(facing, 0), facing, weapon["pitch"])
		pose.reload_left = gun[GunBody.StateSlot.RELOAD_LEFT]
		if gun[GunBody.StateSlot.AIMING] and weapon.has("draw_length"):
			pose.bow_draw = GunBody.charge_for_hold(weapon, gun[GunBody.StateSlot.HOLD])
	if frame.mode != WorldSpec.SOLO:
		pose.name = names.get(id, "玩家%d" % id)
		pose.team = _spec.teams.get(id, id)
		pose.hue = float(hues.get(id, 0.0)) / 360.0
		if id != _role and Settings.pvp_show_enemy_hp and not pose.downed:
			pose.health = float(row[Actor.HP]) / _max_hp(id)
	frame.actors.append(pose)

func _aim_guide(row: Array, pose: MatchFrame.Pose, world_haste: bool) -> PackedVector2Array:
	var gun: Array = row[Actor.EQUIPMENT]
	if pose.downed or gun.is_empty() or not gun[GunBody.StateSlot.AIMING]:
		return PackedVector2Array()
	var weapon := WeaponRegistry.definition(pose.weapon)
	var charge := GunBody.charge_for_hold(weapon, gun[GunBody.StateSlot.HOLD])
	var body := Transform2D(0.0, pose.scale, 0.0, row[Actor.POS])
	var muzzle := body * pose.aim * ShotRules.launch_offset(weapon, charge)
	var direction := pose.aim.x
	var points: PackedVector2Array
	if weapon.has("arc_time"):
		var dt := ActorStep.DT * (TCFG.HASTE_PLAYER if world_haste else 1.0)
		var speed := ShotRules.launch_speed(weapon, charge) * float(row[Actor.HASTE_MULT])
		points = ShotRules.trace_arc(_terrain, muzzle, direction * speed, weapon, dt, weapon["arc_time"])
	else:
		var length := float(weapon.get("guide_length", 600.0)) * pose.scale.x
		points = PackedVector2Array([muzzle, muzzle + direction * length])
	return Transform2D(0.0, ToroidalGrid.toroidal_delta_px(row[Actor.POS], pose.anchor, _terrain.map_size)) * points

func _shot_cue(id: int, row: Array, rewind: bool) -> void:
	var shot := Vector2i(row[Actor.LIFE], row[Actor.SHOT_SERIAL])
	var shown := _shown_players[id]
	if shot.x == shown.shot.x and not rewind:
		if shot.y <= shown.shot.y: return
		_pending.append(["fire", id, row[Actor.SHOT_TYPE], id == _role])
	shown.shot = shot

func _player_cues(id: int, row: Array, before: Array, rewind: bool) -> void:
	var mine := id == _role
	if row[Actor.LIFE] != before[Actor.LIFE]:
		_splash_after.erase(id)
		_pending.append(["clear_motion", id])
		return
	var damage := _health(before) - _health(row)
	if damage > 0:
		if mine:
			_pending.append(["hurt", float(damage) / _max_hp(id)])
			_pending.append(["sound", "hurt"])
			_pending.append(["motion", id, &"hurt", 0.0])
			if frame.mode == WorldSpec.SOLO:
				_pending.append(["number", id, row[Actor.POS], damage, true])
		else:
			_pending.append(["motion", id, &"hurt", 0.0])
			if row[Actor.LAST_ATTACKER] == _role:
				_pending.append(["hit"])
	if row[Actor.DOWNED] and not before[Actor.DOWNED] and frame.mode != WorldSpec.SOLO:
		if mine:
			_pending.append(["streak_reset"])
		elif frame.mode == WorldSpec.DUEL or row[Actor.LAST_ATTACKER] == _role:
			_pending.append(["kill", names.get(id, "玩家%d" % id)])
	if rewind or before[Actor.REWIND] or row[Actor.DOWNED]:
		return
	if not row[Actor.IN_WATER] and not row[Actor.CLIMB_LATCHED]:
		_motion_cues(id, row[Actor.GROUNDED], before[Actor.GROUNDED], row[Actor.VEL], before[Actor.VEL])
	if row[Actor.CHARGE] and not before[Actor.CHARGE]:
		_pending.append(["motion", id, &"charge", 0.0])
	if mine:
		var gun: Array = row[Actor.EQUIPMENT]
		var old: Array = before[Actor.EQUIPMENT]
		if row[Actor.WEAPON_INST] != before[Actor.WEAPON_INST]:
			if not gun.is_empty():
				_pending.append(["sound", "switch"])
		elif not gun.is_empty() and not old.is_empty():
			var reloading: bool = gun[GunBody.StateSlot.RELOAD_LEFT] > 0.0
			var was_reloading: bool = old[GunBody.StateSlot.RELOAD_LEFT] > 0.0
			if reloading != was_reloading:
				_pending.append(["sound", "reload" if reloading else "switch"])

func _sample_hud(row: Array) -> void:
	frame.health = _health(row)
	frame.max_health = _max_hp(_role)
	frame.oxygen = row[Actor.WATERPROOF]
	frame.max_oxygen = CFG.player_waterproof_max
	frame.downed = row[Actor.DOWNED]
	var entries: PackedInt32Array = row[Actor.INVENTORY]
	var inst: int = row[Actor.WEAPON_INST]
	frame.inventory = WeaponInventory.layout(entries, inst)
	var type: int = frame.actors[0].weapon
	frame.magazine = int(WeaponRegistry.definition(type).get("mag", 0)) if type != 0 else 0
	frame.ammo = entries[frame.inventory[0] * WeaponInventory.STRIDE + WeaponInventory.CARRIED] if frame.magazine > 0 else -1

static func _health(row: Array) -> int:
	return 0 if row[Actor.DOWNED] else row[Actor.HP]

func _max_hp(id: int) -> int:
	return TeamRules.max_hp(_spec.teams.get(id, 0), _spec.team_counts)

func _clock(account: Array, rewind: bool, haste: bool) -> void:
	var clock := frame.clock
	clock.balance = account[GrainAccount.BALANCE]
	clock.cap = _account.cap
	var loan: float = account[GrainAccount.LOAN_USED]
	var used: float = account[GrainAccount.SHORT_USED]
	var window := _account.window if _account.window > 0.0 else TCFG.SHORT_WINDOW
	clock.borrowed = loan > 0.5
	clock.allowance = -roundi(loan) if clock.borrowed else roundi(_account.window - used)
	clock.long_turns = clampf((used + loan) / window, 0.0, 1.0 + _account.loan_max / window)
	clock.loan_depth = loan / _account.loan_max if frame.mode == WorldSpec.SOLO and _account.loan_max > 0.0 else 0.0
	clock.rewind = rewind
	clock.haste = haste

func _sample_enemies(rows: Array, haste: bool, rewind: bool) -> void:
	for row: Array in rows:
		var id := -1 - int(row[Enemy.SLOT])
		if not row[Enemy.ACTIVE]:
			continue
		var pose := MatchFrame.Pose.new(_now)
		pose.id = id
		pose.anchor = _near(sampler.position("actors", id))
		pose.frames = row[Enemy.FRAMES]
		pose.scale = row[Enemy.SCALE]
		pose.state = row[Enemy.ACTIVITY]
		pose.facing = row[Enemy.FACING]
		pose.downed = row[Enemy.DOWNED]
		pose.haste = haste
		pose.rewind = rewind
		pose.elite = row[Enemy.ELITE]
		pose.black_bird = row[Enemy.BLACK_BIRD]
		pose.air_speed = 0.0 if row[Enemy.GROUNDED] else row[Enemy.VEL].y
		pose.hit_left = row[Enemy.HIT_LEFT]
		pose.lunge_age = row[Enemy.LUNGE]
		frame.actors.append(pose)
		_splash(id, row[Enemy.BOUNDS], row[Enemy.VEL])

func _enemy_cues(id: int, row: Array, before: Array) -> void:
	var damage := int(before[Enemy.HP]) - int(row[Enemy.HP])
	if damage > 0:
		_pending.append(["hit"])
		_pending.append(["motion", id, &"hurt", 0.0])
		_pending.append(["number", id, row[Enemy.POS], damage, false])
	if row[Enemy.ELITE] and row[Enemy.DOWNED] and not before[Enemy.DOWNED]:
		_pending.append(["grain", row[Enemy.POS]])
	if row[Enemy.ACTIVITY] != before[Enemy.ACTIVITY]:
		if row[Enemy.ACTIVITY] == EnemyBase.Activity.TELEPORT: _pending.append(["clear_motion", id])
		if row[Enemy.ACTIVITY] == EnemyBase.Activity.TAKE_OFF or row[Enemy.ACTIVITY] == EnemyBase.Activity.CHARGE:
			_pending.append(["motion", id, &"take_off" if row[Enemy.ACTIVITY] == EnemyBase.Activity.TAKE_OFF else &"charge", 0.0])
	_motion_cues(id, row[Enemy.GROUNDED], before[Enemy.GROUNDED], row[Enemy.VEL], before[Enemy.VEL])

func _motion_cues(id: int, grounded: bool, was_grounded: bool, velocity: Vector2, previous: Vector2) -> void:
	if grounded and not was_grounded:
		_pending.append(["motion", id, &"land", previous.y])
	elif not grounded and was_grounded and velocity.y < 0.0:
		_pending.append(["motion", id, &"jump", 0.0])

func _sample_objects(own: Array, rewind: bool, walls: Dictionary) -> void:
	for beam: Array in _sample.beams.values():
		var left: float = (beam[CombatSimulator.Beam.END_TICK] - _sample.combat_tick) * ActorStep.DT
		frame.beams.append([beam[CombatSimulator.Beam.POINTS], minf(left / 0.12, 1.0)])
	for id: int in _sample.projectiles:
		var row: Array = _sample.projectiles[id]
		frame.projectiles.append([id, row[BulletBody.SNAP_TYPE], _near(sampler.position("projectiles", id)), row[BulletBody.ROTATION]])
	for id: int in _sample.pickups:
		var row: Array = _sample.pickups[id]
		var offset := ToroidalGrid.toroidal_delta_px(own[Actor.POS], row[WeaponPickup.POS], _terrain.map_size)
		var available := GroundWeaponField.available(_role, _spec.weapons, row[WeaponPickup.TYPE],
			row[WeaponPickup.LOCKED_ROLE], row[WeaponPickup.UNLOCK_TICK], _sample.pickup_tick, offset.length_squared())
		frame.pickups.append([row[WeaponPickup.TYPE], _near(sampler.position("pickups", id)), available])
	for index: int in walls:
		if not walls[index] and not rewind:
			var cell := _terrain.sub_position(index)
			_pending.append(["debris", _terrain.cell_center(cell), _terrain.sub_texture(cell)])

func _splash(id: int, bounds: Rect2, velocity: Vector2) -> void:
	if frame.now < float(_splash_after.get(id, 0.0)) or velocity.length_squared() < WCFG.water_fx_move_threshold ** 2:
		return
	var feet := Water.feet(bounds)
	var depth := _terrain.water_depth(feet)
	if depth != -INF:
		var surface := depth <= WCFG.water_fx_splash_band + bounds.size.y * 0.5
		_pending.append(["splash", feet - Vector2(0, depth if surface else 0.0), surface])
		_splash_after[id] = frame.now + (WCFG.water_fx_splash_interval if surface else WCFG.water_fx_bubble_interval)

func _near(pos: Vector2) -> Vector2:
	return ToroidalGrid.anchor_to_nearest(pos, frame.focus, _terrain.map_size)
