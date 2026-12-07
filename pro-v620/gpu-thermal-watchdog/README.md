# GPU thermal watchdog (Radeon Pro V620)

A host-side systemd daemon that is the **last-resort over-temp protection** for the
two Radeon Pro V620s. It gracefully stops the LLM server if a card gets dangerously
hot, so the GPU cools **before** the hardware has to reset itself.

Runs on the **Proxmox host** as root (not in an LXC) — it reads amdgpu hwmon temps
and stops an LXC service via `pct`.

## Why it exists — where it sits in the thermal stack

The V620 already protects itself in hardware; this daemon fills the gap between those
two protections:

| Layer | Junction / Mem | What happens |
|---|---|---|
| `gpu-blower-control` | 90 °C hotspot | forces the GPU fan(s) to 100% (cooling) |
| **GPU throttle** (hardware) | **100 °C / 98 °C** | clocks drop to shed heat — keeps running, just slower. *Normal; this daemon does NOT act on it.* |
| **→ this watchdog** | **102 °C / 101 °C** | gracefully **stops the LLM server** to remove the load |
| **GPU emergency** (hardware) | **105 °C / 103 °C** | amdgpu forces a **MODE1 reset** — crashes/corrupts whatever was running (ungraceful) |

The 102 °C trip is deliberately **above** the 100 °C throttle (a little throttling is
fine) and **below** the 105 °C emergency — the last graceful chance before the reset.

Each card has its own IPMI-controlled blower. Treat a trip as a cooling fault:
check the blower, wiring and airflow before restarting. See
[blower control](../gpu-blower-control/README.md) for fan pairing and measurements.

## Behaviour

- Watches `junction` + `mem` on every configured V620 every `POLL_SECS` (default 2 s).
- On a trip: stops the service that **owns the over-temp card** (per `GPU_SERVICE_MAP`:
  both cards → the whole of CT 125, `125:@container`, which serves on the two) — **both if
  both are hot**, so it never sheds the wrong card's load. An over-temp card not in the map
  stops **every** mapped service (conservative): during an A/B run, when CT 126 or CT 127
  holds GPU 2 alone and GPU 1 is idle with no entry, an over-temp GPU 1 stops that
  container. Logs `CRITICAL`, keeps the stop asserted while hot (idempotent).
- **Leaves the server stopped** after cooling (default). Reaching the trip means
  cooling could not keep up, so a human should confirm it is safe before restarting.
  Set `AUTO_RESUME=true` to auto-restart once the card drops below `RESUME_C`.
- **Fails safe toward NOT acting on missing data**: stopping the model is disruptive,
  so an unreadable sensor is logged and skipped rather than treated as an over-temp.
  The 105 °C hardware emergency remains the final backstop if a sensor truly dies.
- **Never silently watches fewer cards than configured**: the expected PCI set is
  re-resolved **every poll**, so a card that is missing at startup, binds late, or
  disappears and returns (e.g. an amdgpu reset) is watched the moment it appears. A
  partial set does **not** abort the daemon (that would remove the only graceful
  protection) — it watches what's present and logs a loud `WARN` naming the missing
  address until the full set is back. Only a *totally* absent GPU stack (0 present at
  startup) is fatal.

## Install

```bash
# on the Proxmox host, as root
./install.sh
```

Idempotent. Installs the daemon to `/usr/local/sbin/gpu-thermal-watchdog`, the config
to `/etc/gpu-thermal-watchdog.env` (existing config left untouched), and the unit to
`/etc/systemd/system/gpu-thermal-watchdog.service`; then enables + restarts it.

## Verify / operate

```bash
systemctl status gpu-thermal-watchdog
journalctl -u gpu-thermal-watchdog -f          # watch it live
```

## Tuning (`/etc/gpu-thermal-watchdog.env`)

| Var | Default | Meaning |
|---|---|---|
| `GPU_PCI_ADDRESS` | `0000:03:00.0,0000:83:00.0` | V620s to watch (comma list; empty = all amdgpu) |
| `TRIP_JUNCTION_C` | `102` | junction trip (°C) |
| `TRIP_MEM_C` | `101` | mem trip (°C) |
| `RESUME_C` | `95` | re-arm / auto-resume below this (°C) |
| `POLL_SECS` | `2` | poll interval |
| `WATCHDOG_ACTION` | `stop` | `stop` the owning service, or `warn` (log only — for testing) |
| `GPU_SERVICE_MAP` | `0000:03:00.0=125:@container,0000:83:00.0=125:@container` | per-GPU `PCI=VMID:service` — stop the card's OWNING service (unmapped card → stop all). The service `@container` stops the whole container (`pct stop`), for a workload no unit owns, such as [the DeepSeek containers' runs](../ds41/README.md) (CT 125-127); an already-stopped container counts as stopped |
| `LLM_CT_VMID` / `LLM_SERVICE` | *(empty)* | **legacy** single service, used only if `GPU_SERVICE_MAP` is empty; with both empty too, a trip has nothing to stop and logs an `ERROR` |
| `PROTECT_CMD` / `RESUME_CMD` | *(empty)* | override the stop/start command (run via `bash -c`) |
| `AUTO_RESUME` | `false` | restart the service once cooled instead of leaving it down |

After editing: `systemctl restart gpu-thermal-watchdog`.

The default `GPU_SERVICE_MAP` is the map while CT 125 holds both cards.
[`ds41-host.sh take`](../ds41/README.md#the-cards-ds41-hostsh) rewrites the map in the
installed env file for the container it hands the cards to: both cards to CT 125, or
GPU 2 alone to CT 126 or CT 127. With GPU 2 alone it drops a GPU 1 entry naming a DeepSeek
container and keeps any other. A rebuilt CT 120 on GPU 1
([pro-v620](../README.md#ct-120-provisioning)) needs `0000:03:00.0=120:llamacpp` in the map,
and CT 125 on GPU 2 alone.

### Testing it without cooking a card

Point the trip below the current temp **and** switch to log-only, so it exercises the
whole detect → trip path without stopping the model. Edit the env file directly — the
unit's `EnvironmentFile=` is applied after (and overrides) the manager environment, so
`systemctl set-environment WATCHDOG_ACTION=warn` would be clobbered by the file's
`WATCHDOG_ACTION=stop` and the test could still stop llama.cpp.

```bash
cp /etc/gpu-thermal-watchdog.env /etc/gpu-thermal-watchdog.env.bak
sed -i 's/^WATCHDOG_ACTION=.*/WATCHDOG_ACTION=warn/; s/^TRIP_JUNCTION_C=.*/TRIP_JUNCTION_C=30/' \
  /etc/gpu-thermal-watchdog.env
systemctl restart gpu-thermal-watchdog
journalctl -u gpu-thermal-watchdog -f   # expect CRITICAL + "would stop … no action taken"; model stays up
# revert
mv /etc/gpu-thermal-watchdog.env.bak /etc/gpu-thermal-watchdog.env
systemctl restart gpu-thermal-watchdog
```

(Note: a systemd drop-in `Environment=WATCHDOG_ACTION=warn` would *not* help either —
`EnvironmentFile=` is still applied after it. If you'd rather not touch the env file,
stop the service and run the daemon in the foreground with explicit env instead:
`systemctl stop gpu-thermal-watchdog && WATCHDOG_ACTION=warn TRIP_JUNCTION_C=30 /usr/local/sbin/gpu-thermal-watchdog`
— the script reads env vars directly, so the file's values don't apply.)
