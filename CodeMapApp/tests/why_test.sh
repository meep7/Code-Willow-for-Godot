#!/bin/sh
# Checks willow why on a copy of the toy game in tests/bench_fixture, put in its own git repo:
#   main: a recording; branch: a sim code change the recording responds to, and a data change nothing reads.
# Run from CodeMapApp:  GODOT=/path/to/godot sh tests/why_test.sh
# Ends with PASS or FAIL (exit code 1 on a failure).
G="${GODOT:-godot}"
HERE="$(cd "$(dirname "$0")" && pwd)"
WHY="$HERE/../cli/willow_why.py"
BENCH="$HERE/../cli/willow_bench.gd"
T="$(mktemp -d)"
FAILED=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; FAILED=$((FAILED + 1)); fi; }

cp -r "$HERE/bench_fixture" "$T/game"
cd "$T/game"
git init -q -b main . && git config user.email t@t && git config user.name t
"$G" --headless --path . --import > /dev/null 2>&1
"$G" --headless --path . --script "$BENCH" -- record --ticks 300 --seed 3 --name walk --adapter res://toy_adapter.gd > /dev/null 2>&1
printf '.godot/\n' > .gitignore
git add -A && git commit -qm "base"
git checkout -q -b change
sed -i 's/s.x\[i\] += int(inputs\[i\]) + int(data.get("boost", 0))/s.x[i] += int(inputs[i]) + int(data.get("boost", 0)) + 1/' toy_sim.gd
sed -i 's/"speed": 1.5/"speed": 2.5/' data/fighter.json
git commit -qam "Faster fighter"
python3 "$WHY" --game . --godot "$G" --base main --adapter res://toy_adapter.gd --out "$T/out" > "$T/why.txt" 2>&1
CODE=$?
check "finds the change and proves it, in its function" "grep -q 'Cause 1 (proven): .toy_sim.gd:30.\\*\\* in .step.' '$T/why.txt'"
check "shows the part of the line that changed" "grep -q '0)). → .*0)) + 1.' '$T/why.txt'"
check "names the commit" "grep -q 'Faster fighter' '$T/why.txt'"
check "says which recording it explains" "grep -q 'Explains 1 recording: walk (tick 0)' '$T/why.txt'"
check "finds the first differing value" "grep -q 'First difference in walk at tick 0: .x.0' '$T/why.txt'"
check "flags the change nothing responded to" "grep -q 'No effect:.*fighter.json.*speed. 1.5 → 2.5' '$T/why.txt'"
check "exit code 0 when every change is explained" "[ $CODE = 0 ]"
check "leaves no scratch copy behind" "[ \$(git worktree list | wc -l) = 1 ]"
check "writes why.md and why.json" "[ -f '$T/out/why.md' ] && [ -f '$T/out/why.json' ]"

git checkout -q main
python3 "$WHY" --game . --godot "$G" --base main --adapter res://toy_adapter.gd --out "$T/out2" > "$T/why2.txt" 2>&1
check "no changes: nothing to explain" "grep -q '0 changed files; 0 recordings can change' '$T/why2.txt'"

if [ "$FAILED" = 0 ]; then echo "PASS"; rm -rf "$T"; else echo "FAIL ($FAILED); output in $T"; cat "$T/why.txt"; exit 1; fi
