# kobo-bluetooth-reconnect

Automatically reconnects your Kobo Bluetooth Remote after the device wakes from sleep. No menu navigation required.

---

### The Problem

Every time a Kobo goes to sleep it drops the Bluetooth connection to the paired remote. To use the remote after waking you have to navigate to **Settings → Bluetooth Connection** and tap the saved remote entry to reconnect it manually.

---

### The Fix

A lightweight background script that detects when the Kobo wakes from sleep and automatically reconnects the remote. It finds your remote automatically from the existing pairing data, even if the Kobo has renamed it. No MAC address configuration needed.

---

### How It Works

#### Basic

When your Kobo wakes from sleep, the script notices the wake and immediately sends reconnect commands to the remote. This happens in the background within a few seconds of waking. If the remote does not respond right away (for example because it has gone to sleep itself), the script keeps retrying for about 30 seconds after each wake (up to four attempts), so pressing a button on the remote during that window is enough to bring it back. After that it stops until the next wake, so it never gets in the way of the Kobo's own Bluetooth screen.

#### Technical

The mod installs two files. A udev rule at `/etc/udev/rules.d/97-bt-reconnect.rules` fires whenever the onboard storage partition (`mmcblk0p12` on the Libra Colour) mounts during boot, which launches the main script at `/usr/local/Kobo/bt-reconnect.sh`. On startup the script reads `/data/misc/bluedroid/bt_config.conf` (Kobo's MediaTek Bluetooth pairing database) and finds the MAC address of the paired remote. It looks for a paired input device rather than for the name Kobo Remote, because the Kobo sometimes renames the remote in that database (to what looks like its serial number), and older versions took that rename to mean the remote had been unpaired. It converts that MAC to the D-Bus object path format used by Kobo's MTK Bluetooth stack. The script detects sleep on its own: it runs a short timed loop, and if a single pass of that loop takes far longer than it should, the device must have been suspended, so the script treats that moment as a wake. On every wake (boot counts as one) it fires a burst of direct connect commands at the remote via `com.kobo.mtk.bluedroid`, then keeps retrying at a slower pace for a short window, by default 30 seconds and at most four attempts, before standing down completely until the next wake. The limits are deliberate. The Bluetooth service handles one request at a time, so a script that retries indefinitely can make it stop answering the Kobo's own Bluetooth screen, leaving a reboot as the only way to pair or connect by hand. A supervised `dbus-monitor` process also writes Bluetooth events to a temp file. If the remote is spotted advertising there the script connects immediately rather than waiting for the next retry, and if the Kobo's own Bluetooth screen starts a connection the script holds off for a few seconds instead of competing with it. Every attempt and result is logged in `/tmp/bt-reconnect.log` and the cycle resets ready for the next wake. The pairing database is read again after every wake and whenever the remote disconnects, so re-pairing the remote (even under a new address) is picked up automatically. If the remote is not paired at all, or the database is briefly unreadable during early boot, the script waits and keeps checking instead of giving up. If more than one remote is paired, the most recently paired one is used, unless the `PIN_MAC` setting names a specific one. Key events (connects, disconnects, renames and errors) are also appended to a small history file on the visible storage, where they survive reboots.

---

### Compatibility

| Device | Status |
|---|---|
| Kobo Libra Colour | Confirmed working (firmware 4.45.23697) |
| Kobo Clara BW | Untested |
| Kobo Clara Colour | Untested |
| Kobo Elipsa 2E | Untested |
| Kobo Sage | Untested |
| Kobo Libra 2 | Untested |

> This mod requires the MTK Bluetooth stack used in Kobo devices released from approximately 2023 onwards. Older Kobo devices (i.MX6 platform) use a different Bluetooth stack and are **not** supported.
>
> The udev rule looks for the storage partition by the name it has on the Libra Colour (`mmcblk0p12`). If another model names it differently, the script will not start on boot.
>
> If you test this on a device not listed here please open an issue and report your results so the table can be updated.

---

### Files: What Gets Installed and What They Are For

| File | Purpose |
|---|---|
| `/usr/local/Kobo/bt-reconnect.sh` | The main script that detects wake from sleep and reconnects the remote |
| `/etc/udev/rules.d/97-bt-reconnect.rules` | A udev rule that automatically launches the script on every boot. Using a udev rule rather than modifying the system boot script means the mod survives firmware updates |

The following temporary files are created by the script while it is running and are automatically removed on reboot:

| File | Purpose |
|---|---|
| `/tmp/bt-reconnect.log` | Log of all script activity, useful for troubleshooting |
| `/tmp/bt-reconnect.pid` | PID file that prevents duplicate copies of the script from running |
| `/tmp/bt-dbus.log` | Temporary capture of Bluetooth D-Bus events used to detect the remote |

One small file is also kept on the visible part of the Kobo's storage, where it survives reboots:

| File | Purpose |
|------|---------|
| `.adds/kobo-bluetooth-reconnect/history.txt` | A short log of connects, disconnects, wakes and errors. Open it over USB (with hidden items shown) to troubleshoot without SSH |

---

## Prerequisites

- Your Kobo Remote must be paired via **Settings → Bluetooth Connection** before installing. It does not need to be actively connected, just paired.
- SSH is only required for the Manual Install and Manual Uninstall methods. More on that below.

---

## Automatic: No SSH Required

### Auto Install

Updating from an older version of this mod? Follow these same steps. The new files overwrite the old ones, so there is no need to uninstall first.

**Step 1** Make sure your Kobo Remote is paired via **Settings → Bluetooth Connection**.

**Step 2** Connect your Kobo to your computer via USB.

**Step 3** Open the `.kobo` folder on your Kobo's storage.
- On Windows: enable **Show hidden items** in File Explorer
- On Mac: press `Cmd + Shift + .` to show hidden folders

**Step 4** Copy `KoboRoot.tgz` from the `Auto Install` folder into the `.kobo` folder on your device.

**Step 5** Safely eject the Kobo from your computer. The Kobo will reboot and install the mod automatically.

**Step 6** Test the mod by putting the Kobo to sleep for at least 20 seconds, then waking it. The remote should reconnect on its own within a few seconds. If the remote itself has gone to sleep, press one of its buttons within 30 seconds of waking the Kobo.

---

### Auto Uninstall

**Step 1** Connect your Kobo to your computer via USB.

**Step 2** Open the `.kobo` folder on your Kobo's storage.
- On Windows: enable **Show hidden items** in File Explorer
- On Mac: press `Cmd + Shift + .` to show hidden folders

**Step 3** Copy `KoboRoot.tgz` from the `Auto Uninstall` folder into the `.kobo` folder on your device.

**Step 4** Safely eject. The Kobo will reboot and remove all mod files automatically.

The history folder `.adds/kobo-bluetooth-reconnect` on the visible storage is not removed automatically. If you want it gone too, connect via USB and delete that folder.

---

## Manual Install and Uninstall: SSH Required

### Enabling SSH

SSH lets you connect to your Kobo's command line from your computer. You will need this for the manual install and uninstall methods.

**Step 1** Connect your Kobo to your computer via USB.

**Step 2** Open the `.kobo` folder on your Kobo's storage.
- On Windows: enable **Show hidden items** in File Explorer
- On Mac: press `Cmd + Shift + .` to show hidden folders

**Step 3** Find the file named `ssh-disabled` and rename it to `ssh-enabled`.

**Step 4** Safely eject the Kobo from your computer and restart it.

**Step 5** Find your Kobo's IP address at **Settings → Device information**.

**Step 6** Connect via SSH:
- **Mac/Linux:** open Terminal and run:
  ```sh
  ssh root@<your-kobo-ip>
  ```
- **Windows:** download and open [PuTTY](https://www.putty.org/), enter your Kobo's IP address in the Host Name field, and click Open. Log in as `root`.

You may be prompted to set a password on first connection. If you ever lose the password, disabling and re-enabling SSH should allow you to set a new one.

---

#### Manual Install

The manual install uses `wget` to download both files directly to your Kobo over the internet. Your Kobo must be connected to Wi-Fi.

**Step 1** Enable SSH (see above) and connect to your Kobo.

**Step 2** The following command will download the main reconnect script and save it to the correct location on your Kobo:
```sh
wget -O /usr/local/Kobo/bt-reconnect.sh https://raw.githubusercontent.com/xriri/kobo-bluetooth-reconnect/main/Manual%20Install/bt-reconnect.sh
```

**Step 3** The following command will give the Kobo permission to run the script:
```sh
chmod +x /usr/local/Kobo/bt-reconnect.sh
```

**Step 4** The following command will download the udev rule and save it to the correct location. This rule tells the Kobo to automatically start the reconnect script on every boot:
```sh
wget -O /etc/udev/rules.d/97-bt-reconnect.rules https://raw.githubusercontent.com/xriri/kobo-bluetooth-reconnect/main/Manual%20Install/97-bt-reconnect.rules
```

**Step 5** The following command will reboot the Kobo. This makes the udev rule take effect and confirms the script starts correctly on boot:
```sh
reboot
```

**Step 6** Once the Kobo has rebooted, test the mod by putting it to sleep for at least 20 seconds, then waking it. The remote should reconnect on its own within a few seconds. If the remote itself has gone to sleep, press one of its buttons within 30 seconds of waking the Kobo.

If the remote does not reconnect see the [Checking the Log](#checking-the-log) and [Troubleshooting](#troubleshooting) sections below.

---

#### Manual Uninstall

**Step 1** Connect to your Kobo via SSH.

**Step 2** The following command will remove the udev rule so the script no longer launches on boot:
```sh
rm -f /etc/udev/rules.d/97-bt-reconnect.rules
```

**Step 3** The following command will remove the reconnect script:
```sh
rm -f /usr/local/Kobo/bt-reconnect.sh
```

**Step 4** The following commands will remove the temporary files and the history folder created by the script:
```sh
rm -f /tmp/bt-reconnect.log
rm -f /tmp/bt-reconnect.pid
rm -f /tmp/bt-dbus.log
rm -rf /mnt/onboard/.adds/kobo-bluetooth-reconnect
```

**Step 5** The following command will reboot the Kobo. This stops all running processes related to the mod and confirms everything has been cleanly removed:
```sh
reboot
```

---

## Checking the Log

The following command will display the log file:
```sh
cat /tmp/bt-reconnect.log
```

If you would rather not use SSH, connect the Kobo to your computer with USB, show hidden items, and open `.adds/kobo-bluetooth-reconnect/history.txt` instead. It contains the same key events and survives reboots.

A successful run looks like this:
```
Sun Jul  5 09:12:44 PDT 2026: bt-reconnect v3.2 started
Sun Jul  5 09:12:44 PDT 2026: Found remote AA:BB:CC:DD:EE:FF, listed as 'Kobo Remote'
Sun Jul  5 09:12:44 PDT 2026: Using device path: /org/bluez/hci0/dev_AA_BB_CC_DD_EE_FF
Sun Jul  5 09:12:44 PDT 2026: Startup: treating boot as a wake event
Sun Jul  5 09:12:47 PDT 2026: Connect attempt (wake burst, 3 left): method return sender=:1.841 -> dest=:1.1167 reply_serial=2
Sun Jul  5 09:12:50 PDT 2026: Connected!
Sun Jul  5 09:12:52 PDT 2026: Remote is connected
Sun Jul  5 10:03:18 PDT 2026: (3 brief background wakes before this one, nothing to do, not logged)
Sun Jul  5 10:03:18 PDT 2026: Wake detected (loop gap 2841s)
Sun Jul  5 10:03:20 PDT 2026: Remote disconnected
Sun Jul  5 10:03:21 PDT 2026: Connect attempt (wake burst, 3 left): method return sender=:1.841 -> dest=:1.1167 reply_serial=2
Sun Jul  5 10:03:24 PDT 2026: Connected!
Sun Jul  5 10:03:26 PDT 2026: Remote is connected
```

Common result messages after a connect attempt:

| Result | Meaning |
|---|---|
| `method return ...` | Connect command accepted, success |
| `Error org.bluez.Error.Failed: connection failed` | Remote not reachable yet, often because it is asleep. The script will retry |
| `Error org.freedesktop.DBus.Error.UnknownObject` | Remote not currently visible to the Bluetooth stack. The script will retry |
| `Error org.bluez.Error.AuthenticationFailed` | The Bluetooth service refused the stored pairing. Usually temporary, see Troubleshooting |
| `Error org.freedesktop.DBus.Error.NoReply` | The Bluetooth service did not answer in time. The connection often completes a few seconds later anyway, so the script keeps checking before it tries again |

The Kobo sometimes wakes itself for a few seconds while asleep. Those wakes are not logged one by one; the next real wake mentions how many there were.

---

## Settings

If the remote is not connecting reliably you can adjust the variables near the top of `/usr/local/Kobo/bt-reconnect.sh` via SSH:

```sh
WAIT_BEFORE_CONNECT=3    # seconds to wait after seeing remote before attempting connection
WAIT_AFTER_CONNECT=3     # seconds to wait after connection attempt before checking success
RETRY_DELAY=2            # main loop interval while disconnected
IDLE_DELAY=5             # main loop interval while connected
DORMANT_DELAY=10         # main loop interval once the script has stood down

WAKE_GAP=15              # a loop pause longer than this means the Kobo slept
WAKE_BURST_ATTEMPTS=4    # direct connect attempts fired after each wake
WAKE_ACTIVE_SECS=30      # start no new attempts this many seconds after a wake
MAX_ATTEMPTS_PER_WAKE=4  # hard cap on connect attempts per wake
MIN_ATTEMPT_GAP=8        # never fire two attempts closer together than this
KEEPALIVE_INTERVAL=20    # spacing of the slower retries inside the window
ATTEMPT_TIMEOUT_MS=8000  # how long to wait for the Bluetooth service to answer
NOREPLY_GRACE=10         # after a timed-out attempt, keep checking this long before retrying
HOLD_OFF_SECS=15         # pause this long when the Kobo's Bluetooth screen starts a connection
PIN_MAC=""               # set to one remote's address to only ever use that one
CONFIG_POLL=10           # how often to re-check the pairing database when no remote is paired

ENABLE_DISCOVERY=0       # 1 = ask the Bluetooth stack to scan after each wake
FORCE_BT_ON=0            # 1 = power the Bluetooth adapter back on if it is off
```

`WAKE_ACTIVE_SECS` and `MAX_ATTEMPTS_PER_WAKE` are the two that matter most. Together they decide how long the script is willing to bother the Bluetooth service after a wake before it stands down and leaves it alone. Raising them is not a free win: the Bluetooth service handles one request at a time, and a script that keeps retrying can make it stop answering the Kobo's own Bluetooth screen as well.

Increase `WAIT_BEFORE_CONNECT` if you see repeated `connection failed` errors in the log. Set `ENABLE_DISCOVERY=1` if you want the script to ask the stack to scan after each wake. Scanning and connecting compete for the same radio, so this is off by default. Set `FORCE_BT_ON=1` if you use airplane mode and want the script to switch Bluetooth back on by itself. Keep in mind that this works against the point of airplane mode and may use more battery.

### Pausing the script

To make the script leave Bluetooth completely alone without uninstalling it, create this file over SSH:
```sh
touch /tmp/bt-reconnect-off
```
Delete it to resume:
```sh
rm /tmp/bt-reconnect-off
```
This is useful if the Kobo's own Bluetooth screen is being uncooperative and you want to pair or connect by hand. The file lives in temporary storage, so a reboot always resumes normal operation.

---

## Troubleshooting

**Remote not connecting after wake**

The following command will display the log file which may help identify the problem:
```sh
cat /tmp/bt-reconnect.log
```
Every sleep and wake should produce a `Wake detected` line. If you see repeated `connection failed` errors after it, the remote itself is probably asleep, so press one of its buttons, then sleep and wake the Kobo to get a fresh round of attempts. If that still does not help, try increasing `WAIT_BEFORE_CONNECT` in the script. See the Settings section above.

---

**"authentication failed" repeated in the log**

The Bluetooth service refused the stored pairing. This is usually temporary rather than a broken pairing: letting the Kobo sleep and waking it again often clears it, and the script gives up on its own after a few attempts so the stack is left free. If it happens on every wake for days, forget the remote in **Settings → Bluetooth Connection** and pair it again.

---

**"Gave up after N attempts" in the log**

Normal and intentional. The script only tries for a short window after each wake, then stands down until the next one. Sleep the Kobo and wake it again to get a fresh round of attempts.

---

**The Kobo's own Bluetooth screen stops responding**

Pair, connect and forget all stop working, and only a reboot fixes it. The Bluetooth service handles one request at a time, so anything hammering it with connect attempts can lock everyone else out, including Nickel. Pause the script first and try again:
```sh
touch /tmp/bt-reconnect-off
```
If that frees the Bluetooth screen, lower `MAX_ATTEMPTS_PER_WAKE` or `WAKE_ACTIVE_SECS` in the settings. Remember to delete the pause file afterwards.

---

**"Bluetooth adapter is off" in the log**

Bluetooth stayed switched off for more than 30 seconds while the Kobo was awake, usually because of airplane mode. (It is normal for Bluetooth to be off for a few seconds after every wake, so that alone is not reported.) Turn Bluetooth back on, or set `FORCE_BT_ON=1` in the settings to have the script do it automatically.

---

**"StartDiscovery not accepted" in the log**

Harmless. This only appears if you set `ENABLE_DISCOVERY=1`. Some firmware versions do not let the script start a Bluetooth scan, and the direct connect attempts work without it. Set `ENABLE_DISCOVERY` back to `0` in the settings to silence the message.

---

**"No paired Bluetooth remote found" in the log**

The remote is not paired. Pair it via **Settings → Bluetooth Connection**. No reboot is needed: the script checks the pairing database every 10 seconds and starts using the remote as soon as it appears.

---

**"is now listed as" a different name in the log**

Harmless. The Kobo sometimes renames the remote in its pairing database, and you may see the same odd name (a string of letters and numbers) in **Settings → Bluetooth Connection**. The script follows the remote by its address, so the name does not matter to it.

---

**Two remotes paired**

The script uses the most recently paired one. To make it always use a specific remote, put that remote's address (shown in the log as `Found remote ...`) into the `PIN_MAC` setting.

---

**Script not running after reboot**

The following command will check whether the udev rule that launches the script is present:
```sh
cat /etc/udev/rules.d/97-bt-reconnect.rules
```
If the file is missing, repeat the install.

---

**Does the mod survive a Kobo firmware update?**

Yes. Firmware updates overwrite `/etc/init.d/rcS` but do not touch files in `/usr/local/Kobo/` or udev rules in `/etc/udev/rules.d/`. The mod will continue working after any firmware update without any action required.

---

## Contributing

Pull requests welcome. If you test this on a device not in the compatibility table please open an issue with your device model and firmware version.

---

## License

MIT
