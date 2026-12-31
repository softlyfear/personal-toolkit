# AGENTS.md — .opencode/testing/

- Build PDF fixtures in code; never commit the user's documents.
- Launch Docker suites through the [docker-suite instructions](../skills/docker-suite/SKILL.md).
  Each suite keeps its own `run.sh`, `lib.sh`, `scenarios.sh` and `images/`. Reuse `driver.sh`
  and `docker.sh` for orchestration, results and cleanup, and follow `run_heavy_scenario` for
  new cases. Sourcing sibling files is fine in test tooling.
- Keep the two container roles separate. The launcher builds the suite's driver image with the
  Docker CLI, `expect` and socket access. `run.sh` runs there and drives `/dev/tty` prompts via
  `docker exec` in disposable Ubuntu targets with systemd as PID 1 and no Docker socket.
  Run the script to completion or its natural error exit, including argument-parsing scenarios.
- Keep the checkout mounted read-only and scenario logs inside the driver. `driver.sh` prints the
  summary and failed log tails to stderr. Do not mount a host `results/` directory. Keep
  `.opencode/testing/*/results/` in `.gitignore`: `*.log` does not cover `summary.md`.
- Clean up only the current run's tags, containers and apt-cache volume. Keep the shared base
  images and build cache. Preserve `MSYS_NO_PATHCONV` in the launcher for Git Bash and keep
  scenario internals independent of host paths and tools.
