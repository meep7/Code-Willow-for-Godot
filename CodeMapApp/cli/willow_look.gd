extends SceneTree
## willow look: pictures of recordings, compared with approved ones.
##
## Run from the game's project folder (the `willow look` wrapper does this, under a virtual screen):
##   godot --rendering-driver opengl3 --path GAME --fixed-fps 60 --disable-vsync --script willow_look.gd -- [SET] [options]
##
## For each recording it picks checkpoints (every few seconds, on game events, at named ticks), runs the game to each
## one WITHOUT drawing (drawing is switched off with RenderingServer.render_loop_enabled), draws a couple of frames,
## saves the picture and compares it with the approved one. A checkpoint whose game state and drawing files are both
## unchanged since its picture was approved is not drawn at all.
##
## Commands (first word, optional):
##   (none) or a set name   draw and compare (sets come from look.json, default "pr")
##   --accept NAMES|all     make the last run's new pictures the approved ones (--reason TEXT)
##   --report               merge the results of parallel runs (--shard) and write the report page
##   --plan                 list the checkpoints that would be drawn, without drawing
## Options:
##   --profile NAME  --only GLOB  --every-s N  --on hit,ko  --at T1,T2  --max N  --all (draw even unchanged ones)
##   --shard I/N (this process does every Nth recording)  --tag NAME (names this process's results file)
##   --list (print the recordings the set picks)  --dir DIR (default res://tests/willow)
##   --out DIR (default the repo's willow_out/look)  --adapter FILE

const DEFAULTS := {
	"profiles": {
		"quick": {"size": [640, 360], "msaa": false, "draw_frames": 2},
		"review": {"size": [1280, 720], "msaa": true, "draw_frames": 2},
	},
	"default_profile": "quick",
	"checkpoints": {"every_s": 5, "on": ["hit", "ko", "form"], "at": [], "max": 12, "min_gap": 30, "first": 30},
	"compare": {"pixel_step": 12, "min_pixels": 60, "changed_share": 0.005},   # changed: min_pixels or more differ, or more than changed_share of them
	"mask": [],
	"skip_unchanged": true,
	"warmup_ticks": 60,
	"fresh_scene": true,   # a new scene for every checkpoint: slower, but no picture depends on another
	"confirm": 2,          # redraws of a picture that looks changed, to tell an unsteady view from a real change
	"sets": {"pr": {"replays": ["*"]}, "full": {"replays": ["*"], "profile": "review", "skip_unchanged": false}},
	"overrides": {},
}

const EVENT_LAG := 4       # a checkpoint for an event is this many ticks after it, so the hit spark or KO is on screen

var A                      # the game adapter
var cfg := {}              # settings after defaults, look.json, the set and the command line
var opts := {}
var names: Array = []
var dir := "res://tests/willow"
var out_dir := ""
var results: Array = []    # one entry per checkpoint
var visual_fp := ""        # hash of every file that can change a picture, plus the drawing settings


func _initialize() -> void:
	_parse_args()
	var here: String = get_script().resource_path.get_base_dir()
	var script = load(opts.get("adapter", here.get_base_dir().path_join("bench/purgatory_adapter.gd")))
	if script == null:
		_fail("cannot load the adapter")
		return
	A = script.new()
	if not A.has_method("look_open"):
		_fail("the adapter has no look_* hooks, so this game can't be drawn yet")
		return
	dir = opts.get("dir", dir)
	out_dir = opts.get("out", ProjectSettings.globalize_path("res://").path_join("../willow_out/look").simplify_path())
	DirAccess.make_dir_recursive_absolute(out_dir)
	cfg = _settings()
	if opts.has("list"):
		_list()
		quit(0)
	elif opts.has("accept"):
		_accept()
		quit(0)
	elif opts.has("report"):
		quit(_report())
	else:
		_run()   # a coroutine: it quits when done


# --- settings ------------------------------------------------------------------------------------------------------

func _parse_args() -> void:
	var args := OS.get_cmdline_user_args()
	var i := 0
	while i < args.size():
		var a: String = args[i]
		if a.begins_with("--"):
			var key := a.substr(2)
			if i + 1 < args.size() and not args[i + 1].begins_with("--"):
				opts[key] = args[i + 1]
				i += 1
			else:
				opts[key] = "1"
		else:
			names.append(a)
		i += 1


## Defaults, then the game's look.json, then the chosen set, then the profile, then the command line.
func _settings() -> Dictionary:
	var c: Dictionary = DEFAULTS.duplicate(true)
	var path := ProjectSettings.globalize_path(dir.path_join("look.json"))
	if FileAccess.file_exists(path):
		var j = JSON.parse_string(FileAccess.get_file_as_string(path))
		if j is Dictionary:
			c = _merge(c, j)
		else:
			printerr("willow look: %s is not valid JSON; using the defaults" % path)
	var set_name: String = names[0] if not names.is_empty() and not opts.has("accept") else "pr"
	c.set_name = set_name
	var st: Dictionary = c.sets.get(set_name, {})
	if not c.sets.has(set_name) and not opts.has("accept") and not opts.has("report"):
		printerr("willow look: no set called '%s' in look.json (sets: %s); using every recording" % [set_name, ", ".join(c.sets.keys())])
	c.replays = st.get("replays", ["*"])
	for k in st:
		if k != "replays":
			c[k] = st[k] if not (st[k] is Dictionary and c.get(k) is Dictionary) else _merge(c[k], st[k])
	var prof_name: String = opts.get("profile", st.get("profile", c.default_profile))
	if not c.profiles.has(prof_name):
		printerr("willow look: no profile '%s'; using %s" % [prof_name, c.default_profile])
		prof_name = c.default_profile
	c.profile_name = prof_name
	c.profile = c.profiles[prof_name]
	var cp: Dictionary = c.checkpoints
	if opts.has("every-s"):
		cp.every_s = float(opts["every-s"])
	if opts.has("on"):
		cp.on = Array(str(opts.on).split(",", false))
	if opts.has("at"):
		cp.at = Array(str(opts.at).split(",", false)).map(func(x): return int(x))
	if opts.has("max"):
		cp.max = int(opts.max)
	if opts.has("all"):
		c.skip_unchanged = false
	if opts.has("first"):
		cp.first = int(opts.first)
	return c


static func _merge(a: Dictionary, b: Dictionary) -> Dictionary:
	var out := a.duplicate(true)
	for k in b:
		if out.get(k) is Dictionary and b[k] is Dictionary:
			out[k] = _merge(out[k], b[k])
		else:
			out[k] = b[k]
	return out


## The settings for one recording: overrides whose pattern matches its name are merged in, in file order.
func _for(rec_name: String) -> Dictionary:
	var c := cfg
	for pat in cfg.overrides:
		if rec_name.match(pat):
			c = _merge(c, cfg.overrides[pat])
	return c


# --- recordings and checkpoints ------------------------------------------------------------------------------------

func _recordings() -> Array:
	var out: Array = []
	var d := DirAccess.open(ProjectSettings.globalize_path(dir.path_join("recordings")))
	if d == null:
		return out
	var files := Array(d.get_files())
	files.sort()
	for f in files:
		if not f.ends_with(".json"):
			continue
		var n: String = f.get_basename()
		var wanted := false
		for pat in cfg.replays:
			wanted = wanted or n.match(pat)
		if opts.has("only"):
			wanted = wanted and n.match(opts.only)
		if wanted:
			out.append(n)
	if opts.has("shard"):
		var parts := str(opts.shard).split("/")
		var me := int(parts[0])
		var of := maxi(int(parts[1]), 1)
		out = out.filter(func(n): return out.find(n) % of == me)
	return out


func _load(n: String) -> Dictionary:
	var d = JSON.parse_string(FileAccess.get_file_as_string(ProjectSettings.globalize_path(dir.path_join("recordings/%s.json" % n))))
	if not (d is Dictionary) or not d.has("runs"):
		return {}
	var ins: Array = []
	for p in int(d.players):
		ins.append(PackedInt64Array())
	for run in d.runs:
		for k in int(run[0]):
			for p in ins.size():
				ins[p].append(int(run[1 + p]))
	d.inputs = ins
	d.name = n
	return d


## Plays the recording without drawing (the sim alone): the events of every tick, and the state hash at each tick a
## checkpoint could land on (hashing every tick would cost more than the sim). A tick is the number of ticks played.
## Returns {ticks, events: {tick: [names]}, sums: {tick: hash}}.
func _scan(rec: Dictionary, c: Dictionary) -> Dictionary:
	var ctx: Dictionary = A.setup(rec.setup)
	var memo := {}
	var events := {}
	var ticks: int = rec.inputs[0].size()
	var cp: Dictionary = c.checkpoints
	var want := {int(cp.get("first", 30)): true}
	if float(cp.every_s) > 0:
		var step := maxi(int(float(cp.every_s) * A.LOOK_TICK_RATE), 1)
		for k in range(step, ticks + 1, step):
			want[k] = true
	for k in cp.at:
		want[int(k)] = true
	var sums := {0: A.checksum(ctx)}
	for t in ticks:
		var ins: Array = []
		for p in rec.inputs.size():
			ins.append(int(rec.inputs[p][t]))
		A.step(ctx, ins)
		var ev: Array = A.look_events(ctx, memo)
		if not ev.is_empty():
			events[t + 1] = ev
			want[mini(t + 1 + EVENT_LAG, ticks)] = true
		if want.has(t + 1):
			sums[t + 1] = A.checksum(ctx)
	return {"ticks": ticks, "events": events, "sums": sums}


## The sim's state at each of `ticks` (snapshot() of the adapter), playing the recording without drawing.
func _states_at(rec: Dictionary, ticks: Array) -> Dictionary:
	var want := {}
	for t in ticks:
		want[int(t)] = true
	var out := {}
	var ctx: Dictionary = A.setup(rec.setup)
	if want.has(0):
		out[0] = A.snapshot(ctx)
	var last: int = 0
	for t in ticks:
		last = maxi(last, int(t))
	for t in last:
		var ins: Array = []
		for p in rec.inputs.size():
			ins.append(int(rec.inputs[p][t]))
		A.step(ctx, ins)
		if want.has(t + 1):
			out[t + 1] = A.snapshot(ctx)
	return out


## Checkpoint ticks for one recording, with why each was picked.
func _checkpoints(c: Dictionary, sc: Dictionary) -> Array:
	var cp: Dictionary = c.checkpoints
	var rate: int = A.LOOK_TICK_RATE
	var ticks: int = sc.ticks
	var picks := {}   # tick -> [reasons]
	var first: int = mini(int(cp.get("first", 30)), ticks)
	if first > 0:
		picks[first] = ["start"]
	if float(cp.every_s) > 0:
		var step := maxi(int(float(cp.every_s) * rate), 1)
		var t := step
		while t <= ticks:
			picks[t] = picks.get(t, []) + ["every %s s" % String.num(float(cp.every_s))]
			t += step
	var on: Array = cp.on
	for t in sc.events:
		for e in sc.events[t]:
			if on.has(e):
				# a few ticks after the event, so the hit spark or the KO is on screen
				var at := mini(int(t) + EVENT_LAG, ticks)
				picks[at] = picks.get(at, []) + [e]
	for t in cp.at:
		if int(t) > 0 and int(t) <= ticks:
			picks[int(t)] = picks.get(int(t), []) + ["asked"]
	var ordered: Array = picks.keys()
	ordered.sort()
	# drop picks closer than min_gap to the one before (asked-for ticks always stay)
	var kept: Array = []
	for t in ordered:
		if kept.is_empty() or int(t) - int(kept[-1]) >= int(cp.min_gap) or picks[t].has("asked"):
			kept.append(t)
	# cap evenly, keeping asked-for ticks
	var cap: int = int(cp.max)
	if cap > 0 and kept.size() > cap:
		var asked := kept.filter(func(t): return picks[t].has("asked"))
		var rest := kept.filter(func(t): return not picks[t].has("asked"))
		var room := maxi(cap - asked.size(), 0)
		var chosen: Array = []
		for k in room:
			chosen.append(rest[int(float(k) * rest.size() / room)])
		kept = asked + chosen
		kept.sort()
	return kept.map(func(t): return {"tick": int(t), "why": picks[t]})


# --- fingerprints --------------------------------------------------------------------------------------------------

## One hash for every file that can change a picture, plus the drawing settings and the engine version.
func _visual_fp() -> String:
	var spec: Dictionary = A.look_inputs()
	var files: Array = []
	for p in spec.include:
		_collect(ProjectSettings.globalize_path(p), spec.get("exclude", []).map(func(x): return ProjectSettings.globalize_path(x)), files)
	files.sort()
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_MD5)
	for f in files:
		ctx.update(f.to_utf8_buffer())
		ctx.update(FileAccess.get_md5(f).to_utf8_buffer())
	ctx.update(JSON.stringify(cfg.profile, "", true).to_utf8_buffer())
	ctx.update(str(Engine.get_version_info().string).to_utf8_buffer())
	return ctx.finish().hex_encode()


func _collect(path: String, exclude: Array, out: Array) -> void:
	for e in exclude:
		if path == e or path.begins_with(str(e) + "/"):
			return
	if FileAccess.file_exists(path):
		if not (path.ends_with(".import") or path.ends_with(".uid")):
			out.append(path)
		return
	var d := DirAccess.open(path)
	if d == null:
		return
	for f in d.get_files():
		_collect(path.path_join(f), exclude, out)
	for sub in d.get_directories():
		if not sub.begins_with("."):
			_collect(path.path_join(sub), exclude, out)


func _approved_dir(rec: String) -> String:
	return ProjectSettings.globalize_path(dir.path_join("look").path_join(rec))


func _approved_index(rec: String) -> Dictionary:
	var p := _approved_dir(rec).path_join("index.json")
	if not FileAccess.file_exists(p):
		return {}
	var d = JSON.parse_string(FileAccess.get_file_as_string(p))
	return d if d is Dictionary else {}


# --- the run -------------------------------------------------------------------------------------------------------

func _run() -> void:
	var t0 := Time.get_ticks_msec()
	visual_fp = _visual_fp()
	var shard := str(opts.get("shard", "0/1")).replace("/", "of") if not opts.has("tag") else str(opts.tag)
	var recs := _recordings()
	if recs.is_empty():
		print("willow look: no recordings match (set %s%s)" % [cfg.set_name, ", --only " + opts.only if opts.has("only") else ""])
	# size the window once: every picture is taken at the profile's size
	var size := Vector2i(int(cfg.profile.size[0]), int(cfg.profile.size[1]))
	if DisplayServer.get_name() != "headless":
		DisplayServer.window_set_size(size)
	root.size = size
	RenderingServer.render_loop_enabled = false
	var drawn := 0
	for n in recs:
		var rec := _load(n)
		if rec.is_empty():
			results.append({"rec": n, "tick": 0, "status": "error", "note": "can't read the recording"})
			continue
		var c := _for(n)
		var todo := _plan(n, rec, c)
		if opts.has("plan") or todo.is_empty():
			for r in todo:
				r.status = "planned"
			continue
		await _draw(rec, c, todo)
		drawn += todo.size()
	var secs := (Time.get_ticks_msec() - t0) / 1000.0
	_write_results(shard, secs)
	print("willow look: %d recordings, %d checkpoints, %d drawn, %.1f s" % [recs.size(), results.size(), drawn, secs])
	if not opts.has("shard") and not opts.has("tag"):
		quit(_report())
	else:
		quit(0)


## Picks one recording's checkpoints, adds them to `results`, and returns those that need drawing: the ones whose
## game state or drawing files changed since their picture was approved (or all of them, with skip_unchanged off).
func _plan(n: String, rec: Dictionary, c: Dictionary) -> Array:
	var sc := _scan(rec, c)
	var approved := _approved_index(n)
	var todo: Array = []
	for cp in _checkpoints(c, sc):
		var t: int = cp.tick
		var fp := ("%s:%d:%d" % [visual_fp, int(sc.sums.get(t, 0)), t]).md5_text()
		var r := {"rec": n, "tick": t, "why": cp.why, "fp": fp, "status": ""}
		var ap: Dictionary = approved.get(str(t), {})
		r.approved = not ap.is_empty() and FileAccess.file_exists(_approved_dir(n).path_join("%d.png" % t))
		if r.approved and c.skip_unchanged and str(ap.get("fp", "")) == fp:
			r.status = "skipped"
		else:
			todo.append(r)
		results.append(r)
	return todo


## --list: the recordings that have something to draw, one "REC name" line each, for the wrapper to give each its own
## process. Recordings with nothing to draw are settled here: their results go in results_list.json.
func _list() -> void:
	visual_fp = _visual_fp()
	var settled: Array = []
	for n in _recordings():
		var rec := _load(n)
		if rec.is_empty():
			print("REC ", n)   # its own run reports the error
			continue
		var before := results.size()
		var todo := _plan(n, rec, _for(n))
		if todo.is_empty() and not opts.has("plan"):
			settled.append_array(results.slice(before))
		else:
			print("REC ", n)
	results = settled
	_write_results("list", 0.0)


## Draws every checkpoint in `todo` (ascending ticks) for one recording, through the game's own replay viewer.
## Each checkpoint gets a freshly opened scene, put straight into the game state `warmup_ticks` before it (made by
## playing the recording without drawing), then played on without drawing so the camera and animations settle, then
## drawn. A picture therefore depends on its own stretch of the replay, not on which other checkpoints came before.
## A picture that looks changed is drawn again (up to `confirm` times): if a redraw matches the approved one, the
## view is unsteady (it doesn't draw the same frame twice), not changed, and the report says so.
func _draw(rec: Dictionary, c: Dictionary, todo: Array) -> void:
	RenderingServer.render_loop_enabled = false
	var warm: int = int(c.warmup_ticks)
	var starts: Array = todo.map(func(r): return maxi(int(r.tick) - warm, 0))
	var snaps: Dictionary = _states_at(rec, starts) if A.has_method("look_jump") else {}
	var cur_dir := out_dir.path_join("current").path_join(rec.name)
	DirAccess.make_dir_recursive_absolute(cur_dir)
	var fresh: bool = bool(c.fresh_scene)
	var held := {"scene": null}   # the scene kept open between checkpoints when fresh_scene is off
	for k in todo.size():
		var r: Dictionary = todo[k]
		var img: Image = await _shoot(rec, c, r, starts[k], snaps, held, fresh)
		if img == null:
			continue
		var file := cur_dir.path_join("%d.png" % r.tick)
		img.save_png(file)
		r.current = file
		_compare(r, img, c)
		var tries := 0
		while r.status == "changed" and tries < int(c.get("confirm", 2)):
			tries += 1
			var again: Image = await _shoot(rec, c, r, starts[k], snaps, held, fresh)
			if again == null:
				break
			var r2 := r.duplicate()
			_compare(r2, again, c)
			if r2.status == "same":
				r.status = "same"
				r.share = r2.share
				r.unsteady = true
				r.erase("diff")
	if held.scene != null:
		A.look_close(held.scene)
		await process_frame


## One picture of tick `r.tick`, or null (and r marked as an error) if the scene can't be opened.
func _shoot(rec: Dictionary, c: Dictionary, r: Dictionary, start: int, snaps: Dictionary, held: Dictionary, fresh: bool) -> Image:
	var t: int = r.tick
	seed(("%s:%d" % [rec.name, t]).hash())   # Godot's global generator seeds particles as they are made: same seed, same sparks
	var scene: Node = held.scene
	if scene == null or fresh:
		scene = A.look_open(self, rec)
		if scene == null:
			r.status = "error"
			r.note = "the adapter could not open the replay"
			return null
		await process_frame
	if snaps.has(start):
		A.look_jump(scene, snaps[start], start)
	else:
		A.look_seek(scene, start)
	A.look_play(scene, true)          # the views catch up for the last few ticks, still not drawn
	var guard: int = (t - int(A.look_tick(scene))) * 4 + 600   # the kill screen holds the sim for a while
	while int(A.look_tick(scene)) < t and guard > 0:
		await process_frame
		guard -= 1
	A.look_play(scene, false)
	if int(A.look_tick(scene)) != t:
		r.note = "stopped at tick %d" % int(A.look_tick(scene))
	_quality(c)
	RenderingServer.render_loop_enabled = true
	for f in int(c.profile.draw_frames):
		await RenderingServer.frame_post_draw
	RenderingServer.render_loop_enabled = false
	var img := root.get_texture().get_image()
	if fresh:
		A.look_close(scene)
		await process_frame
	else:
		held.scene = scene
	return img


## Drawing quality for pictures: anti-aliasing off everywhere unless the profile wants it.
func _quality(c: Dictionary) -> void:
	if bool(c.profile.get("msaa", false)):
		return
	root.msaa_3d = Viewport.MSAA_DISABLED
	_no_msaa(root)


func _no_msaa(n: Node) -> void:
	if n is SubViewport:
		(n as SubViewport).msaa_3d = Viewport.MSAA_DISABLED
	for ch in n.get_children():
		_no_msaa(ch)


# --- comparing -----------------------------------------------------------------------------------------------------

func _compare(r: Dictionary, img: Image, c: Dictionary) -> void:
	if not r.approved:
		r.status = "new"
		return
	var ap := Image.load_from_file(_approved_dir(r.rec).path_join("%d.png" % r.tick))
	if ap == null or ap.get_size() != img.get_size():
		r.status = "changed"
		r.share = 1.0
		r.note = "the picture size changed" if ap != null else "the approved picture can't be read"
		return
	ap.convert(Image.FORMAT_RGB8)
	var cur := img.duplicate() as Image
	cur.convert(Image.FORMAT_RGB8)
	var a: PackedByteArray = ap.get_data()
	var b: PackedByteArray = cur.get_data()
	if a == b:
		r.status = "same"
		r.share = 0.0
		return
	var w := cur.get_width()
	var h := cur.get_height()
	var masked := PackedByteArray()
	masked.resize(w * h)
	for m in c.get("mask", []):
		for y in range(maxi(int(m[1]), 0), mini(int(m[1]) + int(m[3]), h)):
			for x in range(maxi(int(m[0]), 0), mini(int(m[0]) + int(m[2]), w)):
				masked[y * w + x] = 1
	var step: int = int(c.compare.pixel_step)
	var diff := Image.create(w, h, false, Image.FORMAT_RGB8)
	var dd := PackedByteArray()
	dd.resize(w * h * 3)
	var changed := 0
	for i in w * h:
		var j := i * 3
		var d := maxi(absi(a[j] - b[j]), maxi(absi(a[j + 1] - b[j + 1]), absi(a[j + 2] - b[j + 2])))
		var grey := (b[j] + b[j + 1] + b[j + 2]) / 9   # the new picture, dimmed
		if d > step and masked[i] == 0:
			changed += 1
			dd[j] = 255
			dd[j + 1] = 40
			dd[j + 2] = 40
		else:
			dd[j] = grey
			dd[j + 1] = grey
			dd[j + 2] = grey
	diff.set_data(w, h, false, Image.FORMAT_RGB8, dd)
	r.share = float(changed) / float(w * h)
	r.pixels = changed
	var big: bool = changed >= int(c.compare.get("min_pixels", 60)) or r.share > float(c.compare.changed_share)
	r.status = "changed" if big else "same"
	if r.status == "changed":
		var df := str(r.current).get_base_dir().path_join("%d_diff.png" % r.tick)
		diff.save_png(df)
		r.diff = df


# --- results, report, accept ---------------------------------------------------------------------------------------

func _write_results(shard: String, secs: float) -> void:
	var f := FileAccess.open(out_dir.path_join("results_%s.json" % shard), FileAccess.WRITE)
	f.store_string(JSON.stringify({"set": cfg.set_name, "profile": cfg.profile_name, "visual_fp": visual_fp, "secs": secs, "results": results}, "\t"))
	f.close()


func _all_results() -> Array:
	var out: Array = []
	var d := DirAccess.open(out_dir)
	if d == null:
		return out
	for f in d.get_files():
		if f.begins_with("results_") and f.ends_with(".json"):
			var j = JSON.parse_string(FileAccess.get_file_as_string(out_dir.path_join(f)))
			if j is Dictionary:
				for r in j.results:
					r.tick = int(r.tick)   # JSON gives every number back as a decimal
					out.append(r)
	out.sort_custom(func(x, y): return [x.rec, x.tick] < [y.rec, y.tick])
	return out


## Writes report.html and summary.md from every results_*.json; exit code 1 when a picture changed or an error happened.
func _report() -> int:
	var rs := _all_results()
	var count := {"same": 0, "skipped": 0, "changed": 0, "new": 0, "error": 0, "planned": 0}
	var unsteady: Array = []
	for r in rs:
		count[r.status] = int(count.get(r.status, 0)) + 1
		if r.get("unsteady", false):
			unsteady.append("%s tick %d" % [r.rec, r.tick])
	var md := "# willow look\n\n%d checkpoints: %d changed, %d new, %d same, %d not drawn (unchanged), %d errors.\n\n" % [
		rs.size(), count.changed, count.new, count.same, count.skipped, count.error]
	if not unsteady.is_empty():
		md += "Unsteady (drew differently on a redraw, then matched; not counted as changed): %s.\n\n" % ", ".join(unsteady)
	if count.planned > 0:
		md += "%d checkpoints planned (--plan: nothing drawn).\n\n" % count.planned
	var html := "<!doctype html><meta charset=utf-8><title>willow look</title><style>body{font:14px system-ui;margin:20px;background:#111;color:#ddd}" \
		+ "h2{margin-top:28px}.row{display:flex;gap:8px;margin:6px 0 18px}.row figure{margin:0}.row img{width:420px;border:1px solid #444}" \
		+ "figcaption{color:#999;font-size:12px}.changed{color:#f66}.new{color:#6cf}code{color:#fc6}</style>"
	html += "<h1>willow look</h1><p>%s</p>" % md.split("\n")[2]
	var ap_copy := out_dir.path_join("approved")
	for r in rs:
		if r.status in ["changed", "new", "error"]:
			md += "- **%s** `%s` tick %d (%s)%s\n" % [r.status, r.rec, r.tick, ", ".join(r.get("why", [])),
				": %d pixels (%.2f%%)" % [int(r.get("pixels", 0)), float(r.get("share", 0)) * 100] if r.status == "changed" else (": " + str(r.note) if r.has("note") else "")]
	for r in rs:
		if not r.status in ["changed", "new", "error"]:
			continue
		html += "<h2 class=%s>%s %s, tick %d <small>(%s)</small></h2>" % [r.status, r.status, r.rec, r.tick, ", ".join(r.get("why", []))]
		if r.status == "error":
			html += "<p>%s</p>" % r.get("note", "")
			continue
		html += "<div class=row>"
		if r.status == "changed":
			var src := _approved_dir(r.rec).path_join("%d.png" % r.tick)
			var dst := ap_copy.path_join(r.rec).path_join("%d.png" % r.tick)
			DirAccess.make_dir_recursive_absolute(dst.get_base_dir())
			DirAccess.copy_absolute(src, dst)
			html += "<figure><img src='%s'><figcaption>approved</figcaption></figure>" % _rel(dst)
		html += "<figure><img src='%s'><figcaption>now</figcaption></figure>" % _rel(str(r.current))
		if r.has("diff"):
			html += "<figure><img src='%s'><figcaption>difference: %.2f%% of pixels (red)</figcaption></figure>" % [_rel(str(r.diff)), float(r.share) * 100]
		html += "</div>"
	if count.changed + count.new == 0:
		html += "<p>Nothing to look at: every picture matches its approved one.</p>"
	html += "<p>To approve: <code>willow look --accept NAME</code> or <code>--accept all</code>, with <code>--reason</code>.</p>"
	_write(out_dir.path_join("report.html"), html)
	_write(out_dir.path_join("summary.md"), md)
	print(md)
	print("Report: %s" % out_dir.path_join("report.html"))
	return 1 if count.changed + count.error > 0 else 0


func _rel(p: String) -> String:
	return p.trim_prefix(out_dir + "/")


func _write(p: String, text: String) -> void:
	var f := FileAccess.open(p, FileAccess.WRITE)
	f.store_string(text)
	f.close()


## Makes the last run's pictures the approved ones for the named recordings (or all), and records the fingerprints
## of every checkpoint drawn or skipped, so unchanged pictures are not drawn next time.
func _accept() -> void:
	var which: Array = Array(str(opts.accept).split(",", false)) + names
	var all := which.has("all") or which.has("1")
	var by_rec := {}
	for r in _all_results():
		by_rec[r.rec] = by_rec.get(r.rec, []) + [r]
	var n_acc := 0
	for rec in by_rec:
		if not all and not which.any(func(w): return str(rec).match(w)):
			continue
		var ad := _approved_dir(rec)
		DirAccess.make_dir_recursive_absolute(ad)
		var old := _approved_index(rec)
		var idx := {}
		for r in by_rec[rec]:
			var key := str(r.tick)
			if r.status in ["changed", "new", "same"] and r.has("current"):
				if r.status != "same":
					DirAccess.copy_absolute(str(r.current), ad.path_join("%d.png" % r.tick))
					n_acc += 1
				idx[key] = {"fp": r.fp, "why": r.get("why", []), "reason": opts.get("reason", "") if r.status != "same" else str(old.get(key, {}).get("reason", ""))}
			elif r.status == "skipped" and old.has(key):
				idx[key] = old[key]
		for key in old:   # checkpoints that are gone take their pictures with them
			if not idx.has(key):
				DirAccess.remove_absolute(ad.path_join("%s.png" % key))
		_write(ad.path_join("index.json"), JSON.stringify(idx, "\t", true))
	print("willow look: %d pictures approved%s" % [n_acc, " (" + str(opts.reason) + ")" if opts.has("reason") else ""])


func _fail(msg: String) -> void:
	printerr("willow look: " + msg)
	quit(2)
