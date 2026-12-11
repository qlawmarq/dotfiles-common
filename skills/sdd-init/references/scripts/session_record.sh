#!/bin/bash
# Session record for the change review (docs/settings/rules/decision-records.md §Change Control). The harness-specific
# readers: Claude Code (~/.claude/projects/<path, non-alphanumerics as ->/*.jsonl), Gemini CLI
# (~/.gemini/tmp/<sha256 of path>/chats/*.json) and Codex (${CODEX_HOME:-~/.codex}/*sessions/**/rollout-*.jsonl, by its
# session_meta cwd and completed message items in paginated history) transcripts of the git top and the current directory.
# Claude Code AskUserQuestion and Gemini CLI ask_user are recorded as AGENT turns and their answers as USER turns.
# Codex structured question exchanges have no dedicated reader. Generic — do not edit.
#
#   session_record.sh dump                      # USER and AGENT turns in time order, each under `===== USER|AGENT <timestamp> <session>`;
#                                               #   no record → stderr `no session record: <reason>`, exit 3
#   session_record.sh verify <record> <quotes>  # quotes: report B of docs/settings/templates/decisions/change-review.md (DOC: as
#                                               #   committed); prints each quote not found; exit code = their count (at most 255)
set -u
case "${1:-}" in dump|verify) ;; -h|--help) awk 'NR == 1 { next } !/^#/ { exit } { print }' "$0"; exit 0 ;; *) awk 'NR == 1 { next } !/^#/ { exit } { print }' "$0" >&2; exit 1 ;; esac
command -v python3 >/dev/null 2>&1 || { echo "no session record: python3 not found" >&2; exit 3; }
exec python3 -I - "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" "$PWD" "$@" <<'PY'
import glob, hashlib, json, os, re, subprocess, sys
from datetime import datetime, timezone

top, cwd, cmd, args = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
SKIP = ("<task-notification", "<local-command", "[Request interrupted", "This session is being continued")
CMD_ARGS = re.compile(r"<command-args>(.*?)</command-args>", re.S)
CODEX_ROLLOUT = re.compile(r"rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-([^_]+)(?:_[^_]+)?\.jsonl")

def ts(s):
    d = datetime.fromisoformat(s.strip().replace("Z", "+00:00"))
    return (d if d.tzinfo else d.replace(tzinfo=timezone.utc)).astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

def text(content):
    if isinstance(content, str): return content
    if isinstance(content, list):  # Claude Code keeps only `text` blocks (tool results are not turns; claude() adds the question tool's answer)
        return "\n".join(b["text"] for b in content if isinstance(b, dict) and isinstance(b.get("text"), str) and b.get("type", "text") == "text")
    return ""

def load(line):
    try: e = json.loads(line)
    except ValueError: return {}
    return e if isinstance(e, dict) else {}

def asked(args):  # the question tool's input, as the agent's words
    out, qs = [], args.get("questions") if isinstance(args, dict) else None
    for q in qs if isinstance(qs, list) else []:
        if not isinstance(q, dict): continue
        out.append(str(q.get("question", "")))
        opts = q.get("options")
        out.extend((f"- {o.get('label', '')} — {o.get('description', '')}" if o.get("description") else f"- {o.get('label', '')}") if isinstance(o, dict) else f"- {o}" for o in (opts if isinstance(opts, list) else []))
    return "\n".join(out)

def claude(project):
    d = os.path.expanduser("~/.claude/projects/" + re.sub(r"[^A-Za-z0-9]", "-", project))
    questions = set()
    for path in sorted(glob.glob(os.path.join(d, "*.jsonl")), key=os.path.getmtime):  # a resumed copy, written later, names the session
        for e in map(load, open(path, encoding="utf-8", errors="replace")):
            if e.get("type") not in ("user", "assistant") or e.get("isSidechain") or e.get("isMeta"): continue
            content = (e.get("message") or {}).get("content")
            parts = [text(content)]
            for b in content if isinstance(content, list) else []:
                if not isinstance(b, dict): continue
                if e["type"] == "assistant" and b.get("type") == "tool_use" and b.get("name") == "AskUserQuestion" and isinstance(b.get("id"), str):
                    questions.add(b["id"]); parts.append(asked(b.get("input")))
                elif e["type"] == "user" and b.get("type") == "tool_result" and b.get("tool_use_id") in questions:
                    r = b.get("content"); r = r if isinstance(r, str) else text(r)
                    if r.startswith("Your questions have been answered"): parts.append(r)  # a rejected question has no answer
            t = "\n".join(p for p in parts if p)
            if t.lstrip().startswith(("<command-name>", "<command-message>")): t = "\n".join(a.strip() for a in CMD_ARGS.findall(t))
            if e.get("timestamp") and t.strip() and not t.lstrip().startswith(SKIP):
                yield ts(e["timestamp"]), "USER" if e["type"] == "user" else "AGENT", t, e.get("uuid"), path

def gemini(project):
    d = os.path.expanduser("~/.gemini/tmp/" + hashlib.sha256(project.encode()).hexdigest() + "/chats")
    for path in glob.glob(os.path.join(d, "*.json")):
        try: messages = json.load(open(path, encoding="utf-8")).get("messages") or []
        except (OSError, ValueError, AttributeError): continue
        for m in messages:
            if not isinstance(m, dict) or m.get("type") not in ("user", "gemini") or not m.get("timestamp"): continue
            # an @file reference inlines the file into `content`; `displayContent` is what the user typed
            t = text(m.get("displayContent") or m.get("content")) if m["type"] == "user" else text(m.get("content"))
            if t.strip(): yield ts(m["timestamp"]), "USER" if m["type"] == "user" else "AGENT", t, m.get("id"), path
            for c in (m.get("toolCalls") or []) if m["type"] == "gemini" else []:
                if not isinstance(c, dict) or c.get("name") != "ask_user" or not isinstance(c.get("id"), str): continue
                when = c.get("timestamp") if isinstance(c.get("timestamp"), str) else m["timestamp"]
                if asked(c.get("args")).strip(): yield ts(when), "AGENT", asked(c.get("args")), c["id"] + ":q", path
                for r in c.get("result") if isinstance(c.get("result"), list) else []:
                    fr = r.get("functionResponse") if isinstance(r, dict) else None; resp = fr.get("response") if isinstance(fr, dict) else None
                    out = resp.get("output") if isinstance(resp, dict) else None
                    if isinstance(out, str) and out.strip(): yield ts(when), "USER", f"Answered: {out}", c["id"] + ":a", path

def no_record(reason):
    print(f"no session record: {reason}", file=sys.stderr)
    sys.exit(3)

def codex_turn(e, thread, path):
    p = e["payload"]
    if e.get("type") != "event_msg" or p.get("type") != "item_completed":
        return
    item = p.get("item")
    if not isinstance(item, dict):
        return
    kind, content = item.get("type"), item.get("content")
    if kind not in ("UserMessage", "AgentMessage") or not isinstance(content, list):
        return
    display = item.get("display")
    if isinstance(display, dict) and display.get("mode") in ("hide", "block"):
        return
    who, block_type = ("USER", "text") if kind == "UserMessage" else ("AGENT", "Text")
    body = "".join(
        block["text"] for block in content
        if isinstance(block, dict) and block.get("type") == block_type and isinstance(block.get("text"), str)
    )
    if not body.strip() or not isinstance(e.get("timestamp"), str):
        return
    try:
        timestamp = ts(e["timestamp"])
    except ValueError:
        return
    item_id = item.get("id")
    key = ("codex", thread or path, item_id) if isinstance(item_id, str) and item_id else None
    return timestamp, who, body, key, path

def codex(projects):
    # The session ID stays at the root when a shell command runs in a child thread.
    running = os.environ.get("CODEX_SESSION_ID") or os.environ.get("CODEX_THREAD_ID")
    found_file = found_parent = found_turn = False
    home = os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex")
    for path in glob.iglob(os.path.join(home, "*sessions", "**", "rollout-*.jsonl"), recursive=True):
        name = CODEX_ROLLOUT.fullmatch(os.path.basename(path))
        file_thread = name[1] if name else None
        if running and file_thread == running: found_file = True
        try:
            with open(path, encoding="utf-8", errors="replace") as record:
                rows = (e for e in map(load, record) if isinstance(e.get("payload"), dict))
                meta = next((e["payload"] for e in rows if e.get("type") == "session_meta"), {})
                thread = meta["id"] if isinstance(meta.get("id"), str) else file_thread
                current = bool(running) and thread == running
                if current: found_file = True
                source, start_dir = meta.get("source"), meta.get("cwd")
                if not isinstance(start_dir, str) or os.path.abspath(start_dir) not in projects:
                    continue
                if isinstance(source, dict) and {"subagent", "internal"}.intersection(source):
                    continue
                if source in ("subagent", "internal") or meta.get("thread_source") in (
                    "subagent", "guardian_review", "memory_consolidation"
                ):
                    continue
                if current: found_parent = True
                # Raw response messages can repeat a turn and include model-only context.
                for e in rows:
                    turn = codex_turn(e, thread, path)
                    if turn is not None:
                        if current: found_turn = True
                        yield turn
        except OSError:
            continue
    if running and not found_turn:
        if not found_file: no_record("Codex session file not found")
        if not found_parent: no_record("no readable parent Codex session file for this project")
        no_record("Codex session file has no extractable turns")

PROJECTS = list(dict.fromkeys(os.path.abspath(p) for p in (top, cwd)))

def turns():
    out = {}
    streams = [reader(project) for project in PROJECTS for reader in (claude, gemini)]
    for stream in [*streams, codex(PROJECTS)]:
        for t, who, body, key, path in stream:
            k = key or (t, who, body)
            out[k] = t, who, body, os.path.splitext(os.path.basename(path))[0]
    return sorted(out.values(), key=lambda x: x[0])

def norm(s): return re.sub(r"[\s*`]+", "", s)

if cmd == "dump":
    rows = turns()
    claude_id = os.environ.get("CLAUDE_CODE_SESSION_ID")
    if claude_id and not any(claude_id in r[3] for r in rows):
        no_record("no turn of the running session (CLAUDE_CODE_SESSION_ID) — started elsewhere, or the transcripts moved or changed format")
    if not rows: no_record(f"no Claude Code, Gemini CLI or Codex transcript for {' or '.join(PROJECTS)}")
    for t, who, body, sess in rows: sys.stdout.write(f"\n===== {who} {t} {sess}\n{body}\n")
    sys.exit(0)

if len(args) != 2: print("verify needs <record> <quotes>", file=sys.stderr); sys.exit(1)
bodies, cur = {}, None
for line in open(args[0], encoding="utf-8"):
    m = re.match(r"^===== (USER|AGENT) (\S+)(?: \S+)?$", line.rstrip("\n"))
    if m: cur = (m.group(1), m.group(2)); bodies.setdefault(cur, "")
    elif cur: bodies[cur] += line
missing = 0
for raw in open(args[1], encoding="utf-8"):
    f = raw.rstrip("\n").split("\t", 3)
    if not raw.strip(): continue
    if len(f) != 4: hay = None
    elif f[1] == "DOC": hay = subprocess.run(["git", "-C", top, "show", f"HEAD:{f[2]}"], capture_output=True, text=True).stdout or None
    else:
        try: hay = bodies.get((f[1], ts(f[2])))
        except ValueError: hay = None
    pieces = [norm(p) for p in f[3].split("…")] if len(f) == 4 else []
    pos, ok = 0, hay is not None and any(pieces)
    for piece in pieces:
        j = norm(hay).find(piece, pos) if ok and piece else (pos if ok else -1)
        ok = j >= 0; pos = j + len(piece) if ok else pos
    if not ok: missing += 1; print(f"not found: {raw.rstrip()}")
sys.exit(min(missing, 255))
PY
