# Connector design

The core (transcripts, review, comments, queue, saved prompts) talks to a CLI
only through four generic functions. Everything else about a CLI lives in its
connector.

## Interface

A connector is a symbol, e.g. `claude`.

- `(faltoo-connector-send C WORKSPACE TEXT ON-EVENT ON-DONE)`: send a prompt,
  stream events, then call ON-DONE with t or nil.
- `(faltoo-connector-cancel C WORKSPACE)`: cancel the running turn.
- `(faltoo-connector-history C WORKSPACE TURNS)`: the current session as
  `((role . "user"|"assistant"|"tool") (text . TEXT))` messages.
- `(faltoo-connector-commands C WORKSPACE)`: `((NAME . FUNCTION) ...)` for
  `C-c /`. Sessions (`/reset`, `/resume`, `/name`), `/status`, sub-agents, and
  anything CLI-specific are commands.

Events are the ones the request layer routes today: `answer`, `tool`,
`status`, `error`, `rate-limit`.

A connector may also call `faltoo-request-turn` for a turn the CLI started
itself.

## Choosing one

`faltoo-connector` is the default (`claude`). `C-c f b` sets the current
workspace's connector, saved in `~/.emacs.d/faltoo/workspaces.eld`.

## Connectors

- `claude`: `claude -p` stream-json, in Elisp.
- `agy`: ACP client over `agy acp`, written from the spec. Loading a session
  replays it as updates, so the updates recorded since are its history. agy
  ignores `session/list`'s cwd filter, so Emacs filters by workspace.

## Layout

`lisp/` for the core, `connectors/` for connectors; nothing in `lisp/` requires
`connectors/`. Tests are split per file and run on installed packages.
