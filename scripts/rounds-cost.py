#!/usr/bin/env python3
"""rounds-cost.py: what goblin rounds cost, from the review server's own records.

Run it ON the review server (the box with ~/.goblin/server). Read-only: it reads
local files and runs a few read-only commands, then prints one JSON object.

    python3 scripts/rounds-cost.py [--since 2026-12-05] [--gh]

Sources, all local:
  * conductor sessions: Claude Code transcripts (~/.claude*/projects/**/*.jsonl) whose
    first prompt says "goblin-rounds skill as the conductor": wall time, tokens, the
    rounds and their verdicts, and where the minutes went (review, fixer, checks, CI)
  * Codex sessions (~/.codex/sessions): tokens for goblin's own reviews (cwd under
    ~/.goblin) and for the fixer runs (cwd under ~/goblins/work)
  * ~/.goblin: config, events.jsonl, jobs/*/job.json, the log
  * the scheduler's systemd user units, and ~/goblins/work (leftover worktrees)
--gh also asks GitHub (read-only) whether each leftover worktree's PR is merged.

Prints no PR titles, prompts or code: repo names, PR numbers, counts and times only.
"""
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone

HOME = os.path.expanduser("~")
GOBLIN_HOME = os.environ.get("GOBLIN_HOME", os.path.join(HOME, ".goblin"))
WORK = os.path.join(HOME, "goblins", "work")
MARKER = "goblin-rounds skill as the conductor"
PR_RE = re.compile(r"github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)")


def arg(name, default=None):
    if name in sys.argv:
        i = sys.argv.index(name)
        return sys.argv[i + 1] if i + 1 < len(sys.argv) else default
    return default


SINCE = arg("--since", "2026-12-05")
SINCE_TS = datetime.fromisoformat(SINCE).replace(tzinfo=timezone.utc).timestamp()
USE_GH = "--gh" in sys.argv


def ts(s):
    if not s:
        return None
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def run(cmd, timeout=30):
    try:
        p = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=timeout)
        return (p.stdout or "") + (p.stderr or "")
    except Exception as e:  # noqa: BLE001 - a report, never a crash
        return f"<{type(e).__name__}: {e}>"


def jsonl(path):
    out = []
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if line:
                    try:
                        out.append(json.loads(line))
                    except ValueError:
                        pass
    except OSError:
        pass
    return out


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(text_of(c.get("text") or c.get("content") or "") if isinstance(c, dict) else str(c)
                         for c in content)
    return ""


# ------------------------------------------------------------------ commands ---
CATS = [
    ("review", re.compile(r"\bgoblin\s+round\b")),
    ("fixer", re.compile(r"\bcodex\s+exec\b")),
    ("ci_wait", re.compile(r"pr-wait|gh\s+pr\s+checks|gh\s+run\s+(watch|view)|mergeStateStatus|statusCheckRollup")),
    ("install", re.compile(r"\b(pnpm|npm|yarn|bun)\s+(install|ci|i)\b")),
    ("checks", re.compile(r"\b(tsc|jest|vitest|eslint|lint|typecheck|test|pytest|swift\s+test|go\s+test|cargo\s+test)\b")),
    ("git", re.compile(r"^\s*(cd [^;&]+(&&|;)\s*)?(git|gh)\b")),
]
PIPE_HIDES = re.compile(r"\b(tsc|jest|vitest|eslint|lint|typecheck|test|pr-wait)\b[^|]*\|\s*(tail|head|grep|sed|cut)\b")


def category(cmd):
    for name, rx in CATS:
        if rx.search(cmd):
            return name
    return "other"


def conductor_sessions():
    files = glob.glob(os.path.join(HOME, ".claude*", "projects", "**", "*.jsonl"), recursive=True)
    out = []
    for path in files:
        try:
            if os.path.getmtime(path) < SINCE_TS:
                continue
            with open(path, encoding="utf-8", errors="replace") as f:
                head = f.read(200000)
        except OSError:
            continue
        if MARKER not in head:
            continue
        out.append(summarize_session(path))
    out.sort(key=lambda s: s.get("start") or "")
    return out


def summarize_session(path):
    rows = jsonl(path)
    usage_by_msg = {}
    models = Counter()
    tool_start = {}
    first_prompt = None
    t_first = t_last = None
    cat_secs = defaultdict(float)
    cat_n = Counter()
    long_calls = []
    rounds = []
    pipes = []
    codex_calls = {"total": 0, "stdin_closed": 0}
    pushes = merges = comments = statuses = 0
    final_text = ""
    for r in rows:
        t = ts(r.get("timestamp"))
        if t:
            t_first = t if t_first is None else min(t_first, t)
            t_last = t if t_last is None else max(t_last, t)
        msg = r.get("message") or {}
        role = msg.get("role") or r.get("type")
        content = msg.get("content")
        if role == "user" and first_prompt is None and r.get("type") == "user":
            txt = text_of(content)
            if MARKER in txt:
                first_prompt = txt
        if role == "assistant":
            mid = msg.get("id") or id(r)
            if msg.get("usage"):
                usage_by_msg[mid] = msg["usage"]
            if isinstance(content, list):
                for c in content:
                    if not isinstance(c, dict):
                        continue
                    if c.get("type") == "tool_use":
                        cmd = (c.get("input") or {}).get("command") or ""
                        tool_start[c.get("id")] = (t, c.get("name"), cmd, (c.get("input") or {}).get("run_in_background"))
                        if c.get("name") == "Bash" and cmd:
                            if re.search(r"\bcodex\s+exec\b", cmd):
                                codex_calls["total"] += 1
                                if re.search(r"<\s*/dev/null", cmd):
                                    codex_calls["stdin_closed"] += 1
                            if re.search(r"\bgit\s+push\b", cmd):
                                pushes += 1
                            if re.search(r"\bgh\s+pr\s+merge\b|enqueuePullRequest", cmd):
                                merges += 1
                            if re.search(r"\bgh\s+pr\s+comment\b", cmd):
                                comments += 1
                            if re.search(r"statuses/|merge-ready", cmd):
                                statuses += 1
                            if PIPE_HIDES.search(cmd) and "pipefail" not in cmd and "PIPESTATUS" not in cmd:
                                pipes.append(cmd[:160])
                    elif c.get("type") == "text" and c.get("text"):
                        final_text = c["text"]
        if role == "user" and isinstance(content, list):
            for c in content:
                if not isinstance(c, dict) or c.get("type") != "tool_result":
                    continue
                st = tool_start.pop(c.get("tool_use_id"), None)
                if not st:
                    continue
                t0, name, cmd, bg = st
                secs = (t - t0) if (t and t0) else 0
                cat = category(cmd) if name == "Bash" else (name or "tool").lower()
                cat_secs[cat] += secs
                cat_n[cat] += 1
                if secs >= 600:
                    long_calls.append({"cat": cat, "mins": round(secs / 60, 1), "cmd": cmd[:120]})
                if name == "Bash" and re.search(r"\bgoblin\s+round\b", cmd):
                    rounds.append(parse_round(text_of(c.get("content")), cmd, secs))
    # models, once per assistant message
    for r in rows:
        msg = r.get("message") or {}
        if msg.get("role") == "assistant" and msg.get("model"):
            models[msg["model"]] += 1
    tok = Counter()
    for u in usage_by_msg.values():
        for k in ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"):
            v = u.get(k)
            if isinstance(v, int):
                tok[k] += v
    m = PR_RE.search(first_prompt or "")
    mode = re.search(r"Mode:\s*(ready|merge)", first_prompt or "")
    verdict = (final_text.strip().splitlines() or [""])[0][:120]
    return {
        "session": hashlib.sha1(path.encode()).hexdigest()[:8],
        "pr": f"{m.group(1)}#{m.group(2)}" if m else None,
        "mode": mode.group(1) if mode else None,
        "start": datetime.fromtimestamp(t_first, timezone.utc).isoformat() if t_first else None,
        "wallMins": round((t_last - t_first) / 60, 1) if t_first and t_last else None,
        "models": dict(models),
        "assistantMessages": len(usage_by_msg),
        "tokens": dict(tok),
        "minsByStep": {k: round(v / 60, 1) for k, v in sorted(cat_secs.items(), key=lambda x: -x[1])},
        "callsByStep": dict(cat_n),
        "rounds": rounds,
        "pushes": pushes, "merges": merges, "prComments": comments, "statusPosts": statuses,
        "codexExec": codex_calls,
        "pipedChecks": pipes[:6], "pipedChecksCount": len(pipes),
        "longCalls": long_calls[:8],
        "verdict": verdict,
    }


def parse_round(out, cmd, secs):
    j = None
    for line in reversed(out.splitlines()):
        line = line.strip()
        if line.startswith("{") and '"clean"' in line:
            try:
                j = json.loads(line)
                break
            except ValueError:
                continue
    chain = re.search(r"--chain\s+(\S+)", cmd)
    base = {"chain": chain.group(1) if chain else None, "mins": round(secs / 60, 1)}
    if not j:
        err = None
        for line in reversed(out.splitlines()):
            if line.strip().startswith("{"):
                try:
                    err = json.loads(line.strip()).get("error")
                except ValueError:
                    pass
                break
        return {**base, "ok": False, "error": err or "no_json"}
    rv = j.get("reviewer") or {}
    return {**base, "ok": j.get("ok"), "clean": j.get("clean"), "provider": rv.get("provider"),
            "model": rv.get("model"), "effort": rv.get("effort"), "counts": j.get("counts"),
            "tokens": j.get("tokens"), "tried": [t.get("outcome") for t in (j.get("tried") or [])]}


# ---------------------------------------------------------------------- codex ---
def codex_sessions():
    files = glob.glob(os.path.join(HOME, ".codex", "sessions", "**", "rollout-*.jsonl"), recursive=True)
    agg = defaultdict(lambda: {"sessions": 0, "input": 0, "cached": 0, "output": 0, "reasoning": 0, "mins": 0.0,
                               "models": Counter()})
    per = []
    for path in files:
        try:
            if os.path.getmtime(path) < SINCE_TS:
                continue
        except OSError:
            continue
        rows = jsonl(path)
        cwd = model = None
        total = None
        t_first = t_last = None
        for r in rows:
            p = r.get("payload") or {}
            t = ts(r.get("timestamp"))
            if t:
                t_first = t if t_first is None else min(t_first, t)
                t_last = t if t_last is None else max(t_last, t)
            if r.get("type") == "session_meta":
                cwd = p.get("cwd") or cwd
            elif r.get("type") == "turn_context":
                model = p.get("model") or model
                cwd = cwd or p.get("cwd")
            elif r.get("type") == "event_msg" and p.get("type") == "token_count":
                info = p.get("info") or {}
                total = info.get("total_token_usage") or total
        cwd = cwd or ""
        if "/.goblin/" in cwd:
            kind = "goblin-review"
        elif "/goblins/work/" in cwd:
            kind = "fixer"
        elif "confine-probe" in cwd:
            kind = "probe"
        else:
            kind = "other"
        a = agg[kind]
        a["sessions"] += 1
        a["models"][model or "?"] += 1
        if total:
            a["input"] += total.get("input_tokens", 0) or 0
            a["cached"] += total.get("cached_input_tokens", 0) or 0
            a["output"] += total.get("output_tokens", 0) or 0
            a["reasoning"] += total.get("reasoning_output_tokens", 0) or 0
        mins = (t_last - t_first) / 60 if t_first and t_last else 0
        a["mins"] += mins
        if kind in ("goblin-review", "fixer"):
            prm = re.search(r"/pr-(\d+)-", cwd) or re.search(r"/goblins/work/([^/]+)", cwd)
            per.append({"kind": kind, "where": prm.group(1) if prm else None, "model": model,
                        "start": datetime.fromtimestamp(t_first, timezone.utc).isoformat() if t_first else None,
                        "mins": round(mins, 1),
                        "in": (total or {}).get("input_tokens"), "cached": (total or {}).get("cached_input_tokens"),
                        "out": (total or {}).get("output_tokens")})
    for a in agg.values():
        a["models"] = dict(a["models"])
        a["mins"] = round(a["mins"], 1)
    per.sort(key=lambda x: x.get("start") or "")
    return {"byKind": dict(agg), "sessions": per}


# --------------------------------------------------------------------- goblin ---
def goblin_state():
    out = {}
    cfg = {}
    try:
        cfg = json.load(open(os.path.join(GOBLIN_HOME, "config.json")))
    except (OSError, ValueError):
        pass
    keep = ["provider", "providerFallback", "rounds", "maxFindings", "incrementalReview", "refutePass",
            "maxReviewsPerDay", "maxReviewsPerRun", "budgetCapUsd", "intervalSeconds", "timeoutSecs",
            "maxDiffBytes", "autoPost", "reviewMine", "fleetAssignment", "skipIfHumanReviewed",
            "postCommitStatus", "manualReviewMode", "enabled"]
    out["config"] = {k: cfg.get(k) for k in keep if k in cfg}
    out["config"]["providers"] = {p: {k: v for k, v in (c or {}).items() if k in ("model", "effort", "enabled")}
                                  for p, c in (cfg.get("providers") or {}).items()}
    out["config"]["repos"] = [{k: r.get(k) for k in ("slug", "enabled", "provider", "model")}
                              for r in (cfg.get("repos") or []) if isinstance(r, dict)]
    out["serverMarker"] = os.path.exists(os.path.join(GOBLIN_HOME, "server"))

    ev = [e for e in jsonl(os.path.join(GOBLIN_HOME, "events.jsonl")) if (e.get("at") or 0) >= SINCE_TS]
    by_day = defaultdict(Counter)
    by_pm = Counter()
    for e in ev:
        day = datetime.fromtimestamp(e["at"], timezone.utc).strftime("%Y-%m-%d")
        by_day[day][e.get("status") or "?"] += 1
        by_pm[f'{e.get("status")}|{e.get("provider")}|{e.get("model")}|{e.get("effort")}'] += 1
    out["eventsByDay"] = {d: dict(c) for d, c in sorted(by_day.items())}
    out["eventsByStatusProviderModel"] = dict(by_pm)
    # PRs reviewed more than once on the SAME head by the scheduler (posted/held), a duplicate
    seen = Counter((e.get("repo"), e.get("number")) for e in ev if e.get("status") in ("posted", "held"))
    out["scheduledReviewsPerPr"] = Counter(seen.values())

    jobs = []
    for jf in glob.glob(os.path.join(GOBLIN_HOME, "jobs", "*", "job.json")):
        try:
            j = json.load(open(jf))
        except (OSError, ValueError):
            continue
        if (j.get("createdAt") or 0) < SINCE_TS:
            continue
        counts = None
        rj = os.path.join(os.path.dirname(jf), "preview", "review.json")
        if os.path.exists(rj):
            try:
                r = json.load(open(rj))
                counts = Counter(f.get("severity") for f in r.get("findings") or [])
            except (OSError, ValueError):
                pass
        jobs.append({"repo": j.get("repo"), "pr": j.get("number"), "phase": j.get("phase"), "mode": j.get("mode"),
                     "provider": j.get("providerUsed") or j.get("provider"), "model": j.get("model"),
                     "effort": j.get("effort"), "at": j.get("createdAt"),
                     "secs": (j.get("updatedAt") or j.get("finishedAt") or 0) - (j.get("createdAt") or 0)
                     if (j.get("updatedAt") or j.get("finishedAt")) else None,
                     "error": j.get("error"), "counts": dict(counts) if counts is not None else None})
    jobs.sort(key=lambda x: x.get("at") or 0)
    out["jobs"] = jobs
    out["jobsByPhase"] = dict(Counter(j["phase"] for j in jobs))
    out["jobsByError"] = dict(Counter(j["error"] for j in jobs if j.get("error")))
    # same PR, several round jobs: how many reviews each PR got
    out["roundJobsPerPr"] = dict(Counter(f'{j["repo"]}#{j["pr"]}' for j in jobs if j.get("mode") == "preview"))

    log = ""
    try:
        with open(os.path.join(GOBLIN_HOME, "goblin.log"), encoding="utf-8", errors="replace") as f:
            log = f.read()[-3_000_000:]
    except OSError:
        pass
    pats = {"timeout": r"timed out|\(timeout\)", "quota": r"usage limit", "failed": r"review failed",
            "noCheckout": r"no local checkout", "diffTruncated": r"diff truncated", "cap": r"cap|maxReviewsPerDay|daily",
            "claimedByOther": r"claimed by another", "notConfined": r"NOT confined"}
    out["logCounts"] = {k: len(re.findall(v, log)) for k, v in pats.items()}
    out["logTail"] = log.splitlines()[-25:]
    return out


def systemd():
    return {
        "timers": run("systemctl --user list-timers --all --no-pager 2>&1 | head -20"),
        "units": run("systemctl --user cat merge-goblin.timer merge-goblin.service 2>&1 | head -60"),
        "journal": run("journalctl --user -u merge-goblin.service --since '-2d' --no-pager 2>&1 | tail -40"),
        "otherGoblinUnits": run("ls ~/.config/systemd/user/ 2>&1 | grep -i goblin"),
    }


def worktrees():
    out = {"dirs": [], "repos": {}}
    for d in sorted(glob.glob(os.path.join(WORK, "*"))):
        name = os.path.basename(d)
        size = run(f"du -sh '{d}' 2>/dev/null | cut -f1").strip()
        entry = {"name": name, "size": size, "isLink": os.path.islink(d),
                 "mtime": datetime.fromtimestamp(os.path.getmtime(d), timezone.utc).strftime("%Y-%m-%d")}
        m = re.match(r"(.+?)__(.+)-(\d+)$", name)
        if USE_GH and m:
            entry["pr"] = run(f"gh pr view {m.group(3)} --repo {m.group(1)}/{m.group(2)} --json state,mergedAt "
                              "-q '.state+\" \"+(.mergedAt // \"\")'", timeout=20).strip()
        dirty = run(f"git -C '{d}' status --porcelain 2>/dev/null | wc -l").strip()
        entry["dirtyFiles"] = dirty
        out["dirs"].append(entry)
    for r in sorted(glob.glob(os.path.join(HOME, "goblins", "repos", "*"))):
        out["repos"][os.path.basename(r)] = {
            "worktrees": run(f"git -C '{r}' worktree list 2>/dev/null | wc -l").strip(),
            "localBranches": run(f"git -C '{r}' branch 2>/dev/null | wc -l").strip(),
            "size": run(f"du -sh '{r}' 2>/dev/null | cut -f1").strip(),
        }
    out["goblinRepos"] = run(f"du -sh '{GOBLIN_HOME}/repos' 2>/dev/null | cut -f1").strip()
    out["disk"] = run("df -h ~ | tail -1").strip()
    return out


def install_info():
    gob = run("readlink -f \"$(command -v goblin)\"").strip()
    app = os.path.dirname(os.path.dirname(gob)) if gob else ""
    skill = run("readlink -f ~/.claude*/skills/goblin-rounds 2>/dev/null | sort -u").strip()
    sk_text = ""
    for p in glob.glob(os.path.join(HOME, ".claude*", "skills", "goblin-rounds", "SKILL.md")):
        try:
            sk_text = open(p, encoding="utf-8").read()
            break
        except OSError:
            pass
    return {
        "goblin": run("goblin version").strip(), "app": app,
        "appGit": run(f"git -C '{app}' log -1 --oneline 2>&1; git -C '{app}' status --short 2>&1 | head -10"),
        "skillPath": skill, "skillSha": hashlib.sha256(sk_text.encode()).hexdigest()[:12] if sk_text else None,
        "prWait": run("ls ~/.claude*/skills/babysit-pr/scripts/ 2>&1 | head; "
                      "head -40 \"$(ls ~/.claude*/skills/babysit-pr/scripts/pr-wait 2>/dev/null | head -1)\" 2>/dev/null"),
        "codexVersion": run("codex --version").strip(), "cursorVersion": run("cursor-agent --version").strip(),
        "inboxNotes": {os.path.basename(p): open(p, encoding="utf-8", errors="replace").read()[:4000]
                       for p in glob.glob(os.path.join(HOME, "brain", "inbox", "*goblin*"))},
    }


def main():
    report = {"generatedAt": datetime.now(timezone.utc).isoformat(), "since": SINCE}
    for name, fn in (("install", install_info), ("conductor", conductor_sessions), ("codex", codex_sessions),
                     ("goblin", goblin_state), ("systemd", systemd), ("worktrees", worktrees)):
        try:
            report[name] = fn()
        except Exception as e:  # noqa: BLE001 - one broken source must not hide the others
            report[name] = {"error": f"{type(e).__name__}: {e}"}
    json.dump(report, sys.stdout, separators=(",", ":"), default=lambda o: dict(o) if isinstance(o, Counter) else str(o))
    print()


if __name__ == "__main__":
    main()
