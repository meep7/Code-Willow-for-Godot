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
##   dump(ctx)               -> Variant (canonical full state, for `dump`)
##   random_input(rng, i)    -> int  (a plausible input for player i)
##   read_replay(path)       -> Dictionary {setup, inputs} from the game's own replay files

const NAME := "Purgatory"
const CHAR_DIR := "res://data/characters/%s.json"
const STAGE_DIR := "res://data/stages/%s.json"

## Player fields the bench's `at` command shows by default.
const FOCUS_KEYS := ["action", "action_tick", "move", "lg_move", "queued", "form", "grounded", "hitlag", "hitstun", "stocks", "damage", "x", "y"]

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


## What's wrong with a setup before it is played ("" when nothing): a misspelt name would otherwise stop the bench
## with an engine error partway through a hunt.
func setup_problem(m: Dictionary) -> String:
	for k in ["p1", "p2"]:
		if not FileAccess.file_exists(CHAR_DIR % m[k]):
			return "No character called '%s'. Characters: %s." % [m[k], ", ".join(characters())]
	if not FileAccess.file_exists(STAGE_DIR % m.stage):
		var st: Array = []
		var d := DirAccess.open("res://data/stages")
		if d:
			for f in d.get_files():
				if f.ends_with(".json"):
					st.append(f.get_basename())
		return "No stage called '%s'. Stages: %s." % [m.stage, ", ".join(st)]
	return ""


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


## Sim.dump: canonical deep copy of the whole state with every Dictionary's keys sorted at all depths, so dumps from
## two runs can be compared field by field.
func dump(ctx: Dictionary) -> Variant:
	return _sim.dump(ctx.state)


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


## A player driven by the game's own CPU (scripts/ai/simple_ai.gd), or null if the game has none.
## CPU matches reach what random keys rarely do: kills, stock losses and form changes.
func cpu(seed_v: int, skill: float) -> Object:
	if not ResourceLoader.exists("res://scripts/ai/simple_ai.gd"):
		return null
	var s: GDScript = load("res://scripts/ai/simple_ai.gd")
	return s.new(seed_v, skill)


func cpu_input(drv: Object, ctx: Dictionary, me: int) -> int:
	return int(drv.think(ctx.state, me, ctx.chars, ctx.stage))


## Readable names for enum fields in `at` output.
func value_name(key: String, v: Variant) -> Variant:
	if key == "action":
		var names: Array = _sim.Act.keys()
		return names[int(v)] if int(v) >= 0 and int(v) < names.size() else v
	if key == "form":
		return ["neutral", "hellish", "heavenly"][int(v)] if int(v) >= 0 and int(v) < 3 else v
	return v


## The move each player is doing right now ("" when none), for move coverage.
## Any action can carry a move (throws run while holding), and every action change clears it.
func moves_now(ctx: Dictionary) -> Array:
	var out: Array = []
	for p in ctx.state.players:
		out.append(str(p.move))
	return out


## Every move a character has, in any form.
func move_names(ctx: Dictionary, i: int) -> Array:
	var c: Dictionary = ctx.chars[i]
	var names: Dictionary = {}
	for m in c.get("moves", {}):
		names[m] = true
	for f in c.get("forms", {}).values():
		if f is Dictionary and f.get("moves") is Dictionary:
			for m in f.moves:
				names[m] = true
	return names.keys()


## Stocks each player has lost so far.
func stocks_lost(ctx: Dictionary) -> Array:
	var out: Array = []
	for p in ctx.state.players:
		out.append(int(ctx.stage.get("stocks", 0)) - int(p.stocks))
	return out


## What the bench's `data` command checks, without playing. Rule paths: words are keys, "*" is every key,
## "[]" after a word is every item of that Array.
##   decimals: flag any number with a decimal part (the text says why it matters)
##   required: Dictionaries at `at` (optionally only those whose keys match `when`) must have every key in `keys`
##   refs:     the name at `at` must be a key of the nearest enclosing `in` Dictionary (null or "" means none)
## `name` (optional) is what the report calls the place, so rules for a character and its forms read as one.
func data_rules() -> Dictionary:
	var hb := {"rect": ["start", "end", "x", "y", "w", "h"], "circle": ["start", "end", "x", "y", "r"], "blade": ["start", "end", "px", "py", "w", "tips"]}
	var required: Array = []
	for where in ["moves.*", "forms.*.moves.*"]:
		required.append({"at": where + ".hitboxes[]", "name": "A hitbox", "keys": ["shape", "damage", "base_kb", "kb_growth", "kx", "ky", "hitstun_div"]})
		for shape in hb:
			required.append({"at": where + ".hitboxes[]", "name": "A %s hitbox" % shape, "when": {"shape": shape}, "keys": hb[shape]})
	for where in ["projectiles.*", "forms.*.projectiles.*"]:
		required.append({"at": where + ".hit", "name": "A projectile's hit", "keys": ["shape"],
			"why": "the sim reads the hit's shape when a projectile meets a shield, which crashed on a blocking Clarity"})
	return {
		"files": ["res://data/characters/*.json", "res://data/stages/*.json"],
		"decimals": "DataLoader._intify turns every number into an integer, so the decimal part is lost",
		"required": required,
		"refs": [{"at": "moves.*.combo_next", "name": "combo_next", "in": "moves"}, {"at": "forms.*.moves.*.combo_next", "name": "combo_next", "in": "moves"}],
	}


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


# --- look: pictures of recordings (willow look) -------------------------------------------------------------------
# The runner (cli/willow_look.gd) stays generic: these hooks are the only place that knows how Purgatory shows a match.

const LOOK_TICK_RATE := 60   # sim ticks per second: checkpoint rules in seconds are turned into ticks with this


## Files and folders whose change can change a picture. The game state itself is covered separately (by the
## recording's own hash at the checkpoint), so together they say when an approved picture is still current.
func look_inputs() -> Dictionary:
	return {"include": ["res://scripts", "res://scenes", "res://art", "res://data", "res://project.godot"],
		"exclude": ["res://scripts/arcade", "res://data/types"]}


## Events this tick, for checkpoint rules ("on": [...]). `memo` is the runner's per-recording scratch Dictionary.
## hit: a player was just hit (hitstun starts); ko: a stock was lost; form: a player changed form.
func look_events(ctx: Dictionary, memo: Dictionary) -> Array:
	var out: Array = []
	var ps: Array = ctx.state.players
	for i in ps.size():
		var p: Dictionary = ps[i]
		var key := "p%d" % i
		var now := [int(p.get("hitstun", 0)) > 0, int(p.get("stocks", 0)), int(p.get("form", 0))]
		if memo.has(key):
			var was: Array = memo[key]
			if now[0] and not was[0]:
				out.append("hit")
			if now[1] < was[1]:
				out.append("ko")
			if now[2] != was[2]:
				out.append("form")
		memo[key] = now
	return out


## Opens the game's own replay viewer on a recording. Returns the scene (already in the tree) or null.
## The recording is written as one of the game's replay files, so the picture is exactly what a player watching
## that replay would see.
func look_open(tree: SceneTree, rec: Dictionary) -> Node:
	var s: Dictionary = rec.setup
	var replay := {"version": 1, "p1": str(s.p1), "p2": str(s.p2), "stage": str(s.stage), "stocks": int(s.get("stocks", -1)),
		"created": str(rec.get("created", "")), "winner": -1, "ticks": int(rec.get("ticks", 0)), "note": "willow look",
		"runs": rec.runs, "checks": {}}
	var path := "user://willow_look_replay_%d.json" % OS.get_process_id()   # one per process: jobs run side by side
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return null
	f.store_string(JSON.stringify(replay))
	f.close()
	var gs: GDScript = load("res://scripts/game_session.gd")   # static settings the game scene reads in _ready
	if gs == null:
		return null
	gs.training = false
	gs.battle_sim = false
	gs.replay_path = path
	var packed: PackedScene = load("res://scenes/game.tscn")
	var scene := packed.instantiate()
	tree.root.add_child(scene)
	return scene


## The sim tick the scene is showing.
func look_tick(scene: Node) -> int:
	return int(scene.peer_a.current_frame)


## Runs the sim alone (no drawing, no views) up to tick `t`, then holds it there. Forward from where it is when it
## can; the game's own _seek restarts the match (and rebuilds the views), so that is only for going back.
func look_seek(scene: Node, t: int) -> void:
	if t < int(scene.peer_a.current_frame):
		scene._seek(t)
	else:
		while int(scene.peer_a.current_frame) < t and int(scene.peer_a.current_frame) < scene.play.length():
			scene._play_tick()
	# a fresh look from here, as the game's own _start gives one: the camera jumps to its target instead of easing from
	# wherever an earlier checkpoint left it, and the input history starts empty. Every picture then depends only on its
	# own stretch of the replay, not on which other checkpoints were drawn before it.
	scene.cam_snap = true
	scene.cam_snap_view = true
	scene.hist = [[], []]
	scene.paused = true


## Puts a game state the runner made itself (snapshot() of a ctx at tick `t`) straight into a freshly opened scene:
## no re-simulating. The rollback object is told every input before `t` is settled, so it carries on from there.
func look_jump(scene: Node, snap: Variant, t: int) -> void:
	var rb = scene.peer_a
	rb.state = (snap as Dictionary).duplicate(true)
	rb.current_frame = t
	rb.saved_states.clear()
	for p in rb.num_players:
		rb.confirmed[p] = {}
		rb.used[p] = {}
		rb.confirmed_upto[p] = t - 1
	scene.cam_snap = true
	scene.cam_snap_view = true
	scene.paused = true


## Lets the replay play on (one tick per frame) or holds it.
func look_play(scene: Node, on: bool) -> void:
	scene.paused = not on
	scene.sim_speed = 1


func look_close(scene: Node) -> void:
	if is_instance_valid(scene):
		scene.get_parent().remove_child(scene)
		scene.free()
