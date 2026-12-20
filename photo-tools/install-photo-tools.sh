#!/usr/bin/env bash
# Installs photo-tools on the home server. Run: sudo bash install-photo-tools.sh
# Safe to run again. It turns nothing on: the two timers stay off until you enable them.
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo bash $0"; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"

echo "Installing ffmpeg, the Intel video driver, exiftool and Python parts..."
apt-get update -y </dev/null
DEBIAN_FRONTEND=noninteractive apt-get install -y \
  ffmpeg vainfo intel-media-va-driver-non-free libimage-exiftool-perl \
  python3-requests python3-opencv python3-numpy </dev/null

install -d -m 0755 /usr/local/lib/home-server /etc/home-server /var/lib/home-server /var/log/home-server
install -m 0755 "$HERE/photo-tools.py" /usr/local/lib/home-server/photo-tools.py
ln -sf /usr/local/lib/home-server/photo-tools.py /usr/local/bin/photo-tools

if [ ! -f /etc/home-server/photo-tools.conf ]; then
  cat > /etc/home-server/photo-tools.conf <<'EOF'
# photo-tools settings. Remove the # in front of a line to change it.
# SHRINK_TARGET_MBPS=3          # video quality of shrunk copies (2 = smaller, 4 = closer to original)
# SHRINK_MIN_MBPS=6             # only shrink videos above this bitrate (or taller than 1080p)
# SHRINK_MIN_AGE_DAYS=45        # only shrink videos uploaded at least this many days ago
# SHRINK_LIMIT_PER_RUN=25       # most videos per night, per account
# KEEP_ALBUM=Keep full quality  # videos in this album are never shrunk
# BLUR_THRESHOLD=40             # higher = more photos counted as blurry
EOF
fi
if [ ! -f /etc/home-server/immich-keys.conf ]; then
  cat > /etc/home-server/immich-keys.conf <<'EOF'
# One line per Immich account: name=API key
# Make each key in Immich: profile picture > Account Settings > API Keys > New API Key (all permissions).
ganapati=PASTE_KEY_HERE
wife=PASTE_KEY_HERE
EOF
fi
chmod 600 /etc/home-server/immich-keys.conf

cat > /etc/systemd/system/photo-shrink.service <<'EOF'
[Unit]
Description=Shrink large videos in Immich
After=docker.service network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/photo-tools shrink
Nice=10
IOSchedulingClass=idle
EOF
cat > /etc/systemd/system/photo-shrink.timer <<'EOF'
[Unit]
Description=Shrink large videos in Immich every night

[Timer]
OnCalendar=*-*-* 00:30
Persistent=true

[Install]
WantedBy=timers.target
EOF
cat > /etc/systemd/system/photo-review.service <<'EOF'
[Unit]
Description=Fill the Immich review albums
After=docker.service network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/photo-tools review
Nice=10
IOSchedulingClass=idle
EOF
cat > /etc/systemd/system/photo-review.timer <<'EOF'
[Unit]
Description=Fill the Immich review albums every Sunday morning

[Timer]
OnCalendar=Sun *-*-* 05:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
echo
echo "Installed. Both timers are OFF. Next:"
echo "  1. sudo nano /etc/home-server/immich-keys.conf   (paste the API keys)"
echo "  2. sudo photo-tools check"
echo "Turn a timer on later with: sudo systemctl enable --now photo-review.timer (or photo-shrink.timer)"
