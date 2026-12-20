# home-server

One-command setup for my home photo server: Immich on Ubuntu Server 26.04 LTS, on an old laptop.

## Run it

Log in at the laptop as your normal user (not root) and type:

```bash
curl -fsSL https://raw.githubusercontent.com/Ganpati96/home-server/main/setup-home-server.sh | bash
```

It asks for your password once, then for your home Wi-Fi name and password (press Enter to skip). It is safe to run again.

## What it does

1. Saves home Wi-Fi next to the phone hotspot, turns IPv6 off and makes apt use IPv4.
2. Updates Ubuntu and installs basic tools.
3. Keeps the laptop awake with the lid shut.
4. Sets an 80% battery charge limit, if the laptop supports it.
5. Installs Docker from Docker's official repository.
6. Installs Immich in `/srv/immich` with Intel QuickSync video transcoding, plus immich-go.
7. Adds the weekly HDD backup script `photo-backup.sh`.
8. Installs Tailscale.
9. Installs Claude Code and the `claude-remote` command (Remote Control inside tmux).
10. Installs OpenCode as a backup AI tool.

It never formats a disk, signs in or up to anything, or stores an API key. The steps left for you are printed at the end.
