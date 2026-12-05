#!/bin/bash
#
# Test suite for update_dns.sh
#
#   tests/run_tests.sh            unit tests + end-to-end tests
#   tests/run_tests.sh unit       unit tests only (no root, no unbound needed)
#
# The end-to-end tests need root, unbound, dig, python3 and curl. They build a
# fake Firewalla tree in a temp dir (stock unbound.conf from Firewalla 1.26.1
# plus the DoT add-on's unbound_custom.conf), serve lists from a local HTTP
# server, and run a real Unbound through a systemctl stub, so every install,
# config test, restart, verification and rollback path is exercised for real.

set -uo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$REPO_DIR/update_dns.sh"
MODE="${1:-all}"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); echo "  ok   - $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL - $1"; }

# check DESCRIPTION COMMAND... - pass if COMMAND succeeds.
check() {
    local desc="$1"; shift
    if "$@"; then pass "$desc"; else fail "$desc"; fi
}

# =============================================================================
# Unit tests
# =============================================================================

unit_tests() {
    local tmp out stats
    tmp=$(mktemp -d)
    echo "# Unit tests"

    # shellcheck source=update_dns.sh disable=SC1091
    source "$SCRIPT"
    set +e

    cat > "$tmp/mixed.txt" << 'EOF'
# hosts
127.0.0.1 localhost
::1 ip6-localhost
0.0.0.0 0.0.0.0
0.0.0.0 Hosts-One.example   # trailing comment
0.0.0.0 hosts-two.example hosts-three.example
fe80::1%lo0 localhost
192.168.1.1
! adblock
[Adblock Plus]
||adblock-one.example^
||adblock-two.example^$important
||adblock-path.example/ads^
||adblock-mod.example^$third-party
@@||allowed.example^
; rpz
$TTL 3600
@ SOA localhost. root.localhost. 1 2 3 4 5
  NS  localhost.
rpz-one.example CNAME .
*.rpz-one.example CNAME .
rpz-ttl.example 3600 IN CNAME .
rpz-pass.example CNAME rpz-passthru.
# wildcard / plain
*.wild.example
plain.example
PLAIN-UPPER.EXAMPLE.
under_score.example
# dnsmasq
address=/dnsmasq-one.example/0.0.0.0
local=/dnsmasq-two.example/
server=/dnsmasq-three.example/
# unbound
server:
local-zone: "unbound-one.example." always_null
local-zone: "unbound-two.example" always_nxdomain
local-zone: "unbound-allow.example." transparent
local-data: "unbound-data.example. A 0.0.0.0"
# garbage that must never reach Unbound
bad"quote.example
bad..dots.example
-
in-addr.arpa
1.168.192.in-addr.arpa
x.y z w
EOF
    printf 'crlf.example\r\n' >> "$tmp/mixed.txt"
    printf '%s\n' "$(printf 'a%.0s' {1..64}).toolong.example" >> "$tmp/mixed.txt"

    stats=$(normalise_to_domains "$tmp/mixed.txt" "$tmp/mixed.out")
    cat > "$tmp/expected" << 'EOF'
adblock-one.example
adblock-two.example
crlf.example
dnsmasq-one.example
dnsmasq-three.example
dnsmasq-two.example
hosts-one.example
hosts-three.example
hosts-two.example
plain-upper.example
plain.example
rpz-one.example
rpz-ttl.example
unbound-data.example
unbound-one.example
unbound-two.example
under_score.example
wild.example
EOF
    if diff -u "$tmp/expected" "$tmp/mixed.out"; then
        pass "normaliser handles every format and drops invalid/reserved/allow entries"
    else
        fail "normaliser output differs (see diff above)"
    fi
    check "normaliser reports kept/rejected counts" [ -n "$stats" ]

    printf '<!DOCTYPE html>\n<html><body>Not found</body></html>\n' > "$tmp/page.html"
    check "HTML responses are detected" looks_like_html "$tmp/page.html"
    check "plain lists are not mistaken for HTML" bash -c "! grep -qiE '<html' '$tmp/mixed.out'"

    # blocklists.env in the repo must match the template the script writes.
    write_env_template > "$tmp/template.env"
    if diff -u "$REPO_DIR/blocklists.env" "$tmp/template.env" > /dev/null; then
        pass "blocklists.env matches the built-in template"
    else
        fail "blocklists.env and write_env_template differ"
    fi

    # Every enabled/commented example in the template must parse.
    sed -E 's/^# ([a-z_]+\|https)/\1/' "$tmp/template.env" > "$tmp/all.env"
    LOGGING_ENABLED=false   # used by the sourced log()
    export LOGGING_ENABLED
    # shellcheck disable=SC2034  # read by the sourced parse_env_file
    out=$(ENV_FILE="$tmp/all.env"; UNBOUND_LOCAL_DIR=/x/unbound_local; UNBOUND_CUSTOM_CONF=/x/unbound_local/unbound_custom.conf; parse_env_file; echo "count=${#LIST_NAMES[@]}")
    check "every example list in the template parses" grep -q "count=9" <<< "$out"

    cat > "$tmp/bad.env" << 'EOF'
good|https://example.com/a.txt|good.conf
bad name|https://example.com/a.txt|x.conf
escape|https://example.com/a.txt|/etc/cron.d/evil.conf
custom|https://example.com/a.txt|unbound_custom.conf
noturl|ftp://example.com/a.txt|n.conf
good|https://example.com/b.txt|dup.conf
EOF
    # shellcheck disable=SC2034  # read by the sourced parse_env_file
    out=$(ENV_FILE="$tmp/bad.env"; UNBOUND_LOCAL_DIR=/x/unbound_local; UNBOUND_CUSTOM_CONF=/x/unbound_local/unbound_custom.conf; parse_env_file; echo "count=${#LIST_NAMES[@]} first=${LIST_OUTPUTS[0]}")
    check "env parser rejects bad names, paths outside unbound_local, reserved files and dupes" \
        grep -q "count=1 first=/x/unbound_local/good.conf" <<< "$out"

    rm -rf "$tmp"
}

# =============================================================================
# End-to-end tests
# =============================================================================

E2E=""
HTTP_PID=""

e2e_cleanup() {
    [[ -n "$HTTP_PID" ]] && kill "$HTTP_PID" 2>/dev/null
    if [[ -n "$E2E" && -f "$E2E/unbound.pid" ]]; then
        kill "$(cat "$E2E/unbound.pid")" 2>/dev/null
    fi
    [[ -n "$E2E" && -z "${KEEP:-}" ]] && rm -rf "$E2E"
}

# setup_tree - fake /home/pi/.firewalla with a stock conf and the DoT add-on.
setup_tree() {
    E2E=$(mktemp -d)
    mkdir -p "$E2E/fw/config/unbound_local" "$E2E/fw/run/unbound" "$E2E/fw/tmp" \
             "$E2E/bin" "$E2E/www" "$E2E/cron"

    cp /usr/share/dns/root.hints "$E2E/fw/run/unbound/root.hints"
    cp /usr/share/dns/root.key "$E2E/fw/run/unbound/root.key"

    # Stock Firewalla conf (1.26.1), paths moved into the test tree.
    cat > "$E2E/fw/run/unbound/unbound.conf" << EOF
server:
    username: ""
    chroot: ""
    directory: "$E2E/fw/run/unbound"
    pidfile: "$E2E/fw/run/unbound/unbound.pid"
    do-daemonize: no
    verbosity: 0
    interface: 127.0.0.1
    access-control: 127.0.0.1/32 allow
    port: 8953
    do-ip4: yes
    do-ip6: yes
    prefer-ip4: yes
    prefer-ip6: no
    do-udp: yes
    do-tcp: yes
    serve-expired: yes
    msg-cache-size: 4m
    rrset-cache-size: 8m
    num-threads: 1
    root-hints: "$E2E/fw/run/unbound/root.hints"
    harden-glue: yes
    auto-trust-anchor-file: "$E2E/fw/run/unbound/root.key"
    harden-dnssec-stripped: yes
    use-caps-for-id: no
    edns-buffer-size: 1232
    prefetch: yes
    prefetch-key: yes

remote-control:
    control-enable: yes
    control-interface: 127.0.0.1
    control-port: 9053
    control-use-cert: no

include: $E2E/fw/config/unbound_local/*
EOF

    # The DoT add-on: ends inside a forward-zone: block, so any blocklist
    # file sorting after it without its own server: line would break Unbound.
    cat > "$E2E/fw/config/unbound_local/unbound_custom.conf" << 'EOF'
server:
    tls-cert-bundle: "/etc/ssl/certs/ca-certificates.crt"
    verbosity: 1
    log-local-actions: yes
    prefer-ip4: no
    hide-identity: yes
    hide-version: yes
    serve-expired-ttl: 86400
    serve-expired-client-timeout: 1800

forward-zone:
    name: "."
    forward-first: yes
    forward-tls-upstream: yes
    forward-addr: 1.1.1.1@853#cloudflare-dns.com
EOF

    # systemctl stub driving a real Unbound.
    cat > "$E2E/bin/systemctl" << EOF
#!/bin/bash
PIDF="$E2E/unbound.pid"
alive() { [[ -f "\$PIDF" ]] && kill -0 "\$(cat "\$PIDF")" 2>/dev/null; }
case "\$1" in
  is-active) alive ;;
  show) alive && cat "\$PIDF" || echo 0 ;;
  stop) alive && kill "\$(cat "\$PIDF")"; sleep 0.5; rm -f "\$PIDF" ;;
  restart|start)
    alive && { kill "\$(cat "\$PIDF")"; while alive; do sleep 0.1; done; }
    rm -f "\$PIDF"
    if [[ -f "$E2E/fail_restarts" ]] && (( \$(cat "$E2E/fail_restarts") > 0 )); then
      echo \$(( \$(cat "$E2E/fail_restarts") - 1 )) > "$E2E/fail_restarts"
      exit 1
    fi
    setsid /usr/sbin/unbound -d -c "$E2E/fw/run/unbound/unbound.conf" > "$E2E/unbound.log" 2>&1 < /dev/null 9>&- &
    echo \$! > "\$PIDF"
    sleep 0.3
    alive ;;
  *) exit 0 ;;
esac
EOF
    printf '#!/bin/bash\nexit 0\n' > "$E2E/bin/journalctl"

    # crontab stub with one file per user.
    cat > "$E2E/bin/crontab" << EOF
#!/bin/bash
user=root
[[ "\$1" == "-u" ]] && { user="\$2"; shift 2; }
f="$E2E/cron/\$user"
case "\$1" in
  -l) [[ -f "\$f" ]] && cat "\$f" || { echo "no crontab for \$user" >&2; exit 1; } ;;
  -) cat > "\$f.tmp" && mv -f "\$f.tmp" "\$f" ;;
esac
EOF
    chmod +x "$E2E/bin/"*

    (cd "$E2E/www" && exec python3 -m http.server 18080 --bind 127.0.0.1 > /dev/null 2>&1) &
    HTTP_PID=$!
    for _ in $(seq 1 50); do
        curl -s -o /dev/null http://127.0.0.1:18080/ && break
        sleep 0.1
    done
}

# run_script ARGS... - run update_dns.sh against the test tree; sets RC.
run_script() {
    env PATH="$E2E/bin:$PATH" NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost" \
        FW_HOME="$E2E/fw" UNBOUND_BIN=/usr/sbin/unbound \
        LOG_FILE="$E2E/update.log" LOCK_FILE="$E2E/update.lock" \
        FILE_OWNER="$(id -u):$(id -g)" RETRY_DELAY=0 MAX_RETRIES=1 \
        VERIFY_TIMEOUT=30 CONFIG_TEST_TIMEOUT=30 \
        bash "$SCRIPT" "$@" > "$E2E/last_run.out" 2>&1
    RC=$?
}

live_pid() { cat "$E2E/unbound.pid" 2>/dev/null; }

# lookup NAME - A record from the live Unbound ("" if none).
lookup() {
    dig +time=2 +tries=1 -p 8953 @127.0.0.1 "$1" A +short 2>/dev/null | head -n1
}

# make_hosts FILE COUNT PREFIX - hosts-format list with COUNT domains.
make_hosts() {
    local i
    {
        echo "# test hosts list"
        echo "127.0.0.1 localhost"
        for (( i = 1; i <= $2; i++ )); do echo "0.0.0.0 $3$i.example"; done
    } > "$1"
}

LOCAL="" # set in e2e_tests

e2e_tests() {
    echo "# End-to-end tests (real Unbound)"
    if [[ $EUID -ne 0 ]] || ! command -v unbound > /dev/null || ! command -v dig > /dev/null \
        || ! command -v python3 > /dev/null; then
        echo "  skipped: needs root, unbound, dig and python3"
        return 0
    fi
    trap e2e_cleanup EXIT
    setup_tree
    LOCAL="$E2E/fw/config/unbound_local"
    local pid1 pid2 i

    # List A (hosts) and list B (RPZ) overlap; B also has subdomains of A.
    make_hosts "$E2E/www/a.txt" 300 ads
    {
        echo "\$TTL 3600"
        echo '@ SOA localhost. root.localhost. 1 2 3 4 5'
        echo '  NS  localhost.'
        for i in $(seq 1 200); do echo "trk$i.example CNAME ."; echo "*.trk$i.example CNAME ."; done
        echo "ads1.example CNAME ."          # duplicate of A
        echo "deep.ads2.example CNAME ."     # covered by ads2.example from A
    } > "$E2E/www/b.txt"
    # The DoT conf sorts after "a_*" and before "zz_*": the zz list proves
    # files sorting after the forward-zone: block still load.
    cat > "$E2E/fw/config/blocklists.env" << 'EOF'
list_a|http://127.0.0.1:18080/a.txt|a_list.conf
list_b|http://127.0.0.1:18080/b.txt|zz_list.conf
EOF
    # Leftovers from v2: a generated .backup that Unbound's "include: *"
    # loads, and an old unbound_custom.conf backup.
    printf '# Generated by update_dns.sh - DO NOT EDIT MANUALLY\nserver:\n    local-zone: "old.example." always_null\n' \
        > "$LOCAL/a_list.conf.backup"
    cp "$LOCAL/a_list.conf.backup" "$LOCAL/a_list.conf"
    cp "$LOCAL/unbound_custom.conf" "$LOCAL/unbound_custom.conf.backup.20250101_000000"
    echo "include: $LOCAL/a_list.conf" >> "$LOCAL/unbound_custom.conf"

    "$E2E/bin/systemctl" start unbound

    # --- 1. first install ---------------------------------------------------
    run_script
    check "first run succeeds" [ "$RC" -eq 0 ]
    check "generated files start with the marker and a server: clause" \
        bash -c "head -n1 '$LOCAL/zz_list.conf' | grep -q 'Generated by update_dns.sh' && grep -qx 'server:' '$LOCAL/zz_list.conf'"
    check "hosts list blocked by the live Unbound" [ "$(lookup ads7.example)" == "0.0.0.0" ]
    check "list after the DoT forward-zone block works (zz_list.conf)" [ "$(lookup trk5.example)" == "0.0.0.0" ]
    check "subdomains of blocked domains are blocked" [ "$(lookup a.b.trk9.example)" == "0.0.0.0" ]
    check "duplicates across lists are dropped" bash -c "! grep -q '\"ads1.example.\"' '$LOCAL/zz_list.conf'"
    check "covered subdomains are pruned" bash -c "! grep -q 'deep.ads2.example' '$LOCAL/zz_list.conf'"
    check "localhost is never blocked" bash -c "! grep -q '\"localhost.\"' '$LOCAL/a_list.conf'"
    check "RPZ apex/NS records are not turned into zones" bash -c "! grep -qE '\"(@|ns)\\.\"' '$LOCAL/zz_list.conf'"
    check "stale generated .backup file removed from unbound_local" [ ! -e "$LOCAL/a_list.conf.backup" ]
    check "old unbound_custom.conf backup moved out of unbound_local" \
        bash -c "[ ! -e '$LOCAL/unbound_custom.conf.backup.20250101_000000' ] && [ -e '$E2E/fw/config/huge_blocklists/legacy/unbound_custom.conf.backup.20250101_000000' ]"
    check "redundant include: line removed from unbound_custom.conf" bash -c "! grep -q '^include:' '$LOCAL/unbound_custom.conf'"
    check "DoT settings in unbound_custom.conf untouched" grep -q 'forward-tls-upstream: yes' "$LOCAL/unbound_custom.conf"
    check "config test ran" grep -q 'Config test passed' "$E2E/last_run.out"
    check "state file records both lists" bash -c "grep -q '^list_a|' '$E2E/fw/config/huge_blocklists/state' && grep -q '^list_b|' '$E2E/fw/config/huge_blocklists/state'"

    # --- 2. nothing changed -> no restart -----------------------------------
    pid1=$(live_pid)
    run_script
    check "unchanged lists: success" [ "$RC" -eq 0 ]
    check "unchanged lists: Unbound not restarted" [ "$(live_pid)" == "$pid1" ]
    check "unchanged lists: reported as up to date" grep -q 'No changes' "$E2E/last_run.out"

    # --- 3. upstream change -> install + restart ----------------------------
    echo "newtrk.example CNAME ." >> "$E2E/www/b.txt"
    run_script
    pid2=$(live_pid)
    check "changed list: success" [ "$RC" -eq 0 ]
    check "changed list: Unbound restarted" [ "$pid2" != "$pid1" ]
    check "changed list: new domain blocked" [ "$(lookup newtrk.example)" == "0.0.0.0" ]

    # --- 4. download failure keeps the previous list ------------------------
    mv "$E2E/www/b.txt" "$E2E/www/b.txt.off"
    cp "$LOCAL/zz_list.conf" "$E2E/zz_before"
    run_script
    check "404: exit status 2 (partial)" [ "$RC" -eq 2 ]
    check "404: previous list kept unchanged" cmp -s "$E2E/zz_before" "$LOCAL/zz_list.conf"
    check "404: still blocked" [ "$(lookup newtrk.example)" == "0.0.0.0" ]
    check "404: failure recorded in state" grep -q '^list_b|.*failed: download failed' "$E2E/fw/config/huge_blocklists/state"
    mv "$E2E/www/b.txt.off" "$E2E/www/b.txt"

    # --- 5. HTML instead of a list ------------------------------------------
    cp "$E2E/www/a.txt" "$E2E/a.good"
    printf '<!DOCTYPE html><html><body>captive portal</body></html>\n' > "$E2E/www/a.txt"
    run_script
    check "HTML response: rejected, exit 2" bash -c "[ $RC -eq 2 ] && grep -q 'HTML page' '$E2E/last_run.out'"
    check "HTML response: list still active" [ "$(lookup ads7.example)" == "0.0.0.0" ]

    # --- 6. suspicious shrink -----------------------------------------------
    make_hosts "$E2E/www/a.txt" 120 ads
    run_script
    check "shrink >50%: rejected" bash -c "[ $RC -eq 2 ] && grep -q 'shrank from 300 to 120' '$E2E/last_run.out'"
    check "shrink >50%: old entries still blocked" [ "$(lookup ads250.example)" == "0.0.0.0" ]
    cp "$E2E/a.good" "$E2E/www/a.txt"

    # --- 7. broken config is caught before touching the live resolver -------
    echo "newads.example" >> "$E2E/www/a.txt"           # a real change to install
    printf 'server:\n    this-is-not-an-option: yes\n' > "$LOCAL/user_broken.conf"
    pid1=$(live_pid)
    cp "$LOCAL/a_list.conf" "$E2E/a_before"
    run_script
    check "broken config: exit 1" [ "$RC" -eq 1 ]
    check "broken config: reported by the config test" grep -q 'does not load' "$E2E/last_run.out"
    check "broken config: live files untouched" cmp -s "$E2E/a_before" "$LOCAL/a_list.conf"
    check "broken config: live Unbound not restarted" [ "$(live_pid)" == "$pid1" ]
    rm -f "$LOCAL/user_broken.conf"

    # --- 8. dry run ---------------------------------------------------------
    run_script --dry-run
    check "dry run: success" [ "$RC" -eq 0 ]
    check "dry run: nothing installed" cmp -s "$E2E/a_before" "$LOCAL/a_list.conf"
    check "dry run: Unbound not restarted" [ "$(live_pid)" == "$pid1" ]

    # --- 9. restart failure -> rollback -------------------------------------
    echo 1 > "$E2E/fail_restarts"
    run_script
    check "failed restart: exit 1" [ "$RC" -eq 1 ]
    check "failed restart: files rolled back" cmp -s "$E2E/a_before" "$LOCAL/a_list.conf"
    check "failed restart: Unbound running again" "$E2E/bin/systemctl" is-active
    check "failed restart: blocking works after rollback" [ "$(lookup ads7.example)" == "0.0.0.0" ]
    rm -f "$E2E/fail_restarts"
    run_script
    check "after rollback: next run installs the change" [ "$(lookup newads.example)" == "0.0.0.0" ]

    # --- 10. list removed from .env -----------------------------------------
    sed -i 's/^list_b/# list_b/' "$E2E/fw/config/blocklists.env"
    run_script
    check "removed list: success" [ "$RC" -eq 0 ]
    check "removed list: its .conf deleted" [ ! -e "$LOCAL/zz_list.conf" ]
    check "removed list: no longer blocked" [ "$(lookup trk5.example)" != "0.0.0.0" ]
    check "removed list: user files kept" [ -e "$LOCAL/unbound_custom.conf" ]
    sed -i 's/^# list_b/list_b/' "$E2E/fw/config/blocklists.env"
    run_script

    # --- 11. upgrade from v2 (no cache) while the source is down ------------
    rm -rf "$E2E/fw/config/huge_blocklists/cache"
    mv "$E2E/www/a.txt" "$E2E/www/a.txt.off"
    run_script
    check "v2 upgrade: falls back to the installed file" bash -c "[ $RC -eq 2 ] && grep -q 'Keeping the previous version of list_a' '$E2E/last_run.out'"
    check "v2 upgrade: still blocked" [ "$(lookup ads7.example)" == "0.0.0.0" ]
    mv "$E2E/www/a.txt.off" "$E2E/www/a.txt"

    # --- 12. Unbound not running: install without starting it ---------------
    "$E2E/bin/systemctl" stop unbound
    echo "whileoff.example" >> "$E2E/www/a.txt"
    run_script
    check "Unbound stopped: success" [ "$RC" -eq 0 ]
    check "Unbound stopped: not started behind Firewalla's back" bash -c "! '$E2E/bin/systemctl' is-active"
    check "Unbound stopped: list installed for next start" grep -q 'whileoff.example' "$LOCAL/a_list.conf"
    "$E2E/bin/systemctl" start unbound

    # --- 13. status ---------------------------------------------------------
    run_script --status
    check "status: shows each list" bash -c "grep -q '^list_a ' '$E2E/last_run.out' && grep -q '^list_b ' '$E2E/last_run.out'"
    check "status: warns when no schedule exists" grep -q 'will NOT update automatically' "$E2E/last_run.out"

    # --- 14. cron management ------------------------------------------------
    echo "0 0 * * 0 /home/pi/update_dns.sh" > "$E2E/cron/root"
    echo "5 5 * * * /home/pi/other.sh" > "$E2E/cron/pi"
    run_script --install-cron "30 3 * * *"
    check "install-cron: success" [ "$RC" -eq 0 ]
    check "install-cron: persistent user_crontab entry" grep -q "^30 3 \* \* \* sudo .*update_dns.sh --quiet" "$E2E/fw/config/user_crontab"
    check "install-cron: live pi crontab updated, other jobs kept" \
        bash -c "grep -q 'update_dns.sh' '$E2E/cron/pi' && grep -q 'other.sh' '$E2E/cron/pi'"
    check "install-cron: old root crontab entry removed" bash -c "! grep -q update_dns.sh '$E2E/cron/root'"
    run_script --install-cron
    check "install-cron: re-running replaces instead of duplicating" [ "$(grep -c update_dns.sh "$E2E/fw/config/user_crontab")" -eq 1 ]
    run_script --remove-cron
    check "remove-cron: entries gone, other jobs kept" \
        bash -c "! grep -q update_dns.sh '$E2E/fw/config/user_crontab' '$E2E/cron/pi' && grep -q other.sh '$E2E/cron/pi'"

    if (( FAIL > 0 )); then
        echo "--- last run output ---"
        cat "$E2E/last_run.out"
    fi
}

unit_tests
[[ "$MODE" == "unit" ]] || e2e_tests

echo
echo "passed: $PASS  failed: $FAIL"
(( FAIL == 0 ))
