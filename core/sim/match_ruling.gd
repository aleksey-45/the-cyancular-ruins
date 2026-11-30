class_name MatchRuling
extends RefCounted

const Actor := preload("res://core/sim/player_state_schema.gd")
const Rule := MatchRules.State

var facts: Dictionary
var last_attackers := {}
var round_timer: float
var match_time: float

func _init(state: Dictionary) -> void:
	var rules: Array = state.rules
	var phase: int = rules[Rule.PHASE]
	var lives := {}
	for id: int in state.players:
		var row: Array = state.players[id]
		lives[id] = life_state(row)
		if row[Actor.DOWNED]:
			last_attackers[id] = row[Actor.LAST_ATTACKER]
	var stats := {}
	for id: int in state.stats:
		var row: Dictionary = state.stats[id]
		var seat := {"deaths": row.deaths, "left": row.left}
		if phase == MatchRules.Phase.MATCH_OVER:
			seat.merge({"kills": row.kills, "assists": row.assists, "dealt": row.dealt,
				"taken": row.taken, "acs": ScoreRules.acs(row)})
		stats[id] = seat
	facts = {"phase": phase, "round": rules[Rule.NUMBER], "scores": rules[Rule.SCORES],
		"rounds_won": rules[Rule.WINS], "round_winner": rules[Rule.ROUND_WINNER],
		"match_winner": rules[Rule.WINNER], "lives": lives, "stats": stats}
	round_timer = rules[Rule.TIMER]
	match_time = rules[Rule.MATCH_TIME]

static func life_state(row: Array) -> Vector2i:
	return Vector2i(row[Actor.LIFE], int(row[Actor.DOWNED]))
