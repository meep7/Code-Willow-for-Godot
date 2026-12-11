extends RefCounted
## Willow scan: reads a Godot project's .gd files and returns a ranked list of flags.
##
## Two kinds of flag (design doc sections 5 and 6):
##   * Rollback risks in sim code (anything reachable from the sim's step function, plus files under the sim folder):
##     floats, unseeded randomness, time and platform calls, engine side effects, writes to character or stage data,
##     sim state written from outside the sim, and iteration order worth checking.
##   * Structural flags anywhere: a state key written by many functions, complex functions, deep nesting,
##     duplicated blocks, and two files that call each other.
##
## Each flag is ranked by severity x how hot the code is (run every sim tick, every frame, or neither)
## x how many places call it. Silence a flag with a comment on the same line or the line above:
##     #@ok float: only used for the HUD
## (`#@ok all` silences every flag on that line; a flag on a function line covers the whole function.)
##
## This is the text-scanner fallback named in the design. It reads calls by name. Calls it can't see
## (call("name"), Callables built at run time, a variable of unknown type) can be named in a hint:
##     #@calls Sim.step, res://scripts/ui/hud.gd:refresh, menu.open
## on a line inside the calling function or the line above it. A target is Class.func, Autoload.func,
## alias.func, path.gd:func, or file.func where file is a script's name without .gd. Autoloads from
## project.godot are followed by name.

const VERSION := 1

# What to scan and what counts as the sim. Pass a Dictionary to scan() to change any of these.
const DEFAULTS := {
	"roots": ["Sim.step"],          # per-tick entry points: Class.method or file.gd:method
	"sim_dirs": ["scripts/sim/"],  # every function in these folders counts as sim code
	"exclude": [".godot/", "addons/", "tests/", ".git/"],
	"shared_min_writers": 4,
	"complex_min": 21,              # cyclomatic complexity (gdradon grade D and up)
	"nest_min": 5,                  # blocks inside blocks
	"dup_min_lines": 8,
	"max_shared_flags": 40,         # shared-state flags are many in a one-Dictionary sim; keep the worst
	# parameter names that hold character or stage data in sim functions (the constdata check); a game sets its own
	"data_params": ["c", "chars", "stage", "base_stage", "cfg", "ch", "cdata", "char_data", "stage_data", "mv", "hb", "fc", "nc", "bc", "cv"],
}
# A game can set any of DEFAULTS in a willow.cfg file next to its project.godot, under [scan]:
#   [scan]
#   roots=["Sim.step"]
#   data_params=["c", "stage"]
# Options passed to scan() win over willow.cfg.

const KIND_INFO := {
	"float": {"title": "Float in sim code", "group": "determinism",
		"fix": "Use integers (fixed-point, e.g. x1000) or a lookup table, as the rest of the sim does.",
		"risk": "Float results can differ between CPUs, compilers and builds, so two peers drift apart."},
	"random": {"title": "Unseeded randomness in sim code", "group": "determinism",
		"fix": "Draw from a generator whose seed and position are part of the sim state (or derive the value from the frame number).",
		"risk": "Each peer rolls a different number; rollback re-simulation also rolls again."},
	"time": {"title": "Time, OS or frame counter in sim code", "group": "determinism",
		"fix": "Use the sim's own frame counter (state.frame) instead of wall-clock time, delta or the engine's frame count.",
		"risk": "Wall-clock values differ between peers and between a run and its replay."},
	"engine": {"title": "Engine side effect in sim code", "group": "determinism",
		"fix": "Keep the sim pure: return events in the state and let the view (game.gd) play sounds, load resources or touch nodes.",
		"risk": "Rollback re-runs ticks; side effects then happen twice, and nodes are not part of the saved state."},
	"globalvar": {"title": "Sim writes a variable outside the state", "group": "determinism",
		"fix": "Move the value into the state Dictionary (so rollback saves it) or make it a constant.",
		"risk": "Rollback saves only the state Dictionary: a static or member variable changed by the sim keeps its value after a rollback and drifts."},
	"constdata": {"title": "Sim writes to character or stage data", "group": "determinism",
		"fix": "Treat character and stage Dictionaries as read-only, or keep the cache outside them; if it is a pure cache, silence with #@ok constdata.",
		"risk": "Rollback saves only the state Dictionary; anything written elsewhere is not rolled back."},
	"cachecopy": {"title": "Copy keeps another cache", "group": "determinism",
		"fix": "Erase every cache key when copying (or keep all caches under one key, such as c._cache, and erase that).",
		"risk": "The copy answers with a cached variant built from other data, so results depend on what happened earlier in the match or session."},
	"outside": {"title": "Sim state written from outside the sim", "group": "determinism",
		"fix": "Send the change through inputs or a sim function so every peer and every replay does the same.",
		"risk": "A write from the view or a menu is not in the inputs, so replays and the other peer never see it."},
	"order": {"title": "Iteration over keys() or values() in sim code", "group": "determinism",
		"fix": "Godot keeps insertion order, so this is safe only if every peer inserts in the same order; sort the keys if unsure.",
		"risk": "Low: only a problem if keys can be added in a different order on different peers or after a rollback."},
	"shared": {"title": "State key written by many functions", "group": "structure",
		"fix": "Give the key one owner function (or a small setter) so its rules live in one place.",
		"risk": "Hard to tell which write wins in a tick; a common source of rollback-only bugs."},
	"complex": {"title": "Complex function", "group": "structure",
		"fix": "Split the function by the decisions it makes (one helper per case).",
		"risk": "Many paths mean many untested combinations."},
	"nesting": {"title": "Deep nesting", "group": "structure",
		"fix": "Return early or move the inner blocks to a helper.",
		"risk": "Deeply nested branches are easy to misread."},
	"duplicate": {"title": "Duplicated code", "group": "structure",
		"fix": "Move the shared lines to one helper (often a per-move or per-character data field).",
		"risk": "A fix made in one copy is easily missed in the other."},
	"cycle": {"title": "Two files call each other", "group": "structure",
		"fix": "Let one file own the shared logic, or pass a callback.",
		"risk": "Low: changes in either file can break the other."},
}

var cfg := {}
var root_dir := ""
var files := {}        # rel path -> {lines, code, comment, class, funcs: [names], aliases}
var funcs := {}        # fid "rel:name" -> info
var by_class := {}     # class_name -> rel path
var autoloads := {}    # autoload name -> rel path of its script
var by_base := {}      # script file name without .gd -> rel path (only when the name is unique)
var stats_hints := 0   # calls added by #@calls hints
var flags: Array = []
var stats := {}

var _re := {}


func _init() -> void:
	var pats := {
		"func": "^(\\s*)(static\\s+)?func\\s+([A-Za-z_]\\w*)\\s*\\(([^)]*)",
		"class_name": "^class_name\\s+([A-Za-z_]\\w*)",
		"inner_class": "^class\\s+([A-Za-z_]\\w*)",
		"alias": "^\\s*(?:const|var)\\s+([A-Za-z_]\\w*)\\s*(?::\\s*\\w+\\s*)?:?=\\s*(?:pre)?load\\(\\s*\"(res://[^\"]+\\.gd)\"",
		"qcall": "\\b([A-Za-z_]\\w*)\\s*\\.\\s*([A-Za-z_]\\w*)\\s*\\(",
		"bcall": "(?<![\\.\\w$])([A-Za-z_]\\w*)\\s*\\(",
		"float": "(?<![\\w.])\\d+\\.\\d*(?:[eE][-+]?\\d+)?(?![\\w.])|(?<![\\w.])\\.\\d+\\b|\\bfloat\\s*\\(|:\\s*float\\b|->\\s*float\\b|\\b(?:sqrt|sin|cos|tan|asin|acos|atan|atan2|pow|exp|log|lerp|lerpf|lerp_angle|inverse_lerp|remap|smoothstep|move_toward|snappedf|fmod|fposmod|deg_to_rad|rad_to_deg|ceil|floor|round|randf)\\s*\\(|\\b(?:Vector2|Vector3|Vector4|Transform2D|Transform3D|Basis|Quaternion)\\b(?!i)",
		"random": "\\b(?:randi|randf|randi_range|randf_range|randfn|randomize|rand_from_seed)\\s*\\(|\\bRandomNumberGenerator\\b|\\.pick_random\\s*\\(|\\.shuffle\\s*\\(",
		"time": "\\bTime\\s*\\.|\\bOS\\s*\\.|\\bEngine\\s*\\.|\\bPerformance\\s*\\.|\\bdelta\\b",
		"engine": "\\bget_node(?:_or_null)?\\s*\\(|(?<![\\w\"])\\$[A-Za-z_\"]|\\bemit_signal\\s*\\(|\\.emit\\s*\\(|(?<![\\w.])load\\s*\\(|\\bResourceLoader\\s*\\.|\\bget_tree\\s*\\(|\\.connect\\s*\\(|\\bqueue_free\\s*\\(|\\badd_child\\s*\\(|\\bFileAccess\\s*\\.|\\bprint(?:_debug|err|t|_rich)?\\s*\\(|\\bpush_(?:error|warning)\\s*\\(",
		"order": "^\\s*for\\s+\\w+\\s+in\\s+.*\\.(?:keys|values)\\s*\\(\\s*\\)\\s*:",
		"write": "(?<![\\w.$])([a-z_]\\w*)((?:\\.[A-Za-z_]\\w*|\\[[^\\]\\[]*\\])+)\\s*([-+*/%|&^]?=|<<=|>>=)(?!=)",
		"read": "(?<![\\w.$])([a-z_]\\w*)((?:\\.[A-Za-z_]\\w*|\\[[^\\]\\[]*\\])+)",
		"chain_part": "\\.([A-Za-z_]\\w*)|\\[\\s*\"(\\w+)\"\\s*\\]|\\[[^\\]]*\\]",
		"outside": "\\b(?:state|sim_state)\\b(?:\\.\\w+|\\[[^\\]]+\\])+\\s*(?:[-+*/%|&^]?=)(?!=)",
		"typed": "(?:\\bvar\\s+|[(,]\\s*)([A-Za-z_]\\w*)\\s*:\\s*([A-Z]\\w*(?:\\.[A-Z]\\w*)?)\\b",
		"newed": "\\bvar\\s+([A-Za-z_]\\w*)\\s*(?::\\s*[\\w.]+\\s*)?:?=\\s*([A-Z]\\w*(?:\\.[A-Z]\\w*)?)\\.new\\s*\\(",
		"extends": "^extends\\s+(?:([A-Za-z_]\\w*)|\"(res://[^\"]+\\.gd)\")",
		"filevar": "^(?:@\\w+(?:\\([^)]*\\))?\\s+)*(?:static\\s+)?var\\s+([A-Za-z_]\\w*)",
		"ok": "#@ok\\s+([\\w, ]+)",
		"hint": "#@calls\\s+(.+)",
		"branch": "\\b(?:if|elif|for|while|and|or)\\b|&&|\\|\\|",
	}
	for k in pats:
		var r := RegEx.new()
		var err := r.compile(pats[k])
		if err != OK:
			push_error("willow scan: bad pattern " + k)
		_re[k] = r


## Scan a project folder (the one holding project.godot). Returns the report Dictionary.
func scan(project_dir: String, options: Dictionary = {}) -> Dictionary:
	root_dir = project_dir.rstrip("/\\")
	cfg = DEFAULTS.duplicate(true)
	cfg.merge(_willow_cfg(), true)
	cfg.merge(options, true)
	files.clear()
	funcs.clear()
	by_class.clear()
	by_base.clear()
	flags.clear()
	var t0 := Time.get_ticks_msec()
	var paths: Array = []
	_collect(root_dir, "", paths)
	paths.sort()
	autoloads = _read_autoloads(paths)
	for rel in paths:
		_read_file(rel)
	var seen_base := {}
	for rel in paths:
		var b: String = rel.get_file().get_basename()
		seen_base[b] = seen_base.get(b, 0) + 1
		by_base[b] = rel
	for b in seen_base:
		if seen_base[b] > 1:
			by_base.erase(b)
	_resolve_calls()
	var hot := _reach(cfg.roots)
	var frame_roots: Array = []
	for fid in funcs:
		if funcs[fid].name in ["_process", "_physics_process", "_draw", "_input", "_unhandled_input"]:
			frame_roots.append(fid)
	var warm := _reach_ids(frame_roots)
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		f.heat = 3 if hot.has(fid) else 2 if warm.has(fid) else 1
		f.sim = hot.has(fid) or _in_sim_dir(f.file)
	_lint_determinism()
	_lint_cachecopy()
	_lint_outside()
	_flag_shared()
	_flag_complex_and_nesting()
	_flag_duplicates()
	_flag_cycles()
	_rank()
	var graph := _graph(frame_roots)
	stats = {"files": files.size(), "functions": funcs.size(), "sim_functions": funcs.values().filter(func(f): return f.sim).size(),
		"per_tick_functions": hot.size(), "flags": flags.size(), "autoloads": autoloads.size(), "hinted_calls": stats_hints,
		"ms": Time.get_ticks_msec() - t0}
	return {"willow_scan": VERSION, "project": root_dir, "created": Time.get_datetime_string_from_system(false, true),
		"roots": cfg.roots, "stats": stats, "flags": flags, "graph": graph}


# --- reading -----------------------------------------------------------------

## The [scan] section of willow.cfg next to project.godot, if there is one.
func _willow_cfg() -> Dictionary:
	var out := {}
	var cf := ConfigFile.new()
	if cf.load(root_dir.path_join("willow.cfg")) != OK or not cf.has_section("scan"):
		return out
	for k in cf.get_section_keys("scan"):
		if DEFAULTS.has(k):
			out[k] = cf.get_value("scan", k)
	return out


## Autoloads from project.godot: name -> the rel path of its script (a scene's root script for a .tscn).
func _read_autoloads(paths: Array) -> Dictionary:
	var out := {}
	var text := FileAccess.get_file_as_string(root_dir.path_join("project.godot"))
	var in_section := false
	for line in text.split("\n"):
		var l := line.strip_edges()
		if l.begins_with("["):
			in_section = l == "[autoload]"
			continue
		if not in_section or not "=" in l:
			continue
		var name := l.get_slice("=", 0).strip_edges()
		var path := l.get_slice("=", 1).strip_edges().trim_prefix("\"").trim_suffix("\"").trim_prefix("*")
		if path.begins_with("uid://"):  # Godot 4.4+ keeps a script's uid in a .gd.uid file next to it
			var uid := path
			path = ""
			for rel in paths:
				if FileAccess.get_file_as_string(root_dir.path_join(rel + ".uid")).strip_edges() == uid:
					path = rel
					break
		if path.ends_with(".tscn"):
			path = _scene_script(path)
		if path.ends_with(".gd"):
			out[name] = path.trim_prefix("res://")
	return out


func _scene_script(scene: String) -> String:
	var text := FileAccess.get_file_as_string(root_dir.path_join(scene.trim_prefix("res://")))
	var ext := {}
	var re := RegEx.create_from_string("\\[ext_resource[^\\]]*type=\"Script\"[^\\]]*path=\"(res://[^\"]+)\"[^\\]]*id=\"([^\"]+)\"")
	for m in re.search_all(text):
		ext[m.get_string(2)] = m.get_string(1)
	# the root node is the first [node] with no parent; its script line follows it
	var root := text.find("[node ")
	if root < 0:
		return ""
	var next := text.find("[node ", root + 1)
	var block := text.substr(root, next - root if next > 0 else -1)
	var sm := RegEx.create_from_string("script\\s*=\\s*ExtResource\\(\"([^\"]+)\"\\)").search(block)
	return ext.get(sm.get_string(1), "") if sm else ""

func _collect(dir: String, rel: String, out: Array) -> void:
	var d := DirAccess.open(dir.path_join(rel) if rel != "" else dir)
	if d == null:
		return
	d.include_hidden = false
	for f in d.get_files():
		var r := rel.path_join(f) if rel != "" else f
		if f.ends_with(".gd") and not _excluded(r):
			out.append(r)
	for sub in d.get_directories():
		var r := rel.path_join(sub) if rel != "" else sub
		if not _excluded(r + "/"):
			_collect(dir, r, out)


func _excluded(rel: String) -> bool:
	for e in cfg.exclude:
		if rel.begins_with(e) or ("/" + e) in ("/" + rel):
			return true
	return false


func _in_sim_dir(rel: String) -> bool:
	for d in cfg.sim_dirs:
		if rel.begins_with(d):
			return true
	return false


func _read_file(rel: String) -> void:
	var text := FileAccess.get_file_as_string(root_dir.path_join(rel))
	var raw := text.split("\n")
	var code: PackedStringArray = []
	var comment: PackedStringArray = []
	var st := {"q": ""}
	for line in raw:
		var parts := _split(line, st)
		code.append(parts[0])
		comment.append(parts[1])
	var info := {"rel": rel, "lines": raw, "code": code, "comment": comment, "cls": "", "aliases": {}, "funcs": [], "vars": {},
		"types": {}, "base": ""}
	files[rel] = info
	var i := 0
	var n := raw.size()
	var depth := 0  # open brackets carried from earlier lines (continuation lines are not blocks)
	var cont: PackedByteArray = []
	cont.resize(n)
	for k in n:
		cont[k] = 1 if depth > 0 else 0
		depth = maxi(depth + _bracket_delta(code[k]), 0)
	info.cont = cont
	var inner := ""        # the inner class (`class Foo:`) the current line is in, if any
	var inner_ind := -1
	while i < n:
		var c: String = code[i]
		if inner != "" and cont[i] == 0 and c.strip_edges() != "" and _indent(raw[i]) <= inner_ind:
			inner = ""
		var cm: RegExMatch = _re.inner_class.search(c.strip_edges())
		if cm and cont[i] == 0 and inner == "":
			inner = cm.get_string(1)
			inner_ind = _indent(raw[i])
		var m: RegExMatch = _re.class_name.search(c)
		if m:
			info.cls = m.get_string(1)
			by_class[info.cls] = rel
		m = _re.alias.search(raw[i].left(c.length()))  # the path is a string, so read the original text
		if m:
			info.aliases[m.get_string(1)] = m.get_string(2).trim_prefix("res://")
		m = _re.extends.search(raw[i].left(c.length()))
		if m:
			info.base = m.get_string(1) if m.get_string(1) != "" else m.get_string(2)
		# variables and parameters with a known script type, so `ai.think()` can be followed to that script
		for rx in [_re.typed, _re.newed]:
			for tm in rx.search_all(c):
				var vname: String = tm.get_string(1)
				var tname: String = tm.get_string(2)
				if info.types.get(vname, tname) != tname:
					tname = "?"  # the same name holds different types in this file: don't guess
				info.types[vname] = tname
		if not raw[i].begins_with("\t") and not raw[i].begins_with(" "):  # member vars, @export and @onready ones too
			m = _re.filevar.search(c)
			if m:
				info.vars[m.get_string(1)] = i + 1
		m = _re.func.search(c)
		if m and cont[i] == 0:
			var ind := _indent(raw[i])
			var end := i
			var j := i + 1
			while j < n:
				if code[j].strip_edges() != "" and cont[j] == 0 and _indent(raw[j]) <= ind:
					break
				if code[j].strip_edges() != "":
					end = j
				j += 1
			var name: String = m.get_string(3)
			# a function of an inner class is "file:Inner.name", so its id doesn't move when lines are added above it
			var qname := name if inner == "" or ind <= inner_ind else "%s.%s" % [inner, name]
			var fid := "%s:%s" % [rel, qname]
			if funcs.has(fid):  # the same name twice in one class (rare): keep both
				fid += ":%d" % (i + 1)
			funcs[fid] = {"id": fid, "file": rel, "name": name, "qname": qname, "cls": inner if qname != name else "",
				"line": i + 1, "end": end + 1, "indent": ind,
				"params": m.get_string(4), "static": m.get_string(2) != "", "calls": {}, "callers": {}}
			info.funcs.append(fid)
		i += 1


# Splits a line into [code with string contents blanked, comment]. Tracks triple-quoted strings across lines.
func _split(line: String, st: Dictionary) -> Array:
	var out := ""
	var i := 0
	var n := line.length()
	while i < n:
		var ch := line[i]
		if st.q != "":
			if st.q.length() == 3:
				if line.substr(i, 3) == st.q:
					out += st.q
					st.q = ""
					i += 3
					continue
			elif ch == "\\":
				out += "  "
				i += 2
				continue
			elif ch == st.q:
				out += ch
				st.q = ""
				i += 1
				continue
			out += " "
			i += 1
			continue
		if ch == "#":
			return [out, line.substr(i)]
		if ch == "\"" or ch == "'":
			if line.substr(i, 3) == ch + ch + ch:
				st.q = ch + ch + ch
				out += st.q
				i += 3
				continue
			st.q = ch
			out += ch
			i += 1
			continue
		out += ch
		i += 1
	if st.q.length() == 1:
		st.q = ""  # an unclosed single-quoted string ends with the line
	return [out, ""]


func _bracket_delta(code: String) -> int:
	var d := 0
	for ch in code:
		if ch == "(" or ch == "[" or ch == "{":
			d += 1
		elif ch == ")" or ch == "]" or ch == "}":
			d -= 1
	return d


func _indent(line: String) -> int:
	var n := 0
	var spaces := 0
	for ch in line:
		if ch == "\t":
			n += 1
		elif ch == " ":
			spaces += 1
		else:
			break
	return n + spaces / 4


# --- call graph --------------------------------------------------------------

# The file a class name, preload alias or `extends` path stands for, as seen from one file.
func _type_file(info: Dictionary, tname: String) -> String:
	if tname.begins_with("res://"):
		return tname.trim_prefix("res://")
	if by_class.has(tname):
		return by_class[tname]
	if autoloads.has(tname):
		return autoloads[tname]
	return info.aliases.get(tname, "")


# The function a file runs for `meth`: its own, or one it inherits through `extends`.
func _find_method(by_name_in_file: Dictionary, file: String, meth: String) -> String:
	for depth in 10:
		var tid: String = by_name_in_file.get("%s:%s" % [file, meth], "")
		if tid != "" or not files.has(file) or files[file].base == "":
			return tid
		file = _type_file(files[file], files[file].base)
	return ""


func _resolve_calls() -> void:
	var by_name_in_file := {}
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		by_name_in_file["%s:%s" % [f.file, f.qname]] = fid
	stats_hints = 0
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		var info: Dictionary = files[f.file]
		var inner_prefix: String = f.cls + "." if f.cls != "" else ""
		for k in range(f.line - 2, f.end):  # from the line above the func, for #@calls hints
			if k < 0:
				continue
			var hm: RegExMatch = _re.hint.search(info.comment[k])
			if hm:
				for target in hm.get_string(1).replace(",", " ").split(" ", false):
					var htid := _hint_target(info, by_name_in_file, target)
					if htid != "" and htid != fid and not f.calls.has(htid):
						f.calls[htid] = k + 1
						stats_hints += 1
			if k < f.line:  # the func line and the one above it hold no calls of this function
				continue
			var c: String = info.code[k]
			for m in _re.qcall.search_all(c):
				var target: String = m.get_string(1)
				var meth: String = m.get_string(2)
				var tfile := ""
				var tid := ""
				if target == "self":
					tfile = f.file
				elif target == "super":
					tfile = _type_file(info, info.base) if info.base != "" else ""
				else:
					tfile = _type_file(info, target)
					var tname: String = info.types.get(target, "")
					if tfile == "" and "." in tname:  # Outer.Inner: an inner class of another script
						var ofile := _type_file(info, tname.get_slice(".", 0))
						tid = by_name_in_file.get("%s:%s.%s" % [ofile, tname.get_slice(".", 1), meth], "")
					elif tfile == "" and tname != "":
						tfile = _type_file(info, tname)
						if tfile == "":  # an inner class of this file: `var b := Box.new()` then `b.open()`
							tid = by_name_in_file.get("%s:%s.%s" % [f.file, tname, meth], "")
				if tfile != "":
					tid = _find_method(by_name_in_file, tfile, meth)
				if tid != "" and not f.calls.has(tid):
					f.calls[tid] = k + 1  # first line that calls it
			for m in _re.bcall.search_all(c):
				var tid2 := ""
				if m.get_string(1) == "super":  # super(): the parent's version of this function
					if info.base != "":
						tid2 = _find_method(by_name_in_file, _type_file(info, info.base), f.name)
				else:
					if inner_prefix != "":  # inside an inner class, its own functions come first
						tid2 = by_name_in_file.get("%s:%s%s" % [f.file, inner_prefix, m.get_string(1)], "")
					if tid2 == "":
						tid2 = _find_method(by_name_in_file, f.file, m.get_string(1))
				if tid2 != "" and tid2 != fid and not f.calls.has(tid2):
					f.calls[tid2] = k + 1
	for fid in funcs:
		for tid in funcs[fid].calls:
			funcs[tid].callers[fid] = true


## A #@calls target: Class.func, Autoload.func, alias.func, path.gd:func, res://path.gd:func or file.func.
func _hint_target(info: Dictionary, by_name_in_file: Dictionary, target: String) -> String:
	target = target.strip_edges().trim_suffix("()")
	var file := ""
	var meth := ""
	if ".gd:" in target:
		file = target.get_slice(".gd:", 0).trim_prefix("res://") + ".gd"
		meth = target.get_slice(".gd:", 1)
	elif "." in target:
		var head := target.get_slice(".", 0)
		meth = target.substr(head.length() + 1)
		file = _type_file(info, head)
		if file == "":
			file = by_base.get(head, "")
	else:
		return _find_method(by_name_in_file, info.rel, target)
	if file == "" or not files.has(file):
		return ""
	return _find_method(by_name_in_file, file, meth)


func _reach(roots: Array) -> Dictionary:
	var ids: Array = []
	for r in roots:
		var s := str(r)
		var cls := s.get_slice(".", 0)
		var meth := s.get_slice(".", 1)
		var file := ""
		if ":" in s:
			file = s.get_slice(":", 0)
			meth = s.get_slice(":", 1)
		elif by_class.has(cls):
			file = by_class[cls]
		var fid := "%s:%s" % [file, meth]
		if funcs.has(fid):
			ids.append(fid)
	return _reach_ids(ids)


func _reach_ids(ids: Array) -> Dictionary:
	var seen := {}
	var queue := ids.duplicate()
	while not queue.is_empty():
		var at: String = queue.pop_back()
		if seen.has(at):
			continue
		seen[at] = true
		for t in funcs[at].calls:
			if not seen.has(t):
				queue.append(t)
	return seen


# --- flags -------------------------------------------------------------------

func _silenced(info: Dictionary, line_idx: int, kind: String, f: Dictionary = {}) -> bool:
	var spots := [line_idx, line_idx - 1]
	if not f.is_empty():
		spots.append(f.line - 1)
		spots.append(f.line - 2)
	for k in spots:
		if k < 0 or k >= info.comment.size():
			continue
		var m: RegExMatch = _re.ok.search(info.comment[k])
		if m:
			var names: PackedStringArray = m.get_string(1).replace(",", " ").split(" ", false)
			if kind in names or "all" in names:
				return true
	return false


# key keeps a flag's id the same when its detail changes (one more float, complexity 60 -> 61), so a
# comparison with a baseline says "worse" instead of "new" plus "fixed". amount is how big it is.
func _add(kind: String, sev: int, f: Dictionary, file: String, line: int, end: int, detail: String, reason: String, key: String = "", amount: int = 0) -> void:
	var info: Dictionary = KIND_INFO[kind]
	flags.append({
		"id": "%s|%s|%s|%s" % [kind, file, f.get("qname", f.get("name", "")), key if key != "" else detail], "amount": amount,
		"kind": kind, "group": info.group, "title": info.title, "severity": sev,
		"file": file, "line": line, "end": end, "func": f.get("name", ""), "fid": f.get("id", ""),
		"heat": int(f.get("heat", 1)), "callers": f.get("callers", {}).size(),
		"detail": detail, "reason": reason, "fix": info.fix, "risk": info.risk,
	})


func _lint_determinism() -> void:
	var sevs := {"float": 3, "random": 3, "time": 3, "engine": 2, "order": 1}
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		if not f.sim:
			continue
		var info: Dictionary = files[f.file]
		var hits := {}  # kind -> [line numbers, sample]
		# `delta` means engine time unless the function declares its own local of that name
		var own_delta := false
		for k in range(f.line, f.end):
			var st: String = info.code[k].strip_edges()
			if st.begins_with("var delta") and st.substr(9, 1) in ["", " ", ":", "="]:
				own_delta = true
		for k in range(f.line - 1, f.end):
			var c: String = info.code[k]
			if c.strip_edges() == "":
				continue
			for kind in ["float", "random", "time", "engine", "order"]:
				if kind == "float" and k == f.line - 1:
					# the signature: only flag float parameters or return types
					if not (": float" in c or "-> float" in c):
						continue
				var m: RegExMatch = null
				for mm in _re[kind].search_all(c):
					if kind == "time" and own_delta and mm.get_string() == "delta":
						continue
					m = mm
					break
				if m and not _silenced(info, k, kind, f):
					var h: Array = hits.get_or_add(kind, [])
					h.append([k + 1, m.get_string().strip_edges()])
		for kind in hits:
			var h: Array = hits[kind]
			var words := {}
			for x in h:
				words[x[1]] = true
			var shown := ", ".join(words.keys().slice(0, 4))
			var where := "line %d" % h[0][0] if h.size() == 1 else "%d lines (first %d)" % [h.size(), h[0][0]]
			var sev: int = sevs[kind]
			if f.heat != 3:
				sev = maxi(sev - 1, 1)  # in the sim folder but not reached from the tick (loaders, tools)
			if kind == "engine" and words.keys().all(func(w): return str(w).begins_with("print") or str(w).begins_with("push_")):
				sev = 1  # printing is a cost, not a desync
			_add(kind, sev, f, f.file, h[0][0], h[-1][0], shown,
				"%s uses %s on %s." % [f.name, shown, where], kind, h.size())
		_lint_constdata(f, info)
		_lint_globalvar(f, info)


# Sim functions that change a static or member variable of their script (not saved by rollback).
func _lint_globalvar(f: Dictionary, info: Dictionary) -> void:
	if info.vars.is_empty():
		return
	var locals := {}
	for p in str(f.params).split(","):
		locals[p.strip_edges().get_slice(":", 0).get_slice("=", 0).strip_edges()] = true
	var lines: Array = []
	for k in range(f.line, f.end):
		var c: String = info.code[k]
		var st := c.strip_edges()
		if st.begins_with("var "):
			locals[st.substr(4).get_slice(":", 0).get_slice("=", 0).strip_edges()] = true
			continue
		if st.begins_with("for "):
			locals[st.substr(4).get_slice(" ", 0)] = true
		for name in info.vars:
			if locals.has(name) or not name in c:
				continue
			var r := RegEx.create_from_string("(?<![\\w.])(?:self\\.)?" + name + "\\b(?:\\.\\w+|\\[[^\\]]*\\])*\\s*(?:[-+*/%|&^]?=|<<=|>>=)(?!=)|(?<![\\w.])" + name + "\\.(?:append|push_back|push_front|pop_back|pop_front|erase|clear|merge|insert|resize|fill|sort)\\s*\\(")
			if r.search(c) and not _silenced(info, k, "globalvar", f):
				lines.append([k + 1, name])
	if lines.is_empty():
		return
	var names := {}
	for x in lines:
		names[x[1]] = true
	var shown := ", ".join(names.keys().slice(0, 4))
	_add("globalvar", 3, f, f.file, lines[0][0], lines[-1][0], shown,
		"%s changes %s, a variable of the script rather than of the state (%d writes)." % [f.name, shown, lines.size()], "globalvar", lines.size())


# Sim functions that write into character or stage Dictionaries (rollback saves only the state).
func _lint_constdata(f: Dictionary, info: Dictionary) -> void:
	var data_params := []
	for p in str(f.params).split(","):
		var nm := p.strip_edges().get_slice(":", 0).get_slice("=", 0).strip_edges()
		if nm in cfg.data_params:
			data_params.append(nm)
	if data_params.is_empty():
		return
	var lines: Array = []
	for k in range(f.line, f.end):
		var c: String = info.code[k]
		for m in _re.write.search_all(c):
			if m.get_string(1) in data_params and not _silenced(info, k, "constdata", f):
				lines.append([k + 1, _raw(info, k, m, 1) + _raw(info, k, m, 2)])
	if lines.is_empty():
		return
	var names := {}
	for x in lines:
		names[x[1]] = true
	var shown := ", ".join(names.keys().slice(0, 4))
	_add("constdata", 2, f, f.file, lines[0][0], lines[-1][0], shown,
		"%s writes %s (%d writes), which is passed in rather than part of the saved state." % [f.name, shown, lines.size()], "constdata", lines.size())


# Sim functions that copy a Dictionary and erase the cache keys from the copy, but not all of them.
# The cache keys are every "_name" that any sim function erases from a copy.
func _lint_cachecopy() -> void:
	var rx_erase := RegEx.create_from_string("\\.erase\\(\\s*\"(_\\w+)\"\\s*\\)")
	var rx_lit := RegEx.create_from_string("\"(_\\w+)\"")
	var found := {}
	var family := {}
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		if not f.sim:
			continue
		var info: Dictionary = files[f.file]
		var erased := {}
		var dup := -1
		for k in range(f.line, f.end):
			var raw: String = info.lines[k]
			var code: String = info.code[k]
			if dup < 0 and ".duplicate(" in code:
				dup = k + 1
			for m in rx_erase.search_all(raw):
				erased[m.get_string(1)] = true
			# for k in ["_mc0", "_fc"]:  m.erase(k)
			if code.strip_edges().begins_with("for ") and " in [" in code and (".erase(" in code or (k + 1 < f.end and ".erase(" in info.code[k + 1])):
				for m in rx_lit.search_all(raw):
					erased[m.get_string(1)] = true
		if dup > 0 and erased.size() >= 2:
			found[fid] = {"erased": erased, "dup": dup}
			for e in erased:
				family[e] = true
	for fid in found:
		var f: Dictionary = funcs[fid]
		var info: Dictionary = files[f.file]
		var missing: Array = family.keys().filter(func(e): return not found[fid].erased.has(e))
		missing.sort()
		if missing.is_empty() or _silenced(info, int(found[fid].dup) - 1, "cachecopy", f):
			continue
		var kept := ", ".join(missing)
		_add("cachecopy", 2, f, f.file, found[fid].dup, found[fid].dup, kept,
			"%s copies cached data and clears %s from the copy, but not %s, which other copies do clear." % [f.name, ", ".join(found[fid].erased.keys()), kept], "cachecopy", missing.size())


# Sim state written by code that is not sim code (the view, menus, training tools).
func _lint_outside() -> void:
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		if f.sim:
			continue
		var info: Dictionary = files[f.file]
		var lines: Array = []
		for k in range(f.line, f.end):
			var c: String = info.code[k]
			var m: RegExMatch = _re.outside.search(c)
			if m and not c.strip_edges().begins_with("var ") and not _silenced(info, k, "outside", f):
				lines.append([k + 1, m.get_string().strip_edges()])
		if lines.is_empty():
			continue
		_add("outside", 2, f, f.file, lines[0][0], lines[-1][0], lines[0][1],
			"%s writes sim state directly (%d writes, first: %s)." % [f.name, lines.size(), lines[0][1]], "outside", lines.size())


func _flag_shared() -> void:
	var writers := {}  # key -> {fid: first line}
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		if not f.sim:
			continue
		var info: Dictionary = files[f.file]
		for k in range(f.line, f.end):
			var c: String = info.code[k]
			if c.strip_edges().begins_with("var ") or c.strip_edges().begins_with("const "):
				continue
			var found: Array = []
			for m in _re.write.search_all(c):
				if m.get_string(1) != "self":
					var key := _last_key(_raw(info, k, m, 2))
					if key != "":
						found.append(key)
			for key in found:
				var w: Dictionary = writers.get_or_add(key, {})
				if not w.has(fid) and not _silenced(info, k, "shared"):
					w[fid] = k + 1
	var keys := writers.keys()
	keys.sort_custom(func(a, b): return writers[a].size() > writers[b].size())
	var made := 0
	for key in keys:
		var w: Dictionary = writers[key]
		if w.size() < int(cfg.shared_min_writers) or made >= int(cfg.max_shared_flags):
			continue
		made += 1
		var hot := 0
		var names: Array = []
		var per_file := {}
		for fid in w:
			per_file[funcs[fid].file] = per_file.get(funcs[fid].file, 0) + 1
		var first_fid: String = w.keys()[0]
		for fid in w:  # show the earliest write in the file with the most writers
			var ff: String = funcs[fid].file
			var bf: String = funcs[first_fid].file
			if per_file[ff] > per_file[bf] or (ff == bf and w[fid] < w[first_fid]):
				first_fid = fid
		for fid in w:
			names.append(funcs[fid].name)
			if funcs[fid].heat == 3:
				hot += 1
		var sev := 1 if w.size() < 8 else 2 if w.size() < 16 else 3
		var f: Dictionary = funcs[first_fid]
		var fake := {"name": "", "heat": 3 if hot > 0 else f.heat, "callers": {}}
		_add("shared", sev, fake, f.file, w[first_fid], w[first_fid], key,
			"Key `%s` is written by %d functions (%d run every tick): %s%s." % [key, w.size(), hot, ", ".join(names.slice(0, 8)), "..." if names.size() > 8 else ""], key, w.size())


# The original text of a match group (the code copy has string contents blanked out).
func _raw(info: Dictionary, k: int, m: RegExMatch, group: int) -> String:
	return info.lines[k].substr(m.get_start(group), m.get_end(group) - m.get_start(group))


# The state key a write chain ends in: p.vx -> vx, p.stale[k] -> stale, s["x"] -> x.
func _last_key(chain: String) -> String:
	var key := ""
	for m in _re.chain_part.search_all(chain):
		if m.get_string(1) != "":
			key = m.get_string(1)
		elif m.get_string(2) != "":
			key = m.get_string(2)
	return key


func _flag_complex_and_nesting() -> void:
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		var info: Dictionary = files[f.file]
		var cc := 1
		var deepest := 0
		var deep_line := 0
		var match_ind := -1
		for k in range(f.line, f.end):
			var c: String = info.code[k]
			var s := c.strip_edges()
			if s == "":
				continue
			cc += _re.branch.search_all(c).size()
			if info.cont[k] == 1:
				continue
			var ind := _indent(info.lines[k])
			if match_ind >= 0 and ind <= match_ind:
				match_ind = -1
			if s.begins_with("match "):
				match_ind = ind
			elif match_ind >= 0 and ind == match_ind + 1 and s.ends_with(":"):
				cc += 1
			var level := ind - int(f.indent) - 1
			if level > deepest:
				deepest = level
				deep_line = k + 1
		f.complexity = cc
		if cc >= int(cfg.complex_min) and not _silenced(info, f.line - 1, "complex"):
			var sev := 1 if cc <= 30 else 2 if cc <= 50 else 3
			_add("complex", sev, f, f.file, f.line, f.end, "complexity %d" % cc,
				"%s has cyclomatic complexity %d over %d lines (grade %s)." % [f.name, cc, f.end - f.line + 1, _grade(cc)], "complex", cc)
		if deepest >= int(cfg.nest_min) and not _silenced(info, deep_line - 1, "nesting", f):
			_add("nesting", 1 if deepest < 7 else 2, f, f.file, deep_line, deep_line, "%d levels" % deepest,
				"%s nests %d blocks deep (deepest at line %d)." % [f.name, deepest, deep_line], "nesting", deepest)


func _grade(cc: int) -> String:
	return "A" if cc <= 5 else "B" if cc <= 10 else "C" if cc <= 20 else "D" if cc <= 30 else "E" if cc <= 40 else "F"


func _flag_duplicates() -> void:
	var win := int(cfg.dup_min_lines)
	var seen := {}  # window text -> [[file, start line idx], ...]
	var norm_cache := {}
	for rel in files:
		var info: Dictionary = files[rel]
		var norm: Array = []  # [line idx, text]
		for k in info.code.size():
			var s: String = info.code[k].strip_edges()
			if s == "" or s.begins_with("func ") or s.begins_with("static func "):
				if s != "":
					norm.append([k, "\u0001"])  # function edges break windows
				continue
			var t := " ".join(s.split(" ", false))
			norm.append([k, t])
		norm_cache[rel] = norm
		for i in range(0, norm.size() - win + 1):
			var parts: PackedStringArray = []
			var chars := 0
			var ok := true
			for j in win:
				var t: String = norm[i + j][1]
				if t == "\u0001":
					ok = false
					break
				parts.append(t)
				chars += t.length()
			if not ok or chars < win * 12:  # ignore runs of tiny lines (else:, pass, })
				continue
			var key := "\n".join(parts)
			seen.get_or_add(key, []).append([rel, i])
	# Merge overlapping windows into blocks: group by the pair of places.
	var blocks := {}  # "relA|relB|startA" -> [relA, ia, relB, ib, count]
	for key in seen:
		var at: Array = seen[key]
		if at.size() < 2:
			continue
		var a: Array = at[0]
		for other in at.slice(1):
			if other[0] == a[0] and absi(other[1] - a[1]) < win:
				continue  # overlapping copy of itself
			var off_b: int = other[1] - a[1]
			var bkey := "%s|%s|%d" % [a[0], other[0], off_b]
			var b: Array = blocks.get_or_add(bkey, [])
			b.append(a[1])
	var made := {}
	for bkey in blocks:
		var starts: Array = blocks[bkey]
		starts.sort()
		var rel_a: String = bkey.get_slice("|", 0)
		var rel_b: String = bkey.get_slice("|", 1)
		var off := int(bkey.get_slice("|", 2))
		var run_start: int = starts[0]
		var prev: int = starts[0]
		for idx in range(1, starts.size() + 1):
			var cur: int = starts[idx] if idx < starts.size() else -999
			if cur == prev + 1:
				prev = cur
				continue
			var na: Array = norm_cache[rel_a]
			var nb: Array = norm_cache[rel_b]
			var a_line: int = na[run_start][0] + 1
			var a_end: int = na[prev + win - 1][0] + 1
			var b_line: int = nb[run_start + off][0] + 1
			var length := prev - run_start + win
			var id := "%s:%d|%s:%d" % [rel_a, a_line, rel_b, b_line]
			if not made.has(id):
				made[id] = true
				var fa := _func_at(rel_a, a_line)
				var fb := _func_at(rel_b, b_line)
				var info_a: Dictionary = files[rel_a]
				if not _silenced(info_a, a_line - 1, "duplicate"):
					var f := fa.duplicate()
					f.heat = maxi(int(fa.get("heat", 1)), int(fb.get("heat", 1)))
					_add("duplicate", 1 if length < 16 else 2, f, rel_a, a_line, a_end,
						"%s:%d" % [rel_b, b_line],
						"%d lines in %s (line %d) repeat in %s (line %d%s)." % [length, rel_a, a_line, rel_b, b_line, ", " + str(fb.get("name", "")) if fb.has("name") else ""],
						"%s|%s" % [rel_b, fb.get("name", "")], length)
			if cur != -999:
				run_start = cur
				prev = cur


func _func_at(rel: String, line: int) -> Dictionary:
	for fid in files[rel].funcs:
		var f: Dictionary = funcs[fid]
		if line >= f.line and line <= f.end:
			return f
	return {}


func _flag_cycles() -> void:
	var edges := {}
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		for t in f.calls:
			var tf: String = funcs[t].file
			if tf != f.file:
				edges["%s>%s" % [f.file, tf]] = [fid, t]
	var done := {}
	for e in edges:
		var a: String = e.get_slice(">", 0)
		var b: String = e.get_slice(">", 1)
		if done.has(b + ">" + a) or not edges.has(b + ">" + a):
			continue
		done[e] = true
		var f: Dictionary = funcs[edges[e][0]]
		var g: Dictionary = funcs[edges[b + ">" + a][0]]
		if _silenced(files[a], f.line - 1, "cycle"):
			continue
		var fake := {"name": f.name, "heat": maxi(f.heat, g.heat), "callers": {}}
		_add("cycle", 1, fake, a, f.line, f.line, b,
			"%s calls %s (%s), and %s calls back into %s (%s)." % [a, b, funcs[edges[e][1]].name, b, a, funcs[edges[b + ">" + a][1]].name], b)


# The call graph the app draws: every function with its place and heat, and who calls whom from which line.
# Short keys keep scan_last.json small. root_ids are the per-tick entry points, frame_ids the per-frame ones.
func _graph(frame_roots: Array) -> Dictionary:
	var nodes := {}
	var edges := {}
	for fid in funcs:
		var f: Dictionary = funcs[fid]
		nodes[fid] = {"f": f.file, "n": f.qname, "l": f.line, "e": f.end, "h": f.heat, "cc": int(f.get("complexity", 1))}
		if not f.calls.is_empty():
			edges[fid] = f.calls.duplicate()
	# State keys: "w" lists the keys a sim function writes, "r" the keys any function reads, out of the keys the sim
	# writes. The report viewer's "What breaks?" uses them to find readers of what a function changes.
	var written := {}
	for fid in funcs:
		if funcs[fid].sim:
			var w := _keys_of(funcs[fid], true)
			if not w.is_empty():
				nodes[fid]["w"] = w
				for key in w:
					written[key] = true
	for fid in funcs:
		var r: Array = []
		for key in _keys_of(funcs[fid], false):
			if written.has(key):
				r.append(key)
		if not r.is_empty():
			nodes[fid]["r"] = r
	var root_ids: Array = []
	for r in cfg.roots:
		var s := str(r)
		var file := ""
		var meth := s.get_slice(".", 1)
		if ":" in s:
			file = s.get_slice(":", 0)
			meth = s.get_slice(":", 1)
		elif by_class.has(s.get_slice(".", 0)):
			file = by_class[s.get_slice(".", 0)]
		if funcs.has("%s:%s" % [file, meth]):
			root_ids.append("%s:%s" % [file, meth])
	return {"nodes": nodes, "edges": edges, "root_ids": root_ids, "frame_ids": frame_roots}


# The state keys a function writes (writes=true) or reads, by the last key of each chain (p.vx, s.players[i].hp, d["x"]).
# A read is a chain that isn't the left side of a plain "=", ending before a method call (p.moves.has(m) reads moves).
func _keys_of(f: Dictionary, writes: bool) -> Array:
	var info: Dictionary = files[f.file]
	var keys := {}
	for k in range(f.line, f.end):
		var c: String = info.code[k]
		var t := c.strip_edges()
		if t.begins_with("func ") or t.begins_with("static func "):
			continue
		if writes:
			if t.begins_with("var ") or t.begins_with("const "):
				continue
			for m in _re.write.search_all(c):
				if m.get_string(1) != "self":
					var key := _last_key(_raw(info, k, m, 2))
					if key != "":
						keys[key] = true
			continue
		for m in _re.read.search_all(c):
			var rest := c.substr(m.get_end()).strip_edges(true, false)
			if rest.begins_with("=") and not rest.begins_with("=="):
				continue
			var parts: Array = []
			for pm in _re.chain_part.search_all(_raw(info, k, m, 2)):
				parts.append(pm.get_string(1) if pm.get_string(1) != "" else pm.get_string(2))
			if rest.begins_with("("):
				parts.pop_back()
			for i in range(parts.size() - 1, -1, -1):
				if parts[i] != "":
					keys[parts[i]] = true
					break
	var out := keys.keys()
	out.sort()
	return out


# Ranking: severity x heat (every tick > every frame > other) x dependents. Determinism risks first on ties.
func _rank() -> void:
	var ids := {}
	for fl in flags:  # two flags of the same kind between the same functions: keep their ids apart
		var n: int = ids.get(fl.id, 0) + 1
		ids[fl.id] = n
		if n > 1:
			fl.id += "#%d" % n
	for fl in flags:
		var sev_w: int = [0, 1, 3, 9][fl.severity]
		var heat_w: int = [0, 1, 2, 4][fl.heat]
		var dep_w := 1.0 + minf(fl.callers, 20) / 10.0
		var group_w := 1.5 if fl.group == "determinism" else 1.0
		fl.score = snappedf(sev_w * heat_w * dep_w * group_w, 0.1)
	flags.sort_custom(func(a, b):
		if a.score != b.score:
			return a.score > b.score
		return a.id < b.id)
	for i in flags.size():
		flags[i].rank = i + 1


# --- reports -----------------------------------------------------------------

## Marks each flag new, worse, better or same against an earlier report, and lists the fixed ones.
static func compare(now: Dictionary, before: Dictionary) -> Dictionary:
	var old := {}
	for fl in before.get("flags", []):
		old[fl.id] = fl
	var seen := {}
	for fl in now.flags:
		seen[fl.id] = true
		if not old.has(fl.id):
			fl.change = "new"
		elif fl.severity > int(old[fl.id].severity):
			fl.change = "worse"
		elif fl.severity < int(old[fl.id].severity):
			fl.change = "better"
		elif int(fl.get("amount", 0)) > int(old[fl.id].get("amount", 0)):
			fl.change = "worse"
		elif int(fl.get("amount", 0)) < int(old[fl.id].get("amount", 0)):
			fl.change = "better"
		else:
			fl.change = "same"
	var fixed: Array = []
	for id in old:
		if not seen.has(id):
			fixed.append(old[id])
	now.fixed = fixed
	return now


func excerpt(fl: Dictionary, around: int = 3) -> String:
	if not files.has(fl.file):
		return ""
	var lines: PackedStringArray = files[fl.file].lines
	var out := ""
	var a := maxi(int(fl.line) - 1 - around, 0)
	var b := mini(maxi(int(fl.line) + around, mini(int(fl.end), int(fl.line) + 12)), lines.size())
	for i in range(a, b):
		out += "%s %5d  %s\n" % [">" if i + 1 == int(fl.line) else " ", i + 1, lines[i].replace("\t", "    ")]
	return out


func markdown(report: Dictionary, limit: int = 60) -> String:
	var s: Dictionary = report.stats
	var t := "# Willow scan: %s\n\n" % report.project.get_file()
	t += "%s. %d files, %d functions (%d sim, %d run every tick from %s). %d flags. Scan took %d ms.\n\n" % [
		report.created, s.files, s.functions, s.sim_functions, s.per_tick_functions, ", ".join(report.roots), s.flags, s.ms]
	var counts := {}
	for fl in report.flags:
		counts[fl.kind] = counts.get(fl.kind, 0) + 1
	t += "| Flag | Count |\n|---|---|\n"
	for kind in KIND_INFO:
		if counts.has(kind):
			t += "| %s | %d |\n" % [KIND_INFO[kind].title, counts[kind]]
	if report.has("fixed"):
		var newc: int = report.flags.filter(func(f): return f.get("change", "") == "new").size()
		var worse: int = report.flags.filter(func(f): return f.get("change", "") == "worse").size()
		t += "\nSince the last scan: %d new, %d worse, %d fixed.\n" % [newc, worse, report.fixed.size()]
	t += "\n## Ranked flags (top %d)\n\n" % mini(limit, report.flags.size())
	var heat_names := ["", "other", "every frame", "every sim tick"]
	for fl in report.flags.slice(0, limit):
		t += "### %d. %s: %s\n" % [fl.rank, fl.title, fl.detail]
		t += "- **Where:** `%s:%d`%s, runs %s, score %.1f%s\n" % [fl.file, fl.line, " in `%s`" % fl.func if fl.func != "" else "", heat_names[fl.heat], fl.score, "  (%s)" % fl.change if fl.has("change") else ""]
		t += "- **Why:** %s\n- **Fix:** %s\n- **Rollback risk:** %s\n" % [fl.reason, fl.fix, fl.risk]
		var ex := excerpt(fl, 1)
		if ex != "":
			t += "\n```gdscript\n%s```\n" % ex
		t += "\n"
	return t
