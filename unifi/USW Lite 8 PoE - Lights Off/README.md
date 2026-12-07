# UniFi USW-Lite-8-PoE — LED Off

Disable the Ethernet activity LEDs and the PoE LEDs of a Ubiquiti UniFi **USW-Lite-8-PoE**, while retaining Ethernet switching, PoE power delivery and the normal UniFi PoE management configuration.

This project uses the switch's existing BusyBox utilities, native firmware loader and configuration storage. It does not require Python, a cross-compiler, custom executables, a modified Linux kernel or a pre-patched firmware image. The PoE firmware patch is generated locally from the original firmware already present on the switch.

**Current release:** `1.0.0-rc3` — tested on the hardware and firmware profile below, including automatic application after a software reboot. This is an unofficial hardware-specific modification, not a Ubiquiti-supported feature.

> [!WARNING]
> The PoE modification reloads the firmware of the power-sourcing equipment (PSE) controller. It interrupts power to connected PoE devices and temporarily resets the controller's power budget and port configuration. The manager restores and validates those settings before declaring success. Active PoE ports are intentionally allowed; this is not a guarantee of safe operation with every attached device or load. Perform the initial tests in a supervised maintenance window, preferably with PoE loads disconnected, and use an SSH connection that does not depend on a PoE-powered access point connected to this switch.
>
> Modifying the PSE firmware may affect device support, warranty and electrical safety. Normal low-load operation has been tested; overload, short-circuit and thermal protection, high-load operation and long-term reliability have not been independently validated. Never deliberately short or overload a port to test this patch. Use at your own risk.

## Table of contents

- [What this project changes](#what-this-project-changes)
- [Compatibility](#compatibility)
- [Quick start](#quick-start)
- [Persistent installation](#persistent-installation)
- [How it works](#how-it-works)
- [Management commands](#management-commands)
- [Validation and acceptance testing](#validation-and-acceptance-testing)
- [Recovery and troubleshooting](#recovery-and-troubleshooting)
- [Disable or uninstall](#disable-or-uninstall)
- [Limitations and tested status](#limitations-and-tested-status)

## What this project changes

The USW-Lite-8-PoE has separate mechanisms for its system/status LED, Ethernet activity LEDs and PoE indicators. Disabling the system LED through the UniFi controller does not necessarily turn off the other indicators.

| LED | Solution | Persistence mechanism |
| --- | --- | --- |
| System/status LED | Disable the device LED in UniFi Network | Controller-managed device configuration |
| Ethernet link/activity LEDs | `/usr/bin/swctrl led set off` | Native cron job, once per minute |
| PoE port LEDs | Patch the RTL8238B MCU firmware's serial LED data | Native cron job; at most one automatic firmware reload per Linux boot |

The activity LED workaround can be used independently of the PoE patch. The PoE patch does **not** disable PoE power delivery to turn off the indicator.

## Compatibility

The supplied scripts deliberately target the exact firmware/driver combination that was reverse-engineered and tested. Do not remove the compatibility checks to force installation on a different switch.

| Component | Tested profile |
| --- | --- |
| Switch | USW-Lite-8-PoE (not the USW-Flex-Mini or other UniFi models) |
| System ID | `ed55` |
| Board BOM | `00100430` |
| Board revision | `48` (observed on the test unit) |
| UniFi device firmware | `7.6.11.17272` (displayed as `7.6.11`) |
| Linux kernel | `4.4.153` |
| BusyBox | `1.25.1` |
| PSE controller | Realtek RTL8238B, I²C bus `0`, address `0x20` |
| Reported controller identity | `chip_id=0x40`, `manufacture=0x3a`, `fw_ver=14` |
| PoE ports / total power budget | Four ports / 52 W |
| Stock MCU image | `/lib/firmware/pse_fw`, 22,096 bytes |
| Driver | `/lib/modules/4.4.153/rtl8238b.ko` |

The compatibility gate checks the system ID, BOM, exact stock image and driver SHA-256 hashes, required commands, I²C device and `poed` init configuration. The displayed UniFi version and board revision are descriptive test-profile information, not separate version checks in rc3. Runtime health checks additionally validate the expected MCU identity, voltage, power bank and budget.

Expected SHA-256 hashes:

```text
Stock pse_fw:
9a46c519300de6d39e2feaa1897136a5837b0d3ae8bb529d7c3d0af0d4c9dfb3

Patched pse_fw:
b1bf7378c0255ff8c74ba54c600ceb71cd7a0bed37457fc7bb7eda74ae0c084a

rtl8238b.ko:
0f0b95d76349c4a74e9724244c36d1e564153f4dc51630c59c7b86cb88fce5d0
```

A firmware update that changes the checked files or paths will prevent the patch from being applied. This is intentional. The alternative MCU image `pse_fw_c` is not supported by this patch. Other hardware revisions and firmware versions require separate analysis and testing.

## Quick start

### Prerequisites

- Administrative access to UniFi Network and SSH access to the switch.
- An SSH shell with UID 0 (verify with `id -u`). The SSH account name depends on your UniFi configuration.
- The two shell scripts from this repository: `poe-led.sh` and `patch-firmware.sh`.
- A maintenance window and an independent management connection.
- A backup of the current switch configuration before committing changes to flash.

The commands below are run on the switch unless marked **workstation**. Do not run these commands while a firmware upgrade, provisioning operation or another PoE firmware test is in progress.

### 1. Disable the system/status LED

In UniFi Network, select the switch under **UniFi Devices**, open its device settings and turn the LED setting off. The exact menu labels depend on the Network application version.

This is the standard controller-managed configuration; the scripts do not change it.

### 2. Disable the Ethernet activity LEDs

Connect to the switch through SSH and run:

```sh
/usr/bin/swctrl led set off
```

The Ethernet activity LEDs should turn off immediately. This command does not reliably control the separately managed PoE LEDs on the tested switch.

To restore the Ethernet LED behavior manually:

```sh
/usr/bin/swctrl led set on
```

The `off` setting may be lost at reboot or during reconfiguration. See [Persistent installation](#persistent-installation) to reapply it automatically.

### 3. Install the PoE LED scripts

**Workstation:** from the repository directory, replace the example SSH target with your own switch account and IP address:

```sh
SSH_TARGET='your-ssh-user@192.0.2.10'
scp -O poe-led.sh patch-firmware.sh "$SSH_TARGET:/tmp/"
ssh "$SSH_TARGET"
```

`-O` selects the legacy SCP protocol, which may be required by the switch's SSH implementation. The example IP address is a documentation address; use your switch's actual management IP.

**Switch:**

```sh
id -u
mkdir -p /etc/persistent/poe-led
chmod 700 /etc/persistent/poe-led
cp /tmp/poe-led.sh /tmp/patch-firmware.sh /etc/persistent/poe-led/
cd /etc/persistent/poe-led
chmod 700 poe-led.sh patch-firmware.sh
```

Ensure there are no older experimental firmware loaders scheduled in cron or running concurrently. This manager uses its own lock; it cannot protect against unrelated scripts issuing raw I²C commands.

Installing files in `/etc/persistent` alone does not commit them to flash. The following steps intentionally leave automatic execution disabled until the manual test succeeds.

### 4. Validate before applying

Run the following checks and stop if any command fails:

```sh
/bin/sh -n poe-led.sh &&
/bin/sh -n patch-firmware.sh &&
./poe-led.sh version &&
./poe-led.sh disable &&
./poe-led.sh verify &&
./poe-led.sh health
```

Expected output includes:

```text
poe-led 1.0.0-rc3
Compatibility: OK (system ID, BOM, stock and driver hashes)
HEALTH: basic runtime checks passed (not an electrical safety certification)
```

You can optionally test the firmware generator separately. This changes only a temporary file, not the MCU:

```sh
./patch-firmware.sh /lib/firmware/pse_fw /tmp/pse_fw_led_off
sha256sum /tmp/pse_fw_led_off
```

The generated image must have the patched SHA-256 listed in [Compatibility](#compatibility). The generator accepts an already existing image only if its hash is correct; it refuses to overwrite an unexpected file.

### 5. Apply the PoE LED patch

```sh
./poe-led.sh apply &&
./poe-led.sh health &&
./poe-led.sh status
```

The manager writes its detailed operation log to RAM:

```sh
tail -n 100 /tmp/poe-led/execution.log
```

Expected result:

```text
SUCCESS: patched firmware applied and PoE configuration restored
```

The status command should report `current: patched`. Visually verify that the physical PoE LED is off, and confirm that the attached device is operational after the power interruption. The manager's status marker records a confirmed upload and successful restoration; it does not directly read back the running MCU program or sense the physical LED.

Calling `apply` again should print:

```text
Already recorded as patched in this boot; no upload
```

If the first operation fails, stop and follow [Recovery and troubleshooting](#recovery-and-troubleshooting). Do not clear the lock or repeat the firmware upload blindly.

## Persistent installation

The switch's root filesystem is reconstructed during boot. The tested method stores the scripts in `/etc/persistent` and uses the switch's native `cron.*` configuration keys in `/tmp/system.cfg`. `cfgmtd` commits the configuration and persistent files to flash.

Only perform this section after the manual tests have succeeded.

### 1. Back up the current configuration

```sh
cp /tmp/system.cfg /tmp/system.cfg.pre-led
tar -czf /tmp/persistent-pre-led.tar.gz -C /etc persistent
```

**Workstation:** copy both backups off the switch before proceeding (temporary files disappear on reboot):

```sh
scp -O "$SSH_TARGET:/tmp/system.cfg.pre-led" .
scp -O "$SSH_TARGET:/tmp/persistent-pre-led.tar.gz" .
```

These backups may contain sensitive device configuration or credentials. Store them securely; **do not commit them to GitHub**.

### 2. Configure native cron

Check the existing configuration and scheduler first:

```sh
grep '^cron\.' /tmp/system.cfg
crontab -l
id -un
```

If cron has not been configured, `crontab -l` may report that `/etc/crontabs` does not exist. That was observed on the test switch.

Use the following configuration as an example. Replace `YOUR_SSH_USER` with an existing user whose UID is 0. For a fresh cron configuration, append the example once. If `cron.*` keys already exist, **merge the jobs using unused indices and preserve existing jobs**; do not append duplicate keys or overwrite unrelated configuration.

```ini
cron.status=enabled
cron.1.status=enabled
cron.1.user=YOUR_SSH_USER
cron.1.job.1.status=enabled
cron.1.job.1.schedule=* * * * *
cron.1.job.1.cmd=/usr/bin/swctrl led set off >/dev/null 2>&1
cron.1.job.2.status=enabled
cron.1.job.2.schedule=* * * * *
cron.1.job.2.cmd=/bin/sh /etc/persistent/poe-led/poe-led.sh auto
```

For example, on a switch with **no existing `cron.*` keys**, the following guarded command appends the configuration using the current root-equivalent SSH account name:

```sh
if grep -q '^cron\.' /tmp/system.cfg; then
    echo 'Existing cron configuration found; merge manually.'
elif [ "$(id -u)" != 0 ]; then
    echo 'Root privileges required.'
else
    CRON_USER=$(id -un)
    cat >> /tmp/system.cfg <<EOF_CRON
cron.status=enabled
cron.1.status=enabled
cron.1.user=$CRON_USER
cron.1.job.1.status=enabled
cron.1.job.1.schedule=* * * * *
cron.1.job.1.cmd=/usr/bin/swctrl led set off >/dev/null 2>&1
cron.1.job.2.status=enabled
cron.1.job.2.schedule=* * * * *
cron.1.job.2.cmd=/bin/sh /etc/persistent/poe-led/poe-led.sh auto
EOF_CRON
fi
```

For an activity-only installation, include job 1 and omit job 2 and the PoE auto-enable step. If using a different cron group or job index, adjust the examples accordingly.

The existing native scheduler will run the first job every minute. The second job also runs every minute, but the firmware manager checks readiness, boot state and its attempt marker, so it does not reload the MCU every minute.

### 3. Enable automatic PoE patching

```sh
cd /etc/persistent/poe-led
./poe-led.sh verify &&
./poe-led.sh health &&
./poe-led.sh enable &&
./poe-led.sh status
```

`enable` creates an `enabled` marker beside the scripts. It does not itself configure cron, load firmware or commit anything to flash. If validation fails, do not continue to the flash-save step.

The expected installation layout is:

```text
/etc/persistent/poe-led/
├── enabled
├── patch-firmware.sh
└── poe-led.sh
```

No firmware image or compiled executable needs to be stored there. The two scripts occupy approximately 30 KiB before filesystem overhead on the tested release.

### 4. Commit to persistent flash storage

Check the configuration one more time:

```sh
grep '^cron\.' /tmp/system.cfg
ls -la /etc/persistent/poe-led
```

On the tested device, the `cfg` MTD partition is 1 MiB. This is nominal capacity, not free space; it also contains other configuration data. Check storage and keep the installation small.

Use the native configuration writer, with the syntax tested on this switch:

```sh
cfgmtd -w -p /etc -t 1 -f /tmp/system.cfg
```

Check for errors before rebooting. Do not write directly to `/dev/mtd*`, overwrite a kernel partition or repeatedly save flash from cron. Retain the off-device backup.

Initially, leave the backup configuration (`-t 2`) untouched. Exact backup/rotation behavior can vary, so do not assume the previous configuration slot is guaranteed to remain unchanged. After a successful reboot and preferably a supervised cold-boot test, you may explicitly save the verified configuration to the backup slot:

```sh
cfgmtd -w -p /etc -t 2 -f /tmp/system.cfg
```

This last command is optional and should not be run before acceptance. Make sure `/tmp/system.cfg` still contains the intended cron entries and the desired persistent files are present.

### 5. Reboot and verify automatic operation

```sh
reboot
```

Reconnect over SSH. The PoE manager waits for at least 180 seconds of Linux uptime and for the normal PoE services to be ready. With a one-minute cron interval, an eligible automatic invocation will typically occur during the next minute after readiness; it may be later if the device is not ready.

```sh
cd /etc/persistent/poe-led
ls -la
grep '^cron\.' /tmp/system.cfg
pidof crond
crontab -l
./poe-led.sh status
./poe-led.sh health
tail -n 80 /tmp/poe-led/execution.log
```

Expected status after a successful automatic application:

```text
Automatic mode: enabled
boot-id: <unique Linux boot ID>
attempted: auto patched
current: patched
Log: /tmp/poe-led/execution.log
```

Confirm that both activity LEDs and PoE LEDs remain off (with the system LED disabled in UniFi Network), that the attached device functions normally, and that only one automatic upload was confirmed:

```sh
grep -c 'Firmware upload confirmed' /tmp/poe-led/execution.log
```

For a boot with only the automatic application and no subsequent manual restore/apply operations, this should be `1`. A new Linux boot may cause an additional power interruption even if the PoE MCU retained the patched code during a warm reboot.

## How it works

### Overview

```mermaid
flowchart TD
    A[Original UniFi boot and PoE initialization] --> B[Native cron every minute]
    B --> C[swctrl led set off]
    B --> D[poe-led.sh auto]
    C --> E[Ethernet activity LEDs off]
    D --> F{Enabled, ready, compatible, not attempted?}
    F -- No --> G[Skip or record blocked state]
    F -- Yes --> H[Generate and validate local MCU image]
    H --> I[Pause poed and kernel monitoring]
    I --> J[Clear warm-boot bit using masked byte write]
    J --> K[Native firmware loader]
    K --> L[Restore 52 W hardware budget]
    L --> M[Restart poed and restore port configuration]
    M --> N{Health and port baseline checks pass?}
    N -- Yes --> O[Record patched state for this boot]
    N -- No --> P[Retain failed state and require recovery]
    O --> Q[PoE LED off; normal PoE management active]
```

### Ethernet activity LED control

`swctrl led set off` uses the existing switch control utility. On the tested USW-Lite-8-PoE, it suppresses the Ethernet activity indicators but leaves the separately driven PoE indicator illuminated. The native cron job periodically reapplies the setting. No switch firmware bytes are changed for this workaround.

### PoE controller architecture

The switch's PoE power-sourcing controller is separate from the Ethernet switch LED control path. Linux communicates with the Realtek RTL8238B through the `rtl8238b.ko` driver over I²C bus 0, address `0x20`. The driver and the `poed` userspace daemon are responsible for the MCU configuration, PoE port modes and management/monitoring.

The native driver loads MCU firmware from `/lib/firmware/pse_fw` and provides management interfaces under `/proc/poe`. Reverse engineering of the original MCU image identified the serial LED output routine, allowing the visible LED data to be suppressed without intentionally changing the power-control logic.

### The binary firmware patch

The MCU routine at `0xBFC06864` includes the following MIPS16 instructions in the reconstructed disassembly:

```asm
0xBFC0686E:  6BFF    li  v1, 255
0xBFC06870:  EC6C    and a0, v1
```

The patched instruction is:

```asm
0xBFC0686E:  6B00    li  v1, 0
0xBFC06870:  EC6C    and a0, v1
```

This makes the serialized LED data zero while leaving the clocking sequence intact. On the tested board's LED output path, that turns off the physical PoE indicator. Other LED hardware modes have not been validated. The patch does not deliberately modify the controller's port power algorithm, but this is not a proof that every protection or timing behavior is unaffected.

`patch-firmware.sh` changes just three bytes of the 22,096-byte image, including the checksum correction:

| File offset (zero-based) | Original byte | Patched byte | Purpose |
| --- | --- | --- | --- |
| `0x487C` (18556) | `FF` | `00` | Change LED data mask |
| `0x564C` (22092) | `A3` | `A2` | Checksum adjustment |
| `0x564D` (22093) | `71` | `72` | Checksum adjustment |

The additive 32-bit little-endian checksum changes from `0x5B9E71A3` to `0x5B9E72A2`. The sum of all little-endian 32-bit words in the complete file remains zero modulo 2³². Both the original and patched images have been checked against this rule. Because the input must match a specific SHA-256, the shell generator can use the known checksum bytes rather than calculate the checksum at runtime.

The generator checks the original file's length and hash, copies it to a temporary file, applies the patch and validates the result against the known patched hash. It publishes only a validated result without replacing an existing destination. No proprietary firmware image or kernel module needs to be distributed with the repository.

### Native I²C access and the warm-boot flag

In the original driver, bit 6 (`0x40`) of the first byte of MCU register `0x88` is used in the LED-control/warm-boot logic. When set, the driver can treat the MCU as already initialized and skip a firmware reload. The patch manager clears that bit temporarily to make the native loader perform an actual reload. The native loader restores the bit on success.

On the tested controller, a normal register value is `7D 3F 40 03` (the first byte can vary). The last two bytes are the little-endian budget value `0x0340`, or 832 units of 62.5 mW = 52 W. The second byte contains power-bank and command bits; the expected bank is 7, with no pending power command in the checked bits.

Read-only diagnostics can use the existing BusyBox word reads:

```sh
i2cget -f -y 0 0x20 0x88 w
i2cget -f -y 0 0x20 0x8a w
```

Typical output is `0x3f7d` and `0x0340`. The two reads are separate bus transactions, not one atomic snapshot. The manager rechecks the full register before changing it.

The tested BusyBox 1.25.1 `i2cset` block-write implementation (`i`/`s` modes) is defective: malformed extra bytes were sent during development and corrupted controller register contents. **Do not use these modes.** The current manager uses a tested masked byte write (`-m 0x40 ... b`), which changes only the target bit in the first byte and leaves the other register bytes intact. This is a read-modify-write operation, not an atomic update and not part of the kernel driver's mutex. The manager therefore first stops `poed`, disables periodic kernel monitoring and verifies that both remain paused. Do not issue raw register writes while the normal management services are running.

### Firmware upload and configuration recovery

The manager uses the native driver endpoint `/proc/poe/load_fw`. It supplies a unique, validated temporary file path using `printf '%s'` without a newline. During development, a newline-bearing write triggered an additional empty-path operation on the old BusyBox/procfs combination; the firmware had already loaded successfully, but the overall command returned an error.

The script therefore checks the kernel log for the unique `Load <path> complete` message instead of relying exclusively on the shell command's return code. This is evidence of a successful load, not a cryptographic read-back of running firmware.

Loading the image resets more than the LED configuration. Stock-image testing showed that the hardware budget and individual port settings could revert to defaults. The tested post-upload states included register values `7D 07 00 00` and `7D 3F C0 12`; neither is the expected operating configuration. The driver can still report an old cached budget during this phase.

To restore the configuration, `poe-led.sh`:

1. Records the runtime configuration of all four PoE ports before the operation.
2. Suspends `poed` and disables periodic kernel monitoring.
3. Verifies a stable register state and clears the warm-boot bit using a masked byte write.
4. Invokes the native firmware loader and verifies its completion message.
5. Restores the actual MCU budget to 52,000 mW via `/proc/poe/power_limit` and verifies it through I²C **before** restarting PoE management.
6. Restarts the stopped `poed` process via its existing BusyBox init respawn entry, so the daemon reapplies the original port configuration and reenables monitoring.
7. Waits for both the hardware budget and cached driver budget to become correct, for the MCU to be initialized and for the port configuration and previously powered devices to recover. It repeats validation after a short settling period.
8. Records success only after these checks pass. Port modes and limit types must match their pre-upload values; thresholds may vary within a tolerance due to supply voltage. Previously powered ports must return to power-good state with the same detected class.

The cached budget is logged but not treated as authoritative while monitoring is disabled. This ordering fixes a failure observed in an earlier release of the manager.

### Boot lifecycle and failure handling

`auto` is an opt-in command, gated by the persistent `enabled` marker. It waits for at least 180 seconds of uptime and normal PoE readiness. The manager uses a lock directory and records an attempt **before** changing the hardware. This prevents concurrent operations and repeated automatic uploads in the same Linux boot.

Runtime state is stored in `/tmp/poe-led/`, including the Linux boot ID (when available), attempt and current-image markers, the per-port baseline, the lock and execution log. None of these needs to be written to flash on every cron invocation.

If the script fails before writing registers, it attempts to restore the paused host management services. If failure occurs after an uncertain hardware write or firmware upload, it stops further writes and retains the failed state and, where appropriate, the lock. A compatible, known completed upload may be recovered with the manual `recover` command. There is no automatic firmware retry in the same boot. A new boot clears volatile state and can attempt the patch again if still enabled; disable and persist automatic mode before a planned recovery reboot when possible.

The manager cannot distinguish a retained patched MCU from stock by the MCU's reported version (`fw_ver=14` in both cases). Its `current` marker is scoped to the current Linux boot and is not direct firmware attestation. External firmware uploads or unexpected MCU resets can invalidate that assumption.

## Management commands

Run from `/etc/persistent/poe-led`:

| Command | Behavior |
| --- | --- |
| `./poe-led.sh version` | Show manager version. |
| `./poe-led.sh verify` | Validate required commands, hardware profile and stock firmware/driver hashes; no hardware writes. |
| `./poe-led.sh health` | Check current PoE configuration and report runtime status; no configuration changes. |
| `./poe-led.sh status` | Show automatic mode, recorded boot/image state and any failure/lock information. |
| `./poe-led.sh apply` | Explicitly load the patched image and restore PoE configuration; may interrupt power. Skips if already recorded as patched this boot. |
| `./poe-led.sh restore` | Reload the original image and restore PoE configuration; requires auto mode disabled and may interrupt power. |
| `./poe-led.sh recover` | Disable auto mode and attempt manual recovery without loading firmware; only proceeds with supported evidence and controller states. |
| `./poe-led.sh enable` | Create the auto-enable marker. Does not install cron or save flash. |
| `./poe-led.sh disable` | Remove the auto-enable marker. Does not restore stock firmware or remove cron. |
| `./poe-led.sh auto` | Scheduled, boot-scoped automatic application; skips if disabled, not ready or already attempted. |

`patch-firmware.sh [input [output]]` is independently callable. Its defaults are `/lib/firmware/pse_fw` and `/tmp/pse_fw_led_off`. It generates an image only; it never uploads MCU firmware.

## Validation and acceptance testing

### Runtime checks

```sh
cd /etc/persistent/poe-led
./poe-led.sh verify
./poe-led.sh health
./poe-led.sh status
cat /proc/poe/poe_led_polling_enable
```

Expected values for the tested configuration:

| Metric | Normal result |
| --- | --- |
| `total_power_limit` and `/proc/poe/power_limit` | `52000` mW |
| `power_bank` | `7` |
| Register `0x88` | Typically `7D 3F 40 03`; bit 6 set and 52 W budget |
| `/proc/poe/poe_monitor` | `1` (enabled) |
| `/proc/poe/poe_monitor_status` | `2` (initialized) |
| `poed` | Running (normally `S` or `R` process state) |
| `opmode`, `hpmode`, `power_limit_type` | `2`, `4`, `2` on the tested PoE+ configuration |
| Per-port `threshold` | Approximately 32,000 mW in the tested configuration |
| Powered port | `pwr_en=1`, `pwr_good=1` |
| Main supply voltage | About 53–54 V on the test switch |
| Physical PoE LED | Off after patch |

The first register byte, measured voltages, currents, per-port thresholds and process IDs can vary. The LED enable bit remains set after a successful upload: the patch suppresses serialized LED data, not the normal automatic-control mechanism. `poe_led_polling_enable=1` is compatible with the physical LED being off.

To inspect individual PoE ports and kernel logs:

```sh
for p in 1 2 3 4; do
    echo "=== PoE port $p ==="
    cat /proc/poe/$p
done

dmesg | tail -n 80
```

The approximate measured output power in watts is `voltage_value * current_value / 1000000` (mV × mA). It is not necessarily the budget reserved by the internal power manager for the device's PoE class. The reported 52 W budget and successful health check are not an electrical safety certification.

### Full manual regression test

With automatic mode disabled, a healthy controller and no other manager active, use the following sequence. Stop at the first error. This performs both a stock reload and a patched reload when transitioning from a patched state; attached PoE devices can lose power during each actual upload.

```sh
cd /etc/persistent/poe-led
./poe-led.sh disable &&
./poe-led.sh recover &&
./poe-led.sh health &&
./poe-led.sh restore &&
./poe-led.sh health &&
./poe-led.sh status
```

Verify the physical PoE indicator returns to its normal behavior with stock firmware. Then:

```sh
./poe-led.sh apply &&
./poe-led.sh health &&
./poe-led.sh apply &&
./poe-led.sh status
```

The indicator should be off again and the second `apply` should not reload firmware. Confirm the attached device functions and check the log for failures. An additional useful supervised test is to disconnect and reconnect a normal supported PoE device after the system is healthy, and verify that detection and power delivery work with the LED remaining off.

## Recovery and troubleshooting

### `FAILED`, retained lock or disabled monitoring

Do not repeatedly call `apply` or delete `/tmp/poe-led/lock` or other failure markers. These are intentional safeguards. First stop any legacy test job and ensure no other operation is still running. Inspect the log:

```sh
cd /etc/persistent/poe-led
./poe-led.sh disable
./poe-led.sh status
tail -n 100 /tmp/poe-led/execution.log
```

With PoE loads disconnected when practical, try the guarded recovery operation:

```sh
./poe-led.sh recover &&
./poe-led.sh health &&
./poe-led.sh status
```

`recover` never reloads firmware. It checks the failed operation, the retained image/hash and unique kernel completion evidence where required, the pre-upload port baseline and known controller/register states. It restores the hardware budget if needed and restarts the daemon if the configuration is not already healthy. It only clears the failure and lock on success. If there is no recorded failed operation, recovery performs a health check rather than forcing a hardware change.

If the manager refuses recovery, the MCU does not respond normally, or the hardware configuration cannot be established, stop further writes. Disconnect PoE loads, disable and persist automatic mode if the system allows it, and perform a full power interruption using a known-good configuration. After reboot, confirm auto mode is disabled before its 180-second eligibility window if the disabled marker could not be saved. Recheck the device before reconnecting loads. Do not assume that a warm reboot necessarily resets the MCU, or that a cold boot guarantees recovery from every hardware fault.

### Common problems

| Symptom | Explanation / action |
| --- | --- |
| `Unsupported stock firmware hash` or `Unsupported driver hash` | Incompatible or changed firmware. Do not bypass the guard; a new profile needs analysis and validation. |
| Activity LEDs off but PoE LED on | Normal for `swctrl` alone. Check whether the PoE patch was applied and the device matches the tested profile. |
| Driver budget differs immediately after upload | The cached value may be stale while monitoring is disabled. The current manager validates the actual hardware budget first and waits for the driver value after daemon restart. |
| `Already recorded as patched in this boot; no upload` | Expected idempotent behavior. Use `disable`, `restore`, then `apply` for a deliberate regression test on a healthy device. |
| `Previous failed operation; use recover` | A failed state is retained. Use the recovery procedure, not a blind retry. |
| `crontab: can't change directory to '/etc/crontabs'` | Native cron configuration may not have been generated. Inspect `cron.*` keys and persistence; reboot only after a successful save. |
| Auto mode enabled but no upload yet | Check uptime, readiness, cron execution, compatibility and recorded attempt/blocked/failed markers. |
| Cron entries disappear after provisioning | The controller may have replaced local configuration. See the limitation below; persistence across provisioning is not established. |

## Disable or uninstall

### Disable automatic PoE patching only

```sh
cd /etc/persistent/poe-led
./poe-led.sh disable
```

This stops future automatic applications but leaves the current MCU image unchanged. To retain the disabled setting across reboot, commit the intended configuration with `cfgmtd` as described above. An already-running operation is not cancelled by removing the marker; wait for its result and check health before doing anything else.

### Restore the original PoE LED behavior

On a healthy controller, with automatic mode disabled and no other operation active:

```sh
./poe-led.sh disable &&
./poe-led.sh restore &&
./poe-led.sh health &&
./poe-led.sh status
```

Expected result: `current: stock`. The original firmware is loaded from the stock image already present on the device. It is not necessary to flash the Linux firmware. If there is a failed state, use `recover` first and only restore stock when health checks pass.

### Remove the persistent installation

1. Disable automatic mode and successfully restore stock firmware if the PoE patch was applied. If recovery or restore fails, stop and resolve the fault first.
2. Edit `/tmp/system.cfg` and remove only the `cron.*.job.*` entries you added for this project. Preserve unrelated cron jobs. Remove the parent cron settings only if this project was their sole user. If using the example configuration, these are job 1 (`swctrl`) and job 2 (`poe-led.sh auto`).
3. Once no manager is active, remove the project's persistent files:

   ```sh
   rm -f /etc/persistent/poe-led/enabled \
       /etc/persistent/poe-led/poe-led.sh \
       /etc/persistent/poe-led/patch-firmware.sh
   rmdir /etc/persistent/poe-led
   ```

4. Commit the intended configuration to the active slot and reboot. The old runtime activity cron job may still run until the scheduler is regenerated or the device reboots.

   ```sh
   cfgmtd -w -p /etc -t 1 -f /tmp/system.cfg
   reboot
   ```

5. Verify the cron jobs are gone, stock PoE operation is healthy, and the original LED behavior is restored. If necessary, run `/usr/bin/swctrl led set on` and reenable the system LED in UniFi Network. After successful acceptance, update the backup slot if desired.

## Limitations and tested status

| Test | Status on the reference switch |
| --- | --- |
| System LED via controller and activity LEDs via `swctrl` | Tested |
| Native I²C word reads and masked byte write | Tested |
| Exact local firmware generation and checksum/hash validation | Tested |
| Stock and patched firmware reload | Tested |
| Restore 52 W hardware and driver budget, PoE+ and port configuration | Tested |
| Physical PoE LED off with a working low-load PoE device | Tested |
| `recover`, `restore`, `apply`, health and repeated `apply` | Tested |
| Persistent scripts and native cron after software reboot | Tested |
| Automatic patch application and successful health check after reboot | Tested |
| Repeated cron invocations without duplicate upload | Guard implemented; manual idempotence tested; verify on your installation |
| Persistence through controller force-provisioning | Not yet confirmed |
| Behavior after UniFi firmware upgrade | Compatibility guards implemented; upgrade scenario not tested |
| Multi-port high-load operation and dynamic budget enforcement | Not validated |
| Long-term stability and electrical protection behavior | Not validated |

Local `cron.*` configuration has been observed to disappear in the course of development. Whether controller provisioning was the cause was not established. A controller-generated configuration may overwrite local changes. If this happens, do not rely on the current cron mechanism to survive provisioning; investigate a supported configuration-persistence method for your controller version. A factory reset or firmware update can remove local scripts or configuration.

The project is intentionally minimal and version-bound. If you have another hardware revision or firmware version, report the model, system ID, BOM, device firmware version and relevant SHA-256 hashes without sharing credentials, full device backups, or proprietary firmware images. Do not treat matching model names alone as proof of compatibility.

---

Unofficial community project. Ubiquiti, UniFi and Realtek are trademarks of their respective owners. No affiliation with or endorsement by these vendors is implied.
