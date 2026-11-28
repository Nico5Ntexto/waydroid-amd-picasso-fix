# Waydroid: Workaround for Unreliable RDRAND on AMD Zen+ (Picasso)

Waydroid fails to boot on certain AMD CPUs (such as AMD Ryzen 3000 mobile / Picasso APUs) because `boringssl_self_test64_vendor` aborts with `CRNGT failed.`. The root cause is that BoringSSL uses the hardware `RDRAND` instruction, which returns constant values on this platform despite the host kernel marking it as unreliable (`RDRAND is not reliable on this platform; disabling.`).

This triggers a `SIGABRT`, and because the vendor service sets `reboot_on_failure`, the container enters an infinite boot loop before reaching `zygote`.

This workaround instructs BoringSSL to ignore `RDRAND` and fall back to the kernel CSPRNG (`getrandom`), which works properly inside the container:

```text
OPENSSL_ia32cap=~0x4000000000000000
```

Neither `libcrypto.so` nor the system/vendor images are modified: the script simply places a shadow `.rc` file in Waydroid's user overlay, which Android `init` applies at container startup. FIPS integrity verification remains completely intact.

## Contents

- `waydroid-rdrand-fix.sh`: Checks, generates, and installs the overlay `.rc` file.

The `.rc` file is **dynamically regenerated from your current `vendor.img`** every time the script runs, ensuring compatibility even if `waydroid upgrade` updates the original file. If a future vendor image already includes its own `OPENSSL_ia32cap` setting or removes the `boringssl_self_test` services, the script stops safely for manual review.

## Requirements

- Waydroid with overlays enabled (`mount_overlays = True` in `/var/lib/waydroid/waydroid.cfg`).
- `debugfs` (provided by the `e2fsprogs` package).
- `sudo` privileges to write to `/var/lib/waydroid/overlay` and restart the container service.
- Run as a regular user (do not run directly as `root`).

## Usage

Check if the overlay is up to date (read-only, makes no changes):

```bash
./waydroid-rdrand-fix.sh --check
# Exit codes: 0 = OK, 1 = missing/outdated, 2 = error or manual review needed
```

Preview changes without installing:

```bash
./waydroid-rdrand-fix.sh --dry-run
```

Install or update the overlay:

```bash
./waydroid-rdrand-fix.sh
```

Install and immediately restart the container to apply:

```bash
./waydroid-rdrand-fix.sh --restart
waydroid session start
```

*Note: Restarting the Waydroid container does not require rebooting your host machine.*

Remove the workaround and restart the container:

```bash
./waydroid-rdrand-fix.sh --remove --restart
```

## After `waydroid upgrade`

`waydroid upgrade` clears `overlay_rw` and `overlay_work`, but preserves `/var/lib/waydroid/overlay/`, so the workaround usually survives upgrades. However, if the vendor image was updated, verify that the overlay matches the new `.rc`:

```bash
./waydroid-rdrand-fix.sh --check
```

If it exits with code `1`, reapply it:

```bash
./waydroid-rdrand-fix.sh --restart
```

## Verification

After starting the Waydroid session:

```bash
journalctl -b --since '5 min ago' | grep -E 'CRNGT|boringssl_self_test'
```

You should see the self-test services complete with `exited with status 0` and zero `CRNGT failed.` lines. You can also check Android's boot status:

```bash
waydroid prop get sys.boot_completed   # Expected: 1
waydroid status                        # Expected: Session/Container RUNNING
```

## If a Future Image Includes a Native Fix

If an upstream vendor update introduces `OPENSSL_ia32cap=~0x4000000000000000` natively, `--check` will exit with `0` and do nothing. If a legacy overlay file is still present, the script will warn you (since an overlay shadows the entire file and could hide other upstream changes). In that case, remove the overlay:

```bash
./waydroid-rdrand-fix.sh --remove --restart
```

If the image defines `OPENSSL_ia32cap` with a different value, the script aborts (`exit 2`) so you can inspect it manually.

## Reverting

```bash
./waydroid-rdrand-fix.sh --remove --restart
```

Manual equivalent:

```bash
waydroid session stop
sudo systemctl stop waydroid-container
sudo rm -f /var/lib/waydroid/overlay/vendor/etc/init/boringssl_self_test.rc
sudo systemctl start waydroid-container
```

## Notes

- The script only writes to `/var/lib/waydroid/overlay/vendor/etc/init/boringssl_self_test.rc`; `/var/lib/waydroid/images/` is never modified.
- Related issue reference: <https://github.com>
- Root cause analysis and tooling were developed with the assistance of an AI coding agent (**OpenCode** running **DeepSeek V4.1 Flash Free**) and verified on AMD Ryzen 5 3450U (Picasso) hardware.
