# AGENTS.md

## Project scope

- `server-scripts/` and `dev-tools/` ship standalone Bash scripts with no build step.
  `server-scripts/configuring_server.sh` changes remote access; verify SSH/UFW ordering and rollback.
- The shipped Bash scripts target **Ubuntu (latest LTS)**. Use that wording rather than pinning a
  release in script code or docs. Where a script checks the OS, fail if `apt-get` is missing and warn
  if `/etc/os-release` has an `ID` other than `ubuntu`.
- `cli/` contains separate uv projects. Both auto-ping installers are wget-piped and fetch only their
  own application files. The `pdf-prep` installer runs from disk.
- `web3/` is unmaintained. Read, review or edit a file there only when the user names it. Its Bash
  files still run through the formatting and static checks in the gate.
- User-facing repository docs and script output are English. Commit directly to `main`, with one
  commit per finished task; no branch or worktree. Use the repository's configured Git identity.

## Scoped guidance

Read the applicable nested `AGENTS.md` before editing if the client has not loaded it.
OpenCode discovers nested guidance when it reads that area; Codex builds its instruction chain from
the launch directory. OpenCode's project skill and read-only `security-auditor` are in
`.opencode/skills/` and `.opencode/agents/`.

Read [`.opencode/RULES.md`](.opencode/RULES.md) before any Bash edit, including CLI installers.
The `server-scripts/` and `dev-tools/` scripts must stay single-file, runnable via
`bash <(wget -qO- ...)` without a checkout or known working directory. Prompts read from `/dev/tty`;
the scripts must be safe to `source` in Bats. See the Bash rules for the logging and risk-warning
formats.

For version-sensitive third-party APIs, including dependency bumps, use Context7 if available or
official docs for the relevant version. Use project evidence when it already answers the question.

## Quality gate

Run `bash .opencode/lint.sh` on the final changes before committing or declaring the task done.
[CI](.github/workflows/gate.yml) runs the same gate on pushes and pull requests with pinned tools
and actions. The gate checks new shell files before staging, excludes the vendored Bats helpers,
and runs the `pdf-prep` pytest suite with a separate CPU `.venv-test` to preserve the installed GPU
environment. Run affected auto-ping Python tests separately as documented in [cli/README.md](cli/README.md).

Keep development tooling and all tests under `.opencode/` and `.opencode/testing/` respectively.
Bats covers pure logic; changes to real system behavior (`apt`, systemd, UFW, Fail2Ban, sshd, users)
need the matching Docker suite before committing. Load the `docker-suite` skill in OpenCode or
follow [its instructions](.opencode/skills/docker-suite/SKILL.md) directly. See the
[test guide](.opencode/testing/unit/README.md#what-docker-cannot-prove--vps-only) for the limits of
container verification.

The [optional guard](.opencode/hooks/guard.sh) is tested but is not registered with OpenCode.
Its `ALLOW_DESTRUCTIVE_GIT` and `ALLOW_CONFIG_EDIT` overrides require explicit authorization.

## Disposable VPS tests

Live verification requires the user to identify the disposable VPS and request the test in the
current chat. That authorizes only the named host and task, including necessary test accounts,
rollback checks and reboots. Use a protected channel for SSH secrets or ask for an SSH alias or
protected file path. Check OS and initial access, keep a recovery session, arm auto-revert before
SSH/UFW changes, and verify a separate login before confirming. Restore agreed access, remove
temporary test credentials and report remaining changes.
