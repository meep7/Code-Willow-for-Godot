#!/usr/bin/env python3
"""willow why: what this branch changed in the game's behaviour, and the exact change that caused it.

Run from anywhere inside the game's git repo (the `willow why` wrapper does this):
    python3 willow_why.py --game PATH/TO/PROJECT --godot GODOT [--base origin/main] [--out DIR]

1. Impact: from the branch's diff (against the merge base, uncommitted changes included) work out which recordings
   each changed file CAN change: a character's data only reaches recordings with that character, a stage's only those
   on it, sim code reaches all of them, and drawing, CPU, menu and test code reaches none (a recording replays inputs).
2. Verify only those recordings (the bench's `verify`).
3. For each change, prove its cause by experiment, in a scratch copy of the branch: put back the base version of one
   changed file at a time, then of one hunk at a time within the file that mattered, and replay the recording. The
   hunk whose undoing makes the recording match again is the cause. Every other changed recording is then replayed
   with that hunk undone, in one run, so each cause is found once, not once per recording.
4. For each cause: the first tick and values that differ, the functions that write those values (from Willow's scan),
   the first stock lost differently, and the commit the hunk came from.
5. Also: changed data that no recording it could reach responded to (dead data, or a move no recording uses).

Output: a short report (stdout, OUT/why.md) and OUT/why.json. Exit code 1 when a change has no proven cause.
"""
import argparse
import difflib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH = os.path.join(HERE, "willow_bench.gd")
SCAN = os.path.join(HERE, "willow_scan.gd")
APP = os.path.dirname(HERE)  # CodeMapApp: the scan runs as its own project
LED_TO = 600                 # ticks after the first difference to look for a stock lost differently (10 s at 60/s)


def sh(cmd, cwd=None, check=True, input_text=None):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, input=input_text)
    if check and r.returncode != 0:
        raise RuntimeError("%s failed:\n%s%s" % (" ".join(cmd), r.stdout[-2000:], r.stderr[-2000:]))
    return r


def git(repo, *args, check=True):
    return sh(["git", "-C", repo] + list(args), check=check).stdout


class Why:
    def __init__(self, a):
        self.a = a
        self.game = os.path.abspath(a.game)
        self.repo = git(self.game, "rev-parse", "--show-toplevel").strip()
        self.proj = os.path.relpath(self.game, self.repo)  # e.g. "purgatory"
        self.out = os.path.abspath(a.out)
        os.makedirs(self.out, exist_ok=True)
        base_ref = a.base
        if not base_ref:
            for ref in ("origin/main", "main", "origin/master", "master"):
                if git(self.repo, "rev-parse", "--verify", "-q", ref, check=False).strip():
                    base_ref = ref
                    break
        self.base_ref = base_ref
        self.base = git(self.repo, "merge-base", "HEAD", base_ref).strip()
        self.rec_dir = os.path.join(self.game, a.dir)
        self.report = {"base": base_ref, "base_sha": self.base[:9], "causes": [], "unexplained": [], "no_effect": [],
                       "cannot_reach": [], "affected": [], "changed": []}
        self.runs = 0
        self.scratch = None

    # --- what changed and what it can reach ---------------------------------------------------------------------

    def changed_files(self):
        names = git(self.repo, "diff", "--name-only", self.base).split()
        return [n for n in names if self.proj == "." or n.startswith(self.proj + "/")]

    def rel(self, path):
        """A repo path as a path inside the project."""
        return path if self.proj == "." else path[len(self.proj) + 1:]

    def recordings(self):
        out = {}
        d = os.path.join(self.rec_dir, "recordings")
        for f in sorted(os.listdir(d)) if os.path.isdir(d) else []:
            if f.endswith(".json"):
                try:
                    j = json.load(open(os.path.join(d, f)))
                except Exception:
                    continue
                s = j.get("setup", {})
                chars = [str(s[k]) for k in sorted(s) if re.fullmatch(r"p\d+", k)]
                out[f[:-5]] = {"chars": chars, "stage": str(s.get("stage", "")), "ticks": int(j.get("ticks", 0))}
        return out

    def sim_files(self):
        """Files with code the sim runs: everything reachable in the scan's call graph from the per-tick root and the
        state setup, plus the data loader."""
        g = self.scan.get("graph", {})
        edges = g.get("edges", {})
        start = list(g.get("root_ids", [])) + [n for n in g.get("nodes", {}) if n.endswith(":new_state")]
        seen, todo = set(), list(start)
        while todo:
            n = todo.pop()
            if n in seen:
                continue
            seen.add(n)
            todo.extend(edges.get(n, {}).keys())
        files = {n.split(":")[0] for n in seen}
        if not seen:
            return set()
        files |= {f for f in (n.split(":")[0] for n in g.get("nodes", {})) if "data_loader" in f}
        return files

    def reach(self, path, recs):
        """Recordings a changed file can change, and why (a short phrase)."""
        rel = self.rel(path)
        m = re.fullmatch(r"data/characters/([^/]+)\.json", rel)
        if m:
            stem = m.group(1)
            hit = [r for r, v in recs.items() if any(stem == c or stem.startswith(c + "_") for c in v["chars"])]
            return hit, "character data"
        m = re.fullmatch(r"data/stages/([^/]+)\.json", rel)
        if m:
            return [r for r, v in recs.items() if v["stage"] == m.group(1)], "stage data"
        if rel.startswith("data/types/") and rel.endswith(".translation"):
            return [], "generated translation files"
        if rel.startswith("data/"):
            return list(recs), "shared data"
        if rel.endswith(".gd") and (rel in self.simfiles or not self.simfiles):
            # no sim entry point found by the scan: any script might be sim code
            return list(recs), "sim code" if self.simfiles else "a script (the scan found no sim entry point)"
        if rel.startswith("scripts/ai/"):
            return [], "CPU files (recordings replay inputs; the CPU seeds in hunts.cfg can change)"
        return [], "files that aren't sim code or data"

    # --- running the bench ---------------------------------------------------------------------------------------

    def bench(self, proj_dir, args):
        self.runs += 1
        cmd = [self.a.godot, "--headless", "--path", proj_dir, "--script", BENCH, "--"] + args
        if self.a.adapter:
            cmd += ["--adapter", self.a.adapter]
        t0 = time.time()
        r = subprocess.run(cmd, capture_output=True, text=True)
        self.report.setdefault("timing", []).append([args[0], len([x for x in args[1:] if not x.startswith("--") and "/" not in x]), round(time.time() - t0, 1)])
        return r

    def verify(self, proj_dir, names):
        """{name: None if it matches its recording, else the first tick that differs}."""
        jf = tempfile.mktemp(suffix=".json")
        self.bench(proj_dir, ["verify"] + names + ["--json", jf])
        try:
            j = json.load(open(jf))
        except Exception:
            return {n: -1 for n in names}
        finally:
            if os.path.exists(jf):
                os.remove(jf)
        out = {}
        for r in j.get("recordings", []):
            v = r.get("verify", {})
            out[r["recording"]] = None if v.get("ok") else int(v.get("tick", -1))
        return out

    def dump(self, proj_dir, name, frm, to):
        f = os.path.join(self.out, "dump_%d.jsonl" % self.runs)
        self.bench(proj_dir, ["dump", name, "--out", f, "--from", str(frm), "--to", str(to)])
        return f

    # --- the scratch copy --------------------------------------------------------------------------------------------

    def make_scratch(self):
        self.scratch = tempfile.mkdtemp(prefix="willow_why_")
        sh(["git", "-C", self.repo, "worktree", "add", "--detach", "-q", self.scratch, "HEAD"])
        diff = git(self.repo, "diff", "HEAD", "--binary")
        if diff.strip():
            sh(["git", "-C", self.scratch, "apply", "--whitespace=nowarn"], input_text=diff)
        # the class list Godot builds on import: without it, scripts that use class names don't load
        src = os.path.join(self.game, ".godot")
        dst = os.path.join(self.scratch, self.proj, ".godot")
        os.makedirs(dst, exist_ok=True)
        for f in ("global_script_class_cache.cfg", "uid_cache.bin"):
            if os.path.exists(os.path.join(src, f)):
                shutil.copy(os.path.join(src, f), dst)
        self.sproj = os.path.normpath(os.path.join(self.scratch, self.proj))

    def drop_scratch(self):
        if self.scratch and not self.a.keep:
            sh(["git", "-C", self.repo, "worktree", "remove", "--force", self.scratch], check=False)

    def head_text(self, path):
        return open(os.path.join(self.repo, path), encoding="utf-8", errors="surrogateescape").read()

    def base_text(self, path):
        r = sh(["git", "-C", self.repo, "show", "%s:%s" % (self.base, path)], check=False)
        return r.stdout if r.returncode == 0 else None

    def put(self, path, text):
        p = os.path.join(self.scratch, path)
        if text is None:
            if os.path.exists(p):
                os.remove(p)
        else:
            open(p, "w", encoding="utf-8", errors="surrogateescape").write(text)

    # --- proving a cause ---------------------------------------------------------------------------------------------

    @staticmethod
    def hunks(base, head):
        b, h = base.splitlines(keepends=True), head.splitlines(keepends=True)
        ops = [o for o in difflib.SequenceMatcher(None, b, h, autojunk=False).get_opcodes() if o[0] != "equal"]
        return b, h, ops

    @staticmethod
    def undo(b, h, ops, which):
        """The head file with the hunks in `which` (indexes into ops) put back to their base text."""
        out, pos = [], 0
        for k, (_, i1, i2, j1, j2) in enumerate(ops):
            if k in which:
                out += h[pos:j1] + b[i1:i2]
                pos = j2
        return "".join(out + h[pos:])

    def fixes(self, rec):
        return self.verify(self.sproj, [rec]).get(rec, -1) is None

    def find_cause(self, rec, files):
        """Which changed file, then which hunk in it, makes `rec` match again when undone."""
        cands = [f for f in files if self.base_text(f) != self.head_text(f)]
        culprit = None
        if len(cands) == 1:
            self.put(cands[0], self.base_text(cands[0]))
            if self.fixes(rec):
                culprit = cands[0]
            self.put(cands[0], self.head_text(cands[0]))
        else:
            for f in cands:
                self.put(f, self.base_text(f))
                ok = self.fixes(rec)
                self.put(f, self.head_text(f))
                if ok:
                    culprit = f
                    break
        if culprit is None:
            for f in cands:
                self.put(f, self.base_text(f))
            together = self.fixes(rec)
            for f in cands:
                self.put(f, self.head_text(f))
            return {"kind": "together" if together else "none", "files": cands}
        base, head = self.base_text(culprit), self.head_text(culprit)
        if base is None:
            return {"kind": "file", "file": culprit, "note": "a new file"}
        b, h, ops = self.hunks(base, head)
        found = self.find_hunk(rec, culprit, b, h, ops, list(range(len(ops))))
        if found is None:
            return {"kind": "file", "file": culprit, "note": "no single hunk does it alone"}
        return {"kind": "hunk", "file": culprit, "b": b, "h": h, "ops": ops, "hunk": found}

    def find_hunk(self, rec, path, b, h, ops, idx):
        """Halve the hunks until one is left whose undoing fixes `rec`; linear when few."""
        def try_set(s):
            text = self.undo(b, h, ops, set(s))
            if path.endswith(".json"):
                try:
                    json.loads(text)
                except Exception:
                    return False
            self.put(path, text)
            ok = self.fixes(rec)
            self.put(path, "".join(h))
            return ok
        if len(idx) <= 6:
            for k in idx:
                if try_set([k]):
                    return k
            return None
        half = len(idx) // 2
        for part in (idx[:half], idx[half:]):
            if try_set(part):
                return self.find_hunk(rec, path, b, h, ops, part)
        return None

    # --- describing a cause ------------------------------------------------------------------------------------------

    def describe(self, cause):
        path = cause["file"]
        _, i1, i2, j1, j2 = cause["ops"][cause["hunk"]]
        b, h = cause["b"], cause["h"]
        old = "".join(b[i1:i2]).strip()
        new = "".join(h[j1:j2]).strip()
        d = {"file": path, "line": j1 + 1, "old": old[:300], "new": new[:300]}
        # the commit the hunk's lines came from
        if j2 > j1:
            bl = git(self.repo, "blame", "-l", "-L", "%d,%d" % (j1 + 1, j2), "HEAD", "--", path, check=False)
            sha = bl.split(" ")[0].lstrip("^") if bl else ""
            if sha and not set(sha) <= {"0"}:
                d["commit"] = sha[:9]
                d["subject"] = git(self.repo, "log", "-1", "--format=%s", sha, check=False).strip()
            dirty = git(self.repo, "diff", "HEAD", "--", path, check=False)
            if dirty.strip() and "commit" not in d:
                d["subject"] = "(not committed yet)"
        # data: the key paths this hunk changes
        if path.endswith(".json"):
            try:
                before = flatten(json.loads(self.undo(b, h, cause["ops"], {cause["hunk"]})))
                after = flatten(json.loads("".join(h)))
                d["keys"] = [(k, before.get(k), after.get(k)) for k in sorted(set(before) | set(after))
                             if before.get(k) != after.get(k)][:6]
            except Exception:
                pass
        # code: the function the hunk is in, or, for a constant or a script variable, the functions that use it
        if path.endswith(".gd"):
            rel = self.rel(path)
            nodes = [(fid.split(":")[1], int(n.get("l", 0)), int(n.get("e", 0)))
                     for fid, n in self.scan.get("graph", {}).get("nodes", {}).items() if n.get("f") == rel]
            for name, l, e in nodes:
                if l <= j1 + 1 <= e:
                    d["function"] = name
            m = re.match(r"\s*(?:static\s+)?(?:const|var)\s+([A-Za-z_]\w*)", new)
            if "function" not in d and m:
                word = re.compile(r"\b%s\b" % re.escape(m.group(1)))
                users = set()
                for i, line in enumerate(h, 1):
                    if i != j1 + 1 and word.search(line):
                        users |= {name for name, l, e in nodes if l <= i <= e}
                d["used_by"] = sorted(users)[:6]
        return d

    def first_difference(self, rec, cause, tick0):
        """Dumps of `rec` with and without the cause, from the tick verify found to LED_TO ticks after it: the values
        that differ there, and the first stock lost differently within that window."""
        frm, to = max(tick0, 0), tick0 + LED_TO
        f_new = self.dump(self.sproj, rec, frm, to)
        self.put(cause["file"], self.undo(cause["b"], cause["h"], cause["ops"], {cause["hunk"]}))
        f_old = self.dump(self.sproj, rec, frm, to)
        self.put(cause["file"], "".join(cause["h"]))
        out = {"window": LED_TO}
        d = self.describe(cause)
        prefer = ([d["function"]] if d.get("function") else []) + d.get("used_by", [])
        try:
            with open(f_old) as fo, open(f_new) as fn:
                tick = frm - 1   # counted like verify's ticks
                for lo, ln in zip(fo, fn):
                    tick += 1
                    if lo == ln:
                        continue
                    a, b = flatten(json.loads(lo)), flatten(json.loads(ln))
                    diffs = [(k, a.get(k), b.get(k)) for k in sorted(set(a) | set(b)) if a.get(k) != b.get(k)]
                    if "tick" not in out:
                        out["tick"] = tick
                        out["values"] = diffs[:6]
                        out["more"] = max(len(diffs) - 6, 0)
                        out["writers"] = self.writers([k for k, _, _ in diffs[:6]], prefer)
                    stock = [x for x in diffs if x[0].endswith(".stocks")]
                    if stock:
                        out["stock_tick"] = tick
                        out["stock"] = stock[:2]
                        break
        except Exception as e:
            out["note"] = "couldn't compare dumps: %s" % e
        for f in (f_old, f_new):
            if os.path.exists(f):
                os.remove(f)
        return out

    def rest_of_files(self, proven, reach):
        """With every proven cause undone, the branch's other data changes are all that's left. If every recording they
        can reach then matches, none of them had an effect: list their keys. Otherwise name the files still changing
        recordings (their changes hide behind the causes above)."""
        undone = {}
        for f in sorted({c["file"] for c in proven}):
            cs = [c for c in proven if c["file"] == f]
            undone[f] = (cs[0], self.undo(cs[0]["b"], cs[0]["h"], cs[0]["ops"], {c["hunk"] for c in cs}))
        data = [f for f in reach if f.endswith(".json")]
        names = sorted({n for f in data for n in reach[f][0]})
        if not names:
            return
        for f, (c, text) in undone.items():
            self.put(f, text)
        try:
            res = self.verify(self.sproj, names)
        finally:
            for f, (c, text) in undone.items():
                self.put(f, "".join(c["h"]))
        still = {n: v for n, v in res.items() if v is not None}
        already = {n["file"] for n in self.report["no_effect"]}
        for f in data:
            if f in already:
                continue
            left = undone[f][1] if f in undone else self.head_text(f)
            try:
                keys = dict_diff(json.loads(self.base_text(f) or "{}"), json.loads(left))[:6]
            except Exception:
                keys = []
            if not keys:
                continue   # nothing left in this file once its causes are undone
            mine = {n: v for n, v in still.items() if n in reach[f][0]}
            if not mine:
                self.report["no_effect"].append({"file": f, "recordings": len(reach[f][0]), "keys": keys, "rest": f in undone})
            else:
                self.report["unexplained"].append({"recording": ", ".join(mine), "tick": min(mine.values()), "kind": "file",
                    "file": f, "files": [], "note": "its other changes (%s) also change these recordings, hidden behind the "
                    "causes above" % "; ".join(k for k, _, _ in keys[:3])})

    def writers(self, keys, prefer=()):
        """Sim functions that write each key (from the scan); those tied to the cause first."""
        names = {k.split(".")[-1] for k in keys if not k.split(".")[-1].isdigit()}
        out = {}
        for fid, n in self.scan.get("graph", {}).get("nodes", {}).items():
            for k in names & set(n.get("w", [])):
                if "/sim/" in n.get("f", "") or n.get("f", "").startswith("scripts/sim"):
                    out.setdefault(k, []).append(fid.split(":")[1])
        pref = set(prefer)
        return {k: sorted(set(v), key=lambda f: (f not in pref, f))[:4] for k, v in out.items()}

    # --- the run -----------------------------------------------------------------------------------------------------

    def run(self):
        r = self.report
        sh([self.a.godot, "--headless", "--path", APP, "--script", "res://cli/willow_scan.gd", "--", "--project", self.game,
            "--json", os.path.join(self.out, "scan.json")], check=False)
        try:
            self.scan = json.load(open(os.path.join(self.out, "scan.json")))
        except Exception:
            self.scan = {}
        self.simfiles = self.sim_files()
        recs = self.recordings()
        changed = self.changed_files()
        r["changed"] = changed
        r["commits"] = git(self.repo, "log", "--format=%h %s", "%s..HEAD" % self.base).strip().splitlines()
        reach = {}
        for f in changed:
            hit, why = self.reach(f, recs)
            if hit:
                reach[f] = (hit, why)
            else:
                r["cannot_reach"].append({"file": f, "why": why})
        affected = sorted({x for hit, _ in reach.values() for x in hit})
        r["affected"] = affected
        if not affected:
            return self.finish()
        res = self.verify(self.game, affected)
        diverged = {n: t for n, t in res.items() if t is not None}
        r["diverged"] = diverged
        # changed data that nothing it could reach responded to
        for f, (hit, why) in reach.items():
            if f.endswith(".json") and not any(x in diverged for x in hit):
                keys = []
                try:
                    keys = [(k, a, b) for k, a, b in dict_diff(json.loads(self.base_text(f) or "{}"), json.loads(self.head_text(f)))][:6]
                except Exception:
                    pass
                r["no_effect"].append({"file": f, "recordings": len(hit), "keys": keys})
        if not diverged:
            return self.finish()
        self.make_scratch()
        try:
            proven = []
            left = sorted(diverged, key=lambda n: diverged[n])
            if any(self.verify(self.sproj, left[:1]).get(left[0]) is None for _ in [0]):
                r["note"] = "the scratch copy doesn't reproduce the change (an untracked file?); causes not proven"
                return self.finish()
            while left and len(r["causes"]) + len(r["unexplained"]) < self.a.max_causes:
                rep = left[0]
                files = [f for f, (hit, _) in reach.items() if rep in hit]
                c = self.find_cause(rep, files)
                if c["kind"] == "none":
                    # the impact map can be wrong (a script the scan didn't see the sim call): try every changed file
                    others = [f for f in self.report["changed"] if f not in files and not f.endswith((".png", ".import", ".uid"))]
                    if others:
                        c2 = self.find_cause(rep, files + others)
                        if c2["kind"] != "none":
                            c = c2
                            self.report.setdefault("missed_by_map", []).append(c2.get("file") or ", ".join(c2.get("files", [])))
                if c["kind"] == "hunk":
                    self.put(c["file"], self.undo(c["b"], c["h"], c["ops"], {c["hunk"]}))
                    fixed = self.verify(self.sproj, left)
                    self.put(c["file"], "".join(c["h"]))
                    explains = [n for n in left if fixed.get(n, -1) is None]
                    entry = {"cause": self.describe(c), "explains": explains,
                             "ticks": {n: diverged[n] for n in explains}, "rep": rep}
                    entry["first"] = self.first_difference(rep, c, diverged[rep])
                    r["causes"].append(entry)
                    proven.append(c)
                    left = [n for n in left if n not in explains] if explains else left[1:]
                else:
                    r["unexplained"].append({"recording": rep, "tick": diverged[rep], "kind": c["kind"],
                                             "file": c.get("file"), "files": c.get("files", []), "note": c.get("note", "")})
                    left = left[1:]
            if left:
                r["not_analysed"] = left
            self.rest_of_files(proven, reach)
        finally:
            self.drop_scratch()
        return self.finish()

    def finish(self):
        r = self.report
        r["bench_runs"] = self.runs
        md = render(r)
        open(os.path.join(self.out, "why.md"), "w").write(md)
        json.dump(r, open(os.path.join(self.out, "why.json"), "w"), indent=1, default=str)
        print(md)
        return 1 if r["unexplained"] or r.get("note") else 0


def flatten(o, pre=""):
    out = {}
    if isinstance(o, dict):
        for k, v in o.items():
            out.update(flatten(v, "%s.%s" % (pre, k) if pre else str(k)))
    elif isinstance(o, list):
        for i, v in enumerate(o):
            out.update(flatten(v, "%s.%d" % (pre, i)))
    else:
        out[pre] = o
    return out


def dict_diff(a, b):
    fa, fb = flatten(a), flatten(b)
    return [(k, fa.get(k), fb.get(k)) for k in sorted(set(fa) | set(fb)) if fa.get(k) != fb.get(k)]


def changed_part(old, new, room=60):
    """The stretch of two texts that differs, with a few characters of context, so a long line shows its change."""
    p = 0
    while p < min(len(old), len(new)) and old[p] == new[p]:
        p += 1
    s = 0
    while s < min(len(old), len(new)) - p and old[-1 - s] == new[-1 - s]:
        s += 1
    lo = max(p - 12, 0)
    def cut(x):
        mid = x[lo:len(x) - max(s - 12, 0)]
        mid = mid.replace("\n", " / ")
        return ("…" if lo else "") + (mid if len(mid) <= room else mid[:room] + "…") + ("…" if s > 12 else "")
    return cut(old), cut(new)


def short(v):
    s = json.dumps(v) if not isinstance(v, str) else v
    return s if len(s) <= 40 else s[:37] + "..."


def render(r):
    L = ["# willow why", ""]
    L.append("Against %s (%s): %d commits, %d changed files; %d recordings can change." % (
        r["base"], r["base_sha"], len(r.get("commits", [])), len(r["changed"]), len(r["affected"])))
    L.append("")
    if r.get("note"):
        L += ["**%s**" % r["note"], ""]
    for k, c in enumerate(r["causes"], 1):
        cz = c["cause"]
        where = "%s:%d" % (cz["file"], cz["line"])
        L.append("**Cause %d (proven): `%s`**%s" % (k, where, " in `%s`" % cz["function"] if cz.get("function") else
                 (", used by %s" % ", ".join("`%s`" % u for u in cz["used_by"]) if cz.get("used_by") else "")))
        if cz.get("keys"):
            for key, a, b in cz["keys"]:
                L.append("- `%s`: %s → %s" % (key, short(a), short(b)))
        else:
            a, b = changed_part(cz["old"], cz["new"])
            L.append("- `%s` → `%s`" % (a or "(nothing)", b or "(removed)"))
        if cz.get("subject"):
            L.append("- From %s%s" % (cz.get("commit", "") + " " if cz.get("commit") else "", "\"%s\"" % cz["subject"]))
        ticks = c["ticks"]
        L.append("- Explains %d recording%s: %s" % (len(c["explains"]), "" if len(c["explains"]) == 1 else "s",
                                                    ", ".join("%s (tick %d)" % (n, ticks[n]) for n in c["explains"])))
        f = c.get("first", {})
        if "tick" in f:
            vals = "; ".join("`%s` %s → %s" % (k2, short(a), short(b)) for k2, a, b in f["values"])
            L.append("- First difference in %s at tick %d: %s%s" % (c["rep"], f["tick"], vals,
                                                                     " (+%d more)" % f["more"] if f.get("more") else ""))
            if f.get("writers"):
                L.append("- Written by: " + "; ".join("`%s` ← %s" % (k2, ", ".join(v)) for k2, v in f["writers"].items()))
            if f.get("stock_tick"):
                L.append("- Led to: a stock lost differently at tick %d" % f["stock_tick"])
            else:
                L.append("- No stock lost differently within %d s of it" % (f.get("window", LED_TO) // 60))
        L.append("- PR line: \"%s changes %s from tick %d (%s).\"" % (
            where, ", ".join(c["explains"][:3]) + (" and %d more" % (len(c["explains"]) - 3) if len(c["explains"]) > 3 else ""),
            min(ticks.values()), cz.get("subject", "describe why")))
        L.append("")
    for u in r["unexplained"]:
        if u["kind"] == "together":
            what = "only undoing these files together fixes it: %s" % ", ".join(u["files"])
        elif u["kind"] == "file":
            what = "`%s` (%s)" % (u["file"], u["note"])
        else:
            what = "undoing every change on this branch doesn't fix it: something outside the branch (engine, recording, machine)"
        L.append("**Unexplained: %s at tick %d.** %s" % (u["recording"], u["tick"], what))
        L.append("")
    if r.get("missed_by_map"):
        L += ["Note: %s changed a recording although Willow's map said it couldn't; the cause above is still proven by "
              "undoing it. Worth a look at why the scan doesn't see that code as sim code." % ", ".join(
                  "`%s`" % m for m in r["missed_by_map"]), ""]
    if r.get("not_analysed"):
        L += ["Not analysed (cause limit): %s" % ", ".join(r["not_analysed"]), ""]
    for n in r["no_effect"]:
        keys = "; ".join("`%s` %s → %s" % (k, short(a), short(b)) for k, a, b in n["keys"])
        what = "its other changes" if n.get("rest") else "changed"
        L.append("**No effect:** `%s` %s (%s), and none of the %d recordings it can reach responded. A move or value no "
                 "recording uses, or dead data." % (n["file"], what, keys or "see the diff", n["recordings"]))
        L.append("")
    if not r["causes"] and not r["unexplained"] and r["affected"]:
        L += ["Every recording that could change still matches.", ""]
    if r["cannot_reach"]:
        by = {}
        for c in r["cannot_reach"]:
            by.setdefault(c["why"], []).append(c["file"].split("/")[-1])
        parts = []
        for why, files in by.items():
            names = sorted(set(files))
            shown = ", ".join("`%s`" % n for n in names[:4]) + (" and %d more" % (len(files) - 4) if len(files) > 4 else "")
            one = why.replace("files that aren't", "file that isn't").replace("files", "file", 1)
            parts.append("%d %s (%s)" % (len(files), one if len(files) == 1 else why, shown))
        L.append("Can't change a recording: " + "; ".join(parts) + ".")
        L.append("")
    L.append("%d bench runs." % r.get("bench_runs", 0))
    return "\n".join(L) + "\n"


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--game", required=True, help="the game's project folder (with project.godot)")
    p.add_argument("--godot", default=os.environ.get("GODOT", "godot"))
    p.add_argument("--base", default="", help="branch to compare with (default origin/main, else main)")
    p.add_argument("--out", default="willow_out/why")
    p.add_argument("--dir", default="tests/willow", help="the bench's folder inside the project")
    p.add_argument("--max-causes", type=int, default=6)
    p.add_argument("--adapter", default="", help="the bench's adapter, if not its default")
    p.add_argument("--keep", action="store_true", help="keep the scratch copy")
    a = p.parse_args()
    sys.exit(Why(a).run())


if __name__ == "__main__":
    main()
