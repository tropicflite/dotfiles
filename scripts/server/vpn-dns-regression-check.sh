#!/bin/bash
# Regression check for the VPN/Tailscale-exit-node/DNS routing stack.
#
# This is NOT a liveness monitor (that's wg-watchdog.sh + vpn-diskcheck.sh —
# they answer "is the tunnel up right now?"). This answers a different
# question: "do all the specific fixes this stack has needed since 2026-07
# still hold?" Every check below encodes one incident from that history —
# a kill switch, a routing rule, or a DNS bypass that was fixed once,
# because state that looks fine in isolation (tunnel up, handshake fresh)
# can still be missing the one rule that made a past incident possible again.
#
# Deliberately read-only: inspects live iptables/ip state and, for two
# checks, config source files — never modifies anything. Safe to run
# on demand after touching wg0-up-extra.sh, wg-switch.sh, wg-watchdog.sh,
# or any Pi-hole/Tailscale config, in addition to its own timer.
#
# Usage: vpn-dns-regression-check.sh [-v|--report]
#   -v, --report   Print the full PASS/FAIL table (also auto-shown on a tty).
#   (no args)      Run silently except for alerting; exit 1 if anything failed.
#
# Deploy: symlinked to /usr/local/bin/vpn-dns-regression-check.sh (dotfiles.map).
# Runs via vpn-dns-regression-check.timer every 10 min, as root (no User= in
# the .service, matching wg-watchdog.service) — reading iptables/ip6tables
# state needs root. Re-execs itself under sudo for ad-hoc matt/~/bin use.

if [[ $EUID -ne 0 ]]; then
    exec sudo -E "$0" "$@"
fi

set -uo pipefail

WG_CONF="/etc/wireguard/wg0.conf"
WG_UP_EXTRA="/home/matt/dotfiles/scripts/server/wg0-up-extra.sh"
WG_WATCHDOG_SRC="/usr/local/bin/wg-watchdog.sh"
VPN_DISKCHECK_SRC="/home/matt/dotfiles/scripts/server/vpn-diskcheck.sh"
PROFILES_DIR="/etc/wireguard/profiles"
LAN_GW="192.168.50.1"
# Server's own LAN address, derived rather than hardcoded — the SMTP-bypass
# check below asserts on the source address the kernel picks, and a stale
# hardcoded value would make that check fail for the wrong reason.
LAN_IP=$(ip -4 -o addr show enp1s0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
[[ -z "$LAN_IP" ]] && LAN_IP="192.168.50.34"
STATE_DIR="/var/tmp/vpn-dns-regression-check"
FAILING_FILE="$STATE_DIR/failing_checks"
LAST_ALERT_FILE="$STATE_DIR/last_alert_time"
LOCK_FILE="$STATE_DIR/lock"
# Real newline for building alert bodies. Plain "\n" inside a double-quoted
# bash string is never interpreted (that's zsh's/echo -e's job, not bash's) —
# found 2026-08-31 via code review, confirmed against an alert already sent:
# the body was literal backslash-n text end to end, not line breaks.
NL=$'\n'
ALERT_REPEAT_SECS=3600   # re-alert on an unresolved failure at most hourly
LOG_TAG="vpn-dns-regression-check"

mkdir -p "$STATE_DIR"

REPORT=0
[[ "${1:-}" == "-v" || "${1:-}" == "--report" ]] && REPORT=1
[[ -t 1 ]] && REPORT=1

PROTON_ENDPOINT=$(grep -m1 '^Endpoint' "$WG_CONF" 2>/dev/null | sed -E 's/^Endpoint\s*=\s*([^:]+):.*/\1/')
TS_IP=$(tailscale ip -4 2>/dev/null | head -1)
[[ -z "$TS_IP" ]] && TS_IP="100.65.250.53"   # fallback: known tailnet IP (see CLAUDE.md)

declare -A DETAIL
declare -A LABEL
CHECKS=()

add_check() { CHECKS+=("$1"); LABEL["$1"]="$2"; }

add_check exitnode_ks_forward   "Exit-node kill switch (FORWARD)"
add_check exitnode_ks_tsforward "Exit-node kill switch (inside ts-forward)"
add_check qbt_ks_forward        "qBittorrent kill switch (FORWARD)"
add_check qbt_ks_dockeruser     "qBittorrent kill switch (DOCKER-USER)"
add_check pihole_ks_dockeruser  "Pi-hole upstream kill switch (DOCKER-USER)"
add_check pihole_upstream_unbound "Pi-hole's only upstream is the unbound DoT forwarder (172.25.0.3#53)"
add_check unbound_in_ks_subnet  "unbound container running at 172.25.0.3 (inside the kill-switched /24)"
add_check unbound_tls_only      "unbound.conf: TLS-only forwarders, no recursion fallback"
add_check pihole_dot_e2e        "DoT upstream answers end-to-end (uncached name via unbound)"
add_check pihole_no_plain_upstream "no plaintext :53 flows from the Pi-hole bridge to the internet"
add_check dockeruser_order      "DOCKER-USER evaluated before DOCKER-FORWARD / any br-pihole ACCEPT"
add_check ts_exit_mark_wired    "TS_EXIT_MARK chain wired from mangle PREROUTING"
add_check ts_exit_mark_exempt   "TS_EXIT_MARK exempts Tailscale mesh/LAN traffic (not just exit-node)"
add_check fwmark_ip_rule        "fwmark 0x200 -> table 200 ip rule"
add_check table200_default      "table 200 default route via wg0"
add_check table200_pihole       "table 200 route to Pi-hole (br-pihole)"
add_check table200_endpoint_pin "table 200 ProtonVPN endpoint pinned via LAN"
add_check maintable_endpoint_pin "main table ProtonVPN endpoint pinned via LAN (no routing loop)"
add_check maintable_default_wg0 "main table default route resolves via wg0"
add_check no_source_based_rule  "no source-based ip rule for 100.64.0.0/10 (known danger)"
add_check no_table201_leftover  "no leftover table-201 detour (2026-08-20, reverted 08-21)"
add_check dns_bypass_return     "Tailscale DNS RETURN-bypass rules present"
add_check dns_no_hairpin        "no DNAT/hairpin DNS rules (regressed once already)"
add_check dns_functional        "DNS actually resolves via server's Tailscale IP"
add_check dns_dockerproxy_path  "DNS resolves via 127.0.0.1 -> docker-proxy (the 172.25.0.1 path exit-node/Tailscale clients use)"
add_check pihole_ratelimit_raised "Pi-hole rate limit raised (>=20000/60s; 172.25.0.1 aggregates all Tailscale DNS)"
add_check ipv6_reject_forward   "IPv6 exit-node REJECT (FORWARD)"
add_check ipv6_reject_tsforward "IPv6 exit-node REJECT (inside ts-forward)"
add_check natpmp_outbound_block "Direct-WireGuard-outbound block (Android exit-node bug)"
add_check mss_clamp             "MSS clamping for tailscale0<->wg0"
add_check wg_switch_present     "wg-switch.sh present and executable"
add_check wg_profile_resolvable "wg0.conf's active profile identifiable (primary/failover)"
add_check watchdog_latch_fix    "wg-watchdog.sh: auto-failover latch-clear fix (2026-08-18) present"
add_check mainroute_in_postup   "wg0-up-extra.sh: main-table route restore (2026-07-02 fix) present"
add_check diskcheck_tmp_dedup   "vpn-diskcheck.sh: dedup flags in /tmp, not /run/user (2026-07-02/03 fix)"
add_check smtp_bypass_rule      "SMTP bypass: ip rule (tcp dport 587 -> table 202)"
add_check smtp_bypass_route     "SMTP bypass: table 202 default via LAN gateway"
add_check smtp_bypass_resolves  "SMTP bypass: port-587 route resolves out enp1s0 with the LAN source IP"
add_check smtp_bypass_in_postup "wg0-up-extra.sh: SMTP bypass (2026-09-23 fix) present in source"
add_check ts_bypass_rules       "Tailscale bypass: fwmark 0x80000 rules (main suppress_prefixlength 0 + table 202)"
add_check ts_bypass_resolves    "Tailscale bypass: 0x80000-marked internet route resolves out enp1s0 with the LAN source IP"
add_check ts_bypass_lan_intact  "Tailscale bypass: 0x80000-marked LAN route still on-link (not via gateway)"
add_check ts_bypass_in_postup   "wg0-up-extra.sh: Tailscale bypass (2026-11-03) present in source"
add_check v6_egress_guard       "IPv6: enp1s0 egress guard (V6TS-OUT: only tailscaled-marked traffic leaves)"
add_check v6_ingress_guard      "IPv6: enp1s0 ingress guard (V6TS-IN: only established/ICMPv6/link-local/UDP 41641)"
add_check v6_no_main_default    "IPv6: no default route in the main table (only table 202, mark 0x80000)"
add_check v6_accept_ra_off      "IPv6: accept_ra=0 on enp1s0 (a stray RA would plant a main-table default)"

# ── Individual checks ─────────────────────────────────────────────────────

check_exitnode_ks_forward() {
    iptables -C FORWARD -m mark --mark 0x200 ! -o wg0 -j DROP 2>/dev/null
}

check_exitnode_ks_tsforward() {
    iptables -C ts-forward -m mark --mark 0x200 ! -o wg0 -j DROP 2>/dev/null
}

check_qbt_ks_forward() {
    iptables -C FORWARD -s 172.27.0.0/24 ! -o wg0 -j DROP 2>/dev/null
}

check_qbt_ks_dockeruser() {
    iptables -C DOCKER-USER -s 172.27.0.0/24 ! -o wg0 -j DROP 2>/dev/null
}

check_pihole_ks_dockeruser() {
    iptables -C DOCKER-USER -s 172.25.0.0/24 ! -d 100.64.0.0/10 ! -o wg0 -m conntrack --ctstate NEW -j DROP 2>/dev/null
}

# DoT upstream (2026-11-14): Pi-hole -> unbound (172.25.0.3) -> DoT :853 to
# Cloudflare + Quad9 via wg0. Five checks, because each covers a different
# way of silently sliding back to plaintext: Pi-hole config (UI/env drift),
# container placement (an IP outside 172.25.0.0/24 escapes the DOCKER-USER
# kill switch and the -o wg0 MASQUERADE), unbound's own config (a dropped
# forward-tls-upstream or forward-first: yes falls back to plaintext
# recursion), real reachability, and — the backstop that doesn't care which
# config caused it — live conntrack for any plaintext flow off the bridge.
UNBOUND_CONF="/home/matt/docker/pihole/unbound/unbound.conf"
UNBOUND_IP="172.25.0.3"

check_pihole_upstream_unbound() {
    local out; out=$(docker exec pihole pihole-FTL --config dns.upstreams 2>/dev/null)
    [[ "$(tr -d '[:space:]' <<<"$out")" == "[${UNBOUND_IP}#53]" ]]
}

check_unbound_in_ks_subnet() {
    local out
    out=$(docker inspect unbound --format '{{.State.Running}} {{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' 2>/dev/null)
    [[ "$out" == "true ${UNBOUND_IP} " ]]
}

check_unbound_tls_only() {
    [[ -f "$UNBOUND_CONF" ]] || return 1
    local conf; conf=$(grep -vE '^\s*(#|$)' "$UNBOUND_CONF")
    grep -qE '^\s*forward-tls-upstream:\s*yes' <<<"$conf" || return 1
    grep -qE '^\s*forward-first:\s*no' <<<"$conf" || return 1
    grep -qE '^\s*forward-addr:' <<<"$conf" || return 1
    # Every forward-addr must be @853 with a TLS auth name (#host).
    ! grep -E '^\s*forward-addr:' <<<"$conf" | grep -qvE '@853#[A-Za-z0-9.-]+\s*$'
}

# Uncached random name, so serve-expired can't answer from cache: a real
# upstream round trip. NXDOMAIN counts as success (upstream answered);
# SERVFAIL/timeout = no working DoT path. Uses BIND dig on the host (the
# container's "dig" is ldns drill with different syntax).
check_pihole_dot_e2e() {
    command -v dig >/dev/null 2>&1 || return 0
    local out; out=$(dig +time=5 +tries=2 "@${UNBOUND_IP}" "regcheck-${RANDOM}${RANDOM}.example.com" 2>/dev/null)
    grep -qE 'status: (NOERROR|NXDOMAIN)' <<<"$out"
}

# Any :53 flow from the Pi-hole bridge to somewhere other than the bridge
# itself or the ts.net forward (100.100.100.100 via tailscale0) means a
# plaintext upstream crept back in — whatever the configs above say.
check_pihole_no_plain_upstream() {
    local out
    out=$(conntrack -L -s 172.25.0.0/24 2>/dev/null)
    ! awk '{ s=""; d=""; dp="";
             for (i=1;i<=NF;i++) {
               if ($i ~ /^dst=/ && d=="")   d=substr($i,5);
               if ($i ~ /^dport=/ && dp=="") dp=substr($i,7);
             }
             if (dp=="53" && d !~ /^172\.25\.0\./ && d != "100.100.100.100") print }' <<<"$out" | grep -q .
}

# Added 2026-11-01: the DOCKER-USER kill switches only work if FORWARD reaches
# DOCKER-USER before DOCKER-FORWARD's blanket "-i br-pihole -j ACCEPT", and no
# earlier FORWARD rule ACCEPTs br-pihole traffic leaving anywhere but wg0.
check_dockeruser_order() {
    local rules u f
    rules=$(iptables -S FORWARD 2>/dev/null)
    u=$(grep -n -m1 -- '-j DOCKER-USER$' <<<"$rules" | cut -d: -f1)
    f=$(grep -n -m1 -- '-j DOCKER-FORWARD$' <<<"$rules" | cut -d: -f1)
    [[ -n "$u" && -n "$f" ]] && (( u < f )) || return 1
    ! head -n "$u" <<<"$rules" | grep -- '-i br-pihole' | grep -v -- '-o wg0' | grep -q -- '-j ACCEPT'
}

check_ts_exit_mark_wired() {
    iptables -t mangle -C PREROUTING -i tailscale0 -j TS_EXIT_MARK 2>/dev/null
}

# Added 2026-08-31 (code review finding): check_ts_exit_mark_wired only
# proved the chain is reached, not that its own contents are still correct.
# Without these three RETURN lines, TS_EXIT_MARK would mark and force into
# table 200 (via wg0) EVERY packet arriving on tailscale0 -- including
# Tailscale mesh/peer traffic and the server's own replies, not just
# exit-node traffic -- breaking normal Tailscale connectivity while every
# other check here (fwmark_ip_rule, table200_default, etc.) still reports
# PASS, since the mark and the routing table both still exist and work.
check_ts_exit_mark_exempt() {
    iptables -t mangle -C TS_EXIT_MARK -d 100.64.0.0/10 -j RETURN 2>/dev/null && \
    iptables -t mangle -C TS_EXIT_MARK -d 192.168.50.0/24 -j RETURN 2>/dev/null && \
    iptables -t mangle -C TS_EXIT_MARK -d 10.0.0.0/24 -j RETURN 2>/dev/null
}

# NOTE: every check that greps command output does so via a captured
# variable + here-string ( grep ... <<<"$out" ), never `cmd | grep -q`.
# Under this script's `set -o pipefail`, `cmd | grep -q PATTERN` is a race:
# grep -q exits the instant it matches, closing the pipe while `cmd` (ip,
# iptables, dig) may still be writing -> cmd dies with SIGPIPE (141) ->
# pipefail propagates 141 as the pipeline's status -> the check reports
# FAIL even though the pattern WAS present. Measured ~10% hit rate under
# load; `table200_default` flaked most (its match is line 1 of 3 -> widest
# window with `ip` still writing). Found 2026-09-10 after a spurious
# `table200_default` FAIL with the live route table provably intact
# (route-monitor logged zero table-200 changes in the preceding 6 days).
# A here-string's producer is bash itself and is not part of a pipeline,
# so pipefail never sees a SIGPIPE from it. The must-NOT-match checks
# (no_source_based_rule, no_table201_leftover) were the worse hazard: a
# SIGPIPE there flips a real regression into a false PASS.

check_fwmark_ip_rule() {
    local out; out=$(ip rule show)
    grep -q "fwmark 0x200 lookup 200" <<<"$out"
}

check_table200_default() {
    local out; out=$(ip route show table 200 2>/dev/null)
    grep -q "^default dev wg0" <<<"$out"
}

check_table200_pihole() {
    local out; out=$(ip route show table 200 2>/dev/null)
    grep -q "172\.25\.0\.0/24 dev br-pihole" <<<"$out"
}

check_table200_endpoint_pin() {
    [[ -n "$PROTON_ENDPOINT" ]] || return 1
    local out; out=$(ip route show table 200 2>/dev/null)
    grep -q "^${PROTON_ENDPOINT} via ${LAN_GW}" <<<"$out"
}

check_maintable_endpoint_pin() {
    [[ -n "$PROTON_ENDPOINT" ]] || return 1
    local out; out=$(ip route show table main 2>/dev/null)
    grep -q "^${PROTON_ENDPOINT} via" <<<"$out"
}

check_maintable_default_wg0() {
    local out; out=$(ip route get 1.1.1.1 2>/dev/null)
    grep -q "dev wg0" <<<"${out%%$'\n'*}"
}

check_no_source_based_rule() {
    local out; out=$(ip rule show)
    ! grep -q "from 100\.64\.0\.0/10" <<<"$out"
}

check_no_table201_leftover() {
    local out; out=$(ip rule show)
    ! grep -q "lookup 201" <<<"$out" && [[ -z "$(ip route show table 201 2>/dev/null)" ]]
}

check_dns_bypass_return() {
    iptables -t nat -C PREROUTING -i tailscale0 -s 100.64.0.0/10 -p udp --dport 53 -j RETURN 2>/dev/null && \
    iptables -t nat -C PREROUTING -i tailscale0 -s 100.64.0.0/10 -p tcp --dport 53 -j RETURN 2>/dev/null
}

check_dns_no_hairpin() {
    ! iptables -t nat -C PREROUTING -i tailscale0 -s 100.64.0.0/10 -p udp --dport 53 -j DNAT --to-destination 172.25.0.2 2>/dev/null && \
    ! iptables -t nat -C PREROUTING -i tailscale0 -s 100.64.0.0/10 -p tcp --dport 53 -j DNAT --to-destination 172.25.0.2 2>/dev/null && \
    ! iptables -t nat -C PREROUTING -i tailscale0 -s 100.64.0.0/10 -p udp --dport 53 -j DNAT --to-destination 1.1.1.1 2>/dev/null && \
    ! iptables -t nat -C PREROUTING -i tailscale0 -s 100.64.0.0/10 -p tcp --dport 53 -j DNAT --to-destination 1.1.1.1 2>/dev/null && \
    ! iptables -t nat -C POSTROUTING -o br-pihole -d 172.25.0.2 -p udp --dport 53 -j MASQUERADE 2>/dev/null && \
    ! iptables -t nat -C POSTROUTING -o br-pihole -d 172.25.0.2 -p tcp --dport 53 -j MASQUERADE 2>/dev/null
}

check_dns_functional() {
    command -v dig >/dev/null 2>&1 || return 0   # dig missing: can't test, don't fail the whole suite over tooling
    local out; out=$(dig +time=3 +tries=1 "@${TS_IP}" example.com +short 2>/dev/null)
    grep -qE '^[0-9]' <<<"$out"
}

# Added 2026-11-30: dns_functional digs the TS IP from the host, which is
# DNAT'd in OUTPUT and reaches Pi-hole with a non-172.25.0.1 source -- so it
# PASSED while Pi-hole was rate-limiting 172.25.0.1 and REFUSING every
# Tailscale/exit-node query. 127.0.0.1 goes through docker-proxy, i.e. the
# same 172.25.0.1 identity the server's tailscaled uses when resolving for
# exit-node clients. Any non-NOERROR/NXDOMAIN status (REFUSED, SERVFAIL,
# timeout) fails.
check_dns_dockerproxy_path() {
    command -v dig >/dev/null 2>&1 || return 0
    local out; out=$(dig +time=3 +tries=1 @127.0.0.1 example.com 2>/dev/null)
    grep -qE 'status: (NOERROR|NXDOMAIN)' <<<"$out"
}

check_pihole_ratelimit_raised() {
    local n; n=$(docker exec pihole pihole-FTL --config dns.rateLimit.count 2>/dev/null | tr -dc '0-9')
    [[ -n "$n" ]] && (( n == 0 || n >= 20000 ))
}

check_ipv6_reject_forward() {
    ip6tables -C FORWARD -i tailscale0 ! -o tailscale0 -j REJECT 2>/dev/null
}

check_ipv6_reject_tsforward() {
    ip6tables -C ts-forward -i tailscale0 ! -o tailscale0 -j REJECT 2>/dev/null
}

check_natpmp_outbound_block() {
    iptables -C OUTPUT -o enp1s0 -p udp --sport 41641 ! -d 192.168.50.0/24 -j DROP 2>/dev/null
}

check_mss_clamp() {
    iptables -t mangle -C FORWARD -i tailscale0 -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null && \
    iptables -t mangle -C FORWARD -i wg0 -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
}

check_wg_switch_present() {
    [[ -x /usr/local/bin/wg-switch.sh ]]
}

check_wg_profile_resolvable() {
    local live_pubkey
    live_pubkey=$(grep -m1 '^PublicKey' "$WG_CONF" 2>/dev/null)
    [[ -n "$live_pubkey" ]] || return 1
    if [[ -f "$PROFILES_DIR/wg0-primary.conf" ]] && grep -qF "$live_pubkey" "$PROFILES_DIR/wg0-primary.conf" 2>/dev/null; then
        return 0
    elif [[ -f "$PROFILES_DIR/wg0-failover.conf" ]] && grep -qF "$live_pubkey" "$PROFILES_DIR/wg0-failover.conf" 2>/dev/null; then
        return 0
    fi
    return 1
}

check_watchdog_latch_fix() {
    [[ -f "$WG_WATCHDOG_SRC" ]] && grep -q "auto-failover latch cleared" "$WG_WATCHDOG_SRC" 2>/dev/null
}

check_mainroute_in_postup() {
    [[ -f "$WG_UP_EXTRA" ]] && grep -q "ip route replace 0.0.0.0/0 dev wg0" "$WG_UP_EXTRA" 2>/dev/null
}

check_diskcheck_tmp_dedup() {
    [[ -f "$VPN_DISKCHECK_SRC" ]] && grep -q 'RUNTIME_DIR="/tmp"' "$VPN_DISKCHECK_SRC" 2>/dev/null && \
    ! grep -q 'RUNTIME_DIR="/run/user' "$VPN_DISKCHECK_SRC" 2>/dev/null
}

check_smtp_bypass_rule() {
    local out; out=$(ip rule show)
    grep -qE "ipproto tcp dport 587 lookup 202" <<<"$out"
}

check_smtp_bypass_route() {
    local out; out=$(ip route show table 202 2>/dev/null)
    grep -q "^default via ${LAN_GW}" <<<"$out"
}

# The functional one. Asserts BOTH halves of the 2026-09-23 fix: that port-587
# traffic leaves via enp1s0, and that it carries the LAN source address. The
# source half is not redundant — the first attempt at this bypass (mangle
# OUTPUT MARK + fwmark rule) satisfied the interface half while still emitting
# source 10.2.0.2, a martian that upstream silently dropped. A check that only
# looked at the interface would have passed on a bypass that did not work.
check_smtp_bypass_resolves() {
    local out; out=$(ip route get 1.1.1.1 ipproto tcp dport 587 2>/dev/null)
    grep -q "dev enp1s0" <<<"$out" && grep -q "src ${LAN_IP}" <<<"$out"
}

check_smtp_bypass_in_postup() {
    [[ -f "$WG_UP_EXTRA" ]] && grep -q "ipproto tcp dport 587 lookup 202" "$WG_UP_EXTRA" 2>/dev/null
}

# Tailscale bypass (2026-11-03): tailscaled's own SO_MARK 0x80000 sockets
# egress via the ISP so its control long-poll / DERP / peer UDP don't ride wg0.
check_ts_bypass_rules() {
    local out; out=$(ip rule show)
    grep -q "^102:.*fwmark 0x80000/0xff0000 lookup main suppress_prefixlength 0" <<<"$out" && \
    grep -q "^103:.*fwmark 0x80000/0xff0000 lookup 202" <<<"$out"
}

check_ts_bypass_resolves() {
    local out; out=$(ip route get 1.1.1.1 mark 0x80000 2>/dev/null)
    grep -q "dev enp1s0" <<<"$out" && grep -q "src ${LAN_IP}" <<<"$out"
}

check_ts_bypass_lan_intact() {
    local out; out=$(ip route get "${LAN_GW%.*}.90" mark 0x80000 2>/dev/null)
    grep -q "dev enp1s0" <<<"$out" && ! grep -q " via " <<<"$out"
}

check_ts_bypass_in_postup() {
    [[ -f "$WG_UP_EXTRA" ]] && grep -q "fwmark 0x80000/0xff0000 lookup 202" "$WG_UP_EXTRA" 2>/dev/null
}

check_v6_egress_guard() {
    ip6tables -C OUTPUT -o enp1s0 -j V6TS-OUT 2>/dev/null && \
    ip6tables -S V6TS-OUT 2>/dev/null | tail -1 | grep -q -- "-j REJECT" && \
    ip6tables -S V6TS-OUT 2>/dev/null | grep -q -- "--mark 0x80000/0xff0000 -j ACCEPT"
}

check_v6_ingress_guard() {
    ip6tables -C INPUT -i enp1s0 -j V6TS-IN 2>/dev/null && \
    ip6tables -S V6TS-IN 2>/dev/null | tail -1 | grep -q -- "-j DROP"
}

check_v6_no_main_default() {
    [[ -z "$(ip -6 route show default 2>/dev/null)" ]]
}

check_v6_accept_ra_off() {
    [[ "$(cat /proc/sys/net/ipv6/conf/enp1s0/accept_ra 2>/dev/null)" == "0" ]]
}

# ── Failure detail messages (only consulted when a check fails) ───────────

detail_for() {
    case "$1" in
        exitnode_ks_forward)   echo "Missing: iptables -I FORWARD 1 -m mark --mark 0x200 ! -o wg0 -j DROP -- exit-node traffic would leak out the real ISP interface if wg0 disappears." ;;
        exitnode_ks_tsforward) echo "Missing: iptables -I ts-forward 1 -m mark --mark 0x200 ! -o wg0 -j DROP -- ts-forward's own MARK/ACCEPT (0x40000) terminates traversal before the FORWARD-chain copy is ever reached, so THIS copy is the one that actually matters whenever a packet's input interface is tailscale0. A 'tailscale down; tailscale up' (wg-watchdog's coordination-restart path included) recreates ts-forward from scratch and wipes this; only a wg0-triggered PostUp (wg0-up-extra.sh) re-inserts it." ;;
        qbt_ks_forward)        echo "Missing: iptables -I FORWARD -s 172.27.0.0/24 ! -o wg0 -j DROP -- qBittorrent traffic could leak if wg0 is down." ;;
        qbt_ks_dockeruser)     echo "Missing: iptables -I DOCKER-USER 1 -s 172.27.0.0/24 ! -o wg0 -j DROP -- the FORWARD copy can be shadowed by DOCKER-FORWARD's blanket bridge ACCEPT after a dockerd restart; this copy is the one that survives it. Re-run wg0-up-extra.sh." ;;
        pihole_ks_dockeruser)  echo "Missing: iptables -I DOCKER-USER 1 -s 172.25.0.0/24 ! -d 100.64.0.0/10 ! -o wg0 -m conntrack --ctstate NEW -j DROP -- Pi-hole/unbound's upstream (DoT to Cloudflare/Quad9) is not marked 0x200, so if wg0 disappears it fails over to enp1s0 and the household's DNS leaves from the home IP. Re-run wg0-up-extra.sh." ;;
        pihole_upstream_unbound) echo "Pi-hole's dns.upstreams is no longer exactly [${UNBOUND_IP}#53] -- a plaintext upstream may be back (e.g. added in the web UI, or FTLCONF_dns_upstreams dropped from ~/docker/pihole/docker-compose.yml). Check: docker exec pihole pihole-FTL --config dns.upstreams" ;;
        unbound_in_ks_subnet)  echo "The unbound container is not running, or not at ${UNBOUND_IP}. If stopped, ALL household DNS is down (fail-closed by design) -- docker compose -f ~/docker/pihole/docker-compose.yml up -d unbound. If it's on a different IP outside 172.25.0.0/24, it escapes the DOCKER-USER kill switch and the -o wg0 MASQUERADE." ;;
        unbound_tls_only)      echo "${UNBOUND_CONF} lost forward-tls-upstream: yes / forward-first: no, or has a forward-addr without @853#<tls-name> -- unbound may be resolving in plaintext (forward-first: yes falls back to plain recursion to the roots)." ;;
        pihole_dot_e2e)        echo "An uncached query to unbound (${UNBOUND_IP}) got SERVFAIL or no answer -- no working DoT path to Cloudflare/Quad9. Cached names still answer (serve-expired, up to 1h), so the household may not notice yet. Check: wg0 up? docker logs unbound; port 853 reachable through the tunnel?" ;;
        pihole_no_plain_upstream) echo "conntrack shows a plaintext port-53 flow from 172.25.0.0/24 to a non-bridge, non-ts.net destination -- something on the Pi-hole bridge is querying an upstream unencrypted. Inspect: conntrack -L -s 172.25.0.0/24 | grep 'dport=53'" ;;
        dockeruser_order)      echo "FORWARD no longer reaches DOCKER-USER before DOCKER-FORWARD, or an earlier FORWARD rule ACCEPTs br-pihole traffic not leaving via wg0 -- the DOCKER-USER kill switches are shadowed. Inspect: iptables -S FORWARD" ;;
        ts_exit_mark_wired)    echo "mangle PREROUTING is not jumping tailscale0 traffic into TS_EXIT_MARK -- exit-node traffic won't get marked 0x200 at all, silently defeating the whole policy-routing setup." ;;
        ts_exit_mark_exempt)   echo "TS_EXIT_MARK is missing one or more of its RETURN exemptions (100.64.0.0/10, 192.168.50.0/24, 10.0.0.0/24). Without them, ALL tailscale0-origin traffic gets marked 0x200 and forced via wg0 -- not just exit-node traffic -- breaking Tailscale mesh/peer connectivity and the server's own replies to peers." ;;
        fwmark_ip_rule)        echo "ip rule 'fwmark 0x200 lookup 200' is missing -- marked packets fall through to the main table instead of being forced via wg0." ;;
        table200_default)      echo "table 200 has no 'default dev wg0' route -- exit-node traffic marked 0x200 has nowhere to go." ;;
        table200_pihole)       echo "table 200 has no route to 172.25.0.0/24 dev br-pihole -- DNS queries from Tailscale clients (marked 0x200 before the Pi-hole DNAT/RETURN rule sees them) would try to exit via wg0 instead of reaching Pi-hole." ;;
        table200_endpoint_pin) echo "table 200 has no LAN-gateway pin for the ProtonVPN endpoint (${PROTON_ENDPOINT:-<unresolved>}) -- risk of a routing loop for the tunnel's own packets." ;;
        maintable_endpoint_pin) echo "main table has no LAN-gateway pin for the ProtonVPN endpoint (${PROTON_ENDPOINT:-<unresolved>}) -- same routing-loop risk in the main table." ;;
        maintable_default_wg0) echo "Main-table default route does not resolve via wg0 (2026-07-02 incident: tunnel green, but host/bridge traffic silently egressing via the ISP with qBittorrent kill-switch-dead behind it). Fix: sudo ip route replace 0.0.0.0/0 dev wg0 metric 100" ;;
        no_source_based_rule)  echo "DANGER: a source-based ip rule for 100.64.0.0/10 exists. This breaks replies to every Tailscale peer, including the server's own IP (100.65.250.53) which is in that range. Never use source-based routing here -- see feedback_tailscale_routing memory. Remove it: ip rule del from 100.64.0.0/10 ..." ;;
        no_table201_leftover)  echo "The reverted 2026-08-20 ISP-direct detour (table 201) is back -- Pi-hole's own upstream DNS would bypass ProtonVPN again, contradicting Matt's 2026-08-21 explicit privacy-over-reliability call." ;;
        dns_bypass_return)     echo "The nat PREROUTING RETURN rules for Tailscale-client DNS (port 53 -> server's own Tailscale IP) are missing -- Tailscale clients' DNS queries won't reach Pi-hole via local delivery." ;;
        dns_no_hairpin)        echo "A DNAT-to-Pi-hole or hairpin-MASQUERADE DNS rule is present again. This exact approach was tried 2026-08-20, looked correct, and was found broken again 2026-08-21 (conntrack never correlated Pi-hole's reply back to the original connection, root cause never isolated). Do not re-add it -- bypass via RETURN, not DNAT+hairpin. See the History comment in wg0-up-extra.sh." ;;
        dns_dockerproxy_path)  echo "dig @127.0.0.1 example.com did not get NOERROR/NXDOMAIN -- the docker-proxy path (seen by Pi-hole as 172.25.0.1: every Tailscale client, exit-node client and the server itself) is failing. Most likely Pi-hole rate-limiting 172.25.0.1: docker exec pihole grep rate-limiting /var/log/pihole/FTL.log (2026-11-30 incident)." ;;
        pihole_ratelimit_raised) echo "Pi-hole dns.rateLimit.count is below 20000 (default 1000). 172.25.0.1 aggregates all Tailscale/exit-node/server DNS, so the default trips and REFUSES all of it. Pinned via FTLCONF_dns_rateLimit_count in ~/docker/pihole/docker-compose.yml -- check the env survived." ;;
        dns_functional)        echo "dig against the server's own Tailscale IP (${TS_IP}) got no answer within 3s -- the Tailscale-client DNS path is down end-to-end, regardless of what the iptables rules look like." ;;
        ipv6_reject_forward)   echo "Missing: ip6tables -I FORWARD 1 -i tailscale0 ! -o tailscale0 -j REJECT -- IPv6 exit-node forwarding isn't blocked (no IPv6 path through ProtonVPN wg0 exists, so this would misroute rather than cleanly reject)." ;;
        ipv6_reject_tsforward) echo "Missing: ip6tables -I ts-forward 1 -i tailscale0 ! -o tailscale0 -j REJECT -- same ts-forward-priority issue as the v4 exit-node kill switch above; a tailscale restart wipes this copy." ;;
        natpmp_outbound_block) echo "Missing: iptables -I OUTPUT -o enp1s0 -p udp --sport 41641 ! -d 192.168.50.0/24 -j DROP -- without this (and the paired router NAT-PMP/port-forward removal), the Android exit-node routing-loop bug can return: re-verify the Android Tailscale bug is actually fixed upstream before assuming this is safe to drop." ;;
        mss_clamp)             echo "TCPMSS clamping between tailscale0 and wg0 is missing -- expect large-packet drops on exit-node TCP connections (MTU 1280 vs 1420 mismatch)." ;;
        wg_switch_present)     echo "/usr/local/bin/wg-switch.sh is missing or not executable -- wg-watchdog's auto-failover silently no-ops (it only logs + alerts once, then gives up) whenever the primary endpoint goes down." ;;
        wg_profile_resolvable) echo "wg0.conf's live PublicKey matches neither wg0-primary.conf nor wg0-failover.conf -- auto-failover can't tell which profile is active and will refuse to switch (same as the 2026-08-13/18 latch incident's failure mode, different cause)." ;;
        watchdog_latch_fix)    echo "The 2026-08-18 fix (clearing FAILED_OVER_THIS_INCIDENT independent of TUNNEL_FAIL_TYPE once the new endpoint proves healthy) is no longer present in the deployed wg-watchdog.sh. Without it, auto-failover can silently latch disabled for days after its first use -- exactly what happened 2026-08-13 through 2026-08-18." ;;
        mainroute_in_postup)   echo "wg0-up-extra.sh no longer restores the main-table default route. If this logic moved back into wg0.service's ExecStart, a bare wg-quick bounce (wg-watchdog.sh) would silently drop it again -- the exact 2026-07-02 incident." ;;
        diskcheck_tmp_dedup)   echo "vpn-diskcheck.sh's dedup flags are no longer pinned to /tmp (or have regressed to /run/user/\$(id -u)), which systemd-logind tears down on SSH logout -- the 2026-07-02/03 incident that produced 11 duplicate 'VPN route missing' emails and contributed to a Migadu daily-cap hit." ;;
        smtp_bypass_rule)      echo "Missing: ip rule add ipproto tcp dport 587 lookup 202 priority 101 -- outbound SMTP falls back to the main table, i.e. through wg0. That is the 2026-09-23 failure: when the tunnel black-holes, every 'VPN DOWN' email dies with 'Connection timed out' and only the later 'recovered' email lands, so the mailbox shows a recovery for an outage it was never told about." ;;
        smtp_bypass_route)     echo "table 202 has no 'default via ${LAN_GW}' route -- the port-587 ip rule resolves to an empty table and falls through to the main table (wg0), silently undoing the bypass." ;;
        smtp_bypass_resolves)  echo "Port-587 traffic does not resolve out enp1s0 with source ${LAN_IP}. If it resolves out enp1s0 but with the wg0 source (10.2.0.2), the mangle-MARK + fwmark approach has been reintroduced: that reroutes the packet but cannot re-select a source address already chosen at connect() time, so SYNs leave as martians and are dropped upstream. Use a dport-matching ip rule (decided at the initial lookup) instead -- see the SMTP block in wg0-up-extra.sh." ;;
        ts_bypass_rules)       echo "ip rules 102 (fwmark 0x80000 -> main suppress_prefixlength 0) and/or 103 (fwmark 0x80000 -> table 202) missing -- tailscaled's own control/DERP/peer traffic is back to riding wg0 (expect coordination-unreachable restarts). Re-run wg0-up-extra.sh." ;;
        ts_bypass_resolves)    echo "0x80000-marked internet traffic doesn't resolve out enp1s0 with src ${LAN_IP} -- Tailscale bypass ineffective (check table 202 default route and rule order)." ;;
        ts_bypass_lan_intact)  echo "0x80000-marked LAN traffic is routed via the gateway instead of on-link -- rule 102 (main suppress_prefixlength 0) is missing or out of order, so Tailscale LAN peers hairpin through the router." ;;
        ts_bypass_in_postup)   echo "wg0-up-extra.sh no longer contains the Tailscale bypass. Live rules are now unowned: the next wg0 bounce/reboot won't reassert them." ;;
        smtp_bypass_in_postup) echo "wg0-up-extra.sh no longer contains the SMTP bypass. Even if the live ip rule/route currently look correct, they are now unowned: the next wg0 bounce (or reboot) will not reassert them and alert email silently goes back to riding the tunnel it is trying to report on. Same live-fix-vs-persisted-source trap as 2026-08-21/08-30/09-16." ;;
        v6_egress_guard)       echo "ip6tables V6TS-OUT chain missing, unhooked from OUTPUT -o enp1s0, or no longer ends in REJECT -- if the server has a global IPv6 address, non-Tailscale traffic could leave over IPv6 straight out Rogers, bypassing ProtonVPN. Run: sudo ipv6-tailscale-sync.sh (it rebuilds the chain idempotently)." ;;
        v6_ingress_guard)      echo "ip6tables V6TS-IN chain missing/unhooked or no longer ends in DROP -- every service listening on [::] would be reachable from the IPv6 internet if the router's v6 firewall ever opened. Run: sudo ipv6-tailscale-sync.sh." ;;
        v6_no_main_default)    echo "An IPv6 default route exists in the MAIN table -- every process can now reach the internet over IPv6 via Rogers, bypassing ProtonVPN (V6TS-OUT is the only thing still stopping it). Likely cause: accept_ra flipped on, or someone enabled router adverts on the LAN (nvram ipv6_radvd). ipv6-tailscale-sync.sh deletes it on its next run." ;;
        v6_accept_ra_off)      echo "accept_ra on enp1s0 is no longer 0 -- if the router ever sends RAs (nvram ipv6_radvd=1) the kernel will install a main-table IPv6 default = VPN bypass. ipv6-tailscale-sync.sh resets it; find what changed it (sysctl.d / ifupdown)." ;;
        *) echo "Check failed." ;;
    esac
}

# ── Run all checks ──────────────────────────────────────────────────────────

failed_ids=()
GREEN='\033[0;32m'; RED='\033[0;31m'; NC='\033[0m'; BOLD='\033[1m'

(( REPORT )) && printf "${BOLD}=== VPN/DNS routing stack regression check -- $(date '+%Y-%m-%d %H:%M') ===${NC}\n\n"

for id in "${CHECKS[@]}"; do
    if "check_${id}"; then
        (( REPORT )) && printf "  ${GREEN}✓${NC} %s\n" "${LABEL[$id]}"
    else
        failed_ids+=("$id")
        DETAIL[$id]=$(detail_for "$id")
        if (( REPORT )); then
            printf "  ${RED}✗${NC} %s\n" "${LABEL[$id]}"
            printf "      %s\n" "${DETAIL[$id]}"
        fi
        logger -t "$LOG_TAG" "FAIL: ${LABEL[$id]} -- ${DETAIL[$id]}"
    fi
done

(( REPORT )) && { echo; if [[ ${#failed_ids[@]} -eq 0 ]]; then printf "${GREEN}All ${#CHECKS[@]} checks passed.${NC}\n"; else printf "${RED}${#failed_ids[@]}/${#CHECKS[@]} checks failed.${NC}\n"; fi; }

# ── Alerting (state-diffed, same dedup philosophy as wg-watchdog.sh /
#    docker-health-monitor.sh: alert on new failures immediately, repeat at
#    most hourly while still failing, alert once on recovery, never spam a
#    steady state either way) ────────────────────────────────────────────

# flock-guarded: a manual run (per this script's own header, expected after
# any config edit) can overlap the timer's own run. Without a lock, two
# concurrent read-modify-writes of FAILING_FILE/LAST_ALERT_FILE can clobber
# each other into a duplicate or missed alert. Non-blocking — if another
# instance holds the lock, this run skips its own alert-diffing silently
# (the checks above still ran and logged); the next timer tick reconciles
# whatever the true state is, same tolerance-for-a-skipped-beat philosophy
# as the dedup logic itself.
exec 200>"$LOCK_FILE"
if flock -n 200; then

mapfile -t prev_failing < <([[ -f "$FAILING_FILE" ]] && sort "$FAILING_FILE" || true)
mapfile -t cur_failing < <(printf '%s\n' "${failed_ids[@]:-}" | grep -v '^$' | sort)

new_failures=(); for id in "${cur_failing[@]:-}"; do [[ -z "$id" ]] && continue; printf '%s\n' "${prev_failing[@]:-}" | grep -qxF "$id" || new_failures+=("$id"); done
recovered=(); for id in "${prev_failing[@]:-}"; do [[ -z "$id" ]] && continue; printf '%s\n' "${cur_failing[@]:-}" | grep -qxF "$id" || recovered+=("$id"); done

# Email + ntfy in one call (send-mail calls send-alert internally for the
# ntfy side). Added 2026-09-04: this check had been ntfy-only since 08-30,
# and its 09-04 catch (docker.service restart wiping the table-200 Pi-hole
# route) sat unread on ntfy for ~12h before anyone looked -- see
# [[project_vpn_dns_regression_check_20260830]] in memory. BYPASS_DIGEST=1
# because this is exactly the "rare and always actionable" case the digest
# shim's own doc comment calls out for bypassing it (monitoring.md) -- a
# VPN/DNS routing regression is a potential privacy leak, not routine noise
# that's fine getting batched/deduped for up to 15-60 min. Unlike the daily
# health-monitor.sh digest or docker-health-monitor.sh's per-container
# flapping, this check firing at all is rare; the hourly ALERT_REPEAT_SECS
# gate already caps worst-case volume well under the 20/day Migadu limit.
send_regression_alert() {
    local subject="$1" body="$2" priority="$3" tags="$4"
    printf 'Subject: %s\nTo: alerts@wayoffcourse.ca\nFrom: matt@wayoffcourse.ca\n\n%s\n' "$subject" "$body" | \
        NTFY_PRIORITY="$priority" NTFY_TAGS="$tags" NTFY_BODY="$body" BYPASS_DIGEST=1 /usr/local/bin/send-mail
}

if [[ ${#new_failures[@]} -gt 0 ]]; then
    body="New failure(s) in the VPN/DNS routing regression check on $(hostname) at $(date):${NL}${NL}"
    for id in "${cur_failing[@]}"; do
        body+="- ${LABEL[$id]}${NL}  ${DETAIL[$id]}${NL}${NL}"
    done
    send_regression_alert "[server] VPN/DNS regression check FAILED" "$body" high rotating_light
    date +%s > "$LAST_ALERT_FILE"
elif [[ ${#cur_failing[@]} -gt 0 ]]; then
    now=$(date +%s)
    last=$(cat "$LAST_ALERT_FILE" 2>/dev/null || echo 0)
    if (( now - last >= ALERT_REPEAT_SECS )); then
        body="Still failing (${#cur_failing[@]} check(s)) on $(hostname) at $(date):${NL}${NL}"
        for id in "${cur_failing[@]}"; do
            body+="- ${LABEL[$id]}${NL}"
        done
        send_regression_alert "[server] VPN/DNS regression check still failing" "$body" high rotating_light
        date +%s > "$LAST_ALERT_FILE"
    fi
fi

if [[ ${#recovered[@]} -gt 0 ]]; then
    body="Recovered on $(hostname) at $(date):${NL}${NL}"
    for id in "${recovered[@]}"; do
        body+="- ${LABEL[$id]}${NL}"
    done
    send_regression_alert "[server] VPN/DNS regression check recovered" "$body" default white_check_mark
fi

if [[ ${#cur_failing[@]} -eq 0 ]]; then
    rm -f "$FAILING_FILE" "$LAST_ALERT_FILE"
else
    printf '%s\n' "${cur_failing[@]}" > "$FAILING_FILE"
fi

fi   # flock
flock -u 200

[[ ${#failed_ids[@]} -eq 0 ]]
