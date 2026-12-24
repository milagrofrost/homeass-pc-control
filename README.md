# homeass-pc-control

Home Assistant control and monitoring for the kids' Windows PCs: real play-time tracking, lock/sleep/wake/restart from HA, and hands-off Fortnite and Windows updates that only happen when nobody is at the screen.

This repo is the **design record**: it captures what was built and why, so the whole setup can be rebuilt, by hand or by an AI agent, onto a fresh install. Personal values are replaced with placeholders.

| PC | Kid | IP | Tracked Windows account |
|---|---|---|---|
| battlenet | Kid A | 10.10.101.104 (wired) | `<kid-a-account>` |
| envy | Kid B | 10.10.101.195 (wired) | `<kid-b-account>` |

## Rebuilding

Fill these in for your environment before applying anything. (The original site keeps its real values in a git-ignored `site.local.md` next to this README.)

| Placeholder | What it is | Where it's used |
|---|---|---|
| `Kid A`, `Kid B` / `kid-a`, `kid-b` | The kids' display names / dashboard tab paths | `ha/build_kids_dashboard.py`, HA automation messages |
| `<kid-a-account>`, `<kid-b-account>` | Windows account each PC should track (`tracked_user`) | `install.ps1 -TrackedUser` |
| `<admin-user>` | Admin account used for SSH deploys | deploy commands below |
| `<battlenet-mac>`, `<envy-mac>` | MAC of each PC's **wired** NIC (WoL needs wired) | `/etc/wol-relay.targets` on the router |
| `<ha-external-host>` | Public HA hostname (Cloudflare Tunnel + Access) | comment in `ha/auth-http-configuration.yaml` |
| PC names, IPs, broker address | Hostnames/addresses on this network | throughout; adjust to yours |

Suggested order for a rebuild:

1. **Prerequisites:** Home Assistant with the MQTT integration; a Mosquitto broker; OpenSSH server on each PC (`enable-ssh-windows.md`); hibernate off on each PC (`powercfg /h off`, see Lessons learned).
2. **Agent:** copy `windows-agent/` to each PC and run `install.ps1` elevated. Entities appear in HA by MQTT discovery.
3. **Wake:** a static DHCP lease per PC on its wired MAC; on an OpenWrt router install `etherwake` and `mosquitto-client-nossl`, then the relay service.
4. **HA:** add the YAML in `ha/` (`fortnite-configuration.yaml` → `configuration.yaml`; the automation files → `automations.yaml`), check config, restart. Then create the dashboard from `ha/kids-pcs-dashboard.json` (or regenerate it with the build script).
5. **Verify:** press Sleep, then Wake, from HA; confirm the session state, the Fortnite version and a Windows Update scan show up.

## How it fits together

```
 Kids' PCs (Windows 11)                 MQTT broker                 Home Assistant (k8s ns "homeass")
 ┌──────────────────────────┐          10.10.200.232:1883          ┌───────────────────────────────────┐
 │ HaAgent (SYSTEM task)    │ ──state/discovery──▶  ◀──commands── │ Kids PCs dashboard                │
 │  agent.ps1 + wu.ps1      │                                      │ automations (bedtime, updates)    │
 └──────────────────────────┘                                      │ Fortnite latest-version REST sensor│
            ▲ magic packet                                         └───────────────────────────────────┘
            │                                                                   │ homeagent/wol/<pc>
 ┌──────────┴───────────────┐                                                   ▼
 │ OpenWrt router 10.10.101.1│ ◀──────────────── wol-relay (MQTT → etherwake) ──┘
 └──────────────────────────┘
```

- **The agent** reports to HA over MQTT discovery, so every sensor and button appears automatically under a device per PC.
- **Wake-on-LAN goes through the router**, because HA sits on another subnet (10.10.100.x behind the k8s nodes) and a sleeping PC doesn't answer ARP. HA publishes to `homeagent/wol/<pc>`, and the router sends a layer-2 broadcast on `br-lan`.

## What's in here

| Path | Runs on | What it does |
|---|---|---|
| `windows-agent/agent.ps1` | each PC, `C:\ProgramData\HaAgent\` | The agent: session/usage tracking, commands, update window, Windows Update scheduling, MQTT. |
| `windows-agent/wu.ps1` | each PC | Windows Update runner (scan/download/install via the WU API), started by the agent in its own process. |
| `windows-agent/install.ps1` | each PC (once, elevated) | Installs the agent, writes `config.json`, locks the folder down, registers the `HaAgent` and `HaAgentWake` tasks. |
| `router-wol-relay/wol-relay.sh` | router, `/usr/bin/` | MQTT → `etherwake` relay. It wakes only the PCs listed in `/etc/wol-relay.targets`. |
| `router-wol-relay/deploy.yml` | Semaphore | Installs the relay and, as a dry run, reports drift or a stopped relay. |
| `router-wol-relay/wol-relay.init` | router, `/etc/init.d/wol-relay` | procd service; cleans up its subscriber on stop. |
| `ha/*.yaml` | HA `/config` | **Reference copies** of what was added to `configuration.yaml` / `automations.yaml`. |
| `ha/kids-pcs-dashboard.json` | HA (storage mode) | The **Kids PCs** dashboard; regenerate with `ha/build_kids_dashboard.py`. |
| `enable-ssh-windows.md` | — | How OpenSSH was enabled on the PCs (admin key login for `<admin-user>`). |

## What the agent tracks

It watches **one** Windows account per PC (`tracked_user`); other accounts, including the admin, are ignored.

- **Session state:** `signed_out`, `disconnected`, `locked`, `in_use`, `idle`, plus lock/unlock/sign-in/sign-out **events**.
- **Today's minutes:** *unlocked*, *active* (unlocked and input within 5 min), *playing* (game running while unlocked). Counters reset at midnight; sleep gaps aren't counted. Logged to `log\usage-YYYY-MM.csv` and `log\events-YYYY-MM.csv`.
- **System:** CPU, memory, disk C used/free, uptime.
- **Fortnite:** installed version (from the Epic manifest) and when it last changed.
- **Windows Update:** status, updates pending, installed last run, last run, restart required.

Buttons: **Lock**, **Sleep**, **Restart**, **Run update window now**, **Run Windows Update now**, plus **Wake** (via the router).

## Schedules

| When | What | Where |
|---|---|---|
| 20:00 | Sleep each PC whose screen isn't unlocked; re-checks until 02:55 when the kid locks/signs out or an update window ends. Leaves a PC alone during an update. | HA automation |
| Every 4 h (xx:30) | If Fortnite is behind the latest release and the screen isn't unlocked: wake the PC if needed and run the update window. | HA automation |
| 02:55 | Wake timer brings the PC out of sleep. | Windows task `HaAgentWake` |
| 03:00–05:00 | Update window: PC held awake, Epic launcher started in the kid's session, Fortnite closed if it's running in a locked session. | agent |
| 04:00 | Windows Update: download and install (software only). | agent → `wu.ps1` |
| 04:45 | Restart, only if an update requires it and the screen isn't unlocked (60 s warning). | agent |
| 05:15 | Notification if Fortnite is still behind after the window. | HA automation |

"Not unlocked" includes *locked*, *disconnected* and *signed out*. The kid has to be signed in (even if locked) for Epic to download anything.

## Deploying

Agent changes (from this PC, admin SSH key):

```sh
scp windows-agent/agent.ps1 <admin-user>@10.10.101.104:C:/ProgramData/agent_new.ps1
scp windows-agent/wu.ps1    <admin-user>@10.10.101.104:C:/ProgramData/wu_new.ps1
# then on the PC (elevated): stop the HaAgent task and its powershell process,
# move the *_new.ps1 files into C:\ProgramData\HaAgent\, start the HaAgent task
```

A PC that's asleep can be woken first with its **Wake** button. Fresh install on a new PC (elevated PowerShell on that PC):

```powershell
.\install.ps1 -DeviceName battlenet -TrackedUser <kid-a-account>
```

Router relay:

The router relay is installed from `router-wol-relay/deploy.yml`, by Semaphore or from a machine with Ansible:

```sh
ansible-playbook -i 10.10.101.1, -u root router-wol-relay/deploy.yml --check --diff
```

Drop `--check` to apply. First create `/etc/wol-relay.targets` on the router from
`router-wol-relay/wol-relay.targets.example`, and add it to `/etc/sysupgrade.conf` so upgrades and
backups keep it. After editing that file, run `/etc/init.d/wol-relay restart`.

HA YAML: edit inside the pod (`kubectl -n homeass exec ...`), back up first, validate with `POST /api/config/core/check_config`, then reload automations or restart HA. Then refresh the copies in `ha/`.

## Config (`C:\ProgramData\HaAgent\config.json`, not in git)

| Key | Default | Meaning |
|---|---|---|
| `tracked_user` | — | Windows account to track |
| `games` | `FortniteClient-Win64-Shipping` | process names that count as playing |
| `idle_threshold_s` | 300 | input idle before "in use" becomes "idle" |
| `update_window_start` / `_minutes` | 03:00 / 120 | nightly update window |
| `close_processes` | Fortnite client/launcher processes | closed at window start if the session is locked |
| `wu_time` / `wu_reboot_time` | 04:00 / 04:45 | Windows Update install / restart slot |
| `wu_include_drivers` | false | also install driver updates |
| `allow_lock` / `allow_sleep` | true | enable those buttons |

## Lessons learned (don't undo these)

- **Never hibernate these PCs.** Resuming battlenet from hibernate made the firmware miss the TPM and BitLocker asked for the recovery key. Hibernate is off on both (`powercfg /h off`).
- **Don't sleep with `rundll32 powrprof.dll,SetSuspendState`.** It garbles the arguments and hibernates instead. The agent calls `SetSuspendState(false,false,false)` directly.
- **Ping lies on this PC.** Windows `ping` counts "Destination host unreachable" (from the Tailscale route) as a reply; check for `TTL=` instead.
- **Wake on magic packet only.** With the NIC's "Wake on pattern match" on, ordinary traffic to the PC (a ping, a connection attempt) woke battlenet 34 s after bedtime sleep, and the bedtime automation never re-slept it. `install.ps1` turns pattern wake off and leaves magic packet on, which the Wake button relies on.
- **No unattended drivers.** Windows Update offers old chipset/display/Wi-Fi drivers; installing them overnight is how a PC wakes up with no screen or network.
- **Restarting a procd service with a pipeline** left an orphaned old relay running the old PC list; the init script's `service_stopped` hook now kills the subscriber.
- **HA passwordless login** only works when HA sees the real client IP: via the gateway (10.10.100.49), not the 10.10.100.4:8123 LoadBalancer (which presents the node IP, a trusted proxy).

## Security notes

- The MQTT broker has **no authentication**: anything on the LAN can publish lock/sleep/restart/wake commands. Worth adding broker credentials.
- The agent folder is writable only by SYSTEM and Administrators, so the kids can't edit counters or config.
- Windows Update never accepts license terms on anyone's behalf; updates that need it are skipped.
