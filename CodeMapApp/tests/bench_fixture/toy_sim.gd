extends RefCounted
## A tiny deterministic "game" for tests/bench_test.sh, with three planted faults here and one in the adapter's CPU:
##  - `hidden` is left out of the checksum, and it counts uses of the character data, so a second match on the same
##    data differs only there (the game's checksum misses it; --hash full catches it).
##  - a CPU writes `boost` into the character data, which the sim reads (the driver changes the sim).
##  - input 9 raises a script error.

static func checksum(s: Dictionary) -> int:
	return (s.frame * 31 + s.x[0] * 7 + s.x[1]) & 0x7fffffff

## Canonical deep copy: every Dictionary's keys sorted, arrays in order (like Purgatory's Sim.dump).
static func dump(s: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	var keys: Array = s.keys()
	keys.sort_custom(func(a, b): return str(a) < str(b))
	for k in keys:
		out[k] = _dump_value(s[k])
	return out

static func _dump_value(v: Variant) -> Variant:
	if v is Dictionary:
		return dump(v)
	if v is Array:
		return v.map(_dump_value)
	return v

static func step(s: Dictionary, data: Dictionary, inputs: Array) -> void:
	s.frame += 1
	for i in 2:
		s.x[i] += int(inputs[i]) + int(data.get("boost", 0))
		if int(inputs[i]) == 9:
			push_error("toy sim: input 9")
	data.uses = int(data.get("uses", 0)) + 1
	s.hidden = data.uses
