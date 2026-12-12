extends SceneTree
## Checks the scanner against tests/fixture, a tiny game with one example of each thing it should
## (and should not) flag. Run from CodeMapApp:
##   godot --headless --path . --script res://tests/scan_test.gd
## Prints each check and ends with PASS or FAIL (exit code 1 on a failure).

const Scan := preload("res://scan.gd")

var failed := 0


func _init() -> void:
	var dir := ProjectSettings.globalize_path("res://tests/fixture")
	var r: Dictionary = Scan.new().scan(dir)
	var flags: Array = r.flags
	var g: Dictionary = r.graph

	_check("finds the float in _float_user", _has(flags, "float", "_float_user"))
	_check("ignores floats inside strings and comments", not _has(flags, "float", "step"))
	_check("finds randi() in _rng", _has(flags, "random", "_rng"))
	var time_flag := _flag(flags, "time", "_clock")
	_check("finds Time. in _clock", not time_flag.is_empty())
	_check("ignores a local variable named delta", str(time_flag.get("detail", "")) == "Time.")
	var gv := _flag(flags, "globalvar", "step")
	_check("finds writes to a static var and an @export var", "hits" in str(gv.get("detail", "")) and "tuned" in str(gv.get("detail", "")))
	_check("finds sim state written by the view", _has(flags, "outside", "_draw_hud"))
	_check("finds a write to character data", _has(flags, "constdata", "_cache"))
	_check("finds two files that call each other through a preload alias", flags.any(func(f): return f.kind == "cycle" and "helper.gd" in str(f.file) + str(f.detail)))

	_check("follows a call through a preload alias", _edge(g, "scripts/sim/sim.gd:step", "scripts/sim/helper.gd:tidy"))
	_check("follows a call on a typed variable", _edge(g, "scripts/ui/menu.gd:_input", "scripts/sim/base_ai.gd:think"))
	_check("follows a call on a variable made with Alias.new()", _edge(g, "scripts/ui/menu.gd:_input", "scripts/sim/smart_ai.gd:think"))
	_check("follows super() to the parent's function", _edge(g, "scripts/sim/smart_ai.gd:think", "scripts/sim/base_ai.gd:think"))
	_check("follows a call to an inherited function", _edge(g, "scripts/sim/smart_ai.gd:think", "scripts/sim/base_ai.gd:_pick"))
	_check("marks code called from the sim's step as every tick", int(g.nodes["scripts/sim/helper.gd:tidy"].h) == 3)
	_check("marks code called from _input as every frame", int(g.nodes["scripts/sim/base_ai.gd:think"].h) == 2)
	_check("marks unused code as other", int(g.nodes["scripts/sim/sim.gd:not_called"].h) == 1)

	_check("follows a call to an autoload", _edge(g, "scripts/ui/view.gd:_on_button", "scripts/events.gd:fire"))
	_check("follows #@calls hints", _edge(g, "scripts/ui/view.gd:_later", "scripts/ui/view.gd:_on_button") and _edge(g, "scripts/ui/view.gd:_later", "scripts/sim/helper.gd:open"))
	_check("names an inner class's function Class.name", g.nodes.has("scripts/sim/helper.gd:Box.open") and g.nodes.has("scripts/sim/helper.gd:open"))
	_check("follows a call on an inner-class variable", _edge(g, "scripts/sim/helper.gd:pack", "scripts/sim/helper.gd:Box.open"))
	_check("inside an inner class, its own functions come first", _edge(g, "scripts/sim/helper.gd:Box.open", "scripts/sim/helper.gd:Box._grow"))
	var mv: Dictionary = g.nodes["scripts/sim/sim.gd:_move"]
	_check("lists the state keys a sim function writes and reads", mv.get("w", []) == ["x"] and mv.get("r", []) == ["vx", "x"] and g.nodes["scripts/sim/sim.gd:_float_user"].get("w", []).has("vx"))
	_check("reads data_params from willow.cfg", _has(flags, "constdata", "_kit_cache") and _has(flags, "constdata", "_cache"))

	var ids := {}
	for f in flags:
		ids[f.id] = true
	_check("every flag has its own id", ids.size() == flags.size())

	# A flag that grows (one more float in the same function) is "worse", not "new" plus "fixed".
	var before: Dictionary = r.duplicate(true)
	for f in before.flags:
		if f.kind == "float":
			f.amount = int(f.amount) - 1
	var now: Dictionary = Scan.compare(r.duplicate(true), before)
	var fl := _flag(now.flags, "float", "_float_user")
	_check("a flag that grows is marked worse", str(fl.get("change", "")) == "worse")
	_check("nothing reads as new or fixed when only a flag grew", now.fixed.is_empty() and not now.flags.any(func(f): return f.change == "new"))

	print("\nRESULT: %s" % ("FAIL (%d)" % failed if failed > 0 else "PASS"))
	quit(1 if failed > 0 else 0)


func _check(what: String, ok: bool) -> void:
	print(("ok    " if ok else "FAIL  ") + what)
	if not ok:
		failed += 1


func _flag(flags: Array, kind: String, fn: String) -> Dictionary:
	for f in flags:
		if f.kind == kind and f.func == fn:
			return f
	return {}


func _has(flags: Array, kind: String, fn: String) -> bool:
	return not _flag(flags, kind, fn).is_empty()


func _edge(g: Dictionary, a: String, b: String) -> bool:
	return g.edges.has(a) and g.edges[a].has(b)
