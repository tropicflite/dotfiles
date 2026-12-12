# Dotfiles & Package Sync Workflow

## Installing a New Program

1. `sudo apt install <package>` on mini (reference machine)
2. `cd ~/dotfiles/packages && ./packages-push <package>` to add to master list and push
3. Configure the program how you like on mini
4. Copy the config file into the dotfiles repo (e.g. `cp ~/.config/ranger/rc.conf ~/dotfiles/.config/ranger/`)
5. Replace the original with a symlink (e.g. `ln -sf ~/dotfiles/.config/ranger/rc.conf ~/.config/ranger/rc.conf`)
6. `dotp` to commit and push
7. On each other machine: `dotl` then `cd ~/dotfiles/packages && ./packages-pull`
8. Create the config symlink manually on each machine (first time only)
9. If a machine shouldn't have the package, add it to `packages/packages-ignore.<machine>` and commit/push

## Removing a Program Globally

1. `cd ~/dotfiles/packages && ./packages-remove <package>`
2. This removes it locally, adds it to `packages-removed.txt`, and pushes
3. On each other machine: `dotl` then `./packages-pull` to uninstall it

## Syncing a Machine
```bash
dotl && cd ~/dotfiles/packages && ./packages-pull
```

## Package Files Reference

| File | Purpose |
|------|---------|
| `packages/packages.txt` | Master list of packages for all machines |
| `packages/packages-removed.txt` | Packages to be removed from all machines |
| `packages/packages-ignore.<machine>` | Per-machine exclusions |
| `packages/packages-push` | Add a package to the master list |
| `packages/packages-pull` | Sync this machine to the master list |
| `packages/packages-remove` | Remove a package globally |

## Laptop/Mini Only — apt packages (not in packages.txt)

These are X11/desktop packages only needed on laptop and mini. Install via `sudo apt install <pkg>`:

| Package | Purpose |
|---------|---------|
| `i3-wm` | Window manager |
| `i3status` | Status bar |
| `rofi` | App launcher (`$mod+d`) |
| `flameshot` | Full-screen screenshot (`Print`) |
| `scrot` | Focused window screenshot (`$mod+Print`) |
| `picom` | Compositor |
| `i3lock` | Screen lock |
| `xss-lock` | Lock on suspend |
| `unclutter` | Auto-hide cursor |
| `dex` | XDG autostart |
| `brightnessctl` | Brightness keys |
| `xinput` | Trackpad toggle aliases |
| `pulseaudio-utils` | Volume keys (`pactl`) |

## Non-apt Installs (manual/curl)

These are not tracked by apt and must be handled separately in the init script:

- **oh-my-zsh** — curl install script
- **zsh-autosuggestions / zsh-syntax-highlighting** — cloned into oh-my-zsh custom plugins
- **Neovim AppImage** (mini only) — downloaded from GitHub releases
- **Nerd Fonts** — downloaded and installed to `~/.local/share/fonts`
- **Tailscale** (non-MX machines) — `curl -fsSL https://tailscale.com/install.sh | sh`
- **fastfetch** (Ubuntu/desktop) — PPA: `sudo add-apt-repository ppa:zhangsongcui3371/fastfetch`
- **Kitty** (laptop/mini) — downloaded from GitHub releases
- **rofimoji** (laptop/mini) — `pip3 install rofimoji`; emoji picker bound to `$mod+period` in i3
- **Moonlight** (laptop/mini) — Flatpak: `sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo && sudo flatpak install -y flathub com.moonlight_stream.Moonlight`; updated by `sauu`. **mini only:** the Flatpak runtime ships just `iHD` (Broadwell+), which fails on Bay Trail, so point it at the host's i965 driver for HW decode: `sudo flatpak override com.moonlight_stream.Moonlight --env=LIBVA_DRIVERS_PATH=/run/host/usr/lib/x86_64-linux-gnu/dri --env=LIBVA_DRIVER_NAME=i965` (needs host `i965-va-driver`). **Both:** `sudo flatpak override com.moonlight_stream.Moonlight --env=PULSE_LATENCY_MSEC=40` (Moonlight asks PipeWire for a ~3.75 ms quantum → xruns/crackle) and `/etc/sysctl.d/60-udp-streaming.conf` with `net.core.rmem_max = 8388608`, `net.core.rmem_default = 1048576`, `net.core.wmem_max = 8388608`, `net.core.netdev_max_backlog = 5000` (the 208K default dropped Moonlight UDP → "slow connection" + crackle)
- **NVM** (desktop only) — `curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/HEAD/install.sh | bash`; loaded via `.zshrc.local.desktop`

## Tailscale Serve Rules

Since the tsdproxy migration (2026-07-01), most services get their own per-service
Tailscale hostname via tsdproxy instead of a Serve rule — see `~/docker/CLAUDE.md`
for that setup. Tailscale Serve is now used directly for only two services:

| Service | External URL | Internal Port | systemd unit |
|---------|-------------|---------------|--------------|
| Homepage | `https://server.tailc9871d.ts.net` | 3001 | `tailscale-serve-homepage.service` |
| Drive Temps API | `https://server.tailc9871d.ts.net:7777` | 7778 | `tailscale-serve-drivetemps.service` |

`tailscale-serve-qbittorrent.service` also exists but is **recovery-only** — disabled
by default, only started manually to restore that one Serve rule after a Tailscale
state wipe (see the unit's header comment). It's not part of normal operation.

To add a new Serve rule:
```bash
sudo tailscale serve --bg --https=<port> localhost:<internal_port>
```
Then create a matching systemd unit in `/etc/systemd/system/` following the pattern of the existing ones.

## Machine Reference

| Hostname | OS | Username | Notes |
|----------|----|----------|-------|
| laptop | Debian 13 trixie (systemd) | matt | Reinstalled from MX 2026-12-11; stays Matt's |
| mini | Debian 13 trixie (systemd) | matt | **Reference machine**; No AVX, Bay Trail. Reinstalled from MX 2026-12-12 |
| desktop | Ubuntu 24.04 (WSL2) | simin* | Windows host handles Tailscale |
| server | Debian 13 trixie | matt | Excluded from package sync |
| phone | GrapheneOS (Termux) | — | Port 8022; prompt override, pkg aliases, batt script |
| quest | Meta Quest (Termux) | — | Port 8022; Tailscale IP 100.74.113.62; machine-name file required at bootstrap |

\* `simin` is the Windows-side account used to reach WSL2 over SSH (`ssh simin@desktop` / `wsl zsh ...`); the WSL2 user inside is `matt`, same as everywhere else.

## VPN Notes

- **laptop/mini:** ProtonVPN CLI (`protonvpn`); `vpnstatus` checks the `proton0` interface
- **server:** WireGuard (`wg0`); `vpnstatus` inspects `wg show wg0` directly — no ProtonVPN CLI
- **desktop:** no VPN in WSL2; Tailscale runs on the Windows host
- **phone:** no VPN CLI; check Android apps manually

## Termux (Phone & Quest) Notes

- Termux hostname is `localhost` — scripts detect Termux via `$PREFIX` and read the machine name from `$PREFIX/etc/machine-name` (falls back to `phone` if missing)
- Quest requires `echo quest > $PREFIX/etc/machine-name` at bootstrap time for correct machine detection
- Termux does not use `sudo` — scripts handle this automatically
- Termux has its own package repo; many packages from the master list are in `packages-ignore.phone` / `packages-ignore.quest`
- Package manager is `apt` but packages are Termux-specific builds, not Debian/Ubuntu packages

## Fleet Management
The dotfiles repo is synced across all machines using two core functions defined in `.zshrc`:

- `dotl` — syncs the current machine to `origin/master` by clearing any stale git lock files, then running `git fetch --prune --force origin && git reset --hard origin/master`. **Local changes are destroyed.**
- `dotp [message]` — adds, commits, and pushes all changes (`git add -A && git commit -m "..." ; git push`)
- `fdotl` — runs `dotl` on all machines via SSH; detects if running locally to avoid self-SSHing; phone is included and fully automated

### fdotl behavior
- Runs `dotl` locally if hostname matches
- SSHes to mini/laptop as `matt@<host>`
- SSHes to server as `matt@server` (port 28901 handled by `~/.ssh/config`)
- SSHes to desktop as `simin@desktop` and runs `wsl zsh ~/dotfiles/scripts/fleet/dotl`
- SSHes to phone as `matt@phone` (port 8022 handled by `~/.ssh/config`); slower than other hosts but fully automated
- SSHes to quest as `matt@quest` (port 8022, Tailscale IP `100.74.113.62`, handled by `~/.ssh/config`)

### Typical workflow
1. Make changes to dotfiles on any machine
2. `dotp "description"` to commit and push
3. `fdotl` to propagate to all machines

## Scripts Directory Structure
Scripts live in `~/dotfiles/scripts/` with per-machine subdirectories:

| Directory | Purpose |
|-----------|---------|
| `scripts/fleet/` | Scripts that run on all machines |
| `scripts/laptop/` | Laptop-specific scripts |
| `scripts/desktop/` | Desktop-specific scripts |
| `scripts/mini/` | Mini-specific scripts |
| `scripts/server/` | Server-specific scripts |
| `scripts/phone/` | Phone/Termux-specific scripts |

Scripts are symlinked into PATH using `scripts-link` (in `scripts/fleet/`). Run `scripts-link` after adding a new script to make it executable from anywhere.

### Laptop/Mini cron jobs (untracked — no dotdrift equivalent)

`dotfiles.map`/`dotdrift` only cover the server (see `CLAUDE.md`'s Drift Detection
section). Laptop and mini have no drift-detection mechanism at all, so any
crontab entry installed on them is pure live state — if it's ever wiped
(`crontab -r`, a reinstall), nothing will notice automatically. Documented
here instead so a rebuild doesn't lose them silently:

- **laptop, root crontab:** `*/2 * * * * /home/matt/bin/wifi-watchdog.sh`
  (self-heals WiFi/Tailscale drops — see `scripts/laptop/wifi-watchdog.sh`
  header for what it does and why. Installed 2026-07-11.)

## Claude Code Voice Mode (Desktop/WSL2)

Voice mode works on desktop via a fake `arecord` wrapper at `scripts/desktop/arecord` (symlinked into `~/bin` by `scripts-link`).

**Why a wrapper is needed:** Claude Code's voice mode gate checks for `arecord` or `rec` to decide if audio capture is available. WSL2 has no ALSA kernel modules (`/proc/asound/` absent), so neither command exists. The wrapper satisfies the probe and routes real capture through PulseAudio.

**Audio path:** AT2020 condenser mic → Focusrite Scarlett (Windows, 48kHz) → WSLg RDP bridge → PulseAudio `RDPSource` → `parec` (resamples to 16kHz internally) → Claude Code.

**How the wrapper works:** Handles three call patterns from Claude Code:
1. `arecord --version` — existence probe; prints a fake version string and exits 0
2. `arecord ... /dev/null` — startup test; runs parec briefly into /dev/null
3. `arecord ... <output-file>` — real recording; `exec parec` into the file

**Critical: must use `exec parec`, not just `parec`**

Without `exec`, SIGTERM from Claude Code kills the bash wrapper but leaves parec running as an orphan. After several recordings, many orphaned parec processes all compete for the same PulseAudio source simultaneously — Claude Code receives only a fraction of the audio, causing dropped words and "no speech detected" errors. `exec` replaces the bash PID with parec so SIGTERM terminates it directly.

**Do not add ffmpeg to this pipeline.** ffmpeg causes ~1.1s startup latency that drops the first second of every utterance, making voice mode intermittent. PulseAudio's internal resampler handles 44100→16kHz adequately for speech. The soxr quality gain is not worth it.

**Login requirement:** Claude Code voice mode requires `claude.ai` OAuth login (`/login` inside CC). It streams to Deepgram Nova3 STT via Anthropic's API.

**If it breaks after a WSL/PulseAudio update:** check that `RDPSource` still exists (`pactl list sources short`), that parec is installed (`sudo apt install pulseaudio-utils`), and that no orphaned parec processes are piled up (`pgrep parec` / `pkill parec`).

## Docker Maintenance

```bash
docker volume prune -f   # remove anonymous volumes not attached to any container
docker image prune -f    # remove dangling (untagged) images
```

Run occasionally on server to reclaim disk space. `volume prune` is safe — it only removes volumes with no live container attached. Note: one anonymous volume (FlareSolverr) will always be skipped as it is in use.

## Docker Restart After `sauu`

`sudo apt upgrade` (`sauu`) may restart the Docker daemon, which tears down the `docker0` bridge and leaves all containers stopped. `unless-stopped` does **not** protect against this — it only restarts containers if the daemon itself is running.

After any `sauu` on server, bring all containers back up with:

```bash
c && for f in ~/docker/*/docker-compose.yml; do docker compose -f "$f" up -d; done
```

If a container fails to start with `address already in use`, check whether Tailscale Serve has grabbed the port:

```bash
c && sudo ss -tlnp | grep <port>
```

## Immich Backup
**Hardware:** WD 320GB internal SATA (`sda`), UUID `600369d3-9539-4c26-8093-4c7e4b8c20b1`, mounted at `/mnt/immich-backup` via fstab with `nofail`. Live Immich library on WD My Passport 2TB USB (`sdb`), UUID `1b9a2ab5-0f1a-45b6-b55e-5e96c7f8a0f9`, mounted at `/mnt/data`.

**Backup script:** `immich-backup.sh` (runs on server via cron)
- Uses rsync with `--info=progress2` for live progress
- Dumps Postgres database directly to USB before syncing photos
- Maintains monthly `.deleted-*` safety directories (keeps last 30 days)
- Lockfile: `/tmp/immich-backup.lock` (PID-aware, prevents concurrent runs)
- Cron: `0 3 * * *` (3 AM daily)
- Log: `/var/log/immich-backup.log`
- Typical duration: ~50GB in 2–3 minutes (USB speed)

**Restore script:** `immich-restore.sh` (interactive, manual trigger on server)
- Lists available Postgres dumps on USB
- Prompts for dump to restore (requires typing `YES` to confirm)
- Stops Immich containers but leaves Postgres running during restore
- Restores both DB dump and photo library from USB

**Off-site:** `restic-b2` (added 2026-11-03) backs up the library, a fresh DB dump, "my stuff", configs and /etc nightly to Backblaze B2 — see `~/docker/monitoring.md` ("restic-b2"). Proton Drive via rclone was tried and abandoned in 2026-04 (rate limiting, Proton blocking VPN IPs, rclone flag incompatibilities).
