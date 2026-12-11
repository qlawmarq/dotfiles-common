import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "references/scripts/session_record.sh"
THREAD = "11111111-1111-4111-8111-111111111111"
OTHER_THREAD = "22222222-2222-4222-8222-222222222222"
USER_TIME = "2026-12-11T01:00:01Z"
AGENT_TIME = "2026-12-11T01:00:02Z"


def row(kind, timestamp=USER_TIME, **payload):
    return {"type": kind, "timestamp": timestamp, "payload": payload}


def completed(kind, item_id, content, timestamp=USER_TIME, **fields):
    return row("event_msg", timestamp, type="item_completed", item={
        "type": kind, "id": item_id, "content": content, **fields,
    })


class SessionRecordTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.project = self.home / "project"
        self.project.mkdir()
        self.codex_home = self.home / "codex"
        self.sessions = self.codex_home / "sessions/2026/12/11"
        self.sessions.mkdir(parents=True)
        self.env = {"HOME": str(self.home), "PATH": os.environ["PATH"],
                    "CODEX_HOME": str(self.codex_home), "CODEX_SESSION_ID": THREAD}

    def rollout(self, *entries, thread=THREAD, rollout_id=None, **meta):
        suffix = thread if rollout_id is None else f"{thread}_{rollout_id}"
        path = self.sessions / f"rollout-2026-12-11T10-00-00-{suffix}.jsonl"
        metadata = {"id": thread, "cwd": str(self.project), "source": "vscode",
                    "history_mode": "paginated", **meta}
        with path.open("w", encoding="utf-8") as f:
            for entry in (row("session_meta", **metadata), *entries):
                f.write(json.dumps(entry) + "\n")
        return path

    def run_script(self, *args):
        return subprocess.run(
            ["bash", str(SCRIPT), *args], cwd=self.project, env=self.env,
            capture_output=True, text=True,
        )

    def test_dump_and_verify_modern_turns_without_duplicate_or_private_text(self):
        self.env["CODEX_THREAD_ID"] = OTHER_THREAD
        agent = completed("AgentMessage", "agent", [{"type": "Text", "text": "Public answer"}],
                          AGENT_TIME, phase="final_answer")
        self.rollout(
            row("response_item", type="message", role="user", content=[
                {"type": "input_text", "text": "<environment_context>Internal input</environment_context>"},
            ]),
            row("response_item", type="message", role="user", content=[
                {"type": "input_text", "text": "User message"},
            ]),
            completed("UserMessage", "user", [{"type": "text", "text": "User "},
                                              {"type": "image", "image": "image-ref"},
                                              {"type": "text", "text": "message"}]),
            row("event_msg", type="user_message", message="User message"),
            completed("Reasoning", "reasoning", [{"type": "Text", "text": "Private reasoning"}]),
            completed("HookPrompt", "hook", [{"type": "text", "text": "Hook input"}]),
            completed("CommandExecution", "command", [{"type": "Text", "text": "Tool output"}]),
            completed("AgentMessage", "blocked", [{"type": "Text", "text": "Blocked answer"}],
                      display={"mode": "block"}),
            row("response_item", AGENT_TIME, type="message", role="assistant", content=[
                {"type": "output_text", "text": "Public answer"},
            ]),
            agent,
            agent,
        )
        self.rollout(completed("UserMessage", "child", [{"type": "text", "text": "Child input"}]),
                     thread=OTHER_THREAD, source={"subagent": {"thread_spawn": {}}})
        result = self.run_script("dump")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual([line for line in result.stdout.splitlines() if line and not line.startswith("===== ")],
                         ["User message", "Public answer"])

        record, quotes = self.home / "record.txt", self.home / "quotes.tsv"
        record.write_text(result.stdout, encoding="utf-8")
        quotes.write_text(f"user\tUSER\t{USER_TIME}\tUser message\n"
                          f"agent\tAGENT\t{AGENT_TIME}\tPublic answer\n", encoding="utf-8")
        checked = self.run_script("verify", str(record), str(quotes))
        self.assertEqual((checked.returncode, checked.stdout, checked.stderr), (0, "", ""))

    def test_thread_id_fallback_and_filename_with_distinct_rollout_id(self):
        self.env.pop("CODEX_SESSION_ID")
        self.env["CODEX_THREAD_ID"] = THREAD
        self.rollout(completed("UserMessage", "user", [{"type": "text", "text": "Current message"}]),
                     rollout_id=OTHER_THREAD)
        result = self.run_script("dump")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Current message", result.stdout)

    def test_noncurrent_turn_does_not_mask_missing_current_file(self):
        self.rollout(completed("UserMessage", "other", [{"type": "text", "text": "Other message"}]),
                     thread=OTHER_THREAD, rollout_id=THREAD)
        self.assert_no_record("Codex session file not found")

    def test_file_with_only_raw_messages_reports_no_extractable_turn(self):
        self.rollout(row("response_item", type="message", role="user", content=[
            {"type": "input_text", "text": "Raw input"},
        ]))
        self.assert_no_record("Codex session file has no extractable turns")

    def test_file_from_another_project_is_reported_separately(self):
        self.rollout(completed("UserMessage", "user", [{"type": "text", "text": "Other project"}]),
                     cwd=str(self.home / "other"))
        self.assert_no_record("no readable parent Codex session file for this project")

    def test_claude_and_gemini_turns_still_work(self):
        self.env.pop("CODEX_SESSION_ID")
        self.env["CLAUDE_CODE_SESSION_ID"] = "claude-session"
        claude = self.home / ".claude/projects" / re.sub(r"[^A-Za-z0-9]", "-", str(self.project))
        claude.mkdir(parents=True)
        (claude / "claude-session.jsonl").write_text(json.dumps({
            "type": "user", "timestamp": USER_TIME, "message": {"content": "Claude input"},
        }) + "\n", encoding="utf-8")
        project_hash = hashlib.sha256(os.fsencode(self.project)).hexdigest()
        gemini = self.home / ".gemini/tmp" / project_hash / "chats"
        gemini.mkdir(parents=True)
        (gemini / "gemini-session.json").write_text(json.dumps({"messages": [
            {"type": "gemini", "timestamp": AGENT_TIME, "content": "Gemini answer"},
        ]}), encoding="utf-8")
        result = self.run_script("dump")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"===== USER {USER_TIME} claude-session\nClaude input", result.stdout)
        self.assertIn(f"===== AGENT {AGENT_TIME} gemini-session\nGemini answer", result.stdout)

    def assert_no_record(self, reason):
        result = self.run_script("dump")
        self.assertEqual((result.returncode, result.stdout), (3, ""))
        self.assertIn(reason, result.stderr)
        self.assertNotIn(THREAD, result.stderr)


if __name__ == "__main__":
    unittest.main()
