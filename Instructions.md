# HE-AWM — Hive Engine Auto Witness Monitor

A bash monitor for Hive Engine witness nodes. It watches your node's sync state and **automatically disables your witness when the node falls behind, stalls, goes down or forks — then re-enables it once the node is healthy again**, so you don't miss blocks or sign on a bad chain.

> Forked from [forykw's HE-AWM](https://github.com/forykw) (original v1.3.0) and extended by **c0ff33a** — Hive Engine witness **@c0ff33a**.

---

## Features

### Automatic witness enable / disable
- **Disables** the witness when the node is **10 or more blocks behind** (`DISABLE_AT`, configurable).
- **Re-enables** it once the node is back to **0–9 blocks behind**.
- **Anti-flapping:** disabling is immediate, but re-enabling needs **3 good checks in a row** (`ENABLE_CONFIRM`) and **at least 60 s since the last switch** (`ENABLE_COOLDOWN`). This stops the witness switching on and off repeatedly around the threshold.
- **Failed broadcasts are retried.** The witness is only marked as switched when `witness_action.js` succeeds.

### Health checks
The witness is disabled if any of these fail:
- **Node status:** the pm2 process must be `online`. Stopped, errored or missing all count as down.
- **Blocks behind:** read from the node's Streamer log lines ("Hive blockchain is N blocks ahead").
- **Stall detection:** if no new Streamer line appears for 60 s (`STREAMER_STALE_SECONDS`), the node is treated as frozen, even if pm2 still shows it as online.
- **Network connectivity:** pings a list of IPv6 addresses. It fails only if **none** of them answer.
- **Fork hold:** while a fork is being handled, the witness stays disabled.

### Fork protection
- Scans for forks at startup, then every 5 minutes, using `find_divergent_block.js --head-only` against several public Hive Engine RPC nodes.
- **No false forks from slow RPC nodes:** only a real head-block hash mismatch counts. An RPC node that is behind, times out or errors is logged as "no answer" and ignored.
- **Majority rule:** a fork needs at least **2 RPC nodes** reporting a mismatch, *and* they must outnumber the nodes that agree with you.
- **Confirmed before acting:** a possible fork is re-scanned 30 s later. Only if it's confirmed does the monitor disable the witness and stop the node.
- **Automatic recovery:** when the head block matches the main chain again (for example after a database restore), the node is restarted. The witness stays held until one more clean scan **with the node running**, then the hold is released.
- The fork hold is stored in a file (`.he-awm-fork-hold`), so it **survives a monitor restart**.

### Email alerts (optional, via Gmail)
- **Fork alert:** when a fork is confirmed and the node is stopped, and again when the node is back on the main chain.
- **Disable alert:** includes the reason (blocks behind, stalled, node down, no IPv6) and whether the broadcast succeeded.
- **Re-enable alert:** off by default.
- Each alert type can be switched on or off on its own.
- **No inbox flooding:** at most one disable email every 15 minutes. The next email tells you how many disables weren't emailed.
- Supports several recipients.
- Sent with `curl`, so nothing extra to install.
- The app password can be kept in a separate `chmod 600` file, and it never appears in the server's process list.
- Run `--test-email` to check your settings.

### Reliability
- **Reads the real state from the chain:** checks whether your witness is actually enabled at startup and every 10 minutes, and corrects itself if it doesn't match. Restarting the monitor while the witness is enabled is safe.
- **Single instance:** a lock file stops two monitors running at once.
- **Clean shutdown:** stopping the monitor also stops its background fork scanner.
- **Light on disk reads:** the log is read once per check instead of many times.
- **Readable log:** every check shows the witness state, health, reason and streak counters. Round and signing messages are printed only when they change.

---

## What changed from the original

| | Original v1.3.0 | This fork |
|---|---|---|
| Disable level | 2 blocks behind | **10 blocks behind** (configurable) |
| Re-enable | Only after 0 blocks behind across the whole log window | 0–9 behind for 3 checks, plus a 60 s cooldown |
| "10/20/100 blocks ahead" lines | Counted as in sync (`grep -v "0 blocks ahead"` bug) | Parsed correctly |
| Witness name | Curly quotes broke all name matching | Fixed |
| Frozen node | Old "0 behind" line trusted forever | Disabled after 60 s with no new Streamer output |
| pm2 status | Only `stopped` detected | Anything other than `online` counts as down |
| Monitor restart | Assumed the witness was disabled | Reads the real state from the chain |
| Failed broadcast | State flipped anyway, never retried | Retried; state changes only on success |
| Fork detection | Counted any line with "divergent", so slow RPC nodes caused false forks | Head-only hash check using exit codes, majority rule, second confirming scan |
| Fork recovery | Restarted the node and could re-enable while still forked | Witness held until a scan with the node running is clean |
| Email alerts | None | Fork / disable / re-enable via Gmail |

---

## Requirements
- A Hive Engine node (1.8.2+) running under **pm2**
- `bash`, `node`, `pm2`, `curl`, `flock`, `timeout` (all standard on Ubuntu/Debian)
- `witness_action.js` and `find_divergent_block.js` from the Hive Engine node repo, in the node folder

## Installation
```bash
cd /path/to/your/hive-engine-node
wget https://github.com/c0ff33a-cloud/he-awm/blob/Improved-he_awm.sh-late-2026/he_awm2026.sh
chmod +x he_awm2026.sh
nano he_awm2026.sh          # edit the Configuration section
./he_awm2026.sh --test-email  # optional: check your email settings
```

Run it under pm2 so it keeps running and restarts on reboot:
```bash
pm2 start he_awm2026.sh --name he-awm --interpreter bash
pm2 save
```
Use this with caution - during testing it started ok and quickly decided the node was unknown and disabled the witness

Run it under a screen
```bash
screen -S heawm
./he_awm2026.sh 2>&1 | tee -a he_awm.log
```

## Configuration

All settings are at the top of `he_awm2026.sh`.

| Setting | Default | What it does |
|---|---|---|
| `WITNESS_NAME` | `teamuksupport` | Your witness account |
| `PM2_NODE_NAME` | `engwit` | The pm2 name of your node (`app.js`) |
| `NODE_APP_LOG` | `node_app.log` | The node's log file |
| `IP6_LIST` | 3 addresses | IPv6 addresses to ping; leave empty `()` to skip the check |
| `HE_RPC_NODES` | 5 nodes | Public RPC nodes used for the fork check and the chain state check |
| `DISABLE_AT` | `10` | Blocks behind at which the witness is disabled |
| `DISABLE_CONFIRM` | `1` | Bad checks in a row before disabling |
| `ENABLE_CONFIRM` | `3` | Good checks in a row before re-enabling |
| `ENABLE_COOLDOWN` | `60` | Minimum seconds between the last switch and a re-enable |
| `STREAMER_STALE_SECONDS` | `60` | No new Streamer output for this long means stalled |
| `CHECK_INTERVAL` | `5` | Seconds between checks |
| `FORK_MONITOR_ENABLED` | `1` | Turn fork protection on (1) or off (0) |
| `FORK_SCAN_INTERVAL` | `300` | Seconds between fork scans |
| `FORK_DECISION_MIN` | `2` | RPC nodes that must report a mismatch to call it a fork |
| `EMAIL_ON_FORK` / `EMAIL_ON_DISABLE` / `EMAIL_ON_ENABLE` | `1` / `1` / `0` | Which alerts to send |
| `SMTP_USER` / `SMTP_APP_PASSWORD` | — | Sending Gmail address and its app password |
| `EMAIL_TO` | — | Who receives the alerts (separate several with spaces) |
| `EMAIL_DISABLE_MIN_INTERVAL` | `900` | Minimum seconds between disable emails |

### Gmail setup
1. Turn on **2-Step Verification** for the sending Gmail account.
2. Create an app password at <https://myaccount.google.com/apppasswords>.
3. Put it in `SMTP_APP_PASSWORD`. This is **not** your normal Gmail password.

To keep credentials out of the script (recommended if you share it), create `.he-awm-secrets` in the node folder. If it exists, the script loads it and it overrides the settings in the script:
```bash
SMTP_USER="yourgmail@gmail.com"
SMTP_APP_PASSWORD="abcd efgh ijkl mnop"
EMAIL_TO="you@example.com"
```
```bash
chmod 600 .he-awm-secrets
echo ".he-awm-secrets" >> .gitignore
```

## Troubleshooting
- **The witness won't re-enable and the log says "fork hold active":** check that `node find_divergent_block.js --head-only` prints `ok`. Then delete `.he-awm-fork-hold` and run `pm2 start <node name>`.
- **The node keeps getting stopped for a "fork" after updating:** an older copy of the monitor may still be running in the background. Check with `ps -ef | grep -E "\.sh|find_divergent"` and `kill` any old one.
- **"HE-AWM is already running":** another copy holds the lock. Stop it first.
- **The test email fails:** check the app password, and that 2-Step Verification is on.

## Credits
- Original script: **forykw**
- Fork & enhancements: **c0ff33a** — [@c0ff33a on Hive](https://peakd.com/@c0ff33a)

If you find this useful, please consider voting for the **c0ff33a** and **forykw** Hive Engine witness.

