# Mini audit: state not held in dotfiles (2026-12-12)

Machine: Dell Inspiron 11 3147 (2-in-1), Pentium N3530 (Bay Trail, no AVX), 3.7 GB RAM,
500 GB HDD (ST500LT012), UEFI. MX Linux 25.1 (Debian 13.8 base), SysVinit. Disk: one ESP
(sda1) + one ext4 root (sda2), swapfile `/swap/swap`. Stale "Windows Boot Manager" UEFI entry
points at a partition that no longer exists (harmless). Boot menu: F12.

Fallback if the conversion isn't finished before the 12-13 St. Martin trip: Matt takes the
laptop instead (already Debian, A7500 smoke-tested 12-12).

## 1. Back up before wiping (exists only on mini)

Covered by `debian-bootstrap backup` (home.tgz / root.tgz / packages.txt):
- `~/.ssh`, `~/.android` (adb keys), `~/.gnupg`, `~/.zsh_history`, `~/Pictures`
- `~/.inputrc` (untracked readline config) — **added to the backup list 12-12**
- `~/.var/app/com.moonlight_stream.Moonlight` (pairing with the desktop) — **added 12-12**
- all of `/etc`, `/var/lib/tailscale` (same node/IP), root crontab (empty on mini)

Personal, NOT in dotfiles, copied separately (`extras.tgz` in the same backup dir):
- `~/atis_mcdu/` (331 MB, 5278 files, last touched 2026-04-10, not a git repo)
- `~/mcdu_project.tar.gz` (56 MB, 2026-04-09)
- `~/changes`, `~/mini`, `~/mini-packages.txt` (small notes, April)

Not needed: `~/fonts` (powerline/fonts git clone, re-clonable; installed fonts are in
`.local/share/fonts`), `~/scrcpy-linux-x86_64-v3.3.4*` (re-download or `apt install scrcpy`),
`~/.conky`, empty `Scans/`, `mnt/`, `bin/`, `.claude/`, `.fonts/`. No Firefox profile
(`/opt/firefox` tarball, no `~/.mozilla`) and no Thunderbird profile.

## 2. Already in dotfiles (recreated by dotfiles-setup)

`.zshrc`, `.zshenv`, `.zshrc.local.mini`, `.Xmodmap` (Caps→Escape, right Alt not Mod1),
`.tmux.conf`, `.gitconfig`, i3 `config` + `config.local.mini`, picom. No untracked files in `~/bin`.

## 3. Port to Debian: system config (from root.tgz via restore_etc allowlist)

- NetworkManager `conf.d/zz-ignore-internal-wifi.conf` (ignore ath9k; Wi-Fi = A7500) — added 12-12 (fcd0541)
- Wi-Fi profiles: untied from interface names on restore — added 12-12 (fcd0541)
- `X11/xorg.conf.d/30-touchpad-libinput.conf` (libinput tap-to-click; synaptics driver not installed) — **added 12-12**
- acpi lid event + `lid-handler.sh` (mini's version: LID0 + intel_backlight), elogind lid/idle
  ignore → systemd `logind.conf.d/20-no-suspend.conf`, udev `90-backlight.rules`,
  sysctl `60-udp-streaming.conf`, `blacklist-broadcom-wl.conf`, `default/keyboard` — already in allowlist
- Moonlight flatpak override (i965 LIBVA + PULSE_LATENCY_MSEC=40) — bootstrap step 6 on Intel
- CUPS queue `Brother` → `ipp://100.65.250.53:631/printers/Brother` — restored by bootstrap
- ufw active (SSH via Tailscale only) — bootstrap step 8

## 4. Obsolete: do NOT port

- T3U / Realtek leftovers: `rtw88-lps.conf`, `8812au.conf`, `rtl8821cu.conf`, `rtl8812au-dkms`,
  `rtl8821cu-dkms`, `broadcom-sta-dkms`, TLP + NM Wi-Fi powersave drop-ins (A7500 doesn't need them)
- `modprobe.d/kvm.conf` (MX Tweak, VirtualBox coexistence) — **removed from allowlist 12-12**
  (laptop still has a harmless copy)
- MX-default services: samba/nmbd (default shares only), nfs-kernel-server (no exports),
  openvpn (empty), open-vm-tools / spice-vdagent / virtualbox-guest (VM guest tools), zram
- `proton-vpn-cli` + `proton-vpn-daemon` hold — not reinstalled (Matt 12-12)
- i386 multiarch (nothing found that needs it)
- Neovim 0.11.6 AppImage: not found in `~` (trixie's 0.10.4 works with the config on laptop)

## 5. Open questions for Matt

- ~~ProtonVPN on mini?~~ **No** (Matt 12-12): not reinstalled, server exit node; proton-vpn-cli in packages-ignore.mini
- ~~Tablet mode?~~ **Skipped** (Matt 12-12): no onboard / auto-rotation
- ~~Restore atis_mcdu?~~ **No** (Matt 12-12): stays archived in server `~/backups/mini-pre-debian-20261212/extras.tgz`
