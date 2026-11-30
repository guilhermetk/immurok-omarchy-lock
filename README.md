# immurok-omarchy-lock

Fingerprint **unlock** and **long-press to lock** with an [immurok](https://immurok.com) BLE key on the [Omarchy](https://omarchy.org) lock screen (`omarchy-shell` / Quickshell).

Password unlock (`/etc/pam.d/omarchy-lock-password`) is left untouched and continues working as fallback.

## Why this is needed

1. **immurok's built-in lock & unlock target GNOME/KDE (`logind`).** Its daemon unlocks via `loginctl unlock-session` (watching `LockedHint`) and locks via `loginctl lock-session` (on long-press). Omarchy's Quickshell lock uses Wayland `ext-session-lock` directly, never sets `LockedHint`, and doesn't listen for logind's `Lock` or `Unlock` session signals.
2. **Omarchy expects `fprintd`.** Its lock plugin (`/usr/share/omarchy/shell/plugins/lock/Service.qml`) only runs `/etc/pam.d/omarchy-lock-fingerprint` when `fprintd-list $USER` prints enrolled fingers (` - #<n>: ...`).
3. **`immurok-daemon` rejects unprivileged `AUTH` requests.** Omarchy's lock runs PAM as the logged-in user (e.g. uid 1000), while `immurok-daemon` only accepts PAM `AUTH` from `root` or `polkitd`.
4. **Omarchy expects a PAM message within 20 s.** `pam_immurok.so` writes directly to `/dev/tty` instead of calling `PAM_CONV`, so without an explicit stdout info line, Omarchy's `REACH_TIMEOUT_MS` treats the reader as unreachable.

## Prerequisites

- Omarchy with the Quickshell lock screen (`omarchy-shell`)
- `immurok` installed, paired, and at least one authentication fingerprint enrolled (`immurok-cli fp list`)
- immurok's **Screen unlock** (and optionally **Long-press lock**) enabled:
  ```bash
  immurok-cli set screen on
  immurok-cli set lock on
  ```
- `python3` (installed by default on Omarchy)

## Install

```bash
git clone https://github.com/guilhermetk/immurok-omarchy-lock.git
cd immurok-omarchy-lock
./install.sh
```

Then lock your screen (`Super+Ctrl+L`) and touch the immurok key.

> You can also run `sudo ./install.sh` or pass `--user <username>` if installing for another account.

## Uninstall

```bash
./uninstall.sh
```

This removes all installed files (and leaves real `fprintd` untouched if present), returning the lock screen to password-only.

## How it works

### Touch to unlock

```text
omarchy-shell lock (runs as your user)
  ├─ checks `fprintd-list $USER` → ~/.local/bin/fprintd-list shim (reads `immurok-cli fp list`)
  └─ PAM service: /etc/pam.d/omarchy-lock-fingerprint
       auth required pam_exec.so quiet quiet_log stdout /usr/bin/sudo -n /usr/local/lib/immurok-lock/verify
         └─ sudoers (/etc/sudoers.d/immurok-lock: NOPASSWD, exact empty args, !syslog, !log_allowed, !use_pty)
              └─ /usr/local/lib/immurok-lock/verify (python3 -I, runs as root)
                   ├─ checks /run/immurok/pam.sock exists
                   ├─ watches stdout pipe (fd 1) for POLLERR so abort/password-unlock cancels BLE immediately
                   ├─ prints "Touch the immurok key" (satisfies Omarchy's 20 s reachability timer)
                   └─ libpam pam_authenticate($SUDO_USER, service="immurok-login")
                        └─ /etc/pam.d/immurok-login → auth required pam_immurok.so timeout=30
                             └─ immurok-daemon accepts caller (root) and checks its "Screen unlock" setting
```

### Long-press to lock

```text
immurok key (long-press)
  └─ immurok-daemon → `loginctl lock-session <id>`
       └─ systemd-logind emits `org.freedesktop.login1.Session.Lock` on `/org/freedesktop/login1/session/<id>`
            └─ immurok-omarchy-lock.service (~/.local/bin/immurok-omarchy-lock-listener)
                 └─ if not already locked: `omarchy-system-lock`
```

As a side benefit, standard `loginctl lock-session` also works on Omarchy once this user service is enabled.

### Notable design details

- **Respects immurok's own "Screen unlock" toggle:** `immurok-daemon` gates PAM services containing `login` or `gdm` under its `unlock_screen` setting (anything else falls under `unlock_sudo`). Naming the root PAM service `immurok-login` lets you toggle lock-screen unlock independently of `sudo` in the immurok app or with `immurok-cli set screen on|off`.
- **No lingering BLE auth on password unlock:** When Omarchy aborts the fingerprint PAM context (e.g. you typed your password), `verify` detects the closed stdout pipe (`POLLERR`) and exits immediately, closing `/run/immurok/pam.sock` so `immurok-daemon` cancels the pending touch request instead of hanging for 30 s.
- **Survives Omarchy updates automatically:** `omarchy-apply-lock` deletes `/etc/pam.d/omarchy-lock-fingerprint` when `/usr/bin/fprintd-list` isn't installed. An Omarchy `post-update` hook (`~/.config/omarchy/hooks/post-update.d/immurok-lock-restore`) runs right after migrations during `omarchy update` and restores it automatically.
- **Transient daemon failures don't disable fingerprint:** The `fprintd-list` shim keeps `immurok-cli` errors distinct from `"has no fingers enrolled"`, so Omarchy retries via its backoff timer if `immurok-daemon` is still starting up.
- **No journal spam:** `sudoers` sets `!syslog, !log_allowed` and `pam_exec.so` sets `quiet quiet_log`.
- **Battery friendly when blanked:** Omarchy's lock automatically pauses fingerprint polling after the display blanks (5 s idle) until the screen wakes.

## Security model

The sudoers rule allows **only** your user to run `/usr/local/lib/immurok-lock/verify` with **no arguments** (`""`).

- `verify` runs Python in isolated mode (`-I`), loads `libpam.so.0` / `libc.so.6` directly, refuses `root` or invalid `SUDO_USER`, rejects any PAM password prompt (`PAM_CONV_ERR`), and only returns pass/fail via exit code.
- Any process running as your user can invoke `verify`, which only triggers a physical touch request on your immurok key and returns an exit code — no elevation, no shell, and no secret output.

## Installed files

| File | Owner / Mode | Purpose |
|---|---|---|
| `/etc/pam.d/omarchy-lock-fingerprint` | `root:root 0644` | Lock-screen PAM service (`pam_exec` → `sudo` → `verify`) |
| `/etc/pam.d/immurok-login` | `root:root 0644` | Root-side PAM service (`pam_immurok.so timeout=30`) |
| `/usr/local/lib/immurok-lock/verify` | `root:root 0755` | Isolated root PAM helper (`python3 -I`) |
| `/etc/sudoers.d/immurok-lock` | `root:root 0440` | `NOPASSWD` rule for `verify ""` only |
| `~/.local/bin/fprintd-list` | user `0755` | Translates `immurok-cli fp list` for Omarchy |
| `~/.local/bin/immurok-omarchy-lock-listener` | user `0755` | Listens for logind `Session.Lock` and calls `omarchy-system-lock` |
| `~/.config/systemd/user/immurok-omarchy-lock.service` | user `0644` | Runs the logind lock listener for the graphical session |
| `~/.config/omarchy/hooks/post-update.d/immurok-lock-restore` | user `0755` | Restores PAM file after `omarchy update` |

## Troubleshooting

```bash
# Check Omarchy lock state (fingerprint / fingerprintUnavailable flags)
omarchy-shell lock status

# Check long-press lock listener service
systemctl --user status immurok-omarchy-lock.service

# Check shim output (should print " - #0: ..." lines)
~/.local/bin/fprintd-list "$USER"

# Verify immurok "Screen unlock" and "Long-press lock" settings and check daemon logs
immurok-cli settings
immurok-cli logs

# Test the root helper directly in a terminal (should prompt for a key touch)
sudo -n /usr/local/lib/immurok-lock/verify && echo OK || echo FAIL

# Check lock-screen journal events
journalctl --since "-10 min" | grep -E "omarchy lock|pam_exec|immurok"
```
