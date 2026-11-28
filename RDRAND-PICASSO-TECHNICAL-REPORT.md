# Waydroid on AMD Picasso: Android 13 boot loop from BoringSSL `CRNGT failed.` (reversible RDRAND overlay workaround)

## Summary

On an AMD Ryzen 5 3450U (Picasso / Zen+, family `0x17`, model `0x18`, microcode `0x810810e`), Waydroid's Android 13 container never reaches zygote. Android's `boringssl_self_test64_vendor` runs during `early-init`, BoringSSL's FIPS continuous random number generator test (`CRNGT`) reads RDRAND, gets repeated identical blocks, prints `CRNGT failed.`, and calls `BORINGSSL_FIPS_abort()` (SIGABRT). The vendor init script has `reboot_on_failure reboot,boringssl-self-check-failed`, so the container reboots in a loop.

The host kernel already detects that RDRAND is broken and logs:

```
RDRAND is not reliable on this platform; disabling.
```

However, the kernel only clears its own `X86_FEATURE_RDRAND`/`RDSEED` flags. It does not mask the RDRAND bit in the hardware CPUID leaf that userspace reads. BoringSSL performs its own CPUID dispatch and only has an AMD RDRAND quirk for families before `0x17` and for family `0x17` models `0x70`–`0x7f`. Picasso is model `0x18`, so BoringSSL still selects RDRAND and aborts when the CRNGT sees the constant output.

The workaround is a shadow `boringssl_self_test.rc` in Waydroid's overlay lower layer that sets `OPENSSL_ia32cap=~0x4000000000000000` for Android init and for both self-test services. This clears CPUID.1:ECX bit 30 (RDRAND) inside BoringSSL's capability vector, so BoringSSL falls back to the kernel CSPRNG (`getrandom`). No binary, image, or FIPS module is modified, and the FIPS self-test still runs.

A second, independent failure made the workaround disappear: on the next boot, Waydroid's overlay mount failed with `overlayfs: failed to verify upper root origin` because the `trusted.overlay.origin` xattr on the upper directories pointed to a stale lower root. Waydroid set `mount_overlays = False`, so the shadow `.rc` was no longer visible and the RDRAND abort returned. Repairing the upper/work directories and re-enabling `mount_overlays` restored the workaround.

The two fixes are independent and both are needed on this machine:

1. The `.rc` overlay fixes the RDRAND/BoringSSL abort.
2. Repairing the stale overlay upper/work layers keeps the `.rc` overlay mounted.

## Tested environment

| Item | Value |
|---|---|
| Host OS | CachyOS (rolling), x86_64 |
| Host kernel | `7.3.6-1-cachyos` |
| CPU | AMD Ryzen 5 3450U with Radeon Vega Mobile Gfx |
| CPU family / model / stepping | `0x17` (23) / `0x18` (24) / `1` |
| Microcode | `0x810810e` |
| Waydroid | `1.6.3` |
| Android image | LineageOS 20, Android 13, SDK 33, `waydroid_x86_64` |
| Vendor fingerprint | `waydroid/lineage_waydroid_x86_64/waydroid_x86_64:13/TQ3A.230901.001/aleasto10221306:userdebug/test-keys` |
| Vendor VNDK | `33` |
| Container | LXC; Android shares the host kernel |

The same CPU family/model and microcode have been reported with the same `CRNGT failed.` abort in other BoringCrypto/BoringSSL FIPS consumers. This report documents the Waydroid-specific reproduction and workaround.

## Symptoms

- `waydroid status` may show the session as running, but the container restarts roughly every 20–30 seconds and Android never reaches the home screen.
- The host journal shows the following sequence repeatedly:

```
init: starting service 'boringssl_self_test64_vendor'...
init: SVC_EXEC service 'boringssl_self_test64_vendor' pid 19 (uid 0 gid 0+0 context default) started; waiting...
unknown: CRNGT failed.
libc: failed to connect to tombstoned: No such file or directory
systemd-coredump[...]: Process ... (boringssl_self_) ... terminated abnormally with signal 6/ABRT
init: Service boringssl_self_test64_vendor has 'reboot_on_failure' option and failed, shutting down system.
init: Got shutdown_command 'reboot,boringssl-self-check-failed'
```

- On every host boot since at least 2026-11-26 14:06, the kernel logs:

```
RDRAND is not reliable on this platform; disabling.
```

- `/proc/cpuinfo` does **not** list `rdrand` or `rdseed`.
- A raw CPUID/RDRAND probe still sees RDRAND and gets a constant value with the carry flag set:

```
CPUID.1:ECX        = 0x7ed8320b
RDRAND (bit 30)    = 1
RDSEED (bit 18)    = 0
rdrand[0]          = ok=1 value=0xffffffffffffffff
rdrand[1]          = ok=1 value=0xffffffffffffffff
rdrand[2]          = ok=1 value=0xffffffffffffffff
rdrand[3]          = ok=1 value=0xffffffffffffffff
rdrand[4]          = ok=1 value=0xffffffffffffffff
```

This mismatch is the core of the problem: the kernel hides RDRAND from its own feature flags and from `/proc/cpuinfo`, but the hardware CPUID still advertises it, and the instruction returns a constant while claiming success. Userspace that executes CPUID directly, as BoringSSL does, still selects RDRAND.

## Timeline of the observed failure

| Time | Event |
|---|---|
| 2026-11-25 21:51 | The RDRAND overlay `.rc` is installed in `/var/lib/waydroid/overlay` (file mtime). |
| 2026-11-25 23:59 | Waydroid overlay mounts succeed; the `.rc` workaround is active. |
| 2026-11-26 14:09 | Last successful Waydroid boot before the regression; both overlays mount correctly. |
| 2026-11-28 09:11:28 | System overlay mount fails with `overlayfs: failed to verify upper root origin`; Waydroid writes `mount_overlays = False` and logs `Mounting overlays failed. The feature has been disabled.` |
| 2026-11-28 09:11:28–09:12:20 | Without the shadow `.rc`, BoringSSL sees RDRAND again and aborts: `CRNGT failed.` at 09:11:28, 09:11:49 and 09:12:20. Init reboots with `reboot,boringssl-self-check-failed`. |
| 2026-11-28 10:09:33 | After repairing `overlay_rw`/`overlay_work` and setting `mount_overlays = True`, both overlay mounts succeed. |
| 2026-11-28 10:34:10 | `boringssl_self_test64_vendor` and `boringssl_self_test32` exit with status 0; Android boots and Waydroid reaches `Session: RUNNING`, `Container: RUNNING`. |

The RDRAND bug was already present before 2026-11-28. Waydroid worked on 2026-11-26 because the overlay `.rc` was mounted. The 2026-11-28 regression was the overlay mount failure, which silently disabled the workaround.

## Root cause

### 1. The CPU/microcode returns a constant from RDRAND

On this Picasso unit with microcode `0x810810e`, five consecutive `rdrand` instructions returned `0xffffffffffffffff` with `CF=1`. The value is constant, but the instruction reports success.

The Linux kernel runs a built-in self-test in `arch/x86/kernel/cpu/rdrand.c`:

```c
enum { SAMPLES = 8, MIN_CHANGE = 5 };
unsigned long sample, prev;
bool failure = false;
size_t i, changed;

if (!cpu_has(c, X86_FEATURE_RDRAND))
    return;

for (changed = 0, i = 0; i < SAMPLES; ++i) {
    if (!rdrand_long(&sample)) {
        failure = true;
        break;
    }
    changed += i && sample != prev;
    prev = sample;
}
if (changed < MIN_CHANGE)
    failure = true;

if (failure) {
    clear_cpu_cap(c, X86_FEATURE_RDRAND);
    clear_cpu_cap(c, X86_FEATURE_RDSEED);
    pr_emerg("RDRAND is not reliable on this platform; disabling.\n");
}
```

The kernel correctly detects the constant output and disables RDRAND for its own consumers. This is why `/proc/cpuinfo` does not show `rdrand`/`rdseed`.

### 2. The kernel does not hide RDRAND from userspace CPUID

`clear_cpu_cap()` only changes the kernel's `cpuinfo_x86` feature flags. It does not write the AMD MSR that masks the CPUID bit. A patch proposed on LKML in April 2026, *"x86/CPU/AMD: Clear RDRAND CPUID if Built-In-Self-Test failed on boot"*, adds `amd_try_clear_rdrand_cpuid()` and:

```c
msr_clear_bit(MSR_AMD64_CPUID_FN_1, 62);
```

Bit 62 of that MSR corresponds to CPUID.1:ECX bit 30, the RDRAND feature bit. That would make userspace CPUID report RDRAND as unavailable. The tested `7.3.6-1-cachyos` kernel does not have this behavior: the raw CPUID probe still reports RDRAND = 1. Until such a change is merged and shipped, userspace libraries that do their own CPUID dispatch still see RDRAND.

### 3. BoringSSL's AMD RDRAND quirk does not cover Picasso

BoringSSL's `crypto/cpu_intel.cc` has a hard-coded AMD workaround:

```c
if (is_amd) {
    if (family < 0x17 || (family == 0x17 && 0x70 <= model && model <= 0x7f)) {
        // Disable RDRAND on AMD families before 0x17 (Zen) due to reported
        // failures after suspend.
        // Also disable for family 0x17, models 0x70-0x7f, due to possible
        // RDRAND failures there too.
        ecx &= ~(1u << 30);
    }
}
```

Picasso is family `0x17`, model `0x18`, so the condition is false. `CRYPTO_is_RDRAND_capable()` checks bit 30 of `OPENSSL_ia32cap_P[1]` and returns true. BoringSSL therefore uses RDRAND.

### 4. BoringSSL's FIPS CRNGT aborts on repeated blocks

In FIPS mode, `crypto/fipsmodule/rand/rand.c` seeds the CTR-DRBG from `hwrand()` (RDRAND) with a 10× overread and runs the continuous random number generator test:

```c
#define CRNGT_BLOCK_SIZE 16
#define FIPS_OVERREAD 10
...
if (!hwrand(entropy, sizeof(entropy))) {
    CRYPTO_sysrand(entropy, sizeof(entropy));
}

if (CRYPTO_memcmp(state->last_block, entropy, CRNGT_BLOCK_SIZE) == 0) {
    fprintf(stderr, "CRNGT failed.\n");
    BORINGSSL_FIPS_abort();
}
for (size_t i = CRNGT_BLOCK_SIZE; i < sizeof(entropy); i += CRNGT_BLOCK_SIZE) {
    if (CRYPTO_memcmp(entropy + i - CRNGT_BLOCK_SIZE, entropy + i,
                      CRNGT_BLOCK_SIZE) == 0) {
        fprintf(stderr, "CRNGT failed.\n");
        BORINGSSL_FIPS_abort();
    }
}
```

With RDRAND returning the same 16-byte block every time, adjacent blocks are identical, the CRNGT fails, and BoringSSL aborts. This is not a logic bug in the test: the test is correctly detecting a broken entropy source. The platform-detection gap is what lets BoringSSL use that source.

### 5. Android init reboots on self-test failure

The vendor `.rc` starts `boringssl_self_test64_vendor` in `early-init` and sets:

```
reboot_on_failure reboot,boringssl-self-check-failed
```

When the self-test aborts, Android init reboots the container. The 32-bit vendor test never runs because the 64-bit vendor test aborts first. Android never reaches zygote.

## Why the overlay is essential

Waydroid's `mount_rootfs()` mounts the system image read-only and then mounts an overlayfs on top:

```
mount -t overlay -o ro,lowerdir=/var/lib/waydroid/overlay:/var/lib/waydroid/rootfs,upperdir=/var/lib/waydroid/overlay_rw/system,workdir=/var/lib/waydroid/overlay_work/system,xino=off overlay /var/lib/waydroid/rootfs
mount -t overlay -o ro,lowerdir=/var/lib/waydroid/overlay/vendor:/var/lib/waydroid/rootfs/vendor,upperdir=/var/lib/waydroid/overlay_rw/vendor,workdir=/var/lib/waydroid/overlay_work/vendor,xino=off overlay /var/lib/waydroid/rootfs/vendor
```

The first lower directory has higher priority, so a file in `/var/lib/waydroid/overlay/vendor/...` shadows the same path in `vendor.img`. This is how the `.rc` workaround is applied without touching the image or the FIPS module. If `mount_overlays` is `False`, or the overlay mount fails, the shadow file is not visible and the workaround has no effect.

## The workaround

### File: `/var/lib/waydroid/overlay/vendor/etc/init/boringssl_self_test.rc`

Full content as installed:

```
# Workaround: RDRAND no es fiable en este AMD Zen; forzar getrandom.
on early-init
    export OPENSSL_ia32cap ~0x4000000000000000

# Run boringssl self test for each ABI so that later processes can skip it. http://b/139348610
on early-init && property:ro.product.cpu.abilist32=*
    exec_start boringssl_self_test32_vendor
on early-init && property:ro.product.cpu.abilist64=*
    exec_start boringssl_self_test64_vendor

service boringssl_self_test32_vendor /vendor/bin/boringssl_self_test32
    setenv OPENSSL_ia32cap ~0x4000000000000000
    setenv BORINGSSL_SELF_TEST_CREATE_FLAG true # Any nonempty value counts as true
    reboot_on_failure reboot,boringssl-self-check-failed
    stdio_to_kmsg

service boringssl_self_test64_vendor /vendor/bin/boringssl_self_test64
    setenv OPENSSL_ia32cap ~0x4000000000000000
    setenv BORINGSSL_SELF_TEST_CREATE_FLAG true # Any nonempty value counts as true
    reboot_on_failure reboot,boringssl-self-check-failed
    stdio_to_kmsg
```

The first line is a comment in Spanish: *"Workaround: RDRAND is unreliable on this AMD Zen; force getrandom."*

### Exact diff against the vendor image

```diff
--- vendor/etc/init/boringssl_self_test.rc (vendor.img)
+++ /var/lib/waydroid/overlay/vendor/etc/init/boringssl_self_test.rc
@@ -1,3 +1,7 @@
+# Workaround: RDRAND no es fiable en este AMD Zen; forzar getrandom.
+on early-init
+    export OPENSSL_ia32cap ~0x4000000000000000
+
 # Run boringssl self test for each ABI so that later processes can skip it. http://b/139348610
 on early-init && property:ro.product.cpu.abilist32=*
     exec_start boringssl_self_test32_vendor
@@ -5,11 +9,13 @@
     exec_start boringssl_self_test64_vendor
 
 service boringssl_self_test32_vendor /vendor/bin/boringssl_self_test32
+    setenv OPENSSL_ia32cap ~0x4000000000000000
     setenv BORINGSSL_SELF_TEST_CREATE_FLAG true # Any nonempty value counts as true
     reboot_on_failure reboot,boringssl-self-check-failed
     stdio_to_kmsg
 
 service boringssl_self_test64_vendor /vendor/bin/boringssl_self_test64
+    setenv OPENSSL_ia32cap ~0x4000000000000000
     setenv BORINGSSL_SELF_TEST_CREATE_FLAG true # Any nonempty value counts as true
     reboot_on_failure reboot,boringssl-self-check-failed
     stdio_to_kmsg
```

The original file is 15 lines; the patched file is 21 lines. Both ABI conditions, both service definitions, both `BORINGSSL_SELF_TEST_CREATE_FLAG` lines, and both `reboot_on_failure` lines are preserved.

### Why both `export` and `setenv`

- `export` in `on early-init` places the variable in Android init's global environment before the `exec_start` commands.
- `setenv` on each service makes the variable explicit for that service process, even if init's environment handling changes.
- The redundant setting is intentional and harmless. The `setenv` lines are inserted immediately after each `service boringssl_self_test...` line.

### `waydroid.cfg`

The overlay is only mounted when `mount_overlays` is enabled:

```
mount_overlays = True
```

After a failed mount, Waydroid's `mount_rootfs()` catches the error, writes `mount_overlays = False` to `waydroid.cfg`, and continues without the overlay. Setting it back to `True` is required after repairing the overlay.

If Waydroid Helper is open, close it before editing `waydroid.cfg`: the Helper caches the config and can overwrite the value from its own state.

### What was not changed

- No modification to `system.img` or `vendor.img`.
- No modification to `libcrypto.so`, `boringssl_self_test32`, `boringssl_self_test64`, or any other binary.
- No modification to `/usr` or the Waydroid tooling.
- No `LD_PRELOAD`, no FIPS disable flag, no removal of `reboot_on_failure`.
- The ARM translation layer (`libndk_translation`) was installed later for a separate purpose and is not part of this fix.

The self-test binaries are small dynamically linked ELF executables that import `FIPS_mode` and `BORINGSSL_self_test` from `libcrypto.so`. They are untouched. The only change is the environment seen by those processes.

### How the `.rc` is generated

The `waydroid-rdrand-fix.sh` script extracts the original `.rc` from `vendor.img` with `debugfs`, prepends the `on early-init` block, inserts `setenv OPENSSL_ia32cap ...` after each `service boringssl_self_test...` line, and writes the result to the overlay path. It does not mount or modify the image. The core generation is:

```sh
{
    echo '# Workaround: RDRAND is unreliable on this AMD Zen; force getrandom.'
    echo 'on early-init'
    echo '    export OPENSSL_ia32cap ~0x4000000000000000'
    echo
    awk -v cap='~0x4000000000000000' '
        /^service[ \t]+boringssl_self_test/ {
            print
            printf "    setenv OPENSSL_ia32cap %s\n", cap
            next
        }
        { print }
    ' original.rc
} > patched.rc
```

Then copy `patched.rc` to `/var/lib/waydroid/overlay/vendor/etc/init/boringssl_self_test.rc` and make sure `mount_overlays = True`.

Regenerating from the current `vendor.img` is preferable to keeping a static copy: if a future image changes the service names or adds another self-test, the script picks up the new file and inserts the `setenv` lines in the right places.

## Why `OPENSSL_ia32cap=~0x4000000000000000` works

- BoringSSL's `OPENSSL_cpuid_setup()` reads CPUID and stores the results in `OPENSSL_ia32cap_P[0..3]`. Index 0 is CPUID.1:EDX; index 1 is CPUID.1:ECX.
- After probing, it reads the `OPENSSL_ia32cap` environment variable and calls `handle_cpu_env()`.
- A leading `~` means "invert this 64-bit value and AND it with the probed result":

```c
if (invert_op) {
    out[0] &= ~v;
    out[1] &= ~(v >> 32);
}
```

- `0x4000000000000000` is bit 62. The high 32 bits go to `OPENSSL_ia32cap_P[1]`, so this clears bit 30 of ECX, which is the RDRAND feature bit.
- `CRYPTO_is_RDRAND_capable()` checks `OPENSSL_ia32cap_P[1] & (1u << 30)`. After the mask, it returns false.
- BoringSSL's `rand_get_seed()` then takes the `CRYPTO_sysrand()` path instead of `hwrand()`. On Linux/Android, that is the kernel CSPRNG (`getrandom(2)`, with `/dev/urandom` as a fallback).
- The CRNGT still runs on the `getrandom` output. Because the blocks differ, the self-test passes.
- The mask is targeted: AES-NI, AVX, and the other CPU feature bits remain enabled. `OPENSSL_ia32cap=0:0` also avoids the abort, but it disables every CPU feature bit and is unnecessarily broad.
- The same bit is what the proposed kernel patch clears via `MSR_AMD64_CPUID_FN_1` bit 62. The encoding is consistent between the BoringSSL environment variable and the kernel MSR.

The workaround does not disable FIPS or bypass the self-test. It changes which entropy source BoringSSL selects; the FIPS module still runs its integrity and CRNGT checks. Using `getrandom` is a supported fallback path on CPUs where RDRAND is unavailable.

## Verification

After the fix, with the container running:

```console
$ waydroid status
Session:        RUNNING
Container:      RUNNING
Vendor type:    MAINLINE
...
```

```console
$ sudo waydroid shell getprop ro.product.cpu.abilist
x86_64,arm64-v8a,x86,armeabi-v7a,armeabi

$ sudo waydroid shell getprop ro.dalvik.vm.native.bridge
libndk_translation.so

$ sudo waydroid shell getprop ro.ndk_translation.version
0.2.3

$ sudo waydroid shell -- ls -l /system/lib/libndk_translation.so /system/lib64/libndk_translation.so
...
```

The ARM properties above are present because `libndk_translation` was installed later; they are not required for the RDRAND fix. On a system without the ARM layer, `ro.product.cpu.abilist` would be `x86_64,x86` and `ro.dalvik.vm.native.bridge` would be `0`.

The `--` in `waydroid shell -- ls -l ...` is required. Without it, Waydroid parses `-l` as its own option and reports:

```
waydroid: error: unrecognized arguments: -l /system/lib/...
```

Overlay state:

```console
$ grep -n 'mount_overlays' /var/lib/waydroid/waydroid.cfg
7:mount_overlays = True
```

Self-test state:

```console
$ journalctl -b | grep -E 'boringssl_self_test|CRNGT'
... Service 'boringssl_self_test64_vendor' (pid 19) exited with status 0 waiting took 0.024000 seconds
... Service 'boringssl_self_test32' (pid 26) exited with status 0 waiting took 0.055000 seconds
... Service 'boringssl_self_test_apex32' (pid 110) exited with status 0 waiting took 0.108000 seconds
... Service 'boringssl_self_test_apex64' (pid 124) exited with status 0 waiting took 0.028000 seconds
```

No `CRNGT failed.` lines after the repair. The overlay mount log at 10:09:33 shows both the system and vendor overlay mounts succeeding.

## Secondary failure: stale `trusted.overlay.origin`

This is the failure that caused the 2026-11-28 regression. The RDRAND workaround was already installed and working before it.

Observed logs:

```
kernel: overlayfs: failed to verify upper root origin
waydroid.log: mount: /var/lib/waydroid/rootfs: fsconfig() ha fallado: 'handle' de fichero en desuso.
waydroid.log: Mounting overlays failed. The feature has been disabled.
```

The mount helper's message is localized; it is the `ESTALE` / `Stale file handle` error. On an English locale it reads `fsconfig() failed: Stale file handle`.

`waydroid.log` also records:

```
Save config: /var/lib/waydroid/waydroid.cfg
```

At that point, `mount_rootfs()` had written `mount_overlays = False`, so the next start skipped the overlay entirely. The vendor `.rc` from `vendor.img` was used instead of the shadow `.rc`; BoringSSL saw RDRAND again and aborted.

### Mechanism

Overlayfs stores `trusted.overlay.origin` and `trusted.overlay.uuid` on the upper root. The origin is a file handle to the lower root. On the next mount, overlayfs verifies that the handle still refers to the current lower root. If the lower root's identity changed, `ovl_check_origin_fh()` returns `-ESTALE`, and the mount fails with `failed to verify upper root origin`.

`getfattr` confirmed both xattrs on both upper roots:

```console
$ sudo getfattr -d -m - /var/lib/waydroid/overlay_rw/system /var/lib/waydroid/overlay_rw/vendor
# file: var/lib/waydroid/overlay_rw/system
trusted.overlay.origin=0s...
trusted.overlay.uuid=0s...

# file: var/lib/waydroid/overlay_rw/vendor
trusted.overlay.origin=0s...
trusted.overlay.uuid=0s...
```

The exact event that changed the lower root is not recorded in the logs. Possible triggers include a reboot or remount of the loop-mounted images, an image update, or any change that replaces the lower root's inode/generation. The stale file handle is the mechanism; the trigger is secondary.

In this case, both upper directories were empty, so removing them did not discard any user data. That is not guaranteed in general; check before deleting.

### Repair (only if the upper directories are empty)

```sh
sudo systemctl stop waydroid-container.service

# Check first: if these print anything, do NOT delete the upper directories.
sudo find /var/lib/waydroid/overlay_rw/system -mindepth 1 -maxdepth 1 | head
sudo find /var/lib/waydroid/overlay_rw/vendor -mindepth 1 -maxdepth 1 | head

sudo rm -rf /var/lib/waydroid/overlay_rw/system \
            /var/lib/waydroid/overlay_rw/vendor \
            /var/lib/waydroid/overlay_work/system \
            /var/lib/waydroid/overlay_work/vendor
sudo mkdir -p /var/lib/waydroid/overlay_rw/system \
             /var/lib/waydroid/overlay_rw/vendor \
             /var/lib/waydroid/overlay_work/system \
             /var/lib/waydroid/overlay_work/vendor

sudo sed -i 's/^mount_overlays *=.*/mount_overlays = True/' /var/lib/waydroid/waydroid.cfg
sudo systemctl start waydroid-container.service
```

### Safer repair if the upper directories contain data

Do not delete the upper directories. Remove only the stale xattrs from the upper root and recreate the transient work directories:

```sh
sudo systemctl stop waydroid-container.service

sudo setfattr -x trusted.overlay.origin /var/lib/waydroid/overlay_rw/system 2>/dev/null || true
sudo setfattr -x trusted.overlay.uuid   /var/lib/waydroid/overlay_rw/system 2>/dev/null || true
sudo setfattr -x trusted.overlay.origin /var/lib/waydroid/overlay_rw/vendor 2>/dev/null || true
sudo setfattr -x trusted.overlay.uuid   /var/lib/waydroid/overlay_rw/vendor 2>/dev/null || true

sudo rm -rf /var/lib/waydroid/overlay_work/system \
            /var/lib/waydroid/overlay_work/vendor
sudo mkdir -p /var/lib/waydroid/overlay_work/system \
             /var/lib/waydroid/overlay_work/vendor

sudo sed -i 's/^mount_overlays *=.*/mount_overlays = True/' /var/lib/waydroid/waydroid.cfg
sudo systemctl start waydroid-container.service
```

The work directory is transient; recreating it is safe. After the repair, the new `trusted.overlay.origin` written by the successful mount is valid for the current lower root. Its presence is normal; do not remove it while the overlay is healthy.

## Persistence and upgrade behavior

- `/var/lib/waydroid/overlay` is the persistent lower layer. `waydroid upgrade` calls `remove_overlay()`, which removes `overlay_rw` and `overlay_work`, but not `/var/lib/waydroid/overlay`. The `.rc` workaround survives a normal upgrade.
- A failed mount or an upgrade can leave `mount_overlays = False`. Check it after every upgrade:

```sh
grep -n 'mount_overlays' /var/lib/waydroid/waydroid.cfg
```

- If the vendor image's `.rc` changes (renamed services, new ABI condition, additional self-test), a static shadow `.rc` can become stale. Regenerate it from the new `vendor.img` after an image update. The generation method above handles this.
- The stale `origin` failure can recur whenever the lower root changes. A systemd oneshot that checks the overlay mount and cleans only empty upper/work directories before starting `waydroid-container.service` would automate the repair. Do not clean unconditionally: it would discard runtime changes in the upper layer.
- If the kernel starts masking RDRAND via the proposed MSR change, or if a future microcode fixes RDRAND, the workaround becomes unnecessary but remains harmless. The mask only clears the RDRAND capability bit; it does not disable other CPU features.

## Why not other fixes

| Approach | Why it does not work or is not preferred |
|---|---|
| `nordrand` kernel parameter (where available) | Only disables kernel use of RDRAND; userspace CPUID still advertises it. |
| `clearcpuid` | Changes the kernel's feature flags, not the hardware CPUID seen by userspace (unless the kernel writes the AMD MSR). |
| `random.trust_cpu=off` | Only affects kernel entropy crediting; BoringSSL calls RDRAND directly. |
| `lxc.environment=OPENSSL_ia32cap=...` | Android init does not reliably propagate arbitrary LXC environment variables to services; the `.rc` is the reliable injection point. |
| Patching `libcrypto.so` | Breaks the FIPS integrity hash and is fragile across images. |
| `LD_PRELOAD` shim | Fragile with Android linker namespaces; unnecessary because BoringSSL already supports the environment variable. |
| `OPENSSL_ia32cap=0:0` | Works, but disables all CPU feature bits (AES-NI, AVX, etc.); use the targeted mask. |
| Removing `reboot_on_failure` | Hides the failure and lets Android run with a failed FIPS self-test; not acceptable. |

## Possible upstream fixes

1. **Waydroid**: document this workaround for AMD Picasso/Zen+ hosts where the kernel logs `RDRAND is not reliable`. Consider auto-generating the `.rc` overlay when the host CPU is affected, or providing a configuration option. Since Waydroid shares the host kernel, detection can be done on the host.
2. **BoringSSL**: extend the AMD RDRAND blacklist to family `0x17`, model `0x18` (Picasso) for the affected microcode range, or add a runtime check. The current condition covers families before `0x17` and models `0x70`–`0x7f`, but not model `0x18`. A broad blacklist may be undesirable; a microcode-aware check or a kernel-masked CPUID is cleaner.
3. **Linux kernel**: merge/backport the April 2026 patch that clears the RDRAND CPUID bit via `MSR_AMD64_CPUID_FN_1` when the BIST fails. This fixes all userspace consumers at once, not just BoringSSL.
4. **Android**: keep `reboot_on_failure` as a safety net, but log the CPUID/RDRAND state and microcode before aborting, so the failure is diagnosable from the boot log.

## References

- Linux `arch/x86/kernel/cpu/rdrand.c` — RDRAND BIST (8 samples, 5 changes), clears `X86_FEATURE_RDRAND`/`RDSEED`, logs `RDRAND is not reliable on this platform; disabling.`
- LKML, April 2026: *"x86/CPU/AMD: Clear RDRAND CPUID if Built-In-Self-Test failed on boot"* — proposed `amd_try_clear_rdrand_cpuid()` and `msr_clear_bit(MSR_AMD64_CPUID_FN_1, 62)`.
- BoringSSL `crypto/fipsmodule/rand/rand.c` — `CRNGT_BLOCK_SIZE`, `FIPS_OVERREAD`, `CRNGT failed.`, `BORINGSSL_FIPS_abort()`.
- BoringSSL `crypto/cpu_intel.cc` — `OPENSSL_cpuid_setup()`, `handle_cpu_env()`, AMD family/model RDRAND quirk.
- BoringSSL `crypto/internal.h` — `CRYPTO_is_RDRAND_capable()` checks `OPENSSL_ia32cap_P[1] & (1u << 30)`.
- Waydroid `tools/helpers/images.py` — `mount_rootfs()`, `remove_overlay()`, overlay mount options.
- AOSP `boringssl_self_test` and the vendor `boringssl_self_test.rc` — `reboot_on_failure reboot,boringssl-self-check-failed`.

## Appendix: CPUID/RDRAND probe

```c
#include <stdio.h>
#include <stdint.h>
#include <cpuid.h>

int main(void) {
    unsigned int eax, ebx, ecx, edx;
    __cpuid(1, eax, ebx, ecx, edx);
    printf("CPUID.1:ECX        = 0x%08x\n", ecx);
    printf("RDRAND (bit 30)    = %u\n", (ecx >> 30) & 1u);
    printf("RDSEED (bit 18)    = %u\n", (ecx >> 18) & 1u);
    for (int i = 0; i < 5; i++) {
        unsigned long long val = 0;
        unsigned char ok = 0;
        __asm__ volatile("rdrand %0\n\tsetc %1"
                         : "=r"(val), "=r"(ok) : : "cc");
        printf("rdrand[%d]         = ok=%u value=0x%016llx\n", i, ok, val);
    }
    return 0;
}
```

Build and run:

```sh
gcc -O0 -o rdrand-probe rdrand-probe.c
./rdrand-probe
```

Expected on an affected Picasso:

```
CPUID.1:ECX        = 0x7ed8320b
RDRAND (bit 30)    = 1
RDSEED (bit 18)    = 0
rdrand[0]          = ok=1 value=0xffffffffffffffff
rdrand[1]          = ok=1 value=0xffffffffffffffff
rdrand[2]          = ok=1 value=0xffffffffffffffff
rdrand[3]          = ok=1 value=0xffffffffffffffff
rdrand[4]          = ok=1 value=0xffffffffffffffff
```

If `RDRAND (bit 30) = 0`, the kernel or firmware already masks the bit, and the workaround is not needed. If `RDRAND (bit 30) = 1` but the values vary, the CRNGT may still pass; the workaround is only required when the instruction returns a constant.
