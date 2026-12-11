extends Node
## Code map recorder. Add as an Autoload named CodeMap. Does nothing in release exports.
## Willow version: also reports what the recorder itself costs (so its numbers can be trusted)
## and, on Godot 4.5 or newer, the script errors the game raised, with the screen and the action before each.
const PATH := "user://codemap_log.json"
const BUDGET_USEC := 16667
const PORT := 47800  # the Code Map app listens here, on this PC only

var detail := false  # app can ask for every caller to be recorded
var _peer: StreamPeerTCP
var _out := PackedByteArray()
var _in := ""
var _since_send := 0.0
var _since_try := 99.0
var hitches: Array = []   # frames over 100 ms, with what you did just before
var _buttons: Array = []
var _labels: Array = []
var _options: Array = []  # buttons visible right now
var _signature := ""
var home := ""   # first screen with buttons, normally the main menu
var _last_action := "startup"
var _since_scan := 0.0

var on := OS.is_debug_build()
var plane_name := "start"
var arrows := {}
var planes := {}
var route: Array = []
var _last_frame := 0
var _since_save := 0.0
var errors: Array = []    # script errors, newest last (Godot 4.5+ only)
var _err_log: Object      # codemap_errors.gd, kept so it can be removed on exit
var _own_usec := 0        # time spent inside this recorder in the current second
var _own_max := 0         # worst single frame of recorder time in the current second
var _own_frame := 0
var _sent_bytes := 0
var _window := 0.0
var _frames_in_window := 0
var overhead := {}        # avg_ms, max_ms, kb_per_s over the last second

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS  # keep recording while paused
	set_process(on)
	set_process_input(on)
	if on:
		get_tree().node_added.connect(_watch)
		# Logger arrived in Godot 4.5; loading the helper only then keeps older engines working.
		if ClassDB.class_exists("Logger"):
			var helper = load(get_script().resource_path.get_base_dir().path_join("codemap_errors.gd"))
			if helper:
				_err_log = helper.new(self)
				OS.call("add_logger", _err_log)

## Called by codemap_errors.gd from whatever thread raised the error.
func _error_seen(msg: String, at: String) -> void:
	_add_error.call_deferred(msg, at)

func _add_error(msg: String, at: String) -> void:
	for e in errors:
		if e.msg == msg and e.at == at:
			e.count += 1
			e.plane = plane_name
			e.after = _last_action
			return
	errors.append({"msg": msg, "at": at, "plane": plane_name, "after": _last_action, "count": 1})
	if errors.size() > 30:
		errors.pop_front()

# Autoloads start first, so this hooks each button before the game connects to it.
func _watch(n: Node) -> void:
	if n is BaseButton:
		_buttons.append(n)
		n.pressed.connect(_pressed.bind(n))
	elif n is Label:
		_labels.append(n)

func _text(b: Node) -> String:
	var t: String = b.text if b is Button else ""
	return t if t != "" else str(b.name)

func _pressed(b: BaseButton) -> void:
	var calls := []
	for c in b.pressed.get_connections():
		var f: Callable = c.callable
		var obj := f.get_object()
		if obj and obj != self and obj.get_script():
			calls.append("%s:0:%s|%s" % [obj.get_script().resource_path, f.get_method(), _text(b)])
	# deferred runs after the game's own handlers, so the gap is what the click cost
	_finish.call_deferred(plane_name, _text(b), Time.get_ticks_usec(), calls)

func _input(e: InputEvent) -> void:
	if e is InputEventKey and e.pressed and not e.echo:
		_finish.call_deferred(plane_name, "key " + OS.get_keycode_string(e.keycode), -1, [])

func _finish(from: String, label: String, t: int, calls: Array) -> void:
	var cost := Time.get_ticks_usec() - t if t >= 0 else -1
	var own := Time.get_ticks_usec()
	var id := from + ": " + label
	var before := _last_action
	_last_action = id
	_scan()
	if plane_name == from and t < 0:
		_last_action = before  # a key that changed nothing yet
	var a: Dictionary = arrows.get_or_add(id, {"label": label, "from": from, "to": "", "count": 0, "timed": 0, "total_usec": 0, "max_usec": 0, "callers": {}})
	a.count += 1
	if cost >= 0:
		a.timed += 1
		a.total_usec += cost
		a.max_usec = maxi(a.max_usec, cost)
	for c in calls:
		a.callers[c] = a.callers.get(c, 0) + 1
	if plane_name != from:
		a.to = plane_name
		_last_action = id
	route.append({"id": id, "usec": cost, "frame": Engine.get_process_frames()})
	if route.size() > 500:
		route.pop_front()
	_own_frame += Time.get_ticks_usec() - own

# If the screen changed after the action was logged, point that arrow at the new screen.
func _link_last(old: String) -> void:
	var a: Dictionary = arrows.get(_last_action, {})
	if not a.is_empty() and a.from == old and a.to == "" and plane_name != old:
		a.to = plane_name

# True if the node or anything above it is about to be deleted.
func _gone(n: Node) -> bool:
	while n:
		if n.is_queued_for_deletion():
			return true
		n = n.get_parent()
	return false

# Names the screen from its biggest visible title. Only changes when the buttons change.
func _scan() -> void:
	_buttons = _buttons.filter(func(n): return is_instance_valid(n) and n.is_inside_tree())
	_labels = _labels.filter(func(n): return is_instance_valid(n) and n.is_inside_tree())
	_options = []
	for b in _buttons:
		if b.is_visible_in_tree() and not _gone(b):
			_options.append(_text(b))
	var sig := "|".join(_options)
	if sig == _signature:
		return
	_signature = sig
	var old := plane_name
	_link_last.call_deferred(old)
	if _options.is_empty():
		plane_name = "after " + _last_action.get_slice(": ", _last_action.get_slice_count(": ") - 1)
		return
	var title := ""
	var size := 0
	for l in _labels:
		if l.is_visible_in_tree() and not _gone(l) and l.text.strip_edges() != "" and l.get_theme_font_size("font_size") > size:
			size = l.get_theme_font_size("font_size")
			title = l.text.strip_edges().get_slice("\n", 0).left(40)
	plane_name = title if title != "" else " / ".join(_options.slice(0, 2))
	if home == "":
		home = plane_name
	var p: Dictionary = planes.get_or_add(plane_name, {"frames": 0, "total_usec": 0, "max_usec": 0, "over_budget": 0})
	p.options = _options.duplicate()

## Call when the screen changes.
func plane(p: String) -> void:
	plane_name = p

## Call before the work. Pass the result to done().
func start() -> int:
	return Time.get_ticks_usec()

## Call after the work. id is the arrow, e.g. "match.pause". Leave t as -1 to count without timing.
func done(id: String, t: int = -1, to_plane: String = "") -> void:
	if not on:
		return
	var own := Time.get_ticks_usec()
	var cost := own - t if t >= 0 else -1
	var a: Dictionary = arrows.get_or_add(id, {"from": plane_name, "to": to_plane, "count": 0, "timed": 0, "total_usec": 0, "max_usec": 0, "callers": {}})
	a.count += 1
	if cost >= 0:
		a.timed += 1
		a.total_usec += cost
		a.max_usec = maxi(a.max_usec, cost)
	# get_stack() is the pricey part: first 20 times, then 1 in 100. Debugger runs only.
	if detail or a.count <= 20 or a.count % 100 == 0:
		var s := get_stack()
		if s.size() > 1:
			var key := "%s:%d:%s" % [s[1].source, s[1].line, s[1].function]
			a.callers[key] = a.callers.get(key, 0) + 1
		route.append({"id": id, "usec": cost, "frame": Engine.get_process_frames()})
		if route.size() > 500:
			route.pop_front()
	if to_plane != "":
		a.to = to_plane
		plane_name = to_plane
	_own_frame += Time.get_ticks_usec() - own

func _process(delta: float) -> void:
	var now := Time.get_ticks_usec()
	if _last_frame > 0:
		var f := now - _last_frame
		var p: Dictionary = planes.get_or_add(plane_name, {"frames": 0, "total_usec": 0, "max_usec": 0, "over_budget": 0})
		if f > 100000:
			hitches.append({"ms": f / 1000.0, "plane": plane_name, "after": _last_action})
			if hitches.size() > 20:
				hitches.pop_front()
		p.frames += 1
		p.total_usec += f
		p.max_usec = maxi(p.max_usec, f)
		if f > BUDGET_USEC * 1.5:
			p.over_budget += 1
	_last_frame = now
	_since_scan += delta
	if _since_scan > 0.25:
		_since_scan = 0.0
		_scan()
	_since_save += delta
	if _since_save > 10.0:
		save()
	_link(delta)
	_own_frame += Time.get_ticks_usec() - now
	_own_usec += _own_frame
	_own_max = maxi(_own_max, _own_frame)
	_own_frame = 0
	_frames_in_window += 1
	_window += delta
	if _window >= 1.0:
		overhead = {"avg_ms": _own_usec / 1000.0 / _frames_in_window, "max_ms": _own_max / 1000.0, "kb_per_s": _sent_bytes / 1024.0 / _window}
		_own_usec = 0
		_own_max = 0
		_sent_bytes = 0
		_frames_in_window = 0
		_window = 0.0

# Never blocks the game: connects in the background and sends only what fits.
func _link(delta: float) -> void:
	if _peer == null:
		_since_try += delta
		if _since_try < 2.0:
			return
		_since_try = 0.0
		_peer = StreamPeerTCP.new()
		_peer.connect_to_host("127.0.0.1", PORT)
		_out.clear()
		return
	_peer.poll()
	var status := _peer.get_status()
	if status == StreamPeerTCP.STATUS_CONNECTING:
		return
	if status != StreamPeerTCP.STATUS_CONNECTED:
		_peer = null
		return
	var n := _peer.get_available_bytes()
	if n > 0:
		_in += _peer.get_utf8_string(n)
		while "\n" in _in:
			_command(_in.get_slice("\n", 0))
			_in = _in.substr(_in.find("\n") + 1)
	_since_send += delta
	if _since_send >= 0.5 and _out.is_empty():
		_since_send = 0.0
		_out = (JSON.stringify({"root": ProjectSettings.globalize_path("res://"), "home": home, "plane": plane_name, "planes": planes, "arrows": arrows, "route": route.slice(-30), "hitches": hitches, "errors": errors, "overhead": overhead}) + "\n").to_utf8_buffer()
	if not _out.is_empty():
		var sent: Array = _peer.put_partial_data(_out)
		if sent[0] == OK:
			_sent_bytes += sent[1]
			_out = _out.slice(sent[1])

func _command(c: String) -> void:
	match c:
		"detail": detail = true
		"normal": detail = false
		"reset":
			arrows.clear()
			planes.clear()
			route.clear()
			hitches.clear()
			errors.clear()
			_signature = "?"

func save() -> void:
	_since_save = 0.0
	var file := FileAccess.open(PATH, FileAccess.WRITE)
	if file:
		file.store_string(JSON.stringify({"planes": planes, "arrows": arrows, "route": route, "hitches": hitches, "errors": errors}))
	_last_frame = 0  # don't count the save as a slow frame

func _exit_tree() -> void:
	if on:
		save()
		if _err_log:
			OS.call("remove_logger", _err_log)
