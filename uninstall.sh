#!/bin/bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./uninstall.sh [--user <username>]

Removes the immurok Omarchy lock-screen integration and restores password-only
locking. Safe to run when real fprintd is installed (only removes files that
reference immurok).
EOF
}

TARGET_USER=""

while (( $# > 0 )); do
  case $1 in
    --user)
      [[ $# -ge 2 ]] || { echo "Missing argument for --user" >&2; exit 2; }
      TARGET_USER=$2
      shift 2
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
  echo "Specify a non-root user via --user <name> or run as your normal user." >&2
  exit 1
fi

TARGET_UID=$(id -u "$TARGET_USER")
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
if [[ -z $TARGET_HOME || ! -d $TARGET_HOME ]]; then
  echo "Could not find home directory for user: $TARGET_USER" >&2
  exit 1
fi

as_root() {
  if (( EUID == 0 )); then
    "$@"
  else
    sudo "$@"
  fi
}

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

echo "Removing system files..."
if [[ -f /etc/pam.d/omarchy-lock-fingerprint ]] && grep -q "immurok-lock" /etc/pam.d/omarchy-lock-fingerprint 2>/dev/null; then
  as_root rm -f /etc/pam.d/omarchy-lock-fingerprint
fi

as_root rm -rf \
  /etc/pam.d/immurok-login \
  /etc/pam.d/immurok-lock \
  /etc/sudoers.d/immurok-lock \
  /usr/local/lib/immurok-lock \
  /usr/local/bin/immurok-lock-auth

echo "Removing user shim, logind lock listener, and Omarchy post-update hook..."
user_systemctl disable --now immurok-omarchy-lock.service >/dev/null 2>&1 || true

SHIM_DST="$TARGET_HOME/.local/bin/fprintd-list"
if [[ -f $SHIM_DST ]] && grep -q "immurok" "$SHIM_DST" 2>/dev/null; then
  rm -f "$SHIM_DST"
fi

rm -f \
  "$TARGET_HOME/.local/bin/immurok-omarchy-lock-listener" \
  "$TARGET_HOME/.config/systemd/user/immurok-omarchy-lock.service" \
  "$TARGET_HOME/.config/omarchy/hooks/post-update.d/immurok-lock-restore"

user_systemctl daemon-reload >/dev/null 2>&1 || true

echo "Uninstalled immurok lock-screen unlock."
