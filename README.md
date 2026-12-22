# Apple Universal Control Fix: auto-reconnect when Universal Control keeps disconnecting between your MacBook, iMac and other Macs (OpenCore Legacy Patcher friendly)

`uc-watchdog` is a small LaunchAgent that watches Universal Control and **automatically reconnects it when the link to your other Mac drops**, for example between an iMac and a MacBook Pro or MacBook Air. No more opening Terminal to run `killall rapportd sharingd` by hand. Plain bash, no dependencies, no root, no kernel extensions.

It was built for older Macs running a newer macOS through [OpenCore Legacy Patcher](https://github.com/dortania/OpenCore-Legacy-Patcher) (OCLP), where Universal Control technically works but drops again and again. It should help any Mac with the same symptoms.

## Symptoms this fixes

- Universal Control keeps disconnecting; the cursor stops crossing from your iMac or Mac mini to your MacBook, or the other way around.
- The other Mac disappears from **System Settings > Displays** for a while and then comes back, or does not.
- It works right after `killall rapportd sharingd` (or a reboot), then drops again minutes or hours later.
- You use an older Mac (2012 to 2015 era, Bluetooth 4.0) patched with OCLP, paired with a newer Mac.

## Why this exists

On a 2013 iMac running macOS Monterey through OCLP, paired with an Apple Silicon MacBook Pro, Universal Control dropped several times an hour. Reading the unified log showed why:

1. Universal Control only keeps a peer while it keeps hearing that peer's **Bluetooth LE advertisement** (Continuity "Nearby Info"). The old Mac's Bluetooth stack misses those advertisements from time to time.
2. When that happens, UC schedules a *device expiration* (`DISC: Scheduling Device Expiration in 45s`) and then tears the session down (`update connections: [...] -> []`).
3. Sometimes it recovers on its own within seconds. Often it does not, until `rapportd` and `sharingd` (the Continuity daemons that handle device discovery and BLE scanning) are restarted.

Restarting those two daemons by hand works, but you have to notice the drop, open Terminal and type the command, several times a day. This watchdog does that for you, only when it is needed.

## What it does

- Follows the `UniversalControl` log live (`log stream`). It does not poll and uses almost no CPU while idle.
- When UC starts its 45 s countdown to a drop and the other Mac has not shown up again 25 s in, it restarts `sharingd` alone while the link is still up, to avoid the drop (see [Acting before the drop](#acting-before-the-drop)).
- When the connection list goes empty, it starts a timer.
- If UC reconnects on its own within the **grace period** (5 s by default), it does nothing.
- If not, it restarts `rapportd` and `sharingd` and shows a notification (see [Why both daemons are restarted at once](#why-both-daemons-are-restarted-at-once)).
- If the link is still down 20 s later, it restarts `sharingd` alone, and once more 20 s after that (a `nudge`, see [Why some reconnects take 20 to 40 seconds](#why-some-reconnects-take-20-to-40-seconds)).
- After any `sharingd` restart, it checks that launchd has assigned a new PID. If the previous process is stuck exiting, it asks launchd to replace it and verifies the result.
- If the link itself failed and a push through the edge then failed, which wipes UC's saved link configuration, it puts a copy of that configuration back and restarts `UniversalControl` and `sharingd`, so UC reconnects on its own again (see [When the link itself fails](#when-the-link-itself-fails)).
- If the link is still down, it retries after **1, 2, 5 and then every 10 minutes**, so it does not hammer the system while the other Mac is asleep or away. Retries are silent: you get one notification when the link drops and one more if the other Mac still has not answered after about 8 minutes (usually because it is off or asleep).
- If UC is already reconnecting (`pending` or `connecting`), the other Mac has just shown up again, or you are pushing the pointer through the edge to reconnect by hand when a fix comes due, the fix waits up to 10 s, because restarting `rapportd` in the middle of the handshake severs it and makes the outage longer.
- Every fifth fix also restarts `UniversalControl`, which otherwise piles up links with each `rapportd` restart until it gets slow or refuses to cross. It also watches for that state directly and for memory bloat (see [Link storms and memory](#link-storms-and-memory)).
- If a restarted `sharingd` comes back in a state that breaks copy and paste between the Macs, it restarts `sharingd` once more, which unsticks it (see [Universal Clipboard stuck after a sharingd restart](#universal-clipboard-stuck-after-a-sharingd-restart)).
- It logs every drop, fix and reconnection with timestamps to `~/Library/Logs/uc-watchdog.log`.
- launchd starts it at login and restarts it if it ever exits.

## Requirements

- macOS with Universal Control (Monterey 12.3 or later). **Tested on macOS Monterey 12.7.x** (OCLP, iMac 14,x) paired with an Apple Silicon MacBook Pro. Other versions have not been tested yet; see [Compatibility](#compatibility).
- Universal Control already set up and working between your Macs (same Apple ID, Bluetooth and Wi-Fi on, Handoff enabled).
- Install it **on the Mac that loses the connection**, usually the older one. Installing it on both is harmless.

## Install

```bash
git clone https://github.com/diegonzn/apple-universal-control-fix.git
cd apple-universal-control-fix
./install.sh
```

The installer copies the script to `~/.local/bin/uc-watchdog.sh`, installs the LaunchAgent `~/Library/LaunchAgents/local.uc-watchdog.plist` and starts it. It needs no `sudo`.

It also builds a tiny notification helper, `~/.local/share/uc-watchdog/UC Watchdog.app`, so notifications show the UC Watchdog icon instead of the Script Editor one. This needs `swiftc`, which comes with the Command Line Tools (already there if you have `git`). Without it the watchdog falls back to plain notifications. Run `./install.sh` again after changing the script or the settings.

## Usage

There is nothing to do. It runs in the background from login. To see what it is doing:

```bash
tail -f ~/Library/Logs/uc-watchdog.log
```

Example output:

```
2026-09-28 10:54:56 start (grace=5s, storm>60/min, mem>200MB, pid 46377)
2026-09-28 12:46:44 down
2026-09-28 12:46:49 fix #1 (rapportd+sharingd, down for 5s)
2026-09-28 12:47:25 reconnected after 41s
2026-09-28 14:22:49 down
2026-09-28 14:22:51 reconnected after 2s
2026-09-29 09:46:44 bounce: other Mac rejected the pointer, it came back
2026-09-29 20:27:31 restart UniversalControl: link storm, 7670 link activations in 60s
2026-09-29 22:40:12 restart UniversalControl: memory 721 MB (limit 200 MB)
2026-10-02 12:31:41 restart sharingd: Handoff key counter went back from 53534 to 53501
2026-10-02 12:32:10 restart sharingd: Universal Clipboard stuck, 3 Handoff key requests failed
```

The second drop recovered on its own in 2 s, so the watchdog left it alone. A `nudge (sharingd, down for 25s)` line means the link was still down 20 s after the fix, so `sharingd` was restarted again by itself. A `nudge (sharingd, other Mac unseen on Bluetooth for 27s, link still up)` line is the same restart done before a drop; it is followed by `other Mac seen again 8s after the nudge, drop avoided` if it worked, or by `down` if it did not. A `fix #2` line means the first restart and both nudges were not enough. A fix that reads `(rapportd+sharingd+UniversalControl, ...)` is the fifth `rapportd` restart since `UniversalControl` started, so that one was restarted too.

A `bounce` line means the pointer crossed to the other Mac but that Mac refused it (UC logs `TargetReply status=2 ... REJECTED`), so it jumped back to this screen. The link itself stays up, so the watchdog does not act on it; the line is there so you can match it to what you saw. The reason for the refusal is only logged on the other Mac. To see it, run this there while you reproduce the bounce:

```bash
/usr/bin/log stream --style compact --predicate 'process == "UniversalControl" AND category IN {"EVNT","CONN"}'
```

A `tug-of-war: input source switched between the Macs 133 times in 60s` line means both Macs reported keyboard or pointer input in turns, 20 times or more in a minute. UC lets one Mac at a time be the input source and gives the pointer back to that Mac on every switch, so the pointer keeps jumping back while this goes on. The link is fine, so the watchdog only logs it. What produced the input on the other Mac (its own keyboard or trackpad, or software that posts events) is only logged there. The one case found so far is a closed MacBook whose trackpad stays live: see [Possible bug: a closed MacBook that macOS still sees as open](#possible-bug-a-closed-macbook-that-macos-still-sees-as-open).

Check that it is running:

```bash
launchctl print gui/$(id -u)/local.uc-watchdog | grep state
```

## Configuration

Edit the `EnvironmentVariables` block in `uc-watchdog.plist`, then run `./install.sh` again.

| Variable | Default | Meaning |
|---|---|---|
| `UC_GRACE` | `5` | Seconds to wait for UC to recover on its own before restarting the daemons |
| `UC_NOTIFY` | `1` | `1` notifies when the link drops and once more if it stays down, `0` stays silent |
| `UC_STORM_MAX` | `60` | Rapport link activations per minute that count as a link storm (normal is a handful) |
| `UC_MEM_MAX` | `200` | MB of memory for the `UniversalControl` process before it gets restarted (normal is 20 to 40) |
| `UC_PEER_SSH` | not set | `user@host` of the other Mac, set with `UC_PEER_SSH=user@host ./install.sh` (a reinstall keeps it). Lets the watchdog restore the link configuration on both Macs, see [When the link itself fails](#when-the-link-itself-fails) |
| `UC_LOG` | `~/Library/Logs/uc-watchdog.log` | Log file path |

About `UC_GRACE`: in real use, only 5 of 21 drops recovered on their own (in 1, 1, 2, 9 and 14 s); the other 16 needed the fix anyway. By the time UC reports the drop it has already missed the other Mac's BLE advertisements for 45 s, so waiting longer rarely pays off: each second of grace is added to almost every real drop. 5 s still covers the quick self-recoveries, and restarting the daemons while the link is already down does no harm. Raise it if you see `fix` lines for drops that would have recovered on their own.

## Uninstall

```bash
./uninstall.sh
```

This removes the LaunchAgent, the script and the notification helper. It keeps the logs.

## How it works

The script matches these lines from `UniversalControl` (categories `CONN` and `DISC`):

| Log line | Meaning |
|---|---|
| `... update connections: [XXXXXXXX (disconnecting)] -> []` | The peer is gone: start the timer |
| `... update connections: [XXXXXXXX (connecting)] -> [XXXXXXXX (connected)]` | The peer is back: reset |
| `IDS XXXXXXXX: Scheduling Device Expiration in 45.000s` | The peer is no longer seen on Bluetooth: a drop follows in 45 s |
| `IDS XXXXXXXX: Canceled Device Expiration` | The peer was seen again: no drop |
| `IDS XXXXXXXX: Device Available` | The peer is back after expiring: UC connects next, hold any fix |
| `Sending glue, update connections: [] -> [XXXXXXXX (glue receiving)]` | The pointer is being pushed through the edge to reconnect: hold any fix |

Every fix is `killall rapportd sharingd`. Both daemons run as your user, and launchd restarts them at once. `log stream` feeds a FIFO so the loop can read with a timeout and detect if the stream dies (bash 3.2's `read -t` cannot tell a timeout from EOF). If the stream dies, the script exits and launchd starts it again.

### Why both daemons are restarted at once

For a few days fix #1 restarted only `rapportd`, and `sharingd` was added from fix #2 on, 20 s later. The reason was that `sharingd` also runs Handoff, AirDrop and Universal Clipboard, and restarting it sometimes left copy and paste between the Macs broken for many minutes (see the next section). The watchdog's own log shows what that cost:

| Fix #1 restarts | Drops | Reconnected within 20 s | Needed fix #2 |
|---|---|---|---|
| `rapportd` and `sharingd` (28 and 29 Sep) | 42 | 38 (90 %), the slowest in 42 s | 0 |
| `rapportd` only (29 Sep to 2 Oct) | 91 | 55 (60 %), the slowest in 14 s | 36 |

The two rows are different days, so this is not a controlled test, but the gap is wide. With `rapportd` alone, a drop either came back within 14 s or needed the second fix, and those outages usually ran 30 to 120 s. Now that the watchdog repairs the clipboard problem by itself, both daemons are restarted on the first fix again.

### When the link itself fails

Most drops start on Bluetooth: `sharingd` stops seeing the other Mac, UC counts 45 s and drops it. A few start on the link instead. The TCP streams between the Macs time out or are closed (`### Receive failed: ETIMEDOUT`, `ECONNRESET` or `Read EOF`), UC logs `Connection severed`, and no countdown was running, so `sharingd` still sees the other Mac. 5 of the 68 drops between 1 Oct and the morning of 5 Oct were of this kind, and they tend to be the long ones.

UC handles these differently. Within 2 s it has a new link (`Connection Ready`), and then it waits for the pointer to be pushed through the edge again, as on a first connection (`Sending glue`). The restarts still end in a reconnection, after a minute or three (72 s, 47 s and 201 s on 5 Oct), because the saved link configuration (`Configuration Changed: ...:[iMac/left=right/MacBook]`) is still there and a fresh sighting of the other Mac makes UC reconnect to a configured link.

Unless a push failed first. Starting a push empties that configuration (`Configuration Changed: 9A1702C2:[...] -> 71F2473C:[]`, 5 ms before `Sending glue`), and only a push the other Mac accepts writes it back. A push it refuses (`TargetReply status=2`) or that lets go of the edge early (`agentExitedHotZone`) leaves it empty, and with nothing configured no restart reconnects anything: on 5 Oct that cost 6 min 51 s at 13:51 and 5 min 36 s at 17:17, both ended by a later push that the other Mac accepted.

So the watchdog keeps a copy of the configuration (`defaults -currentHost export com.apple.universalcontrol`) every time UC connects, and when the configuration goes empty while the link is down and stays empty for 8 s, it imports the copy back, restarts `UniversalControl` so it loads it, and restarts `sharingd` so the other Mac is sighted afresh. The log line is `restore link configuration (emptied by a failed push) and restart UniversalControl+sharingd`.

The other Mac can undo that. On 22 Dec a push failed while the other Mac was reachable, so it received the empty configuration as well. The configuration is a history of versions and the empty one was the newer, so when the watchdog restored its copy and the Macs synced, the other Mac's empty version won (`Configuration Changed: 1AF513DA:[...] -> 3942D4B6:[]` one second after the new `UniversalControl` started). The Macs then showed as connected with no link between their screens (`Display Layout Links: []`), and the pointer stopped at the edge. Putting the linked version back on both Macs at once, with a new `UniversalControl` on each, fixed it.

The watchdog does that by itself if you give it SSH access to the other Mac:

```bash
UC_PEER_SSH=user@other-mac.local ./install.sh
```

This needs Remote Login enabled on the other Mac and an SSH key that works without a prompt (`ssh -o BatchMode=yes user@other-mac.local true`). With it set, every time the watchdog copies this Mac's configuration it also copies the other Mac's (`configuration-peer.plist`, kept only if it is the same version). On a restore it first freezes `UniversalControl` on the other Mac so it cannot sync in between, imports that copy there, restores this Mac as before, and then tells the other Mac to replace its frozen `UniversalControl` with a new one. The log line then reads `restore link configuration on both Macs (emptied by a failed push) ...`. If the other Mac cannot be reached, or stops answering part way (every SSH command gets 10 s), only this Mac is restored; if the release does not reach the other Mac, it replaces its frozen `UniversalControl` by itself 30 s after freezing it, so it is never left frozen. The watchdog also never keeps an empty configuration as its copy.

Two lines start the 10 s hold besides `pending` and `connecting`, because fixes were cutting reconnections that UC had not yet logged as `pending`. On 2 Oct a fix came 9 ms after `Sending glue`. On 5 Oct fix #2 came 25 ms after `Device Available`. In both cases that line was what woke the watchdog's loop.

### Universal Clipboard stuck after a sharingd restart

`sharingd` encrypts its Handoff and clipboard advertisements with a key and a counter that only goes up. It bumps the counter by 25 to 50 each time the Bluetooth address rotates (`Bumped advertising encryption key counter value from 53482 to 53530`), but after a restart it can resume from a lower value than the one it was using (`lastUsedCounter:53500` in the state it sometimes dumps at start). The other Mac then keeps asking for the key, about 3 to 20 times a minute, and `sharingd` answers every time with `Not wrapping key as wrapping key is unavailable`. Copy and paste stays broken until the counter passes the old value again.

This happened four times in three days on the 2013 iMac. Each time the restart had loaded a counter 14 to 154 below the last bumped value, and the failures went on for up to 22 minutes. Three of the four ended at the moment the counter caught up: twice with the next address rotation, once with another `sharingd` restart, because every start loads a counter 100 or more above the previous start. No run of failures followed a restart that loaded a counter above the last bumped value. That the other Mac ignores advertisements with an old counter is an inference; its side of the exchange was not captured.

The watchdog catches this in two ways, and either one makes it restart `sharingd`:

- **Before it breaks anything.** Each advertisement that `sharingd` logs (`Started advertising ... as <08fdd035...>`) carries the counter in bytes 2 and 3 of the payload, little endian (`fd d0` is 53501). The watchdog remembers the highest counter it has seen. If the first advertisement of a new `sharingd` process is at or below it, the counter went back, and the log shows `restart sharingd: Handoff key counter went back from 53534 to 53501`. A gap of 2000 or more is taken as a new key and left alone.
- **As a fallback.** Three failed key requests within 2 minutes, logged as `restart sharingd: Universal Clipboard stuck, ...`. This covers a restart the watchdog could not compare, for example right after it started.

Both together happen at most twice in 10 minutes; the second restart is for a counter that was more than 100 behind. It does not matter who restarted `sharingd` first: the watchdog, a crash or a login.

### Copy and paste is stuck: manual recovery

If copy and paste between Macs stops working, try restarting `sharingd` on either Mac:

```bash
killall sharingd
```

Run it in Terminal as your normal user, without `sudo`. macOS starts the service again automatically. Wait a few seconds, copy **new text**, and paste it on the other Mac. Repeat in the opposite direction to check both ways. Handoff and other sharing features may briefly reconnect during the restart.

To check that the service has restarted, compare its launchd PID before and after the restart:

```bash
launchctl print "gui/$(id -u)/com.apple.sharingd" | awk '$1 == "pid" && $2 == "=" {print $3}'
```

If the PID has not changed after a few seconds, `sharingd` may be stuck exiting. On macOS 13.7.8, the following command replaced a stuck process and restored Universal Control, even after SIGKILL had failed:

```bash
launchctl kickstart -k "gui/$(id -u)/com.apple.sharingd"
```

Check the PID again and repeat the copy-and-paste test. If it still fails, try the same recovery on the other Mac and repeat the test. Newer macOS versions may restrict kickstart for system services.

For diagnosis, inspect recent clipboard and Handoff key errors:

```bash
/usr/bin/log show --last 8m --style compact --info \
  --predicate 'process == "sharingd" AND (eventMessage CONTAINS[c] "clipboard" OR eventMessage CONTAINS "Not wrapping key" OR eventMessage CONTAINS "wrappingKeyQuery")'
```

Handoff key errors can help diagnose the problem, but do not establish its cause on their own. The watchdog detects the specific patterns described above; other clipboard failures may still need manual recovery.

### Link storms and memory

The watchdog also counts one more kind of log line: `Activated: CLinkClient` (subsystem `com.apple.rapport`), written each time `UniversalControl` opens a rapport link. Normally that is a handful per minute at most. On one afternoon it was thousands per minute: `rapportd` sat at 80 % CPU, the pointer took seconds to cross and keys got stuck on the other Mac. The link itself never dropped, so the old watchdog did nothing.

That was first put down to a third Mac on the same Apple ID (a 2012 MacBook Pro), with the advice to turn Handoff off on it. That Mac turned out to have Handoff and Universal Control off already, and the bursts went on. The log from the following days points at the watchdog's own fixes instead: `UniversalControl` keeps the links it had when `rapportd` is restarted, and about 4 minutes after each restart it activates all of them at once. The pile grows with every restart. Overnight, with the other Mac asleep and a fix every 10 minutes, the same sequence repeated 13 times: bursts of 4 to 7 activations after the first four fixes, then 22, 52 and 112 after the fifth, sixth and seventh. During the day, every burst above 60 came 3 to 4 minutes after a fix.

So every fifth `rapportd` restart since `UniversalControl` started also restarts `UniversalControl`. It happens inside a fix, while the link is down anyway, and the pile never gets large. Two more checks run once a minute, in case it does:

| Check | Default | Action |
|---|---|---|
| Link activations in the last 60 s above `UC_STORM_MAX` | 60 | Restart `rapportd` and `UniversalControl` |
| `UniversalControl` memory above `UC_MEM_MAX` | 200 MB | Restart `UniversalControl` (it grew to 721 MB after a storm, from a normal 20 to 40 MB) |

`UniversalControl` is restarted with `launchctl kickstart -k gui/$UID/com.apple.ensemble`, the launchd job that owns it, so it comes back at once. These restarts happen at most once every 10 minutes and are logged as `restart UniversalControl: ...`. If UC has not reconnected 2 minutes after such a restart, the watchdog treats it as a normal drop.

## Real-world results

First six hours on the 2013 iMac:

| | |
|---|---|
| Drops detected | 12 |
| Recovered on their own before the grace period | 5 (1 to 14 s) |
| Needed the fix | 7, all fixed on the **first attempt** |
| Time to reconnect after the fix | 2 to 40 s, usually under 10 s |

## Why some reconnects take 20 to 40 seconds

After the fix, the Wi-Fi peer-to-peer link (AWDL) between the Macs comes back within about 2 seconds. Even so, Universal Control does not reconnect until `sharingd` has **identified a fresh BLE advertisement from the other Mac** that reports its activity level (screen on). Until then the peer shows up as `AL Unknown(0)` and UC waits. On an old Bluetooth 4.0 radio, catching that advertisement can take 2 to 40 seconds, and now and then more than a minute.

The wait is mostly luck. `bluetoothd` listens for only 30 ms out of every 300 (`Starting passive scan (300.00ms/30.00ms)` in its log), and the other Mac's advertisement has to land in one of those windows. A plain CoreBluetooth scan from a helper app does not change that: `bluetoothd` accepted a request for 30 ms out of every 60 and kept scanning at 30 out of 300.

What does change the odds is a new `sharingd`. On the afternoon of 2 October, `sharingd` was started 21 times:

| Time until the new `sharingd` saw the other Mac | Starts |
|---|---|
| Within 9 s | 11 |
| 12 s | 2 |
| 16 to 48 s | 7 |
| Not seen after 64 s (fix #2 restarted it, and the next one saw it in 6 s) | 1 |

So a new `sharingd` sees the other Mac within 9 s about half the time. Once 15 s have passed without it, only one wait in three or four ends in the following 9 s. That is why the watchdog does not sit out the whole minute until fix #2: 20 s after the fix it restarts `sharingd` alone, and again 20 s later if UC has not started to reconnect. `rapportd` is left running for these, because its link is already back and every `rapportd` restart adds to the pile described in [Link storms and memory](#link-storms-and-memory). The nudges only happen after fix #1; if two of them and fix #2 have not helped, the other Mac is probably asleep. The table is one afternoon and 21 starts, so the numbers are rough.

### Acting before the drop

UC announces every drop 45 s ahead: when `sharingd` loses sight of the other Mac it logs `Scheduling Device Expiration in 45.000s`, and it logs `Canceled Device Expiration` if the Mac shows up again in time. On the same afternoon there were 95 of these countdowns:

| Countdown ended | Count |
|---|---|
| Canceled within 25 s | 62 |
| Canceled between 25 and 45 s | 15 |
| Ran out: the link dropped | 18 |

So a countdown that reaches 25 s ends in a drop more often than not (18 of 33). At that point the watchdog restarts `sharingd` alone, once per countdown, which gives a new `sharingd` 15 to 20 s to see the other Mac; in the table above that happened within 15 s in 13 of 21 starts. The link runs through `rapportd`, so the pointer keeps working meanwhile. If the countdown runs out anyway, the drop is handled like any other.

The cost is more `sharingd` restarts: about 10 an hour on that afternoon, 5 or 6 of which the following drop would have caused anyway. Each one can trigger the clipboard repair described in [Universal Clipboard stuck after a sharingd restart](#universal-clipboard-stuck-after-a-sharingd-restart). `sharingd` was restarted by itself with the link up only twice before this was added (the link stayed up once and blinked for half a second the other time), so how many drops it really avoids is not measured yet. The log says which: count the `drop avoided` lines against the `link still up` ones.

## Possible bug: a closed MacBook that macOS still sees as open

Found on 5 and 6 Oct 2026 on the other Mac of this setup: a MacBook Pro 14" M3 (Mac15,3) on macOS 27.0.1, used with the lid shut and an HDMI monitor, driven only from the iMac. This is not a link problem and the watchdog cannot fix it. It is written down here because it is what the `tug-of-war` lines in this log turned out to be.

**What is wrong.** macOS on the MacBook never notices that the lid is shut:

- `ioreg -r -k AppleClamshellState -d 4 | grep AppleClamshellState` says `No` with the lid shut.
- `pmset -g log` holds no lid event since 29 Sep, as far back as it goes, and the kernel logged nothing when the lid was opened and shut as a test (the light sensor went from 0 to 15 lux and back, so the lid did move).
- So the built-in display stays on under the lid, mirrored with the HDMI monitor, and the built-in keyboard and trackpad stay live. With a lid that is detected, macOS turns all three off.

**Why the pointer bounces.** Under the shut lid the trackpad reports touches nobody makes: contacts of about 10 ms with 2 to 4 "fingers", 1000 to 3800 events a minute, in bursts of 3 to 7 minutes. `UniversalControl` on the MacBook logs `Local user activity reported` for them and claims to be the input source; the iMac claims it back on the next mouse move. That is 100 to 200 `Current Source Device` switches a minute, a `tug-of-war` line here, and a pointer that keeps jumping back. Opening the lid stops the touches at once. Three bursts were matched to the minute with three tug-of-war episodes.

**Hardware or macOS?** Not known yet, which is why this is a possible bug. That MacBook was set up on 15 Sep 2026 straight onto macOS 27.0 (27.0.1 since 1 Oct), so there is no log of its lid working on an older version. It is not a setting: the kernel logs `PMRD: clamshell closed 0, disabled 0/0`, there are no profiles, and nothing in `pmset` or NVRAM touches the lid. A test that tells the two apart, not done yet: shut the Mac down, unplug everything, close the lid, open it. The firmware starts the Mac when a working sensor sees the lid open, without macOS.

**How to check for it.** On the Mac that is closed, while the pointer is bouncing:

```bash
ioreg -r -k AppleClamshellState -d 4 | grep AppleClamshellState
/usr/bin/log show --last 2m --info --debug --predicate 'process == "WindowServer" AND subsystem == "com.apple.Multitouch" AND eventMessage CONTAINS "Dispatching digitizer event"' | wc -l
```

`No` with the lid shut, plus hundreds of lines from the second command, is this problem.

**Workaround in use.** Turn on Mouse Keys on the MacBook with its option to ignore the built-in trackpad (System Settings, Accessibility, Pointer Control, Mouse Keys, then the info button). From that moment the trackpad delivers no events at all, and typing on the MacBook from the iMac's keyboard through UC stays normal. What it costs:

- Turning it on shows a confirmation that only accepts a click made with Mouse Keys (the `I` key, or `5` on a numeric keypad). A normal click does nothing, and if it is not confirmed it cancels and turns Mouse Keys off again: after 1 s, 4 s, 13 s, 3 min or 10 min in the cases seen, so it cannot be waited out. The switch in System Settings and the `mouseDriver` preference keep saying on after that, so neither can be trusted. The log can: `log show --last 1h --predicate 'eventMessage CONTAINS "MouseKeyState::Setting"'` ends in `[FailedActivationDialog]: 0` when it was reverted. Force-quitting System Settings and its `AccessibilitySettingsExtension` within a second of switching it on closes the confirmation before it can revert anything, and Mouse Keys stays on. That is what `mousekeys-guard` does, below.
- On the MacBook's own keyboard the keys 7 8 9 U I O J K L M then move the pointer, so it has to be turned off to use the MacBook by itself.
- A script cannot turn it on or off: `cfprefsd` rejects writes to `com.apple.universalaccess` unless the process has Full Disk Access. Pressing Option five times, the built-in toggle, did nothing here.
- It does not survive a shutdown. The next morning `universalaccessd` loads it as off (`[LoadingPrefsA]: 0`) and the switch has to be turned on again by hand, which brings the confirmation back.

**mousekeys-guard**, in the `mousekeys-guard/` folder, keeps that switch-on from being reverted. It is a LaunchAgent for the closed MacBook, not for the Mac that runs the watchdog. It idles on `log stream` and does nothing until System Settings logs Mouse Keys being switched on. 0.3 s later it force-quits System Settings and the Accessibility extension, waits two more seconds and checks every HID service for `MouseKeysStopsTrackpad`. All of them at 1 means the trackpad is ignored everywhere, which is the one reading that matches what the trackpad really does; it logs the result to `~/Library/Logs/mousekeys-guard.log`. Right after a boot the Mac can be so busy that the guard starts several seconds after you have already flipped the switch. So when it starts it also looks back 10 minutes: if the last Mouse Keys change was that switch-on and the Accessibility extension is still running, the dialog is still open and it closes it (logged as `switched on before the guard started`). The `MouseKeysStopsTrackpad` check is not proof either: on 2026-10-30 the guard saw the switch-on 6 s late, the dialog had already reverted it, and all services still read 1 while the trackpad was live. So the guard also watches the trackpad itself. With Mouse Keys really on it logs no touches at all; if it logs 100 in a minute, the guard posts a notification on the MacBook asking you to switch Mouse Keys off and on again (at most once every 10 minutes, logged as `trackpad live in clamshell mode`). The guard warns only when the MacBook is on AC power, has an external monitor, and reports its lid closed. If a faulty lid sensor reports an open lid while it is physically closed, explicitly run `mousekeys-guard assume-closed`. Run `mousekeys-guard detect-lid` when opening the lid to restore automatic detection. The guard still requires AC power and an external monitor, and `mousekeys-guard pause` always suppresses warnings. Run `mousekeys-guard resume` to re-enable them, or `mousekeys-guard status` to inspect the current mode. Install it on that Mac with `mousekeys-guard/install.sh`, remove it with `mousekeys-guard/uninstall.sh`. What stays manual: switching Mouse Keys on after each boot. The window closing by itself is the sign that the guard acted.

**What did not stop the touches**, each measured while a burst was running:

- "Ignore built-in trackpad when mouse or wireless trackpad is present" (`USBMouseStopsTrackpad`). The mice that UC mirrors from the other Mac do not count as a mouse. A real mouse plugged into the MacBook was not tried.
- A virtual mouse made with `IOHIDUserDeviceCreateWithProperties`, to make that setting apply: refused, also under `sudo` (it needs an Apple entitlement).
- Seizing the trackpad's HID devices (`kIOHIDOptionsTypeSeizeDevice`): the seize is granted and the touches go on.
- Powering the trackpad down with `MTDevicePowerSetEnabled`: not supported on this model.
- Disconnecting the built-in display in software, which is what BetterDisplay does: a full burst started 2.5 min after the lid was shut with the panel off, so the lit panel is not the cause. Switching the panel back on that way also failed (error 1001), so it is no way to keep the panel dark either.
- Hammerspoon or any event tap: they sit above the layer where UC notices the activity.

## Things that did not help

- **`killall universalcontrold`**: on Monterey that process does not exist. The process is called `UniversalControl`. Restarting it does not help a normal drop; it is only needed after a link storm or when it has bloated (see above).
- **Restarting `rapportd` and `UniversalControl` but not `sharingd` after a link failure**: it brings UC back within 2 s when the Macs are connected (12 of 12 link storm restarts), so it was tried as the first fix for [link failures](#when-the-link-itself-fails) on 5 Oct. It ran twice. The new `UniversalControl` rebuilt the link and waited for a push like the old one: one outage ended 47 s later, after `sharingd` was restarted too, and the other only with a push by hand.
- **`killall useractivityd`**: it ignores the signal (same PID before and after), so it has no effect.
- **Software KVMs (Barrier, Synergy)** as a replacement: problems with Accessibility (TCC) permissions, SSL certificates and mDNS on machines with several network interfaces. Not worth it.

**Tip that did help:** move Bluetooth keyboards and mice to a cable or a USB receiver. An old Bluetooth 4.0 radio shared with input devices misses more Continuity advertisements.

## Functional requirements

| ID | Requirement |
|---|---|
| FR-1 | Detect a Universal Control disconnect from the unified log within 5 s of it being logged. |
| FR-2 | Take no action if UC reconnects on its own within `UC_GRACE` seconds. |
| FR-3 | After `UC_GRACE` seconds down, restart `rapportd` and `sharingd`. |
| FR-4 | While still down, keep retrying with backoff: 60 s, 120 s, 300 s, then every 600 s. |
| FR-16 | Between the first and the second fix, restart `sharingd` alone 20 s after its last restart, unless UC has logged a `pending` or `connecting` peer since then. |
| FR-17 | When UC schedules a device expiration and has not canceled it 25 s later, restart `sharingd` alone, once per countdown and not within 20 s of another `sharingd` restart; log whether the drop was avoided. |
| FR-15 | On every fifth `rapportd` restart since `UniversalControl` started, restart `UniversalControl` in the same fix. |
| FR-13 | Hold any fix for 10 s after UC logs a `pending`, `connecting` or `glue receiving` peer, or `Device Available` while down, so a fix never severs a reconnection in progress. |
| FR-11 | Count rapport link activations per minute; above `UC_STORM_MAX`, restart `rapportd` and `UniversalControl`, at most once every 10 min. |
| FR-20 | Export the `com.apple.universalcontrol` per-host defaults 3 s after every connect; when UC logs `Configuration Changed: ... -> X:[]` while down and nothing restores it within 8 s, import the copy, restart `UniversalControl` and `sharingd`, once per outage. |
| FR-19 | Count input source switches (`Current Source Device`) per minute; at 20 or more, log a `tug-of-war` line and take no action. |
| FR-12 | Check `UniversalControl` memory once a minute; above `UC_MEM_MAX` MB, restart it, at most once every 10 min. |
| FR-14 | Restart `sharingd` when a new `sharingd` process advertises a Handoff key counter at or below the highest one seen before, or after 3 failed Handoff key requests within 2 min; at most twice every 10 min in total. |
| FR-5 | Reset the retry counter once UC reports a connected peer. |
| FR-6 | Log start, drop, fix and reconnection events with timestamps, and cap the log near 1 MB. |
| FR-7 | Optionally show a macOS notification on the first fix of an outage and once more when retries slow to every 10 min (`UC_NOTIFY`), with the UC Watchdog icon when the helper could be built. |
| FR-8 | Start at login and restart automatically if the process or the log stream dies. |
| FR-9 | Run as the logged-in user: no root, no third-party dependencies, only the tools that ship with macOS (bash 3.2). |
| FR-10 | Install and uninstall with a single command each. |

## Acceptance criteria

| ID | Given / When / Then |
|---|---|
| AC-1 | **Given** the watchdog is installed, **when** the user logs in, **then** `launchctl print gui/$(id -u)/local.uc-watchdog` shows `state = running` and the log shows `start`. |
| AC-2 | **Given** UC is connected, **when** the peer drops and comes back within 5 s, **then** the log shows `down` and `reconnected`, and no `fix`. |
| AC-3 | **Given** UC is connected, **when** the peer stays down for 5 s, **then** the log shows `fix #1 (rapportd+sharingd, ...)` and both daemons get new PIDs. |
| AC-4 | **Given** fix #1 did not bring UC back, **when** the peer stays down, **then** fixes #2, #3 and #4 follow about 1, 2 and 5 min after the previous one, and later ones every 10 min. |
| AC-12 | **Given** four fixes have happened since `UniversalControl` started, **when** the fifth one happens, **then** the log shows `fix #N (rapportd+sharingd+UniversalControl, ...)` and `UniversalControl` gets a new PID. |
| AC-10 | **Given** a fix is due, **when** UC logs a `pending`, `connecting` or `glue receiving` peer or `Device Available` and connects within 10 s, **then** the log shows `reconnected` and no further `fix`; if it does not connect, the fix happens 10 s after that line. |
| AC-8 | **Given** UC is connected, **when** `UniversalControl` logs more than `UC_STORM_MAX` `Activated: CLinkClient` lines within a minute, **then** the log shows `restart UniversalControl: link storm, ...`, `UniversalControl` and `rapportd` get new PIDs, and this does not repeat within 10 min. |
| AC-9 | **Given** UC is connected, **when** `UniversalControl` uses more than `UC_MEM_MAX` MB, **then** the log shows `restart UniversalControl: memory ...` and the new process uses under 50 MB. |
| AC-15 | **Given** UC is connected, **when** `UniversalControl` logs 20 or more `Current Source Device` lines within a minute, **then** the log shows `tug-of-war: input source switched between the Macs N times in 60s` and no process is restarted. |
| AC-16 | **Given** the link failed and a copy of the configuration exists, **when** UC logs `Configuration Changed: ... -> X:[]` and no `(connected)` follows within 8 s, **then** the log shows `restore link configuration ...`, `UniversalControl` and `sharingd` get new PIDs, and the per-host defaults hold the copied `ConfigurationID`. |
| AC-11 | **Given** `sharingd` logs `Not wrapping key as wrapping key is unavailable` 3 times within 2 min, **when** the third line arrives, **then** the log shows `restart sharingd: Universal Clipboard stuck, ...` and `sharingd` gets a new PID; this happens at most twice within 10 min. |
| AC-13 | **Given** `sharingd` advertised with counter N and was then restarted, **when** the new process first advertises with a counter at or below N, **then** the log shows `restart sharingd: Handoff key counter went back from N to ...` and `sharingd` gets a new PID. |
| AC-5 | **Given** a fix happened, **when** UC reconnects, **then** the log shows `reconnected after Ns` and the next drop starts again from `fix #1`. |
| AC-6 | **Given** the `log stream` process is killed, **when** the watchdog notices (within 5 s), **then** it exits and launchd starts a new instance within 30 s. |
| AC-7 | **Given** the watchdog is installed, **when** the user runs `./uninstall.sh`, **then** the agent is no longer loaded and its plist and script are gone. |

## Compatibility

| macOS | Status |
|---|---|
| Monterey 12.7.x (OCLP, iMac 2013) | Tested, works |
| Ventura, Sonoma, Sequoia and later | Not tested yet. The log wording may differ. |

If you try it on another version, please open an issue with your macOS version, your Mac models, and a few lines from:

```bash
log stream --style compact --predicate 'process == "UniversalControl" AND category == "CONN"'
```

captured while a disconnect happens.

## FAQ

**Is it safe?** It only restarts user-level Apple processes (`rapportd`, `sharingd`, `UniversalControl`) that macOS restarts by itself right away. It changes no system files and needs no root.

**Does it use battery or CPU?** Almost none. It waits on `log stream` and wakes every 5 s only to check a timer.

**Will it keep restarting things while my MacBook is closed or off?** Only with backoff, at most once every 10 minutes once the retries are used up, and without more notifications. It does nothing while UC is connected.

**Does it fix Sidecar or AirDrop?** It is built and tested for Universal Control only. Restarting `sharingd` can also wake up AirDrop and Handoff, but that is a side effect.

**Copy and paste between the Macs is not working.** See [Copy and paste is stuck: manual recovery](#copy-and-paste-is-stuck-manual-recovery) for the restart command, verification steps and diagnostic logs.

**Copy and paste between the Macs stopped working right after a fix.** `sharingd` came back with a Handoff key counter lower than the one it was using (see [Universal Clipboard stuck after a sharingd restart](#universal-clipboard-stuck-after-a-sharingd-restart)). The watchdog normally notices it on the first advertisement of the new `sharingd` and restarts it at once; failing that, it does so after the other Mac has asked for the key three times, usually within a minute of your first copy. Look for a `restart sharingd` line in the log. To do it by hand: `killall sharingd`.

**The pointer keeps jumping back to this Mac although the link is up.** Look for `tug-of-war` lines in the log. If there are any, the other Mac is reporting input of its own. On a MacBook that is used closed, check whether macOS knows the lid is shut: see [Possible bug: a closed MacBook that macOS still sees as open](#possible-bug-a-closed-macbook-that-macos-still-sees-as-open).

## License

[MIT](LICENSE)
