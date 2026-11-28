#!/usr/bin/env bash
#
# waydroid-rdrand-fix.sh
#
# Workaround para Waydroid cuando BoringSSL falla con "CRNGT failed." porque
# RDRAND no es fiable en la CPU (p. ej. AMD Zen con el bug de RDRAND).
#
# Fuerza OPENSSL_ia32cap=~0x4000000000000000 (limpia el bit de RDRAND) en el
# .rc de vendor mediante el overlay de usuario. No modifica las imagenes ni
# libcrypto, por lo que la integridad FIPS queda intacta.
#
# El .rc se regenera a partir de la imagen de vendor actual, asi que tambien
# sirve despues de un "waydroid upgrade".
#
# Uso: ./waydroid-rdrand-fix.sh [--check|--dry-run|--remove] [--restart] [vendor.img]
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
Uso: waydroid-rdrand-fix.sh [opciones] [ruta-vendor.img]

Opciones:
  --check      Solo comprobar. Sale 0 si el overlay esta al dia o no hace
               falta, 1 si hay que actuar y 2 si hay un error.
  --dry-run    Generar y mostrar los cambios sin instalar nada.
  --remove     Eliminar el overlay y dejar de aplicar el workaround.
  --restart    Tras instalar o eliminar, detener la sesion y reiniciar el
               contenedor.
  -h, --help   Mostrar esta ayuda.

Sin opciones instala (o actualiza) el overlay. Si ya coincide, no hace nada.
La imagen por defecto es /var/lib/waydroid/images/vendor.img y se puede
cambiar con el argumento posicional o con WAYDROID_VENDOR_IMG.

Ejecutalo como tu usuario normal (no con sudo); pedira contrasena solo para
escribir en el overlay o reiniciar el servicio.
EOF
}

need_sudo() {
    command -v sudo >/dev/null 2>&1 || die "se necesita sudo para $1"
}

restart_container() {
    need_sudo "reiniciar el contenedor"
    printf '%s\n' 'Deteniendo la sesion de Waydroid...'
    if command -v waydroid >/dev/null 2>&1; then
        waydroid session stop >/dev/null 2>&1 || true
    fi
    printf '%s\n' 'Reiniciando waydroid-container...'
    sudo systemctl restart waydroid-container
    printf '%s\n' 'Hecho. Arranca la sesion con: waydroid session start'
}

print_verification() {
    cat <<'EOF'

Verificacion tras arrancar:
  journalctl -b --since '5 min ago' | grep -E 'CRNGT|boringssl_self_test'
Exito: "exited with status 0" y ninguna linea "CRNGT failed.".
EOF
}

set_mode() {
    if [[ -n "$MODE_SET" && "$MODE_SET" != "$1" ]]; then
        die "no combines --check, --dry-run y --remove entre si"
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
        -*)        die "opcion desconocida: $1 (usa --help)" ;;
        *)         POSITIONAL+=("$1") ;;
    esac
    shift
done

if ((${#POSITIONAL[@]} > 1)); then
    die "demasiados argumentos; solo se admite una ruta de vendor.img"
elif ((${#POSITIONAL[@]} == 1)); then
    VENDOR_IMG="${POSITIONAL[0]}"
fi

if [[ ${EUID} -eq 0 ]]; then
    die "ejecuta el script como tu usuario normal, no como root"
fi

# ---------------------------------------------------------------------------
# Modo --remove: no necesita leer la imagen.
# ---------------------------------------------------------------------------
if [[ $MODE == 'remove' ]]; then
    if [[ -e "$DEST" ]]; then
        need_sudo "eliminar el overlay"
        printf 'Eliminando %s ...\n' "$DEST"
        sudo rm -f -- "$DEST"
        [[ ! -e "$DEST" ]] || die "no pude eliminar $DEST"
        printf '%s\n' 'Overlay eliminado.'
    else
        printf 'No hay overlay instalado (%s no existe).\n' "$DEST"
    fi

    if waydroid status 2>/dev/null | grep -qE '^(Session|Container):[[:space:]]+RUNNING'; then
        printf '%s\n' 'Aviso: el contenedor esta en marcha; el cambio se aplicara al reiniciarlo.'
        [[ $RESTART -eq 0 ]] && printf '%s\n' 'Puedes usar --remove --restart.'
    fi
    [[ $RESTART -eq 1 ]] && restart_container
    print_verification
    exit 0
fi

# ---------------------------------------------------------------------------
# Instalar / comprobar.
# ---------------------------------------------------------------------------
[[ -r "$VENDOR_IMG" ]] || die "no puedo leer la imagen: $VENDOR_IMG"
[[ -f "$VENDOR_IMG" ]] || die "la ruta no es un archivo: $VENDOR_IMG"
command -v debugfs >/dev/null 2>&1 || die "falta debugfs (paquete e2fsprogs)"
command -v awk >/dev/null 2>&1 || die "falta awk"

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/waydroid-rdrand-fix.XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT

ORIG="$WORKDIR/original.rc"
GEN="$WORKDIR/patched.rc"

# Extraer el .rc original de la imagen (sin montarla).
if ! debugfs -R "cat ${RC_PATH}" "$VENDOR_IMG" >"$ORIG" 2>"$WORKDIR/debugfs.err"; then
    cat "$WORKDIR/debugfs.err" >&2
    die "no pude extraer ${RC_PATH} de $VENDOR_IMG"
fi

if [[ ! -s "$ORIG" ]]; then
    printf 'No encontre %s en %s.\n' "$RC_PATH" "$VENDOR_IMG" >&2
    if [[ -e "$DEST" ]]; then
        printf 'AVISO: existe un overlay que podria reintroducir ese .rc: %s\n' "$DEST" >&2
        printf 'Si la imagen ya no lo usa, quitalo con: %s --remove\n' "$0" >&2
    fi
    die "revisa la imagen; no se ha tocado el overlay"
fi

# La imagen ya trae un workaround propio.
if grep -q 'OPENSSL_ia32cap' "$ORIG"; then
    if grep -qF "OPENSSL_ia32cap $CAP" "$ORIG"; then
        printf 'La imagen ya incluye este mismo workaround (%s).\n' "$CAP"
        if [[ ! -e "$DEST" ]]; then
            printf '%s\n' 'No hace falta overlay; no se instala nada.'
            exit 0
        fi
        if cmp -s "$ORIG" "$DEST"; then
            printf 'El overlay es identico al .rc de la imagen: redundante pero inocuo.\n'
            printf 'Puedes quitarlo con: %s --remove\n' "$0"
            exit 0
        fi
        printf 'AVISO: el overlay contiene otra version y oculta el .rc de la imagen.\n' >&2
        printf 'Quitalo con: %s --remove\n' "$0" >&2
        exit 1
    fi

    printf 'La imagen ya define OPENSSL_ia32cap, pero con otro valor:\n' >&2
    grep -n 'OPENSSL_ia32cap' "$ORIG" >&2 || true
    die "revisalo manualmente; no se ha tocado el overlay"
fi

if ! grep -qE '^service[[:space:]]+boringssl_self_test' "$ORIG"; then
    printf 'La imagen no define servicios boringssl_self_test en %s.\n' "$RC_PATH" >&2
    printf 'Puede que el archivo haya cambiado de ruta o que ya no haga falta el workaround.\n' >&2
    if [[ -e "$DEST" ]]; then
        printf 'AVISO: el overlay existente podria reintroducir un .rc obsoleto: %s\n' "$DEST" >&2
        printf 'Revisalo y, si procede, quitalo con: %s --remove\n' "$0" >&2
    fi
    exit 2
fi

# Generar el .rc parcheado:
#   - accion early-init con export global (init lo hereda a los servicios)
#   - setenv por servicio, por si el orden de arranque cambia
{
    printf '%s\n' '# Workaround: RDRAND no es fiable en este AMD Zen; forzar getrandom.'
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
    || die "fallo al generar la accion export"

SERVICES=$(grep -cE '^service[[:space:]]+boringssl_self_test' "$ORIG" || true)
SETENVS=$(grep -cE '^    setenv OPENSSL_ia32cap ' "$GEN" || true)
[[ "$SERVICES" -gt 0 && "$SERVICES" -eq "$SETENVS" ]] \
    || die "generacion inconsistente: $SERVICES servicios y $SETENVS setenv"

NEEDS_INSTALL=1
if [[ -f "$DEST" ]] && cmp -s "$GEN" "$DEST"; then
    NEEDS_INSTALL=0
fi

show_diff() {
    if [[ -f "$DEST" ]]; then
        diff -u --label 'instalado' --label 'generado' "$DEST" "$GEN" || true
    else
        printf '%s\n' '(no existe todavia; se crearia con este contenido clave)'
        grep -nE '^(on early-init|    export OPENSSL_ia32cap|service[[:space:]]+boringssl_self_test|    setenv OPENSSL_ia32cap)' "$GEN"
    fi
}

if [[ $MODE == 'check' ]]; then
    if [[ $NEEDS_INSTALL -eq 0 ]]; then
        printf 'OK: %s esta actualizado.\n' "$DEST"
        exit 0
    fi
    printf 'PENDIENTE: el overlay no existe o no coincide con la imagen actual.\n'
    show_diff
    exit 1
fi

if [[ $MODE == 'dry' ]]; then
    if [[ $NEEDS_INSTALL -eq 0 ]]; then
        printf 'Sin cambios: %s ya coincide.\n' "$DEST"
    else
        printf 'Se instalaria en %s:\n' "$DEST"
        show_diff
    fi
    exit 0
fi

if [[ $NEEDS_INSTALL -eq 0 ]]; then
    printf 'Sin cambios: %s ya coincide con la imagen actual.\n' "$DEST"
else
    need_sudo "escribir en $DEST"
    printf 'Instalando %s ...\n' "$DEST"
    sudo install -D -m 0644 -o root -g root "$GEN" "$DEST"
    cmp -s "$GEN" "$DEST" || die "la instalacion no coincide con lo generado"
    printf 'Instalado. SHA256: %s\n' "$(sha256sum "$DEST" | awk '{print $1}')"
fi

if waydroid status 2>/dev/null | grep -qE '^(Session|Container):[[:space:]]+RUNNING'; then
    printf '%s\n' 'Aviso: el contenedor esta en marcha; el cambio se aplicara al reiniciarlo.'
    [[ $RESTART -eq 0 ]] && printf '%s\n' 'Puedes usar --restart o reiniciar manualmente.'
fi

[[ $RESTART -eq 1 ]] && restart_container

print_verification
