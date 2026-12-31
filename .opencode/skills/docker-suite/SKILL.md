---
name: docker-suite
description: Run the repository's Docker scenarios for server-scripts or dev-tools when asked, or before committing changes to real system behavior such as apt, systemd, UFW, Fail2Ban, sshd or users. Covers own-script, devsetup, svcctl, sysupdate and xrdp.
---

# Docker scenario suites

Runs against disposable local containers, with no SSH host access.

## 1. Run

Use the named suite, or pick it from the script under change:

| Suite | Scripts |
|---|---|
| `own-script` (default when no script is specified) | `configuring_server.sh` |
| `devsetup` | `install-dev-tools.sh` |
| `svcctl` | `service-manager.sh`, `install_svcctl.sh` |
| `sysupdate` | `update_system_all.sh`, `install_sysupdate.sh` |
| `xrdp` | `add_*_xrdp.sh` |

Pass the suite explicitly to the launcher. Expect a full matrix to take tens of minutes; wait for
completion and use the runner's result.

```bash
bash .opencode/skills/docker-suite/scripts/run-suite.sh <suite> [scenario-filter]
```

Only `own-script` accepts a filter (e.g. `20_ROLLBACK`) for iteration. Run the full suite to verify a
change.

⚠️ RISK: targets run `--privileged` for systemd and UFW and get broad host-kernel access.
Rollback: the scenario runner cleans up run-owned targets, tags and volumes, and the launcher
removes the driver image. Shared base images and build cache are retained.

## 2. Report

Report the scenario results from stderr, using the failed log tails for details. Fix and rerun
failures caused by the change. The run has no host log directory.

## 3. Confirm the host is clean

```bash
docker images --format '{{.Repository}}:{{.Tag}}'
docker ps -a --format '{{.Names}}'
docker volume ls --format '{{.Name}}'
```

Report any leftover resources belonging to this run and ask before removing them by hand.

## What no container proves

Real SSH lockout, UFW packet filtering from outside, Fail2Ban actually banning, host sysctl, reboot
persistence, xrdp sessions — see `.opencode/testing/unit/README.md`. Say so when the change is in one of
those areas: it needs a real VPS.
