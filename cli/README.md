# cli

> Small personal Python tools. Unlike `server-scripts/` and `dev-tools/`, these are **projects, not single
> files**: each is a `uv` project with its own `pyproject.toml` and `uv.lock`.

| Tool                                            | What it does                                                                                            | Install from                | Details                                      |
| ----------------------------------------------- | -------------------------------------------------------------------------------------------------------- | --------------------------- | -------------------------------------------- |
| [`claude-auto-ping`](claude-auto-ping/)        | Sends Claude Code one short message at four fixed times a day and checks for a reply | wget-piped installer        | [README](claude-auto-ping/README.md)         |
| [`codex-auto-ping`](codex-auto-ping/) | Sends Codex CLI one short message at the same four MSK slots through a ChatGPT login | wget-piped installer or clone | [README](codex-auto-ping/README.md) |
| [`pdf-prep`](pdf-prep/)                         | Local PDF toolbox: compress, split into upload-ready parts for a Claude Project, translate               | a clone only                | [README](pdf-prep/README.md)                 |

Each tool's own README has the full story — this file only covers what they share and where they differ.

## What they have in common

- **`uv` manages Python.** No system Python, no `pip install`, no root. Dependencies live in a `.venv`
  inside the tool's own directory.
- **Nothing is installed system-wide.** Both ping tools use *user* systemd units in
  `~/.config/systemd/user/`; `pdf-prep` drops a launcher into `~/.local/bin/`. None asks for `sudo`.
- **No API key by default.** The ping tools drive their respective CLIs through subscription logins.
  `pdf-prep` uses Claude by default and can use
  API providers instead, and then reads the key from an environment variable only — never a flag or a file.
- **Nothing private is committable.** `.venv`, `__pycache__`, `*.log` and rotated `*.log.[0-9]` are
  gitignored. The rotated-log rule is separate on purpose: `*.log` does not match `ping.log.1`.

## How they differ

### claude-auto-ping — non-packaged

`package = false`, so `main.py` is run directly by the systemd unit. Its `install.sh` is the exception to
"`cli/` runs from a clone": it is wget-piped, so it must stay single-file, and it fetches only the four
files the tool needs (`main.py`, `pyproject.toml`, `uv.lock`, the unit template) into
`~/.local/share/claude-auto-ping`. It never clones the repository.

Because the interactive `claude` login is the one thing it cannot do for you, it runs as two passes of the
same command: a logged-out CLI ends pass 1 with instructions and exit code 0 — not with a half-installed
unit that would fail every slot.

### pdf-prep — packaged

Hatchling, `src/pdfprep/`, a `pdf-prep` console script, because the launcher needs an entry point. Its
`install.sh` refuses a wget-piped invocation outright: it resolves the project directory from
`BASH_SOURCE[0]`, so it only works from a copy on disk. `task/`, `result/`, `.work/` and `config.toml` are
gitignored so that your own documents cannot end up in a commit.

### codex-auto-ping — non-packaged

Independent of `claude-auto-ping`, with the same schedule and systemd user service pattern. The
installer checks for a ChatGPT login before fetching files and uses the application's own `--once`
command for its real smoke test. No separate OAuth token file is needed. A local installer copies
its four application files; a wget-piped installer downloads them without cloning the repository.

> **Why systemd and not cron?** `configuring_server.sh` from `server-scripts/` restricts `cron` and `at` to
> root — which is exactly why `claude-auto-ping` is a systemd *user* unit with linger enabled.

## Checks

`.opencode/lint.sh` checks every CLI's Python formatting and lint, the Bash installers, and the
`pdf-prep` pytest suite. `.opencode/RULES.md` applies to the Bash files. Run the offline ping tests
separately from the repository root.

```bash
uvx ruff format --check
uvx ruff check
bash .opencode/lint.sh      # covers cli/*/install.sh
uv run --locked --project cli/claude-auto-ping --with pytest pytest -q .opencode/testing/claude-auto-ping
uv run --locked --project cli/codex-auto-ping --with pytest pytest -q .opencode/testing/codex-auto-ping
```
