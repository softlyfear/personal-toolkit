# Tests

> Two layers, deliberately split by what each can actually prove.

| Layer    | Location                      | Runs                                          | Proves                                                     |
| -------- | ----------------------------- | ----------------------------------------------- | ---------------------------------------------------------- |
| Unit     | `.opencode/testing/unit/*.bats` | `bats .opencode/testing/unit/` (seconds)        | Pure logic: parsing, validation, sanitising, formatting     |
| Scenario | `.opencode/testing/<suite>/`    | Docker, `run.sh` per suite (minutes to hours) | Real behaviour of systemctl / ufw / fail2ban / sshd / apt   |

`.opencode/lint.sh` runs `shfmt -d`, `shellcheck -x -S style`, `bats .opencode/testing/unit/`,
Ruff and the pdf-prep pytest suite. Docker scenarios run separately.

---

## Unit layer

Scripts are single-file and wget-piped, so there is no `lib/` to import. Each script instead carries a
main-guard, which lets a test `source` it, reach its functions, and never execute `main`.
`.opencode/testing/unit/helper.bash` provides `source_script` and restores the default `IFS` afterwards — the
scripts set `IFS=$'\n\t'`, and letting that leak into bats breaks its failure reporting (a failing test
silently disappears instead of being reported).

External commands are shadowed by functions inside the test rather than mocked on disk.

| File | Covers |
|---|---|
| `configuring_server.bats` | `configuring_server.sh` — UI helpers, username sanitising, password strength/generation, SSH key sanitising and path expansion, key file validation, IP detection, unit/port probes, CLI argument parsing |
| `service_manager.bats` | `service-manager.sh` — usage, service-name normalisation, allow-list |
| `update_system_all.bats` | `update_system_all.sh` — UI helpers, `need_cmd` |
| `installers.bats` | `install_svcctl.sh`, `install_sysupdate.sh` — UI helpers, checksum-pin shape, base URL |
| `install_dev_tools.bats` | `install-dev-tools.sh` — usage, `need_cmd`, tool list ↔ installer function consistency |
| `xrdp.bats` | `add_xfce_xrdp.sh`, `add_gnome_xrdp.sh` — UI helpers, `setup_sudo` privilege selection, dpkg-lock wait, RDP port and PAM constants |
| `guard.bats` | `.opencode/hooks/guard.sh` — destructive-git and `git commit` detection, protected configs, deny JSON in and out |

Functions that mutate the system (apt, systemctl, ufw, userdel, sshd config) are intentionally absent here —
a unit test asserting against a mocked `systemctl` proves only that the mock was called. Those live in the
scenario layer.

## Scenario layer

Five Docker suites, each with a driver container (docker CLI + expect) driving a disposable systemd target
container. `driver.sh` and `docker.sh` share the per-run resource registry, startup checks,
reporting and cleanup. The systemd base is built once per run using the LTS version from the
Ubuntu driver. Each scenario gets a clean container and its own image tag. Only the current
run's tags, containers and apt cache are removed.

Two scenarios exercise `rollback_on_failure()`, and they are not redundant. `19_ROLLBACK_ON_FAILURE` forces
a deterministic failure in step 6 (a `fail2ban.service` drop-in with `ExecStartPre=/bin/false`, written
before the unit exists) and asserts the box is back where it started. `20_ROLLBACK_UFW_MIDSTEP` fails the
*first* `ufw ... enable` via a pass-through wrapper, so the run dies partway through step 5 — the window
where the rollback flag used to be unset, leaving default policies flipped and pruned rules gone. Both
compare `ufw status verbose` byte-for-byte against a snapshot taken before the run.

Killing a run with SIGKILL does **not** test any of this: bash cannot trap SIGKILL, so the EXIT trap never
fires and nothing is rolled back.

Both scenarios were re-run on a live VPS on 2026-08-19 by arming the same `fail2ban` drop-in and driving the
dialog through remote `tmux`. That run found what neither container catches: the target image is not
socket-activated, so nothing noticed that `restart_sshd_service()` enables `ssh.service` permanently while
Ubuntu boots sshd from `ssh.socket`. The rollback now records the prior `is-enabled` value and restores it,
but only once `ssh.socket` is re-enabled to take over at boot — verified by rebooting the VPS and confirming
the original topology came back with SSH reachable.

---

## What Docker cannot prove — VPS only

The scenario suites run in containers sharing the host kernel, in their own network namespace, with no
external client. The following therefore need a real VPS and are **not** covered by any automated layer:

| Area | Why a container cannot prove it | How to verify on a VPS |
|---|---|---|
| Actual SSH lockout risk | No external client ever connects; the suites assert config and listeners, not a real login | Open a **second** session before hardening, then `ssh -p <port> <user>@<ip>` from outside |
| UFW packet filtering | Rules are asserted as present in the ruleset; no traffic crosses a real interface | `nmap`/`nc` from another host against open and closed ports |
| Fail2Ban actually banning | The jail is asserted as enabled; no repeated failed logins arrive from a real source IP | Deliberately fail auth N times from a second host, then `fail2ban-client status sshd` |
| sysctl network hardening | Container `sysctl` writes are namespaced or rejected; the host kernel is untouched | `sysctl -a` on the VPS after reboot, compare with `/etc/sysctl.d/98-hardening.conf` |
| `systemd-timesyncd` synchronising | The unit ships `ConditionVirtualization=!container`, so it is enabled but never started; `NTPSynchronized=yes` inside Docker is the host clock showing through | `timedatectl` on the VPS |
| Reboot-persistent state | Containers are destroyed after each scenario | Reboot the VPS and re-check ports, UFW, Fail2Ban, sysctl |
| SSH socket activation | The target image boots sshd from `ssh.service`, so `ssh.socket` enablement is never the pre-state a rollback has to restore | `systemctl is-enabled ssh.socket ssh.service` before hardening, after a failed run, and again after a reboot |
| `unattended-upgrades` actually upgrading | Only the config is asserted; no timer fires within a scenario | `unattended-upgrade --dry-run -d` on the VPS |
| xrdp session usability | No RDP client, no X server, no GPU | Connect a real RDP client and log into the desktop |
| Provider default-user removal under load | No real logged-in session holding the account open | Run on a fresh provider VPS that still has its default account |
| Cloud-init interaction | Absent in the base image | Run on a freshly provisioned VPS before cloud-init settles |

## Running

```bash
bash .opencode/lint.sh          # format + lint + unit tests
bats .opencode/testing/unit/    # unit tests only
```

Scenario suites are driven from `.opencode/` tooling; see `.opencode/skills/docker-suite/` for the exact
`docker run` invocation.
