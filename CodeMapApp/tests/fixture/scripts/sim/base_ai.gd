class_name BaseAI
extends RefCounted

func think(state: Dictionary) -> int:
	return _pick(state)

func _pick(_state: Dictionary) -> int:
	return 0
