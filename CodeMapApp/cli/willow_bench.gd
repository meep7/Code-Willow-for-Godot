extends SceneTree
## Willow bench: record, replay and verify a deterministic sim, headless (design doc sections 3, 4 and 5).
## Run it inside the GAME's project, giving this file's full path:
##   godot --headless --path /path/to/game --script /path/to/CodeMapApp/cli/willow_bench.gd -- COMMAND [options]
##
## Commands
##   record   make a recording from seeded random inputs      --p1 alex --p2 shrike --stage flat --ticks 3600 --seed 1 [--stocks 999] [--name NAME]
##            --driver cpu: the game's own CPU plays both sides (--driver mixed: CPU as P1, random keys as P2); --skill 0.8
##   import   turn one of the game's own replay files into a recording (and check the replay's own checksums)   --file user://replays/x.json [--name NAME]
##   verify   replay recordings and compare every tick's state hash with the one saved: unchanged, or changed at tick N
##   check    determinism: replay each recording twice (fresh data, then data the first run already used) and compare tick by tick
##   rollback rollback check: every --every ticks, go back --depth ticks, re-simulate with wrong guesses then the real inputs, compare
##   bench    time the sim over a recording --runs times; --save NAME keeps the timing, --against NAME compares with a saved one
##   hunt     look for crashes: play many seeds and keep only the matches that raise script errors, as recordings
##            --p1 char2 --p2 alex,clark --stage flat,hall --seeds 1-50 --ticks 7200 [--driver cpu] [--stocks N]
##            Seeds walk through every P1, then every P2; the stage changes every seed. Ends with which moves each character never used.
##   suite    verify + check + rollback on every recording: the one command to run before a commit (exit code 1 on any failure)
##   at       replay one recording up to a tick and show each player's state just before and after it, to see why it broke
##            NAME --tick 2228 [--keys action,move,form] [--before 3]
##   list     show the recordings
## Options for all: --dir DIR (default user://willow), --adapter FILE (default bench/purgatory_adapter.gd next to this tool),
##   --out FILE (also write the report as Markdown), recording names after the command (default: all recordings).
## Recordings are never overwritten: a name that exists gets -2, -3 ... added. Replays never write recordings.

class ErrLog extends Logger:
	## Collects script errors raised inside the game's code while the bench runs it (Godot 4.5+ loggers).
	var entries: Array = []
	var tick := -1
	var where := ""
	var _lock := Mutex.new()
	func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, bt: Array[ScriptBacktrace]) -> void:
		if error_type == ERROR_TYPE_WARNING:
			return
		# the script call chain, newest first: "in_end_lag:781 < _resolve_attacks:3890 < step:470"
		var chain: PackedStringArray = []
		for b in bt:
			for i in mini(b.get_frame_count(), 5):
				chain.append("%s:%d" % [b.get_frame_function(i), b.get_frame_line(i)])
			if not chain.is_empty():
				break
		_lock.lock()
		if entries.size() < 5000:
			entries.append({"where": where, "tick": tick, "at": "%s:%d" % [file, line], "func": function, "msg": rationale if rationale != "" else code, "chain": " < ".join(chain)})
		_lock.unlock()

var A                  # the game adapter
var errlog := ErrLog.new()
var dir := "user://willow"
var opts := {}
var names: Array = []
var report := ""
var failures := 0


func _init() -> void:
	var args := OS.get_cmdline_user_args()
	if args.is_empty():
		_usage()
		quit(1)
		return
	OS.add_logger(errlog)
	var cmd: String = args[0]
	var i := 1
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
	dir = opts.get("dir", dir)
	DirAccess.make_dir_recursive_absolute(_abs(dir.path_join("recordings")))
	DirAccess.make_dir_recursive_absolute(_abs(dir.path_join("timings")))
	var here: String = get_script().resource_path.get_base_dir()
	var adapter_path: String = opts.get("adapter", here.get_base_dir().path_join("bench/purgatory_adapter.gd"))
	var script = load(adapter_path)
	if script == null:
		printerr("willow bench: cannot load adapter " + adapter_path)
		quit(1)
		return
	A = script.new()
	var why: String = A.available()
	if why != "":
		printerr("willow bench: " + why)
		quit(1)
		return
	_out("# Willow bench: %s, %s\n" % [A.NAME, Time.get_datetime_string_from_system(false, true)])
	match cmd:
		"record": _record()
		"import": _import()
		"verify": _each(_verify)
		"check": _each(_check)
		"rollback": _each(_rollback)
		"bench": _each(_bench)
		"suite": _suite()
		"hunt": _hunt()
		"list": _list()
		"at": _at()
		_:
			_usage()
			failures += 1
	if opts.has("out"):
		var f := FileAccess.open(opts.out, FileAccess.WRITE)
		if f:
			f.store_string(report)
	_out("\nRESULT: %s" % ("FAIL (%d)" % failures if failures > 0 else "PASS"))
	quit(1 if failures > 0 else 0)


func _usage() -> void:
	print("usage: godot --headless --path GAME --script .../willow_bench.gd -- record|import|verify|check|rollback|bench|suite|list [names] [--options]")


func _out(t: String) -> void:
	print(t)
	report += t + "\n"


func _abs(p: String) -> String:
	return ProjectSettings.globalize_path(p) if p.begins_with("user://") or p.begins_with("res://") else p


# --- recordings ----------------------------------------------------------------

func _rec_path(name: String) -> String:
	return dir.path_join("recordings").path_join(name + ".json")


func _all_names() -> Array:
	var out: Array = []
	var d := DirAccess.open(_abs(dir.path_join("recordings")))
	if d:
		for f in d.get_files():
			if f.ends_with(".json"):
				out.append(f.get_basename())
	out.sort()
	return out


func _load(name: String) -> Dictionary:
	var path := _rec_path(name)
	if not FileAccess.file_exists(_abs(path)):
		return {}
	var d = JSON.parse_string(FileAccess.get_file_as_string(_abs(path)))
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
	d.name = name
	return d


## Saves a new recording; never replaces an existing file.
func _save(name: String, setup: Dictionary, inputs: Array, hashes: Array, note: String) -> String:
	name = name.validate_filename()
	var final := name
	var n := 2
	while FileAccess.file_exists(_abs(_rec_path(final))):
		final = "%s-%d" % [name, n]
		n += 1
	var runs: Array = []
	var t := 0
	var ticks: int = inputs[0].size()
	while t < ticks:
		var j := t + 1
		while j < ticks and _same_inputs(inputs, t, j):
			j += 1
		var run := [j - t]
		for p in inputs.size():
			run.append(int(inputs[p][t]))
		runs.append(run)
		t = j
	# JSON numbers are doubles: a hash past 2^53 would come back changed, and every verify would fail at tick 0.
	var safe := hashes.map(func(h): return h if absi(int(h)) < (1 << 53) else str(h))
	var d := {"willow_recording": 1, "game": A.NAME, "name": final, "created": Time.get_datetime_string_from_system(false, true),
		"setup": setup, "players": inputs.size(), "ticks": ticks, "runs": runs, "hashes": safe, "note": note}
	var f := FileAccess.open(_abs(_rec_path(final)), FileAccess.WRITE)
	if f == null:
		_out("- **Could not save %s**: %s" % [final, error_string(FileAccess.get_open_error())])
		failures += 1
		return final
	f.store_string(JSON.stringify(d))
	f.close()
	return final


func _same_inputs(inputs: Array, a: int, b: int) -> bool:
	for p in inputs.size():
		if inputs[p][a] != inputs[p][b]:
			return false
	return true


func _step(ctx: Dictionary, inputs: Array, t: int) -> void:
	errlog.tick = t
	A.step(ctx, inputs)


## One line about script errors raised since `mark` (an index into errlog.entries), or "" if none.
func _errors_since(mark: int, label: String) -> String:
	var es: Array = errlog.entries.slice(mark)
	if es.is_empty():
		return ""
	failures += 1
	var kinds := {}
	for e in es:
		var k: String = "%s (%s%s)" % [e.msg, e.at, ", called from " + e.chain if e.get("chain", "") != "" else ""]
		if not kinds.has(k):
			kinds[k] = [0, e.tick]
		kinds[k][0] += 1
	var parts: Array = []
	for k in kinds:
		parts.append("%s, %d times, first at tick %d" % [k, kinds[k][0], kinds[k][1]])
	return "- **%s: %d script errors** while running the game's code: %s" % [label, es.size(), "; ".join(parts.slice(0, 4))]


func _tick_inputs(inputs: Array, t: int) -> Array:
	var out := []
	for p in inputs.size():
		out.append(int(inputs[p][t]) if t < inputs[p].size() else 0)
	return out


## Plays a whole recording; returns the hash after every tick.
func _play(setup: Dictionary, inputs: Array, share: Dictionary = {}) -> Dictionary:
	var ctx: Dictionary = A.setup(setup, share)
	var hashes := PackedInt64Array()
	var ticks: int = inputs[0].size()
	for t in ticks:
		_step(ctx, _tick_inputs(inputs, t), t)
		hashes.append(A.checksum(ctx))
	return {"ctx": ctx, "hashes": hashes}


func _record() -> void:
	var setup: Dictionary = A.default_setup()
	for k in ["p1", "p2", "stage"]:
		if opts.has(k):
			setup[k] = opts[k]
	if opts.has("stocks"):
		setup.stocks = int(opts.stocks)
	var ticks := int(opts.get("ticks", "3600"))
	var seed_v := int(opts.get("seed", "1"))
	var hold := int(opts.get("hold", "6"))  # ticks each random input is held, like a person would
	var driver: String = opts.get("driver", "random")
	var mark: int = errlog.entries.size()
	var res := _play_driven(setup, ticks, driver, seed_v, hold)
	if res.is_empty():
		return
	var hashes: Array = Array(res.hashes)
	var tag := "" if driver == "random" else "_" + driver
	var name: String = opts.get("name", "%s_vs_%s_%s%s_s%d" % [setup.p1, setup.p2, setup.stage, tag, seed_v])
	var saved := _save(name, setup, res.inputs, hashes, "%s inputs, seed %d, held %d ticks" % [driver, seed_v, hold])
	_out("Recorded **%s**: %s vs %s on %s, %d ticks%s. Stocks lost: %s." % [saved, setup.p1, setup.p2, setup.stage, hashes.size(),
		", the match ended there" if A.finished(res.ctx) else "", res.lost])
	var e := _errors_since(mark, saved)
	if e != "":
		_out(e)


func _hunt() -> void:
	var base: Dictionary = A.default_setup()
	var stages: PackedStringArray = str(opts.get("stage", base.stage)).split(",")
	var driver: String = opts.get("driver", "random")
	base.stocks = int(opts.get("stocks", "999" if driver == "random" else "-1"))
	var p1s: PackedStringArray = str(opts.get("p1", base.p1)).split(",")
	var p2s: PackedStringArray = str(opts.get("p2", base.p2)).split(",")
	var range_txt: String = opts.get("seeds", "1-20")
	var lo := int(range_txt.get_slice("-", 0))
	var hi := int(range_txt.get_slice("-", 1)) if "-" in range_txt else lo
	var ticks := int(opts.get("ticks", "7200"))
	var hold := int(opts.get("hold", "6"))
	var found := 0
	var played := 0
	var total_ticks := 0
	var kos := 0
	var cover := {}
	var t0 := Time.get_ticks_msec()
	for sd in range(lo, hi + 1):
		var setup := base.duplicate()
		setup.p1 = p1s[sd % p1s.size()]
		setup.p2 = p2s[(sd / p1s.size()) % p2s.size()]
		setup.stage = stages[(sd + sd / (p1s.size() * p2s.size())) % stages.size()]
		errlog.where = "seed %d" % sd
		var mark: int = errlog.entries.size()
		var res := _play_driven(setup, ticks, driver, sd, hold, cover)
		if res.is_empty():
			return
		played += 1
		total_ticks += res.hashes.size()
		for n in res.lost:
			kos += int(n)
		if errlog.entries.size() > mark:
			var tag := "" if driver == "random" else "_" + driver
			var name := _save("hunt_%s_vs_%s_%s%s_s%d" % [setup.p1, setup.p2, setup.stage, tag, sd], setup, res.inputs, Array(res.hashes), "hunt (%s): raised script errors, seed %d" % [driver, sd])
			found += 1
			var e := _errors_since(mark, name)
			_out(e)
	_out("Hunted %d matches (%s, %d ticks in all, %d stocks taken) in %.0f s; %d raised script errors and were kept as recordings." % [
		played, driver, total_ticks, kos, (Time.get_ticks_msec() - t0) / 1000.0, found])
	_out_coverage(cover)


## Plays a match tick by tick, choosing inputs as it goes, and stops when the match ends.
## driver: "random" (seeded keys, each held `hold` ticks), "cpu" (the game's CPU on both sides) or "mixed" (CPU as P1, random P2).
## Returns {ctx, hashes, inputs, lost}, or {} when the adapter has no CPU.
func _play_driven(setup: Dictionary, ticks: int, driver: String, sd: int, hold: int, cover: Dictionary = {}) -> Dictionary:
	var ctx: Dictionary = A.setup(setup)
	var rng := RandomNumberGenerator.new()
	rng.seed = sd
	var cpus: Array = [null, null]
	if driver != "random":
		if not A.has_method("cpu") or A.cpu(1, 0.8) == null:
			_out("This game's adapter has no CPU player, so --driver %s can't run." % driver)
			failures += 1
			return {}
		var skill := float(opts.get("skill", "0.8"))
		cpus[0] = A.cpu(sd * 2 + 1, skill)
		if driver == "cpu":
			cpus[1] = A.cpu(sd * 2 + 2, skill)
	var ids: Array = [setup.p1, setup.p2]
	var tracking: bool = A.has_method("moves_now")
	if tracking:
		for i in 2:
			if not cover.has(ids[i]):
				cover[ids[i]] = {"all": A.move_names(ctx, i), "seen": {}}
	var inputs := [PackedInt64Array(), PackedInt64Array()]
	var hashes := PackedInt64Array()
	var cur := [0, 0]
	for t in ticks:
		if A.finished(ctx):
			break
		if t % hold == 0:
			cur = [A.random_input(rng, 0), A.random_input(rng, 1)]
		var now: Array = cur.duplicate()
		for i in 2:
			if cpus[i] != null:
				errlog.tick = t
				now[i] = A.cpu_input(cpus[i], ctx, i)
		inputs[0].append(now[0])
		inputs[1].append(now[1])
		_step(ctx, now, t)
		hashes.append(A.checksum(ctx))
		if tracking:
			var mv: Array = A.moves_now(ctx)
			for i in 2:
				if mv[i] != "":
					cover[ids[i]].seen[mv[i]] = true
	var lost: Array = A.stocks_lost(ctx) if A.has_method("stocks_lost") else []
	return {"ctx": ctx, "hashes": hashes, "inputs": inputs, "lost": lost}


## Which moves each character never performed: a recording library only proves the moves it uses.
func _out_coverage(cover: Dictionary) -> void:
	if cover.is_empty():
		return
	var t := "\n| Character | Moves used | Never used |\n|---|---|---|\n"
	var ids: Array = cover.keys()
	ids.sort()
	for id in ids:
		var all: Array = cover[id].all
		var never: Array = all.filter(func(m): return not cover[id].seen.has(m))
		never.sort()
		t += "| %s | %d of %d | %s |\n" % [id, all.size() - never.size(), all.size(), ", ".join(never) if not never.is_empty() else "none"]
	_out(t)


func _at() -> void:
	if names.is_empty() or not opts.has("tick"):
		_out("Give a recording name and --tick N.")
		failures += 1
		return
	var d := _load(names[0])
	if d.is_empty():
		return
	var tick := int(opts.tick)
	var before := int(opts.get("before", "2"))
	var keys: Array = str(opts.keys).split(",") if opts.has("keys") else (A.FOCUS_KEYS if "FOCUS_KEYS" in A else [])
	var ctx: Dictionary = A.setup(d.setup)
	var t := "## %s around tick %d\n\n" % [d.name, tick]
	for i in mini(tick + 1, d.inputs[0].size()):
		if i >= tick - before:
			t += "Tick %d, inputs %s\n%s" % [i, _inputs_text(d.inputs, i), _players_text(ctx, keys)]
		var mark: int = errlog.entries.size()
		_step(ctx, _tick_inputs(d.inputs, i), i)
		if i >= tick - before:
			for e in errlog.entries.slice(mark).slice(0, 3):
				t += "  ERROR during this tick: %s (%s%s)\n" % [e.msg, e.at, ", called from " + e.chain if e.chain != "" else ""]
	t += "After tick %d\n%s" % [tick, _players_text(ctx, keys)]
	_out(t)


func _players_text(ctx: Dictionary, keys: Array) -> String:
	var st: Dictionary = A.state(ctx)
	var t := ""
	var players: Array = st.get("players", [])
	for i in players.size():
		var p: Dictionary = players[i]
		var parts: PackedStringArray = []
		for k in (keys if not keys.is_empty() else p.keys()):
			if p.has(k) and not (p[k] is Dictionary or p[k] is Array):
				var v = p[k]
				if A.has_method("value_name"):
					v = A.value_name(k, v)
				parts.append("%s=%s" % [k, v])
		t += "  P%d: %s\n" % [i + 1, ", ".join(parts)]
	return t


func _import() -> void:
	var path: String = opts.get("file", names[0] if not names.is_empty() else "")
	var r: Dictionary = A.read_replay(path)
	if r.is_empty():
		_out("Could not read a replay from %s." % path)
		failures += 1
		return
	# replay the game's own file, comparing its checksums (taken at the START of each tick)
	var ctx: Dictionary = A.setup(r.setup)
	var hashes: Array = []
	var bad := -1
	var ticks: int = r.inputs[0].size()
	for t in ticks:
		if r.checks.has(t) and str(A.checksum(ctx)) != str(r.checks[t]) and bad < 0:
			bad = t
		_step(ctx, _tick_inputs(r.inputs, t), t)
		hashes.append(A.checksum(ctx))
	var name: String = opts.get("name", path.get_file().get_basename())
	var saved := _save(name, r.setup, [PackedInt64Array(r.inputs[0]), PackedInt64Array(r.inputs[1])], hashes, "imported from " + path.get_file())
	if bad >= 0:
		_out("Imported **%s**, but the game's replay no longer matches from tick %d: the rules changed since it was recorded, so the recording keeps today's behaviour as its reference." % [saved, bad])
	else:
		_out("Imported **%s** (%d ticks); the replay's own %d checksums all match." % [saved, ticks, r.checks.size()])


func _list() -> void:
	for n in _all_names():
		var d := _load(n)
		if d.is_empty():
			continue
		_out("- %s: %s vs %s on %s, %d ticks, %s (%s)" % [n, d.setup.p1, d.setup.p2, d.setup.stage, int(d.ticks), d.created, d.note])


func _each(fn: Callable) -> void:
	var list := names if not names.is_empty() else _all_names()
	if list.is_empty():
		_out("No recordings in %s. Make one with: record --p1 alex --p2 shrike --stage flat" % _abs(dir))
		failures += 1
		return
	for n in list:
		var d := _load(n)
		if d.is_empty():
			_out("- %s: not found or unreadable" % n)
			failures += 1
			continue
		errlog.where = n
		var mark: int = errlog.entries.size()
		fn.call(d)
		var e := _errors_since(mark, n)
		if e != "":
			_out(e)


# --- verify: behaviour changed? -------------------------------------------------

func _verify(d: Dictionary) -> bool:
	var res := _play(d.setup, d.inputs)
	var now: PackedInt64Array = res.hashes
	var ref: Array = d.hashes
	for t in mini(now.size(), ref.size()):
		if now[t] != int(ref[t]):
			_out("- **%s: behaviour changed** at tick %d of %d (inputs then: %s). Intended? Keep this as the new reference by recording again." % [d.name, t, ref.size(), _inputs_text(d.inputs, t)])
			failures += 1
			return false
	_out("- %s: unchanged, all %d tick hashes match." % [d.name, ref.size()])
	return true


# --- check: determinism -----------------------------------------------------------

func _check(d: Dictionary) -> bool:
	# Run 1 loads fresh data. Run 2 reuses run 1's character and stage Dictionaries, with whatever the sim cached
	# in them, the way a second match in the same session does. Both must give the same hash on every tick.
	var c1: Dictionary = A.setup(d.setup)
	var c2: Dictionary = {}
	var ticks: int = d.inputs[0].size()
	var h1 := PackedInt64Array()
	for t in ticks:
		_step(c1, _tick_inputs(d.inputs, t), t)
		h1.append(A.checksum(c1))
	c2 = A.setup(d.setup, c1)
	for t in ticks:
		_step(c2, _tick_inputs(d.inputs, t), t)
		var h2: int = A.checksum(c2)
		if h2 != h1[t]:
			# rebuild run 1's state at this tick to show which keys differ
			var c3: Dictionary = A.setup(d.setup)
			for k in t + 1:
				_step(c3, _tick_inputs(d.inputs, k), k)
			_out("- **%s: NOT deterministic**: the second run differs at tick %d (inputs %s). Keys that differ: %s" % [d.name, t, _inputs_text(d.inputs, t), _diff_text(A.state(c3), A.state(c2))])
			failures += 1
			return false
	_out("- %s: deterministic, two runs match on all %d ticks." % [d.name, ticks])
	return true


# --- rollback -----------------------------------------------------------------------

func _rollback(d: Dictionary) -> bool:
	var depth := maxi(int(opts.get("depth", "8")), 1)
	var every := maxi(int(opts.get("every", "5")), 1)
	var ticks: int = d.inputs[0].size()
	var ctx: Dictionary = A.setup(d.setup)
	var snaps := {}
	var straight := PackedInt64Array()
	for t in ticks:
		if t % every == 0:  # the checks below roll back to every `every`-th tick, so only those are kept
			snaps[t] = A.snapshot(ctx)  # state at the START of tick t
		_step(ctx, _tick_inputs(d.inputs, t), t)
		straight.append(A.checksum(ctx))
	var checked := 0
	for t in range(depth, ticks, every):
		var from := t - depth
		var r: Dictionary = A.setup(d.setup, ctx)
		# 1) predict: the other player is guessed to keep their last input, as rollback netcode does
		A.restore(r, snaps[from])
		var guess := _tick_inputs(d.inputs, maxi(from - 1, 0))
		for k in range(from, t + 1):
			var real := _tick_inputs(d.inputs, k)
			_step(r, [real[0], guess[1]], k)
		# 2) the real input arrives: load the saved state and re-simulate
		A.restore(r, snaps[from])
		for k in range(from, t + 1):
			_step(r, _tick_inputs(d.inputs, k), k)
		checked += 1
		if A.checksum(r) != straight[t]:
			var c3: Dictionary = A.setup(d.setup)
			for k in t + 1:
				_step(c3, _tick_inputs(d.inputs, k), k)
			_out("- **%s: rollback desync** at tick %d (rolled back %d ticks from tick %d). Keys that differ from the straight run: %s" % [d.name, t, depth, from, _diff_text(A.state(c3), A.state(r))])
			failures += 1
			return false
	_out("- %s: rollback-safe on %d checks (back %d ticks every %d ticks)." % [d.name, checked, depth, every])
	return true


# --- bench: faster or slower? ---------------------------------------------------------

func _bench(d: Dictionary) -> bool:
	var runs := int(opts.get("runs", "7"))
	var ticks: int = d.inputs[0].size()
	var per_tick: Array = []
	var same := true
	for r in runs + 1:
		var ctx: Dictionary = A.setup(d.setup)
		var frames: Array = []
		for t in ticks:
			frames.append(_tick_inputs(d.inputs, t))
		var t0 := Time.get_ticks_usec()
		for t in ticks:
			A.step(ctx, frames[t])  # (not through _step: this loop is timed)
		var us := Time.get_ticks_usec() - t0
		if A.checksum(ctx) != int(d.hashes[-1]):
			same = false
		if r > 0:  # the first run warms caches and is not counted
			per_tick.append(float(us) / ticks)
	per_tick.sort()
	var med: float = per_tick[per_tick.size() / 2]
	var spread: float = (per_tick[-1] - per_tick[0]) / 2.0
	var line := "- %s: **%.1f µs per tick** (median of %d runs, ±%.1f), %.2f%% of a 60 fps frame." % [d.name, med, runs, spread, med / 166.67]
	if not same:
		line += " Behaviour changed since the recording, so timings are of different work."
	var timing := {"recording": d.name, "ticks": ticks, "final_hash": int(d.hashes[-1]), "same": same, "samples": per_tick, "median": med,
		"created": Time.get_datetime_string_from_system(false, true), "engine": Engine.get_version_info().string}
	if opts.has("against"):
		line += " " + _compare(timing, opts.against)
	if opts.has("save"):
		var path := _abs(dir.path_join("timings").path_join("%s__%s.json" % [str(opts.save).validate_filename(), d.name]))
		var f := FileAccess.open(path, FileAccess.WRITE)
		f.store_string(JSON.stringify(timing))
		line += " Saved as '%s'." % opts.save
	_out(line)
	return true


func _compare(now: Dictionary, base_name: String) -> String:
	var path := _abs(dir.path_join("timings").path_join("%s__%s.json" % [base_name.validate_filename(), now.recording]))
	if not FileAccess.file_exists(path):
		return "Against '%s': not comparable (no saved timing for this recording)." % base_name
	var b = JSON.parse_string(FileAccess.get_file_as_string(path))
	if int(b.ticks) != int(now.ticks):
		return "Against '%s': not comparable (different recording length)." % base_name
	var bs: Array = b.samples
	bs.sort()
	var bmed: float = bs[bs.size() / 2]
	var diff: float = now.median - bmed
	var noise: float = maxf((bs[-1] - bs[0]) / 2.0 + (now.samples[-1] - now.samples[0]) / 2.0, bmed * 0.03)
	var behaviour := ""
	if not now.same or int(b.final_hash) != int(now.final_hash) or not bool(b.same):
		behaviour = " Behaviour changed as well, so part of the difference may be different work."
	if absf(diff) <= noise:
		return "Against '%s' (%.1f µs): **inconclusive**, the difference (%.1f µs) is within the noise (±%.1f).%s" % [base_name, bmed, diff, noise, behaviour]
	return "Against '%s' (%.1f µs): **%s, confirmed** by %.1f µs per tick (%.0f%%).%s" % [base_name, bmed, "slower" if diff > 0 else "faster", absf(diff), absf(diff) * 100.0 / bmed, behaviour]


func _suite() -> void:
	var list := names if not names.is_empty() else _all_names()
	if list.is_empty():
		_out("No recordings yet in %s." % _abs(dir))
		failures += 1
		return
	var rows := ""
	var save_report := report
	for n in list:
		var d := _load(n)
		if d.is_empty():
			continue
		errlog.where = n
		var mark: int = errlog.entries.size()
		var v := _verify(d)
		var c := _check(d)
		var r := _rollback(d)
		var e := _errors_since(mark, n)
		if e != "":
			_out(e)
		rows += "| %s | %s | %s | %s | %s |\n" % [n, "unchanged" if v else "CHANGED", "ok" if c else "FAIL", "ok" if r else "FAIL", "none" if e == "" else "%d" % (errlog.entries.size() - mark)]
	report = save_report + "| Recording | Behaviour | Determinism | Rollback | Script errors |\n|---|---|---|---|---|\n" + rows + "\n" + report.substr(save_report.length())
	print("\n" + rows)


# --- helpers ----------------------------------------------------------------------

func _inputs_text(inputs: Array, t: int) -> String:
	var parts: Array = []
	for k in range(maxi(t - 2, 0), t + 1):
		parts.append("t%d %s" % [k, str(_tick_inputs(inputs, k))])
	return ", ".join(parts)


func _diff_text(a: Dictionary, b: Dictionary) -> String:
	var out: Array = []
	_diff(a, b, "", out)
	if out.is_empty():
		return "none in the state itself (the difference is in data outside it)"
	return ", ".join(out.slice(0, 12)) + (" ..." if out.size() > 12 else "")


func _diff(a: Variant, b: Variant, path: String, out: Array) -> void:
	if out.size() > 40:
		return
	if a is Dictionary and b is Dictionary:
		var keys := {}
		for k in a:
			keys[k] = true
		for k in b:
			keys[k] = true
		for k in keys:
			_diff(a.get(k), b.get(k), path + ("." if path != "" else "") + str(k), out)
	elif a is Array and b is Array and a.size() == b.size():
		for i in a.size():
			_diff(a[i], b[i], "%s[%d]" % [path, i], out)
	elif typeof(a) != typeof(b) or a != b:
		out.append("%s (%s vs %s)" % [path, str(a).left(24), str(b).left(24)])
