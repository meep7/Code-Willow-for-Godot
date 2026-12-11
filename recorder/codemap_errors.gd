extends Logger
## Passes script errors to the CodeMap recorder. Loaded only on Godot 4.5+, where Logger exists.
## Godot may call this from any thread, so it only hands the error over; the recorder stores it on the main thread.

var _recorder: Object


func _init(recorder: Object) -> void:
	_recorder = recorder


func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, script_backtrace: Array[ScriptBacktrace]) -> void:
	if error_type == ERROR_TYPE_WARNING or not is_instance_valid(_recorder):
		return
	var at := "%s:%d" % [file, line]
	# Prefer the script line the error came from over the engine's C++ location.
	for bt in script_backtrace:
		if bt.get_frame_count() > 0:
			at = "%s:%d in %s" % [bt.get_frame_file(0), bt.get_frame_line(0), bt.get_frame_function(0)]
			break
	_recorder._error_seen(rationale if rationale != "" else code, at)


func _log_message(_message: String, _error: bool) -> void:
	pass
