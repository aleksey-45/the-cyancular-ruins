class_name PvpMatchClient
extends MatchController

const PhaseRule := MatchRules.Phase
const Actor := preload("res://core/sim/player_state_schema.gd")
enum Phase { LOADING, ONLINE, RECONNECTING, OFFLINE }
var phase := Phase.LOADING
signal input_sampled(packet: Array)
var session: PredictedMatch
var _baseline: Dictionary
var _pause_open := false

func _enter_tree() -> void:
	_baseline = PvpSession.baseline
	PvpSession.baseline = {}
	session = PredictedMatch.new(_baseline, NetBus.ping_ms)
	_bind(session.world, session.role)
	session.sampled.connect(_accept_sample)

func _ready() -> void:
	_mount_session(Settings.pvp_show_minimap)
	_view.pause.toggled.connect(_set_pause)
	_view.pvp_hud.return_requested.connect(NetSession.return_to_room)
	NetBus.ping_updated.connect(_view.pvp_hud.set_ping)
	input_sampled.connect(NetBus.send_input)
	NetSession.match_baseline.connect(_install_baseline)
	NetSession.room_changed.connect(_room_changed)
	NetSession.connection_lost.connect(_begin_reconnect)
	NetSession.room_closed.connect(_room_closed)
	_baseline_ready(_baseline)
	_baseline = {}

func _baseline_ready(data: Dictionary) -> void:
	var names: Dictionary = data.get("names", _presenter.names if _presenter else {})
	var hues: Dictionary = data.get("hues", _presenter.hues if _presenter else {})
	_start_presentation(session.current)
	_confirm_downs(session.current.players)
	_presenter.grace = session.latest_authority.grace
	_presenter.names = names
	_presenter.hues = hues
	_view.pvp_hud.show_connected(NetBus.ping_ms)
	phase = Phase.ONLINE
	_refresh_input_lock()
	NetBus.send_event(NetEvent.Kind.READY, session.latest_authority["checkpoint"]["rules"][MatchRules.State.NUMBER])

func _install_baseline(data: Dictionary) -> void:
	session.install(data, NetBus.ping_ms)
	_baseline_ready(data)

func _room_changed(room: Dictionary) -> void:
	if not room.in_match:
		phase = Phase.OFFLINE
		SceneTransition.change(get_tree(), "res://scenes/mp_lobby.tscn")

func _room_closed(_reason: String) -> void:
	phase = Phase.OFFLINE
	SceneTransition.change(get_tree(), "res://scenes/main_menu.tscn")

func _physics_process(delta: float) -> void:
	for message: Array in NetSession.take_match_inbox():
		match message[0]:
			NetSession.MatchMessage.ROUND:
				_install_baseline(message[1])
			NetSession.MatchMessage.TERRAIN:
				session.receive_terrain(message[1])
			NetSession.MatchMessage.STATE:
				var state: Dictionary = message[1]
				session.receive_state(state)
				_confirm_downs(state.checkpoint.players)
				_presenter.grace = state.grace
	if phase == Phase.ONLINE:
		var started := PerformanceStats.begin()
		session.reconcile(NetBus.ping_ms)
		_refresh_input_lock()
		input_sampled.emit(session.predict(_sample_input(delta)))
		PerformanceStats.end(PerformanceStats.CLIENT_TICK, started)

func _confirm_downs(players: Dictionary) -> void:
	for id: int in players:
		var row: Array = players[id]
		if row[Actor.DOWNED]:
			_presenter.confirm_down(id, row[Actor.LIFE])

func _process(delta: float) -> void:
	var started := PerformanceStats.begin()
	_present(delta if phase == Phase.ONLINE else 0.0, delta)
	PerformanceStats.end(PerformanceStats.CLIENT_PRESENT, started)

func _round_phase() -> int:
	return session.latest_authority["checkpoint"]["rules"][MatchRules.State.PHASE]

func _leave_match() -> void:
	NetSession.disconnect_client()
	super()

func _refresh_input_lock() -> void:
	controls.frozen = phase != Phase.ONLINE or _pause_open or _round_phase() != PhaseRule.PLAYING

func _set_pause(open: bool) -> void:
	_pause_open = open
	_refresh_input_lock()

func _unhandled_input(event: InputEvent) -> void:
	super(event)
	if event is InputEventKey and event.pressed and not event.echo and event.physical_keycode == KEY_K \
			and phase == Phase.ONLINE and _round_phase() != PhaseRule.MATCH_OVER:
		NetBus.send_event(NetEvent.Kind.SUICIDE)

func _begin_reconnect() -> void:
	if phase != Phase.ONLINE:
		return
	phase = Phase.RECONNECTING
	_refresh_input_lock()
	_view.pvp_hud.set_status("正在重连…")
	var error := await NetSession.rejoin_room()
	if not error.is_empty() and phase == Phase.RECONNECTING and is_inside_tree():
		_go_offline(error)

func _go_offline(message: String) -> void:
	phase = Phase.OFFLINE
	_refresh_input_lock()
	_view.pvp_hud.set_status(message)

func _exit_tree() -> void:
	if phase == Phase.RECONNECTING:
		NetSession.disconnect_client()
	super()
