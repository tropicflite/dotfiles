#!/bin/bash
# Idempotent: delete any existing rules before inserting to prevent duplicates on wg0 restart

# Wait for a chain to exist before targeting it. Added 2026-08-31 (code review
# finding) after wg-watchdog.sh gained a call site (TS-coordination-restart
# path) that runs this script immediately after `tailscale up` returns from a
# fresh restart — tailscaled recreates ts-forward itself, and if its CLI
# returns before the daemon finishes rebuilding the chain, `iptables -I
# ts-forward ...` below would error "No chain by that name" and (no set -e)
# the script would silently move on, leaving the ts-forward-internal kill
# switch/REJECT copies un-reinserted until the next timer cycle catches it.
# Same wait-then-proceed idiom as wg0-prestart.sh / tailscaled-override.conf.
wait_for_chain() {
    local bin="$1" chain="$2" i
    for i in $(seq 1 10); do
        "$bin" -L "$chain" -n >/dev/null 2>&1 && return 0
        sleep 1
    done
    logger -t wg0-up-extra "WARNING: $chain never appeared in $bin after 10s — ts-forward-internal rules for it may not get (re)inserted this run"
    return 1
}

# Policy routing: exit-node traffic (arriving on tailscale0, destined for internet)
# routes through ProtonVPN (wg0). Table = off in wg0.conf means wg-quick adds no routes.
#
# Custom chain TS_EXIT_MARK marks packets by incoming interface (tailscale0), with
# early RETURN for destinations that should NOT go through wg0:
#   - 100.64.0.0/10: Tailscale CGNAT (peer traffic + server's own Tailscale IP 100.65.250.53)
#   - 192.168.50.0/24, 10.0.0.0/24: server's advertised Tailscale subnets → stay on LAN
# Marked packets use table 200 (default via wg0). ProtonVPN endpoint pinned via LAN
# in table 200 to avoid routing loop.
#
# DO NOT use source-based ip rules (from 100.64/10) — the server's own Tailscale IP
# (100.65.250.53) is in that range; source routing breaks replies to all Tailscale peers.
#
# PROTON_ENDPOINT is read from the live wg0.conf rather than hardcoded, since
# wg-switch.sh (see wg0-primary/failover.conf under /etc/wireguard/profiles/)
# can swap wg0.conf to a different ProtonVPN server/endpoint entirely. A
# hardcoded value here was the exact foot-gun that broke routing during the
# 2026-07-05 manual server swap (bypass route pinned to the old, now-wrong IP).
PROTON_ENDPOINT=$(grep -m1 '^Endpoint' /etc/wireguard/wg0.conf | sed -E 's/^Endpoint\s*=\s*([^:]+):.*/\1/')
LAN_GW="192.168.50.1"

# Main-table routes — moved here from wg0.service ExecStart (2026-07-02) so that
# EVERY wg-quick up path restores them: boot, systemctl, and wg-watchdog's bare
# wg-quick bounce. Before this, a watchdog bounce rebuilt iptables + table 200
# (this script, via PostUp) but silently dropped the main-table default route:
# tunnel up and green on every check, while host + docker-bridge traffic egressed
# via the ISP and qBittorrent sat dead behind its own kill switch.
# Endpoint pin must exist before the default flips to wg0, or the tunnel's own
# packets try to route through the tunnel. Gateway: prestart's snapshot if
# present (boot path), else derived live (watchdog path — prestart doesn't run).
GW=$(cat /run/wg0-gateway 2>/dev/null)
[ -z "$GW" ] && GW=$(ip route show default | awk '/^default/ && /enp1s0/ {print $3; exit}')
[ -z "$GW" ] && GW="$LAN_GW"
ip route replace "${PROTON_ENDPOINT}/32" via "$GW"
ip route replace 0.0.0.0/0 dev wg0 metric 100

iptables -t mangle -N TS_EXIT_MARK 2>/dev/null || true
iptables -t mangle -F TS_EXIT_MARK
iptables -t mangle -A TS_EXIT_MARK -d 100.64.0.0/10 -j RETURN
iptables -t mangle -A TS_EXIT_MARK -d 192.168.50.0/24 -j RETURN
iptables -t mangle -A TS_EXIT_MARK -d 10.0.0.0/24 -j RETURN
iptables -t mangle -A TS_EXIT_MARK -j MARK --set-mark 0x200
# Save mark 0x200 onto the connection (ctmark), restricted to that single bit
# so it can't clobber ts-forward's own 0x40000/0xff0000 mark. Lets the kill
# switch below flush stale connections by mark on the next wg0 up.
iptables -t mangle -A TS_EXIT_MARK -j CONNMARK --save-mark --nfmask 0x200 --ctmask 0x200
iptables -t mangle -D PREROUTING -i tailscale0 -j TS_EXIT_MARK 2>/dev/null || true
iptables -t mangle -I PREROUTING 1 -i tailscale0 -j TS_EXIT_MARK
ip rule del fwmark 0x200 lookup 200 2>/dev/null || true
ip route flush table 200 2>/dev/null || true
ip route add "${PROTON_ENDPOINT}/32" via "$LAN_GW" table 200
ip route add 0.0.0.0/0 dev wg0 table 200
# Pi-hole must be reachable in table 200: mangle PREROUTING (TS_EXIT_MARK) runs before
# nat PREROUTING (DNAT), so DNS queries to internet IPs get marked 0x200 before the DNAT
# redirect changes their destination to 172.25.0.2. Without this route, marked DNS
# packets follow the default (wg0) instead of reaching Pi-hole on br-pihole.
# br-pihole is created by pihole-compose.service, NOT by dockerd itself. That
# unit is After=docker.service Requires=docker.service, so it cannot start
# until docker.service has fully started — which includes waiting for
# docker.service.d/override.conf's ExecStartPost, i.e. this script. When
# called from that path the bridge is therefore *guaranteed* absent, and no
# amount of waiting here can help: a 2026-09-16 attempt to wait for it
# deadlocked on its own precondition and delayed every compose unit by the
# full timeout. Proven from the journal: wait times out -> "Started
# docker.service" -> "Starting pihole-compose.service" -> bridge appears.
#
# So skip the route rather than erroring, and let whatever brings the bridge
# up re-run this script. Never make this a silent skip — a silent failure
# here is exactly what let the 2026-09-04 incident sit unnoticed for ~12h.
if ip link show br-pihole >/dev/null 2>&1; then
    ip route add 172.25.0.0/24 dev br-pihole table 200
else
    logger -t wg0-up-extra "NOTE: br-pihole absent — skipped its table-200 route; expected when called from docker.service ExecStartPost (pihole-compose starts later and re-runs this script)"
fi
ip rule add fwmark 0x200 lookup 200 priority 100

# Pi-hole's own upstream DNS resolution routes through ProtonVPN — privacy over
# reliability, Matt's explicit call (reaffirmed 2026-08-21, reverting a
# 2026-08-20 detour). That detour routed this traffic direct via the ISP
# instead (source-based routing, table 201) after a live-confirmed incident:
# a Proton flaky stretch made a single upstream lookup take 7+ seconds (wg0
# reading ~5 bytes/s at the time), degrading DNS — and therefore perceived
# internet speed — for the whole household, not just exit-node clients. That
# fix worked, but Matt decided he'd rather accept the occasional Proton-flake
# slowness than have Quad9/Cloudflare see the household's DNS queries arriving
# from the home IP instead of Proton's IP. Reverted 2026-08-21: no dedicated
# table needed for this direction — it just inherits the blanket wg0 default
# route (0.0.0.0/0 dev wg0, set above), same as pre-2026-08-20. If this ever
# needs to change again, table 201 (ISP-direct) is documented in
# [[project_phone_exitnode_investigation_20260820]] and the git history of
# this file. Cleanup below removes the now-unused rule/table from any host
# that still has it live from before this revert.
ip rule del from 172.25.0.0/24 lookup 201 2>/dev/null || true
ip route flush table 201 2>/dev/null || true

# SMTP submission bypass (added 2026-09-23): outbound TCP 587 ALWAYS egresses
# direct via the LAN gateway (table 202), never through wg0.
#
# Incident that produced this: 2026-09-23 06:38-06:52 the ProtonVPN primary
# endpoint black-holed. msmtp follows the host default route, which is wg0
# (metric 100, set above), so the two "VPN DOWN" alert emails died with
# 'cannot connect to smtp.migadu.com, port 587: Connection timed out' and only
# the 06:55 "recovered" email ever landed. Net effect: the mailbox showed an
# unexplained recovery notice for an outage it was never told about. An email
# alert about the VPN being down cannot ride the VPN — the outage is the thing
# blocking its own alert.
#
# UNCONDITIONAL, not "bypass only while wg0 is down", because of how that
# outage actually presented: the interface was UP the whole time (watchdog
# rebuilt it three times; handshake age read -1s, i.e. never completed) so the
# main-table "default dev wg0" route stayed perfectly valid and packets were
# swallowed inside a live tunnel. Any conditional keyed on wg0's presence or
# route state would have evaluated healthy and never fired.
#
# Implemented as a dport-matching ip rule, NOT the mangle-MARK + fwmark idiom
# used for TS_EXIT_MARK above. That was tried first here and is subtly wrong
# for locally-generated traffic: marking in mangle OUTPUT does reroute the
# packet out enp1s0, but the source address was already selected during the
# pre-mark route lookup (wg0 -> 10.2.0.2) and the post-mark reroute does not
# re-select it. tcpdump confirmed SYNs leaving enp1s0 sourced 10.2.0.2, a
# martian on the LAN, silently dropped upstream — the bypass looked installed
# and still failed. A dport rule is evaluated at the *initial* lookup, so the
# source comes out correctly as 192.168.50.34 with no MARK and no MASQUERADE.
# Needs iproute2 with ipproto/dport selectors (6.15 here, kernel 6.12).
#
# PRIVACY SCOPE — deliberately narrower than the 2026-08-21 Pi-hole-upstream
# call, and not a reversal of it. That one would have exposed the entire
# household's DNS queries to Quad9/Cloudflare from the home IP. This exposes
# exactly one authenticated SMTP session to Migadu, who already knows precisely
# who we are (we log in as a named user on our own domain); message content
# stays inside STARTTLS. What the ISP gains is "this host talks to Migadu".
#
# RESIDUAL, known and accepted: msmtp still RESOLVES smtp.migadu.com through
# Pi-hole, whose own upstream rides wg0 by design (privacy call above). On a
# cache miss during a tunnel outage a send can therefore still fail at
# resolution rather than at connection. Not fixed here, because the only fix is
# rerouting Pi-hole's upstream — the exact change reverted on 2026-08-21.
#
# Scope is "from all" rather than host-only. Source-based scoping is
# structurally impossible here (the source address is the very thing the rule
# exists to influence — see the 10.2.0.2 trap above), and uidrange was
# considered and dropped: no container currently sends SMTP, and any that did
# would want this same survivability. Exit-node traffic is unaffected — it is
# marked 0x200 and matches rule priority 100 first, so it still leaves via wg0.
#
# Drain-then-add rather than a single del: wg0 bounces frequently (three times
# in the incident above), and a single `ip rule del` only removes one match, so
# any duplicate that ever appeared would survive and compound.
while ip rule del ipproto tcp dport 587 lookup 202 2>/dev/null; do :; done
ip route replace default via "$LAN_GW" dev enp1s0 table 202
ip rule add ipproto tcp dport 587 lookup 202 priority 101

# Tailscale control/DERP/peer-UDP bypass (added 2026-11-03): tailscaled's OWN
# sockets egress direct via the ISP, never through wg0.
#
# Why: tailscaled sets SO_MARK 0x80000/0xff0000 on every socket it opens
# (control-plane long-poll, DERP relays, magicsock WireGuard UDP). Its own
# rule 5210 sends that mark to the main table, whose default is wg0 (set
# above) -- so all of Tailscale's own connectivity rode ProtonVPN. Evidence:
# 17 wg-watchdog "coordination unreachable" restarts 2026-09-12..11-03 (all
# but one since 10-06), ~1 per 2-3 days, vs only 4 actual tunnel failures in
# the same window; journal shows "map response long-poll timed out" with
# tailscaled's control conns sourced 10.2.0.2 -- the long idle TCP a VPN
# exit's NAT drops silently. Riding Proton's NAT also hampers direct peer
# connections (desktop seen on DERP relay "tor").
#
# Why SO_MARK works here but mangle-OUTPUT MARK didn't for SMTP (see above /
# reference_mangle_mark_source_selection): SO_MARK is on the socket BEFORE
# connect()'s route lookup, so the fwmark rule picks the route AND the source
# (192.168.50.34) together. Verified with `ip route get ... mark 0x80000`.
#
# Two rules, priority 102/103 -- both ahead of tailscaled's 5210:
#   102: main table with suppress_prefixlength 0 -- keeps every SPECIFIC main
#        route (LAN /24, docker bridges, Proton endpoint pin) and ignores only
#        main's default routes, so LAN peers / Pi-hole are unaffected.
#   103: anything left (internet) -> table 202 (default via LAN gateway).
# Exit-node traffic is unaffected: forwarded packets aren't marked 0x80000
# (ts-forward uses 0x40000; TS_EXIT_MARK uses 0x200 at priority 100).
# Privacy scope: the ISP sees "this host talks to Tailscale"; peer traffic is
# end-to-end WireGuard. Rollback: delete these lines + the two rules.
while ip rule del fwmark 0x80000/0xff0000 lookup main suppress_prefixlength 0 2>/dev/null; do :; done
while ip rule del fwmark 0x80000/0xff0000 lookup 202 2>/dev/null; do :; done
ip rule add fwmark 0x80000/0xff0000 lookup main suppress_prefixlength 0 priority 102
ip rule add fwmark 0x80000/0xff0000 lookup 202 priority 103

iptables -D FORWARD -i br-pihole -o wg0 -j ACCEPT 2>/dev/null || true
iptables -D FORWARD -i wg0 -o br-pihole -j ACCEPT 2>/dev/null || true
iptables -D FORWARD -i br-pihole -o enp1s0 -j ACCEPT 2>/dev/null || true
iptables -D FORWARD -i enp1s0 -o br-pihole -j ACCEPT 2>/dev/null || true
iptables -t nat -D POSTROUTING -s 172.25.0.0/24 -o wg0 -j MASQUERADE 2>/dev/null || true
iptables -t nat -D POSTROUTING -s 172.25.0.0/24 -o enp1s0 -j MASQUERADE 2>/dev/null || true
iptables -t nat -D POSTROUTING -s 172.21.0.0/24 -o wg0 -j MASQUERADE 2>/dev/null || true
iptables -D FORWARD -i tailscale0 -o wg0 -j ACCEPT 2>/dev/null || true
iptables -D FORWARD -i wg0 -o tailscale0 -j ACCEPT 2>/dev/null || true
iptables -t nat -D POSTROUTING -s 100.64.0.0/10 -o wg0 -j MASQUERADE 2>/dev/null || true

iptables -I FORWARD -i br-pihole -o wg0 -j ACCEPT
iptables -I FORWARD -i wg0 -o br-pihole -j ACCEPT
iptables -t nat -I POSTROUTING 1 -s 172.25.0.0/24 -o wg0 -j MASQUERADE
# Exit node: forward Tailscale CGNAT traffic through ProtonVPN
iptables -I FORWARD -i tailscale0 -o wg0 -j ACCEPT
iptables -I FORWARD -i wg0 -o tailscale0 -j ACCEPT
iptables -t nat -I POSTROUTING 1 -s 100.64.0.0/10 -o wg0 -j MASQUERADE

# Exit-node hard kill switch: packets marked 0x200 (tailscale0-origin traffic
# from TS_EXIT_MARK above) may only leave via wg0. Without this, if wg0's
# interface disappears (watchdog bounce, crash, boot race) its route in
# table 200 is flushed with it, the "fwmark 0x200 lookup 200" ip rule fails
# to resolve, and the kernel falls through to the main table's real ISP
# default (dev enp1s0). ts-forward's own ACCEPT (mark 0x40000/0xff0000) and
# ts-postrouting's MASQUERADE don't check which interface the packet left
# on — so without this rule, exit-node traffic wouldn't black-hole, it would
# leak out with the real ISP IP. Must sit ahead of the jump to ts-forward,
# or ts-forward's blanket ACCEPT wins the race and this rule is never
# reached — but `tailscale up` re-inserts ts-forward at FORWARD position 1
# itself (same race documented on the ip6tables REJECT rule below), which
# would push a FORWARD-table-only copy behind it. Belt and suspenders like
# that rule: one copy in FORWARD (covers the common case, also runs ahead of
# DOCKER-USER/DOCKER-FORWARD), one copy inside ts-forward itself ahead of
# its own MARK/ACCEPT (survives tailscaled reasserting position 1). Neither
# copy is removed in wg0-down-extra.sh — same fail-closed philosophy as the
# qBittorrent switch below.
iptables -D FORWARD -m mark --mark 0x200 ! -o wg0 -j DROP 2>/dev/null || true
iptables -I FORWARD 1 -m mark --mark 0x200 ! -o wg0 -j DROP
wait_for_chain iptables ts-forward
iptables -D ts-forward -m mark --mark 0x200 ! -o wg0 -j DROP 2>/dev/null || true
iptables -I ts-forward 1 -m mark --mark 0x200 ! -o wg0 -j DROP

# Flush any conntrack entries still carrying the 0x200 connmark from before
# this run (e.g. a connection that started leaking out enp1s0 during the gap
# before this script re-ran). The DROP above already blocks such packets on
# their very next FORWARD pass — conntrack ESTABLISHED state doesn't skip
# per-packet routing/filtering — but this clears stale state so nothing
# lingers half-NATed against the wrong interface.
conntrack -D -m 0x200 2>/dev/null || true

# qBittorrent hard kill switch: packets from the qbittorrent bridge (172.27.0.0/24)
# may only leave via wg0. If wg0 is down the kernel drops them immediately, closing
# the 5-minute gap in the vpn-diskcheck.sh software kill switch.
iptables -D FORWARD -s 172.27.0.0/24 ! -o wg0 -j DROP 2>/dev/null || true
iptables -I FORWARD -s 172.27.0.0/24 ! -o wg0 -j DROP

# Bridge kill switches in DOCKER-USER (added 2026-11-01). dockerd re-inserts
# its DOCKER-USER/DOCKER-FORWARD jumps at the top of FORWARD when it starts,
# and DOCKER-FORWARD has a blanket "-i br-<net> -j ACCEPT" for every bridge,
# so a FORWARD-position copy can end up behind it until this script re-runs
# (docker.service's ExecStartPost fires before the bridges exist, see
# docker-override.conf). DOCKER-USER is always jumped to ahead of
# DOCKER-FORWARD and dockerd never flushes it, so a copy here keeps working
# across daemon restarts. -N so this also works at boot before dockerd has
# created the chain; dockerd adopts an existing DOCKER-USER rather than
# replacing it. Neither copy is removed on wg0 down (fail-closed).
#
# qBittorrent keeps its FORWARD copy above as well: ts-forward also sits ahead
# of DOCKER-USER and ACCEPTs anything "-o tailscale0", so a DOCKER-USER-only
# copy would let qBittorrent reach tailnet peers.
#
# Pi-hole bridge (172.25.0.0/24: pihole .2 + unbound .3). Since 2026-11-14
# Pi-hole's only upstream is unbound, which forwards over DoT (:853) to
# Cloudflare + Quad9 — this /24 rule is what kill-switches unbound too, so
# unbound must keep an IP inside it. That traffic is never marked 0x200 (the
# phone's query terminates at docker-proxy; Pi-hole opens a new flow), so the
# exit-node kill switch above doesn't cover it. Without this, losing wg0
# fails it over to the enp1s0 default route, MASQUERADEd to the home IP.
# NEW only: Pi-hole's replies to DNAT'd LAN clients go br-pihole -> enp1s0.
# 100.64.0.0/10 exempt: the ts.net forward to 100.100.100.100 leaves via
# tailscale0. LAN clients fall back to the router (DNS2) while wg0 is down;
# Tailscale clients fail closed.
iptables -N DOCKER-USER 2>/dev/null || true
iptables -D DOCKER-USER -s 172.27.0.0/24 ! -o wg0 -j DROP 2>/dev/null || true
iptables -I DOCKER-USER 1 -s 172.27.0.0/24 ! -o wg0 -j DROP
iptables -D DOCKER-USER -s 172.25.0.0/24 ! -d 100.64.0.0/10 ! -o wg0 -m conntrack --ctstate NEW -j DROP 2>/dev/null || true
iptables -I DOCKER-USER 1 -s 172.25.0.0/24 ! -d 100.64.0.0/10 ! -o wg0 -m conntrack --ctstate NEW -j DROP

# qBittorrent NAT-PMP inbound port forward (added 2026-07-05): ProtonVPN's NAT-PMP
# gateway (10.2.0.1) forwards a dynamically-assigned public port to whatever fixed
# "private port" qbt-natpmp-renew.sh requests (always 6881, matching qBittorrent's
# listen_port) — so traffic always arrives on wg0 at 6881 regardless of the current
# public port. Only qBittorrent's announce_port (told to trackers) needs to track
# the changing public port; this forwarding rule itself is static and never needs
# to be rebuilt on renewal. qBittorrent's container has no published host port, so
# it's reached here directly by its container IP on the qbittorrent bridge.
iptables -t nat -D PREROUTING -i wg0 -p tcp --dport 6881 -j DNAT --to-destination 172.27.0.2:6881 2>/dev/null || true
iptables -t nat -D PREROUTING -i wg0 -p udp --dport 6881 -j DNAT --to-destination 172.27.0.2:6881 2>/dev/null || true
iptables -t nat -I PREROUTING 1 -i wg0 -p tcp --dport 6881 -j DNAT --to-destination 172.27.0.2:6881
iptables -t nat -I PREROUTING 1 -i wg0 -p udp --dport 6881 -j DNAT --to-destination 172.27.0.2:6881
iptables -D FORWARD -i wg0 -o br-qbittorrent -d 172.27.0.2 -p tcp --dport 6881 -j ACCEPT 2>/dev/null || true
iptables -D FORWARD -i wg0 -o br-qbittorrent -d 172.27.0.2 -p udp --dport 6881 -j ACCEPT 2>/dev/null || true
iptables -I FORWARD -i wg0 -o br-qbittorrent -d 172.27.0.2 -p tcp --dport 6881 -j ACCEPT
iptables -I FORWARD -i wg0 -o br-qbittorrent -d 172.27.0.2 -p udp --dport 6881 -j ACCEPT

# Inbound default-deny on wg0 (added 2026-11-29). Unsolicited internet traffic
# on the ProtonVPN path is normally dropped by Proton's own NAT, which forwards
# only the NAT-PMP port (-> 6881 above). This removes the reliance on that:
# if Proton ever forwarded more, host listeners bound 0.0.0.0 (sshd 28901,
# 9797, ...) and Docker-published ports (DOCKER chain ACCEPTs any input iface)
# would otherwise be reachable from the internet. Skynet on the router never
# sees this path — it's inside the tunnel.
# Before adding, conntrack showed the ONLY wg0-originated flows were tcp/udp
# 6881. Everything else (exit node, unbound DoT, msmtp, apt, NAT-PMP replies,
# health pings) is initiated from our side and comes back ESTABLISHED.
#   INPUT: allow ESTABLISHED,RELATED (incl. ICMP errors/PMTU), drop the rest.
#     ts-input's own udp/41641 ACCEPT may sit ahead of this after tailscaled
#     reasserts position 1 — acceptable, that's Tailscale's authenticated WG.
#   FORWARD: chain WG0_IN_GUARD — NEW from wg0 may only reach qBittorrent
#     172.27.0.2:6881 (post-DNAT address). Jumped from FORWARD position 1
#     because the stateless "-i wg0 -o br-pihole/tailscale0 -j ACCEPT" rules
#     above sit ahead of DOCKER-USER: a forwarded :53 would DNAT to Pi-hole's
#     published port and be accepted there. Second jump from DOCKER-USER
#     survives dockerd re-inserting its jumps at the top of FORWARD (same
#     belt-and-suspenders reason as the kill switches above). tailscaled
#     re-taking position 1 is harmless: ts-forward only ACCEPTs
#     tailscale0-in or tailscale0-out, never wg0 -> host/bridge.
iptables -D INPUT -i wg0 -j DROP 2>/dev/null || true
iptables -D INPUT -i wg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
iptables -I INPUT 1 -i wg0 -j DROP
iptables -I INPUT 1 -i wg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
iptables -N WG0_IN_GUARD 2>/dev/null || true
iptables -F WG0_IN_GUARD
iptables -A WG0_IN_GUARD -d 172.27.0.2 -p tcp --dport 6881 -j RETURN
iptables -A WG0_IN_GUARD -d 172.27.0.2 -p udp --dport 6881 -j RETURN
iptables -A WG0_IN_GUARD -j DROP
iptables -D FORWARD -i wg0 -m conntrack --ctstate NEW -j WG0_IN_GUARD 2>/dev/null || true
iptables -I FORWARD 1 -i wg0 -m conntrack --ctstate NEW -j WG0_IN_GUARD
iptables -D DOCKER-USER -i wg0 -m conntrack --ctstate NEW -j WG0_IN_GUARD 2>/dev/null || true
iptables -I DOCKER-USER 1 -i wg0 -m conntrack --ctstate NEW -j WG0_IN_GUARD

# Fix UDP GRO forwarding for Tailscale exit node performance
ethtool -K enp1s0 rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true

# Redirect DNS from Tailscale clients to Pi-hole: carrier DNS (e.g. Telus 75.156.200.x)
# only responds to queries from their own subscriber IPs, not from ProtonVPN's IP.
# This also gives all Tailscale clients ad-blocking via Pi-hole.
#
# Bypass DNAT entirely rather than redirect-and-hairpin (fixed 2026-08-21, second
# time this exact bug class bit us — see history below). Tailscale clients query
# the server's own Tailscale IP (100.65.250.53:53, what Tailscale hands out as
# the tailnet's nameserver); RETURN here skips DNAT and lets the packet fall
# through to plain local delivery, handled by docker-proxy (bound 0.0.0.0:53)
# exactly like LAN queries to Pi-hole already are — no NAT trickery, no hairpin
# to get wrong. Trade-off: Pi-hole's query log shows these as 127.0.0.1 instead
# of the real client IP, so per-client attribution is lost for Tailscale-sourced
# devices (LAN queries already had this same limitation via docker-proxy, so
# nothing new there).
iptables -t nat -D PREROUTING -i tailscale0 -s 100.64.0.0/10 -p udp --dport 53 -j DNAT --to-destination 1.1.1.1 2>/dev/null || true
iptables -t nat -D PREROUTING -i tailscale0 -s 100.64.0.0/10 -p tcp --dport 53 -j DNAT --to-destination 1.1.1.1 2>/dev/null || true
iptables -t nat -D PREROUTING -i tailscale0 -s 100.64.0.0/10 -p udp --dport 53 -j DNAT --to-destination 172.25.0.2 2>/dev/null || true
iptables -t nat -D PREROUTING -i tailscale0 -s 100.64.0.0/10 -p tcp --dport 53 -j DNAT --to-destination 172.25.0.2 2>/dev/null || true
iptables -t nat -D PREROUTING -i tailscale0 -s 100.64.0.0/10 -p udp --dport 53 -j RETURN 2>/dev/null || true
iptables -t nat -D PREROUTING -i tailscale0 -s 100.64.0.0/10 -p tcp --dport 53 -j RETURN 2>/dev/null || true
iptables -t nat -I PREROUTING 1 -i tailscale0 -s 100.64.0.0/10 -p udp --dport 53 -j RETURN
iptables -t nat -I PREROUTING 2 -i tailscale0 -s 100.64.0.0/10 -p tcp --dport 53 -j RETURN

# Remove the 2026-08-20 hairpin-NAT MASQUERADE — no longer needed, the RETURN
# above bypasses the DNAT it was patching around.
iptables -t nat -D POSTROUTING -o br-pihole -d 172.25.0.2 -p udp --dport 53 -j MASQUERADE 2>/dev/null || true
iptables -t nat -D POSTROUTING -o br-pihole -d 172.25.0.2 -p tcp --dport 53 -j MASQUERADE 2>/dev/null || true

# History, in case this regresses a third time: the 2026-08-20 fix (DNAT to
# 172.25.0.2 + a POSTROUTING MASQUERADE hairpin, so Pi-hole's reply lands on
# the host at 172.25.0.1 and the host's own conntrack entry un-NATs it back to
# the real client) looked correct and was believed fixed, but was found broken
# again by 2026-08-21 — conntrack never actually correlated Pi-hole's reply
# back to the original connection (confirmed via packet capture: the reply
# left the container correctly addressed, but never reappeared on tailscale0;
# `conntrack -L` showed the flow permanently unreplied). *Why* the hairpin
# correlation fails was never fully isolated despite deep live tracing (ruled
# out: conntrack table exhaustion, NOTRACK rules, an iptables-legacy/nftables
# split, a simple rule-ordering collision with Docker's own equivalent DNAT in
# its DOCKER chain). Bypassing DNAT/hairpin entirely, rather than getting the
# hairpin right, is the fix that actually held — don't reintroduce the
# DNAT+MASQUERADE approach without a much more solid understanding of why
# hairpin correlation fails here specifically.

# MSS clamping for exit node TCP: prevents large packet drops through the
# tailscale0 (MTU 1280) <-> wg0 (MTU 1420) path
iptables -t mangle -D FORWARD -i tailscale0 -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
iptables -t mangle -D FORWARD -i wg0 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
iptables -t mangle -I FORWARD 1 -i tailscale0 -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
iptables -t mangle -I FORWARD 2 -i wg0 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

# REJECT IPv6 exit node forwarding (no IPv6 path through ProtonVPN wg0).
# Must fire before tailscale's ts-forward chain ACCEPTs the traffic.
# Added to BOTH FORWARD (position 1) and inside ts-forward (position 1): tailscale up
# re-inserts ts-forward at FORWARD pos 1 pushing our rule to pos 2, but the
# ts-forward insertion survives that race.
ip6tables -D FORWARD -i tailscale0 ! -o tailscale0 -j REJECT 2>/dev/null || true
ip6tables -I FORWARD 1 -i tailscale0 ! -o tailscale0 -j REJECT
wait_for_chain ip6tables ts-forward
ip6tables -D ts-forward -i tailscale0 ! -o tailscale0 -j REJECT 2>/dev/null || true
ip6tables -I ts-forward 1 -i tailscale0 ! -o tailscale0 -j REJECT

# INTENTIONAL: block server from initiating direct WireGuard to external peers.
#
# Android Tailscale bug: when the phone uses this server as an exit node over a
# direct WireGuard connection, it fails to add a bypass route for the server's
# direct endpoint (99.241.47.35) outside the exit-node tunnel. All traffic —
# including the WireGuard keepalives themselves — gets routed through the exit-node
# tunnel, creating a routing loop that kills the phone's internet.
#
# The fix has two parts (both required):
#   1. Router: NAT-PMP disabled + static port forward for 41641 removed — phone
#      cannot initiate direct connections inbound to the server.
#   2. This rule: server cannot hole-punch a direct path outbound to the phone,
#      which would otherwise re-establish direct even without a port forward.
#
# LAN peers (mini, laptop, desktop) are unaffected — they reach the server via
# its LAN IP (192.168.50.34) directly, not through enp1s0 NAT. DERP relay uses
# TCP, not UDP 41641. Do NOT remove this rule or restore the router port forward
# without first verifying the Android bug is fixed in the installed Tailscale version.
#
# 2026-11-18: this block is IPv4-only, and it stays that way. Direct IPv6 to the
# phone IS allowed now (ipv6-tailscale-sync.sh), and the Android loop did NOT
# reproduce over it (Pixel 10 Pro Fold on Telus 5G, exit node on, server tailscale
# 1.104.7; 33 Mbps direct vs 16 relayed). If the phone ever loses internet only
# while it's direct over v6 with the exit node on, the bug is back: stop
# ipv6-tailscale-sync.timer and remove the server's global v6 address.
iptables -D OUTPUT -o enp1s0 -p udp --sport 41641 ! -d 192.168.50.0/24 -j DROP 2>/dev/null || true
iptables -I OUTPUT -o enp1s0 -p udp --sport 41641 ! -d 192.168.50.0/24 -j DROP
