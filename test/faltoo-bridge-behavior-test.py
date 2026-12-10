#!/usr/bin/env python3
from __future__ import annotations

import asyncio
import importlib.util
import io
import json
import os
import re
from pathlib import Path
import contextlib
from contextlib import redirect_stdout
import sys
import types
import tempfile
import unittest


def emacs_bridge_commands() -> set[str]:
    """Bridge command names the Elisp sends, read from its calls."""
    source = (Path(__file__).resolve().parents[1] / "connectors" / "faltoo-bridge.el").read_text()
    return set(re.findall(r'(?:\(list|faltoo-bridge-call) "([a-z][a-z-]*)"', source))


def load_claude_bridge():
    path = Path(__file__).resolve().parents[1] / "python" / "claude_bridge.py"
    spec = importlib.util.spec_from_file_location("claude_bridge_under_test", path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class BridgeCliBehaviorTest(unittest.TestCase):

    def test_bridge_accepts_every_command_emacs_sends(self):
        """Scenario: The bridge rejects no command Emacs can send it."""
        commands = emacs_bridge_commands()
        self.assertLessEqual({"daemon", "btw", "messages", "status", "list-sessions"}, commands)
        self.assertLessEqual(commands, set(load_claude_bridge().COMMANDS))


def text_delta(text):
    return {
        "type": "stream_event",
        "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": text}},
    }


def text_block_start():
    return {
        "type": "stream_event",
        "event": {"type": "content_block_start", "content_block": {"type": "text"}},
    }


def tool_use(name, tool_input, parent=None):
    return {
        "type": "assistant",
        "parent_tool_use_id": parent,
        "message": {"content": [{"type": "tool_use", "name": name, "input": tool_input}]},
    }


def replay(text):
    return {"type": "user", "isReplay": True, "message": {"role": "user", "content": text}}


SYSTEM_INIT = {"type": "system", "subtype": "init"}


def compact_boundary(trigger, pre, post):
    return {"type": "system", "subtype": "compact_boundary",
            "compact_metadata": {"trigger": trigger, "pre_tokens": pre, "post_tokens": post}}


def usage_reply(prompt_tokens, output_tokens=0):
    """An answer whose request carried PROMPT_TOKENS of context, mostly from the cache."""
    return {"type": "assistant", "message": {
        "usage": {"input_tokens": 2, "cache_creation_input_tokens": 0,
                  "cache_read_input_tokens": prompt_tokens - 2, "output_tokens": output_tokens},
        "content": [{"type": "text", "text": "ok"}]}}
def synthetic(text):
    """A finished message Claude writes itself, without streaming it."""
    return {"type": "assistant", "message": {"model": "<synthetic>", "content": [{"type": "text", "text": text}]}}


RESULT_OK = {"type": "result", "subtype": "success", "is_error": False, "result": "ok"}


class ClaudeBridgeBehaviorTest(unittest.TestCase):

    def run_turns(self, bridge, messages, interrupting=False):
        emitted = []
        bridge._emit_payload = emitted.append
        turns = bridge.ClaudeTurns(Path("/repo"))
        turns.interrupting = interrupting
        for message in messages:
            turns.handle(message)
        return turns, emitted

    def outline(self, emitted):
        """Compact (id, kind) pairs: event type, or the class of stream text."""
        return [(event.get("id"), event.get("classes") or event["type"]) for event in emitted]

    def test_prompted_claude_turn_streams_as_faltoo_events(self):
        """Scenario: A prompt's echo and its turn reach Emacs as prompt, turn, and turn events."""
        bridge = load_claude_bridge()

        # Given Claude echoes a prompt, streams text and a tool, and reports limits.
        turns, emitted = self.run_turns(
            bridge,
            [
                SYSTEM_INIT,
                replay("Fix it"),
                text_block_start(),
                text_delta("Look"),
                text_delta("ing."),
                tool_use("Bash", {"command": "git status", "description": "Show  status"}),
                tool_use("Read", {"file_path": "/x"}, parent="toolu_subagent"),
                text_block_start(),
                text_delta("Done."),
                {
                    "type": "rate_limit_event",
                    "rate_limit_info": {
                        "unifiedWindows": {
                            "five_hour": {"utilization": 0.08},
                            "seven_day": {"utilization": 0.04},
                        }
                    },
                },
                RESULT_OK,
            ],
        )

        # Then Emacs shows the echoed prompt, opens one turn, and streams into it,
        # with sub-agent internals hidden.
        self.assertEqual(emitted[0], {"type": "prompt", "text": "Fix it"})
        self.assertEqual(emitted[1], {"type": "turn", "id": "turn-1"})
        self.assertEqual(
            [(event["classes"], event["text"]) for event in emitted[2:-1]],
            [
                ("answer", "Look"),
                ("answer", "ing."),
                ("tool", "Bash: Show status"),
                ("answer", "Done."),
                ("rate-limit", "Remaining limit: 5h = 92%, 7d = 96%"),
                ("done", "Assistant response saved."),
            ],
        )
        self.assertTrue(all(event["id"] == "turn-1" for event in emitted[1:]))
        self.assertEqual(emitted[-1], {"id": "turn-1", "type": "complete", "ok": True})
        self.assertTrue(turns.idle())

    def test_consecutive_text_blocks_are_separated_by_a_paragraph(self):
        """Scenario: Text blocks split by hidden thinking do not run together."""
        bridge = load_claude_bridge()

        _turns, emitted = self.run_turns(
            bridge,
            [replay("Hi"), text_block_start(), text_delta("One."), text_block_start(), text_delta("Two.")],
        )

        self.assertEqual("".join(event.get("text", "") for event in emitted[2:]), "One.\n\nTwo.")

    def test_turn_claude_starts_itself_is_headed_by_its_notification(self):
        """Scenario: Claude answering a finished background task gets a Background Update heading."""
        bridge = load_claude_bridge()

        # Given Claude is idle when a background task notification starts a turn.
        turns, emitted = self.run_turns(
            bridge,
            [
                {
                    "type": "system",
                    "subtype": "task_notification",
                    "summary": 'Background command "Sleep" completed (exit code 0)',
                },
                SYSTEM_INIT,
                text_block_start(),
                text_delta("finished-marker"),
                RESULT_OK,
            ],
        )

        # Then the notification heads the turn instead of a prompt.
        self.assertEqual(
            emitted[0],
            {
                "type": "notification",
                "text": "# Background update\n\nsource: Claude Code\n\n## message\n"
                'Background command "Sleep" completed (exit code 0)',
            },
        )
        self.assertEqual(
            self.outline(emitted[1:]),
            [("turn-1", "turn"), ("turn-1", "answer"), ("turn-1", "done"), ("turn-1", "complete")],
        )
        self.assertTrue(turns.idle())

    def test_notification_folded_into_a_running_turn_stays_inline(self):
        """Scenario: A background task finishing mid-turn is a line inside that turn."""
        bridge = load_claude_bridge()

        # Given Claude folds a task notification into the running turn and echoes it.
        _turns, emitted = self.run_turns(
            bridge,
            [
                replay("Fix it"),
                tool_use("Bash", {"description": "Wait"}),
                {"type": "system", "subtype": "task_notification", "summary": "Task done"},
                replay("<task-notification>\n<summary>Task done</summary>\n</task-notification>"),
                text_delta("Done."),
                RESULT_OK,
            ],
        )

        # Then the answer stays one turn, with the notification as a status line.
        self.assertEqual(
            self.outline(emitted),
            [
                (None, "prompt"),
                ("turn-1", "turn"),
                ("turn-1", "tool"),
                ("turn-1", "status"),
                ("turn-1", "answer"),
                ("turn-1", "done"),
                ("turn-1", "complete"),
            ],
        )
        self.assertEqual(emitted[3]["text"], "Task done")

    def test_prompt_folded_into_a_running_turn_starts_the_next_turn(self):
        """Scenario: A prompt Claude takes mid-turn ends that turn and starts its own."""
        bridge = load_claude_bridge()

        # Given Emacs sent a prompt while Claude's background turn was using tools.
        _turns, emitted = self.run_turns(
            bridge,
            [
                SYSTEM_INIT,
                tool_use("Bash", {"description": "Read output"}),
                replay("Question"),
                text_delta("Answer."),
                RESULT_OK,
            ],
        )

        # Then the transcript shows the prompt where Claude took it.
        self.assertEqual(
            self.outline(emitted),
            [
                (None, "notification"),
                ("turn-1", "turn"),
                ("turn-1", "tool"),
                ("turn-1", "complete"),
                (None, "prompt"),
                ("turn-2", "turn"),
                ("turn-2", "answer"),
                ("turn-2", "done"),
                ("turn-2", "complete"),
            ],
        )

    def test_daemon_confirms_each_prompt_it_writes_to_claude(self):
        """Scenario: The daemon confirms a sent prompt after writing it."""
        bridge = load_claude_bridge()
        emitted, written = [], []
        bridge._emit_payload = emitted.append

        async def send(text):
            daemon = bridge.ClaudeDaemon(Path("/repo"), "claude", 60)
            daemon.child = types.SimpleNamespace(
                stdin=types.SimpleNamespace(write=lambda data: written.append(json.loads(data)))
            )
            await daemon.request({"command": "append-message", "payload": {"text": text}})
            daemon.idle_timer.cancel()
            return daemon.turns.command

        # A typed slash command is remembered: Claude will not echo it.
        self.assertIsNone(asyncio.run(send("Hi")))
        self.assertEqual(asyncio.run(send("/code-review low")), "/code-review low")
        self.assertEqual([message["message"]["content"] for message in written], ["Hi", "/code-review low"])
        self.assertEqual(emitted, [{"type": "submitted"}, {"type": "submitted"}])

    def test_local_command_output_is_a_status_line_not_a_prompt(self):
        """Scenario: Output Claude echoes for a model switch is a status line, idle or mid-turn."""
        bridge = load_claude_bridge()
        output = replay("<local-command-stdout>Set model to `opus (claude-opus-5-5)`</local-command-stdout>")
        for messages in ([output], [replay("Go"), text_delta("Working"), output, RESULT_OK]):
            with self.subTest(mid_turn=len(messages) > 1):
                emitted = []
                bridge._emit_payload = emitted.append
                turns = bridge.ClaudeTurns(Path("/repo"))
                for message in messages:
                    turns.handle(message)

                self.assertIn({"type": "status", "text": "Set model to `opus (claude-opus-5-5)`"}, emitted)
                self.assertEqual(sum(event.get("type") == "prompt" for event in emitted), len(messages) > 1)

    def test_typed_slash_commands_answer_their_prompt_and_end_it(self):
        """Scenario: Commands Claude runs itself answer the sent prompt like any reply."""
        bridge = load_claude_bridge()
        skill_echo = replay("<command-message>debug</command-message>\n"
                            "<command-name>/debug</command-name>\n<command-args>say hi</command-args>")
        cases = (
            # A forked skill: its sub-agent works, then one finished message.
            ("/code-review low",
             [{"type": "system", "subtype": "task_started"}, SYSTEM_INIT,
              tool_use("Bash", {"command": "git diff"}, parent="forked-command-code-review"),
              synthetic("a.py:1 — Division by zero"), RESULT_OK],
             "a.py:1 — Division by zero"),
            # A local command: only the finished message.
            ("/cost", [SYSTEM_INIT, synthetic("Current week: 10% used"), RESULT_OK], "Current week: 10% used"),
            # An inline skill echoes its expansion, then streams.
            ("/debug say hi", [SYSTEM_INIT, skill_echo, text_delta("Hi"), RESULT_OK], "Hi"),
        )
        for command, messages, answer in cases:
            with self.subTest(command=command):
                emitted = []
                bridge._emit_payload = emitted.append
                turns = bridge.ClaudeTurns(Path("/repo"))
                turns.command = command
                for message in messages:
                    turns.handle(message)

                self.assertEqual(
                    [(event.get("classes") or event["type"], event.get("text") if event.get("classes") != "done" else None)
                     for event in emitted],
                    [("prompt", command), ("turn", None), ("answer", answer), ("done", None), ("complete", None)],
                )
                self.assertIsNone(turns.command)
                self.assertTrue(turns.idle())

    def test_api_errors_show_once_as_errors(self):
        """Scenario: Claude's synthetic API-error message is left to its error result."""
        bridge = load_claude_bridge()
        failure = synthetic("There's an issue with the selected model")
        failure["error"] = "model_not_found"

        _turns, emitted = self.run_turns(bridge, [replay("Hi"), failure, {
            "type": "result", "subtype": "success", "is_error": True,
            "result": "There's an issue with the selected model"}])

        self.assertEqual([event.get("classes") or event["type"] for event in emitted],
                         ["prompt", "turn", "error", "complete"])

    def test_steer_shows_inline_where_claude_takes_it(self):
        """Scenario: A steer Claude takes mid-turn is a line in that answer, not a new turn."""
        bridge = load_claude_bridge()
        cases = (
            # Taken mid-turn: one answer with an inline steer line.
            ([replay("Run three"), tool_use("Bash", {"description": "First"}), replay("skip the third"),
              text_delta("Stopping."), RESULT_OK],
             [(None, "prompt"), ("turn-1", "turn"), ("turn-1", "tool"), ("turn-1", "status"),
              ("turn-1", "answer"), ("turn-1", "done"), ("turn-1", "complete")]),
            # Taken after the turn ended: it is simply the next prompt's turn.
            ([replay("Run three"), text_delta("Done."), RESULT_OK, replay("skip the third"),
              text_delta("Nothing left."), RESULT_OK],
             [(None, "prompt"), ("turn-1", "turn"), ("turn-1", "answer"), ("turn-1", "done"), ("turn-1", "complete"),
              (None, "prompt"), ("turn-2", "turn"), ("turn-2", "answer"), ("turn-2", "done"), ("turn-2", "complete")]),
        )

        for messages, expected in cases:
            with self.subTest(expected=expected[-1]):
                emitted = []
                bridge._emit_payload = emitted.append
                turns = bridge.ClaudeTurns(Path("/repo"))
                for message in messages:
                    if message.get("isReplay") and message["message"]["content"] == "skip the third":
                        turns.steer = "skip the third"
                    turns.handle(message)

                self.assertEqual(self.outline(emitted), expected)
                if expected[3][1] == "status":
                    self.assertEqual(emitted[3]["text"], "Steer: skip the third")
                self.assertIsNone(turns.steer)

    def test_daemon_writes_a_steer_without_queueing_it(self):
        """Scenario: A steer goes straight to Claude and is remembered for its echo."""
        bridge = load_claude_bridge()
        emitted, written = [], []
        bridge._emit_payload = emitted.append

        async def steer():
            daemon = bridge.ClaudeDaemon(Path("/repo"), "claude", 60)
            daemon.child = types.SimpleNamespace(
                stdin=types.SimpleNamespace(write=lambda data: written.append(json.loads(data)))
            )
            await daemon.request({"command": "steer", "payload": {"text": "use the helper"}})
            daemon.idle_timer.cancel()
            return daemon.turns.steer

        self.assertEqual(asyncio.run(steer()), "use the helper")
        self.assertEqual(written, [{"type": "user", "message": {"role": "user", "content": "use the helper"}}])
        self.assertEqual(emitted, [])

    def test_btw_asks_a_fork_that_is_never_saved_and_streams_its_answer(self):
        """Scenario: A side question forks the session without persisting and streams like a turn."""
        with tempfile.TemporaryDirectory() as tmpdir:
            bridge, workspace = self.claude_home(tmpdir)
            workspace.mkdir()
            bridge._set_session_id(workspace, "s1")
            bridge._session_path(workspace, "s1").parent.mkdir(parents=True)
            bridge._session_path(workspace, "s1").write_text("")
            argv = Path(tmpdir) / "argv.json"
            fake = Path(tmpdir) / "fake-claude"
            lines = [SYSTEM_INIT, text_block_start(), text_delta("Twelve."), RESULT_OK]
            fake.write_text(
                "#!/usr/bin/env python3\nimport json, sys\n"
                f"json.dump(sys.argv[1:], open({str(argv)!r}, 'w'))\n"
                + "".join(f"print({json.dumps(json.dumps(line))})\n" for line in lines)
            )
            fake.chmod(0o755)
            emitted = []
            bridge._emit_payload = emitted.append

            result = asyncio.run(bridge.btw(workspace, str(fake), "How many words?"))
            args = json.loads(argv.read_text())

        self.assertEqual(result, 0)
        self.assertEqual(args[:5], ["-p", "--resume", "s1", "--fork-session", "--no-session-persistence"])
        # Framed as a side question so the fork answers instead of resuming the task.
        self.assertTrue(args[-1].startswith("This is a side question"))
        self.assertIn("Don't continue or resume any task", args[-1])
        self.assertTrue(args[-1].endswith("\n\nHow many words?"))
        self.assertEqual(
            [(event.get("classes") or event["type"], event.get("text")) for event in emitted],
            [("turn", None), ("answer", "Twelve."), ("done", "Assistant response saved."), ("complete", None)],
        )

    def test_context_warnings_fire_once_per_level_until_a_compaction(self):
        """Scenario: Long contexts warn once at each level, and again only after compacting."""
        bridge = load_claude_bridge()
        emitted = []
        bridge._emit_payload = emitted.append
        turns = bridge.ClaudeTurns(Path("/repo"), context_warnings=[500_000, 750_000])

        def turn(prompt_tokens, before=()):
            start = len(emitted)
            for message in [replay("go"), *before, text_delta("ok"), usage_reply(prompt_tokens, 1_000), RESULT_OK]:
                turns.handle(message)
            return [event["text"] for event in emitted[start:] if event.get("classes") == "status"]

        self.assertEqual(turn(400_000), [])
        self.assertEqual(turn(520_000), ["Context is 521k tokens; consider /compact"])
        self.assertEqual(turn(600_000), [])
        self.assertEqual(turn(760_000), ["Context is 761k tokens; consider /compact"])
        self.assertEqual(turn(800_000), [])
        # A compaction resets the levels.
        self.assertEqual(turn(510_000, before=[compact_boundary("auto", 966_000, 30_000)]),
                         ["Context compacted automatically: 966,000 → 30,000 tokens",
                          "Context is 511k tokens; consider /compact"])

    def test_compactions_show_as_answer_lines(self):
        """Scenario: Manual /compact gets its own answer; automatic ones are a line in the turn."""
        bridge = load_claude_bridge()
        cases = (
            # /compact: no echo, a boundary, its summary, a stdout echo, an empty result.
            ("/compact keep the bridge",
             [SYSTEM_INIT, compact_boundary("manual", 18_862, 1_737),
              {"type": "user", "message": {"content": "This session is being continued..."}},
              replay("<local-command-stdout>Compacted </local-command-stdout>"),
              {"type": "result", "subtype": "success", "is_error": False, "result": ""}],
             [("prompt", None), ("turn", None), ("status", "Conversation compacted: 18,862 → 1,737 tokens"),
              ("done", None), ("complete", True)]),
            # /compact failing before any boundary still ends its answer.
            ("/compact",
             [SYSTEM_INIT, {"type": "result", "subtype": "success", "is_error": True, "result": "Not enough messages"}],
             [("prompt", None), ("turn", None), ("error", "Not enough messages"), ("complete", False)]),
            # Automatic: after the prompt's echo, before its answer.
            (None,
             [replay("Reply"), compact_boundary("auto", 126_678, 3_036), text_delta("after"), RESULT_OK],
             [("prompt", None), ("turn", None), ("status", "Context compacted automatically: 126,678 → 3,036 tokens"),
              ("answer", None), ("done", None), ("complete", True)]),
        )

        for command, messages, expected in cases:
            with self.subTest(expected=expected[2]):
                emitted = []
                bridge._emit_payload = emitted.append
                turns = bridge.ClaudeTurns(Path("/repo"))
                turns.command = command
                for message in messages:
                    turns.handle(message)

                self.assertEqual(
                    [(event.get("classes") or event["type"],
                      event.get("ok") if event.get("type") == "complete"
                      else event.get("text") if event.get("classes") in {"status", "error"} else None)
                     for event in emitted],
                    expected,
                )
                self.assertIsNone(turns.command)
                self.assertTrue(turns.idle())

    def test_model_and_effort_switch_live_and_survive_a_restart(self):
        """Scenario: /model and /effort go to the running Claude and its next restart."""
        models = [
            {"value": "opus", "resolvedModel": "claude-opus-5-5", "supportedEffortLevels": ["low", "max"]},
            {"value": "claude-haiku-5-5", "resolvedModel": "claude-haiku-5-5", "disabled": True},
        ]
        replies = {
            "list_models": {"subtype": "success", "response": {"models": models}},
            "get_settings": {"subtype": "success", "response": {"applied": {"model": "claude-opus-5-5", "effort": "low"}}},
            "set_model": {"subtype": "success", "response": {}},
            "apply_flag_settings": {"subtype": "success", "response": {}},
        }
        with tempfile.TemporaryDirectory() as tmpdir:
            bridge, workspace = self.claude_home(tmpdir)
            bridge._set_session_id(workspace, "s1")
            emitted, written, started = [], [], []
            bridge._emit_payload = emitted.append

            async def exec_child(*args, **_kwargs):
                started.append(args)
                return types.SimpleNamespace(stderr=types.SimpleNamespace(read=lambda: asyncio.sleep(0, b"")))

            bridge.asyncio.create_subprocess_exec = exec_child

            async def run():
                daemon = bridge.ClaudeDaemon(workspace, "claude", 60)

                async def no_reader(*_args):
                    pass

                daemon._read = no_reader

                def write(data):
                    request = json.loads(data)
                    written.append(request["request"])
                    reply = {"request_id": request["request_id"], **replies[request["request"]["subtype"]]}
                    asyncio.get_running_loop().call_soon(
                        daemon.handle, {"type": "control_response", "response": reply}
                    )

                daemon.child = types.SimpleNamespace(stdin=types.SimpleNamespace(write=write))
                await daemon.request({"id": "1", "command": "models", "payload": {}})
                await daemon.request({"id": "2", "command": "set-model", "payload": {"value": "opus"}})
                await daemon.request({"id": "3", "command": "set-effort", "payload": {"value": "max"}})
                # A restart, e.g. after idle expiry, keeps the session's choices.
                daemon.child = None
                await daemon._start_child()
                daemon.idle_timer.cancel()

            asyncio.run(run())

        self.assertEqual(
            written,
            [{"subtype": "list_models"}, {"subtype": "get_settings"},
             {"subtype": "set_model", "model": "opus"},
             {"subtype": "apply_flag_settings", "settings": {"effortLevel": "max"}}],
        )
        # Models Claude Code can't use yet are left out.
        self.assertEqual(
            emitted,
            [{"id": "1", "type": "models", "models": models[:1], "model": "claude-opus-5-5", "effort": "low"},
             {"id": "1", "type": "complete", "ok": True},
             {"id": "2", "type": "complete", "ok": True},
             {"id": "3", "type": "complete", "ok": True}],
        )
        self.assertEqual(started[0][-4:], ("--model", "opus", "--effort", "max"))

    def test_failed_claude_turns_report_cancel_or_error(self):
        """Scenario: Interrupted turns read as cancelled; other failures show their error."""
        bridge = load_claude_bridge()
        cases = (
            (True, {"type": "result", "subtype": "error_during_execution", "is_error": True},
             ("status", "Cancelled.")),
            (False, {"type": "result", "subtype": "success", "is_error": True, "result": "Prompt is too long"},
             ("error", "Prompt is too long")),
        )

        for interrupting, result, expected in cases:
            with self.subTest(expected=expected):
                turns, emitted = self.run_turns(
                    bridge, [replay("Hi"), text_delta("Partial"), result], interrupting=interrupting
                )

                self.assertEqual((emitted[-2]["classes"], emitted[-2]["text"]), expected)
                self.assertEqual(emitted[-1], {"id": "turn-1", "type": "complete", "ok": False})
                self.assertFalse(turns.interrupting)

    def test_running_background_tasks_keep_the_daemon_busy(self):
        """Scenario: Idle expiry waits for Claude's background tasks to finish."""
        bridge = load_claude_bridge()

        turns, emitted = self.run_turns(
            bridge,
            [{"type": "system", "subtype": "background_tasks_changed", "tasks": [{"task_id": "b1"}]}],
        )

        self.assertFalse(turns.idle())
        # Emacs uses the count to confirm before stopping the daemon.
        self.assertEqual(emitted, [{"type": "background-tasks", "count": 1}])

    def test_workspace_session_prefers_faltoo_choice_then_latest_claude_session(self):
        """Scenario: Each workspace continues its selected or most recent Claude session."""
        bridge = load_claude_bridge()
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir).resolve()
            workspace = root / "repo"
            bridge.CLAUDE_HOME = root / "claude"
            bridge.STATE_PATH = root / "state.json"
            project = bridge._project_dir(workspace)
            project.mkdir(parents=True)
            self.assertEqual(
                bridge._project_dir(Path("/Users/me/screener_dev/faltoo-emacs")).name,
                "-Users-me-screener-dev-faltoo-emacs",
            )

            # Given no session yet, a new one is created and remembered.
            created = bridge._session_id(workspace)
            self.assertEqual(bridge._session_id(workspace), created)

            # Given Claude sessions exist but Faltoo has no choice, the latest continues.
            bridge.STATE_PATH.unlink()
            (project / "old.jsonl").write_text("")
            (project / "new.jsonl").write_text("")
            os.utime(project / "old.jsonl", (1, 1))
            self.assertEqual(bridge._session_id(workspace), "new")

            # Given Faltoo chose a session, that choice wins.
            bridge._set_session_id(workspace, "old")
            self.assertEqual(bridge._session_id(workspace), "old")

    def test_claude_history_renders_like_the_live_stream(self):
        """Scenario: Reloaded Claude transcripts match live Faltoo rendering."""
        bridge = load_claude_bridge()
        records = [
            {"type": "queue-operation", "content": "Fix it"},
            {"type": "user", "message": {"content": "Fix it"}},
            {"type": "user", "isMeta": True, "message": {"content": "<local-command-caveat>"}},
            {"type": "assistant", "message": {"content": [{"type": "thinking", "thinking": "hmm"}]}},
            {"type": "assistant", "message": {"content": [
                {"type": "tool_use", "name": "Bash", "input": {"command": "ls"}}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "content": "a"}]}},
            {"type": "attachment", "attachment": {"type": "queued_command", "commandMode": "task-notification",
                                                  "prompt": "<task-notification>\n<summary>Folded done</summary>\n</task-notification>"}},
            {"type": "attachment", "attachment": {"type": "total_tokens_reminder"}},
            {"type": "attachment", "attachment": {"type": "queued_command", "commandMode": "prompt",
                                                  "prompt": "skip the tests"}},
            {"type": "system", "subtype": "compact_boundary", "content": "Conversation compacted",
             "compactMetadata": {"trigger": "manual", "preTokens": 18862, "postTokens": 1737}},
            {"type": "user", "isCompactSummary": True, "message": {"content": "This session is being continued..."}},
            {"type": "assistant", "isSidechain": True, "message": {"content": [{"type": "text", "text": "sub"}]}},
            {"type": "assistant", "message": {"content": [{"type": "text", "text": "Fixed.\n"}]}},
            {"type": "user", "message": {"content": "<local-command-stdout>Set model to `opus (claude-opus-5-5)`</local-command-stdout>"}},
            {"type": "user", "message": {"content": [{"type": "text", "text": "[Request interrupted by user]"}]}},
            {"type": "user", "message": {"content": "<command-name>/usage</command-name>\n"
                                                    "            <command-message>usage</command-message>\n"
                                                    "            <command-args></command-args>"}},
            {"type": "system", "subtype": "local_command",
             "content": "<local-command-stdout>Current week: 10% used</local-command-stdout>"},
            {"type": "user", "message": {"content": "<command-message>debug</command-message>\n"
                                                    "<command-name>/debug</command-name>\n<command-args>say hi</command-args>"}},
            {"type": "user", "message": {"content": "Why is <command-name>/x</command-name> stored?"}},
            {"type": "user", "origin": {"kind": "task-notification"}, "message": {
                "content": "<task-notification>\n<summary>Task done</summary>\n</task-notification>"}},
        ]
        with tempfile.TemporaryDirectory() as tmpdir:
            path = Path(tmpdir) / "session.jsonl"
            path.write_text("".join(json.dumps(record) + "\n" for record in records))

            history = bridge._history(path, Path("/repo"))

        self.assertEqual(
            [(item["role"], item["text"]) for item in history],
            [
                ("user", "Fix it"),
                ("tool", "Bash: ls"),
                ("tool", "Folded done"),
                ("tool", "Steer: skip the tests"),
                ("tool", "Conversation compacted: 18,862 → 1,737 tokens"),
                ("assistant", "Fixed."),
                ("tool", "Set model to `opus (claude-opus-5-5)`"),
                ("user", "/usage"),
                ("assistant", "Current week: 10% used"),
                ("user", "/debug say hi"),
                ("user", "Why is <command-name>/x</command-name> stored?"),
                ("user", "# Background update\n\nsource: Claude Code\n\n## message\nTask done"),
            ],
        )

    def test_tool_summaries_show_repo_paths_relative_to_the_workspace(self):
        """Scenario: Tool summaries name repo files by repo path and others in full."""
        bridge = load_claude_bridge()
        cases = (
            ({"name": "Read", "input": {"file_path": "/repo/docs/guide.md"}}, "Read: docs/guide.md"),
            ({"name": "Grep", "input": {"pattern": "defun", "path": "/repo/python"}}, "Grep: defun"),
            ({"name": "Glob", "input": {"path": "/repo/test"}}, "Glob: test"),
            ({"name": "Read", "input": {"file_path": "/tmp/task.output"}}, "Read: /tmp/task.output"),
            ({"name": "Read", "input": {"file_path": "/repository/x.el"}}, "Read: /repository/x.el"),
            ({"name": "TodoWrite", "input": {"todos": []}}, "TodoWrite"),
            # Sub-agents name the model asked for, else their type, whose definition decides.
            ({"name": "Agent", "input": {"description": "Map clients", "subagent_type": "Explore", "model": "sonnet"}},
             "Agent (sonnet): Map clients"),
            ({"name": "Agent", "input": {"description": "Map clients", "subagent_type": "Explore"}},
             "Agent (Explore · default model): Map clients"),
        )

        for block, expected in cases:
            with self.subTest(expected=expected):
                self.assertEqual(bridge._tool_summary(block, Path("/repo")), expected)

    def test_session_commands_reset_resume_name_and_list_claude_sessions(self):
        """Scenario: /reset, /resume, /name, and the resume list use Claude's session files."""
        bridge = load_claude_bridge()

        def record(**fields):
            return json.dumps(fields, separators=(",", ":")) + "\n"

        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir).resolve()
            workspace = root / "repo"
            bridge.CLAUDE_HOME = root / "claude"
            bridge.STATE_PATH = root / "state.json"
            project = bridge._project_dir(workspace)
            project.mkdir(parents=True)

            # Given sessions titled by the user, by Claude, by their prompt, and one empty.
            (project / "named.jsonl").write_text(
                record(type="ai-title", aiTitle="Auto title")
                + record(type="user", message={"content": "First prompt"})
                + record(type="custom-title", customTitle="Old name")
                + record(type="custom-title", customTitle="Chosen\nname")
            )
            (project / "auto.jsonl").write_text(
                record(type="user", isMeta=True, message={"content": "<caveat>"})
                + record(type="user", message={"content": [{"type": "text", "text": "Prompt"}]})
                + record(type="ai-title", aiTitle="Auto title")
            )
            (project / "plain.jsonl").write_text(
                record(type="user", message={"content": "Fix   the\nbridge " + "x" * 80})
            )
            (project / "empty.jsonl").write_text(record(type="custom-title", customTitle="No messages"))
            for age, name in enumerate(("plain", "auto", "named")):
                os.utime(project / f"{name}.jsonl", (age + 1, age + 1))

            def run(command, *args):
                out = io.StringIO()
                with redirect_stdout(out):
                    result = command(workspace, *args)
                self.assertEqual(result, 0)
                return json.loads(out.getvalue())

            # When listing sessions for /resume.
            sessions = run(bridge.sessions_list)["sessions"]

            # Then sessions with messages are listed newest first under their best title,
            # with the modification time kept separate for completion annotations.
            self.assertEqual(
                [(session["id"], session["name"]) for session in sessions],
                [("named", "Chosen name"), ("auto", "Auto title"), ("plain", "Fix the bridge " + "x" * 45)],
            )
            self.assertRegex(sessions[0]["modified"], r"^\d{1,2} [A-Z][a-z]{2} \d\d:\d\d$")

            # When resuming one, naming it, and resetting.
            self.assertEqual(run(bridge.resume_session, "plain")["session_id"], "plain")
            self.assertEqual(bridge._session_id(workspace), "plain")
            run(bridge.name_session, "Bridge fix")
            names = {session["id"]: session["name"] for session in run(bridge.sessions_list)["sessions"]}
            self.assertEqual(names["plain"], "Bridge fix")
            reset = run(bridge.reset_session)["session_id"]

            # Then reset selects a new session, which cannot be named before its first message.
            self.assertNotIn(reset, {"named", "auto", "plain"})
            self.assertEqual(bridge._session_id(workspace), reset)
            with redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
                self.assertEqual(bridge.name_session(workspace, "Too early"), 1)
            self.assertIn("Send a message before naming", err.getvalue())

    def claude_home(self, tmpdir):
        bridge = load_claude_bridge()
        root = Path(tmpdir).resolve()
        bridge.CLAUDE_HOME = root / "claude"
        bridge.STATE_PATH = root / "state.json"
        return bridge, root / "repo"

    def test_status_reports_claude_session_model_and_context(self):
        """Scenario: /status summarizes the current Claude session from its file."""
        with tempfile.TemporaryDirectory() as tmpdir:
            bridge, workspace = self.claude_home(tmpdir)
            bridge._set_session_id(workspace, "s1")
            path = bridge._session_path(workspace, "s1")
            path.parent.mkdir(parents=True)
            usage = {"input_tokens": 2, "cache_read_input_tokens": 1000, "cache_creation_input_tokens": 300, "output_tokens": 50}
            path.write_text("".join(json.dumps(record, separators=(",", ":")) + "\n" for record in [
                {"type": "user", "message": {"content": "Hi"}},
                {"type": "assistant", "message": {"model": "old-model", "usage": {"input_tokens": 1}}},
                {"type": "custom-title", "customTitle": "Status check"},
                {"type": "assistant", "message": {"model": "claude-opus-5-5", "usage": usage}},
                # Written only when a claude process exits, so stale for a live daemon.
                {"type": "cost-state", "totalCostUSD": 4.4721},
            ]))

            out = io.StringIO()
            with redirect_stdout(out):
                result = bridge.session_status(workspace)

        payload = json.loads(out.getvalue())
        self.assertEqual(result, 0)
        self.assertEqual(payload["workspace"], str(workspace))
        self.assertEqual(
            payload["text"],
            "\n".join([
                "Session",
                "• session_id=s1",
                "• name=Status check",
                f"• workspace={workspace}",
                f"• messages_path={path}",
                "Session usage",
                "• model=claude-opus-5-5",
                "• context_tokens=1,302",
                "• last_usage=" + json.dumps(usage),
            ]),
        )

    def test_subagents_list_newest_first_and_render_their_conversation(self):
        """Scenario: A session's sub-agents are listed from Claude's files and render like history."""
        with tempfile.TemporaryDirectory() as tmpdir:
            bridge, workspace = self.claude_home(tmpdir)
            bridge._set_session_id(workspace, "s1")
            agents = bridge._session_path(workspace, "s1").with_suffix("") / "subagents"
            agents.mkdir(parents=True)

            def agent(agent_id, description, age, records):
                (agents / f"agent-{agent_id}.meta.json").write_text(
                    json.dumps({"agentType": "general-purpose", "description": description})
                )
                path = agents / f"agent-{agent_id}.jsonl"
                path.write_text("".join(json.dumps(record) + "\n" for record in records))
                os.utime(path, (age, age))

            # Given two sub-agents, one with a tool call and answer, and an orphan meta file.
            agent("old", "Count entries", 1, [
                {"type": "user", "isSidechain": True, "message": {"content": "Run ls /"}},
                {"type": "assistant", "isSidechain": True, "message": {"model": "claude-haiku-4-5", "content": [
                    {"type": "tool_use", "name": "Read", "input": {"file_path": str(workspace / "a.txt")}}]}},
                {"type": "assistant", "isSidechain": True, "message": {"model": "claude-haiku-4-5", "content": [
                    {"type": "text", "text": "17"}]}},
            ])
            agent("new", "Review diff", 2, [])
            (agents / "agent-gone.meta.json").write_text(json.dumps({"description": "Gone"}))

            def run(command, *args):
                out = io.StringIO()
                with redirect_stdout(out):
                    self.assertEqual(command(workspace, *args), 0)
                return json.loads(out.getvalue())

            listed = run(bridge.subagents)["agents"]
            history = run(bridge.subagent_messages, "old")["messages"]

        # Then they are listed newest first with their type, the model that answered, and time.
        self.assertEqual(
            [(item["id"], item["description"], item["agent_type"], item["model"]) for item in listed],
            [("new", "Review diff", "general-purpose", ""), ("old", "Count entries", "general-purpose", "claude-haiku-4-5")],
        )
        self.assertRegex(listed[0]["modified"], r"^\d{1,2} [A-Z][a-z]{2} \d\d:\d\d$")
        # And a sub-agent's task, tools, and answer render like the transcript.
        self.assertEqual(
            [(item["role"], item["text"]) for item in history],
            [("user", "Run ls /"), ("tool", "Read: a.txt"), ("assistant", "17")],
        )



if __name__ == "__main__":
    unittest.main()
