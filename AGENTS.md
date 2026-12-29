# Faltoo Emacs Agent Guide

## Working rules

- Personal-use plugin: support this user's workflow, not broad compatibility.
- Be brief, direct, and critical. Ask when something is unknown; do not assume.
- Make the smallest useful change. Question every new line and preserve existing logic when refactoring.
- Fix root causes, not symptoms. Avoid defensive checks in controlled call paths, fallback scaffolding, tiny helpers, and deep call chains.
- Keep code primary; transcript is history. Do not build a chat-first TUI clone.
- Target Emacs 30.2 with required `posframe`, `magit`, `markdown-mode`, and the system `file` command.
- Read `docs/design-decisions.md` before changing behavior. `README.md` owns installation and keybindings; do not duplicate them here.

## Code map

`faltoo.el` stays at the root and puts `lisp/` and `connectors/` on the load path. `lisp/` is the core; it talks to a CLI only through `faltoo-connector.el` and never requires `connectors/`.

| File | Responsibility |
|---|---|
| `faltoo.el` | Entrypoint, command map, reload |
| `faltoo-core.el` | Workspace state, source context, status, source reload, quit guard |
| `faltoo-connector.el` | The four functions the core uses to talk to a CLI (send, cancel, history, commands); saved workspace settings, e.g. the connector |
| `faltoo-request.el` | Shared request and stream routing |
| `faltoo-chat.el` | Workspace transcripts, history rendering, sub-agent views |
| `faltoo-queue.el` | Editable workspace FIFO and consumption |
| `faltoo-ui.el` | Faces, posframe lifecycle, shared Markdown setup, popup building blocks, input popup, streaming |
| `faltoo-session.el` | `C-c /` menu of the connector's commands, `C-c f b` connector choice, the shared picker |
| `connectors/faltoo-claude.el` | Claude connector over `claude -p` stream-json: process, turns, history, sessions, commands, sub-agents |
| `connectors/faltoo-agy.el` | Antigravity connector over ACP (`agy acp`): process, prompts, replayed history, sessions, commands |
| `faltoo-prompts.el` | Saved prompts, file references, image paste |
| `faltoo-ask.el` | Ask and last-response popups |
| `faltoo-comments.el` | Pending comments, overlays, navigation, batch prompts |
| `faltoo-review.el` | Generated full-file review, Magit integration, navigation |

Shared UI belongs in UI; shared stream behavior belongs in request. Do not duplicate these in individual popups.

## Invariants

- Workspace is Git root or current folder; generic chat has its own fixed directory. Popups retain the originating workspace.
- Requests, queues, and pending comments are workspace-scoped. Source/review comments share canonical file identity and survive stopping review.
- Ask rebuilds from the current full-line selection. Last-response follow-up drafts survive close/reopen.
- Review buffers are generated and read-only; they do not promise real-file LSP parity. Xref delegates to the source buffer. Source buffers remain editable.
- Git colors affect backgrounds only; selection, syntax, and comments stay visible.
- Review owns hidden Magit diff buffers; rendering and staging share their sections. Kill backing buffers with their review.
- Git actions rebuild review state from the index/worktree. Never toggle staged flags or apply stored zero-context patches. Magit hunks use three context lines.
- Review refresh is explicit or follows Git actions, not assistant completion. Completion reloads only unmodified source buffers in that workspace.
- Queue text is its storage. Consumption appends user turns; finalizing comments clears their objects/overlays. Opening the queue does not pause it.
- Reload must not stop running CLI processes.
- Let Markdown mode fontify normally. Do not force synchronous fontification or move the reader while appending streams.
- Never auto-stage assistant edits.

## Verification

First write a failing, descriptive BDD-style ERT test, then fix. Prefer parameterized behavior cases and remove redundant tests after green. Run a short real Emacs check; mocks alone missed UI and Git bugs.

| Test | Purpose |
|---|---|
| `test/faltoo-test-helper.el` | Shared setup and fixtures; every spec file requires it |
| `test/faltoo-<module>-test.el` | Behavior specs for `core`, `chat`, `request` (with queue), `ui`, `ask`, `comments`, `session` (with prompts and connector choice) |
| `test/faltoo-review-test.el` | Review buffers on synthetic diffs |
| `test/faltoo-review-git-test.el` | Review on a real Git index/worktree |
| `test/faltoo-claude-test.el` | Claude connector: stream turns, history, sessions, commands |
| `test/faltoo-agy-test.el` | Antigravity connector against a stand-in agy |
| `test/faltoo-performance-test.el` | Time budgets, and counts of coloring passes and Git commands; needs `web-mode` |
| `test/byte-compile-smoke.el` | Byte compilation |

All specs run on the installed `posframe`, `magit`, and `markdown-mode`, one Emacs per file. A new spec goes in the file of the module it specifies.

Run the commands in README's Testing section before committing. For review changes, check full-file context, inline deletions, source/comment mapping, stage/unstage, refresh, navigation, and buffer cleanup. For performance, count the work as well as timing it, with coloring on (`faltoo-perf--color`): batch Emacs turns it off, which hides its cost. The specs cannot see slowness from the user's own packages; `dev/faltoo-profile.el` profiles one command in the real session. `dev/faltoo-visual-test.el` supports opt-in local visual testing; do not change regular init for test scaffolding.

## Commits

- Keep commits focused. Preserve unrelated user edits, including the test comment at the end of `faltoo.el`.
- Run configured pre-commit hooks only on changed files; report any hook-driven edits.
- Compare the title with the complete staged diff: cover all major user-visible changes.
- The title says what changed; the body explains why (bug cause or refactor benefit). Prefer bullets, wrapped at 72 columns.
- Use a heredoc or `git commit -F` for multiline messages, never literal `\n` in `-m` strings.
