extends "res://tests/case.gd"

const Actor := preload("res://core/sim/player_state_schema.gd")
const Mode := WorldSpec.ROYALE
const Neutral := [0.0, 0, 0, 0, 0, Vector2.RIGHT]

func run(tree: SceneTree) -> void:
	_checkpoint_continuation()
	_wait_for_terrain(false)
	_wait_for_terrain(true)
	_reconciliation_check()
	_buffered_input()
	_sample_bow_and_death()
	_remote_hit()
	_kill_reward()
	_position_residual()
	_presentation_history()
	await _load_match(tree)
	_live_after_down(tree)

func _beta() -> MatchHost:
	var host := arena(Mode, [1, 2], {}, RoomOptions.normalized(Mode, {"beta": true}))
	host.world.rules.phase = MatchRules.Phase.PLAYING
	return host

func _baseline(host: MatchHost, frame: Dictionary = {}) -> Dictionary:
	var world := host.world
	return {"code": "12345678", "role": 1, "mode": world.spec.mode, "roles": world.spec.roles,
		"teams": world.spec.teams, "options": world.spec.options, "seed": world.spec.seed,
		"names": {1: "A", 2: "B"}, "hues": {1: 0.0, 2: 45.0}, "map": world.spec.map,
		"sub_hp": world.terrain.get_modified(), "frame": host.packet({}) if frame.is_empty() else frame}

func _predict_step(client: PredictedMatch, record: Array = Neutral, ping_ms := 0) -> Array:
	client.reconcile(ping_ms)
	return client.predict(record)

func _wall(map: Dictionary) -> Vector2i:
	var tiles: PackedInt32Array = map.layers[CyrmMap.SCENE]
	for index in tiles.size():
		if TileDefs.explosion_destroyable(CyrmMap.tile_material(tiles[index])):
			return Vector2i(index % map.size.x, index / map.size.x)
	return Vector2i.ZERO

func _checkpoint_continuation() -> void:
	var host := _beta()
	var world := host.world
	var one := world.players[1]
	var two := world.players[2]
	one.weapons.set_initial_inventory([WeaponType.GRENADE, WeaponType.PISTOL])
	for at in 12:
		host.fixed_step({1: [1.0, 0, 0, 0, 0, Vector2.RIGHT]})
	var id := ShotRules.shot_id(1, 11)
	var bullet := world.combat.spawn_projectile(id, WeaponType.GRENADE, one,
			one.position + Vector2(72, -48), Vector2(130, -27), 13)
	bullet.traveled = 152.75
	bullet.start_fuse(0.25)
	bullet.fuse_elapsed = 0.1
	bullet.direct_hit = true
	var task := ShotRules.shot_id(2, 1)
	world.combat.submit_blast(task, two.position + Vector2(20, 0), WeaponType.GRENADE)
	var drop := world.combat.ground.spawn(WeaponType.PISTOL, 4, one.position, Vector2(0, -80), 2)
	two.sim_hp = 1
	two.sim_iframes = 0.0
	var cell := _wall(world.spec.map)
	var hp := world.terrain.get_hp(cell)
	world.terrain.apply_at(world.terrain.version, {cell: hp - 1})
	world.terrain.apply_at(world.terrain.version, {cell: hp - 2})
	var raw := host.packet({})
	var encoder := NetCodec.new()
	var wire := encoder.encode_state(PackedByteArray(), NetCodec.StateBatch.new(raw))
	var frame := NetCodec.new().decode_state(NetCodec.Reader.new(wire, 1))
	expect(frame == raw, "a logical STATE alone describes every live and scheduled combat entity")
	var client := PredictedMatch.new(_baseline(host, frame), 0)
	var replica := client.world
	var local_checkpoint: Dictionary = frame["checkpoint"].merged({"terrain": replica.terrain.version}, true)
	expect(replica.capture() == local_checkpoint and replica.terrain.version != frame["checkpoint"]["terrain"]
			and client.latest_authority == frame, "baseline restores the full checkpoint using a local terrain version")
	expect(replica.combat.projectiles[id].direct_hit and replica.combat.projectiles[id].fuse_elapsed == 0.1
			and replica.combat.ground.items[drop.inst].carried == 4, "restore keeps the grenade and dropped ammo")
	var original_position := one.position
	var down_observed := false
	for i in 130:
		var skill := ActorInput.BIT_REWIND if i < 3 else 0
		var inputs := {1: [0.0, skill, 0, 0, 0, Vector2.RIGHT], 2: Neutral}
		host.fixed_step(inputs)
		replica.advance(inputs)
		var authority := world.capture()
		var restored := replica.capture()
		authority.erase("terrain")
		restored.erase("terrain")
		expect(authority == restored and world.terrain.get_modified() == replica.terrain.get_modified(),
				"identical inputs continue the same checkpoint at step %d" % i)
		if i == 0:
			expect(one.rewinding and one.position != original_position, "the incoming Beta history is usable on the first step")
		down_observed = down_observed or two.sim_downed
	expect(down_observed and two.life == 2 and not two.sim_downed, "both worlds resolve the scheduled death and respawn")
	expect(raw["checkpoint"]["projectiles"][id][BulletBody.MOTION_TRAVELED] == 152.75
			and raw["checkpoint"]["players"][2][Actor.HP] == 1, "advancing leaves retained checkpoint values intact")
	client.world.close()
	host.world.close()

func _wait_for_terrain(patch_first: bool) -> void:
	var host := _beta()
	var world := host.world
	var client := PredictedMatch.new(_baseline(host), 0)
	var terrain := client.world.terrain
	var cell := _wall(world.spec.map)
	var hp := world.terrain.get_hp(cell)
	terrain.apply_at(terrain.version, {cell: 0})
	host.fixed_step()
	var root := world.terrain.version
	var damaged := world.terrain.apply_at(root, {cell: hp - 1})
	var patch := {"version": damaged, "cells": world.terrain.changes_since(root)}
	expect(patch["version"] == terrain.version and patch["cells"] == {cell: hp - 1},
			"the authority and local journal positions may have the same number")
	var latest := host.packet({})
	host.fixed_step()
	var same_terrain := host.packet({})
	host.fixed_step()
	world.terrain.reset()
	var next_patch := {"version": world.terrain.version, "cells": world.terrain.changes_since(damaged)}
	var next_state := host.packet({})
	var old := client.latest_authority
	if patch_first:
		client.receive_terrain(patch)
		client.receive_terrain(next_patch)
		_predict_step(client)
		expect(client.latest_authority == old and terrain.get_hp(cell) == 0,
				"queued authority patches leave the predicted terrain in place")
	client.receive_state(latest)
	if not patch_first:
		_predict_step(client)
		expect(client.latest_authority == old and terrain.get_hp(cell) == 0,
				"a matching prediction version does not satisfy the authority terrain dependency")
		client.receive_terrain(patch)
		client.receive_terrain(next_patch)
	_predict_step(client)
	expect(client.latest_authority == latest and terrain.get_hp(cell) == hp - 1,
			"adopting the anchor undoes prediction and applies only patches through its version")
	terrain.apply_at(terrain.version, {cell: 0})
	client.receive_state(same_terrain)
	_predict_step(client)
	expect(client.latest_authority == same_terrain and terrain.get_hp(cell) == hp - 1,
			"a new anchor on the same terrain version still undoes the predicted tail")
	client.receive_state(next_state)
	client.receive_state(latest)
	_predict_step(client)
	expect(client.latest_authority == next_state and terrain.get_hp(cell) == hp,
			"the next anchor consumes the later patch that was left queued")
	client.world.close()
	host.world.close()

func _reconciliation_check() -> void:
	var cases := {"position": true, "velocity": true, "health": true, "phase": true, "score": true,
		"wins": true, "down": true, "life": true, "deaths": true, "left": true,
		"local_input": false, "remote_input": false, "remote_state": false, "damage": false, "timer": false}
	for change: String in cases:
		var host := _beta()
		var client := PredictedMatch.new(_baseline(host), 0)
		_predict_step(client)
		host.fixed_step()
		var packet := host.packet({})
		var checkpoint: Dictionary = packet.checkpoint
		var actor: Array = checkpoint.players[1]
		match change:
			"position": actor[Actor.POS] += Vector2(0.0625, 0.0)
			"velocity": actor[Actor.VEL] += Vector2(0.25, 0.0)
			"health": actor[Actor.HP] -= 1
			"phase":
				checkpoint.rules[MatchRules.State.PHASE] = MatchRules.Phase.COUNTDOWN
				checkpoint.rules[MatchRules.State.TIMER] = 3.0
			"score":
				checkpoint.rules[MatchRules.State.SCORES][2] = 1
				checkpoint.stats[2].dealt = 7
			"wins": checkpoint.rules[MatchRules.State.WINS][2] = 1
			"down": checkpoint.players[2][Actor.DOWNED] = true
			"life": checkpoint.players[2][Actor.LIFE] += 1
			"deaths": checkpoint.stats[2].deaths = 1
			"left": checkpoint.stats[2].left = true
			"remote_state":
				checkpoint.players[2][Actor.POS] += Vector2(50, 0)
				checkpoint.players[2][Actor.VEL] += Vector2(60, 0)
				checkpoint.players[2][Actor.HP] -= 1
			"damage": checkpoint.stats[2].dealt = 7
			"timer": checkpoint.rules[MatchRules.State.MATCH_TIME] -= 0.25
			"local_input", "remote_input":
				var meta: Array = packet.inputs[1 if change == "local_input" else 2]
				meta[2 + InputBuffer.SEQ] = 1
				meta[2 + InputBuffer.TARGET_TICK] = host.world.tick
				meta[2 + InputBuffer.FRAME_AX] = 1.0
		var before := client.current
		var suffix: int = before.tick - host.world.tick
		expect(suffix > 0, "reconciliation starts with already predicted frames")
		client.receive_state(packet)
		client.reconcile(0)
		expect(client.latest_authority == packet, "the authority frame is published in every reconciliation case")
		if cases[change]:
			expect(client.replay_ticks == suffix and client.world.tick == before.tick,
					"%s triggers a replay from the authority tick to the predicted tick" % change)
		else:
			expect(client.replay_ticks == 0 and is_same(client.current, before),
					"%s keeps the whole predicted state" % change)
		if change == "health":
			expect(client.current.players[1][Actor.HP] == actor[Actor.HP],
					"the corrected sample carries the authoritative health")
		if change == "score":
			expect(client.current.rules[MatchRules.State.SCORES][2] == 1 and client.current.stats[2].dealt == 7,
					"a score correction applies the whole checkpoint")
		client.world.close()
		host.world.close()

func _buffered_input() -> void:
	var host := _beta()
	var world := host.world
	world.players[2].weapons.set_initial_inventory([WeaponType.RIFLE])
	var client := PredictedMatch.new(_baseline(host), 100)
	var max_replay := 0
	var attack := ActorInput.BIT_ATTACK
	for step in range(1, 22):
		var pressed := attack if step == 12 else 0
		var record := [1.0, attack if pressed else 0, pressed, 0, 0, Vector2.RIGHT]
		var update := _predict_step(client, record, 100)
		host.accept_input(1, update, -1)
		var trigger := [0.0, 0, 0, 0, 0, Vector2.RIGHT]
		host.accept_input(2, [[[step, 1, step, 1.0, attack, Vector2.RIGHT]], []], -1)
		host.fixed_step({2: trigger} if step < 4 else {})
		if step == 20:
			world.players[1].sim_hp -= 1
		if step % 4 == 0:
			var anchor := host.packet({})
			anchor["input_feedback"] = host.remote[1].feedback
			client.receive_state(anchor)
		max_replay = maxi(max_replay, client.replay_ticks)
	var confirmed: Array = client.latest_authority["checkpoint"]["players"][2]
	expect(max_replay > 0 and max_replay <= PredictedMatch.MAX_REPLAY, "late confirmed state replays the retained local inputs")
	expect(client.world.players[2].shot_serial == confirmed[Actor.SHOT_SERIAL],
			"remote movement extrapolation does not extrapolate attack")
	var edge_target := client.last_input_target
	for i in 80:
		_predict_step(client, Neutral, 100)
	var at: int = client.latest_authority["checkpoint"]["tick"]
	expect(client.world.tick == at + PredictedMatch.MAX_REPLAY and client.last_input_target > edge_target,
			"without authority, prediction stays bounded while input keeps its own clock")
	expect(client._history.size() == PredictedMatch.KEEP, "the session retains bounded input records")
	client.world.close()
	host.world.close()

func _sample_bow_and_death() -> void:
	var host := _beta()
	var world := host.world
	var bow := world.players[2]
	var actor := world.players[1]
	actor.weapons.set_initial_inventory([WeaponType.RIFLE, WeaponType.PISTOL])
	bow.weapons.set_initial_inventory([WeaponType.COMPOUND_BOW])
	for i in 24:
		host.fixed_step({2: [0.0, ActorInput.BIT_ATTACK, 0, 0, 0, Vector2.RIGHT]})
	var client := PredictedMatch.new(_baseline(host), 0)
	var presenter := MatchPresenter.new(world.spec, world.terrain, 1, world.time_account(1))
	presenter.names = {1: "A", 2: "B"}
	presenter.accept(client.current, client.ruling)
	presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	var shown := presenter.frame
	expect(shown.actors[1].bow_draw >= 0.0 and shown.projectiles.is_empty(), "the remote bow starts with its arrow drawn")
	client.sampled.connect(presenter.accept)
	host.fixed_step({2: [0.0, 0, 0, ActorInput.BIT_ATTACK, 0, Vector2.RIGHT]})
	client.receive_state(host.packet({}))
	_predict_step(client)
	presenter.advance(ActorStep.DT, ActorStep.DT, 0.008, 0)
	expect(shown.actors[1].bow_draw < 0.0 and shown.projectiles.size() == 1
			and presenter.world._fire.get(2) == [WeaponType.COMPOUND_BOW, shown.now],
			"remote release, arrow and recoil all reach the first draw after receiving the shot")
	var hp := actor.sim_hp
	var inventory := shown.inventory.duplicate()
	var count := shown.pickups.size()
	var frozen_at := shown.focus
	var pose_time := shown.actors[0].sampled_at
	var skipped := client.current.duplicate(true)
	skipped.players[1][Actor.POS] += Vector2(16, 0)
	presenter.accept(skipped, client.ruling)
	actor.force_down()
	host.fixed_step()
	var down := world.sample(1)
	world.combat.ground.spawn(WeaponType.PISTOL, 2, bow.position, Vector2.ZERO, 2)
	presenter.accept(world.sample(1), client.ruling)
	var held := presenter.advance(ActorStep.DT, ActorStep.DT, 0.01, 0)
	expect(not shown.downed and not shown.actors[0].downed and shown.health == hp and shown.inventory == inventory
			and shown.focus.is_equal_approx(frozen_at) and shown.actors[0].sampled_at == pose_time,
			"an unconfirmed down holds the last drawn position, pose time and loadout")
	var held_status: bool = held.hud.score.round.board.any(func(line: Array) -> bool:
		return line[0].get_slice(". ", 1).begins_with("A ") and "阵亡 0" in line[0] and line[0].ends_with("存活"))
	expect(shown.pickups.size() == count + 2 and held_status,
			"drops follow the world while the unconfirmed death count and pose stay unchanged")
	var alive := client.current.duplicate(true)
	alive.tick = down.tick
	alive.players[1][Actor.POS] = frozen_at + Vector2(8, 0)
	alive.players[2][Actor.DOWNED] = true
	alive.players[2][Actor.HP] = 0
	alive.players[2][Actor.LAST_ATTACKER] = 1
	presenter.accept(alive, client.ruling)
	presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	expect(shown.health == hp and not shown.downed and not shown.actors[1].downed and shown.pickups.size() == count
			and presenter.feedback.streak == 0 and shown.focus.is_equal_approx(frozen_at),
			"a false down releases the player from the frozen point without a death cue")
	presenter.advance(0.025, 0.025, 0.0, 0.0)
	expect(shown.focus.is_equal_approx(frozen_at + Vector2(4, 0)), "releasing a false down uses the 50 ms position residual")
	client.receive_state(host.packet({}))
	presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	expect(not shown.downed, "a queued snapshot alone leaves the latest living pose visible")
	client.reconcile(0)
	var hit := presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	expect(shown.downed and shown.actors[0].downed and shown.health == 0 and shown.pickups.size() == count + 2,
			"the confirmed down, HP and death drop appear on the same draw")
	expect(hit.post.hit_red == 1.0 and hit.hud.hit_age == 0.0
			and presenter.camera._shake_time == presenter.camera._shake_dur, "flash, health bar and camera start at age zero")
	presenter.advance(0.004, 0.004, 0.004, 0)
	expect(presenter.sounds.is_empty() and presenter.post.hit < 1.0,
			"a second high-refresh draw advances the original hit once")
	var remote_at := shown.actors[1].anchor
	var spawned := client.current.duplicate(true)
	spawned.players[2][Actor.LIFE] += 1
	spawned.players[2][Actor.POS] += Vector2(128, 0)
	presenter.accept(spawned, client.ruling)
	presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	expect(shown.actors[1].anchor.is_equal_approx(remote_at), "an unconfirmed new life holds the last drawn pose")
	var confirmed := spawned.duplicate(true)
	confirmed.players[2][Actor.POS] += Vector2(128, 0)
	presenter.accept(confirmed, MatchRuling.new(confirmed))
	presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	expect(ToroidalGrid.toroidal_delta_px(confirmed.players[2][Actor.POS], shown.actors[1].anchor,
			world.terrain.map_size).is_zero_approx(), "confirmation shows the new life at its corrected position")
	world.close()
	client.world.close()

func _remote_hit() -> void:
	var map := CyrmMap.create(Vector2i(64, 64))
	map.points[1] = {"kind": "respawn", "side": 1, "cell": Vector2i(30, 35)}
	map.points[2] = {"kind": "respawn", "side": 2, "cell": Vector2i(12, 35)}
	var host := MatchHost.new(WorldSpec.arena(map, Mode, [1, 2], {}, RoomOptions.normalized(Mode, {}), 1729))
	var world := host.world
	world.rules.phase = MatchRules.Phase.PLAYING
	world.players[1].position = Vector2(480, 544)
	world.players[2].position = Vector2(200, 544)
	for actor: Player in world.players.values(): actor.sync_collision_geometry()
	world.players[1].sim_iframes = 0.0
	world.players[2].weapons.set_initial_inventory([WeaponType.LASER])
	for i in 8: host.fixed_step()
	var client := PredictedMatch.new(_baseline(host), 0)
	var presenter := MatchPresenter.new(client.world.spec, client.world.terrain, 1, null)
	client.sampled.connect(presenter.accept)
	presenter.accept(client.current, client.ruling)
	var before := presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	host.fixed_step({2: [0.0, ActorInput.BIT_ATTACK, ActorInput.BIT_ATTACK, 0, 0, Vector2.RIGHT]})
	client.receive_state(host.packet({}))
	_predict_step(client)
	var shown := presenter.advance(ActorStep.DT, ActorStep.DT, 0.004, 0)
	expect(shown.hud.hp == world.players[1].sim_hp and shown.hud.hp < before.hud.hp and shown.hud.hit_age == 0.0
			and shown.post.hit_red == 0.5 and presenter.frame.beams.size() == 1 and presenter.frame.beams[0][1] == 1.0,
			"a remote laser and its damage first appear together at full initial intensity")
	client.world.close()
	world.close()

func _kill_reward() -> void:
	var host := _beta()
	var client := PredictedMatch.new(_baseline(host), 0)
	var world := client.world
	var presenter := MatchPresenter.new(world.spec, world.terrain, 1, world.time_account(1))
	presenter.names = {1: "A", 2: "B"}
	client.sampled.connect(presenter.accept)
	presenter.accept(client.current, client.ruling)
	presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	var initial := presenter.frame.clock.balance
	for sim: MatchWorld in [host.world, world]:
		sim.time_account(1).spend(0.01, 100.0)
		sim.personal_time.award_damage(1, 1)
		sim.players[2].last_attacker = 1
		sim.players[2].apply_hit_health(0)
	host.fixed_step()
	client.predict(Neutral)
	var held := presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	var balance := world.time_account(1).balance
	expect(balance > initial - 1.0 + world.personal_time.rules.damage_gain
			and presenter.frame.clock.balance == balance and presenter.feedback.streak == 0,
			"the watch already includes the simulated kill reward while the down is held")
	var before := client.current
	client.receive_state(host.packet({}))
	client.reconcile(0)
	var released := presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	expect(is_same(client.current, before) and presenter.frame.actors[1].downed and presenter.feedback.streak == 1
			and held.hud.score.round.board[1][0].ends_with("阵亡 0  存活")
			and released.hud.score.round.board[1][0].ends_with("阵亡 1  复活中"),
			"confirmation updates the pose, standings and announcement together without replaying a matching prediction")
	host.fixed_step()
	client.receive_state(host.packet({}))
	client.reconcile(0)
	presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	expect(presenter.frame.clock.balance == balance and presenter.feedback.streak == 1 and presenter.sounds.is_empty(),
			"repeated down snapshots keep the balance and play the announcement once")
	world.close()
	host.world.close()

func _position_residual() -> void:
	var size := Vector2(1024, 512)
	var sampler := MatchSampler.new(size)
	var publish := func(tick: int, x: float, speed: float, life := 1) -> void:
		sampler.accept(tick, {"actors": {2: MatchSampler.Motion.new(Vector2(x, 20), Vector2(speed, 0), life)}})
	var position := func(now: float, ahead: float) -> float:
		sampler.sample(now, ahead)
		return sampler.position("actors", 2).x
	publish.call(0, 100, 600)
	expect(is_equal_approx(position.call(0, 0.005), 103.0), "a subframe projects forward from the latest tick")
	expect(is_equal_approx(position.call(0, 1), 110.0), "extrapolation stops at one physics step without a new sample")
	publish.call(1, 110, 600)
	expect(is_equal_approx(position.call(0.01, 0.005), 113.0), "constant movement has no residual")
	publish.call(2, 110, 0)
	expect(is_equal_approx(position.call(0.01, 0), 113.0), "hitting a wall retains just the three pixels already projected")
	publish.call(2, 110, 0)
	expect(is_equal_approx(position.call(0.035, 0), 111.5) and is_equal_approx(position.call(0.06, 0), 110.0),
			"the residual decays in 50 ms and an unchanged sample cannot restart it")
	publish.call(3, 1020, 0, 2)
	expect(is_equal_approx(position.call(0.07, 0), 1020.0), "a new life takes its spawn position immediately")
	publish.call(3, 4, 0, 2)
	expect(is_equal_approx(position.call(0.07, 0), 1020.0), "a same-tick correction joins across the seam")
	publish.call(4, 12, 0, 2)
	expect(is_equal_approx(position.call(0.095, 0), 8.0) and is_equal_approx(position.call(0.12, 0), 12.0),
			"new movement continues as the seam correction decays")

	publish.call(5, 100, 600, 3)
	position.call(0.14, 0.01)
	publish.call(6, 104, 0, 3)
	expect(is_equal_approx(position.call(0.14, 0), 106.0), "a mid-step collision only corrects the two pixels already beyond the wall")
	publish.call(7, 100, 600, 4)
	position.call(0.16, 0.003)
	publish.call(8, 104, 0, 4)
	expect(is_equal_approx(position.call(0.16, 0), 104.0), "reaching a wall after the last draw creates no visual overshoot")

func _presentation_history() -> void:
	var host := _beta()
	var world := host.world
	var presenter := MatchPresenter.new(world.spec, world.terrain, 1, world.time_account(1))
	presenter.names = {1: "A", 2: "B"}
	var id := ShotRules.shot_id(2, 1)
	var bullet := world.combat.spawn_projectile(id, WeaponType.RIFLE, world.players[2], Vector2(300, 96), Vector2.ZERO)
	var trajectories := Settings.pvp_show_trajectories
	Settings.pvp_show_trajectories = true
	var shown: DrawFrame
	for tick in range(1, 4):
		if tick == 3: world.players[1].spawn_at(Vector2i(5, 4))
		bullet.position.x += 10.0
		world.tick = tick
		var sample := world.sample(1)
		presenter.accept(sample, MatchRuling.new(sample))
		var frame := presenter.advance(ActorStep.DT, ActorStep.DT, 0.0, 0.0)
		if tick == 2:
			shown = frame
			presenter.advance(0.005, 0.005, 0.005, 0)
			expect(presenter.world._paths[id].size() == 2, "subframes move the tip without shortening the projectile trail")
	expect(presenter.world._paths[id].size() == 3 and shown.world.lines[0][0].size() == 2,
			"a confirmed local respawn preserves the remote trajectory and the earlier recorded polyline")
	Settings.pvp_show_trajectories = trajectories
	var ruling := MatchRuling.new(world.sample(1))
	var present_shot := func(serial: int, weapon: int) -> void:
		var step := world.sample(1)
		step.players[1][Actor.SHOT_SERIAL] = serial
		step.players[1][Actor.SHOT_TYPE] = weapon
		presenter.accept(step, ruling)
	present_shot.call(1, WeaponType.PISTOL)
	present_shot.call(2, WeaponType.RIFLE)
	presenter.advance(ActorStep.DT, ActorStep.DT, 0.0, 0.0)
	var pistol: String = WeaponRegistry.definition(WeaponType.PISTOL).shot_sound
	var rifle: String = WeaponRegistry.definition(WeaponType.RIFLE).shot_sound
	expect(presenter.sounds == [[pistol, 0.0], [rifle, 0.0]],
			"two identifiable shots between draws retain their order and weapon")
	present_shot.call(1, WeaponType.PISTOL)
	present_shot.call(2, WeaponType.RIFLE)
	presenter.advance(ActorStep.DT, ActorStep.DT, 0.0, 0.0)
	expect(presenter.sounds.is_empty(), "reconciling already displayed shots does not play their audio again")
	world.close()

func _load_match(tree: SceneTree) -> void:
	var host := _beta()
	var actor := host.world.players[1]
	host.world.rules.phase = MatchRules.Phase.WAITING
	actor.weapons.set_initial_inventory([WeaponType.PISTOL, WeaponType.RIFLE])
	var payload := _baseline(host)
	PvpSession.begin_match(payload, payload["map"])
	var terrain := host.world.terrain
	var cell := _wall(host.world.spec.map)
	var lamp: Dictionary = payload.map.points.values().filter(func(point: Dictionary) -> bool:
		return point.kind == "lamp" and TileDefs.explosion_destroyable(terrain.sub_texture(point.cell + Vector2i.DOWN))).front()
	var support: Vector2i = lamp.cell + Vector2i.DOWN
	var before := terrain.version
	terrain.apply_at(before, {cell: terrain.get_hp(cell) - 1})
	terrain.damage_beam(support, terrain.get_hp(support))
	terrain.commit()
	var cells := terrain.changes_since(before)
	NetSession._on_event(1, NetEvent.Kind.TERRAIN, {"version": terrain.version, "cells": cells})
	payload = _baseline(host)
	NetSession._on_event(1, NetEvent.Kind.BASELINE, payload)
	PvpSession.begin_match(payload, payload["map"])
	expect(NetSession.match_inbox.is_empty(), "a new loading baseline supersedes earlier terrain patches")
	host.world.rules.phase = MatchRules.Phase.PLAYING
	for i in PredictedMatch.MAX_REPLAY:
		host.fixed_step()
	actor.position += Vector2(96.0, -128.0)
	actor.weapons.set_initial_inventory([WeaponType.PISTOL, WeaponType.GRENADE])
	var newest := host.packet({})
	NetSession._on_state(newest)
	var client: PvpMatchClient = preload("res://scenes/pvp_game.tscn").instantiate()
	tree.root.add_child(client)
	expect(NetSession.match_inbox.size() == 1 and client.phase == PvpMatchClient.Phase.ONLINE,
			"the loading inbox survives until the first network tick")
	client._presenter.advance(ActorStep.DT, ActorStep.DT, 0, 0)
	var shown := client._presenter.frame.focus
	var weapon := actor.weapons.cycle_instance(1)
	var old_aim := client._aim_direction()
	var window := client.get_window()
	var mouse := window.get_mouse_position() - window.get_visible_rect().size * 0.5
	var aim := LocalInputSource.aim_direction(actor.position, actor.facing_direction, client.terrain.map_size,
			client._presenter.camera.base_position, MatchController.CFG.cam_zoom, mouse)
	expect(client.controls.frozen and weapon != client.player.weapons.cycle_instance(1)
			and not aim.is_equal_approx(old_aim), "the incoming snapshot changes the input lock, equipment and aim origin")
	var wheel := InputEventMouseButton.new()
	wheel.button_index = MOUSE_BUTTON_WHEEL_DOWN
	wheel.pressed = true
	var wheel_switch := Settings.wheel_switch
	Settings.wheel_switch = true
	client._unhandled_input(wheel)
	Settings.wheel_switch = wheel_switch
	var sent: Array = []
	client.input_sampled.connect(func(packet: Array) -> void: sent.append(packet), CONNECT_ONE_SHOT)
	client._physics_process(ActorStep.DT)
	var input: Array = sent[0]
	var actions: Array = input[InputBuffer.PACKET_ACTIONS]
	expect(not client.controls.frozen and actions.size() == 1 and actions[0][InputBuffer.ACTION_WINST] == weapon,
			"the same fixed step unlocks input and binds the queued wheel to the restored inventory")
	expect(input[InputBuffer.PACKET_FRAMES].back()[InputBuffer.FRAME_AIM].is_equal_approx(aim),
			"the outgoing aim uses the corrected player position")
	client._presenter.advance(0.000001, 0.000001, 0, 0)
	var from_anchor := ToroidalGrid.toroidal_delta_px(newest.checkpoint.players[1][Actor.POS], client.player.position, terrain.map_size)
	expect(ToroidalGrid.toroidal_delta_px(shown + from_anchor, client._presenter.frame.focus, terrain.map_size).length() < 0.05,
			"an authority ahead of prediction blends from the position already shown")
	await tree.physics_frame
	await tree.process_frame
	# process_frame 在 _process() 前发出，再等一次信号让画面更新完成。
	await tree.process_frame
	expect(client.session.latest_authority == newest and client._presenter.frame.actors.size() == 2,
			"the inbox is consumed by the fixed-step driver and both actors reach the view")
	var stand: Node2D = client._view._canvas.lamps._supports[terrain.sub_index(support)]
	expect(not stand.visible, "a client joining on a fresh baseline sees the broken lamp support")
	var world := client.session.world
	host.world.rules.round_number += 1
	host.world.rules.phase = MatchRules.Phase.WAITING
	terrain.reset()
	var next_round := _baseline(host)
	NetSession._on_event(1, NetEvent.Kind.ROUND, {"sub_hp": next_round["sub_hp"], "frame": next_round["frame"]})
	client._physics_process(ActorStep.DT)
	expect(client.session.world == world and client.session.latest_authority == next_round["frame"]
			and client.terrain.get_modified().is_empty() and client.controls.frozen,
			"the round baseline resets terrain and input on the mounted match")
	client._process(ActorStep.DT)
	expect(stand.visible, "the next round restores the street lamp with its support")
	client.free()
	NetSession.close()
	host.world.close()

func _live_after_down(tree: SceneTree) -> void:
	var host := _beta()
	var payload := _baseline(host)
	PvpSession.begin_match(payload, payload.map)
	var client: PvpMatchClient = preload("res://scenes/pvp_game.tscn").instantiate()
	tree.root.add_child(client)
	client.set_process(false)
	client.set_physics_process(false)
	client._process(ActorStep.DT)
	client.player.force_down()
	client.session.predict(Neutral)
	host.world.players[1].force_down()
	var terrain := host.world.terrain
	var before := terrain.version
	terrain.apply_at(before, {_wall(host.world.spec.map): 0})
	host.fixed_step()
	var packet := host.packet({})
	NetSession._on_state(packet)
	client._physics_process(ActorStep.DT)
	client._process(ActorStep.DT)
	expect(not client._presenter.frame.downed and client.session.ruling.facts.stats[1].deaths == 0,
			"a STATE awaiting terrain changes neither the confirmed pose nor the death count")
	NetSession._on_event(1, NetEvent.Kind.TERRAIN, {"version": terrain.version, "cells": terrain.changes_since(before)})
	client._physics_process(ActorStep.DT)
	client._process(ActorStep.DT)
	var tick := client.world.tick
	host.fixed_step()
	NetSession._on_state(host.packet({}))
	client._physics_process(ActorStep.DT)
	client._process(ActorStep.DT)
	expect(client.world.tick > tick and client.session.latest_authority.checkpoint.tick == host.world.tick
			and client._view.post._mat.get_shader_parameter("desat") == 1.0,
			"multiplayer keeps drawing the current match after a confirmed death")
	client._install_baseline(_baseline(host))
	client._process(ActorStep.DT)
	expect(client._presenter.frame.downed and client._presenter.sounds.is_empty(),
			"a new baseline starts from the current corpse without replaying the death")
	client.free()
	NetSession.close()
	host.world.close()
