extends Control
## Code Map app: receives data from the game's CodeMap recorder and draws planes and arrows.

const PORT := 47800
var server := TCPServer.new()
var peer: StreamPeerTCP
var buf := PackedByteArray()
var data := {"planes": {}, "arrows": {}, "plane": "", "root": ""}
var selected := ""
const XRay := preload("res://xray.gd")
const Flags := preload("res://flags_view.gd")
const Graph := preload("res://graph_view.gd")
const BEFORE := "user://before.json"
var before := {}
var xray: Control
var board_scroll: ScrollContainer
var xray_scroll: ScrollContainer
var open_keys := {}
var status: Label
var board: HBoxContainer
var details: RichTextLabel
var flags_view: Control
var graph_view: Control
var code_box: HSplitContainer
var view_button: CheckButton
var overhead: Label
var _last_line := 0
var _board_key := 0       # hash of the board's layout when it was last built
var _board_ui := {"info": {}, "buttons": {}}

func _ready() -> void:
	var root := VBoxContainer.new()
	root.set_anchors_and_offsets_preset(PRESET_FULL_RECT, PRESET_MODE_MINSIZE, 10)
	add_child(root)
	var bar := HBoxContainer.new()
	root.add_child(bar)
	var detail := CheckButton.new()
	detail.text = "Record every caller"
	detail.toggled.connect(func(on): _send("detail" if on else "normal"))
	bar.add_child(detail)
	var reset := Button.new()
	reset.text = "Reset data"
	reset.pressed.connect(func(): _send("reset"))
	bar.add_child(reset)
	var log_button := Button.new()
	log_button.text = "Route and freezes"
	log_button.pressed.connect(func():
		selected = ""
		_show_log())
	bar.add_child(log_button)
	var view := CheckButton.new()
	view_button = view
	view.text = "X-ray"
	view.toggled.connect(func(_on): _code_box())
	bar.add_child(view)
	var keep := Button.new()
	keep.text = "Save as Before"
	keep.pressed.connect(_save_before)
	bar.add_child(keep)
	var drop := Button.new()
	drop.text = "Clear Before"
	drop.pressed.connect(func():
		before = {}
		DirAccess.remove_absolute(BEFORE)
		_draw_board())
	bar.add_child(drop)
	var flags_button := CheckButton.new()
	flags_button.text = "Code flags"
	flags_button.tooltip_text = "Rollback risks and code worth cleaning up, ranked (scans the game's .gd files)"
	flags_button.toggled.connect(func(on):
		flags_view.visible = on
		_code_box()
		if on:
			flags_view.opened(str(data.get("root", ""))))
	bar.add_child(flags_button)
	var graph_button := CheckButton.new()
	graph_button.text = "Call graph"
	graph_button.tooltip_text = "Who calls a function and what it calls; click a flag or a box to move around"
	graph_button.toggled.connect(func(on):
		graph_view.visible = on
		_code_box()
		if on:
			flags_view.opened(str(data.get("root", "")))
			graph_view.set_report(flags_view.report))
	bar.add_child(graph_button)
	status = Label.new()
	bar.add_child(status)
	overhead = Label.new()
	overhead.tooltip_text = "What the recorder itself costs the game, so its numbers can be trusted"
	overhead.modulate = Color(0.75, 0.8, 0.9)
	bar.add_child(overhead)
	var split := VSplitContainer.new()
	split.size_flags_vertical = SIZE_EXPAND_FILL
	root.add_child(split)
	var scroll := ScrollContainer.new()
	scroll.custom_minimum_size.y = 300
	split.add_child(scroll)
	board_scroll = scroll
	xray_scroll = ScrollContainer.new()
	xray_scroll.custom_minimum_size.y = 300
	xray_scroll.visible = false
	split.add_child(xray_scroll)
	split.move_child(xray_scroll, 1)
	xray = XRay.new()
	xray_scroll.add_child(xray)
	board = HBoxContainer.new()
	board.size_flags_vertical = SIZE_EXPAND_FILL
	scroll.add_child(board)
	details = RichTextLabel.new()
	details.selection_enabled = true
	split.add_child(details)
	code_box = HSplitContainer.new()
	code_box.visible = false
	code_box.custom_minimum_size.y = 300
	split.add_child(code_box)
	split.move_child(code_box, 2)
	flags_view = Flags.new()
	flags_view.visible = false
	flags_view.size_flags_horizontal = SIZE_EXPAND_FILL
	flags_view.show_text = func(t: String): details.text = t
	code_box.add_child(flags_view)
	graph_view = Graph.new()
	graph_view.visible = false
	graph_view.size_flags_horizontal = SIZE_EXPAND_FILL
	graph_view.size_flags_stretch_ratio = 2.0
	graph_view.show_text = func(t: String): details.text = t
	code_box.add_child(graph_view)
	flags_view.scanned.connect(func(r: Dictionary):
		if graph_view.visible:
			graph_view.set_report(r))
	flags_view.show_func = func(fid: String):
		if graph_view.visible:
			graph_view.focus(fid)
	if FileAccess.file_exists(BEFORE):
		var saved = JSON.parse_string(FileAccess.get_file_as_string(BEFORE))
		if saved is Dictionary:
			before = saved
	var err := server.listen(PORT, "127.0.0.1")
	status.text = "Waiting for the game..." if err == OK else "Port %d is busy. Is the app already open?" % PORT

# The flags list and the call graph share one row under the board; the board hides while either is open.
func _code_box() -> void:
	var on: bool = flags_view.visible or graph_view.visible
	code_box.visible = on
	code_box.custom_minimum_size.y = 560 if graph_view.visible else 300  # the graph needs room to spread out
	board_scroll.visible = not on and not view_button.button_pressed
	xray_scroll.visible = not on and view_button.button_pressed


func _send(c: String) -> void:
	if peer and peer.get_status() == StreamPeerTCP.STATUS_CONNECTED:
		peer.put_data((c + "\n").to_utf8_buffer())

func _process(_delta: float) -> void:
	if server.is_connection_available():
		peer = server.take_connection()
		buf.clear()
		status.text = "Game connected"
	if peer == null:
		return
	peer.poll()
	if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		peer = null
		status.text = "Game closed. Last data is still shown."
		return
	var n := peer.get_available_bytes()
	if n <= 0:
		return
	buf.append_array(peer.get_data(n)[1])
	var end := buf.rfind(10)
	if end < 0:
		return
	var lines := buf.slice(0, end).get_string_from_utf8().split("\n")
	buf = buf.slice(end + 1)
	if lines[-1].hash() == _last_line:
		return  # nothing changed since the last snapshot
	_last_line = lines[-1].hash()
	var msg = JSON.parse_string(lines[-1])  # only the newest snapshot matters
	if msg is Dictionary and msg.has("arrows") and msg.has("planes"):
		data = msg
		_show_overhead()
		_draw_board()

# Sent by recorders from this repo (recorder/codemap.gd); older recorders send nothing and the label stays empty.
func _show_overhead() -> void:
	var o: Dictionary = data.get("overhead", {})
	if o.is_empty():
		overhead.text = ""
		return
	overhead.text = "Willow cost: %.3f ms/frame avg, %.2f ms worst, %.1f KB/s sent" % [o.get("avg_ms", 0.0), o.get("max_ms", 0.0), o.get("kb_per_s", 0.0)]
	overhead.modulate = Color(1, 0.6, 0.5) if float(o.get("avg_ms", 0.0)) > 0.5 else Color(0.75, 0.8, 0.9)


func _color(a: Dictionary) -> Color:
	if a.timed == 0:
		return Color.GRAY
	var share: float = a.max_usec / 16667.0
	return Color("6bd58b") if share < 0.1 else Color("ffd24a") if share < 0.4 else Color("ff6b6b")

## The board's layout changes only when a screen, an action or a button appears, so it is rebuilt only then;
## every other snapshot (twice a second while the game runs) just updates the numbers in place. Rebuilding every
## time made the board flicker and dropped a click that landed while it was being rebuilt.
func _draw_board() -> void:
	var names: Array = data.planes.keys()
	for a in data.arrows.values():
		if not a.from in names:
			names.append(a.from)
	var depth := _depths(names)
	names.sort_custom(func(x, y): return depth.get(x, 99) < depth.get(y, 99))
	if names.size() > 1 and not data.arrows.values().any(func(a): return a.from == "start"):
		names.erase("start")
	var layout := []
	for p in names:
		layout.append([p, data.planes.get(p, {}).has("frames"), data.planes.get(p, {}).get("options", [])])
	for id in data.arrows:
		layout.append([id, data.arrows[id].from, data.arrows[id].to])
	var key := hash([layout, data.plane, not before.is_empty()])
	if key != _board_key:
		_board_key = key
		_build_board(names, depth)
	_fill_board(depth)
	xray.show_data(data, names, depth)
	_show_details()


func _build_board(names: Array, depth: Dictionary) -> void:
	for c in board.get_children():
		board.remove_child(c)
		c.queue_free()
	_board_ui = {"info": {}, "buttons": {}}
	for p in names:
		var panel := PanelContainer.new()
		panel.custom_minimum_size.x = 260
		board.add_child(panel)
		var col := VBoxContainer.new()
		panel.add_child(col)
		var title := Label.new()
		title.text = str(p) + ("   (you are here)" if p == data.plane else "")
		title.add_theme_font_size_override("font_size", 22)
		col.add_child(title)
		if data.planes.has(p):
			var info := Label.new()
			col.add_child(info)
			_board_ui.info[p] = info
		var keys := VBoxContainer.new()
		keys.visible = open_keys.get(p, false)
		var key_count := 0
		for id in data.arrows:
			var a: Dictionary = data.arrows[id]
			if a.from != p:
				continue
			var b := Button.new()
			b.pressed.connect(func():
				selected = id
				_show_details())
			_board_ui.buttons[id] = b
			if str(a.get("label", "")).begins_with("key "):
				keys.add_child(b)
				key_count += 1
			else:
				col.add_child(b)
		for option in data.planes.get(p, {}).get("options", []):
			if not data.arrows.has(str(p) + ": " + option):
				var unused := Label.new()
				unused.text = "○ %s  (not tried)" % option
				unused.modulate.a = 0.5
				col.add_child(unused)
		if key_count > 0:
			var fold := Button.new()
			fold.text = "Keys pressed here (%d)" % key_count
			fold.pressed.connect(func():
				keys.visible = not keys.visible
				open_keys[p] = keys.visible)
			col.add_child(fold)
		col.add_child(keys)


func _fill_board(depth: Dictionary) -> void:
	for p in _board_ui.info:
		var s: Dictionary = data.planes[p]
		var t := "avg frame %.1f ms, worst %.1f ms\nslow frames: %d" % [s.get("total_usec", 0) / maxf(s.get("frames", 0), 1) / 1000.0, s.get("max_usec", 0) / 1000.0, s.get("over_budget", 0)]
		var old: Dictionary = before.get("planes", {}).get(p, {})
		if old.get("frames", 0) > 0 and s.get("frames", 0) > 0:
			t += "\nbefore: avg %.1f ms, worst %.1f ms" % [old.total_usec / old.frames / 1000.0, old.max_usec / 1000.0]
		_board_ui.info[p].text = t
	for id in _board_ui.buttons:
		var a: Dictionary = data.arrows[id]
		var b: Button = _board_ui.buttons[id]
		var shape := "●"
		if a.to != "":
			shape = "▲" if depth.get(a.to, 99) < depth.get(a.from, 99) else "▼" if depth.get(a.to, 99) == depth.get(a.from, 99) + 1 else "◆"
		b.text = "%s %s%s  x%d" % [shape, a.get("label", id), ("  > " + a.to) if a.to != "" else "", a.count] + _change(id, a)
		b.add_theme_color_override("font_color", _color(a))

func _save_before() -> void:
	before = data.duplicate(true)
	var f := FileAccess.open(BEFORE, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(before))
	_draw_board()

# Average cost now against the saved run. Under 0.5 ms is treated as noise.
func _change(id: String, a: Dictionary) -> String:
	var old: Dictionary = before.get("arrows", {}).get(id, {})
	if old.get("timed", 0) == 0 or a.timed == 0:
		return ""
	var diff: float = (a.total_usec / a.timed - old.total_usec / old.timed) / 1000.0
	if absf(diff) < 0.5:
		return "   same"
	return "   %.1f ms %s" % [absf(diff), "slower" if diff > 0 else "faster"]

func _depths(names: Array) -> Dictionary:
	var depth := {}
	var order := names.duplicate()
	if data.get("home", "") in order:  # depth is measured from the main menu
		order.erase(data.home)
		order.push_front(data.home)
	for start in order:
		if depth.has(start):
			continue
		depth[start] = 0
		var queue := [start]
		while not queue.is_empty():
			var at = queue.pop_front()
			for a in data.arrows.values():
				if a.from == at and a.to != "" and not depth.has(a.to):
					depth[a.to] = depth[at] + 1
					queue.append(a.to)
	return depth

func _show_log() -> void:
	var t := ""
	var errs: Array = data.get("errors", [])
	if not errs.is_empty():
		t += "SCRIPT ERRORS (newest last)\n"
		for e in errs:
			t += "  %s  at %s, on %s after %s%s\n" % [e.msg, e.at, e.plane, e.after, "  (x%d)" % e.count if int(e.get("count", 1)) > 1 else ""]
		t += "\n"
	t += "FREEZES (over 100 ms)\n"
	for h in data.get("hitches", []):
		t += "  %d ms on %s, after %s\n" % [h.ms, h.plane, h.after]
	t += "\nYOUR ROUTE (newest first)\n"
	var route: Array = data.get("route", []).duplicate()
	route.reverse()
	for r in route:
		t += "  %s%s\n" % [r.id, "   %.1f ms" % (r.usec / 1000.0) if r.usec >= 0 else ""]
	details.text = t

func _show_details() -> void:
	if flags_view.visible or graph_view.visible:  # the code panels own the details pane while open
		return
	if not data.arrows.has(selected):
		_show_log()
		return
	var a: Dictionary = data.arrows[selected]
	var t := "%s    taken %d times\n" % [selected, a.count]
	if a.timed > 0:
		t += "average %.3f ms, worst %.3f ms\n" % [a.total_usec / a.timed / 1000.0, a.max_usec / 1000.0]
	for key in a.callers:
		t += "\n" + _code(key)
	if t != details.text:  # leave the scroll position alone when nothing changed
		details.text = t

# key looks like res://scripts/game.gd:120:_toggle_pause
func _code(key: String) -> String:
	var parts := key.rsplit(":", true, 2)
	if parts.size() < 3:
		return key + "\n"
	var path := parts[0]
	var line := int(parts[1])
	var extra := parts[2].split("|")
	var out := "%s  %s\n" % [extra[0], path]
	if ".." in path or not path.ends_with(".gd"):
		return out
	var file := FileAccess.open(str(data.root).path_join(path.trim_prefix("res://")), FileAccess.READ)
	if file == null:
		return out
	var src := file.get_as_text().split("\n")
	if line == 0:  # button hook: find the function, or the button's text for inline code
		var want := "func %s(" % extra[0]
		var text := '"%s"' % extra[-1]
		for i in src.size():
			if want in src[i]:
				line = i + 1
				break
			if line == 0 and text in src[i]:
				line = i + 1
		if line == 0:
			return out
	var first := clampi(line - 1, 0, src.size() - 1)
	while first > 0 and not (src[first].begins_with("func ") or src[first].begins_with("static func ")):
		first -= 1
	for i in range(first, mini(src.size(), line + 6)):
		out += "%s %4d  %s\n" % [">" if i + 1 == line else " ", i + 1, src[i]]
	return out
