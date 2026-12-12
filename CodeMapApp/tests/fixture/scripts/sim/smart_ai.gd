extends "res://scripts/sim/base_ai.gd"

func think(state: Dictionary) -> int:
	return super(state) + _pick(state)
