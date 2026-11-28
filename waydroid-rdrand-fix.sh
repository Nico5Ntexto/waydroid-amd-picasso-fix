#!/usr/bin/env bash
#
# waydroid-rdrand-fix.sh
#
# Workaround for Waydroid when BoringSSL fails with "CRNGT failed." because
# RDRAND is unreliable on the host CPU (e.g., AMD Zen+ / Picasso RDRAND bug).
#
# Sets OPENSSL_ia32cap=~0x4000000000000000 (clearing the RDRAND capability bit)
# in the vendor init .rc via Waydroid's user overlay. Does not modify system
# images or libcrypto.so, keeping FIPS integrity intact.
#
# The .rc file is regenerated from the current vendor image, making it safe
# to re-run after "waydroid upgrade".
#
# Usage: ./waydroid-rdrand-fix.sh [--check|--dry-run|--remove] [--restart] [vendor.img]
#
set -euo pipefail

CAP='~0x4000000000000000'
RC_PATH='/etc/init/boringssl_self_test.rc'
VENDOR_IMG="${WAYDROID_VENDOR_IMG:-/var/lib/waydroid/images/vendor.img}"
DEST="/var/lib/waydroid/overlay/vendor${RC_PATH}"

MODE='install'
MODE_SET=''
RESTART=0
POSITIONAL=()

die() {
    printf 'error: %s\n' "$*" >&2
    exit 2
}

usage() {
    cat <<'EOF'
Usage: waydroid-rdrand-fix.sh [options] [path-to-vendor.img]

Options:
  --check      Check status only. Exits 0 if the overlay is up to date or not
               needed, 1 if action is required, and 2 on error.
  --dry-run    Generate and show changes without installing anything.
  --remove     Remove the overlay and stop applying the workaround.
  --restart    Stop the Waydroid session and restart the container after
               installing or removing.
  -h, --help   Show this help message.

Without options, installs (or updates) the overlay. Does nothing if already up to date.
Default image path is /var/lib/waydroid/images/vendor.img, which can be overridden
via positional argument or the WAYDROID_VENDOR_IMG environment variable.

Run as a regular user (not via sudo); you will be prompted for your password
only when writing to the overlay directory or restarting the service.
EOF
}

need_sudo() {
    command -v sudo >/dev/null 2>&1 || die "sudo is required to $1"
}

restart_container() {
    need_sudo "restart the container"
    printf '%s\n' 'Stopping Waydroid session...'
    if command -v waydroid >/dev/null 2>&1; then
        waydroid session stop >/dev/null 2>&1 || true
    fi
    printf '%s\n' 'Restarting waydroid-container...'
    sudo systemctl restart waydroid-container
    printf '%s\n' 'Done. Start your session with: waydroid session start'
}

print_verification() {
    cat <<'EOF'

Verification after starting session:
  journalctl -b --since '5 min ago' | grep -E 'CRNGT|boringssl_self_test'
Expected: "exited with status 0" and no "CRNGT failed." lines.
EOF
}

set_mode() {
    if [[ -n "$MODE_SET" && "$MODE_SET" != "$1" ]]; then
        die "cannot combine --check, --dry-run, and --remove"
    fi
    MODE="$1"
    MODE_SET="$1"
}

while (($#)); do
    case "$1" in
        --check)   set_mode 'check' ;;
        --dry-run) set_mode 'dry' ;;
        --remove)  set_mode 'remove' ;;
        --restart) RESTART=1 ;;
        -h|--help) usage; exit 0 ;;
        --)        shift; POSITIONAL+=("$@"); break ;;
        -*)        die "unknown option: $1 (use --help)" ;;
        *)         POSITIONAL+=("$1") ;;
    esac
    shift
done

if ((${#POSITIONAL[@]} > 1)); then
    die "too many arguments; only one vendor.img path is accepted"
elif ((${#POSITIONAL[@]} == 1)); then
    VENDOR_IMG="${POSITIONAL[0]}"
fi

if [[ ${EUID} -eq 0 ]]; then
    die "run this script as your regular user, not as root"
fi

# ---------------------------------------------------------------------------
# --remove mode: does not need to inspect the image.
# ---------------------------------------------------------------------------
if [[ $MODE == 'remove' ]]; then
    if [[ -e "$DEST" ]]; then
        need_sudo "remove the overlay"
        printf 'Removing %s ...\n' "$DEST"
        sudo rm -f -- "$DEST"
        [[ ! -e "$DEST" ]] || die "failed to remove $DEST"
        printf '%s\n' 'Overlay removed.'
    else
        printf 'No overlay installed (%s does not exist).\n' "$DEST"
    fi

    if waydroid status 2>/dev/null | grep -qE '^(Session|Container):[[:space:]]+RUNNING'; then
        printf '%s\n' 'Warning: container is currently running; changes will apply on restart.'
        [[ $RESTART -eq 0 ]] && printf '%s\n' 'You can run with --remove --restart.'
    fi
    [[ $RESTART -eq 1 ]] && restart_container
    print_verification
    exit 0
fi

# ---------------------------------------------------------------------------
# Install / check mode.
# ---------------------------------------------------------------------------
[[ -r "$VENDOR_IMG" ]] || die "cannot read image: $VENDOR_IMG"
[[ -f "$VENDOR_IMG" ]] || die "path is not a regular file: $VENDOR_IMG"
command -v debugfs >/dev/null 2>&1 || die "debugfs is missing (install e2fsprogs)"
command -v awk >/dev/null 2>&1 || die "awk is missing"

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/waydroid-rdrand-fix.XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT

ORIG="$WORKDIR/original.rc"
GEN="$WORKDIR/patched.rc"

# Extract original .rc from the image (without mounting it).
if ! debugfs -R "cat ${RC_PATH}" "$VENDOR_IMG" >"$ORIG" 2>"$WORKDIR/debugfs.err"; then
    cat "$WORKDIR/debugfs.err" >&2
    die "failed to extract ${RC_PATH} from $VENDOR_IMG"
fi

if [[ ! -s "$ORIG" ]]; then
    printf 'Could not find %s in %s.\n' "$RC_PATH" "$VENDOR_IMG" >&2
    if [[ -e "$DEST" ]]; then
        printf 'WARNING: an existing overlay might reintroduce that .rc: %s\n' "$DEST" >&2
        printf 'If the image no longer uses it, remove it with: %s --remove\n' "$0" >&2
    fi
    die "please inspect the image; overlay was not modified"
fi

# Check if the image already includes its own workaround.
if grep -q 'OPENSSL_ia32cap' "$ORIG"; then
    if grep -qF "OPENSSL_ia32cap $CAP" "$ORIG"; then
        printf 'Image already includes this exact workaround (%s).\n' "$CAP"
        if [[ ! -e "$DEST" ]]; then
            printf '%s\n' 'No overlay needed; nothing installed.'
            exit 0
        fi
        if cmp -s "$ORIG" "$DEST"; then
            printf 'Overlay is identical to image .rc: redundant but harmless.\n'
            printf 'You can remove it with: %s --remove\n' "$0"
            exit 0
        fi
        printf 'WARNING: overlay differs and shadows the upstream image .rc.\n' >&2
        printf 'Remove it with: %s --remove\n' "$0" >&2
        exit 1
    fi

    printf 'Image already defines OPENSSL_ia32cap, but with a different value:\n' >&2
    grep -n 'OPENSSL_ia32cap' "$ORIG" >&2 || true
    die "manual review required; overlay was not modified"
fi

if ! grep -qE '^service[[:space:]]+boringssl_self_test' "$ORIG"; then
    printf 'Image does not define boringssl_self_test services in %s.\n' "$RC_PATH" >&2
    printf 'The file path may have changed or the workaround may no longer be needed.\n' >&2
    if [[ -e "$DEST" ]]; then
        printf 'WARNING: existing overlay could reintroduce an obsolete .rc: %s\n' "$DEST" >&2
        printf 'Review and remove if appropriate with: %s --remove\n' "$0" >&2
    fi
    exit 2
fi

# Generate patched .rc:
#   - early-init action with global export (inherited by init services)
#   - per-service setenv in case boot ordering changes
{
    printf '%s\n' '# Workaround: RDRAND is unreliable on this AMD Zen CPU; force getrandom.'
    printf '%s\n' 'on early-init'
    printf '    export OPENSSL_ia32cap %s\n' "$CAP"
    printf '\n'
    awk -v cap="$CAP" '
        /^service[ \t]+boringssl_self_test/ {
            print
            printf "    setenv OPENSSL_ia32cap %s\n", cap
            next
        }
        { print }
    ' "$ORIG"
} >"$GEN"

grep -qxF "    export OPENSSL_ia32cap $CAP" "$GEN" \
    || die "failed to generate export action"

SERVICES=$(grep -cE '^service[[:space:]]+boringssl_self_test' "$ORIG" || true)
SETENVS=$(grep -cE '^    setenv OPENSSL_ia32cap ' "$GEN" || true)
[[ "$SERVICES" -gt 0 && "$SERVICES" -eq "$SETENVS" ]] \
    || die "generation mismatch: $SERVICES services vs $SETENVS setenv lines"

NEEDS_INSTALL=1
if [[ -f "$DEST" ]] && cmp -s "$GEN" "$DEST"; then
    NEEDS_INSTALL=0
fi

show_diff() {
    if [[ -f "$DEST" ]]; then
        diff -u --label 'installed' --label 'generated' "$DEST" "$GEN" || true
    else
        printf '%s\n' '(does not exist yet; would be created with these key lines)'
        grep -nE '^(on early-init|    export OPENSSL_ia32cap|service[[:space:]]+boringssl_self_test|    setenv OPENSSL_ia32cap)' "$GEN"
    fi
}

if [[ $MODE == 'check' ]]; then
    if [[ $NEEDS_INSTALL -eq 0 ]]; then
        printf 'OK: %s is up to date.\n' "$DEST"
        exit 0
    fi
    printf 'PENDING: overlay does not exist or does not match current image.\n'
    show_diff
    exit 1
fi

if [[ $MODE == 'dry' ]]; then
    if [[ $NEEDS_INSTALL -eq 0 ]]; then
        printf 'No changes: %s already matches.\n' "$DEST"
    else
        printf 'Would install to %s:\n' "$DEST"
        show_diff
    fi
    exit 0
fi

if [[ $NEEDS_INSTALL -eq 0 ]]; then
    printf 'No changes: %s already matches current image.\n' "$DEST"
else
    need_sudo "write to $DEST"
    printf 'Installing %s ...\n' "$DEST"
    sudo install -D -m 0644 -o root -g root "$GEN" "$DEST"
    cmp -s "$GEN" "$DEST" || die "installed file does not match generated output"
    printf 'Installed. SHA256: %s\n' "$(sha256sum "$DEST" | awk '{print $1}')"
fi

if waydroid status 2>/dev/null | grep -qE '^(Session|Container):[[:space:]]+RUNNING'; then
    printf '%s\n' 'Warning: container is currently running; changes will apply on restart.'
    [[ $RESTART -eq 0 ]] && printf '%s\n' 'You can run with --restart or restart manually.'
fi

[[ $RESTART -eq 1 ]] && restart_container

print_verification
