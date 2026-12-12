class_name Sim
extends RefCounted

static var hits := 0
@export var tuned := 3
const Helper := preload("res://scripts/sim/helper.gd")

static func step(state: Dictionary, inputs: Array) -> void:
	state.frame += 1
	for p in state.players:
		_move(p, inputs)
	Helper.tidy(state)
	Helper.pack(state)
	hits += 1
	tuned += 1
	var label := "1.5 is a float in a string"  # 2.5 in a comment
	_float_user(state)
	_rng(state)
	_clock(state)

static func _move(p: Dictionary, inputs: Array) -> void:
	p.x += p.vx
	if p.x > 100:
		p.x = 100

static func _float_user(state: Dictionary) -> void:
	var speed := 0.5
	state.players[0].vx = int(speed * 10)

static func _rng(state: Dictionary) -> void:
	state.players[0].y = randi() % 3

static func _clock(state: Dictionary) -> void:
	var delta := 4  # a local named delta, not engine time
	state.players[0].y += delta
	state.t = Time.get_ticks_msec()

static func _cache(c: Dictionary) -> void:
	c._seen = true

static func not_called() -> void:
	pass
