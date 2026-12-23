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
##            A CPU hunt plays each match to its end (--ticks caps it: 18000 for the CPU, 7200 for random keys).
##            --keep adds each crash the CPU found to hunts.cfg, so suite reruns it from then on.
##   suite    verify + check + rollback on every recording, then the CPU regression seeds in hunts.cfg: the one command
##            to run before a commit (exit code 1 on any failure). --no-seeds skips the seeds; --with-tests BASE also runs
##            the game's tests against a saved baseline (see tests).
##   seeds    rerun only the CPU regression seeds in hunts.cfg. A recording replays inputs and never runs the CPU, so it
##            can't catch a crash in the CPU's own code; a seed replays the whole CPU match instead.
##   accept   keep the current behaviour of named recordings as their new reference: replays the same inputs twice, and
##            if both runs agree and raise no script errors, saves the new hashes and notes the change in the file
##            NAME [NAME...] [--reason TEXT]. Never runs without names.
##   tests    run the game's own tests (res://tests/test_*.gd, each in its own Godot process) with a time limit and
##            report pass, fail or timeout. --save NAME keeps the results; --against NAME reports only what changed
##            from pass to fail or fail to pass, and fails only on new failures. --limit SECONDS (180) --jobs N (2)
##            --match "test_cpu*" picks some tests.
##   at       replay one recording up to a tick and show each player's state just before and after it, to see why it broke
##            NAME --tick 2228 [--keys action,move,form] [--before 3]
##   dump     replay one recording and write the canonical full state after every tick as JSON lines (one JSON object
##            per line, keys sorted at every depth, through the adapter's dump()): NAME --out FILE [--from T] [--to T]
##   data     check the game's data files without playing: keys the sim needs, numbers the loader would cut, and names
##            that point at moves that don't exist (the rules come from the adapter's data_rules())
##   list     show the recordings
## Options for all:
##   --dir DIR      where recordings and timings live. Default: res://tests/willow in the game's project, so they can be
##                  committed with the game and every machine checks the same set; a game can change it in willow.cfg
##                  ([bench] dir="..."). --scratch is short for --dir user://willow, for throwaway runs.
##   --hash full    hash the whole state (every key, in a fixed order) instead of the game's own checksum. check and
##                  rollback then also say when the game's checksum missed a difference. Recordings keep the kind they
##                  were made with, and verify always uses it.
##   --adapter FILE (default bench/purgatory_adapter.gd next to this tool)
##   --out FILE     also write the report as Markdown (for dump, --out is where the JSON lines go instead)
##   --json FILE    also write the results as JSON (for the Willow report viewer and the app)
##   recording names after the command (default: all recordings).
## Recordings are never overwritten: a name that exists gets -2, -3 ... added. Replays never write recordings.
## A recording made with --driver cpu or mixed is replayed once without the driver before it is saved; if the replay
## differs, the driver changed the sim (itself a finding) and the recording keeps the replay's hashes.

class ErrLog extends Logger:
	## Collects script errors raised inside the game's code while the bench runs it (Godot 4.5+ loggers).
	const MAX := 5000
	var entries: Array = []
	var dropped := 0   # errors past MAX, counted but not kept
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
		if entries.size() < MAX:
			entries.append({"where": where, "tick": tick, "at": "%s:%d" % [file, line], "func": function, "msg": rationale if rationale != "" else code, "chain": " < ".join(chain)})
		else:
			dropped += 1
		_lock.unlock()

var A                  # the game adapter
var errlog := ErrLog.new()
var dir := "res://tests/willow"
var hash_mode := "game"  # "game": the game's checksum; "full": every key of the state
var results := {"recordings": {}, "recorded": [], "hunt": {}, "coverage": {}, "seeds": [], "tests": {}}  # what --json writes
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
	dir = _default_dir()
	if opts.has("scratch"):
		dir = "user://willow"
	dir = opts.get("dir", dir)
	hash_mode = opts.get("hash", "game")
	if not hash_mode in ["game", "full"]:
		printerr("willow bench: --hash is game or full")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(_abs(dir.path_join("recordings")))
	DirAccess.make_dir_recursive_absolute(_abs(dir.path_join("timings")))
	if dir.begins_with("res://") and not FileAccess.file_exists(_abs(dir.path_join(".gdignore"))):
		# keeps the editor from importing the recordings and exports from shipping them
		var gi := FileAccess.open(_abs(dir.path_join(".gdignore")), FileAccess.WRITE)
		if gi:
			gi.close()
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
		"data": _data()
		"at": _at()
		"dump": _dump()
		"seeds": _run_seeds()
		"accept": _accept()
		"tests": _tests(opts.get("against", ""))
		_:
			_usage()
			failures += 1
	if errlog.dropped > 0:
		_out("\n%d more script errors were raised but not kept: the log holds the first %d." % [errlog.dropped, ErrLog.MAX])
	if opts.has("out") and cmd != "dump":  # dump's --out is its JSON lines file, not the Markdown report
		var f := FileAccess.open(opts.out, FileAccess.WRITE)
		if f:
			f.store_string(report)
	if opts.has("json"):
		_write_json(cmd)
	_out("\nRESULT: %s" % ("FAIL (%d)" % failures if failures > 0 else "PASS"))
	quit(1 if failures > 0 else 0)


## Where recordings live when --dir isn't given: willow.cfg's [bench] dir, else res://tests/willow.
func _default_dir() -> String:
	var cf := ConfigFile.new()
	var d := "res://tests/willow"
	if cf.load("res://willow.cfg") == OK:
		d = str(cf.get_value("bench", "dir", d))
	# recordings made before this default moved are still in user://willow: say so once, rather than look empty
	if not opts.has("dir") and not opts.has("scratch") and d != "user://willow":
		var here := DirAccess.open(_abs(d.path_join("recordings")))
		var old := DirAccess.open(ProjectSettings.globalize_path("user://willow/recordings"))
		if (here == null or here.get_files().is_empty()) and old != null and not old.get_files().is_empty():
			print("Note: recordings now live in %s (committed with the game). Older ones are in user://willow: use --scratch to read them, or copy them over." % d)
	return d


func _write_json(cmd: String) -> void:
	var d := {"willow_bench": 1, "command": cmd, "game": A.NAME, "created": Time.get_datetime_string_from_system(false, true),
		"engine": Engine.get_version_info().string, "dir": dir, "hash": hash_mode, "failures": failures,
		"dropped_errors": errlog.dropped, "recordings": results.recordings.values(), "recorded": results.recorded,
		"hunt": results.hunt, "coverage": results.coverage, "data": results.get("data", {}), "seeds": results.seeds,
		"tests": results.tests}
	var f := FileAccess.open(opts.json, FileAccess.WRITE)
	if f == null:
		printerr("willow bench: cannot write " + str(opts.json))
		failures += 1
		return
	f.store_string(JSON.stringify(d, "\t"))


## The JSON results for one recording, made on first use.
func _res(name: String) -> Dictionary:
	if not results.recordings.has(name):
		results.recordings[name] = {"recording": name}
	return results.recordings[name]


## The state hash this run compares by: the game's checksum, or (--hash full) every key of the state in a fixed order.
func _hash(ctx: Dictionary, mode: String = "") -> int:
	if (mode if mode != "" else hash_mode) == "game":
		return A.checksum(ctx)
	var hc := HashingContext.new()
	hc.start(HashingContext.HASH_MD5)
	hc.update(var_to_bytes(_canon(A.state(ctx))))
	return hc.finish().decode_s64(0)


## A copy of v with every Dictionary turned into its [key, value] pairs sorted by key, so key order can't change the hash.
func _canon(v: Variant) -> Variant:
	if v is Dictionary:
		var keys: Array = v.keys()
		keys.sort_custom(func(a, b): return str(a) < str(b))
		var out: Array = []
		for k in keys:
			out.append([k, _canon(v[k])])
		return out
	if v is Array:
		return v.map(_canon)
	return v


func _usage() -> void:
	print("usage: godot --headless --path GAME --script .../willow_bench.gd -- record|import|verify|check|rollback|bench|suite|seeds|accept|tests|hunt|at|dump|data|list [names] [--options]")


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
	if not d.has("hash"):
		d.hash = "game"  # recordings made before --hash existed
	return d


## Saves a new recording; never replaces an existing file.
func _save(name: String, setup: Dictionary, inputs: Array, hashes: Array, note: String, mode: String = "", extra: Dictionary = {}) -> String:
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
	var safe := _safe(hashes)
	var d := {"willow_recording": 1, "game": A.NAME, "name": final, "created": Time.get_datetime_string_from_system(false, true),
		"setup": setup, "players": inputs.size(), "ticks": ticks, "runs": runs, "hashes": safe, "note": note,
		"hash": mode if mode != "" else hash_mode}
	d.merge(extra)
	var f := FileAccess.open(_abs(_rec_path(final)), FileAccess.WRITE)
	if f == null:
		_out("- **Could not save %s**: %s" % [final, error_string(FileAccess.get_open_error())])
		failures += 1
		return final
	f.store_string(JSON.stringify(d))
	f.close()
	results.recorded.append({"recording": final, "setup": setup, "ticks": ticks, "note": note})
	return final


## JSON numbers are doubles: a hash past 2^53 would come back changed, and every verify would fail at tick 0.
func _safe(hashes: Variant) -> Array:
	return Array(hashes).map(func(h): return h if absi(int(h)) < (1 << 53) else str(h))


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
	var listed: Array = []
	for k in kinds:
		parts.append("%s, %d times, first at tick %d" % [k, kinds[k][0], kinds[k][1]])
		listed.append({"error": k, "times": kinds[k][0], "first_tick": kinds[k][1]})
	if results.recordings.has(label) or _all_names().has(label):
		_res(label).errors = {"count": es.size(), "kinds": listed}
	return "- **%s: %d script errors** while running the game's code: %s" % [label, es.size(), "; ".join(parts.slice(0, 4))]


func _tick_inputs(inputs: Array, t: int) -> Array:
	var out := []
	for p in inputs.size():
		out.append(int(inputs[p][t]) if t < inputs[p].size() else 0)
	return out


## Plays a whole recording; returns the hash after every tick.
func _play(setup: Dictionary, inputs: Array, share: Dictionary = {}, mode: String = "") -> Dictionary:
	var ctx: Dictionary = A.setup(setup, share)
	var hashes := PackedInt64Array()
	var ticks: int = inputs[0].size()
	for t in ticks:
		_step(ctx, _tick_inputs(inputs, t), t)
		hashes.append(_hash(ctx, mode))
	return {"ctx": ctx, "hashes": hashes}


## Check setups before playing any of them, so a misspelt name stops the run at once with a plain message.
func _bad_setups(setups: Array) -> bool:
	if not A.has_method("setup_problem"):
		return false
	var seen := {}
	for m in setups:
		var why: String = A.setup_problem(m)
		if why != "" and not seen.has(why):
			seen[why] = true
			_out("- **Can't play this setup:** " + why)
			failures += 1
	return not seen.is_empty()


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
	if _bad_setups([setup]):
		return
	var mark: int = errlog.entries.size()
	var res := _play_driven(setup, ticks, driver, seed_v, hold)
	if res.is_empty():
		return
	var tag := "" if driver == "random" else "_" + driver
	var name: String = opts.get("name", "%s_vs_%s_%s%s_s%d" % [setup.p1, setup.p2, setup.stage, tag, seed_v])
	var note := "%s inputs, seed %d, held %d ticks" % [driver, seed_v, hold]
	var clean := _driver_free(setup, res, driver)
	if clean.differs >= 0:
		note += "; the driver changed the sim from tick %d, so these are the hashes of a replay without it" % clean.differs
	var hashes: Array = Array(clean.hashes)
	var saved := _save(name, setup, res.inputs, hashes, note)
	_out("Recorded **%s**: %s vs %s on %s, %d ticks%s. Stocks lost: %s." % [saved, setup.p1, setup.p2, setup.stage, hashes.size(),
		", the match ended there" if A.finished(res.ctx) else "", res.lost])
	if clean.differs >= 0:
		_out(_driver_text(saved, clean.differs))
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
	var ticks := int(opts.get("ticks", "7200" if driver == "random" else "18000"))
	var hold := int(opts.get("hold", "6"))
	var skill := str(opts.get("skill", "0.8"))
	var longest := [0, -1]  # ticks, seed
	var capped := 0          # matches still going when --ticks ran out
	var kept := 0
	var found := 0
	var played := 0
	var total_ticks := 0
	var kos := 0
	var cover := {}
	var crashes: Array = []
	var all: Array = []
	for p in p1s:
		for q in p2s:
			for st in stages:
				var m := base.duplicate()
				m.p1 = p
				m.p2 = q
				m.stage = st
				all.append(m)
	if _bad_setups(all):
		return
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
		if res.hashes.size() > longest[0]:
			longest = [res.hashes.size(), sd]
		if not A.finished(res.ctx):
			capped += 1
		for n in res.lost:
			kos += int(n)
		if errlog.entries.size() > mark:
			var tag := "" if driver == "random" else "_" + driver
			var errs: Array = errlog.entries.slice(mark)
			var clean := _driver_free(setup, res, driver)
			var note := "hunt (%s): raised script errors, seed %d" % [driver, sd]
			if clean.differs >= 0:
				note += "; the driver changed the sim from tick %d, so these are the hashes of a replay without it" % clean.differs
			# the exact command that plays this match again, whatever lists the hunt was given
			var command := "hunt --driver %s --p1 %s --p2 %s --stage %s --seeds %d-%d --ticks %d --stocks %d --hold %d%s" % [
				driver, setup.p1, setup.p2, setup.stage, sd, sd, ticks, int(setup.stocks), hold, "" if driver == "random" else " --skill " + skill]
			var name := _save("hunt_%s_vs_%s_%s%s_s%d" % [setup.p1, setup.p2, setup.stage, tag, sd], setup, res.inputs, Array(clean.hashes), note, "",
				{"command": command, "driver": driver, "seed": sd})
			found += 1
			var e := _errors_since(mark, name)
			_out(e)
			if clean.differs >= 0:
				_out(_driver_text(name, clean.differs))
			if driver != "random" and clean.errors == 0:
				_out("  The errors came from the CPU's own code, so a replay (verify, suite) won't raise them. To see them again: `%s`. Add it to hunts.cfg (hunt --keep) so suite reruns it." % command)
			if driver != "random" and opts.has("keep"):
				if _keep_seed(name, setup, sd, driver, ticks, hold, float(skill), "%s (%s)" % [errs[0].msg, errs[0].at]):
					kept += 1
			crashes.append({"recording": name, "seed": sd, "setup": setup, "errors": errs.size(), "first_tick": int(errs[0].tick),
				"first": "%s (%s)" % [errs[0].msg, errs[0].at], "chain": errs[0].chain, "driver_changed_sim_at": clean.differs,
				"replay_errors": clean.errors, "command": command,
				"at": "at %s --tick %d" % [name, int(errs[0].tick)]})
	_out("Hunted %d matches (%s, %d ticks in all, %d stocks taken) in %.0f s; %d raised script errors and were kept as recordings." % [
		played, driver, total_ticks, kos, (Time.get_ticks_msec() - t0) / 1000.0, found])
	if played > 0:
		_out("Longest match: %d ticks (seed %d). %s" % [longest[0], longest[1],
			"Every match ended before the %d-tick cap." % ticks if capped == 0 else "%d matches were still going at the %d-tick cap; raise --ticks to play them out." % [capped, ticks]])
	if kept > 0:
		_out("Added %d CPU crashes to %s, so suite reruns them." % [kept, _seeds_path()])
	results.hunt = {"driver": driver, "seeds": range_txt, "played": played, "ticks": total_ticks, "stocks_taken": kos, "found": found, "crashes": crashes,
		"longest": {"ticks": longest[0], "seed": longest[1]}, "capped": capped, "tick_cap": ticks}
	_out_coverage(cover)


## A driven match's hashes are taken while the driver (the game's CPU) runs, and the CPU may write into data the sim
## reads. Replays never run the driver, so replay the inputs once without it: if that differs, the driver changed the
## sim, and the recording must keep the replay's hashes or verify would report a change that isn't one.
## Returns {hashes, differs: first tick that differs or -1, errors: script errors during the replay}.
func _driver_free(setup: Dictionary, res: Dictionary, driver: String) -> Dictionary:
	if driver == "random":
		return {"hashes": res.hashes, "differs": -1, "errors": 0}
	var mark: int = errlog.entries.size()
	var where := errlog.where
	errlog.where = where + " (replay without the driver)"
	var again := _play(setup, res.inputs)
	errlog.where = where
	var errors: int = errlog.entries.size() - mark
	errlog.entries.resize(mark)  # the driven run already reported its errors; these are a repeat or the driver's doing
	var first := -1
	for t in mini(again.hashes.size(), res.hashes.size()):
		if again.hashes[t] != res.hashes[t]:
			first = t
			break
	return {"hashes": again.hashes if first >= 0 else res.hashes, "differs": first, "errors": errors}


func _driver_text(name: String, tick: int) -> String:
	return "- **%s: the CPU driver changed the sim** from tick %d: replaying the same inputs without it gives different results, so the CPU writes into data the sim reads. The recording keeps the replay's hashes. Run `at %s --tick %d` to see where." % [name, tick, name, tick]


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
		hashes.append(_hash(ctx))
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
		results.coverage[id] = {"used": all.size() - never.size(), "total": all.size(), "never": never}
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


## Replays one recording and writes the game's canonical full state after every tick as JSON lines: one JSON object
## per line, keys sorted at every depth (through the adapter's dump()). Diff two dumps to find the first differing
## field, not just the first differing checksum.
func _dump() -> void:
	if names.is_empty() or not opts.has("out"):
		_out("Give a recording name and --out FILE, e.g. `dump flat_cpu --out dump.jsonl`.")
		failures += 1
		return
	if names.size() > 1:
		_out("dump writes one recording at a time; got %d names." % names.size())
		failures += 1
		return
	if not A.has_method("dump"):
		_out("This game's adapter has no dump(), so there is no canonical state to write.")
		failures += 1
		return
	var d := _load(names[0])
	if d.is_empty():
		_out("- %s: not found or unreadable" % names[0])
		failures += 1
		return
	if _bad_setups([d.setup]):
		return
	var out_path := _abs(str(opts.out))
	var parent := out_path.get_base_dir()
	if parent != "":
		DirAccess.make_dir_recursive_absolute(parent)
	var f := FileAccess.open(out_path, FileAccess.WRITE)
	if f == null:
		_out("- **Could not write %s**: %s" % [opts.out, error_string(FileAccess.get_open_error())])
		failures += 1
		return
	errlog.where = d.name
	var mark: int = errlog.entries.size()
	var ctx: Dictionary = A.setup(d.setup)
	var ticks: int = d.inputs[0].size()
	# --from / --to: write only those ticks (the replay still runs from the start; writing is what costs)
	var from: int = clampi(int(opts.get("from", 0)), 0, ticks)
	var to: int = clampi(int(opts.get("to", ticks - 1)), from, maxi(ticks - 1, 0))
	for t in mini(ticks, to + 1):
		_step(ctx, _tick_inputs(d.inputs, t), t)
		if t >= from:
			f.store_line(JSON.stringify(A.dump(ctx), "", true, true))
	f.close()
	if from == 0 and to == ticks - 1:
		_out("- %s: dumped %d ticks to %s." % [d.name, ticks, opts.out])
	else:
		_out("- %s: dumped ticks %d to %d to %s." % [d.name, from, to, opts.out])
	_res(d.name).dump = {"out": str(opts.out), "ticks": ticks, "from": from, "to": to}
	var e := _errors_since(mark, d.name)
	if e != "":
		_out(e)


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
		hashes.append(_hash(ctx))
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
	var res := _play(d.setup, d.inputs, {}, d.hash)  # always the kind of hash the recording was made with
	var now: PackedInt64Array = res.hashes
	var ref: Array = d.hashes
	var r := _res(d.name)
	r.ticks = ref.size()
	for t in mini(now.size(), ref.size()):
		if now[t] != int(ref[t]):
			_out("- **%s: behaviour changed** at tick %d of %d (inputs then: %s). Intended? Keep it as the new reference with `accept %s --reason \"...\"`." % [d.name, t, ref.size(), _inputs_text(d.inputs, t), d.name])
			failures += 1
			r.verify = {"ok": false, "tick": t}
			return false
	_out("- %s: unchanged, all %d tick hashes match." % [d.name, ref.size()])
	r.verify = {"ok": true}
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
		h1.append(_hash(c1))
	c2 = A.setup(d.setup, c1)
	for t in ticks:
		_step(c2, _tick_inputs(d.inputs, t), t)
		var h2: int = _hash(c2)
		if h2 != h1[t]:
			# rebuild run 1's state at this tick to show which keys differ
			var c3: Dictionary = A.setup(d.setup)
			for k in t + 1:
				_step(c3, _tick_inputs(d.inputs, k), k)
			var keys := _diff_text(A.state(c3), A.state(c2))
			_out("- **%s: NOT deterministic**: the second run differs at tick %d (inputs %s). Keys that differ: %s%s" % [d.name, t, _inputs_text(d.inputs, t), keys, _missed(c3, c2)])
			failures += 1
			_res(d.name).check = {"ok": false, "tick": t, "keys": keys, "checksum_missed": hash_mode == "full" and A.checksum(c3) == A.checksum(c2)}
			return false
	_out("- %s: deterministic, two runs match on all %d ticks." % [d.name, ticks])
	_res(d.name).check = {"ok": true}
	return true


## With --hash full: says when the game's own checksum agrees although the state differs, i.e. it doesn't cover those keys.
func _missed(a: Dictionary, b: Dictionary) -> String:
	if hash_mode == "full" and A.checksum(a) == A.checksum(b):
		return ". **The game's own checksum is the same for both, so it doesn't cover these keys**: online play would not notice this desync."
	return ""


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
		straight.append(_hash(ctx))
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
		if _hash(r) != straight[t]:
			var c3: Dictionary = A.setup(d.setup)
			for k in t + 1:
				_step(c3, _tick_inputs(d.inputs, k), k)
			var keys := _diff_text(A.state(c3), A.state(r))
			_out("- **%s: rollback desync** at tick %d (rolled back %d ticks from tick %d). Keys that differ from the straight run: %s%s" % [d.name, t, depth, from, keys, _missed(c3, r)])
			failures += 1
			_res(d.name).rollback = {"ok": false, "tick": t, "from": from, "keys": keys, "checksum_missed": hash_mode == "full" and A.checksum(c3) == A.checksum(r)}
			return false
	_out("- %s: rollback-safe on %d checks (back %d ticks every %d ticks)." % [d.name, checked, depth, every])
	_res(d.name).rollback = {"ok": true, "checks": checked, "depth": depth, "every": every}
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
		if _hash(ctx, d.hash) != int(d.hashes[-1]):
			same = false
		if r > 0:  # the first run warms caches and is not counted
			per_tick.append(float(us) / ticks)
	per_tick.sort()
	var med: float = per_tick[per_tick.size() / 2]
	var spread: float = (per_tick[-1] - per_tick[0]) / 2.0
	var line := "- %s: **%.1f µs per tick** (median of %d runs, ±%.1f), %.2f%% of a 60 fps frame." % [d.name, med, runs, spread, med / 166.67]
	if not same:
		line += " Behaviour changed since the recording, so timings are of different work."
	var timing := {"recording": d.name, "ticks": ticks, "final_hash": str(d.hashes[-1]), "same": same, "samples": per_tick, "median": med,
		"created": Time.get_datetime_string_from_system(false, true), "engine": Engine.get_version_info().string}
	_res(d.name).bench = {"median_us": med, "spread_us": spread, "runs": runs, "same_behaviour": same}
	if opts.has("against"):
		var cmp := _compare(timing, opts.against)
		line += " " + cmp
		_res(d.name).bench.against = {"name": opts.against, "verdict": cmp}
	if opts.has("save"):
		var path := _abs(dir.path_join("timings").path_join("%s__%s.json" % [str(opts.save).validate_filename(), d.name]))
		var f := FileAccess.open(path, FileAccess.WRITE)
		if f == null:
			line += " Could not save the timing (%s)." % error_string(FileAccess.get_open_error())
		else:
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
	if not opts.has("no-seeds"):
		_run_seeds()
	if opts.has("with-tests"):
		_tests(str(opts["with-tests"]))


# --- seeds: CPU regression matches ---------------------------------------------------

## hunts.cfg sits next to the recordings. One section per seed; every key is what `hunt` needs to play that match again:
##   [s13_char2_vs_char2_shallow]
##   p1="char2" p2="char2" stage="shallow" seed=13 driver="cpu" ticks=18000 stocks=-1 hold=6 skill=0.8 why="..."
func _seeds_path() -> String:
	return dir.path_join("hunts.cfg")


## Adds one CPU crash to hunts.cfg. Returns false when that match is already there.
func _keep_seed(rec: String, setup: Dictionary, sd: int, driver: String, ticks: int, hold: int, skill: float, why: String) -> bool:
	var cf := ConfigFile.new()
	cf.load(_abs(_seeds_path()))  # a missing file just means no seeds yet
	var sec := ("s%d_%s_vs_%s_%s" % [sd, setup.p1, setup.p2, setup.stage]).validate_filename()
	if driver != "cpu":
		sec += "_" + driver
	if cf.has_section(sec):
		return false
	for kv in [["p1", setup.p1], ["p2", setup.p2], ["stage", setup.stage], ["seed", sd], ["driver", driver], ["ticks", ticks],
			["stocks", int(setup.stocks)], ["hold", hold], ["skill", skill], ["recording", rec], ["why", why],
			["added", Time.get_date_string_from_system()]]:
		cf.set_value(sec, kv[0], kv[1])
	return cf.save(_abs(_seeds_path())) == OK


## Replays every CPU regression seed in hunts.cfg (or the named ones, for `seeds NAME`). A seed fails when its match
## raises script errors again. A recording can't catch these: it replays inputs, and the crashes were in the CPU's code.
func _run_seeds() -> void:
	var path := _abs(_seeds_path())
	var cf := ConfigFile.new()
	if not FileAccess.file_exists(path) or cf.load(path) != OK:
		_out("\nNo CPU regression seeds yet (%s). A CPU hunt with --keep adds each crash it finds." % _seeds_path())
		return
	var secs: Array = Array(cf.get_sections())
	if not names.is_empty() and OS.get_cmdline_user_args()[0] == "seeds":
		var missing := names.filter(func(n): return not secs.has(n))
		for n in missing:
			_out("- %s: no such seed in hunts.cfg" % n)
			failures += 1
		secs = secs.filter(func(s): return names.has(s))
	if secs.is_empty():
		return
	var setups: Array = []
	for s in secs:
		var m: Dictionary = A.default_setup().duplicate()
		m.p1 = cf.get_value(s, "p1", m.p1)
		m.p2 = cf.get_value(s, "p2", m.p2)
		m.stage = cf.get_value(s, "stage", m.stage)
		m.stocks = int(cf.get_value(s, "stocks", -1))
		setups.append(m)
	if _bad_setups(setups):
		return
	var skill_was = opts.get("skill")
	var rows := ""
	var t0 := Time.get_ticks_msec()
	for i in secs.size():
		var s: String = secs[i]
		var driver: String = cf.get_value(s, "driver", "cpu")
		var ticks := int(cf.get_value(s, "ticks", 18000))
		opts.skill = str(cf.get_value(s, "skill", 0.8))
		errlog.where = "seed " + s
		var mark: int = errlog.entries.size()
		var res := _play_driven(setups[i], ticks, driver, int(cf.get_value(s, "seed", 1)), int(cf.get_value(s, "hold", 6)))
		if res.is_empty():
			break
		var ended: bool = A.finished(res.ctx)
		var errs: Array = errlog.entries.slice(mark)
		var e := _errors_since(mark, s)  # counts the failure
		if e != "":
			_out(e)
		rows += "| %s | %s vs %s, %s | %d%s | %s |\n" % [s, setups[i].p1, setups[i].p2, setups[i].stage, res.hashes.size(),
			"" if ended else " (cap)", "none" if errs.is_empty() else "%d, first at tick %d" % [errs.size(), int(errs[0].tick)]]
		results.seeds.append({"seed": s, "setup": setups[i], "ticks": res.hashes.size(), "ended": ended, "errors": errs.size(),
			"first": "" if errs.is_empty() else "%s (%s)" % [errs[0].msg, errs[0].at], "why": cf.get_value(s, "why", "")})
	if skill_was == null:
		opts.erase("skill")
	else:
		opts.skill = skill_was
	_out("\nCPU regression seeds (%d, %.0f s): each replays a whole CPU match that once raised script errors.\n\n| Seed | Match | Ticks | Script errors |\n|---|---|---|---|\n%s" % [
		results.seeds.size(), (Time.get_ticks_msec() - t0) / 1000.0, rows])


# --- accept: keep the new behaviour as the reference ----------------------------------

## For a change that was meant: replays the recording's own inputs twice, and only if both runs agree and raise no
## script errors, writes their hashes into the same file and adds a line to its history. Never runs without names.
func _accept() -> void:
	if names.is_empty():
		_out("accept needs the names of the recordings to accept, e.g. `accept punch_ring_cpu --reason \"new dash speed\"`. It never accepts every recording at once.")
		failures += 1
		return
	var reason: String = opts.get("reason", "")
	for n in names:
		var d := _load(n)
		if d.is_empty():
			_out("- %s: not found or unreadable" % n)
			failures += 1
			continue
		errlog.where = n + " (accept)"
		var mark: int = errlog.entries.size()
		var a := _play(d.setup, d.inputs, {}, d.hash)
		var b := _play(d.setup, d.inputs, {}, d.hash)
		var e := _errors_since(mark, n)
		if e != "":
			_out(e)
			_out("- **%s: not accepted**: the replay raised script errors, so the new behaviour may be a crash, not a change." % n)
			continue
		if a.hashes != b.hashes:
			var t := 0
			while t < a.hashes.size() and a.hashes[t] == b.hashes[t]:
				t += 1
			_out("- **%s: not accepted**: two replays of the same inputs differ at tick %d, so there is no one behaviour to keep. Run `check %s`." % [n, t, n])
			failures += 1
			continue
		var ref: Array = d.hashes
		var first := -1
		for t in mini(a.hashes.size(), ref.size()):
			if a.hashes[t] != int(ref[t]):
				first = t
				break
		if first < 0 and a.hashes.size() == ref.size():
			_out("- %s: unchanged, nothing to accept." % n)
			continue
		if first < 0:
			first = mini(a.hashes.size(), ref.size())
		var path := _abs(_rec_path(n))
		var raw = JSON.parse_string(FileAccess.get_file_as_string(path))
		raw.hashes = _safe(a.hashes)
		var hist: Array = raw.get("history", [])
		hist.append({"accepted": Time.get_datetime_string_from_system(false, true), "reason": reason, "first_changed_tick": first,
			"ticks": ref.size()})
		raw.history = hist
		var f := FileAccess.open(path, FileAccess.WRITE)
		if f == null:
			_out("- **Could not save %s**: %s" % [n, error_string(FileAccess.get_open_error())])
			failures += 1
			continue
		f.store_string(JSON.stringify(raw))
		f.close()
		_out("- %s: accepted. Behaviour now differs from tick %d of %d (inputs then: %s); the new hashes are the reference%s." % [
			n, first, ref.size(), _inputs_text(d.inputs, mini(first, d.inputs[0].size() - 1)), "" if reason == "" else " (" + reason + ")"])
		_res(n).accepted = {"first_changed_tick": first, "reason": reason}


# --- tests: the game's own test scripts ----------------------------------------------

func _tests_path(base: String) -> String:
	return dir.path_join("test_baselines").path_join(base.validate_filename() + ".json")


## Runs res://tests/test_*.gd, each in its own headless Godot, a few at a time. A test passes when it exits 0 and
## prints no FAIL line (a "FAILS: N" summary counts when N > 0) and no script error; it times out after --limit seconds. With a baseline (--against), only
## changes are reported and only new failures fail the run, so tests that already failed don't hide new ones.
func _tests(against: String) -> void:
	var limit := float(opts.get("limit", "180"))
	var jobs := maxi(int(opts.get("jobs", "2")), 1)
	var pattern: String = opts.get("match", "test_*.gd")
	if not pattern.ends_with(".gd"):
		pattern += ".gd"
	var files: Array = []
	var td := DirAccess.open(_abs("res://tests"))
	if td:
		for f in td.get_files():
			if f.match(pattern) and f.begins_with("test_"):
				files.append(f)
	files.sort()
	if files.is_empty():
		_out("\nNo tests match res://tests/%s." % pattern)
		failures += 1
		return
	var base := {}
	if against != "":
		var bp := _abs(_tests_path(against))
		var bd = JSON.parse_string(FileAccess.get_file_as_string(bp)) if FileAccess.file_exists(bp) else null
		if not (bd is Dictionary):
			_out("\nNo saved test baseline %s (%s). Make one with `tests --save %s`." % [against, _tests_path(against), against])
			failures += 1
			return
		base = bd.results
	var exe := OS.get_executable_path()
	var proj := ProjectSettings.globalize_path("res://")
	var out := {}
	var running: Array = []  # {file, pid, pipes, text, start}
	var queue := files.duplicate()
	var t0 := Time.get_ticks_msec()
	_out("\nRunning %d game tests, %d at a time, %d s limit each..." % [files.size(), jobs, int(limit)])
	while not queue.is_empty() or not running.is_empty():
		while running.size() < jobs and not queue.is_empty():
			var f: String = queue.pop_front()
			var p := OS.execute_with_pipe(exe, ["--headless", "--path", proj, "--script", "res://tests/" + f], false)
			if p.is_empty():
				out[f] = {"outcome": "fail", "secs": 0.0, "why": "could not start Godot"}
				continue
			running.append({"file": f, "pid": p.pid, "pipes": [p.stdio, p.stderr], "text": "", "start": Time.get_ticks_msec()})
		OS.delay_msec(40)
		for r in running.duplicate():
			for pipe in r.pipes:
				var chunk: PackedByteArray = pipe.get_buffer(1 << 16)
				if chunk.size() > 0 and r.text.length() < 400000:
					r.text += chunk.get_string_from_utf8()
			var secs: float = (Time.get_ticks_msec() - r.start) / 1000.0
			if OS.is_process_running(r.pid):
				if secs > limit:
					OS.kill(r.pid)
					out[r.file] = {"outcome": "timeout", "secs": snappedf(secs, 0.1), "why": "still running after %d s" % int(limit)}
					running.erase(r)
				continue
			for pipe in r.pipes:
				var rest: PackedByteArray = pipe.get_buffer(1 << 20)
				r.text += rest.get_string_from_utf8()
			var code: int = OS.get_process_exit_code(r.pid)
			out[r.file] = _test_outcome(r.text, code, secs)
			running.erase(r)
	var counts := {"pass": 0, "fail": 0, "timeout": 0}
	for f in out:
		counts[out[f].outcome] += 1
	var lines: Array = []
	var newly_bad := 0
	if against != "":
		for f in files:
			var now: String = out[f].outcome
			var was: String = base[f].outcome if base.has(f) else ""
			if was == now:
				continue
			if was == "":
				lines.append("- %s: new test, %s%s" % [f, now, "" if now == "pass" else ": " + out[f].why])
				if now != "pass":
					newly_bad += 1
			elif now == "pass":
				lines.append("- %s: now passes (was %s)" % [f, was])
			elif was == "pass":
				lines.append("- **%s: now %s** (passed in %s): %s" % [f, "fails" if now == "fail" else "times out", against, out[f].why])
				newly_bad += 1
			else:
				lines.append("- %s: was %s, now %s" % [f, was, now])
		for f in base:
			if not out.has(f) and pattern == "test_*.gd":
				lines.append("- %s: in %s but no longer in res://tests" % [f, against])
		failures += newly_bad
		_out("Game tests: %d pass, %d fail, %d time out (%.0f s). Against %s: %s" % [counts.pass, counts.fail, counts.timeout,
			(Time.get_ticks_msec() - t0) / 1000.0, against, "no changes." if lines.is_empty() else "%d changes, %d new failures." % [lines.size(), newly_bad]])
	else:
		for f in files:
			if out[f].outcome != "pass":
				lines.append("- **%s: %s**: %s" % [f, out[f].outcome, out[f].why])
		_out("Game tests: %d pass, %d fail, %d time out (%.0f s)." % [counts.pass, counts.fail, counts.timeout, (Time.get_ticks_msec() - t0) / 1000.0])
		if not opts.has("save"):
			failures += counts.fail + counts.timeout
	if not lines.is_empty():
		_out("\n".join(lines))
	results.tests = {"against": against, "counts": counts, "results": out, "changes": lines.size(), "new_failures": newly_bad}
	if opts.has("save"):
		var sp := _tests_path(str(opts.save))
		DirAccess.make_dir_recursive_absolute(_abs(sp.get_base_dir()))
		var f := FileAccess.open(_abs(sp), FileAccess.WRITE)
		if f:
			f.store_string(JSON.stringify({"saved": Time.get_datetime_string_from_system(false, true), "results": out}, "\t"))
			f.close()
			_out("Saved these results as test baseline %s (%s)." % [opts.save, sp])


## pass, fail or timeout for one finished test, with the first line that explains a failure.
func _test_outcome(text: String, code: int, secs: float) -> Dictionary:
	var why := ""
	for line in text.split("\n"):
		var l := line.strip_edges()
		# "FAIL ..." or "FAIL: ..." is one failed check; "FAILS: 0" is a summary that counts them
		var bad := l.begins_with("FAIL ") or l.begins_with("FAIL:") or l == "FAIL" or l.begins_with("SCRIPT ERROR") \
			or l.begins_with("Parse Error") or l.begins_with("ERROR: Failed to load script")
		if (l.begins_with("FAILS:") or l.begins_with("FAILS ")) and l.substr(6).strip_edges().to_int() > 0:
			bad = true
		if bad:
			why = l.substr(0, 200)
			break
	if why == "" and code != 0:
		why = "exit code %d" % code
	return {"outcome": "pass" if why == "" else "fail", "secs": snappedf(secs, 0.1), "why": why}


# --- data: lint the game's data files ------------------------------------------------

## Checks every data file the adapter names against its rules. A rule's "at" is a path into the file: words are keys,
## "*" is every key of a Dictionary, and "[]" after a word is every item of that Array, e.g. "moves.*.hitboxes[]".
## See data_rules() in bench/purgatory_adapter.gd for the rule kinds.
func _data() -> void:
	if not A.has_method("data_rules"):
		_out("This game's adapter has no data_rules(), so there is nothing to check.")
		failures += 1
		return
	var rules: Dictionary = A.data_rules()
	var found := {}  # rule text -> [places]
	var files := 0
	for pattern in rules.get("files", []):
		var folder: String = str(pattern).get_base_dir()
		var glob: String = str(pattern).get_file()
		var d := DirAccess.open(folder)
		if d == null:
			continue
		var list := Array(d.get_files())
		list.sort()
		for fname in list:
			if not fname.match(glob):
				continue
			var path := folder.path_join(fname)
			var parsed = JSON.parse_string(FileAccess.get_file_as_string(path))
			files += 1
			if not parsed is Dictionary:
				_add_found(found, "Not a JSON object, so the game can't load it", path, "")
				continue
			_data_file(parsed, path.trim_prefix("res://"), rules, found)
	var r := {"files": files, "problems": []}
	if found.is_empty():
		_out("Checked %d data files: no problems found." % files)
	else:
		_out("Checked %d data files: %d kinds of problem.\n" % [files, found.size()])
		for k in found:
			failures += 1
			var places: Array = found[k]
			_out("- **%s** (%d): %s%s" % [k, places.size(), ", ".join(places.slice(0, 8)), " ..." if places.size() > 8 else ""])
			r.problems.append({"problem": k, "count": places.size(), "places": places})
	results["data"] = r


func _data_file(root: Dictionary, file: String, rules: Dictionary, found: Dictionary) -> void:
	if rules.has("decimals"):
		var bad: Array = []
		_decimals(root, "", bad)
		for p in bad:
			_add_found(found, "Number with a decimal part: " + str(rules.decimals), file, p)
	for rule in rules.get("required", []):
		for hit in _data_at(root, str(rule.at)):
			var v = hit[1]
			if not v is Dictionary:
				continue
			var ok := true
			for k in rule.get("when", {}):
				if str(v.get(k, "")) != str(rule.when[k]):
					ok = false
			if not ok:
				continue
			var missing: Array = rule.keys.filter(func(k): return not v.has(k))
			if not missing.is_empty():
				_add_found(found, "%s without %s%s" % [rule.get("name", rule.at), ", ".join(missing), (": " + str(rule.why)) if rule.has("why") else ""], file, hit[0])
	for rule in rules.get("refs", []):
		for hit in _data_at(root, str(rule.at)):
			var name = hit[1]
			if name == null or str(name) == "":
				continue
			if not _ref_exists(root, hit[2], str(rule["in"]), str(name)):
				_add_found(found, "%s names a %s entry that doesn't exist" % [rule.get("name", rule.at), rule["in"]], file, "%s = %s" % [hit[0], name])


func _add_found(found: Dictionary, what: String, file: String, where: String) -> void:
	if not found.has(what):
		found[what] = []
	found[what].append(file + (" " + where if where != "" else ""))


## [path text, value, the Dictionaries it sits in (outermost first)] for every value a rule path matches.
func _data_at(root: Variant, path: String) -> Array:
	var out: Array = []
	_data_walk(root, path.split(".", false), 0, "", [], out)
	return out


func _data_walk(v: Variant, parts: PackedStringArray, i: int, shown: String, outer: Array, out: Array) -> void:
	if i == parts.size():
		out.append([shown, v, outer])
		return
	var part := parts[i]
	var each := part.ends_with("[]")
	var key := part.trim_suffix("[]")
	if not v is Dictionary:
		return
	var inside: Array = outer + [v]
	var keys: Array = v.keys() if key == "*" else ([key] if v.has(key) else [])
	for k in keys:
		var child = v[k]
		var here := "%s%s%s" % [shown, "." if shown != "" else "", k]
		if each:
			if child is Array:
				for n in child.size():
					_data_walk(child[n], parts, i + 1, "%s[%d]" % [here, n], inside, out)
		else:
			_data_walk(child, parts, i + 1, here, inside, out)


## A name points at an entry of the nearest enclosing `table` (a form's own moves, then the character's).
func _ref_exists(root: Dictionary, outer: Array, table: String, name: String) -> bool:
	for n in range(outer.size() - 1, -1, -1):
		var t = outer[n].get(table)
		if t is Dictionary and t.has(name):
			return true
	var top = root.get(table)
	return top is Dictionary and top.has(name)


func _decimals(v: Variant, path: String, out: Array) -> void:
	if v is Dictionary:
		for k in v:
			_decimals(v[k], "%s%s%s" % [path, "." if path != "" else "", k], out)
	elif v is Array:
		for n in v.size():
			_decimals(v[n], "%s[%d]" % [path, n], out)
	elif v is float and v != floorf(v):
		out.append("%s = %s" % [path, v])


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
