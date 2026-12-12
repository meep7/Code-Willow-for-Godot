extends RefCounted

static func tidy(state: Dictionary) -> void:
	state.tidy = true
	Sim._move(state.players[0], [])

static func open() -> int:
	return 1

static func pack(state: Dictionary) -> void:
	var b := Box.new()
	b.open()
	state.box = b.size

static func _kit_cache(kit: Dictionary) -> void:
	kit._seen = true

class Box:
	var size := 2

	func open() -> void:
		_grow()

	func _grow() -> void:
		size += 1
