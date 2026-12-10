# faltoo-emacs

A code-first Emacs client for coding CLIs: Claude Code by default,
Antigravity (`agy`) per workspace. Ask about code in popups, batch review
comments, review and stage changes, and keep the transcript as history.

Personal-use plugin, not a general compatibility layer.

## Setup

Needs Emacs 30.2, `posframe`, `magit`, `markdown-mode`, Git, the system
`file` command, and Claude Code (`claude`).

```elisp
(add-to-list 'load-path "/path/to/faltoo-emacs")
(require 'faltoo)
```

## How it works

- **Workspace**: the buffer's Git root, or its folder outside Git. Each
  workspace has its own transcript, queue, comments, and CLI session, and
  answers independently. Generic chat uses `faltoo-generic-chat-directory`.
- **Claude** runs headless with `bypassPermissions`, one process per
  workspace, continuing that directory's latest session. Background tasks
  survive between turns, and Claude's own follow-ups stream in as
  background updates. The process stops after `faltoo-claude-idle-seconds`
  when nothing is running.
- **Antigravity** runs as `agy acp`; its tool requests are approved
  automatically.
- **Queue**: every prompt and comment batch goes through one editable
  queue per workspace. Success sends the next entry; a cancel or an error
  pauses it.
- The mode line shows the workspace's state, e.g. `Claude:answering`.
  Emacs asks before quitting with work pending.

## Keys

Everywhere, under `C-c f`:

| Key | Action |
|---|---|
| `a` / `l` | Ask about the line or region / last response |
| `c` / `C` | Comment on the line or region / on the file |
| `s` / `m` | Submit comments / list them |
| `d` / `n` | Delete the comment at point / next comment |
| `h` / `i` / `o` | Transcript / generic chat / pick a folder |
| `j` / `p` | Open the queue / pause it |
| `q` | Cancel this workspace's answer |
| `u` / `x` | Review unstaged files / stop review |
| `]` / `[` | Next / previous change |
| `S` / `U` | Stage / unstage the file |
| `g` | Magit status |
| `A` | Open a sub-agent's conversation |
| `b` | Choose this workspace's CLI |
| `r` / `R` | Reload the plugin / restart the CLI |

In popups and the transcript:

| Key | Action |
|---|---|
| `C-c C-c` | Send, or save the comment |
| `C-c C-k`, `C-g` | Close the popup |
| `C-c C-f` | Insert a file reference |
| `C-c C-v` | Paste the clipboard image as a file path |
| `C-c p` | Insert a saved prompt |
| `C-c /` | Run one of the CLI's commands |
| `C-c C-l` | Transcript: load more turns (prefix sets the count) |
| `C-c C-p` / `C-c C-n` | Transcript: previous / next user message |

`C-c C-c` in the queue resumes it. In the comment list: `RET` jump, `e`
edit, `d` delete, `g` refresh. In a sub-agent view, `g` re-reads it.

In review buffers, single keys:

| Key | Action |
|---|---|
| `n` / `p` | Next / previous file |
| `]` / `[` / `=` | Next / previous change / recenter it |
| `s` / `u` | Stage / unstage the change or selected lines |
| `S` / `U` | Stage / unstage the file |
| `r` / `R` | Refresh this file / re-read the unstaged set |
| `o` | Cycle full, removed-only, added-only |
| `a` / `l` | Ask / last response |
| `c` / `C` | Comment on lines / on the file |
| `m` / `d` | Comment list / delete comment |
| `N` / `P` | Next / previous comment |
| `*` | Next use of the symbol at point |
| `g` / `G` | Top / bottom |
| `D` / `h` / `x` | Magit file diff / transcript / stop review |

## Ask and comments

- Ask takes the current line or region as full lines, in source, review,
  and transcript buffers. The answer streams in the popup and transcript;
  follow-ups keep the code context.
- Comments collect on lines, regions, or files and are highlighted until
  `C-c f s` submits them as one prompt, in the order written. Saving an
  empty comment deletes it. They survive stopping review.

## Review

`C-c f u` opens each unstaged file as a read-only, full-file buffer with
removed lines inline: green and red backgrounds for changes, muted blue for
staged ones. `s` and `u` act on the change block at point, or exactly the
selected lines, through Magit. Nothing is ever staged automatically, and
review buffers refresh only on `r`, `R`, or a Git action.

`M-.` works through the source buffer and stays in review for files in
the repository. Non-text files show their path; images display inline.

## Commands

`C-c /` lists the workspace CLI's commands. Claude's:

| Command | Action |
|---|---|
| `/reset`, `/resume`, `/name` | New, earlier, or renamed session |
| `/status` | Session, model, and context size |
| `/model`, `/effort` | Switch live; kept for the session |
| `/steer` | Write into the running answer |
| `/btw` | Side question, answered from an unsaved fork |
| `/compact` | Summarize the conversation, with an optional focus |
| `/agents` | Open a sub-agent's conversation |
| `/restart` | Restart Claude, e.g. to re-read `CLAUDE.md` |

Sessions and their names are shared with the CLI's `claude -r`. Answers
warn once at 500k and 750k tokens of context
(`faltoo-claude-context-warnings`).

Slash text typed in a prompt is sent as is, so Claude's own commands and
skills (e.g. `/code-review`) work too. Saved prompts for `C-c p` are files
in `faltoo-prompts-directory` (`~/.emacs.d/faltoo/prompts/`). Workspace
choices (CLI, session, model) are saved in
`~/.emacs.d/faltoo/workspaces.eld`.

## Testing

```sh
emacs -Q --batch -l test/faltoo-behavior-test.el -f ert-run-tests-batch-and-exit
emacs -Q --batch -l test/faltoo-performance-test.el -f ert-run-tests-batch-and-exit
emacs -Q --batch -l test/faltoo-review-git-test.el -f ert-run-tests-batch-and-exit
emacs -Q --batch -l test/faltoo-claude-test.el -f ert-run-tests-batch-and-exit
emacs -Q --batch -l test/faltoo-agy-test.el -f ert-run-tests-batch-and-exit
emacs -Q --batch -l test/load-smoke.el
emacs -Q --batch -l test/byte-compile-smoke.el
rm -f *.elc lisp/*.elc connectors/*.elc
```

Behavior is specified in `docs/design-decisions.md`; contributor rules are
in `AGENTS.md`.
