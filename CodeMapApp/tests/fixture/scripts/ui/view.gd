extends Node2D

var sim_state := {}
@onready var thing := 1

func _process(delta: float) -> void:
	position.x += 60.0 * delta
	_draw_hud()

func _draw_hud() -> void:
	sim_state.players[0].form = 2

func _on_button() -> void:
	thing = 2
	Events.fire("pressed")

func _later() -> void:
	call("_on_button")  #@calls _on_button, helper.open
