extends SceneTree
## Headless scan of a game project:
##   godot --headless --path CodeMapApp --script res://cli/willow_scan.gd -- --project /path/to/game [options]
## Options:
##   --project DIR      the game folder (the one with project.godot). Required.
##   --out FILE         write the report as Markdown (default: print it)
##   --json FILE        also write the full report as JSON (use it as --compare next time)
##   --compare FILE     an earlier --json report: marks flags new / worse / better and lists fixed ones
##   --root Class.method   per-tick entry point (repeatable; default Sim.step)
##   --sim-dir DIR/     folder whose functions all count as sim code (repeatable; default scripts/sim/)
##   --data-params a,b  parameter names that hold character or stage data (the constdata check)
##   --include-tests    also scan tests/
## Any of these can also be set for a game in willow.cfg next to its project.godot (see scan.gd).
##   --top N            flags shown in the Markdown (default 60)
##   --fail-on-new      exit with code 2 when --compare finds new or worse rollback risks (for a pre-commit check)
## Exit code: 0, or 2 when --fail-on-new is given and the scan found new determinism flags.
const Scan := preload("res://scan.gd")


func _init() -> void:
	var args := OS.get_cmdline_user_args()
	var opt := {"roots": [], "sim_dirs": []}
	var project := ""
	var out := ""
	var json_out := ""
	var compare := ""
	var top := 60
	var fail_on_new := false
	var i := 0
	while i < args.size():
		var a := args[i]
		var v := args[i + 1] if i + 1 < args.size() else ""
		match a:
			"--project": project = v; i += 1
			"--out": out = v; i += 1
			"--json": json_out = v; i += 1
			"--compare": compare = v; i += 1
			"--root": opt.roots.append(v); i += 1
			"--sim-dir": opt.sim_dirs.append(v); i += 1
			"--data-params": opt.data_params = Array(v.split(",", false)); i += 1
			"--top": top = int(v); i += 1
			"--include-tests": opt.exclude = [".godot/", "addons/", ".git/"]
			"--fail-on-new": fail_on_new = true
			_: printerr("unknown option " + a)
		i += 1
	if opt.roots.is_empty():
		opt.erase("roots")
	if opt.sim_dirs.is_empty():
		opt.erase("sim_dirs")
	if project == "" or not FileAccess.file_exists(project.path_join("project.godot")):
		printerr("willow scan: --project must point at a folder with project.godot")
		quit(1)
		return
	var s = Scan.new()
	var report: Dictionary = s.scan(project, opt)
	if compare != "" and FileAccess.file_exists(compare):
		var old = JSON.parse_string(FileAccess.get_file_as_string(compare))
		if old is Dictionary:
			Scan.compare(report, old)
	var md: String = s.markdown(report, top)
	if out != "":
		var f := FileAccess.open(out, FileAccess.WRITE)
		if f == null:
			printerr("willow scan: cannot write " + out)
			quit(1)
			return
		f.store_string(md)
		print("wrote ", out)
	else:
		print(md)
	if json_out != "":
		var f2 := FileAccess.open(json_out, FileAccess.WRITE)
		if f2 == null:
			printerr("willow scan: cannot write " + json_out)
			quit(1)
			return
		f2.store_string(JSON.stringify(report, "\t"))
		print("wrote ", json_out)
	print("willow scan: %d flags in %d files (%d ms)" % [report.stats.flags, report.stats.files, report.stats.ms])
	var code := 0
	if fail_on_new:
		for fl in report.flags:
			if fl.get("change", "") in ["new", "worse"] and fl.group == "determinism":
				code = 2
	quit(code)
