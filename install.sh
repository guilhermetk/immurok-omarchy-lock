#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOF'
Usage: ./install.sh [--user <username>] [--force]

Installs immurok BLE fingerprint unlock for the Omarchy lock screen.
Can be run as your normal user (prompts for sudo) or via `sudo ./install.sh`.

Options:
  --user <name>  Target user to grant lock-screen touch access (defaults to $SUDO_USER or $USER)
  --force        Overwrite an existing non-immurok ~/.local/bin/fprintd-list
  -h, --help     Show this help
EOF
}

TARGET_USER=""
FORCE=0

while (( $# > 0 )); do
  case $1 in
    --user)
      [[ $# -ge 2 ]] || { echo "Missing argument for --user" >&2; exit 2; }
      TARGET_USER=$2
      shift 2
      ;;
    --force)
      FORCE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z $TARGET_USER ]]; then
  if (( EUID == 0 )); then
    TARGET_USER=${SUDO_USER:-}
    if [[ -z $TARGET_USER && -n ${PKEXEC_UID:-} ]]; then
      TARGET_USER=$(getent passwd "$PKEXEC_UID" | cut -d: -f1)
    fi
  else
    TARGET_USER=${USER:-$(id -un)}
  fi
fi

if [[ -z $TARGET_USER || $TARGET_USER == "root" ]]; then
  echo "Refusing to install for root. Run as your normal user (or pass --user <name>)." >&2
  exit 1
fi

if [[ ! $TARGET_USER =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || ! id -u "$TARGET_USER" >/dev/null 2>&1; then
  echo "Invalid user: $TARGET_USER" >&2
  exit 1
fi

TARGET_UID=$(id -u "$TARGET_USER")
TARGET_GROUP=$(id -gn "$TARGET_USER")
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
if [[ -z $TARGET_HOME || ! -d $TARGET_HOME ]]; then
  echo "Could not find home directory for user: $TARGET_USER" >&2
  exit 1
fi

if [[ ! -f /usr/lib/security/pam_immurok.so ]]; then
  echo "Error: /usr/lib/security/pam_immurok.so not found. Install immurok first." >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required." >&2
  exit 1
fi

as_root() {
  if (( EUID == 0 )); then
    "$@"
  else
    sudo "$@"
  fi
}

SHIM_DST="$TARGET_HOME/.local/bin/fprintd-list"
LISTENER_DST="$TARGET_HOME/.local/bin/immurok-omarchy-lock-listener"
SERVICE_DST="$TARGET_HOME/.config/systemd/user/immurok-omarchy-lock.service"
HOOK_DST="$TARGET_HOME/.config/omarchy/hooks/post-update.d/immurok-lock-restore"

user_systemctl() {
  if (( EUID == 0 )); then
    local runtime_dir="/run/user/$TARGET_UID"
    [[ -S "$runtime_dir/bus" ]] || return 1
    runuser -u "$TARGET_USER" -- env \
      "XDG_RUNTIME_DIR=$runtime_dir" \
      "DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime_dir/bus" \
      systemctl --user "$@"
  else
    systemctl --user "$@"
  fi
}

if [[ -e $SHIM_DST ]] && ! grep -q "immurok" "$SHIM_DST" 2>/dev/null; then
  if (( FORCE == 0 )); then
    echo "Refusing to overwrite existing non-immurok $SHIM_DST (re-run with --force to replace)." >&2
    exit 1
  fi
fi

if [[ -x /usr/bin/fprintd-list ]]; then
  echo "Note: /usr/bin/fprintd-list is installed; the shim will defer to it while present."
fi

# Generate and validate sudoers before touching /etc.
TMP_SUDOERS=$(mktemp)
trap 'rm -f "$TMP_SUDOERS"' EXIT

cat >"$TMP_SUDOERS" <<EOF
# Lets the Omarchy lock screen ask the immurok daemon (root-only) for a touch.
$TARGET_USER ALL=(root) NOPASSWD: /usr/local/lib/immurok-lock/verify ""
Defaults!/usr/local/lib/immurok-lock/verify !syslog, !log_allowed, !use_pty
EOF

as_root visudo -cf "$TMP_SUDOERS"

echo "Installing root helper, PAM configs, and sudoers rule..."
as_root install -Dm755 -o root -g root "$SCRIPT_DIR/lib/verify" /usr/local/lib/immurok-lock/verify
as_root install -Dm644 -o root -g root "$SCRIPT_DIR/pam/immurok-login" /etc/pam.d/immurok-login
as_root install -Dm644 -o root -g root "$SCRIPT_DIR/pam/omarchy-lock-fingerprint" /etc/pam.d/omarchy-lock-fingerprint
as_root install -Dm440 -o root -g root "$TMP_SUDOERS" /etc/sudoers.d/immurok-lock

# Clean up legacy files from earlier versions of this setup if present.
as_root rm -f /usr/local/bin/immurok-lock-auth /etc/pam.d/immurok-lock

echo "Installing user fprintd-list shim, logind lock listener, and Omarchy post-update hook..."
if (( EUID == 0 )); then
  install -Dm755 -o "$TARGET_USER" -g "$TARGET_GROUP" "$SCRIPT_DIR/bin/fprintd-list" "$SHIM_DST"
  install -Dm755 -o "$TARGET_USER" -g "$TARGET_GROUP" "$SCRIPT_DIR/bin/immurok-omarchy-lock-listener" "$LISTENER_DST"
  install -Dm644 -o "$TARGET_USER" -g "$TARGET_GROUP" "$SCRIPT_DIR/systemd/immurok-omarchy-lock.service" "$SERVICE_DST"
  install -Dm755 -o "$TARGET_USER" -g "$TARGET_GROUP" "$SCRIPT_DIR/hooks/immurok-lock-restore" "$HOOK_DST"
else
  install -Dm755 "$SCRIPT_DIR/bin/fprintd-list" "$SHIM_DST"
  install -Dm755 "$SCRIPT_DIR/bin/immurok-omarchy-lock-listener" "$LISTENER_DST"
  install -Dm644 "$SCRIPT_DIR/systemd/immurok-omarchy-lock.service" "$SERVICE_DST"
  install -Dm755 "$SCRIPT_DIR/hooks/immurok-lock-restore" "$HOOK_DST"
fi

if user_systemctl daemon-reload >/dev/null 2>&1 && \
   user_systemctl enable --now immurok-omarchy-lock.service >/dev/null 2>&1 && \
   user_systemctl restart immurok-omarchy-lock.service >/dev/null 2>&1; then
  echo "Enabled and started immurok-omarchy-lock.service (long-press to lock)."
else
  echo "Note: could not enable immurok-omarchy-lock.service automatically; run:"
  echo "  systemctl --user daemon-reload && systemctl --user enable --now immurok-omarchy-lock.service"
fi

echo
echo "Installed immurok lock-screen unlock for $TARGET_USER."

# Best-effort post-install checks (when run as the target user in a live session).
if (( EUID != 0 )) && command -v immurok-cli >/dev/null 2>&1; then
  if settings_out=$(LC_ALL=C immurok-cli settings 2>/dev/null); then
    if grep -qiE 'screen.*off' <<<"$settings_out"; then
      echo "Note: immurok's Screen unlock setting appears OFF. Enable it with:"
      echo "  immurok-cli set screen on"
    fi
  fi
  if ! "$SHIM_DST" "$TARGET_USER" 2>/dev/null | grep -qE '^[[:space:]]*-[[:space:]]*#[0-9]+:'; then
    echo "Note: no enrolled immurok fingers were reported right now. Make sure the"
    echo "daemon is running and at least one finger is enrolled (immurok-cli fp list)."
  fi
fi

if (( EUID != 0 )) && [[ ":$PATH:" != *":$TARGET_HOME/.local/bin:"* ]]; then
  echo "Note: $TARGET_HOME/.local/bin is not in your current PATH (omarchy-shell adds it by default)."
fi

echo "Lock your screen (Super+Ctrl+L) to test touch unlock."
