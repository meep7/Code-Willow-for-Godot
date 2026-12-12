extends VBoxContainer
## Call graph: one function in the middle, the functions that call it on the left and the ones it calls on the right.
## Click any box to move to it; Back returns. Colour shows how often the code runs (every sim tick, every frame,
## other) and an outline means the scan flagged something in it. The details pane shows the function's path
## from the sim's step function, its flags and its code.
##
## Built from the "graph" part of a scan report (scan.gd), so it reads calls by name like the scan does:
## dynamic calls (call("name"), Callables chosen at run time) are not shown.

const BOX_H := 30
const GAP := 8
const LANE := 70          # room for the curves between columns
const MAX_ROWS := 24
const HEAT := ["", "other", "every frame", "every sim tick"]
const FILL := [Color(0.22, 0.22, 0.25), Color(0.22, 0.22, 0.25), Color(0.42, 0.31, 0.1), Color(0.46, 0.15, 0.13)]

var show_text: Callable  # set by main.gd: writes into the shared details pane
var report := {}
var nodes := {}
var edges := {}
var callers := {}         # fid -> {caller fid: line}
var flags_by := {}        # fid -> [flags]
var focus_id := ""
var history: Array = []
var all_left := false
var all_right := false

var back: Button
var find: LineEdit
var hits: PopupMenu
var hit_ids: Array = []
var where: Label
var scroll: ScrollContainer
var canvas: Canvas
var box := Vector2(300, BOX_H)
var col_x := [16.0, 386.0, 756.0]


class Canvas extends Control:
	var curves: Array = []  # [from, to, color]

	func _draw() -> void:
		for c in curves:
			var a: Vector2 = c[0]
			var b: Vector2 = c[1]
			var pts := PackedVector2Array()
			var dx := (b.x - a.x) * 0.5
			for i in 17:
				var t := i / 16.0
				var u := 1.0 - t
				pts.append(u * u * u * a + 3 * u * u * t * (a + Vector2(dx, 0)) + 3 * u * t * t * (b - Vector2(dx, 0)) + t * t * t * b)
			draw_polyline(pts, c[2], 1.5, true)


func _init() -> void:
	var bar := HBoxContainer.new()
	add_child(bar)
	back = Button.new()
	back.text = "Back"
	back.disabled = true
	back.pressed.connect(_back)
	bar.add_child(back)
	var home := Button.new()
	home.text = "Sim step"
	home.tooltip_text = "Go to the function the sim runs every tick"
	home.pressed.connect(func():
		var r: Array = report.get("graph", {}).get("root_ids", [])
		if not r.is_empty():
			focus(str(r[0])))
	bar.add_child(home)
	find = LineEdit.new()
	find.placeholder_text = "Find a function..."
	find.custom_minimum_size.x = 260
	find.text_changed.connect(_search)
	find.text_submitted.connect(func(_t):
		if not hit_ids.is_empty():
			_pick_hit(0))
	bar.add_child(find)
	hits = PopupMenu.new()
	hits.id_pressed.connect(_pick_hit)
	add_child(hits)
	where = Label.new()
	where.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(where)
	var legend := Label.new()
	legend.text = "Callers on the left, calls on the right. Red runs every sim tick, amber every frame, grey other. An outline and a number in brackets mean flags."
	legend.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	legend.modulate = Color(0.75, 0.8, 0.9)
	add_child(legend)
	scroll = ScrollContainer.new()
	scroll.size_flags_vertical = SIZE_EXPAND_FILL
	add_child(scroll)
	canvas = Canvas.new()
	scroll.add_child(canvas)
	scroll.resized.connect(func():
		if focus_id != "" and is_visible_in_tree():
			_layout())
	visibility_changed.connect(func():
		if visible and focus_id != "":
			_layout.call_deferred())


## Takes a scan report. Keeps the current function if it still exists, otherwise starts at the sim's step.
func set_report(r: Dictionary) -> void:
	report = r
	var g: Dictionary = r.get("graph", {})
	nodes = g.get("nodes", {})
	edges = g.get("edges", {})
	callers.clear()
	for a in edges:
		for b in edges[a]:
			if not callers.has(b):
				callers[b] = {}
			callers[b][a] = int(edges[a][b])
	flags_by.clear()
	for fl in r.get("flags", []):
		var fid := str(fl.get("fid", ""))
		if fid == "":
			fid = "%s:%s" % [fl.file, fl.func]
		if not flags_by.has(fid):
			flags_by[fid] = []
		flags_by[fid].append(fl)
	if nodes.is_empty():
		where.text = "No call graph in this scan. Press Scan in Code flags to build one." if not r.is_empty() else "Scan a game in Code flags first."
		_clear()
		return
	history = history.filter(func(x): return nodes.has(x))  # a rescan can rename or remove functions
	back.disabled = history.is_empty()
	if nodes.has(focus_id):
		focus(focus_id, false)
	else:
		history.clear()
		var roots: Array = g.get("root_ids", [])
		focus(str(roots[0]) if not roots.is_empty() else str(nodes.keys()[0]), false)


## Puts a function (its id is "path/file.gd:name") in the middle.
func focus(fid: String, remember: bool = true) -> void:
	if not nodes.has(fid):
		return
	if remember and focus_id != "" and focus_id != fid:
		history.append(focus_id)
	if fid != focus_id:
		all_left = false
		all_right = false
	focus_id = fid
	back.disabled = history.is_empty()
	_layout()
	_details()


func _back() -> void:
	if history.is_empty():
		return
	focus(str(history.pop_back()), false)


func _clear() -> void:
	for c in canvas.get_children():
		c.queue_free()
	canvas.curves.clear()
	canvas.queue_redraw()


func _layout() -> void:
	_clear()
	var left := _sorted(callers.get(focus_id, {}).keys())
	var right := _sorted(edges.get(focus_id, {}).keys())
	var n: Dictionary = nodes[focus_id]
	where.text = "%s  (%s:%d)  called from %d place%s, calls %d function%s, runs %s" % [
		n.n, n.f, int(n.l), left.size(), "" if left.size() == 1 else "s", right.size(), "" if right.size() == 1 else "s", HEAT[int(n.h)]]
	var shown_left := left if all_left or left.size() <= MAX_ROWS else left.slice(0, MAX_ROWS - 1)
	var shown_right := right if all_right or right.size() <= MAX_ROWS else right.slice(0, MAX_ROWS - 1)
	var rows := maxi(maxi(shown_left.size() + (1 if shown_left.size() < left.size() else 0),
		shown_right.size() + (1 if shown_right.size() < right.size() else 0)), 1)
	var width := maxf(scroll.size.x - 12, 3 * 180 + 2 * LANE + 32)
	box = Vector2(minf((width - 32 - 2 * LANE) / 3.0, 340), BOX_H)
	col_x = [16.0, 16.0 + box.x + LANE, 16.0 + 2 * (box.x + LANE)]
	var height := maxf(rows * (box.y + GAP) + 24, scroll.size.y - 12)
	canvas.custom_minimum_size = Vector2(col_x[2] + box.x + 16, height)
	var mid := Vector2(col_x[1], 12)
	_box(focus_id, mid, "", true)
	var y0 := 12.0
	for i in shown_left.size():
		var fid: String = shown_left[i]
		var p := Vector2(col_x[0], y0 + i * (box.y + GAP))
		_box(fid, p, "calls %s at %s:%d" % [n.n, nodes[fid].f, int(callers[focus_id][fid])])
		canvas.curves.append([p + Vector2(box.x, box.y / 2), mid + Vector2(0, box.y / 2), _edge_color(fid, focus_id)])
	if shown_left.size() < left.size():
		_more(Vector2(col_x[0], y0 + shown_left.size() * (box.y + GAP)), left.size() - shown_left.size(), true)
	for i in shown_right.size():
		var fid: String = shown_right[i]
		var p := Vector2(col_x[2], y0 + i * (box.y + GAP))
		_box(fid, p, "called by %s at %s:%d" % [n.n, n.f, int(edges[focus_id][fid])])
		canvas.curves.append([mid + Vector2(box.x, box.y / 2), p + Vector2(0, box.y / 2), _edge_color(focus_id, fid)])
	if shown_right.size() < right.size():
		_more(Vector2(col_x[2], y0 + shown_right.size() * (box.y + GAP)), right.size() - shown_right.size(), false)
	canvas.queue_redraw()
	scroll.scroll_vertical = 0


# Hottest first, then the most flagged, then by name.
func _sorted(ids: Array) -> Array:
	var out := ids.filter(func(x): return nodes.has(x))
	out.sort_custom(func(a, b):
		var ha := int(nodes[a].h)
		var hb := int(nodes[b].h)
		if ha != hb:
			return ha > hb
		var fa: int = flags_by.get(a, []).size()
		var fb: int = flags_by.get(b, []).size()
		if fa != fb:
			return fa > fb
		return str(nodes[a].n) < str(nodes[b].n))
	return out


func _edge_color(a: String, b: String) -> Color:
	if int(nodes[a].h) == 3 and int(nodes[b].h) == 3:
		return Color(0.95, 0.45, 0.4, 0.8)
	return Color(0.7, 0.72, 0.78, 0.55)


func _box(fid: String, pos: Vector2, note: String, center: bool = false) -> void:
	var n: Dictionary = nodes[fid]
	var fl: Array = flags_by.get(fid, [])
	var b := Button.new()
	b.position = pos
	b.size = box
	b.custom_minimum_size = box
	b.clip_text = true
	b.alignment = HORIZONTAL_ALIGNMENT_LEFT
	var file_note := "   " + str(n.f).get_file() if not center and str(n.f) != str(nodes[focus_id].f) else ""
	b.text = "%s%s%s" % ["(%d) " % fl.size() if not fl.is_empty() else "", n.n, file_note]
	var tip := "%s\n%s:%d-%d, runs %s, complexity %d" % [n.n, n.f, int(n.l), int(n.e), HEAT[int(n.h)], int(n.cc)]
	if note != "":
		tip += "\n" + note
	for f in fl.slice(0, 5):
		tip += "\n- %s: %s" % [f.title, f.detail]
	if fl.size() > 5:
		tip += "\n- and %d more" % (fl.size() - 5)
	b.tooltip_text = tip
	var worst := 0
	for f in fl:
		worst = maxi(worst, int(f.severity))
	var base := StyleBoxFlat.new()
	base.bg_color = FILL[int(n.h)]
	base.set_corner_radius_all(4)
	base.content_margin_left = 8
	base.content_margin_right = 8
	if center:
		base.set_border_width_all(3)
		base.border_color = Color(1, 1, 1)
	elif worst > 0:
		base.set_border_width_all(2)
		base.border_color = Color(1, 0.45, 0.4) if worst == 3 else Color(1, 0.8, 0.4) if worst == 2 else Color(0.8, 0.8, 0.8)
	var hover: StyleBoxFlat = base.duplicate()
	hover.bg_color = base.bg_color.lightened(0.15)
	b.add_theme_stylebox_override("normal", base)
	b.add_theme_stylebox_override("hover", hover)
	b.add_theme_stylebox_override("pressed", hover)
	b.add_theme_stylebox_override("focus", StyleBoxEmpty.new())
	if center:
		b.pressed.connect(_details)
	else:
		b.pressed.connect(focus.bind(fid))
	canvas.add_child(b)


func _more(pos: Vector2, count: int, left: bool) -> void:
	var b := Button.new()
	b.position = pos
	b.size = box
	b.text = "+ %d more" % count
	b.pressed.connect(func():
		if left:
			all_left = true
		else:
			all_right = true
		_layout())
	canvas.add_child(b)


func _search(text: String) -> void:
	hits.clear()
	hit_ids.clear()
	var q := text.strip_edges().to_lower()
	if q.length() < 2:
		hits.hide()
		return
	var exact: Array = []
	var part: Array = []
	for fid in nodes:
		var nm := str(nodes[fid].n).to_lower()
		if nm == q:
			exact.append(fid)
		elif q in nm:
			part.append(fid)
	var found := exact + _sorted(part)
	for fid in found.slice(0, 30):
		hits.add_item("%s   %s" % [nodes[fid].n, nodes[fid].f], hit_ids.size())
		hit_ids.append(fid)
	if hit_ids.is_empty():
		hits.hide()
		return
	var at := find.get_screen_position() + Vector2(0, find.size.y)
	hits.popup(Rect2i(Vector2i(at), Vector2i(int(find.size.x) + 200, 0)))
	find.grab_focus.call_deferred()


func _pick_hit(i: int) -> void:
	if i < hit_ids.size():
		focus(str(hit_ids[i]))
	hits.hide()


## The shortest chain of calls from the sim's step (or a per-frame function) down to fid, as names.
func path_to(fid: String) -> Array:
	var g: Dictionary = report.get("graph", {})
	for starts in [g.get("root_ids", []), g.get("frame_ids", [])]:
		var prev := {}
		var queue: Array = []
		for s in starts:
			prev[s] = ""
			queue.append(s)
		var at := 0
		while at < queue.size():
			var cur: String = queue[at]
			at += 1
			if cur == fid:
				var chain: Array = []
				while cur != "":
					chain.push_front(cur)
					cur = prev[cur]
				return chain
			for nxt in edges.get(cur, {}):
				if not prev.has(nxt):
					prev[nxt] = cur
					queue.append(nxt)
	return []


func _details() -> void:
	if not show_text.is_valid() or not nodes.has(focus_id):
		return
	var n: Dictionary = nodes[focus_id]
	var t := "%s\n%s:%d-%d, runs %s, complexity %d\n" % [str(n.n).to_upper(), n.f, int(n.l), int(n.e), HEAT[int(n.h)], int(n.cc)]
	var chain := path_to(focus_id)
	if chain.size() > 1:
		t += "Reached by: %s\n" % " > ".join(chain.map(func(x): return str(nodes[x].n)))
	elif chain.size() == 1:
		t += "This is where the %s starts.\n" % ("sim's tick" if int(n.h) == 3 else "frame")
	elif chain.is_empty():
		t += "Not reached from the sim's step or a per-frame function (may run from a menu, a signal or a call by name).\n"
	var fl: Array = flags_by.get(focus_id, [])
	if not fl.is_empty():
		t += "\nFlags:\n"
		for f in fl:
			t += "  %d. %s: %s (line %d)\n" % [int(f.rank), f.title, f.detail, int(f.line)]
	var src := str(report.get("project", "")).path_join(str(n.f))
	if FileAccess.file_exists(src):
		var lines := FileAccess.get_file_as_string(src).split("\n")
		var a := int(n.l) - 1
		var b := mini(int(n.e), a + 40)
		t += "\n"
		for i in range(a, mini(b, lines.size())):
			t += "%5d  %s\n" % [i + 1, lines[i].replace("\t", "    ")]
		if int(n.e) > b:
			t += "  ... %d more lines\n" % (int(n.e) - b)
	show_text.call(t)
