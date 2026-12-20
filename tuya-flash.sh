#!/usr/bin/env bash
#
# tuya-flash.sh - launcher for this tuya-convert fork with three adaptations
# over the stock scripts:
#
#   1) WLAN adapter as a --wlan=NAME option (default: wlan0), written into
#      config.txt (which otherwise ships with a host-specific WLAN=wlp8s0).
#   2) Python dependencies installed in a project-local venv instead of
#      `sudo python3 -m pip install --user ...` (which aborts on modern Debian
#      because of PEP 668 / externally-managed-environment). The Python scripts
#      are re-pointed at the venv interpreter via their shebang.
#   3) A preflight that determines whether we need sudo and reports, for the
#      privileged tools it uses (iw, ip, nmcli, iptables, ...), whether they
#      need elevation - so the flash run doesn't block on a surprise prompt.
#
# It edits config.txt and the script shebangs (both idempotent, re-applied each
# run) and then launches ./start_flash.sh. Run it as a normal user; it elevates
# per command, like the stock scripts do.
#
# See --help for options. Run `./tuya-flash.sh --help`.
#
set -euo pipefail

# iw/ip/hostapd/dnsmasq live in /usr/sbin, which a normal user's PATH often
# omits - setup_checks.sh then fails with "iw: command not found" even though
# the tool is installed (it is found under sudo, where root has sbin on PATH).
# Put the sbin dirs on PATH up front; child processes (start_flash.sh,
# setup_checks.sh, ...) inherit it.
export PATH="/usr/sbin:/sbin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- defaults (env vars are read as defaults; a flag overrides its env var) --
WLAN="wlan0"
TUYA_DIR="${TUYA_DIR:-$SCRIPT_DIR}"
VENV="${VENV:-}"
SKIP_APT="${SKIP_APT:-0}"
SETUP_ONLY="${SETUP_ONLY:-0}"

log()  { printf '\033[1;34m[tuya-flash]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n'       "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n'      "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
tuya-flash.sh - launcher for this tuya-convert fork with venv + sudo preflight.

Usage:
  tuya-flash.sh [--wlan=NAME] [--tuya-dir=PATH] [--venv=PATH] [--skip-apt] [--setup-only]
  tuya-flash.sh --help

Options:
  --wlan=NAME       AP Wi-Fi adapter to use           (default: wlan0)
  --tuya-dir=PATH   path to this tuya-convert checkout (default: this script's directory)
  --venv=PATH       venv path                         (default: <tuya-dir>/.venv)
  --skip-apt        skip installing the apt packages  (if already installed)
  --setup-only      do setup (apt/venv/config) but don't launch start_flash.sh
  -h, --help        show this help and exit

Env vars TUYA_DIR / VENV / SKIP_APT / SETUP_ONLY are read as defaults;
a command-line flag wins over the matching env var.

Examples:
  ./tuya-flash.sh --wlan=wlan1
  ./tuya-flash.sh --wlan=wlan1 --skip-apt
  ./tuya-flash.sh --setup-only
EOF
}

# --- parse options ----------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --wlan=*)      WLAN="${1#*=}" ;;
    --wlan)        shift; [ $# -gt 0 ] || die "--wlan needs a value (try --help)"; WLAN="$1" ;;
    --tuya-dir=*)  TUYA_DIR="${1#*=}" ;;
    --tuya-dir)    shift; [ $# -gt 0 ] || die "--tuya-dir needs a value (try --help)"; TUYA_DIR="$1" ;;
    --venv=*)      VENV="${1#*=}" ;;
    --venv)        shift; [ $# -gt 0 ] || die "--venv needs a value (try --help)"; VENV="$1" ;;
    --skip-apt)    SKIP_APT=1 ;;
    --setup-only)  SETUP_ONLY=1 ;;
    -h|--help)     usage; exit 0 ;;
    --)            shift; break ;;
    -*)            die "unknown option: $1 (try --help)" ;;
    *)             die "unexpected argument: $1 (try --help)" ;;
  esac
  shift
done
: "${VENV:=$TUYA_DIR/.venv}"

# --- constants --------------------------------------------------------------
# PyPI deps from install_prereq.sh (sslpsk is built from git; needs the apt
# build deps libssl-dev / python3-dev below).
PY_DEPS=(paho-mqtt tornado pycryptodomex "git+https://github.com/drbild/sslpsk.git")
# System packages (Debian path of install_prereq.sh), minus the python3-pip
# bits we no longer install system-wide. build-essential/libssl-dev/python3-dev
# are kept because sslpsk compiles against them inside the venv.
APT_PKGS=(git iw dnsmasq rfkill hostapd screen curl build-essential
          python3-venv python3-dev mosquitto haveged net-tools libssl-dev
          iproute2 iputils-ping)
# Privileged / network tools tuya-convert uses across its scripts (superset).
PRIV_TOOLS=(iw ip rfkill hostapd dnsmasq iptables screen mosquitto)

# --- validate target --------------------------------------------------------
[ -d "$TUYA_DIR" ]                || die "TUYA_DIR not found: $TUYA_DIR"
[ -f "$TUYA_DIR/start_flash.sh" ] || die "$TUYA_DIR has no start_flash.sh - wrong directory?"
[ -f "$TUYA_DIR/config.txt" ]     || die "$TUYA_DIR has no config.txt - wrong directory?"

# ---------------------------------------------------------------------------
# 3) Privilege preflight
# ---------------------------------------------------------------------------
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
  log "running as root - no sudo needed"
else
  command -v sudo >/dev/null 2>&1 || die "not root and 'sudo' is not installed"
  SUDO="sudo"
  log "not root - privileged commands will use sudo"
  # Prime sudo now so start_flash.sh doesn't stall on a password prompt mid-run.
  if ! sudo -n true 2>/dev/null; then
    warn "sudo needs a password - authenticate now:"
    sudo -v || die "sudo authentication failed"
  fi
fi

# Report whether each privileged tool is present and whether it needs sudo.
# $1 = tool, rest = a harmless read-only subcommand to probe with.
check_priv() {
  local tool="$1"; shift
  if ! command -v "$tool" >/dev/null 2>&1; then
    warn "$tool: not installed"
    return 0
  fi
  if "$tool" "$@" >/dev/null 2>&1; then
    log "$tool: usable without sudo"
  elif [ -n "$SUDO" ] && $SUDO "$tool" "$@" >/dev/null 2>&1; then
    log "$tool: needs sudo"
  else
    warn "$tool: could not run '$tool $*' even with sudo - check installation/permissions"
  fi
}
log "checking privileged commands ..."
check_priv iw dev
check_priv ip link show
check_priv nmcli -t -f RUNNING general   # only if NetworkManager is present
check_priv iptables -L -n
# hostapd/dnsmasq have no safe read-only probe; just confirm they exist.
for t in hostapd dnsmasq screen mosquitto; do
  command -v "$t" >/dev/null 2>&1 && log "$t: present ($(command -v "$t"))" || warn "$t: not installed"
done

# ---------------------------------------------------------------------------
# System packages (apt) - skippable
# ---------------------------------------------------------------------------
if [ "$SKIP_APT" = "1" ]; then
  log "--skip-apt - not touching apt packages"
elif command -v apt-get >/dev/null 2>&1; then
  log "installing system packages via apt ..."
  $SUDO apt-get update
  $SUDO apt-get install -y "${APT_PKGS[@]}"
else
  warn "apt-get not found - install these yourself: ${APT_PKGS[*]}"
fi

# ---------------------------------------------------------------------------
# 2) Python deps in a venv + re-point the script shebangs at it
# ---------------------------------------------------------------------------
if [ ! -x "$VENV/bin/python3" ]; then
  log "creating venv at $VENV"
  python3 -m venv "$VENV"
fi
log "installing Python deps into the venv (no system-wide pip) ..."
"$VENV/bin/python3" -m pip install --upgrade pip wheel setuptools
"$VENV/bin/python3" -m pip install --upgrade "${PY_DEPS[@]}"

# sslpsk is what actually gates the flash (scripts/psk-frontend.py). Fail loudly
# here rather than deep inside start_flash.sh if its C extension did not build.
"$VENV/bin/python3" -c "import sslpsk" 2>/dev/null \
  || die "sslpsk is not importable in the venv - its build failed (needs libssl-dev + python3-dev). See the pip output above."

# Re-point the shebang of EVERY *.py in the checkout at the venv interpreter.
# The scripts live under scripts/ (and scripts/smartconfig/), so a find is more
# robust than a hand-maintained path list. The absolute venv path works under
# sudo, where an activated venv on PATH would be dropped by secure_path.
log "re-pointing *.py shebangs at the venv interpreter ..."
while IFS= read -r p; do
  if head -1 "$p" 2>/dev/null | grep -qE '^#!.*python'; then
    sed -i "1s|^#!.*python.*|#!$VENV/bin/python3|" "$p"
    log "  ${p#"$TUYA_DIR"/} -> venv"
  fi
done < <(find "$TUYA_DIR" -name '*.py' -not -path "$VENV/*")

# ---------------------------------------------------------------------------
# 1) WLAN adapter -> config.txt
# ---------------------------------------------------------------------------
log "setting WLAN=$WLAN in config.txt"
if grep -q '^WLAN=' "$TUYA_DIR/config.txt"; then
  sed -i "s|^WLAN=.*|WLAN=$WLAN|" "$TUYA_DIR/config.txt"
else
  printf 'WLAN=%s\n' "$WLAN" >> "$TUYA_DIR/config.txt"
fi

# ---------------------------------------------------------------------------
# Launch
# ---------------------------------------------------------------------------
if [ "$SETUP_ONLY" = "1" ]; then
  log "--setup-only - setup done, not launching start_flash.sh"
  exit 0
fi
log "launching start_flash.sh on adapter $WLAN ..."
cd "$TUYA_DIR"
exec ./start_flash.sh
