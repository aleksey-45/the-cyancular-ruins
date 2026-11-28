class_name MatchFrame
extends RefCounted

const CFG: PlayerConfig = preload("res://core/config/player_config.tres")


class Pose:
	var sampled_at: float
	var id: int
	var remote: bool
	var anchor: Vector2
	var scale := Vector2.ONE * CFG.body_scale
	# 有 SpriteFrames 时，WorldView 使用该敌人类型的动画资源。未设置时使用玩家的共享动画。
	var frames: SpriteFrames
	var state: int
	var facing := 1
	var downed: bool
	var haste: bool
	var rewind: bool
	var elite: bool
	var black_bird: bool
	var air_speed := 0.0
	var hit_left := 0.0
	var lunge_age := 0.0
	var hue := 0.0
	var weapon := 0
	var aim := Transform2D.IDENTITY
	var reload_left := 0.0
	var bow_draw := -1.0
	var name := ""
	var team: int
	var health := -1.0

	func _init(at: float) -> void:
		sampled_at = at

	func name_color(mode: String) -> Color:
		if mode == WorldSpec.ROYALE:
			var base := UiDesign.C_TEAM_A
			return Color.from_hsv(fposmod(base.h + hue, 1.0), base.s, base.v)
		return UiDesign.C_TEAM_A if team == 1 else UiDesign.C_TEAM_B

class Clock:
	var balance: float
	var cap: float
	var allowance: int
	var borrowed: bool
	var long_turns: float
	var loan_depth: float
	var rewind: bool
	var haste: bool

var tick := 0
var now := 0.0
var day_minute := Daylight.minute_at(0.0)
var mode := WorldSpec.SOLO
var focus: Vector2
var actors: Array[Pose] = []
# 掉落物按类型、显示位置和可拾取状态记录。弹丸按 ID、类型、显示位置和旋转角度记录。
var pickups: Array[Array] = []
var projectiles: Array[Array] = []
# 每条光束取自对应模拟帧，保存路径和本帧透明度。
var beams: Array[Array] = []
var aim_guide := PackedVector2Array()
var health: int
var max_health: int
var oxygen: int
var max_oxygen: int
var downed: bool
var kills := 0
# 武器栏使用 WeaponInventory.layout() 的返回值。剩余弹药和弹匣容量另存为字段。
var inventory := PackedInt32Array()
var ammo := -1
var magazine := 0
var drop_progress: float
var clock: Clock
var trajectories: bool
var radar_players: bool

func begin(at: float, local_at: Vector2) -> void:
	now = at
	focus = local_at
	actors.clear()
	pickups.clear()
	projectiles.clear()
	beams.clear()
