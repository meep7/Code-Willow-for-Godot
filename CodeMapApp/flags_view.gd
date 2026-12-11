extends VBoxContainer
## Code flags panel: scans the game's .gd files with scan.gd and lists the flags, most important first.
## Click a flag to see where it is, why it matters, how to fix it and the lines around it.

const Scan := preload("res://scan.gd")
const LAST := "user://scan_last.json"
const BASELINE := "user://scan_baseline.json"
const HEAT := ["", "other", "every frame", "every sim tick"]

signal scanned(report: Dictionary)

var show_text: Callable  # set by main.gd: shows a flag's details in the shared details pane
var show_func: Callable  # set by main.gd: puts the flagged function in the middle of the call graph
var scanner := Scan.new()
var report := {}
var shown: Array = []
var folder: LineEdit
var filter: OptionButton
var summary: Label
var list: ItemList
var picker: FileDialog
var _busy := false


func _init() -> void:
	var bar := HBoxContainer.new()
	add_child(bar)
	folder = LineEdit.new()
	folder.placeholder_text = "Game folder (the one with project.godot)"
	folder.size_flags_horizontal = SIZE_EXPAND_FILL
	folder.text_submitted.connect(func(_t): _scan())
	bar.add_child(folder)
	var browse := Button.new()
	browse.text = "Choose..."
	browse.pressed.connect(func(): picker.popup_centered_ratio(0.6))
	bar.add_child(browse)
	var go := Button.new()
	go.text = "Scan"
	go.pressed.connect(_scan)
	bar.add_child(go)
	filter = OptionButton.new()
	for t in ["All flags", "Rollback risks", "Structure", "New or worse since baseline"]:
		filter.add_item(t)
	filter.item_selected.connect(func(_i): _fill())
	bar.add_child(filter)
	var keep := Button.new()
	keep.text = "Save as baseline"
	keep.tooltip_text = "The next scan marks each flag new, worse or better than this one and lists the fixed ones"
	keep.pressed.connect(_save_baseline)
	bar.add_child(keep)
	summary = Label.new()
	add_child(summary)
	list = ItemList.new()
	list.size_flags_vertical = SIZE_EXPAND_FILL
	list.item_selected.connect(_pick)
	add_child(list)
	picker = FileDialog.new()
	picker.file_mode = FileDialog.FILE_MODE_OPEN_DIR
	picker.access = FileDialog.ACCESS_FILESYSTEM
	picker.dir_selected.connect(func(d):
		folder.text = d
		_scan())
	add_child(picker)
	if FileAccess.file_exists(LAST):
		var saved = JSON.parse_string(FileAccess.get_file_as_string(LAST))
		if saved is Dictionary and saved.has("flags"):
			report = saved
			folder.text = str(report.get("project", ""))
			_fill()


## Called when the panel is shown; fills in the folder the game reported if none is set yet.
func opened(game_root: String) -> void:
	if folder.text == "" and game_root != "":
		folder.text = game_root.rstrip("/\\")
	if report.is_empty() and folder.text != "":
		_scan()


func _scan() -> void:
	var dir := folder.text.strip_edges()
	if not FileAccess.file_exists(dir.path_join("project.godot")):
		summary.text = "No project.godot in that folder."
		return
	if _busy:
		return
	_busy = true
	summary.text = "Scanning %s..." % dir.get_file()
	# The scan reads every .gd file (a few seconds on a big game), so it runs on its own thread.
	var worker := Thread.new()
	worker.start(scanner.scan.bind(dir))
	while worker.is_alive():
		await get_tree().process_frame
	report = worker.wait_to_finish()
	_busy = false
	if FileAccess.file_exists(BASELINE):
		var old = JSON.parse_string(FileAccess.get_file_as_string(BASELINE))
		if old is Dictionary and str(old.get("project", "")) == report.project:
			Scan.compare(report, old)
	for fl in report.flags:
		fl.excerpt = scanner.excerpt(fl, 3)
	var f := FileAccess.open(LAST, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(report))
	_fill()
	scanned.emit(report)


func _save_baseline() -> void:
	if report.is_empty():
		return
	var f := FileAccess.open(BASELINE, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(report))
		summary.text += "  Saved as baseline."


func _fill() -> void:
	list.clear()
	shown.clear()
	if report.is_empty():
		return
	var mode := filter.selected
	for fl in report.flags:
		if mode == 1 and fl.group != "determinism":
			continue
		if mode == 2 and fl.group != "structure":
			continue
		if mode == 3 and fl.get("change", "") not in ["new", "worse"]:
			continue
		shown.append(fl)
		var tag := "  [%s]" % fl.change if fl.get("change", "same") != "same" else ""
		var i := list.add_item("%d. %s: %s  (%s:%d)%s" % [fl.rank, fl.title, fl.detail, fl.file, fl.line, tag])
		var sev := int(fl.severity)
		list.set_item_custom_fg_color(i, Color(1, 0.45, 0.4) if sev == 3 else Color(1, 0.8, 0.4) if sev == 2 else Color(0.8, 0.8, 0.8))
	var s: Dictionary = report.get("stats", {})
	var risks: int = report.flags.filter(func(f): return f.group == "determinism").size()
	summary.text = "%d flags, %d of them rollback risks. %d files, %d functions, %d run every sim tick. %s" % [
		report.flags.size(), risks, int(s.get("files", 0)), int(s.get("functions", 0)), int(s.get("per_tick_functions", 0)), str(report.get("created", ""))]
	if mode == 3 and not report.has("fixed"):
		summary.text += "  No baseline yet: press Save as baseline, change the code, then Scan."
	if report.has("fixed"):
		var newc: int = report.flags.filter(func(f): return f.get("change", "") == "new").size()
		var worse: int = report.flags.filter(func(f): return f.get("change", "") == "worse").size()
		summary.text += "  Since baseline: %d new, %d worse, %d fixed." % [newc, worse, report.fixed.size()]


func _pick(i: int) -> void:
	var fl: Dictionary = shown[i]
	var t := "%s\n%s\n\n" % [fl.title.to_upper(), fl.detail]
	t += "Where: %s:%d%s, runs %s, called from %d places, score %.1f\n" % [fl.file, fl.line, " in " + fl.func if fl.func != "" else "", HEAT[int(fl.heat)], int(fl.callers), float(fl.score)]
	t += "Why: %s\nFix: %s\nRollback risk: %s\n" % [fl.reason, fl.fix, fl.risk]
	t += "Silence it (if it's fine): add  #@ok %s  at the end of the line or the func line.\n\n" % fl.kind
	t += str(fl.get("excerpt", ""))
	if show_func.is_valid() and str(fl.get("fid", "")) != "":
		show_func.call(str(fl.fid))
	if show_text.is_valid():
		show_text.call(t)
