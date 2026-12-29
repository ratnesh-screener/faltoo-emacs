# Design decisions

Authoritative behavior reference. README covers usage; AGENTS covers code ownership and development rules.

## Direction

Faltoo is a code-first Emacs client for Claude Code, inspired by `faltoo.nvim`. Borrow plain-buffer interaction from gptel, not its provider architecture: Claude Code owns sessions, tools, configuration, and history.

Use normal Emacs buffers, local modes, completion, overlays, and process filters. The global mode installs the command prefix only. Do not wrap the TUI, convert Markdown to Org, or build broad compatibility layers. Target this user's Emacs 30.2 setup with Magit, posframe, and markdown-mode.

## Workspace and transport

- Use the current buffer's Git root; outside Git, inform once and use its folder. Directory selection opens that workspace without first visiting a file.
- A repository can be linked to another workspace's session with `C-c f L`, for work spanning repos. `faltoo-workspace` follows the link, so everything about the session does too: Ask, comments, queue, mode line, transcript, reloads, and file references. Git commands use the file's own Git root. Links are one level deep, one session per repo, and saved as `linked-to` in the linked repo's settings. Paths in prompts are relative to the session's folder (`../other/file.py`), where its CLI runs. Linking refuses a repo with pending comments, since they belong to its own session.
- Generic chat is anchored at `faltoo-generic-chat-directory`, not the current source repo.
- Transcripts and popups retain their workspace in `default-directory`. Running requests, queues, and comments are scoped by workspace.
- The core talks to a CLI only through a connector's four functions in `faltoo-connector.el`: send, cancel, history, and commands. Everything CLI-specific, including sessions, sub-agents, and restart, is a connector command listed by `C-c /`. Claude is the default; `C-c f b` picks a workspace's connector, saved with its other choices in `~/.emacs.d/faltoo/workspaces.eld`.
- The mode line names the workspace's CLI, or the model picked with its `/model`. The connector saves the readable name in the workspace settings when you pick it, and clears it when the session or CLI changes; nothing watches the stream for it.
- Tool lines are one line per call: each connector picks the call's best detail, and `faltoo-connector-tool-line` makes repo paths relative and keeps it to one line of 200 characters.
- Cancellation affects only the current workspace; other workspaces continue independently. `C-c f R` runs the connector's `/restart`; Claude's stops the workspace's `claude` so the next prompt starts a fresh one.

## Claude Code core

- The Claude connector (`connectors/faltoo-claude.el`) reads Claude's stream itself; the core only sees answer events and the turns it opens for Claude. Do not scrape the TUI: drive `claude -p` with stream-json input and output.
- One long-lived `claude` process per workspace. Background tasks live inside it, so cancel sends a stream-json interrupt instead of killing it, and idle expiry waits for running background tasks. Background updates come from Claude itself.
- Claude workspaces are stream-shaped: the connector follows Claude's turns without tracking requests. Emacs keeps its editable queue but has one prompt in flight, sent when no turn is open. Submitting shows the `User` block and opens the answering section; the turn after Claude echoes that prompt streams into it, its popup, and its callback. A turn Claude starts before that echo also streams into the open section (rare; accepted). Otherwise each turn opens one Assistant section. A turn starting without a prompt echo was started by Claude, e.g. after a background task finished, and is headed by a `Background Update`. A notification folded into a running turn is an inline line, live and in history; a prompt taken mid-turn ends that turn. If `claude` exits with a prompt in flight, its error shows and the prompt returns to the paused queue.
- Claude's session files are canonical history. The connector remembers the selected session per workspace and otherwise continues Claude's most recent session for that directory. Runs use `bypassPermissions` until Emacs has a permission prompt.
- `/reset`, `/resume`, and `/name` work on Claude's files: names are appended `custom-title` records, so Emacs and the CLI's `/resume` share them. Labels prefer the custom title, then Claude's AI title, then the first prompt. A session cannot be named before its first message because Claude can neither resume nor reuse an id whose file has no conversation. `/status` shows the session, model, context size, and last usage from the session file; it omits cost because Claude writes it only when a process exits.
- `/reset` and `/resume` stop the workspace's `claude` so the next message starts the selected session. When background tasks are running, stopping asks first; declining changes nothing.
- `C-c p` lists the files in `faltoo-prompts-directory`, named by file. Saved prompts belong to no CLI, so they live in Emacs's directory, not `~/.claude/commands`.
- Tool summaries show repo files relative to the workspace and other paths in full.
- The connector tracks context from each response's usage and, at the end of a turn, warns once per level in `faltoo-claude-context-warnings`; a compaction resets the levels. Claude's own auto-compaction (about 967k on 1M models) stays on as the safety net; headless mode does auto-compact.
- `/compact` runs only when idle, as a request through the shared Claude submit path, sent as the typed slash command `/compact focus` like any other. Claude neither echoes it nor answers in text, so the connector opens its turn at the `compact_boundary` (or a failed result) and shows `Conversation compacted: before → after tokens`; automatic compactions are the same line inside a turn. History stays as Claude stores it: the compaction marker as a line, the `/compact` command as its stored record, its `Compacted` stdout as a quoted line, and the long summary hidden.
- `/steer` bypasses the queue: the connector writes it at once, and Claude takes it at its next step. The connector shows its mid-turn echo as an inline `Steer:` line instead of ending the turn (Claude stores it as a `queued_command` prompt attachment, rendered the same in history); taken after the turn ended, it is an ordinary next turn.
- `/btw` runs a one-shot `claude -p --resume --fork-session --no-session-persistence`, so the side answer sees the saved session but is never written back. The fork gets the question as its next message, so the connector frames it as a side question (answer in one reply; don't resume tasks, use tools, or start sub-agents); unframed, a fork resumed unfinished work. The native `/btw` is interactive-only, and blocking tools would change the cached prompt; it re-reads the context from Claude's prompt cache, keeping it cheap while the cache is warm. Its reusable buffer is shown without focus, and a newer question replaces it and ignores older streams.
- Sub-agents are inspected from Claude's saved `subagents/agent-*.jsonl` files, not the live stream: `C-c f A` opens the one on a transcript `Agent:` line or one picked by description, rendered like history in a read-only buffer that `g` re-reads while it runs. The transcript itself shows only the `Agent:` line and the outcome.

## Queue

One editable Markdown buffer per workspace stores page-separated entries. Manual prompts and finalized comment batches both use it; there is no parallel text queue model.

Opening it does not pause it. An explicit command pauses consumption; resume starts FIFO consumption when idle. Each consumed entry leaves the queue, enters the transcript, and starts one request. Successful completion starts the next entry; cancellation or failure pauses the queue. Sending from the transcript resumes it, so a prompt typed after a cancel goes out instead of waiting unseen.

## Ask and comments

- Ask accepts only the current line or region, expanded to full lines. Include both endpoint lines even when point/mark is at the start of a line. Infer fenced-code language from the source mode. Review snippets prefix additions/deletions with `+`/`-`.
- Ask and comments work in source, review, and transcript buffers. Transcript excerpts use `Your response`, not filename/range boilerplate.
- Popups are centered, focusable, editable, padded, and bordered. Closing returns focus to the prior window. No plain `q` binding in editable buffers. Submission deactivates the source selection.
- `/model` and `/effort` are control requests to the running process (`list_models` and `get_settings` to list, `set_model` and `apply_flag_settings` to switch), so they work mid-turn and need no restart. Claude restores a resumed session's model but not its effort, so the connector records both for the workspace's session in `workspaces.eld`, beside the session itself, and passes them as `--model`/`--effort` when it restarts it. Switching sessions forgets them, so a new or resumed session starts with Claude's defaults. Claude echoes and stores a model switch as a `<local-command-stdout>` user record; live and in history the connector shows any such record as a quoted `>` line (inside the open answer, or after the last one), never as a user turn.
- Short command inputs (`/steer`, `/btw`, `/compact`) use one shared input popup, `faltoo-popup-read`, instead of the minibuffer: it keeps the workspace, refuses empty text unless the caller allows it, and hands the trimmed text to a callback. A steer submitted after its answer finished goes in as the next prompt.
- Ask always rebuilds context on invocation. Its answer streams in the popup and transcript. Follow-ups in that popup retain code context.
- Last-response popups preserve follow-up drafts across close/reopen and send follow-ups as plain chat prompts.
- Comments support line/range/file targets. Source and review buffers share workspace/canonical-path identity. Pending lines have overlays, not diagnostic/fringe markers.
- Reopening an existing comment edits it. Saving empty text or deleting at point removes the comment and its highlight.
- Submit comments in creation order. Finalization builds one queue entry and clears pending comments/overlays immediately; subsequent edits belong to the queue text.
- Batched comment answers stream to the transcript and mode-line, not a popup. Stopping review preserves pending comments.

## Transcript and rendering

Per-workspace `*Faltoo: repo-name*` buffers and generic `*Faltoo Chat*` are editable history views with a final user prompt. Sending uses that prompt, not arbitrary buffer edits. The core's persisted history remains canonical; refreshing restores it. Load recent user turns first; load-more doubles the count or accepts an exact numeric prefix.

Use shared Markdown styling in transcript and popups: hidden markup and native code fontification. Let font-lock do its work; no synchronous whole-buffer fontification. Batch stream writes and do not force point or scroll to the bottom during append/completion. Claude writes Markdown tables unpadded, so the transcript aligns them with markdown-mode's own `markdown-table-align` once an answer finishes and when history renders, never mid-stream; tables in code blocks stay as written.

Changed review rows quoted by Ask or a comment show review's green and red backgrounds under their syntax colors. A font-lock rule finds these blocks by the heading Faltoo writes above them (`Code:`, or ``About `file` lines``), so the prompt carries no marker and reloaded history looks the same. Unchanged quoted lines that start with `-`, as in YAML lists, also show red.

Keep one assistant section per response, labeled `answering` while active. Loaded history should match live rendering; reasoning summaries stay hidden. User/assistant headings share the same line background but distinct text colors; background updates have their own heading color.

Tool summaries are consecutive blockquote lines, without individual headings. Separate prose from tool groups with blank lines.

Horizontal rules separate turns. Completed answers append elapsed time and Claude's streamed 5h/7d rate limits to a quoted footer; they do not require another LLM call. Errors appear in the transcript.

Completion reloads only unmodified source buffers in that workspace. Leave unsaved edits to Emacs conflict handling. Do not refresh generated reviews automatically.

## Review

Review opens unstaged files one at a time in cached, generated read-only buffers. Keep the source major mode and full worktree context; insert removed rows inline and include already staged hunks. Generated buffers do not promise real-file LSP support. Xref is the exception: a buffer-local backend asks the source buffer's own backend at the same worktree line and column, so `M-.`/`M-?` work and `M-,` returns to review. Deleted rows have no worktree position and are refused. The hidden source buffer never gets a window, so a deferred `lsp-mode` is started on the first lookup. Definitions in Git-tracked files are re-pointed at the matching worktree row of that file's review buffer, so `M-.` never leaves read-only review; an unchanged file joins the review set, so `x` closes it and the next `R` drops it. Untracked targets, such as a `.venv` inside the repo, open normally. References keep source locations, since redirecting them would open a review per result.

- `w` marks the words changed within rewritten lines (a refined diff), off by default since it is wanted only now and then. Magit refines the hunks in the backing buffer with Emacs's `diff-refine-hunk`, and rendering copies those marks onto the rows, so pairing matches `magit-status`. It costs one `diff` run per hunk on refresh: about 2 ms each, half a second on a file with 250 hunks. The setting covers every review; off skips that cost.
- Each session has its own review, covering its repository and the linked ones, so several can be open at once. `faltoo-review-files` lists the files under review everywhere; starting, cycling, refreshing, and stopping act on those in the current session's repositories. Each review buffer knows its own repository, where its Git commands run. Buffer names start with the repository's folder, as two repos can hold the same path.
- Green/red backgrounds mark added/removed lines; muted blue marks staged rows. Low-priority background-only overlays preserve syntax colors, selection, and comments.
- The `file` command classifies content before visiting sources. Non-text files show their path; supported images also display inline. Cache type for the buffer's lifetime.
- Disable undo only in generated reviews. Navigation reuses buffers without rerendering.
- View cycling hides added or removed diff rows while keeping unchanged context. Preserve the view across refresh.
- A redraw is reported to Emacs as one change (`combine-change-calls`). It edits and labels line by line, and modes without delayed coloring, such as web-mode, re-color at every report.
- Current/all-file refresh preserves numeric point/window offsets as a best effort. Restarting review, or `R`, reconciles the repository's file set and closes stale buffers; from a review buffer it stays on that file while it is still unstaged. The header is evaluated on display, so its `[N/M]` follows the file set.
- Closing review returns comments to source buffers and releases generated buffers. Starting from a transcript uses another window.

Magit owns index changes. Hunk operations use its real diff sections with three context lines. Navigation and `s`/`u` work on each contiguous change block, even when Git groups nearby edits into one hunk; a region applies exactly the selected rows. Both go through Magit's region patch, which keeps the full hunk context and turns unselected rows into context, the same as selecting lines in `magit-status`. Whole-file operations remain separate. After Git actions, rebuild the current review from index/worktree state rather than toggling flags. Never auto-stage assistant edits.

Each review owns one hidden plain buffer containing staged and unstaged Magit section groups. Both rendering and staging use their actual hunk sections; section ancestry identifies the Git state without running a Magit major mode. A rendering pass maps worktree line markers back to index lines; the staged pass uses those markers, keeping separate snapshots where staged additions were later deleted. There is no separate hunk-header parser, custom hunk structure, or staging translation. Refresh reuses the backing buffer; closing review kills it.

## Commands and inspection

`C-c /` runs the workspace connector's commands, read off the connector; Claude's are `/reset`, `/resume`, `/name`, `/status`, `/steer`, `/btw`, `/compact`, `/model`, `/effort`, and `/agents`. Adding upstream TUI commands does not automatically add them here. Resume uses the core's recency ordering. Status is a temporary popup.

`C-c p` pastes saved prompt text for editing. Typed slash text is an ordinary prompt. Claude does not echo the slash commands it runs, so the connector echoes the sent text itself, as for `/compact`; local commands and forked skills such as `/code-review` answer with one unstreamed `<synthetic>` message, shown as the answer. History shows their stored `system` `local_command` output as the answer and `<command-name>` records as the typed command. File insertion uses completion and inserts a backtick-wrapped relative path.

Emacs confirms quitting with active requests, pending comments, or queued entries. Keys and test commands live in README.
