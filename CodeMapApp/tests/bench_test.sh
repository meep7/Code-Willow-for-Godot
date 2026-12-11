#!/bin/sh
# Checks the bench against the toy game in tests/bench_fixture, which has planted faults (see toy_sim.gd).
# Run from CodeMapApp:  GODOT=/path/to/godot sh tests/bench_test.sh
# Ends with PASS or FAIL (exit code 1 on a failure).
G="${GODOT:-godot}"
HERE="$(cd "$(dirname "$0")" && pwd)"
GAME="$HERE/bench_fixture"
BENCH="$HERE/../cli/willow_bench.gd"
OUT="$(mktemp -d)"
FAILED=0
run() { "$G" --headless --path "$GAME" --script "$BENCH" -- "$@" --adapter res://toy_adapter.gd --dir "$OUT/w" 2>&1; }
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; FAILED=$((FAILED + 1)); fi; }

run record --ticks 200 --seed 1 --name plain > "$OUT/a.txt"
check "records to the given folder" "[ -f '$OUT/w/recordings/plain.json' ]"
check "a recording says which hash it uses" "grep -q '\"hash\":\"game\"' '$OUT/w/recordings/plain.json'"

run record --ticks 200 --seed 1 --driver cpu --name driven > "$OUT/b.txt"
check "notices when the CPU driver changes the sim" "grep -q 'the CPU driver changed the sim' '$OUT/b.txt'"
check "a driven recording verifies without the driver" "run verify driven | grep -q 'driven: unchanged'"

run check plain > "$OUT/c.txt"
check "the game's checksum misses the leak" "grep -q 'plain: deterministic' '$OUT/c.txt'"
run check plain --hash full > "$OUT/d.txt"
check "--hash full finds it and names the key" "grep -q 'NOT deterministic' '$OUT/d.txt' && grep -q 'hidden' '$OUT/d.txt'"
check "--hash full says the game's checksum missed it" "grep -q \"doesn't cover these keys\" '$OUT/d.txt'"

run suite --hash full --json "$OUT/s.json" > /dev/null
check "--json writes the results" "grep -q '\"recording\": \"plain\"' '$OUT/s.json' && grep -q '\"checksum_missed\": true' '$OUT/s.json'"

# 6000 ticks that each raise a script error: more than the log keeps
printf '{"willow_recording":1,"game":"Toy","name":"noisy","setup":{"p1":"a","p2":"b","stage":"s","stocks":1},"players":2,"ticks":6000,"runs":[[6000,9,0]],"hashes":[],"note":"test","hash":"game"}' > "$OUT/w/recordings/noisy.json"
run verify noisy > "$OUT/e.txt"
check "says how many script errors it dropped" "grep -q '1000 more script errors were raised but not kept' '$OUT/e.txt'"

run data > "$OUT/f.txt"
check "data: finds a hitbox without a key" "grep 'A hitbox without h' '$OUT/f.txt' | grep -q 'moves.jab.hitboxes.0.'"
check "data: finds a combo_next that names no move" "grep 'combo_next names a moves entry' '$OUT/f.txt' | grep -q 'moves.jab.combo_next = jab2'"
check "data: a form's combo_next can name the character's move" "! grep -q 'slam' '$OUT/f.txt'"
check "data: finds a number the loader would cut" "grep -q 'speed = 1.5' '$OUT/f.txt'"

run hunt --p2 b,zed --seeds 1-2 > "$OUT/h.txt"
check "a hunt with a misspelt name stops before playing" "grep -q \"No character called 'zed'\" '$OUT/h.txt' && ! grep -q 'Hunted' '$OUT/h.txt'"

mkdir -p "$OUT/g" && cp "$GAME"/*.gd "$GAME/project.godot" "$OUT/g/"
"$G" --headless --path "$OUT/g" --script "$BENCH" -- record --ticks 50 --adapter res://toy_adapter.gd > /dev/null 2>&1
check "records into the game's tests/willow by default, hidden from the editor" "[ -f '$OUT/g/tests/willow/recordings/a_vs_b_s_s1.json' ] && [ -f '$OUT/g/tests/willow/.gdignore' ]"
printf '[bench]\ndir="res://elsewhere"\n' > "$OUT/g/willow.cfg"
"$G" --headless --path "$OUT/g" --script "$BENCH" -- record --ticks 50 --adapter res://toy_adapter.gd > /dev/null 2>&1
check "willow.cfg can move the folder" "[ -f '$OUT/g/elsewhere/recordings/a_vs_b_s_s1.json' ]"

rm -rf "$OUT"
if [ $FAILED -eq 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL ($FAILED)"; exit 1; fi
