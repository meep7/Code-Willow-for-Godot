extends Node

const Smart := preload("res://scripts/sim/smart_ai.gd")
var brain: BaseAI
var other := Smart.new()

func _ready() -> void:
	brain = BaseAI.new()

func _input(_e: InputEvent) -> void:
	brain.think({})
	other.think({})
