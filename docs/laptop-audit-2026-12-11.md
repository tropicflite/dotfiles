# Laptop audit: state not held in dotfiles (2026-12-11)

**Outcome (2026-12-11): laptop wiped and reinstalled with plain Debian 13 + systemd; this audit drove the restore.**

Read-only audit of **laptop** (HP ENVY m6, MX Linux 25.1 on Debian 13 trixie, SysVinit, kernel 6.12.118,
installed ≈ 2026-03-22) ahead of the MX → plain Debian 13 (systemd) conversion. Step 2 of the fleet → Debian
plan. Nothing was changed on the laptop. Secrets are listed by **name only**.

Method: changed conffiles (md5 vs dpkg), `/etc` files no package owns, `/usr/local`, `/opt`, crontabs, init
scripts, Flatpak + overrides, pip/pipx/npm/cargo, apt history (what Matt installed by hand), apt sources/holds,
and `$HOME` vs dotfiles symlinks.

---

## 1. Back up before wiping (exists only on the laptop)

| Item | Path | Notes |
|---|---|---|
| SSH key | `~/.ssh/id_ed25519{,.pub}` | Or generate a new key on Debian and re-authorize it on the fleet + GitHub. |
| ADB key | `~/.android/adbkey{,.pub}` | Phone has authorized it. Otherwise re-authorize from the phone. |
| ~~Firefox profile~~ | `~/.config/mozilla/firefox/` | Matt 12-11: **start fresh** on Debian, don't back up. |
| Shell history | `~/.zsh_history` (137 KB) | |
| ~~Unknown small file~~ | `~/mytemp/key.txt` | Matt 12-11: no longer needed, don't back up. |
| Screenshots | `~/Pictures/Screenshots/` (13 files, May 2026) | Probably disposable. |
| Wi-Fi profiles | `/etc/NetworkManager/system-connections/*.nmconnection` (7: NachoWiFi, ARRIS-6FED, B7895C, Hilton Honors, redpanda, The Crew, Tim Hortons WiFi) | Contain PSKs. Copy root-only, or re-enter. Only NachoWiFi really matters. |
| Solaar config | `~/.config/solaar/` | Logitech receiver pairing/settings. Trivial to redo. |

Chromium profile (`~/.config/chromium`, 162 MB) was last used 2026-05-17. Probably not worth keeping.

## 2. Drift found: fix in dotfiles before the conversion

| Item | Finding | Fix |
|---|---|---|
| **i3 main config** ✅ FIXED 12-11 (now a dotfiles symlink; old copy kept as `config.pre-dotfiles-20261211`) | `~/.config/i3/config` on the laptop was a **real file** (7.6 KB, 2026-05-28). Mini symlinks the shared `dotfiles/.config/i3/config`. The laptop copy is stale: it lacks the `i3status-smooth` status_command (the only diff). | Replace with the dotfiles symlink (as on mini). |
| **`.gitconfig`** ✅ FIXED 12-11 (`dotfiles/git/gitconfig`, user.name **Matt**, symlinked on laptop + mini) | Real file on laptop **and** mini, not in dotfiles. They differ only in `user.name` ("tropicflite" vs "Matt"). Both use delta. | Add a shared copy to dotfiles. Pick one name. |

Everything else checked in `$HOME` is already a dotfiles symlink: `.zshrc`, `.zshrc.local.laptop`,
`.zshenv`, `.tmux.conf`, `.Xmodmap`, `.ssh/config`, `.config/{nvim,kitty,picom,i3status}`,
`.config/i3/config.local`, `~/.claude/*`.

## 3. Port to Debian: system config to recreate

SysVinit → systemd equivalents are noted where it matters.

| Area | Laptop today | On Debian |
|---|---|---|
| **Lid** | `/etc/elogind/logind.conf.d/20-no-suspend.conf` (HandleLidSwitch / HandleLidSwitchExternalPower / IdleAction = ignore) + acpid handler `/etc/acpi/events/lid` → `/etc/acpi/actions/lid-handler.sh` (saves/restores `amdgpu_bl0` brightness, DPMS off/on) | Same keys in `/etc/systemd/logind.conf.d/`. Keep the acpid event + handler unchanged (acpid works the same under systemd). |
| **UPower** | `IgnoreLid=true`, `CriticalPowerAction=HybridSleep` (conffile changed) | Re-apply `IgnoreLid=true`. Reconsider HybridSleep given the 65 %-health battery: `PowerOff` is safer. |
| **Backlight** | `/etc/udev/rules.d/90-backlight.rules` (video group may write `amdgpu_bl0/brightness`) | Probably unnecessary: brightnessctl uses logind on systemd. Test first, keep if needed. |
| **AC logger** | `/etc/udev/rules.d/99-ac-log.rules` + root cron `* * * * * ~/bin/ac-log cron` (dotfiles `scripts/laptop/`) | Port unchanged (cron + udev exist on Debian), or turn the cron into a timer. |
| **Moonlight UDP** | `/etc/sysctl.d/60-udp-streaming.conf` (rmem/wmem 8 MB, backlog 5000) | Port unchanged. |
| **Wi-Fi watchdog** | root cron `*/2 * * * * ~/bin/wifi-watchdog.sh` (wlan0-specific ladder, uses `service`) | **KEEP** (decided 12-11): the A7500 will be `wlan0` on the laptop when travelling, and while wired it's a no-op (gateway reachable). On Debian: `service` still works (systemd compat) and cron exists, so port as-is; optionally convert to a systemd timer later. |
| **Broadcom** | `/etc/modprobe.d/blacklist-broadcom-wl.conf` (blacklist wl); `broadcom-sta-dkms` installed | Keep the blacklist. **Don't install** broadcom-sta-dkms. |
| **Keyboard** | `XKBOPTIONS="grp:rctrl_rshift_toggle,terminate:ctrl_alt_bksp,grp_led:scroll"`, pc105 us | `/etc/default/keyboard` |
| **Locale / TZ** | `LANG=en_CA.UTF-8`, `America/Toronto` | Installer |
| **sudo** | `/etc/sudoers.d/matt-nopasswd` (`matt ALL=(ALL) NOPASSWD: ALL`) | Same |
| **hosts** | `127.0.0.1 laptop` | Installer sets 127.0.1.1 |
| **Firewall** | ufw active, default deny incoming, **no added rules**. LAN SSH is blocked; SSH over Tailscale works because tailscaled's own rules accept tailscale0. | `ufw enable` with defaults. Same behaviour. |
| **sshd** | Stock + `AcceptEnv SSH_CHAIN`, `X11Forwarding yes`. Key-only login: `authorized_keys`. | Re-add `AcceptEnv SSH_CHAIN`. Copy authorized_keys. |
| **Printing** | CUPS: `Brother` → `ipp://100.65.250.53:631/printers/Brother` (**default**), `MX330` → USB (gutenprint) | `lpadmin`, same URIs. `scan` (dotfiles) for the MX330 scanner. |
| **Display** | `~/.xsessionrc`: `xrandr --output eDP --auto` (also in the i3 config) | Home file: keep or drop (the i3 exec covers it). |
| **Autostart** | i3 runs `dex --autostart`, which executes `~/.config/autostart/`: blueman, conky, gnome-keyring-secrets, magnus, xfce4-clipman, xfce4-notes, xfce4-volumed, zpicom | Decide which to keep. conky / magnus / xfce4-* are MX leftovers. picom is already launched by i3. |
| **Fonts** | JetBrainsMono in `~/.local/share/fonts` (223 MB). `~/.fonts/conky` | Re-download JetBrainsMono (Nerd Font). Skip conky. |

## 4. Software to reinstall

**Apt, installed by hand and NOT in fleet `packages.txt`:**
adb, brightnessctl, cabextract, chromium (unused), dmenu, f3, firefox, flameshot, i3, i3lock, libarchive-tools,
libnss3-tools, msmtp, nmap, npm, p7zip-full, picom, printer-driver-gutenprint, proton-vpn-gtk-app +
python3-proton-vpn-* (killswitch, wireguard, openvpn), python3-pip, restic, rofi, solaar, speedtest,
speedtest-cli, tree-sitter-cli, unclutter-xfixes, unrar, xss-lock, zsh-syntax-highlighting.
→ Consider `packages-push` for the ones both laptop + mini need (i3 stack, rofi, picom, flameshot,
unclutter-xfixes, xss-lock, i3lock, brightnessctl, zsh-syntax-highlighting).

**Third-party apt repos:** Tailscale (`pkgs.tailscale.com/stable/debian trixie`), ProtonVPN
(`repo.protonvpn.com/debian stable`), Ookla speedtest (`packagecloud.io/ookla/speedtest-cli/debian bookworm`).
Firefox comes from MX's repo (`/opt/firefox`, v162). On Debian use Mozilla's own apt repo, or firefox-esr.

**Holds:** `proton-vpn-daemon` (SysVinit packaging bug, see memory). This hold should be **unnecessary on systemd**.

**Flatpak:** `com.moonlight_stream.Moonlight` 6.2.0 (system), override `PULSE_LATENCY_MSEC=40`.

**pip --user:** `rofimoji` 6.7.0 (+ ConfigArgParse) → `~/.local/bin/rofimoji`.

**Other (per WORKFLOW.md):** oh-my-zsh, Kitty (GitHub release), Neovim (apt) + plugins (data in
`~/.local/share/nvim`, regenerated by the plugin manager).

**Tailscale:** re-login, then **disable key expiry** in the admin console (new nodes get the default expiry).

## 5. Obsolete: do NOT port

- **T3U Wi-Fi workarounds** (adapters being returned 2026-12): `/etc/modprobe.d/rtw88-lps.conf`,
  `/etc/NetworkManager/conf.d/wifi-powersave-off.conf`, `/etc/tlp.d/50-wifi-powersave-off.conf`.
- **Old USB Wi-Fi drivers:** `rtl8812au-dkms`, `rtl8821cu-dkms` + `/etc/modprobe.d/8812au.conf`,
  `/etc/modprobe.d/rtl8821cu.conf`.
- **Ollama leftovers:** empty `/usr/local/lib/ollama/`, `~/.ollama/` (decommissioned 2026-07-01).
- **Old Caddy CA:** `/usr/local/share/ca-certificates/caddy-local-ca.crt` (2026-03-20).
- **MX defaults running for no reason:** smbd/nmbd (no shares), rpcbind, openvpn, saned, plus
  nfs-kernel-server installed, VirtualBox/VMware guest tools, conky, MX tools/docs, xfce4 panel plugins.
- `~/.restore/panel_backup_22.03.2026.*.tar.xz` (MX panel backup), `~/mnt/phone` (empty mount point),
  `~/dmesg-hang.txt` (T3U hang evidence, 12-10).
- `/etc/cron.daily/reboot-check-notify`: MX/Debian reboot nudge. The fleet update digest already reports
  reboot-required.

## 6. Decisions (Matt, 2026-12-11)

1. `~/mytemp/key.txt`: no longer needed.
2. Firefox: start fresh.
3. `.gitconfig`: keep what commits already use, **Matt** (server + mini). Laptop switched from "tropicflite". The desktop (WSL) still says "tropicflite".
4. Wi-Fi watchdog: keep (Claude's call, see §3).
