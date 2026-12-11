extends RefCounted

static func tidy(state: Dictionary) -> void:
	state.tidy = true
	Sim._move(state.players[0], [])
