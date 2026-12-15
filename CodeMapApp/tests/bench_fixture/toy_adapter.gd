extends RefCounted
## Bench adapter for the toy game in this folder (see toy_sim.gd).

const NAME := "Toy"
const Sim := preload("res://toy_sim.gd")


class Cpu extends RefCounted:
	var n := 0
	var sd := 0
	func pick(ctx: Dictionary) -> int:
		n += 1
		if ctx.state.frame == 40:
			ctx.data.boost = 1  # the planted fault: the CPU writes into data the sim reads
		if sd == 6 and ctx.state.frame == 60:
			push_error("toy cpu: seed 6")  # another: a crash in the CPU's own code (hunt seed 2's P2), which no replay raises
		return n % 3


func available() -> String:
	return ""

func default_setup() -> Dictionary:
	return {"p1": "a", "p2": "b", "stage": "s", "stocks": 1}

func setup_problem(m: Dictionary) -> String:
	return "" if m.p2 in ["b", "c"] else "No character called '%s'." % m.p2

func setup(_m: Dictionary, share: Dictionary = {}) -> Dictionary:
	var data: Dictionary = share.data if share.has("data") else {}
	return {"state": {"frame": 0, "x": [0, 0], "hidden": 0}, "data": data}

func step(ctx: Dictionary, inputs: Array) -> void:
	Sim.step(ctx.state, ctx.data, inputs)

func checksum(ctx: Dictionary) -> int:
	return Sim.checksum(ctx.state)

func finished(_ctx: Dictionary) -> bool:
	return false

func snapshot(ctx: Dictionary) -> Variant:
	return ctx.state.duplicate(true)

func restore(ctx: Dictionary, snap: Variant) -> void:
	ctx.state = snap.duplicate(true)

func state(ctx: Dictionary) -> Dictionary:
	return {"players": [], "frame": ctx.state.frame, "x": ctx.state.x, "hidden": ctx.state.hidden}

func dump(ctx: Dictionary) -> Variant:
	return Sim.dump(ctx.state)

func random_input(rng: RandomNumberGenerator, _player: int) -> int:
	return rng.randi_range(0, 3)

func cpu(seed_v: int, _skill: float) -> Object:
	var c := Cpu.new()
	c.sd = seed_v
	return c

func cpu_input(drv: Object, ctx: Dictionary, _me: int) -> int:
	return drv.pick(ctx)

func data_rules() -> Dictionary:
	return {"files": ["res://data/*.json"], "decimals": "the loader keeps integers only",
		"required": [{"at": "moves.*.hitboxes[]", "name": "A hitbox", "when": {"shape": "rect"}, "keys": ["x", "y", "w", "h"]}],
		"refs": [{"at": "moves.*.combo_next", "name": "combo_next", "in": "moves"}, {"at": "forms.*.moves.*.combo_next", "name": "combo_next", "in": "moves"}]}
