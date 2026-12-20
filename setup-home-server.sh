#!/usr/bin/env bash
# setup-home-server.sh
# One-command setup for Ganapati's home photo server on Ubuntu Server 26.04 LTS.
#
# Run it as your normal user (not root), either way:
#     curl -fsSL https://raw.githubusercontent.com/Ganpati96/home-server/main/setup-home-server.sh | bash
#     bash setup-home-server.sh
#
# It is safe to run again. Anything already done is skipped, and your Immich
# settings and database password are never replaced on a second run.
#
# What it does NOT do: it never formats or erases any disk, never signs you in
# or up to anything, and never stores an API key. Those steps are listed for
# you at the end.

set -euo pipefail

IMMICH_DIR=/srv/immich
WORK_DIR="$HOME/homeserver"
TOTAL=10
STEP=0
WARNINGS=()

say()  { printf '\n\033[1;34m[%s/%s] %s\033[0m\n' "$STEP" "$TOTAL" "$*"; }
info() { printf '      %s\n' "$*"; }
ok()   { printf '      \033[32mOK:\033[0m %s\n' "$*"; }
warn() { printf '      \033[33mNOTE:\033[0m %s\n' "$*"; WARNINGS+=("$*"); }
next() { STEP=$((STEP + 1)); say "$*"; }
wait_for_internet() {
  local secs="$1" i
  for ((i = 0; i < secs; i += 5)); do
    for url in https://github.com http://connectivitycheck.gstatic.com/generate_204 http://archive.ubuntu.com/ubuntu/; do
      if curl -4 -s --max-time 5 -o /dev/null "$url"; then return 0; fi
    done
    sleep 5
  done
  return 1
}
die()  { printf '\n\033[31mSTOPPED:\033[0m %s\n' "$*" >&2; exit 1; }

trap 'printf "\n\033[31mSomething failed on line %s. Nothing is lost: fix the message above and run the script again.\033[0m\n" "$LINENO" >&2' ERR

main() {
# When run as "curl ... | bash", stdin is the script itself. bash has read all of
# main() by now, so take keyboard input from the terminal from here on.
if [ -r /dev/tty ]; then exec </dev/tty; fi

# ---------------------------------------------------------------- checks
[ "$(id -u)" -ne 0 ] || die "Run this as your normal user, not with sudo. It asks for your password when it needs it."
if ! grep -qi ubuntu /etc/os-release; then
  die "This script is written for Ubuntu Server."
fi
echo "This sets up Immich, Docker, Tailscale, Claude Code and OpenCode on this machine."
echo "It takes 10 to 20 minutes. Your password is asked once now."
sudo -v
# keep sudo alive while the script runs
( while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &


# ---------------------------------------------------------------- 1
next "Home Wi-Fi and network fixes"
# Force IPv4, retry and time out sooner. The download mirror itself is picked
# further down, by testing which one is fastest on this connection.
sudo tee /etc/apt/apt.conf.d/99force-ipv4 >/dev/null <<'EOF'
Acquire::ForceIPv4 "true";
Acquire::Retries "5";
Acquire::http::Timeout "30";
Acquire::https::Timeout "30";
EOF
sudo tee /etc/sysctl.d/99-disable-ipv6.conf >/dev/null <<'EOF'
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
sudo sysctl -q --system
ok "IPv6 is off and apt uses IPv4 only (both stay that way after reboot)"

WIFI_IF=""
for d in /sys/class/net/*/wireless; do
  [ -e "$d" ] && WIFI_IF="$(basename "$(dirname "$d")")" && break
done
if [ -z "$WIFI_IF" ]; then
  warn "No Wi-Fi adapter found, so the Wi-Fi step is skipped."
else
  echo
  read -r -p "      Home Wi-Fi name (press Enter to skip this step): " WIFI_SSID
  if [ -n "$WIFI_SSID" ]; then
    read -r -s -p "      Home Wi-Fi password (hidden while you type): " WIFI_PASS
    echo
    python3 -c 'import yaml' 2>/dev/null || die "Python's YAML module is missing. Run: sudo apt-get install -y python3-yaml, then run the script again."
    NETPLAN_BACKUP="/var/backups/netplan/$(date +%Y%m%d-%H%M%S)"
    sudo mkdir -p "$NETPLAN_BACKUP"
    sudo cp -a /etc/netplan/. "$NETPLAN_BACKUP/"
    # The name and password go to Python on stdin, so they never show in the process list.
    printf '%s\n%s\n' "$WIFI_SSID" "$WIFI_PASS" | sudo python3 -c '
import glob, os, sys, yaml
iface = sys.argv[1]
ssid = sys.stdin.readline().rstrip("\n")
pw = sys.stdin.readline().rstrip("\n")
target, data = None, None
for f in sorted(glob.glob("/etc/netplan/*.yaml")):
    with open(f) as fh:
        d = yaml.safe_load(fh) or {}
    if iface in ((d.get("network") or {}).get("wifis") or {}):
        target, data = f, d
        break
if target is None:
    target = "/etc/netplan/60-home-wifi.yaml"
    data = {"network": {"version": 2, "wifis": {iface: {"dhcp4": True}}}}
aps = data["network"]["wifis"][iface].setdefault("access-points", {})
aps[ssid] = {"password": pw} if pw else {}
tmp = target + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as fh:
    yaml.safe_dump(data, fh, default_flow_style=False, sort_keys=False)
os.replace(tmp, target)
os.chmod(target, 0o600)
' "$WIFI_IF"
    unset WIFI_PASS
    if ! sudo netplan generate 2>/dev/null; then
      sudo rm -f /etc/netplan/60-home-wifi.yaml
      sudo cp -a "$NETPLAN_BACKUP"/. /etc/netplan/
      die "The Wi-Fi settings didn't check out, so I put the old ones back. Run the script again and retype the name."
    fi
    ok "Home Wi-Fi saved, with your hotspot kept as a backup"
    echo
    read -r -p "      Now switch OFF your phone hotspot, then press Enter here. " _
    sudo netplan apply
    info "Connecting to $WIFI_SSID (up to a minute)..."
    if wait_for_internet 60; then
      ok "Online through home Wi-Fi. This laptop's home address: $(hostname -I | awk '{print $1}')"
    else
      warn "Couldn't get online through $WIFI_SSID. Check the password; the hotspot is still saved as a backup."
      read -r -p "      Switch your phone hotspot back ON, then press Enter here. " _
      sudo netplan apply
      wait_for_internet 90 || die "No internet on the hotspot either. Check the connection and run the script again."
      ok "Online through the hotspot. Fix home Wi-Fi later by running the script again."
    fi
  else
    info "Wi-Fi step skipped."
  fi
fi
wait_for_internet 30 || die "This laptop isn't online. Connect it and run the script again."

# Pick the fastest Ubuntu mirror on this connection: each one gets 8 seconds to
# send a 200 KB piece of the same file, and the quickest wins.
info "Testing Ubuntu download mirrors (about 30 seconds)..."
BEST="" BEST_SPEED=0
for m in http://in.archive.ubuntu.com/ubuntu https://mirror.nitc.ac.in/ubuntu \
         http://archive.ubuntu.com/ubuntu http://mirrors.edge.kernel.org/ubuntu; do
  result="$(curl -4 -s -o /dev/null -r 0-199999 --connect-timeout 4 --max-time 8 \
           -w '%{http_code} %{speed_download}' "$m/dists/resolute/InRelease" || true)"
  code="${result%% *}"; speed="${result#* }"; speed="${speed%%.*}"
  case "$code" in 200|206) ;; *) speed=0 ;; esac
  case "$speed" in ''|*[!0-9]*) speed=0 ;; esac
  info "  $m: $((speed / 1024)) KB/s"
  if [ "$speed" -gt "$BEST_SPEED" ]; then BEST="$m"; BEST_SPEED="$speed"; fi
done
if [ -z "$BEST" ]; then
  die "No Ubuntu mirror answered on this connection. Try the phone hotspot and run the script again."
fi
sudo mkdir -p /var/backups/apt-sources
for src in /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list; do
  [ -f "$src" ] || continue
  [ -f "/var/backups/apt-sources/$(basename "$src")" ] || sudo cp -a "$src" /var/backups/apt-sources/
  if [ "$(basename "$src")" = ubuntu.sources ]; then
    sudo sed -i -E "s#^URIs:.*#URIs: $BEST/#" "$src"
  else
    sudo sed -i -E "s#^(deb(-src)?( \[[^]]*\])? )https?://[^ ]+/ubuntu/?( )#\1$BEST/\4#" "$src"
  fi
done
ok "apt downloads from $BEST ($((BEST_SPEED / 1024)) KB/s), with retries (original list kept in /var/backups/apt-sources)"

# ---------------------------------------------------------------- 2
next "Updating Ubuntu and installing basic tools"
sudo apt-get update -y </dev/null
sudo DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y </dev/null
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
  ca-certificates curl wget git tmux openssl jq unzip intel-gpu-tools
ok "Ubuntu is up to date"

# ---------------------------------------------------------------- 2
next "Keeping the laptop awake with the lid closed"
sudo mkdir -p /etc/systemd/logind.conf.d
sudo tee /etc/systemd/logind.conf.d/50-home-server-lid.conf >/dev/null <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF
sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null
ok "Lid close is ignored and sleep is off (takes effect after a reboot)"

# ---------------------------------------------------------------- 3
next "Battery charge limit"
BAT_FILE=""
for f in /sys/class/power_supply/BAT*/charge_control_end_threshold; do
  [ -e "$f" ] && BAT_FILE="$f" && break
done
if [ -n "$BAT_FILE" ]; then
  if echo 80 | sudo tee "$BAT_FILE" >/dev/null 2>&1; then
    sudo tee /etc/systemd/system/battery-charge-limit.service >/dev/null <<EOF
[Unit]
Description=Stop battery charging at 80%

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'echo 80 > $BAT_FILE'

[Install]
WantedBy=multi-user.target
EOF
    sudo systemctl daemon-reload
    sudo systemctl enable battery-charge-limit.service >/dev/null 2>&1
    ok "Battery stops charging at 80%, now and after every reboot"
  else
    warn "This laptop shows a charge limit setting but refused 80%. Look for a battery limit in the BIOS instead."
  fi
else
  warn "Linux can't set a battery limit on this laptop. Look for one in the BIOS (see Step 3 of the guide)."
fi

# ---------------------------------------------------------------- 4
next "Installing Docker from Docker's official repository"
if snap list docker >/dev/null 2>&1; then
  die "Docker from the snap store is installed. Remove it first with: sudo snap remove docker, then run this script again."
fi
if ! dpkg -s docker-ce >/dev/null 2>&1; then
  sudo install -m 0755 -d /etc/apt/keyrings
  sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  sudo chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck disable=SC1091
  CODENAME="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"
  sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $CODENAME
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  sudo apt-get update -y </dev/null
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  ok "Docker installed"
else
  ok "Docker was already installed"
fi
sudo systemctl enable --now docker >/dev/null 2>&1
if ! grep -qw docker <<<"$(id -nG "$USER")"; then
  sudo usermod -aG docker "$USER"
  info "You can run docker without sudo after you log out and back in."
fi

# ---------------------------------------------------------------- 5
next "Setting up Immich in $IMMICH_DIR (everything on the internal SSD)"
sudo mkdir -p "$IMMICH_DIR"
sudo chown "$USER": "$IMMICH_DIR"
cd "$IMMICH_DIR"
REL=https://github.com/immich-app/immich/releases/latest/download
if [ ! -f docker-compose.yml ]; then
  wget -q -O docker-compose.yml "$REL/docker-compose.yml"
  ok "Downloaded Immich's docker-compose.yml"
else
  ok "docker-compose.yml already there, kept as it is"
fi
if [ ! -f hwaccel.transcoding.yml ]; then
  wget -q -O hwaccel.transcoding.yml "$REL/hwaccel.transcoding.yml"
fi
if [ ! -f .env ]; then
  wget -q -O .env "$REL/example.env"
  DBPASS="$(openssl rand -hex 16)"
  sed -i \
    -e 's|^UPLOAD_LOCATION=.*|UPLOAD_LOCATION=./library|' \
    -e 's|^DB_DATA_LOCATION=.*|DB_DATA_LOCATION=./postgres|' \
    -e 's|^# *TZ=.*|TZ=Asia/Kolkata|' \
    -e "s|^DB_PASSWORD=.*|DB_PASSWORD=$DBPASS|" \
    .env
  grep -q '^TZ=' .env || echo 'TZ=Asia/Kolkata' >> .env
  chmod 600 .env
  ok "Made .env with a random database password (kept only in $IMMICH_DIR/.env)"
else
  ok ".env already there, kept as it is (your database password is unchanged)"
fi

# Intel QuickSync: point immich-server at the 'quicksync' section of hwaccel.transcoding.yml
if [ -e /dev/dri/renderD128 ]; then
  if grep -q '^    # extends:$' docker-compose.yml && grep -q 'file: hwaccel.transcoding.yml' docker-compose.yml; then
    cp docker-compose.yml docker-compose.yml.before-quicksync
    # uncomment only the three lines of the transcoding block (the ML block points at hwaccel.ml.yml)
    sed -i '/^    # extends:$/{
N
/hwaccel\.transcoding\.yml/{
N
s|^    # extends:\n    #   file: hwaccel.transcoding.yml\n    #   service: cpu.*|    extends:\n      file: hwaccel.transcoding.yml\n      service: quicksync|
}
}' docker-compose.yml
  fi
  if grep -q '^      service: quicksync' docker-compose.yml; then
    ok "QuickSync video transcoding is switched on in docker-compose.yml"
  else
    warn "Couldn't switch on QuickSync automatically. Do Step 6 of the guide by hand (service: quicksync)."
  fi
else
  warn "No Intel graphics device found at /dev/dri, so video transcoding stays on the CPU."
fi

sudo docker compose -f "$IMMICH_DIR/docker-compose.yml" config -q
sudo docker compose -f "$IMMICH_DIR/docker-compose.yml" pull -q
sudo docker compose -f "$IMMICH_DIR/docker-compose.yml" up -d
ok "Immich is starting (the first start takes a minute or two)"

# immich-go for the Google Takeout import (Step 9 of the guide)
if ! command -v immich-go >/dev/null 2>&1; then
  TMP="$(mktemp -d)"
  wget -q -O "$TMP/immich-go.tar.gz" \
    https://github.com/simulot/immich-go/releases/latest/download/immich-go_Linux_x86_64.tar.gz
  tar -xzf "$TMP/immich-go.tar.gz" -C "$TMP"
  sudo install -m 0755 "$TMP/immich-go" /usr/local/bin/immich-go
  rm -rf "$TMP"
  ok "immich-go installed for the Google import"
else
  ok "immich-go was already installed"
fi

# ---------------------------------------------------------------- 6
next "Weekly HDD backup script"
sudo tee /usr/local/bin/photo-backup.sh >/dev/null <<'EOF'
#!/bin/bash
# Weekly backup of the Immich library (photos + nightly database dumps) to the HDD.
# Needs the /mnt/backup line in /etc/fstab from Step 4 of the guide.
set -euo pipefail
mount /mnt/backup
mountpoint -q /mnt/backup || { echo "HDD not mounted, stopping"; exit 1; }
rsync -a --delete --info=stats1 /srv/immich/library/ /mnt/backup/immich-library/
cp /srv/immich/.env /srv/immich/docker-compose.yml /srv/immich/hwaccel.transcoding.yml /mnt/backup/
echo "Files on server: $(find /srv/immich/library -type f | wc -l)"
echo "Files on HDD:    $(find /mnt/backup/immich-library -type f | wc -l)"
latest=$(ls -t /mnt/backup/immich-library/backups/*.sql.gz | head -1)
gunzip -t "$latest" && echo "Latest database dump OK: $latest"
date > /mnt/backup/last-backup.txt
sync
umount /mnt/backup
echo "Backup finished. You can unplug the HDD."
EOF
sudo chmod 0755 /usr/local/bin/photo-backup.sh
command -v rsync >/dev/null 2>&1 || sudo apt-get install -y rsync
ok "Run it each week with: sudo photo-backup.sh (after the HDD is prepared in Step 4)"

# ---------------------------------------------------------------- 7
next "Installing Tailscale"
if ! command -v tailscale >/dev/null 2>&1; then
  curl -fsSL https://tailscale.com/install.sh | sh
  ok "Tailscale installed"
else
  ok "Tailscale was already installed"
fi

# ---------------------------------------------------------------- 8
next "Installing Claude Code"
if [ ! -x "$HOME/.local/bin/claude" ] && ! command -v claude >/dev/null 2>&1; then
  curl -fsSL https://claude.ai/install.sh | bash
  ok "Claude Code installed"
else
  ok "Claude Code was already installed (it keeps itself updated)"
fi
mkdir -p "$HOME/.local/bin" "$WORK_DIR"
if ! grep -q 'HOME/.local/bin' "$HOME/.bashrc" 2>/dev/null; then
  # shellcheck disable=SC2016
  echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
fi

# Notes the AI tools read when they start in ~/homeserver
if [ ! -f "$WORK_DIR/CLAUDE.md" ]; then
  cat > "$WORK_DIR/CLAUDE.md" <<'EOF'
# Home photo server

This laptop is Ganapati's home photo server (Ubuntu Server, no desktop).

- Immich runs in Docker from /srv/immich (docker-compose.yml, .env).
- Photo library and Immich's nightly database dumps: /srv/immich/library (internal SSD).
- Database files: /srv/immich/postgres.
- Weekly backup: `sudo photo-backup.sh` copies the library to the HDD at /mnt/backup.
- Remote access: Tailscale. Immich web on port 2283.

Rules for any AI working here:
- Never delete or move anything in /srv/immich/library or /srv/immich/postgres.
- Never run `docker compose down -v`, format a disk, or change /etc/fstab without asking Ganapati first.
- Before updating Immich, read the release notes and make sure a fresh HDD backup exists.
- Explain what a command will do before running anything that changes the system.
EOF
fi
# AGENTS.md is the file OpenCode reads; keep it the same as CLAUDE.md
[ -e "$WORK_DIR/AGENTS.md" ] || ln -s CLAUDE.md "$WORK_DIR/AGENTS.md"

# claude-remote: starts Claude Code's Remote Control inside tmux so it keeps
# running after you close SSH. Run it again to look at it; Ctrl+B then D to leave.
cat > "$HOME/.local/bin/claude-remote" <<'EOF'
#!/bin/bash
cd "$HOME/homeserver"
if tmux has-session -t claude 2>/dev/null; then
  exec tmux attach -t claude
fi
exec tmux new-session -s claude "$HOME/.local/bin/claude remote-control --name 'Home server'"
EOF
chmod 0755 "$HOME/.local/bin/claude-remote"
ok "Made the claude-remote command and the notes file in $WORK_DIR"

# ---------------------------------------------------------------- 9
next "Installing OpenCode (backup AI tool)"
if ! command -v opencode >/dev/null 2>&1 && [ ! -x "$HOME/.opencode/bin/opencode" ]; then
  curl -fsSL https://opencode.ai/v2/install | bash
  ok "OpenCode installed"
else
  ok "OpenCode was already installed"
fi

# ---------------------------------------------------------------- summary
trap - ERR
LAN_IP="$(hostname -I | awk '{print $1}')"
echo
echo "=================================================================="
echo " Setup finished."
echo "=================================================================="
if [ "${#WARNINGS[@]}" -gt 0 ]; then
  echo " Notes from this run:"
  for w in "${WARNINGS[@]}"; do echo "  - $w"; done
  echo
fi
cat <<EOF
 What's left for you, in this order:

 1. Reboot once:                 sudo reboot
    Then SSH back in from the Mac: ssh $USER@$LAN_IP

 2. Immich: open http://$LAN_IP:2283 on the Mac and click Getting Started.
    The first account you make is the admin. Then in Administration > Settings:
      - Storage Template: turn it on.
      - Video Transcoding: Hardware Acceleration = Quick Sync (QSV),
        turn on Hardware decoding, keep the video codec at H.264.

 3. Tailscale:  sudo tailscale up
    Open the link it prints and sign in. Then disable key expiry for this
    machine on Tailscale's Machines page (Step 7 of the guide).

 4. Claude Code: cd ~/homeserver && claude
    Sign in with /login (your Claude account), answer the trust question,
    then type /exit. After that, run:  claude-remote
    Answer y to the questions, then press Ctrl+B and then D to leave it running.
    You'll find it as "Home server" in the Claude app and at claude.ai/code.

 5. OpenCode (backup): cd ~/homeserver && opencode
    Inside it, type /connect to choose a model provider. Hosted models
    there are paid per use, from your own account with that provider.

 6. HDD backup: prepare the HDD by hand with Step 4 of the guide
    (that step erases the HDD, so this script never touches it).
    Then each week: sudo photo-backup.sh
EOF
}

main "$@"
