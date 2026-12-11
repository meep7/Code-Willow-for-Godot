extends RefCounted
## Willow bench adapter for Purgatory: the only file that knows how Purgatory's sim is called.
## A bench for another deterministic game copies this file and changes these few functions.
##
## Every function receives and returns plain data, so the bench itself stays generic:
##   setup(match)            -> ctx  (fresh state, characters, stage for one match)
##   step(ctx, inputs)               (one sim tick)
##   checksum(ctx)           -> int  (the game's own state hash)
##   snapshot(ctx) / restore(ctx, snap)  (what rollback saves and loads)
##   state(ctx)              -> Dictionary (for showing which keys differ)
##   random_input(rng, i)    -> int  (a plausible input for player i)
##   read_replay(path)       -> Dictionary {setup, inputs} from the game's own replay files

const NAME := "Purgatory"
const CHAR_DIR := "res://data/characters/%s.json"
const STAGE_DIR := "res://data/stages/%s.json"

var _sim: GDScript
var _loader: GDScript
var _inp: GDScript


func _init() -> void:
	_sim = load("res://scripts/sim/sim.gd")
	_loader = load("res://scripts/sim/data_loader.gd")
	_inp = load("res://scripts/sim/inp.gd")


func available() -> String:
	if _sim == null or _loader == null or _inp == null:
		return "Run the bench with --path pointing at Purgatory's project folder (scripts/sim/sim.gd was not found)."
	return ""


func default_setup() -> Dictionary:
	return {"p1": "alex", "p2": "shrike", "stage": "flat", "stocks": 999}


func characters() -> Array:
	var out: Array = []
	var d := DirAccess.open("res://data/characters")
	if d:
		for f in d.get_files():
			if f.ends_with(".json"):
				out.append(f.get_basename())
	return out


## setup: {"p1", "p2", "stage", "stocks" (-1 = the stage's own)}. `share` reuses another ctx's character
## and stage Dictionaries (with whatever the sim cached in them) instead of loading fresh copies.
func setup(m: Dictionary, share: Dictionary = {}) -> Dictionary:
	var chars: Array
	var stage: Dictionary
	if share.is_empty():
		chars = [_loader.load_json(CHAR_DIR % m.p1), _loader.load_json(CHAR_DIR % m.p2)]
		stage = _loader.load_json(STAGE_DIR % m.stage)
		if int(m.get("stocks", -1)) >= 0:
			stage["stocks"] = int(m.stocks)
	else:
		chars = share.chars
		stage = share.stage
	return {"chars": chars, "stage": stage, "state": _sim.new_state(chars, stage)}


func step(ctx: Dictionary, inputs: Array) -> void:
	_sim.step(ctx.state, inputs, ctx.chars, ctx.stage)


func checksum(ctx: Dictionary) -> int:
	return int(_sim.checksum(ctx.state))


func finished(ctx: Dictionary) -> bool:
	return int(_sim.winner(ctx.state)) != -1


## Purgatory's rollback (scripts/net/rollback.gd) saves state.duplicate(true) and nothing else.
func snapshot(ctx: Dictionary) -> Variant:
	return ctx.state.duplicate(true)


func restore(ctx: Dictionary, snap: Variant) -> void:
	ctx.state = (snap as Dictionary).duplicate(true)


func state(ctx: Dictionary) -> Dictionary:
	return ctx.state


## Same mix of keys as Purgatory's own rollback test, so recordings exercise moves, shields, grabs and lanes.
func random_input(rng: RandomNumberGenerator, _player: int) -> int:
	var I = _inp
	var v := 0
	var r := rng.randi_range(0, 3)
	if r == 0:
		v |= I.LEFT
	elif r == 1:
		v |= I.RIGHT
	for pair in [[5, I.JUMP], [6, I.SPRINT], [9, I.CRAWL], [12, I.SHIELD], [40, I.ROLL], [25, I.GRAB],
			[20, I.TECH], [60, I.TAUNT], [25, I.DUCK], [30, I.STEP_NEAR], [30, I.STEP_FAR], [40, I.BLOCK]]:
		if rng.randi_range(0, pair[0]) == 0:
			v |= pair[1]
	if rng.randi_range(0, 3) == 0:
		v |= [I.ATK_UP, I.ATK_DOWN, I.ATK_LEFT, I.ATK_RIGHT][rng.randi_range(0, 3)]
	return v


## Reads one of Purgatory's own replay files (user://replays/*.json): inputs per tick plus its checksums.
func read_replay(path: String) -> Dictionary:
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(path))
	if not (parsed is Dictionary) or not parsed.has("runs"):
		return {}
	var a: Array = []
	var b: Array = []
	for run in parsed.runs:
		for k in int(run[0]):
			a.append(int(run[1]))
			b.append(int(run[2]))
	var checks := {}
	for k in parsed.get("checks", {}):
		checks[int(k)] = str(parsed.checks[k])
	return {"setup": {"p1": str(parsed.p1), "p2": str(parsed.p2), "stage": str(parsed.get("stage", "flat")), "stocks": int(parsed.get("stocks", -1))},
		"inputs": [a, b], "checks": checks, "created": str(parsed.get("created", "")), "note": str(parsed.get("note", ""))}
