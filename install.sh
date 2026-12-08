#!/usr/bin/env bash
# ssh-bootstrap for Linux and macOS.
#
#   curl -fsSL https://raw.githubusercontent.com/lucas10xai/ssh-bootstrap/main/install.sh \
#     | sudo TS_AUTHKEY=tskey-auth-xxxx bash
#
# What it does: installs Tailscale and joins the tailnet, installs/enables the
# OpenSSH server, authorizes the public key from authorized_keys.pub, disables
# password logins, and lets port 22 in ONLY through the Tailscale interface.
# It never opens port 22 to the public internet.
#
# Environment:
#   TS_AUTHKEY     optional. Without it the script prints a login URL to approve
#                  once in a browser (machine joins after approval)
#   TS_HOSTNAME    tailnet hostname (default: system hostname)
#   TS_TAGS        comma list, e.g. tag:server (only if the auth key allows it)
#   TARGET_USER    account that receives the SSH key (default: $SUDO_USER, else
#                  the console user on macOS, else root)
#   HARDEN         1 (default) disables SSH password logins; 0 leaves them alone
#   BOOTSTRAP_RAW_BASE  where authorized_keys.pub is fetched from

set -euo pipefail

RAW_BASE="${BOOTSTRAP_RAW_BASE:-https://raw.githubusercontent.com/lucas10xai/ssh-bootstrap/main}"
TS_HOSTNAME="${TS_HOSTNAME:-}"
TS_TAGS="${TS_TAGS:-}"
HARDEN="${HARDEN:-1}"
TARGET_USER="${TARGET_USER:-}"
SSHD_CFG=/etc/ssh/sshd_config
DROPIN=/etc/ssh/sshd_config.d/00-ssh-bootstrap.conf
MARKER="# managed by ssh-bootstrap"

OS=""
SSHD=""
LOGIN_URL=""
TS=""
TS_SSH=1

log()  { printf '==> %s\n' "$*"; }
warn() { printf '!!  %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }

detect_os() {
  case "$(uname -s)" in
    Linux)  OS=linux ;;
    Darwin) OS=macos ;;
    *) die "unsupported OS: $(uname -s) (Windows: use install.ps1)" ;;
  esac
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "run as root, e.g.: curl -fsSL <url> | sudo TS_AUTHKEY=... bash"
}

pkg_install() {
  if   command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
  elif command -v dnf     >/dev/null 2>&1; then dnf install -y "$@"
  elif command -v yum     >/dev/null 2>&1; then yum install -y "$@"
  elif command -v zypper  >/dev/null 2>&1; then zypper --non-interactive install "$@"
  elif command -v pacman  >/dev/null 2>&1; then pacman -Sy --noconfirm "$@"
  elif command -v apk     >/dev/null 2>&1; then apk add --no-cache "$@"
  else die "no supported package manager found; install manually: $*"
  fi
}

resolve_target_user() {
  local u="${TARGET_USER:-${SUDO_USER:-}}"
  if [ -z "$u" ]; then
    if [ "$OS" = macos ]; then u="$(stat -f %Su /dev/console)"; else u=root; fi
  fi
  case "$u" in
    ''|*[!A-Za-z0-9._-]*) die "invalid TARGET_USER: '$u'" ;;
  esac
  id -u "$u" >/dev/null 2>&1 || die "user '$u' does not exist"
  printf '%s' "$u"
}

user_home() { eval "printf '%s' ~$1"; }   # $1 is validated by resolve_target_user

fetch_pubkeys() {
  local src="${BASH_SOURCE[0]:-}" here=""
  [ -n "$src" ] && here="$(cd "$(dirname "$src")" 2>/dev/null && pwd || true)"
  if [ -n "$here" ] && [ -f "$here/authorized_keys.pub" ]; then
    cat "$here/authorized_keys.pub"
  else
    curl -fsSL "$RAW_BASE/authorized_keys.pub"
  fi
}

install_ssh_key() {
  local user="$1" home dir keys line added=0
  home="$(user_home "$user")"
  [ -d "$home" ] || die "home directory of $user not found: $home"
  dir="$home/.ssh"; keys="$dir/authorized_keys"
  mkdir -p "$dir"; chmod 700 "$dir"
  touch "$keys"; chmod 600 "$keys"
  if [ -s "$keys" ] && [ -n "$(tail -c1 "$keys")" ]; then printf '\n' >> "$keys"; fi
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    if ! grep -qxF -- "$line" "$keys"; then printf '%s\n' "$line" >> "$keys"; added=$((added+1)); fi
  done < <(fetch_pubkeys)
  chown "$user" "$dir" "$keys"
  [ -s "$keys" ] || die "no public key installed for $user"
  log "authorized_keys for $user: $added key(s) added"
}

# ---- tailscale -------------------------------------------------------------

default_hostname() {
  local h
  if [ "$OS" = macos ]; then h="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"; else h="$(hostname -s 2>/dev/null || hostname)"; fi
  printf '%s' "$h" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n-' '-'
}

install_tailscale_linux() {
  if command -v tailscale >/dev/null 2>&1; then TS="$(command -v tailscale)"; return; fi
  command -v curl >/dev/null 2>&1 || pkg_install curl
  log "installing Tailscale"
  curl -fsSL https://tailscale.com/install.sh | sh
  TS="$(command -v tailscale)" || die "tailscale install failed"
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
}

find_brew() {
  local b
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [ -x "$b" ] && { printf '%s' "$b"; return; }; done
  return 1
}

install_tailscale_macos() {
  local user="$1" brew prefix
  if command -v tailscale >/dev/null 2>&1; then
    TS="$(command -v tailscale)"
  elif [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
    TS=/Applications/Tailscale.app/Contents/MacOS/Tailscale
    TS_SSH=0
    warn "Tailscale.app found: its CLI has no Tailscale SSH server; plain OpenSSH (Remote Login) will be used"
  else
    brew="$(find_brew)" || die "Homebrew not found. Install Homebrew (https://brew.sh) or Tailscale.app, then re-run."
    log "installing Tailscale via Homebrew"
    sudo -u "$user" "$brew" install tailscale
    prefix="$("$brew" --prefix)"
    TS="$prefix/bin/tailscale"
    [ -x "$TS" ] || die "tailscale not found after brew install"
  fi
  if [ "$TS_SSH" = 1 ]; then
    local tsd; tsd="$(dirname "$TS")/tailscaled"
    if [ -x "$tsd" ] && ! launchctl print system/com.tailscale.tailscaled >/dev/null 2>&1; then
      log "installing tailscaled system daemon"
      "$tsd" install-system-daemon
    fi
  fi
}

tailscale_up() {
  local host="${TS_HOSTNAME:-$(default_hostname)}" i out
  if "$TS" ip -4 >/dev/null 2>&1; then log "already connected to the tailnet"; return; fi
  local args=(up "--hostname=$host")
  [ "$TS_SSH" = 1 ] && args+=(--ssh)
  [ -n "$TS_TAGS" ] && args+=("--advertise-tags=$TS_TAGS")
  if [ -z "${TS_AUTHKEY:-}" ]; then
    # No auth key: start the interactive login, capture the URL and carry on.
    # The daemon keeps the pending login, so the machine joins as soon as the
    # URL is approved in a browser, even after this script has exited.
    log "no TS_AUTHKEY: starting browser login as '$host'"
    out="$("$TS" "${args[@]}" --timeout=20s 2>&1 || true)"
    LOGIN_URL="$(printf '%s\n' "$out" | grep -Eo 'https://login\.tailscale\.com/[^[:space:]]+' | head -n1 || true)"
    if "$TS" ip -4 >/dev/null 2>&1; then LOGIN_URL=""; return; fi
    [ -n "$LOGIN_URL" ] || warn "no login URL captured; output was: $out"
    return
  fi
  args+=("--authkey=$TS_AUTHKEY")
  log "joining tailnet as '$host'"
  for i in 1 2 3 4 5; do
    if out="$("$TS" "${args[@]}" 2>&1)"; then [ -z "$out" ] || printf '%s\n' "$out"; return; fi
    printf '%s\n' "$out" >&2
    case "$out" in *"invalid key"*|*expired*|*revoked*) die "auth key rejected by Tailscale; create a new one" ;; esac
    warn "tailscale up failed (attempt $i/5), retrying"; sleep 3
  done
  die "tailscale up failed"
}

# ---- sshd ------------------------------------------------------------------

find_sshd() {
  SSHD="$(command -v sshd || true)"
  [ -x "$SSHD" ] || SSHD=/usr/sbin/sshd
  [ -x "$SSHD" ] || die "sshd not found"
}

enable_sshd_linux() {
  if ! command -v sshd >/dev/null 2>&1 && [ ! -x /usr/sbin/sshd ]; then
    log "installing OpenSSH server"
    if command -v pacman >/dev/null 2>&1 || command -v apk >/dev/null 2>&1 || command -v zypper >/dev/null 2>&1; then
      pkg_install openssh
    else
      pkg_install openssh-server
    fi
  fi
  find_sshd
  mkdir -p /run/sshd
  ssh-keygen -A >/dev/null 2>&1 || true
  systemctl enable --now ssh >/dev/null 2>&1 \
    || systemctl enable --now sshd >/dev/null 2>&1 \
    || service ssh start >/dev/null 2>&1 \
    || service sshd start >/dev/null 2>&1 \
    || { command -v rc-service >/dev/null 2>&1 && rc-update add sshd >/dev/null 2>&1 && rc-service sshd start >/dev/null 2>&1; } \
    || warn "could not start sshd through a service manager; start it manually"
}

enable_sshd_macos() {
  find_sshd
  if nc -z 127.0.0.1 22 >/dev/null 2>&1; then log "Remote Login already on"; return; fi
  systemsetup -setremotelogin on >/dev/null 2>&1 || true
  if ! nc -z 127.0.0.1 22 >/dev/null 2>&1; then
    launchctl load -w /System/Library/LaunchDaemons/ssh.plist >/dev/null 2>&1 || true
  fi
  sleep 1
  nc -z 127.0.0.1 22 >/dev/null 2>&1 \
    || warn "Remote Login is still off. Enable: System Settings > General > Sharing > Remote Login"
}

reload_sshd() {
  [ "$OS" = macos ] && return 0
  systemctl reload ssh >/dev/null 2>&1 \
    || systemctl reload sshd >/dev/null 2>&1 \
    || service ssh reload >/dev/null 2>&1 \
    || service sshd reload >/dev/null 2>&1 \
    || { command -v rc-service >/dev/null 2>&1 && rc-service sshd reload >/dev/null 2>&1; } \
    || warn "could not reload sshd; restart it to apply hardening"
}

# Apply a config block; returns 0 only if `sshd -t` accepts the result.
sshd_apply_block() {
  local block="$1" tmp
  if grep -Eqs '^[[:space:]]*Include[[:space:]].*sshd_config\.d' "$SSHD_CFG"; then
    mkdir -p "$(dirname "$DROPIN")"
    printf '%s\n%s\n' "$MARKER" "$block" > "$DROPIN"
    "$SSHD" -t >/dev/null 2>&1 && return 0
    rm -f "$DROPIN"; return 1
  fi
  [ -f "$SSHD_CFG.ssh-bootstrap.bak" ] || cp -p "$SSHD_CFG" "$SSHD_CFG.ssh-bootstrap.bak"
  if grep -qxF "$MARKER" "$SSHD_CFG"; then cp -p "$SSHD_CFG.ssh-bootstrap.bak" "$SSHD_CFG"; fi
  tmp="$(mktemp)"
  { printf '%s\n%s\n' "$MARKER" "$block"; cat "$SSHD_CFG"; } > "$tmp"
  cat "$tmp" > "$SSHD_CFG"; rm -f "$tmp"
  "$SSHD" -t >/dev/null 2>&1 && return 0
  cp -p "$SSHD_CFG.ssh-bootstrap.bak" "$SSHD_CFG"; return 1
}

harden_sshd() {
  local user="$1" home
  if [ "$HARDEN" != 1 ]; then log "HARDEN=$HARDEN: SSH password logins left unchanged"; return 0; fi
  home="$(user_home "$user")"
  [ -s "$home/.ssh/authorized_keys" ] || { warn "no authorized key for $user; skipping hardening to avoid lock-out"; return 0; }
  # Our drop-in is named 00-* so it is read first and wins over cloud-init's
  # 50-cloud-init.conf (sshd uses the first value it sees).
  if   sshd_apply_block $'PasswordAuthentication no\nKbdInteractiveAuthentication no\nPubkeyAuthentication yes'; then :
  elif sshd_apply_block $'PasswordAuthentication no\nChallengeResponseAuthentication no\nPubkeyAuthentication yes'; then :
  elif sshd_apply_block $'PasswordAuthentication no\nPubkeyAuthentication yes'; then :
  else warn "sshd rejected the hardening config; left unchanged"; return 0; fi
  if [[ "$("$SSHD" -T 2>/dev/null)" =~ [Pp]asswordauthentication\ no ]]; then
    log "SSH password logins disabled (key-only)"
  else
    warn "could not confirm PasswordAuthentication=no in effective sshd config"
  fi
  reload_sshd
}

# ---- firewall --------------------------------------------------------------

firewall_tailscale_only() {
  [ "$OS" = linux ] || return 0
  if command -v ufw >/dev/null 2>&1 && [[ "$(ufw status 2>/dev/null)" == *"Status: active"* ]]; then
    ufw allow in on tailscale0 to any port 22 proto tcp >/dev/null
    log "ufw: allowed 22/tcp on tailscale0 only"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --zone=trusted --add-interface=tailscale0 >/dev/null
    firewall-cmd --reload >/dev/null
    log "firewalld: tailscale0 added to the trusted zone"
  else
    log "no active ufw/firewalld; nothing to change (port 22 is NOT opened by this script)"
  fi
}

# ---- main ------------------------------------------------------------------

main() {
  detect_os
  require_root
  local user ip
  user="$(resolve_target_user)"
  log "OS=$OS target user=$user"

  if [ "$OS" = linux ]; then
    install_tailscale_linux
    enable_sshd_linux
  else
    install_tailscale_macos "$user"
    enable_sshd_macos
  fi

  install_ssh_key "$user"
  tailscale_up
  firewall_tailscale_only
  harden_sshd "$user"

  ip="$("$TS" ip -4 2>/dev/null | head -n1 || true)"
  log "done"
  if [ -n "$LOGIN_URL" ]; then
    printf '\nLOGIN REQUIRED: open this URL in a browser and approve the device:\n  %s\nThen run: %s ip -4\n\n' "$LOGIN_URL" "$TS"
  else
    printf '\nConnect from a machine on the same tailnet:\n  ssh %s@%s\n\n' "$user" "${ip:-<tailscale-ip>}"
  fi
  # shellcheck disable=SC2088  # literal ~ is intended: it is text for the user
  printf '~/.ssh/config:\n  Host %s\n      HostName %s\n      User %s\n      IdentityFile ~/.ssh/id_ed25519\n\n' \
    "${TS_HOSTNAME:-$(default_hostname)}" "${ip:-<tailscale-ip>}" "$user"
  # One machine-readable line for agents/scripts.
  printf 'BOOTSTRAP_RESULT user=%s ip=%s host=%s login_url=%s\n' \
    "$user" "${ip:-none}" "${TS_HOSTNAME:-$(default_hostname)}" "${LOGIN_URL:-none}"
}

# The script may be piped into bash; keep stdin away from child processes so
# they cannot swallow the rest of the script.
if [ -z "${BOOTSTRAP_SOURCE_ONLY:-}" ]; then
  main "$@" </dev/null
fi
