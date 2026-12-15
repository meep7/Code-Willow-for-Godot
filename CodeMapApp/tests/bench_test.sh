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

run dump plain --out "$OUT/plain.jsonl" > "$OUT/dump.txt"
DUMP_LINES=$(wc -l < "$OUT/plain.jsonl" | tr -d ' ')
DUMP_GOOD=$(grep -cE '^\{"frame":[0-9]+,"hidden":[0-9]+,"x":\[-?[0-9]+,-?[0-9]+\]\}$' "$OUT/plain.jsonl")
DUMP_FIRST=$(head -n 1 "$OUT/plain.jsonl" | grep -c '^{"frame":1,"hidden":1,')
DUMP_LAST=$(tail -n 1 "$OUT/plain.jsonl" | grep -c '^{"frame":200,"hidden":200,')
check "dump writes one canonical state per tick as JSON lines" "[ $DUMP_LINES = 200 ] && [ $DUMP_GOOD = 200 ] && [ $DUMP_FIRST = 1 ] && [ $DUMP_LAST = 1 ]"
check "dump says how many ticks it wrote" "grep -q 'plain: dumped 200 ticks to' '$OUT/dump.txt'"
run dump plain > "$OUT/dump_noout.txt"
check "dump asks for --out FILE" "grep -q -- '--out FILE' '$OUT/dump_noout.txt' && grep -q 'RESULT: FAIL' '$OUT/dump_noout.txt'"
run dump --out "$OUT/noname.jsonl" > "$OUT/dump_noname.txt"
check "dump asks for a recording name" "grep -q 'Give a recording name' '$OUT/dump_noname.txt' && grep -q 'RESULT: FAIL' '$OUT/dump_noname.txt'"
run dump nope --out "$OUT/nope.jsonl" > "$OUT/dump_missing.txt"
check "dump reports an unknown recording" "grep -q 'nope: not found or unreadable' '$OUT/dump_missing.txt' && grep -q 'RESULT: FAIL' '$OUT/dump_missing.txt'"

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

run hunt --driver cpu --seeds 1-3 --ticks 100 --keep > "$OUT/k.txt"
check "a CPU hunt finds the crash in the CPU's code" "grep -q 'toy cpu: seed 6' '$OUT/k.txt' && grep -q 'Hunted 3 matches' '$OUT/k.txt'"
check "a CPU crash comes with the exact command" "grep -q 'hunt --driver cpu --p1 a --p2 b --stage s --seeds 2-2 --ticks 100' '$OUT/k.txt'"
check "a hunt says how long the longest match was and that it hit the cap" "grep -q 'Longest match: 100 ticks' '$OUT/k.txt' && grep -q 'still going at the 100-tick cap' '$OUT/k.txt'"
check "--keep adds the crash to hunts.cfg" "grep -q '\\[s2_a_vs_b_s\\]' '$OUT/w/hunts.cfg' && grep -q 'Added 1 CPU crashes' '$OUT/k.txt'"
run hunt --driver cpu --seeds 2-2 --ticks 100 --keep > /dev/null
check "--keep doesn't add the same seed twice" "[ \"\$(grep -c '^\\[' '$OUT/w/hunts.cfg')\" = 1 ]"
run seeds > "$OUT/l.txt"
check "seeds replays the CPU match and raises the crash again" "grep -q 's2_a_vs_b_s: 1 script errors' '$OUT/l.txt' && grep -q 'RESULT: FAIL' '$OUT/l.txt'"
run seeds nope > "$OUT/l2.txt"
check "seeds names a seed that isn't there" "grep -q 'nope: no such seed' '$OUT/l2.txt'"
run suite plain > "$OUT/l3.txt"
check "suite runs the seeds too" "grep -q 'CPU regression seeds (1' '$OUT/l3.txt'"
run suite plain --no-seeds > "$OUT/l4.txt"
check "--no-seeds skips them" "! grep -q 'CPU regression seeds' '$OUT/l4.txt'"

run accept > "$OUT/m.txt"
check "accept refuses to run without names" "grep -q 'never accepts every recording' '$OUT/m.txt' && grep -q 'RESULT: FAIL' '$OUT/m.txt'"
run accept plain > "$OUT/m2.txt"
check "accept says when nothing changed" "grep -q 'plain: unchanged, nothing to accept' '$OUT/m2.txt'"
python3 -c "import json,sys; p=sys.argv[1]; d=json.load(open(p)); d['hashes'][150]=1; json.dump(d,open(p,'w'))" "$OUT/w/recordings/plain.json"
check "verify points at accept" "run verify plain | grep -q 'accept plain --reason'"
run accept plain --reason "toy change" > "$OUT/m3.txt"
check "accept keeps the new behaviour and names the first changed tick" "grep -q 'plain: accepted. Behaviour now differs from tick 150 of 200' '$OUT/m3.txt'"
check "accept notes the change in the file" "grep -q '\"reason\":\"toy change\"' '$OUT/w/recordings/plain.json' && grep -q '\"first_changed_tick\":150' '$OUT/w/recordings/plain.json'"
check "after accept, verify passes" "run verify plain | grep -q 'plain: unchanged'"
run accept noisy > "$OUT/m4.txt"
check "accept refuses a replay that raises script errors" "grep -q 'noisy: not accepted' '$OUT/m4.txt'"

mkdir -p "$OUT/g" && cp "$GAME"/*.gd "$GAME/project.godot" "$OUT/g/"
"$G" --headless --path "$OUT/g" --script "$BENCH" -- record --ticks 50 --adapter res://toy_adapter.gd > /dev/null 2>&1
check "records into the game's tests/willow by default, hidden from the editor" "[ -f '$OUT/g/tests/willow/recordings/a_vs_b_s_s1.json' ] && [ -f '$OUT/g/tests/willow/.gdignore' ]"
printf '[bench]\ndir="res://elsewhere"\n' > "$OUT/g/willow.cfg"
"$G" --headless --path "$OUT/g" --script "$BENCH" -- record --ticks 50 --adapter res://toy_adapter.gd > /dev/null 2>&1
check "willow.cfg can move the folder" "[ -f '$OUT/g/elsewhere/recordings/a_vs_b_s_s1.json' ]"

mkdir -p "$OUT/g/tests"
printf 'extends SceneTree\nfunc _init():\n\tprint("PASS one")\n\tprint("FAILS: 0")\n\tquit(0)\n' > "$OUT/g/tests/test_ok.gd"
printf 'extends SceneTree\nfunc _init():\n\tprint("PASS two")\n\tprint("FAILS: 2")\n\tquit()\n' > "$OUT/g/tests/test_bad.gd"
printf 'extends SceneTree\nfunc _init():\n\tOS.delay_msec(30000)\n\tquit(0)\n' > "$OUT/g/tests/test_slow.gd"
tests() { "$G" --headless --path "$OUT/g" --script "$BENCH" -- tests "$@" --adapter res://toy_adapter.gd --limit 4 2>&1; }
tests --save base > "$OUT/t.txt"
check "tests: a FAILS count above 0 fails a test that exits 0, and FAILS: 0 doesn't" "grep -q 'test_bad.gd: fail\\*\\*: FAILS: 2' '$OUT/t.txt' && ! grep -q 'test_ok.gd' '$OUT/t.txt'"
check "tests: a test past the limit times out" "grep -q 'test_slow.gd: timeout' '$OUT/t.txt' && grep -q '1 pass, 1 fail, 1 time out' '$OUT/t.txt'"
check "tests: --save keeps a baseline" "[ -f '$OUT/g/elsewhere/test_baselines/base.json' ]"
tests --against base > "$OUT/t2.txt"
check "tests: against an unchanged baseline, no changes and a pass" "grep -q 'no changes' '$OUT/t2.txt' && grep -q 'RESULT: PASS' '$OUT/t2.txt'"
printf 'extends SceneTree\nfunc _init():\n\tquit(3)\n' > "$OUT/g/tests/test_ok.gd"
tests --against base > "$OUT/t3.txt"
check "tests: a test that stops passing is reported and fails the run" "grep -q 'test_ok.gd: now fails' '$OUT/t3.txt' && grep -q 'exit code 3' '$OUT/t3.txt' && grep -q 'RESULT: FAIL' '$OUT/t3.txt'"

rm -rf "$OUT"
if [ $FAILED -eq 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL ($FAILED)"; exit 1; fi
