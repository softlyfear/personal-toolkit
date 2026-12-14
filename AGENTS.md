# AGENTS.md

This file provides project guidance for agents working in this repository. OpenCode loads it automatically.

## What this repo is

A collection of standalone Bash scripts for provisioning/hardening Ubuntu servers and setting up dev
environments. The shipped scripts have no build step — each is a self-contained CLI tool meant to be run
directly, often via `bash <(wget -qO- <raw-github-url>)` without cloning the repo first. Tooling and tests
live under `.opencode/` (see "Quality gate" below).

## OS scope: Ubuntu (latest LTS) only

This repo targets the current Ubuntu LTS release only — never pin that
version number in code, comments, or docs; say "Ubuntu (latest LTS)" instead, so nothing needs updating at
the next LTS bump. Ubuntu is the only supported target — no other distribution or derivative is in scope for
code, tests, docs or review, and none should be added. Where a script needs to check the running distro,
follow the existing pattern: hard
`err` only when `apt-get` itself is missing, and `warn` (not block) when `/etc/os-release`'s `ID` isn't
`ubuntu` — this keeps the script usable on close Ubuntu-based derivatives instead of hard-failing on an
untested but likely-compatible system. Don't add a hard block against non-Ubuntu distros without discussing
it first — the warn-only pattern is intentional, not an oversight.

```
server-scripts/   VPS hardening, system updates, service management, xrdp — PRIMARY FOCUS
dev-tools/         devsetup script + a copy-paste Makefile template for FastAPI projects — SECONDARY FOCUS
cli/                small personal Python CLIs (uv-managed), e.g. claude-auto-ping — see "cli/" below
web3/               Cosmos/Ethereum node helpers — no feature work, see "web3/" note below
```

Test tooling for `configuring_server.sh` lives in `.opencode/testing/own-script/` (shared development tooling, not part of
the shipped repo content) — see "All tests live under `.opencode/testing/`" below.

**Priority:** `server-scripts/` and `dev-tools/` are the actively maintained parts of this repo.
**`server-scripts/configuring_server.sh` is the most important script here** — it is the largest, the riskiest
(full remote-access hardening), and the one most likely to be the subject of a request. Give it the most
scrutiny on any change. `web3/` is not currently maintained — see the dedicated note at the bottom; do not
read, review, or modify it unless the user explicitly names a file in it.

## Git workflow: `main` only

Author and committer must be the user from `git config user.name` and `git config user.email`.

This repository has exactly one branch and keeps it that way. **Never create a branch** — no
feature, fix, or "safety" branch before committing, and no worktree. Commit straight to `main`.
This is the repository workflow chosen by the user, who works alone and reviews the diff
before publication. It does not override applicable platform instructions.

**One finished task, one commit.** Never intermediate or fix-up commits splitting
one task; run `bash .opencode/lint.sh` before committing.

## Language convention

User-facing repository documentation and script output are English.

## OpenCode and shared tooling

OpenCode loads this file automatically. Project settings live in `opencode.jsonc`.
Do not duplicate instructions or skills that OpenCode already discovers.

- `.opencode/skills/` holds project skills, including the Docker suite runner.
- `.opencode/RULES.md`, `.opencode/lint.sh` and `.opencode/testing/` are the quality gate and tests.
- `.opencode/hooks/guard.sh` is the tripwire, run by its unit tests. OpenCode does not call it;
  run `bash .opencode/lint.sh` before committing. This repository had no MCP servers to transfer;
  do not add one unless a task needs it.

## Critical constraint: scripts are curl/wget-piped, not cloned

Scripts in `server-scripts/` and `dev-tools/` are designed to be fetched and executed in one line straight
from `raw.githubusercontent.com` (see README.md for the exact URLs). This means:

- Scripts must remain **single-file and self-contained** — no `source`-ing of sibling files, no relative-path
  dependencies.
- Don't assume a working directory or that other files in the repo are present on the target machine.
- Interactive prompts must read from `/dev/tty` explicitly (not stdin), since stdin is consumed by the
  `bash <(wget ...)` process substitution. Follow the existing `read_tty` / `read -r ... < /dev/tty` pattern.

## Conventions shared across scripts

Every script in `server-scripts/` and `dev-tools/` follows the same shape — match it when adding or editing:

- `#!/usr/bin/env bash` + `set -euo pipefail`, with a header comment block: one-line description, `# Usage:`,
  `# Requires:`.
- Identical logging helpers redefined per-file (not shared, since files must stay standalone):
  ```bash
  info()  { echo -e "\033[35m[INFO]  $1\033[0m" >&2; }
  ok()    { echo -e "\033[32m[OK]    $1\033[0m" >&2; }
  warn()  { echo -e "\033[33m[WARN]  $1\033[0m" >&2; }
  err()   { echo -e "\033[31m[ERROR] $1\033[0m" >&2; exit 1; }
  ```
  `err()` always exits immediately (exit 1) — it is not a soft warning; use `warn()` for non-fatal issues.
- Root/sudo detection pattern: `if [[ "$(id -u)" -ne 0 ]]; then SUDO="sudo"; fi`, then prefix privileged
  commands with `$SUDO`.
- Before any irreversible/disruptive action (service restarts that drop sessions, firewall changes),
  print a risk/rollback warning to stderr in this exact pattern (English, per "Language convention"):
  ```
  ⚠️ RISK: <what could break>. Rollback: <how to recover>.
  ```
- Input validation is strict and fails closed: usernames are sanitized to `[a-z0-9_-]` and reserved names
  (e.g. `root`) are rejected, IPs are regex-validated, SSH keys are type-checked (ed25519/ecdsa only —
  `ssh-rsa` is explicitly rejected) and verified with `ssh-keygen -l -f` before being trusted.
- Secrets passed via CLI flags (e.g. `--password`) are visible in `ps`/`/proc/<pid>/cmdline` for the life of
  the process — prefer adding a `--*-file PATH` alternative over a raw value flag when introducing new
  secret-accepting options (see `configuring_server.sh --password-file` for the pattern).

## Directory notes load on demand

Read the applicable directory's `AGENTS.md` before working there, even when the session started
at the repository root. Each file contains the directory-specific engineering constraints.
Directory-specific constraints:

- `server-scripts/AGENTS.md` — the lockstep checksum pinning of `install_svcctl.sh`/`install_sysupdate.sh`
  and the `configuring_server.sh` architecture notes (rollback, UFW ownership, confirm window). **Read
  it before any change to `configuring_server.sh`.**
- `dev-tools/AGENTS.md` — why `install_uv()` is not checksum-pinned; the `Makefile` is a template.
- `.opencode/testing/AGENTS.md` — the Docker scenario suites, run through the `docker-suite` skill.
- `cli/claude-auto-ping/AGENTS.md`, `cli/pdf-prep/AGENTS.md` — their Python CLI constraints.
- `cli/codex-auto-ping/AGENTS.md` — the Codex subscription ping service and its isolated requests.
- `web3/AGENTS.md` — pinned upstream hashes, for when the user does name a `web3/` file.

## Quality gate: .opencode/RULES.md + .opencode/lint.sh

**`.opencode/RULES.md` is binding for every Bash change here — read it before editing a
script.** It fixes the prologue (`set -euo pipefail` + `IFS=$'\n\t'`), quoting, `local`,
stdout-vs-stderr, traps, naming, the suppression policy, and the tooling set (shellcheck, shfmt,
bats-core, shellharden, checkbashisms — nothing else).

Run the gate before considering any change done:

```bash
bash .opencode/lint.sh
```

It executes, in this order and stopping at the first failure: `shfmt -i 2 -ci -bn -sr -d`,
`shellcheck -x -S style`, `bats .opencode/testing/unit/`, then `ruff` on `cli/` and
`pytest .opencode/testing/pdf-prep/`. The pytest run uses its own `cli/pdf-prep/.venv-test` (CPU
torch): a plain `uv run` would re-sync the launcher's `.venv` away from its GPU build. Config lives in `.shellcheckrc` (`enable=all`),
`.editorconfig`, `.gitattributes`. The file list comes from `git ls-files --cached --others`, so a
newly created script is checked before it is ever staged. The only exclusion is the vendored
`.opencode/testing/unit/test_helper/`; `web3/` is included.

**Commit gate.** OpenCode does not run `guard.sh`, so the tripwire is not enforced automatically:
run `bash .opencode/lint.sh` before committing. `guard.sh`, when run, denies a `git commit` while
that gate fails and denies destructive Git and writes to protected gate files unless the command
includes `ALLOW_DESTRUCTIVE_GIT=1` or `ALLOW_CONFIG_EDIT=1` after the user has explicitly
authorized that action. Those prefixes are how an already-authorized command gets through the
tripwire; they are not a substitute for asking. The check is a tripwire, not a shell parser, and
it looks at the working tree, not only staged files. `.github/workflows/gate.yml` runs the same
gate on every push; tool hashes and action commits remain pinned there.

Two things that are easy to get wrong and are already documented in `.opencode/RULES.md`:

- **Suppressions.** Never global in `.shellcheckrc`. Per-line `# shellcheck disable=SCxxxx # reason`
  with the reason on the same line. ShellCheck rejects a directive in front of `elif`, a `case`
  branch, or a closing `}`/`done` (SC1123/SC1124) — there it goes in front of the enclosing
  compound command.
- **`IFS=$'\n\t'` has teeth.** `read -a` splits on `IFS`, so parsing space-separated values such as
  `SSH_CONNECTION` needs an explicit `IFS=' ' read -r -a ...` on that command. Sourcing a script
  from bats leaks its `IFS` into the runner and makes failing tests vanish from the report —
  `.opencode/testing/unit/helper.bash` restores the default.

### Library docs: Context7

Use the available Context7 tools to check third-party APIs that change between releases,
including PyMuPDF, pikepdf, EasyOCR, torch and uv, and before version bumps. Discover the tools in
the current session. If unavailable, use official version-matched documentation and report
any verification limitation. Do not add a duplicate server
when Context7 is already available through an app or plugin.

### Main-guard: every shipped script is sourceable

Each script in `server-scripts/`/`dev-tools/` ends with

```bash
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
```

so `.opencode/testing/unit/*.bats` can `source` it for its functions without running anything. Keep source-time side
effects out of file scope — that includes trap registration (`configuring_server.sh` registers
`trap rollback_on_failure EXIT` inside `main`, not at file scope, for exactly this reason).

### Repo root is for shipped scripts only; tooling lives under `.opencode/`

The root holds what actually gets delivered (`server-scripts/`, `dev-tools/`, `web3/`), the docs,
and the tool dotfiles that must sit there (`.shellcheckrc`, `.editorconfig`, `.gitattributes`,
`opencode.jsonc`, and `.github/workflows/`, the only place GitHub reads workflows from).
Shared gate and test tooling stays under `.opencode/`. OpenCode project config is `opencode.jsonc`;
skills stay in `.opencode/skills/`. **Don't add `scripts/`, `test/`, or any other tooling directory to the
root.**

### All tests live under `.opencode/testing/` — never in a top-level `test/`

One root for everything test-related: `.opencode/testing/unit/` holds the bats unit tests (plus the
vendored `test_helper/`), `.opencode/testing/pdf-prep/` the pytest suite for `cli/pdf-prep`, and the
other sibling directories hold the Docker scenario suites, each named after the script it exercises.
The pdf-prep tests build their PDFs in code — the user's documents never enter the repository — and
each one reproduces a bug a real document once caused; keep new ones that way.

`.opencode/testing/unit/*.bats` covers pure logic only. Anything that mutates the system (apt, systemctl, ufw,
userdel, sshd config) belongs to the Docker suites. `.opencode/testing/unit/README.md` holds
the split and, importantly, the list of things **no** container can prove (real SSH lockout, UFW
packet filtering, Fail2Ban actually banning, host sysctl, reboot persistence, xrdp sessions) —
those need a real VPS.

Launch every Docker suite through the `docker-suite` skill (`.opencode/skills/docker-suite/`); the
harness itself is described in `.opencode/testing/AGENTS.md`.

### Disposable VPS tests

When the user explicitly identifies a disposable test VPS in the current chat and requests live
verification, use the SSH details they provide for that host and task only. No separate connection
confirmation is needed. This covers the requested provisioning tests, temporary test accounts and
keys, rollback checks and required reboots on that VPS. It does not authorize access to other hosts
or reuse of credentials in later tasks.

Use a protected input channel for secrets. Never echo connection details or put credentials in
command arguments, logs, project files or commits. If protected input is unavailable, ask for a
local SSH alias or protected file path. Check the target OS and initial access first, keep a recovery
session and arm auto-revert before SSH/UFW changes. Verify a separate login before confirming.
Restore the agreed access state, remove temporary test credentials and report any remaining changes.

## `cli/`

Python, not Bash, so `.opencode/RULES.md` doesn't apply; `.opencode/lint.sh` checks it in its last stage
(`ruff format --check`, `ruff check`, and pdf-prep's pytest suite). Each tool is a uv project (`pyproject.toml` + `uv.lock`);
`.venv`, `__pycache__`, `*.log` and `*.log.[0-9]` are already gitignored — the rotated-log rule is separate because
`*.log` does not match `ping.log.1`. These run from a clone, not `wget`-piped, so the single-file
constraint doesn't bind them — except `cli/claude-auto-ping/install.sh`, which is wget-piped (see
`cli/claude-auto-ping/AGENTS.md`).

### `cli/pdf-prep/`

A local PDF toolbox (compress / split for a Claude Project / translate). Its internals — torch
builds, compression checks, how sections are found — are in `cli/pdf-prep/AGENTS.md`; read it
before changing anything there. Its tests are `.opencode/testing/pdf-prep/` (pytest, part of the gate).

## web3/ (out of scope for features, still inside the gate)

`web3/cosmos_node_commands.sh` (source-only Cosmos validator helpers) and `web3/geth+beacon.sh` (Sepolia
geth + Prysm beacon setup) are not currently maintained. **Ignore this directory by default** — don't read,
review, refactor, or "fix while you're in there" unless the user explicitly asks about a file in `web3/` by
name. That is a rule about *feature* work: both files are inside `.opencode/lint.sh`, pass
`shfmt` and `shellcheck -S style` clean, and any edit here must keep them passing. They have no bats or
Docker suite, so the gate is the only automated check they get.
