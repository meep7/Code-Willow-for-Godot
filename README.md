# Code Willow for Godot

Tools for keeping a rollback fighting game (built for Purgatory) fast and deterministic.
Needs Godot 4.5 or newer (tested on 4.7.2). Script-error capture uses Godot's `Logger`, which arrived in 4.5.

## The three parts

| Part | What it does | Where |
|---|---|---|
| App | Live map of the game's screens, buttons and frame times; X-ray; Before/after; **Code flags** panel; **Call graph**; recorder cost; script errors | `CodeMapApp/` (open and run in Godot) |
| Scan | Reads every `.gd` file and ranks rollback risks and code worth cleaning up | `CodeMapApp/cli/willow_scan.gd` |
| Bench | Records matches and replays them to prove a change didn't alter behaviour, break determinism or rollback, or slow the sim; hunts for crashes | `CodeMapApp/cli/willow_bench.gd` |
| Report viewer | A web page that shows the scan's and the bench's JSON: suite results, hunt crashes, flags, a function's callers and callees, and move coverage | `viewer/index.html` (open in a browser) |

## Recorder (goes in the game)

Copy `recorder/codemap.gd` and `recorder/codemap_errors.gd` into the game (same folder) and add `codemap.gd` as an Autoload named `CodeMap`.
It is the game's existing recorder plus two things: it measures its own cost (shown in the app's top bar, red above 0.5 ms a frame) and sends the game's script errors with the screen and the action before each (shown under **Route and freezes**). It does nothing in release exports.

## Scan

```
godot --headless --path CodeMapApp --script res://cli/willow_scan.gd -- --project /path/to/game --out scan.md --json scan.json
```

Next time, add `--compare scan.json` to mark each flag new, worse or better and list the fixed ones; `--fail-on-new` exits with code 2 when a rollback risk is new or worse. A flag keeps its identity when it grows (one more float in the same function, complexity 60 to 61), so it shows as worse rather than as one new flag and one fixed.

It follows calls made through `class_name` names, autoloads (read from `project.godot`), `preload` constants, typed variables and parameters (`var ai: BaseAI`, `x := Foo.new()`, `var live: FrameData.Live`), functions inherited through `extends`, `super()`, and inner classes (an inner class's function is named `Live.observe`). Calls chosen at run time (`call("name")`, Callables, a variable of unknown type) can be named in a hint on a line inside the calling function or the line above it:

```
call(handler)  #@calls Sim.step, res://scripts/ui/hud.gd:refresh, menu.open
```

A target is `Class.func`, `Autoload.func`, `alias.func`, `path.gd:func`, or `file.func` where `file` is a script's name without `.gd`.

A game can keep its scan settings in a `willow.cfg` file next to its `project.godot`, so the scan works the same from the app and the command line:

```
[scan]
roots=["Sim.step"]
sim_dirs=["scripts/sim/"]
data_params=["c", "stage"]   # parameter names that hold character or stage data (the "writes to character data" check)
```

What it flags, most important first (severity x how often it runs x how many callers):
- **Rollback risks** in sim code (everything reachable from `Sim.step`, plus `scripts/sim/`): floats, unseeded randomness, time/OS/delta, engine side effects, variables written outside the state, writes to character or stage data, copies that keep another cached variant, sim state written from outside the sim, iteration over `keys()`.
- **Structure**: state keys written by 4+ functions, complex functions (cyclomatic 21+), nesting 5+, duplicated blocks of 8+ lines, files that call each other.

Silence a flag you've checked with `#@ok KIND` (for example `#@ok constdata`) on the line or the `func` line.
Change the entry point with `--root Class.method` and the sim folder with `--sim-dir`.

The app's **Code flags** button runs the same scan on the folder the game reports (or one you choose) and keeps a baseline for comparing.

### Call graph

The app's **Call graph** button shows which functions call which, using the same scan. It opens on the sim's step function.

- The function you're looking at sits in the middle, with the functions that call it on the left and the functions it calls on the right.
- Click any box to move to that function. **Back** returns to the last one, **Sim step** goes home, and the search box finds a function by name.
- Box colours: red runs every sim tick, amber every frame, grey other. A coloured outline and a number in brackets mean the function has flags.
- Hover a box to see its file and line, how complex it is, the line where the call happens and its flags.
- The pane below shows how the sim reaches the function (for example `step > _step_fighter`), its flags and its code.
- Click a flag in **Code flags** while the graph is open and the graph moves to that flag's function.

The scan saves the graph in its report, so the command-line scan writes it too. Each sim function's entry also lists the state keys it writes (`w`), and every function's entry lists the sim state keys it reads (`r`), matched by the key's name. The report viewer uses them for "What breaks?".

## Bench

Run it inside the game's project, giving the tool's full path:

```
godot --headless --path /path/to/game --script /full/path/CodeMapApp/cli/willow_bench.gd -- COMMAND [options] [--dir DIR]
```

Recordings and timings go in the game's own `tests/willow/` folder, so you can commit them with the game and every machine checks the same set. A `.gdignore` file keeps the editor from importing them and exports from shipping them. To put them somewhere else, add `[bench] dir="res://..."` to `willow.cfg`, or pass `--dir`. `--scratch` uses `user://willow` for runs you don't want to keep. Recordings made by older versions are in `user://willow`: copy them into `tests/willow/recordings/`.

- `record --p1 alex --p2 shrike --stage flat --ticks 3600 --seed 1`: makes a recording from seeded inputs (inputs plus a state hash for every tick).
- `import --file user://replays/x.json`: turns one of the game's own replays into a recording.
- `suite`: verify + check + rollback on every recording, then the CPU regression seeds. The one command to run before a commit. Exit code 1 on any failure. `--no-seeds` skips the seeds; `--with-tests BASE` also runs the game's tests against a saved baseline.
  - `verify`: replays and compares every tick's hash. Reports "behaviour changed at tick N".
  - `check`: plays each recording twice (fresh data, then data the first run already used) and compares tick by tick, so leftovers between matches show up.
  - `rollback`: every 5 ticks goes back 8, re-simulates with wrong guesses then the real inputs, and compares.
  - seeds: see `seeds` below.
- `accept NAME [NAME...] --reason "new dash speed"`: when `verify` reports a change you meant to make, this keeps it. It replays the recording's own inputs twice, and only if both runs agree and raise no script errors does it write the new hashes into the same file, with a line in its `history` (the date, your reason and the first tick that changed). It never runs without names, and says "nothing to accept" when nothing changed.
- `seeds`: replays every CPU match listed in `hunts.cfg` (next to the recordings) and fails if one raises script errors again. A recording replays inputs and never runs the CPU, so it can't catch a crash in the CPU's own code; a seed plays the whole CPU match again. `hunt --driver cpu --keep` adds each crash it finds; each section holds the pairing, stage, seed, tick cap and why it's there.
- `tests --save main`, then after a change `tests --against main`: runs the game's own `res://tests/test_*.gd`, each in its own headless Godot, a few at a time (`--jobs 2`), with a time limit (`--limit 180` seconds). A test fails when it exits non-zero, prints a line starting `FAIL`, or raises a script error. Against a baseline it reports only what changed, and fails only on new failures, so tests that already failed don't hide new ones. `--match "test_cpu*"` runs some of them.
- `bench --save before`, then after a change `bench --against before`: median time per tick over 7 runs. It only says faster or slower when the difference is bigger than the run-to-run noise; otherwise "inconclusive".
- `hunt --p1 char2 --p2 alex,clark --stage flat,hall --seeds 1-50 --ticks 7200`: plays many matches and keeps the ones that raised script errors as recordings, with the tick, the line and the calls that led there. It ends with a table of the moves each character never used, so you can see what the matches didn't test. Each seed picks the next pairing of the `--p1` and `--p2` lists and the next stage, so `--seeds 0-143` with 12 characters on both sides plays every pairing once. Every name is checked first: a misspelt character or stage stops the hunt with the list of real ones.
  - `--driver cpu` has the game's own CPU play both sides (`--driver mixed`: CPU against random keys). CPU matches reach what random keys rarely do: kills, form changes and the CPU's own code. They play each match to its end, using the stage's stocks unless you give `--stocks`; `--ticks` is a cap (18000 for the CPU, 7200 for random keys), and the hunt reports its longest match and how many hit the cap.
- `record ... --driver cpu`: the same for a single recording.
  - A CPU-driven recording is replayed once without the CPU before it is saved, because replays never run the CPU. If the two differ, the bench says "the CPU driver changed the sim" (the CPU writes into data the sim reads, which is worth fixing) and keeps the replay's hashes, so `verify` doesn't report a change that isn't one.
  - When a hunt's errors come from the CPU's own code, a replay won't raise them; the hunt prints the exact command that plays that match again (also saved in the recording and in `--json`), and `--keep` adds it to `hunts.cfg`.
- `data`: checks the game's data files without playing. The adapter's `data_rules()` lists the files and what to check: keys the sim reads (every hitbox needs its shape and size), numbers with a decimal part that the loader would cut, and `combo_next` names that point at moves that don't exist.
- `at NAME --tick 2228`: replays a recording up to that tick and shows each player's action, move, form and position for the ticks before and after, plus any error raised in it. Add `--keys a,b,c` to pick the fields.
- `dump NAME --out FILE`: replays one recording and writes the game's canonical full state after every tick as JSON lines (one JSON object per line, keys sorted at every depth, through the adapter's `dump()`: Purgatory's is `Sim.dump`). Diff two dumps field by field to find the first differing field, not just the first differing checksum.

Options for every command:
- `--hash full` compares the whole state (every key, in a fixed order) instead of the game's own checksum. When `check` or `rollback` then finds a difference that the game's checksum doesn't, it says so: online play wouldn't notice that desync. Run `suite --hash full` now and then to confirm the checksum covers the state. A recording keeps the kind of hash it was made with, and `verify` always uses that.
- `--json FILE` writes the results as JSON as well (each recording's verify, check, rollback and errors; hunt crashes with the `at` command and the hunt command to replay them; seeds; game tests; move coverage; data problems).
- `--out FILE` writes the report as Markdown (for `dump`, `--out` is the JSON lines file instead).

Any script error raised during a bench run counts as a failure and is listed with its tick and line. The error log keeps the first 5,000; past that, the report says how many more there were.
Recordings are never overwritten. Keep a small library covering every character and stage: one recording only proves the moves it happens to use.

`bench/purgatory_adapter.gd` is the only Purgatory-specific file. Another game needs its own adapter with the same functions (`dump(ctx)` returns the canonical full state used by `dump`, such as Purgatory's `Sim.dump`).

## Why (the cause of each change)

`cli/willow_why.py` (Python 3, standard library only; in Purgatory: `willow why [--base REF]`) explains what a branch changed in the recordings, with proof:

1. **Impact:** from the branch's diff against its merge base (uncommitted changes included), which recordings each changed file can change: a character's data only reaches recordings with that character, a stage's only those on it, code the scan finds reachable from the sim's per-tick root reaches all, and drawing, CPU, menu and test files reach none. Only those recordings are replayed.
2. **Proof by undoing:** in a scratch copy of the branch (a git worktree, removed afterwards), it puts back the base version of one changed file at a time, then of one hunk at a time in the file that mattered (halving when there are many), and replays the recording. The hunk whose undoing makes the recording match is the cause. The other changed recordings are replayed once with that hunk undone, so each cause is found once. If the impact map was wrong, it widens to every changed file before giving up.
3. **For each cause:** file and line, the function it's in (or the functions that use a changed constant), the data keys and values it changes, the commit it came from, the recordings it explains and their ticks, the first values that differ (from a `dump --from --to` window), the sim functions that write them (from the scan), whether a stock was lost differently within 10 s, and a line to paste into the pull request.
4. **No effect:** data changes that none of the recordings they can reach responded to, once the proven causes are undone: a move no recording uses, or dead data.
5. **Unexplained** (exit code 1): a change no single file or hunk on the branch explains, or one that undoing every change doesn't fix.

Output: `why.md` and `why.json` in `--out`. A run on Purgatory with two causes in 17 recordings takes about a minute (14 bench runs), most of it the first replay of the 17. `tests/why_test.sh` checks it on the toy game.

## Look (pictures of recordings)

`cli/willow_look.gd` draws checkpoint frames of the bench's recordings through the game's own replay viewer, compares them with approved pictures, and writes a report page. In Purgatory: `willow look` (the wrapper starts it under a virtual screen with software OpenGL when there is no screen, one Godot process per recording, several at a time).

- **Checkpoints:** the start, every few seconds, a few ticks after game events (hit, KO, form change), and named ticks; capped per recording. Set in the game's `tests/willow/look.json`, per set of recordings and per recording (`overrides`, matched by name).
- **Fast:** the sim runs alone to `warmup_ticks` before each checkpoint and its state is put straight into a fresh scene, which then plays the last stretch without drawing (`RenderingServer.render_loop_enabled = false`) so the camera and animations settle. Only the checkpoint's frames are drawn. A checkpoint whose game state and drawing files (the adapter's `look_inputs()`) are unchanged since its picture was approved is not drawn at all.
- **Compare:** a picture has changed when `min_pixels` or more pixels differ by more than `pixel_step`, or more than `changed_share` of them; `mask` rectangles are ignored. A picture that looks changed is drawn again (`confirm` times); if a redraw matches, the view is reported as unsteady instead.
- **Approve:** `willow look --accept NAME|all --reason TEXT` copies the last run's pictures to `tests/willow/look/<recording>/<tick>.png` and records their fingerprints in `index.json`.
- **Profiles:** `quick` (640×360, no anti-aliasing) for every pull request, `review` (1280×720, anti-aliasing) for a full look; add your own. `--profile`, `--only GLOB`, `--every-s`, `--on`, `--at`, `--max`, `--all` (draw even unchanged ones), `--plan` (list checkpoints without drawing) change one run.
- **Adapter hooks:** `look_inputs()`, `look_events(ctx, memo)`, `look_open(tree, rec)`, `look_jump(scene, snap, tick)` (or `look_seek`), `look_tick`, `look_play`, `look_close`, and `LOOK_TICK_RATE`. A game without them can't be drawn yet.
- **Make views repeatable:** anything drawn from the wall clock (`Time.get_ticks_msec()`), the engine's shader `TIME` or a global frame counter looks different every run. Drive it from the view's own clock instead (seconds since the view was made), as Purgatory's stage and flames do.

## Report viewer

`viewer/index.html` is one self-contained page. Open it in a browser and pick or drop the files: `scan.json` from `willow_scan.gd --json`, and any bench file from `--json` (a suite, a hunt, `data`). It reads them in the browser and uploads nothing, and it never reads the game's code, only what the files hold.

- **Today:** each recording's behaviour, determinism, rollback and script errors; hunt crashes with the `at` command to copy; flags that are new, worse or fixed since the `--compare` baseline; data problems.
- **Flags:** the ranked list with a filter by kind and words, each with why, risk and fix.
- **Function:** callers and calls, "What happens next" (everything it calls, step by step) and "What breaks?" (everything that calls it, and every function that reads a state key it writes).
- **Coverage:** the moves a hunt never used, per character.
- **Search:** functions, state keys (with their writers and readers) and flags.

If the page is published with a `sample/` folder beside it (`scan.json`, `suite.json`, `hunt.json`, `data.json`), it opens on those.

## Tests

- `godot --headless --path CodeMapApp --script res://tests/scan_test.gd` scans `tests/fixture`, a tiny game with one example of everything the scanner should and should not flag, and prints PASS or FAIL. Run it after changing `scan.gd`.
- `GODOT=/path/to/godot sh CodeMapApp/tests/bench_test.sh` runs the bench on `tests/bench_fixture`, a toy game with planted faults (a key its checksum skips, a CPU that writes into the data, a data file with mistakes), and prints PASS or FAIL. Run it after changing `willow_bench.gd`.

## Not built yet

From the design notes: the snapshot progress view, the reference-recordings library manager in the app, and running the bench from the app (it is command-line only for now). The scan reads the code as text rather than through Godot's parser, so unusual formatting can hide a write; the bench is the safety net for that.
