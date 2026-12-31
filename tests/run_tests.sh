#!/bin/bash
#
# Test suite for update_dns.sh
#
#   tests/run_tests.sh            unit tests + end-to-end tests
#   tests/run_tests.sh unit       unit + machine-interface tests (no unbound needed; the
#                                 interface update runs need root, python3 and curl)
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
    local tmp out stats rc
    tmp=$(mktemp -d)
    echo "# Unit tests"

    # shellcheck source=update_dns.sh disable=SC1091
    source "$SCRIPT"
    set +e

    # What curl is called with, from a stub that prints its arguments.
    mkdir "$tmp/bin"
    printf '#!/bin/sh\necho "$*"\n' > "$tmp/bin/curl"; chmod +x "$tmp/bin/curl"
    out=$(PATH="$tmp/bin:$PATH" capped_curl 1 -o x https://lists.example/a.txt)
    check "https list: a redirect to plain http is refused" grep -q -- '--proto-redir =https .*https://lists.example/a.txt$' <<< "$out"
    out=$(PATH="$tmp/bin:$PATH" capped_curl 1 -o x http://lists.example/a.txt)
    check "http list: may redirect to https or http" [ "${out/proto-redir/}" == "$out" ]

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
32.1.0.0.127.rpz-ip CNAME .
24.0.2.0.198.rpz-client-ip CNAME .
ns1.evil.example.rpz-nsdname. CNAME .
32.10.0.0.10.RPZ-NSIP CNAME .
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
    # shellcheck disable=SC2034  # read by the sourced parse_env_file
    out=$(ENV_FILE="$tmp/bad.env"; UNBOUND_LOCAL_DIR=/x/unbound_local; UNBOUND_CUSTOM_CONF=/x/unbound_local/unbound_custom.conf; parse_env_file; echo "errors=$ENV_ERRORS")
    check "env parser counts every rejected line" grep -q "errors=5" <<< "$out"

    # A BOM from a Windows editor, quotes and backslashes in a URL (xargs
    # used to mangle or reject these), and a hidden output name.
    printf '\xEF\xBB\xBFbom|https://example.com/a.txt|bom.conf\n' > "$tmp/odd.env"
    printf "quote|https://example.com/it's%%20a\\\\list.txt |quote.conf\n" >> "$tmp/odd.env"
    printf 'hidden|https://example.com/a.txt|.hidden.conf\n' >> "$tmp/odd.env"
    # shellcheck disable=SC2034  # read by the sourced parse_env_file
    out=$(ENV_FILE="$tmp/odd.env"; UNBOUND_LOCAL_DIR=/x/unbound_local; UNBOUND_CUSTOM_CONF=/x/unbound_local/unbound_custom.conf; parse_env_file; echo "names=${LIST_NAMES[*]} url1=${LIST_URLS[1]} errors=$ENV_ERRORS")
    check "env parser strips a UTF-8 BOM" grep -q "names=bom quote" <<< "$out"
    check "env parser keeps quotes and backslashes in URLs" grep -qF "url1=https://example.com/it's%20a\\list.txt errors" <<< "$out"
    check "env parser rejects hidden output files (Unbound would never load them)" grep -q "errors=1" <<< "$out"

    # Single labels would block a whole TLD (also what a line cut short by a
    # truncated download looks like).
    printf 'com\nzip\nreal.example\n' > "$tmp/tld.txt"
    normalise_to_domains "$tmp/tld.txt" "$tmp/tld.out" > /dev/null
    check "single-label entries (whole TLDs) are rejected by default" bash -c "[ \"\$(cat '$tmp/tld.out')\" == real.example ]"
    ALLOW_TLD=true normalise_to_domains "$tmp/tld.txt" "$tmp/tld.out" > /dev/null
    check "ALLOW_TLD=true keeps single-label entries" grep -qx zip "$tmp/tld.out"

    # One set of on/off words for every boolean setting.
    local word
    for word in on ON true Yes y 1 enable Enabled; do
        DEDUPE="$word"; normalise_bool DEDUPE
        check "on word '$word' normalises to true" test "$DEDUPE" == true
    done
    for word in off OFF false No n 0 disable Disabled; do
        CONFIG_TEST="$word"; normalise_bool CONFIG_TEST
        check "off word '$word' normalises to false" test "$CONFIG_TEST" == false
    done
    check "an unknown on/off value is refused" bash -c "! (source '$SCRIPT'; ALLOW_TLD=maybe; normalise_bool ALLOW_TLD) 2>/dev/null"
    DEDUPE=true CONFIG_TEST=true

    # A failing awk/sort (disk full) must be reported, not yield a
    # truncated list.
    if normalise_to_domains "$tmp/tld.txt" "$tmp/missing-dir/out" > /dev/null 2>&1; then
        fail "normaliser reports a failed write"
    else
        pass "normaliser reports a failed write"
    fi

    # The state file is pi-owned but read by root in arithmetic: values
    # must never be evaluated as code.
    # shellcheck disable=SC2016  # literal payload
    printf 'evil|a[$(touch %s/pwned)]|5|0|ok\n#run|$(touch %s/pwned2)|ok\n' "$tmp" "$tmp" > "$tmp/state"
    # shellcheck disable=SC2034  # read by the sourced load_state
    out=$(STATE_FILE="$tmp/state"; load_state; echo "s=${STATE_SUCCESS[evil]} r=$STATE_LAST_RUN"; (( STATE_SUCCESS[evil] + 1 )))
    check "corrupt state values are treated as 0, never evaluated" \
        bash -c "grep -q 's=0 r=0' <<< '$out' && [ ! -e '$tmp/pwned' ] && [ ! -e '$tmp/pwned2' ]"

    # A success time in the future (saved while the clock was wrong) or with a leading
    # zero (octal in arithmetic): unknown, or the list would never count as stale.
    printf 'later|%s|5|0|ok\noctal|0899|5|0|ok\nfine|1700000000|5|0|ok\n' "$(( $(date +%s) + 400 * 86400 ))" > "$tmp/state"
    # shellcheck disable=SC2034  # read by the sourced load_state
    out=$(STATE_FILE="$tmp/state"; load_state; echo "${STATE_SUCCESS[later]} ${STATE_SUCCESS[octal]} ${STATE_SUCCESS[fine]}")
    check "state times in the future or in octal are treated as unknown" [ "$out" == "0 0 1700000000" ]

    # user_crontab holds the user's other jobs too: a failed copy (disk full, read error)
    # must leave it alone. It was replaced by an empty file.
    echo "5 5 * * * /home/pi/other.sh" > "$tmp/user_crontab"
    # shellcheck disable=SC2034,SC2317,SC2329  # used by the sourced write_user_crontab
    ( USER_CRONTAB="$tmp/user_crontab"; grep() { return 2; }; write_user_crontab "" ) > /dev/null 2>&1; rc=$?
    check "user_crontab: a failed copy leaves the other jobs in place" \
        bash -c "[ $rc -ne 0 ] && grep -q other.sh '$tmp/user_crontab' && [ -z \"\$(ls -A '$tmp' | grep '^\.user_crontab')\" ]"

    # The user's own Unbound settings: same rule when the redundant include is removed.
    mkdir -p "$tmp/ul" "$tmp/work/out"
    printf 'server:\n    hide-identity: yes\ninclude: %s/x.conf\n' "$tmp/ul" > "$tmp/ul/unbound_custom.conf"
    # shellcheck disable=SC2034,SC2317,SC2329  # used by the sourced plan_changes
    ( UNBOUND_LOCAL_DIR="$tmp/ul"; UNBOUND_CUSTOM_CONF="$tmp/ul/unbound_custom.conf"; WORK_DIR="$tmp/work"
      LIST_NAMES=(); LIST_OUTPUTS=(); LIST_SRC=()
      grep() { [[ "$1" == -vE ]] && return 2; command grep "$@"; }
      plan_changes ) > /dev/null 2>&1; rc=$?
    check "unbound_custom.conf: a failed copy stops the run instead of being installed" [ "$rc" -eq 1 ]

    # cron refuses a whole crontab for one bad line, so only valid schedules are saved.
    local sched
    for sched in "17 4 * * *" "0 */12 * * 0" "5,35 2-10/3 1 jan-MAR mon,fri" "59 23 31 12 7"; do
        check "cron schedule '$sched' is accepted" cron_schedule_ok "$sched"
    done
    for sched in "every day at four am" "61 4 * * *" "17 24 * * *" "17 3/2 * * *" "17 5-2 * * *" \
                 "17 4 0 * *" "17 4 * 13 *" "17 4 * * 8" "17 */0 * * *" "17 4, * * *" "17 4 * *" "17 4 * * * x"; do
        if cron_schedule_ok "$sched"; then fail "cron schedule '$sched' is refused"; else pass "cron schedule '$sched' is refused"; fi
    done

    # dnsmasq lines may name several domains, and server=/x/TARGET forwards or allows x.
    # Only the first name was taken, and forwards and allows were blocked.
    printf '%s\n' 'address=/one.example/two.example/0.0.0.0' 'address=/hash.example/#' \
        'server=/allowed.example/#' 'server=/corp.example/10.0.0.1' 'local=/blk.example/' \
        'address=/cut.exam' > "$tmp/dnsmasq.txt"
    normalise_to_domains "$tmp/dnsmasq.txt" "$tmp/dnsmasq.out" > /dev/null
    check "dnsmasq: every name of a line is taken, forwards, allows and cut lines are not" \
        [ "$(tr '\n' ' ' < "$tmp/dnsmasq.out")" == "blk.example hash.example one.example two.example " ]

    # Which crontab lines are this script's. Another job was deleted for containing the
    # name, and a copy saved under another name was never found again.
    printf '%s\n' '0 1 * * * /home/pi/backup_update_dns.sh' '# 1 1 * * * sudo /home/pi/update_dns.sh' \
        '2 2 * * * sudo /home/pi/update_dns.sh --quiet' '3 3 * * * sudo /x/lists.sh --quiet # firewalla-huge-blocklists' > "$tmp/crontab"
    check "cron: only this script's entries are filtered out" \
        [ "$(filter_cron < "$tmp/crontab")" == "0 1 * * * /home/pi/backup_update_dns.sh" ]
    check "cron: a commented-out entry is not the schedule" \
        [ "$(cron_when "$(cron_entry < "$tmp/crontab")")" == "2 2 * * *" ]
    check "cron: an @daily entry is shown as such" [ "$(cron_when "@daily sudo /home/pi/update_dns.sh")" == "@daily" ]
    # shellcheck disable=SC1003  # a literal backslash
    check "cron: spaces and % in a path survive cron and the shell" [ "$(cron_path "/a b/50%.sh")" == '/a\ b/50\%.sh' ]

    # An output file that is somebody's settings, not a list, is never taken over.
    printf 'server:\n    logfile: "/log/x"\n' > "$tmp/settings.conf"
    printf 'server:\n    local-zone: "ok.example." transparent\n' > "$tmp/allow.conf"
    printf '# old\nserver:\nlocal-zone: "a.example" redirect\nlocal-data: "a.example A 0.0.0.0"\nlocal-zone: "b.example." always_null\n' > "$tmp/bylist.conf"
    check "a settings file and an allow file are recognised as the user's own" \
        bash -c "source '$SCRIPT'; holds_other_config '$tmp/settings.conf' && holds_other_config '$tmp/allow.conf'"
    if holds_other_config "$tmp/bylist.conf" || holds_other_config "$tmp/none.conf"; then
        fail "a list installed by hand may still be taken over"
    else
        pass "a list installed by hand may still be taken over"
    fi

    # atomic_copy never leaves a visible partial file.
    echo old > "$tmp/target.conf"
    if atomic_copy "$tmp/nope" "$tmp/target.conf" 2>/dev/null; then
        fail "atomic_copy fails cleanly for an unreadable source"
    else
        pass "atomic_copy fails cleanly for an unreadable source"
    fi
    check "atomic_copy leaves the old file and no temp file behind" \
        bash -c "[ \"\$(cat '$tmp/target.conf')\" == old ] && [ -z \"\$(ls -A '$tmp' | grep '\\.tmp\\.')\" ]"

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
    # shellcheck disable=SC2046  # one PID per word
    [[ -n "$E2E" ]] && kill $(test_unbound_pids) 2>/dev/null
    [[ -n "$E2E" && -z "${KEEP:-}" ]] && rm -rf "$E2E"
}

# setup_tree - fake /home/pi/.firewalla with a stock conf and the DoT add-on.
setup_tree() {
    E2E=$(mktemp -d)
    mkdir -p "$E2E/fw/config/unbound_local" "$E2E/fw/run/unbound" "$E2E/fw/tmp" \
             "$E2E/bin" "$E2E/www" "$E2E/cron" "$E2E/logrotate"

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

    # The DoT add-on, with its forward-zone: block and the server: line at the end.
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

# Back to server: so files included after this one parse correctly.
server:
EOF

    # systemctl stub driving a real Unbound.
    cat > "$E2E/bin/systemctl" << EOF
#!/bin/bash
PIDF="$E2E/unbound.pid"
alive() { [[ -f "\$PIDF" ]] && kill -0 "\$(cat "\$PIDF")" 2>/dev/null; }
case "\$1" in
  is-active) alive ;;
  is-failed) exit 1 ;;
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
  -l) [[ -f "$E2E/cron/FAIL_READ" ]] && { echo "crontab: cannot open spool" >&2; exit 1; }
      [[ -f "\$f" ]] && cat "\$f" || { echo "no crontab for \$user" >&2; exit 1; } ;;
  -) cat > "\$f.tmp" && mv -f "\$f.tmp" "\$f" ;;
esac
EOF
    # sync stub: with kill_on_sync present, SIGKILL the script at the end of
    # install_changes (files installed, Unbound not yet restarted). With kill_on_cache,
    # SIGKILL it when it writes the cache (Unbound verified, clean-up not done).
    cat > "$E2E/bin/sync" << EOF
#!/bin/bash
if [[ \$# -eq 0 && -f "$E2E/kill_on_sync" ]]; then rm -f "$E2E/kill_on_sync"; kill -9 \$PPID; fi
if [[ "\$*" == */cache/* && -f "$E2E/kill_on_cache" ]]; then rm -f "$E2E/kill_on_cache"; kill -9 \$PPID; fi
exit 0
EOF
    # dig wrapper: with slow_dig present, queries to the test port hang, so
    # a run can be interrupted while its test Unbound is up. With slow_live the
    # script's queries to the live Unbound get no answer (it stays in the verify step).
    cat > "$E2E/bin/dig" << EOF
#!/bin/bash
[[ -f "$E2E/slow_dig" && "\$*" == *18953* ]] && sleep 3
[[ -f "$E2E/slow_live" && "\$*" == *8953* && "\$*" != *18953* && "\$*" != *+short* ]] && { sleep 1; exit 9; }
exec $(command -v dig) "\$@"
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
    start_script "$@"
    wait "$SCRIPT_PID"
    RC=$?
}

# start_script ARGS... - like run_script, in the background; sets SCRIPT_PID.
start_script() {
    env PATH="$E2E/bin:$PATH" NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost" \
        FW_HOME="$E2E/fw" UNBOUND_BIN=/usr/sbin/unbound \
        LOG_FILE="$E2E/update.log" LOCK_FILE="$E2E/update.lock" LOGROTATE_CONF="$E2E/logrotate/unbound_update" \
        FILE_OWNER="$(id -u):$(id -g)" RETRY_DELAY=0 MAX_RETRIES=1 \
        VERIFY_TIMEOUT=30 CONFIG_TEST_TIMEOUT=30 \
        bash "$SCRIPT" "$@" > "$E2E/last_run.out" 2>&1 &
    SCRIPT_PID=$!
}

# start_on_terminal ANSWER ARGS... - run_script on a pseudo-terminal that answers the first
# question with ANSWER; sets RC.
start_on_terminal() {
    local answer="$1"; shift
    env PATH="$E2E/bin:$PATH" FW_HOME="$E2E/fw" UNBOUND_BIN=/usr/sbin/unbound LOG_FILE="$E2E/update.log" \
        LOCK_FILE="$E2E/update.lock" LOGROTATE_CONF="$E2E/logrotate/unbound_update" FILE_OWNER="$(id -u):$(id -g)" \
        VERIFY_TIMEOUT=30 CONFIG_TEST_TIMEOUT=30 python3 -I -c '
import os, pty, sys
answer = sys.argv[1].encode() + b"\n"
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", *sys.argv[2:]])
seen = b""
while True:
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    if b"[y/N]" not in seen and b"[y/N]" in seen + data:
        os.write(fd, answer)
    seen += data
sys.stdout.buffer.write(seen)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
' "$answer" "$SCRIPT" "$@" > "$E2E/last_run.out" 2>&1
    RC=$?
}

# test_unbound_pids - test Unbounds started by update_dns.sh in the tree.
test_unbound_pids() {
    local p
    for p in /proc/[0-9]*; do
        grep -q "$E2E/fw/tmp/unbound_update.*/conftest/unbound.conf" \
            < <(tr '\0' ' ' 2>/dev/null < "$p/cmdline") && echo "${p#/proc/}"
    done
    return 0
}

# wait_for_test_unbound - wait (max 20s) until a test Unbound is running.
wait_for_test_unbound() {
    for _ in $(seq 1 100); do
        [[ -n "$(test_unbound_pids)" ]] && return 0
        sleep 0.2
    done
    return 1
}

# wait_for_restart OLD_PID - wait (max 30s) until the live Unbound is another process.
wait_for_restart() {
    for _ in $(seq 1 150); do
        [[ -n "$(live_pid)" && "$(live_pid)" != "$1" ]] && { sleep 0.5; return 0; }
        sleep 0.2
    done
    return 1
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
    check "problem text: rolled back, and Unbound still down" bash -c "source '$SCRIPT'
        STATE_DIR='$E2E'; RESTART_FILE='$E2E/r'; touch '$E2E/r'; RUN_OUTCOME=rolled_back
        update_problem 1 | grep -q 'previous ones were restored.*DNS may be down'"
    rm -f "$E2E/r"
    echo 1 > "$E2E/fail_restarts"
    run_script
    check "failed restart: exit 1" [ "$RC" -eq 1 ]
    check "failed restart: files rolled back" cmp -s "$E2E/a_before" "$LOCAL/a_list.conf"
    check "failed restart: Unbound running again" "$E2E/bin/systemctl" is-active
    check "failed restart: blocking works after rollback" [ "$(lookup ads7.example)" == "0.0.0.0" ]
    check "failed restart: no pending-install marker left" [ ! -e "$E2E/fw/config/huge_blocklists/install.pending" ]
    rm -f "$E2E/fail_restarts"
    pid1=$(live_pid)
    run_script
    check "after rollback: identical update is not retried" \
        bash -c "[ $RC -eq 1 ] && grep -q 'Identical to the update that was rolled back' '$E2E/last_run.out'"
    check "after rollback: live Unbound not restarted for it" [ "$(live_pid)" == "$pid1" ]
    run_script --force
    check "after rollback: --force installs the change" [ "$(lookup newads.example)" == "0.0.0.0" ]
    check "after success: rolled-back marker cleared" [ ! -e "$E2E/fw/config/huge_blocklists/rolled_back.sum" ]

    # --- 9b. run SIGKILLed after installing, before restarting ---------------
    echo "killed.example" >> "$E2E/www/a.txt"
    touch "$E2E/kill_on_sync"
    run_script
    check "SIGKILL mid-install: run died" [ "$RC" -eq 137 ]
    check "SIGKILL mid-install: pending marker left" [ -e "$E2E/fw/config/huge_blocklists/install.pending" ]
    run_script
    check "after SIGKILL: next run restores, then reinstalls" \
        bash -c "[ $RC -eq 0 ] && grep -q 'interrupted while installing' '$E2E/last_run.out'"
    check "after SIGKILL: new list live" [ "$(lookup killed.example)" == "0.0.0.0" ]
    check "after SIGKILL: pending marker cleared" [ ! -e "$E2E/fw/config/huge_blocklists/install.pending" ]

    # --- 9b2. stopped (TERM) while the new lists are being verified ----------
    # Undone at once. Before, unverified lists stayed live until the next run.
    echo "termed.example" >> "$E2E/www/a.txt"
    cp "$LOCAL/a_list.conf" "$E2E/a_before"
    pid1=$(live_pid)
    touch "$E2E/slow_live"
    start_script
    wait_for_restart "$pid1"
    kill -TERM "$SCRIPT_PID"; wait "$SCRIPT_PID"; RC=$?
    rm -f "$E2E/slow_live"
    check "TERM while verifying: files restored before it exits" \
        bash -c "[ $RC -eq 130 ] && cmp -s '$E2E/a_before' '$LOCAL/a_list.conf' && [ ! -e '$E2E/fw/config/huge_blocklists/install.pending' ]"
    check "TERM while verifying: Unbound runs the restored lists" \
        bash -c "[ \"\$(dig +short -p 8953 @127.0.0.1 ads7.example)\" == 0.0.0.0 ] && [ \"\$(dig +time=1 +tries=1 +short -p 8953 @127.0.0.1 termed.example)\" != 0.0.0.0 ]"

    # --- 9b3. SIGKILLed while verifying, and the next run stops early --------
    # It restores the files; Unbound must be restarted on them although nothing is
    # installed. Before, it went on with the unverified lists (or stayed crashed).
    pid1=$(live_pid)
    touch "$E2E/slow_live"
    start_script
    wait_for_restart "$pid1"
    kill -9 "$SCRIPT_PID"; wait "$SCRIPT_PID" 2>/dev/null
    rm -f "$E2E/slow_live"
    sleep 2   # the orphaned dig
    check "SIGKILL while verifying: the unverified list is live" [ "$(lookup termed.example)" == "0.0.0.0" ]
    cp "$E2E/fw/config/blocklists.env" "$E2E/env.kept"
    echo "# nothing enabled" > "$E2E/fw/config/blocklists.env"
    run_script
    check "early stop after a recovery: exit 1, files restored" \
        bash -c "[ $RC -eq 1 ] && cmp -s '$E2E/a_before' '$LOCAL/a_list.conf'"
    check "early stop after a recovery: Unbound restarted on the restored files" \
        bash -c "[ \"\$(dig +time=1 +tries=1 +short -p 8953 @127.0.0.1 termed.example)\" != 0.0.0.0 ] && [ ! -e '$E2E/fw/config/huge_blocklists/restart.pending' ]"
    cp "$E2E/env.kept" "$E2E/fw/config/blocklists.env"
    run_script
    check "after it: the update is installed" [ "$(lookup termed.example)" == "0.0.0.0" ]

    # --- 9b4. SIGKILLed after Unbound was verified, before the cache ----------
    # The next run must not undo a good install, nor bring the older version back from
    # the cache (--only, or a failed download).
    echo "late.example" >> "$E2E/www/a.txt"
    touch "$E2E/kill_on_cache"
    run_script
    check "SIGKILL after verify: run died with the new list live" \
        bash -c "[ $RC -eq 137 ] && [ \"\$(dig +short -p 8953 @127.0.0.1 late.example)\" == 0.0.0.0 ]"
    pid1=$(live_pid)
    run_script --only list_b
    check "SIGKILL after verify: next run keeps the verified list, no restart" \
        bash -c "[ $RC -eq 0 ] && grep -q '\"late.example' '$LOCAL/a_list.conf' && [ '$(live_pid)' == '$pid1' ] && [ ! -e '$E2E/fw/config/huge_blocklists/install.pending' ]"

    # --- 9b5. names the user allowed ------------------------------------------
    # A listed name that is also allowed is defined twice, and Unbound keeps only one: with
    # some file orders the allow was ignored, with others it held but, if the name was the
    # first of its list, failed the config test of every later update.
    local allow
    for allow in 00-blocktop-allow.conf zzz-mine.conf; do
        printf 'server:\n    local-zone: "ADS1.example." static\n    local-zone: "trk7.example" transparent\n' > "$LOCAL/$allow"
        echo "with-$allow.example" >> "$E2E/www/a.txt"
        run_script
        check "allowed names ($allow): updates still install" \
            bash -c "[ $RC -eq 0 ] && [ \"\$(dig +short -p 8953 @127.0.0.1 with-$allow.example)\" == 0.0.0.0 ]"
        check "allowed names ($allow): the allow holds, the rest of the list still blocks" \
            bash -c "[ -z \"\$(dig +short -p 8953 @127.0.0.1 ads1.example)\" ] && ! grep -q '\"trk7.example' '$LOCAL/zz_list.conf' && [ \"\$(dig +short -p 8953 @127.0.0.1 ads2.example)\" == 0.0.0.0 ]"
        rm -f "$LOCAL/$allow"
        run_script
        check "allowed names ($allow): blocked again once the allow is gone" [ "$(lookup ads1.example)" == "0.0.0.0" ]
    done

    # --- 9c. run SIGKILLed during the config test ---------------------------
    echo "killed2.example" >> "$E2E/www/a.txt"
    touch "$E2E/slow_dig"
    start_script
    wait_for_test_unbound
    kill -9 "$SCRIPT_PID"; wait "$SCRIPT_PID" 2>/dev/null
    rm -f "$E2E/slow_dig"
    sleep 4   # let the orphaned (slowed-down) dig finish; it holds the lock fd
    check "SIGKILL in config test: test Unbound left behind" [ -n "$(test_unbound_pids)" ]
    # A v3.0-style partial temp file that Unbound would load as config.
    printf '# Generated by update_dns.sh - DO NOT EDIT MANUALLY\nserver:\n    local-zone: "trunc' > "$LOCAL/a_list.conf.tmp.4242"
    run_script
    check "after SIGKILL in test: next run succeeds" [ "$RC" -eq 0 ]
    check "after SIGKILL in test: stale test Unbound stopped" [ -z "$(test_unbound_pids)" ]
    check "after SIGKILL in test: stale work dir removed" \
        [ "$(find "$E2E/fw/tmp" -maxdepth 1 -name 'unbound_update.*' | wc -l)" -eq 0 ]
    check "after SIGKILL in test: partial temp file removed" [ ! -e "$LOCAL/a_list.conf.tmp.4242" ]
    check "after SIGKILL in test: update applied" [ "$(lookup killed2.example)" == "0.0.0.0" ]

    # --- 9c2. memory runs out during the config test --------------------------
    # The kernel must pick the test, not the live Unbound (DNS for the whole network).
    echo "oom.example" >> "$E2E/www/a.txt"
    cp "$LOCAL/a_list.conf" "$E2E/a_before"
    pid1=$(live_pid)
    touch "$E2E/slow_dig"
    start_script
    wait_for_test_unbound
    local test_pid
    test_pid=$(test_unbound_pids)
    check "out of memory: the test Unbound is stopped first" \
        bash -c "[ \"\$(cat /proc/$test_pid/oom_score_adj)\" -eq 1000 ] && [ \"\$(cat /proc/$SCRIPT_PID/oom_score_adj)\" -lt 1000 ]"
    kill -9 "$test_pid"   # what the kernel does
    wait "$SCRIPT_PID"; RC=$?
    rm -f "$E2E/slow_dig"
    check "out of memory: exit 1, and the log says why" \
        bash -c "[ $RC -eq 1 ] && grep -q 'memory ran out' '$E2E/last_run.out'"
    check "out of memory: files and live Unbound untouched" \
        bash -c "cmp -s '$E2E/a_before' '$LOCAL/a_list.conf' && [ '$(live_pid)' == '$pid1' ]"

    # --- 9d. SIGHUP (SSH session dropped) does not abort the update ---------
    echo "hup.example" >> "$E2E/www/a.txt"
    touch "$E2E/slow_dig"
    start_script
    wait_for_test_unbound
    kill -HUP "$SCRIPT_PID"
    wait "$SCRIPT_PID"; RC=$?
    rm -f "$E2E/slow_dig"
    check "SIGHUP: run completes" [ "$RC" -eq 0 ]
    check "SIGHUP: update applied" [ "$(lookup hup.example)" == "0.0.0.0" ]

    # --- 9e. a typo in blocklists.env never deletes a list ------------------
    cp "$E2E/fw/config/blocklists.env" "$E2E/env.good"
    sed -i 's/^list_b|http/list_b|htp/' "$E2E/fw/config/blocklists.env"
    run_script
    check "env typo: exit 2 and reported" bash -c "[ $RC -eq 2 ] && grep -q 'invalid line' '$E2E/last_run.out'"
    check "env typo: list file kept" [ -e "$LOCAL/zz_list.conf" ]
    check "env typo: list still blocking" [ "$(lookup trk5.example)" == "0.0.0.0" ]
    check "env typo: cached copy kept" [ -s "$E2E/fw/config/huge_blocklists/cache/list_b.domains" ]
    cp "$E2E/env.good" "$E2E/fw/config/blocklists.env"

    # --- 9f. changed URL is a different list: no shrink check ---------------
    make_hosts "$E2E/www/a_small.txt" 120 small
    sed -i 's|/a.txt|/a_small.txt|' "$E2E/fw/config/blocklists.env"
    run_script
    check "URL change: smaller replacement list accepted" \
        bash -c "[ $RC -eq 0 ] && grep -q 'URL changed' '$E2E/last_run.out' && [ \"\$(dig +short -p 8953 @127.0.0.1 small7.example)\" == 0.0.0.0 ]"
    cp "$E2E/env.good" "$E2E/fw/config/blocklists.env"
    run_script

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
    run_script --install-cron "every day at four am"
    check "install-cron: a schedule cron would refuse is not saved" \
        bash -c "[ $RC -eq 1 ] && grep -q '^30 3 ' '$E2E/fw/config/user_crontab' && grep -q '^30 3 ' '$E2E/cron/pi'"
    run_script --install-cron
    check "install-cron: re-running replaces instead of duplicating" [ "$(grep -c update_dns.sh "$E2E/fw/config/user_crontab")" -eq 1 ]
    run_script --remove-cron
    check "remove-cron: entries gone, other jobs kept" \
        bash -c "! grep -q update_dns.sh '$E2E/fw/config/user_crontab' '$E2E/cron/pi' && grep -q other.sh '$E2E/cron/pi'"

    # crontab -l failing for another reason than "no crontab" must never be
    # taken as an empty crontab and written back over Firewalla's jobs.
    touch "$E2E/cron/FAIL_READ"
    run_script --install-cron
    rm -f "$E2E/cron/FAIL_READ"
    check "unreadable live crontab: left untouched" \
        bash -c "grep -q other.sh '$E2E/cron/pi' && ! grep -q update_dns.sh '$E2E/cron/pi'"
    check "unreadable live crontab: persistent entry still saved" grep -q update_dns.sh "$E2E/fw/config/user_crontab"
    check "user_crontab: no temp files left" [ -z "$(find "$E2E/fw/config" -maxdepth 1 -name '.user_crontab.*')" ]

    # --- 15. switching off every list ---------------------------------------
    local env="$E2E/fw/config/blocklists.env"
    printf 'list_a|http://127.0.0.1:18080/a.txt|a_list.conf\nlist_b|http://127.0.0.1:18080/b.txt|zz_list.conf\n' > "$env"
    run_script
    check "all off: both lists are installed to start with" bash -c "[ $RC -eq 0 ] && [ -f '$LOCAL/a_list.conf' ] && [ -f '$LOCAL/zz_list.conf' ]"
    cp "$env" "$E2E/env.on"
    : > "$env"
    run_script
    check "emptied blocklists.env: refused, lists stay" bash -c "[ $RC -eq 1 ] && [ -f '$LOCAL/a_list.conf' ] && [ -f '$LOCAL/zz_list.conf' ]"
    sed 's/^/# /' "$E2E/env.on" | head -n 1 > "$env"
    run_script
    check "cut-short blocklists.env: refused, lists stay" bash -c "[ $RC -eq 1 ] && [ -f '$LOCAL/a_list.conf' ] && [ -f '$LOCAL/zz_list.conf' ]"
    check "and the log says how to remove them" grep -q 'put a # in front' "$E2E/last_run.out"
    sed 's/^/# /' "$E2E/env.on" > "$env"
    pid1=$(live_pid)
    run_script --dry-run
    check "all commented out, dry run: nothing removed" bash -c "[ $RC -eq 0 ] && [ -f '$LOCAL/a_list.conf' ]"
    run_script
    check "all commented out: the lists are removed" bash -c "[ $RC -eq 0 ] && [ ! -e '$LOCAL/a_list.conf' ] && [ ! -e '$LOCAL/zz_list.conf' ]"
    check "all commented out: Unbound restarted without them" bash -c "[ '$(live_pid)' != '$pid1' ] && [ '$(lookup ads7.example)' != 0.0.0.0 ]"
    check "all commented out: your own files stay" [ -f "$LOCAL/unbound_custom.conf" ]
    cp "$E2E/env.on" "$env"
    run_script
    check "switched on again: installed again" bash -c "[ $RC -eq 0 ] && [ '$(lookup ads7.example)' == 0.0.0.0 ]"

    # --- 16. uninstall ------------------------------------------------------
    local state="$E2E/fw/config/huge_blocklists" cron="$E2E/fw/config/user_crontab"
    printf 'server:\n    local-zone: "mine.example." always_null\n' > "$LOCAL/00-mine.conf"
    echo '5 5 * * * /home/pi/other.sh' > "$cron"
    cp "$cron" "$E2E/cron/pi"
    run_script --install-cron
    echo keep > "$state/legacy/unbound_custom.conf.backup.1"
    pid1=$(live_pid)
    installed() { [[ -f "$LOCAL/a_list.conf" && -f "$LOCAL/zz_list.conf" ]]; }
    scheduled() { grep -q update_dns.sh "$cron" && grep -q update_dns.sh "$E2E/cron/pi"; }
    unscheduled() { ! grep -q update_dns.sh "$cron" && ! grep -q update_dns.sh "$E2E/cron/pi" && grep -q other.sh "$cron" && grep -q other.sh "$E2E/cron/pi"; }

    run_script --uninstall --dry-run
    check "uninstall, dry run: names the lists and changes nothing" \
        bash -c "[ $RC -eq 0 ] && grep -q 'zz_list.conf' '$E2E/last_run.out' && [ '$(live_pid)' == '$pid1' ]"
    check "uninstall, dry run: lists and schedule are still there" eval 'installed && scheduled'
    run_script --uninstall < /dev/null
    check "uninstall without a terminal needs --yes" bash -c "[ $RC -eq 1 ] && grep -q -- '--yes' '$E2E/last_run.out'"
    check "and nothing was changed" eval 'installed && scheduled'
    run_script --yes
    check "--yes without --uninstall is refused" eval "[ $RC -eq 1 ] && installed"

    touch "$E2E/cron/FAIL_READ"
    run_script --uninstall --yes
    rm -f "$E2E/cron/FAIL_READ"
    check "uninstall: a schedule that may still run stops it, lists stay" eval "[ $RC -eq 1 ] && installed"
    run_script --install-cron

    # Unbound does not come back without the lists: put back, but the schedule stays gone.
    echo 1 > "$E2E/fail_restarts"
    run_script --uninstall --yes
    rm -f "$E2E/fail_restarts"
    check "uninstall, restart fails: the lists are put back" eval "[ $RC -eq 1 ] && installed && unscheduled"
    check "uninstall, restart fails: still blocking" [ "$(lookup ads7.example)" == "0.0.0.0" ]
    check "uninstall, restart fails: says that only the schedule is gone" grep -q 'Only the schedule is gone' "$E2E/last_run.out"

    # Killed in the middle: the next --uninstall finishes the job.
    touch "$E2E/kill_on_sync"
    run_script --uninstall --yes
    check "uninstall killed half-way: marked as interrupted" [ -f "$state/install.pending" ]

    # A v2 include: of a list that is about to go would stop Unbound from starting.
    echo "include: $LOCAL/a_list.conf" >> "$LOCAL/unbound_custom.conf"
    echo 'lists_update|1797000000' > "$state/notify_sent"
    run_script --uninstall --yes
    check "uninstall: success" [ "$RC" -eq 0 ]
    check "uninstall: lists gone, your own files stay" \
        bash -c "[ ! -e '$LOCAL/a_list.conf' ] && [ ! -e '$LOCAL/zz_list.conf' ] && [ -f '$LOCAL/unbound_custom.conf' ] && [ -f '$LOCAL/00-mine.conf' ]"
    check "uninstall: include: of a removed list is gone too" bash -c "! grep -q 'include:' '$LOCAL/unbound_custom.conf' && grep -q 'forward-zone' '$LOCAL/unbound_custom.conf'"
    check "uninstall: Unbound runs without the lists, with your own zones" \
        bash -c "[ '$(lookup ads7.example)' != 0.0.0.0 ] && [ '$(lookup mine.example)' == 0.0.0.0 ]"
    check "uninstall: only this script's schedule is gone" unscheduled
    check "uninstall: of the state only the user's old backups stay" [ "$(cd "$state" && find . -type f | sort | tr '\n' ' ')" == "$(cd "$state" && find ./legacy -type f | sort | tr '\n' ' ')" ]
    check "uninstall: log rotation gone, blocklists.env stays" bash -c "[ ! -e '$E2E/logrotate/unbound_update' ] && [ -s '$env' ]"
    check "uninstall: says what stays" grep -q "$env" "$E2E/last_run.out"
    rm -rf "$state"
    pid1=$(live_pid)
    run_script --uninstall --yes
    check "uninstall twice: nothing to do, Unbound not restarted, no folder left" \
        bash -c "[ $RC -eq 0 ] && [ '$(live_pid)' == '$pid1' ] && [ ! -e '$state' ]"
    run_script
    check "installed again after an uninstall" bash -c "[ $RC -eq 0 ] && [ '$(lookup ads7.example)' == 0.0.0.0 ]"

    # The question itself, on a real terminal.
    local answer
    for answer in n y; do
        start_on_terminal "$answer" --uninstall
        if [[ "$answer" == n ]]; then
            check "uninstall, answer n: nothing changed" eval "[ $RC -eq 0 ] && installed"
        else
            check "uninstall, answer y: removed" eval "[ $RC -eq 0 ] && ! installed"
        fi
    done

    if (( FAIL > 0 )); then
        echo "--- last run output ---"
        cat "$E2E/last_run.out"
    fi
}

# =============================================================================
# Machine interface tests (--status --json, --list-env, --validate,
# --check-url, --only, --progress). Need python3 and curl; the update runs
# need root. No Unbound: systemctl is stubbed as "not running", so lists are
# installed but nothing is restarted.
# =============================================================================

# jcheck FILE EXPR - EXPR (python, with the parsed JSON as d) is true.
jcheck() {
    python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2]) else 1)' "$1" "$2" 2> /dev/null
}

interface_tests() {
    echo "# Machine interface (JSON and progress options)"
    if ! command -v python3 > /dev/null || ! command -v curl > /dev/null; then
        echo "  skipped: needs python3 and curl"
        return 0
    fi
    local t http_pid port=18081 i rc ph run_view scan_view b_before
    t=$(mktemp -d)
    mkdir -p "$t/www" "$t/fw/config/unbound_local" "$t/bin"
    {
        echo "# hosts"
        for (( i = 1; i <= 300; i++ )); do echo "0.0.0.0 ads$i.example"; done
    } > "$t/www/a.txt"
    for (( i = 1; i <= 200; i++ )); do echo "trk$i.example CNAME ."; done > "$t/www/b.txt"
    echo '<!DOCTYPE html><html><body>nope</body></html>' > "$t/www/html.txt"
    printf 'a.example\nb.example\n' > "$t/www/short.txt"
    # shellcheck disable=SC2016  # the stub expands $1 itself
    printf '#!/bin/bash\ncase "$1" in is-active) exit 3 ;; is-failed) exit 1 ;; *) exit 0 ;; esac\n' > "$t/bin/systemctl"
    chmod +x "$t/bin/systemctl"
    (cd "$t/www" && exec python3 -m http.server "$port" --bind 127.0.0.1 > /dev/null 2>&1) &
    http_pid=$!
    for _ in $(seq 1 50); do
        curl -s -o /dev/null "http://127.0.0.1:$port/" && break
        sleep 0.1
    done

    # iscript ARGS... - the script against the temp tree (stdout to $t/out, stderr to $t/err),
    # stopped after ITIMEOUT seconds (default 900). IENV=NAME=VALUE overrides one setting,
    # including the ones fixed here.
    iscript() {
        timeout "${ITIMEOUT:-900}" env PATH="$t/bin:$PATH" NO_PROXY="127.0.0.1" no_proxy="127.0.0.1" FW_HOME="$t/fw" \
            UNBOUND_BIN=/nonexistent LOG_FILE="$t/update.log" LOCK_FILE="$t/update.lock" LOGROTATE_CONF="$t/logrotate/unbound_update" \
            FILE_OWNER="$(id -u):$(id -g)" RETRY_DELAY=0 MAX_RETRIES=1 ${IENV:+"$IENV"} \
            bash "$SCRIPT" "$@" > "$t/out" 2> "$t/err"
    }

    # --- --list-env / --validate ----------------------------------------------
    iscript --list-env --env "$REPO_DIR/blocklists.env"; rc=$?
    check "list-env: success on the shipped blocklists.env" [ "$rc" -eq 0 ]
    check "list-env: one active list and the commented lists as 'disabled'" \
        jcheck "$t/out" "d['schema']==1 and d['enabled']==1 and sum(l['kind']=='list' for l in d['lines'])==1 and sum(l['kind']=='disabled' for l in d['lines'])>=7"
    check "list-env: lists carry name, url, output and description" \
        jcheck "$t/out" "all(l['name'] and l['url'].startswith('http') and l['output'].endswith('.conf') for l in d['lines'] if l['kind'] in ('list','disabled')) and any(l['description'] for l in d['lines'] if l['kind']=='disabled')"

    cat > "$t/bad.env" << 'ENVEOF'
good|https://example.com/a.txt|good.conf
bad name|https://example.com/b|b.conf
x|ftp://example.com/b|x.conf
good|https://example.com/c|c.conf
y|https://example.com/c|../etc.conf
z|https://example.com/c|unbound_local.conf
no pipes at all
# off|https://example.com/d|d.conf
ENVEOF
    iscript --validate --env "$t/bad.env"; rc=$?
    check "validate: invalid lines give exit 2" [ "$rc" -eq 2 ]
    check "validate: reports every bad line with its line number" \
        jcheck "$t/out" "d['ok'] is False and d['enabled']==1 and [e['line'] for e in d['errors']]==[2,3,4,5,6,7]"
    iscript --validate --env "$REPO_DIR/blocklists.env"; rc=$?
    check "validate: the shipped blocklists.env is valid (exit 0)" [ "$rc" -eq 0 ]
    iscript --validate --env "$t/does-not-exist"; rc=$?
    check "validate: unreadable file gives exit 1" [ "$rc" -eq 1 ]
    iscript --validate --progress; rc=$?
    check "--progress is refused outside an update run" [ "$rc" -eq 1 ]
    iscript --list-env --json; rc=$?
    check "--json is refused outside --status" [ "$rc" -eq 1 ]

    # A real run and --list-env/--validate must accept exactly the same lines.
    run_view=$(FW_HOME="$t/fw" ENV_FILE="$t/bad.env" bash -c '
        source "$1"; set +e
        LOGGING_ENABLED=false; JSON_MODE=true
        parse_env_file
        echo "${LIST_NAMES[*]}|$ENV_ERRORS"' _ "$SCRIPT")
    scan_view=$(FW_HOME="$t/fw" bash -c '
        source "$1"; set +e
        scan_env "$2"
        names=""
        for i in "${!SC_KIND[@]}"; do
            [[ "${SC_KIND[$i]}" == list ]] && names+="${names:+ }${SC_NAME[$i]}"
        done
        echo "$names|$SC_ERRORS"' _ "$SCRIPT" "$t/bad.env")
    check "validate/list-env accept exactly the lines a run accepts" [ "$run_view" == "$scan_view" ]

    # --- lists the server calls unchanged ---------------------------------------
    if [[ $EUID -eq 0 ]]; then
        # A server with ETag and Last-Modified. $t/cond/mode: which of them it sends.
        mkdir -p "$t/cond"
        python3 -I -c '
import email.utils, hashlib, http.server, os, sys
root = sys.argv[1]
class Lists(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = root + self.path
        body = open(path, "rb").read()
        mode = open(root + "/mode").read().strip()
        etag = chr(34) + hashlib.sha1(body).hexdigest() + chr(34)
        if mode == "odd":
            etag = "no quotes"
        modified = email.utils.formatdate(os.stat(path).st_mtime, usegmt=True)
        sent = (self.headers.get("If-None-Match"), self.headers.get("If-Modified-Since"))
        same = sent == (etag, None) if mode == "etag" else sent == (None, modified) if mode == "time" else False
        self.send_response(304 if same else 200)
        if mode in ("etag", "odd"):
            self.send_header("ETag", etag)
        if mode == "time":
            self.send_header("Last-Modified", modified)
        self.end_headers()
        if not same:
            self.wfile.write(body)
        open(root + "/log", "a").write("304\n" if same else "200\n")
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", 18085), Lists).serve_forever()' "$t/cond" &
        local cond_pid=$! cache="$t/fw/config/huge_blocklists/cache" conf_file="$t/fw/config/unbound_local/c.conf"
        cp "$t/www/a.txt" "$t/cond/c.txt"
        echo etag > "$t/cond/mode"
        echo "c|http://127.0.0.1:18085/c.txt|c.conf" > "$t/fw/config/blocklists.env"
        sleep 0.5
        # answers ARGS... - run the update, print the server's answer and the exit status.
        answers() { : > "$t/cond/log"; iscript "$@"; echo "$(tr '\n' ' ' < "$t/cond/log")$?"; }
        check "unchanged: the first run downloads" [ "$(answers)" == "200 0" ]
        cp "$conf_file" "$t/cond/first.conf"
        check "unchanged: the next one does not" [ "$(answers --progress)" == "304 0" ]
        check "unchanged: says so, also to other tools" \
            bash -c "grep -q 'c: 300 domains, not changed since the last download' '$t/out' && grep -q '\"state\":\"ok\",\"domains\":300,\"prev\":300,\"unchanged\":1' '$t/out'"
        check "unchanged: list stays as it is, and counts as updated" \
            bash -c "cmp -s '$conf_file' '$t/cond/first.conf' && grep -q '^c|[1-9][0-9]*|300|[0-9]*|ok' '$t/fw/config/huge_blocklists/state'"
        echo "0.0.0.0 more.example" >> "$t/cond/c.txt"
        check "unchanged: a change is downloaded" [ "$(answers)" == "200 0" ]
        check "unchanged: and installed" grep -q more.example "$conf_file"
        check "unchanged: then no download again" [ "$(answers)" == "304 0" ]
        check "unchanged: --force downloads" [ "$(answers --force)" == "200 0" ]
        check "unchanged: --only downloads" [ "$(answers --only c)" == "200 0" ]
        check "unchanged: another ALLOW_TLD downloads" [ "$(IENV=ALLOW_TLD=true answers)" == "200 0" ]
        answers > /dev/null
        touch -d '6 days ago' "$cache/c.tag"
        check "unchanged: 6 days after the last download still none" [ "$(answers)" == "304 0" ]
        check "unchanged: which is remembered" [ -n "$(find "$cache/c.tag" -mtime +5)" ]
        touch -d '7 days ago' "$cache/c.tag"
        check "unchanged: a full download once a week" [ "$(answers)" == "200 0" ]
        rm "$cache/c.domains"
        check "unchanged: a lost copy is downloaded" [ "$(answers)" == "200 0" ]
        cp "$t/cond/c.txt" "$t/cond/d.txt"
        sed -i 's/c\.txt/d.txt/' "$t/fw/config/blocklists.env"
        check "unchanged: another URL is downloaded, even with the same ETag" [ "$(answers)" == "200 0" ]
        # Last-Modified alone: not trusted while the file is younger than a minute.
        echo time > "$t/cond/mode"
        check "unchanged by time: first run downloads" [ "$(answers)" == "200 0" ]
        check "unchanged by time: a file that just changed is downloaded again" [ "$(answers)" == "200 0" ]
        touch -d '2 hours ago' "$t/cond/d.txt"
        answers > /dev/null
        check "unchanged by time: an older one is not" [ "$(answers)" == "304 0" ]
        echo odd > "$t/cond/mode"
        touch "$t/cond/d.txt"
        check "unchanged: an ETag that is none is not used" bash -c "[ '$(answers)' == '200 0' ] && [ ! -e '$cache/c.tag' ]"
        check "unchanged: no header files left" [ -z "$(find "$t/fw" -name '*.head')" ]
        kill "$cond_pid" 2> /dev/null; wait "$cond_pid" 2> /dev/null
        rm -rf "$t/fw/config/huge_blocklists" "$conf_file" "$t/fw/config/blocklists.env"
    fi

    # --- --check-url ----------------------------------------------------------
    iscript --check-url "http://127.0.0.1:$port/a.txt"; rc=$?
    check "check-url: a good list is usable (exit 0)" [ "$rc" -eq 0 ]
    check "check-url: reports format, domains and a sample" \
        jcheck "$t/out" "d['ok'] and d['domains']==300 and d['formats']=={'hosts':300} and len(d['sample'])==5"
    iscript --check-url "http://127.0.0.1:$port/html.txt"; rc=$?
    check "check-url: an HTML page is rejected (exit 2)" bash -c "[ $rc -eq 2 ] && grep -q '\"html\":true' '$t/out'"
    iscript --check-url "http://127.0.0.1:$port/short.txt"; rc=$?
    check "check-url: too few domains is rejected (exit 2)" bash -c "[ $rc -eq 2 ] && grep -q 'minimum' '$t/out'"
    iscript --check-url "http://127.0.0.1:$port/missing.txt"; rc=$?
    check "check-url: a 404 is rejected (exit 2)" bash -c "[ $rc -eq 2 ] && grep -q 'download failed' '$t/out'"
    iscript --check-url "ftp://example.com/x"; rc=$?
    check "check-url: only http(s) URLs (exit 2)" [ "$rc" -eq 2 ]
    check "check-url: installs nothing and leaves no work files" \
        bash -c "[ -z \"\$(ls -A '$t/fw/config/unbound_local')\" ] && [ -z \"\$(ls -A '$t/fw/tmp' 2>/dev/null)\" ]"

    # A server that accepts and never answers: CHECK_MAX_TIME (blocktop sets it to stay
    # inside its own timeout) must end the check, not curl's 600 s default.
    python3 -I -c $'import socket\ns = socket.socket()\ns.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)\ns.bind(("127.0.0.1", 18082))\ns.listen(8)\nheld = []\nwhile True:\n    held.append(s.accept()[0])' &
    local hang_pid=$! started
    sleep 0.5
    started=$SECONDS
    ( export CHECK_MAX_TIME=2; ITIMEOUT=30 iscript --check-url http://127.0.0.1:18082/never ); rc=$?
    check "check-url: CHECK_MAX_TIME ends a check against a server that never answers" \
        bash -c "[ $rc -eq 2 ] && [ $((SECONDS - started)) -lt 20 ] && grep -q 'download failed' '$t/out'"
    kill "$hang_pid" 2> /dev/null; wait "$hang_pid" 2> /dev/null
    # A server that never stops sending, without a Content-Length: only the size limit
    # keeps it from filling the disk.
    python3 -I -c $'import socket\ns = socket.socket()\ns.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)\ns.bind(("127.0.0.1", 18083))\ns.listen(8)\nwhile True:\n    c = s.accept()[0]\n    try:\n        c.recv(4096); c.sendall(b"HTTP/1.0 200 OK\\r\\n\\r\\n")\n        while True: c.sendall(b"0.0.0.0 ads.example\\n" * 4096)\n    except OSError: pass' &
    hang_pid=$!
    sleep 0.5
    IENV=CHECK_MAX_MB=2 ITIMEOUT=60 iscript --check-url http://127.0.0.1:18083/endless; rc=$?
    check "check-url: an endless download stops at CHECK_MAX_MB" \
        bash -c "[ $rc -eq 2 ] && grep -q 'larger than CHECK_MAX_MB' '$t/out'"
    if [[ $EUID -eq 0 ]]; then
        mkdir -p "$t/fw/config"
        echo "endless|http://127.0.0.1:18083/endless|endless.conf" > "$t/fw/config/blocklists.env"
        IENV=MAX_LIST_MB=2 ITIMEOUT=60 iscript; rc=$?
        check "update: an endless download stops at MAX_LIST_MB" \
            bash -c "[ $rc -eq 2 ] && grep -q 'larger than MAX_LIST_MB' '$t/out'"
        rm -rf "$t/fw/config/huge_blocklists"
    fi
    kill "$hang_pid" 2> /dev/null; wait "$hang_pid" 2> /dev/null
    ( export WORK_BASE=/nonexistent/work TMPDIR=/nonexistent/tmp; iscript --check-url "http://127.0.0.1:$port/a.txt" ); rc=$?
    check "check-url: no work dir still answers with a JSON error (exit 1)" \
        bash -c "[ $rc -eq 1 ] && python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d[\"ok\"] is False and d[\"error\"]' '$t/out'"

    # --- number settings: checked before anything runs ----------------------------
    # As raw arithmetic, VERIFY_TIMEOUT=2m skipped the wait and rolled back every good
    # update, CONFIG_TEST_TIMEOUT=1.5 skipped the config test, MIN_ENTRIES=abc died under
    # set -u, MAX_SHRINK_PERCENT=150 turned the shrink check off.
    local bad
    for bad in VERIFY_TIMEOUT=2m CONFIG_TEST_TIMEOUT=1.5 MIN_ENTRIES=abc MAX_SHRINK_PERCENT=150 \
               STALE_DAYS=-1 CONFIG_TEST_PORT=70000 MAX_RETRIES=0 CHECK_MAX_TIME=x UNBOUND_PORT=dns \
               RETRY_DELAY=5s; do
        IENV="$bad" iscript --status --json; rc=$?
        check "numbers: ${bad%%=*}='${bad#*=}' is refused before anything runs (exit 1)" \
            bash -c "[ $rc -eq 1 ] && [ ! -s '$t/out' ] && grep -q '${bad%%=*} must be' '$t/err'"
    done
    ( export VERIFY_TIMEOUT=' 090 ' UNBOUND_PORT=8953; IENV=RETRY_DELAY=0.5 iscript --status --json ); rc=$?
    check "numbers: spaces, leading zeros and a fractional RETRY_DELAY are fine (090 is ninety)" \
        bash -c "[ $rc -eq 0 ] && grep -q '\"port\":8953' '$t/out'"

    # --- updates (root) -------------------------------------------------------
    if [[ $EUID -ne 0 ]]; then
        echo "  skipped (needs root): --only, --progress and --status --json during a run"
        kill "$http_pid" 2> /dev/null
        rm -rf "$t"
        return 0
    fi
    cat > "$t/fw/config/blocklists.env" << ENVEOF
list_a|http://127.0.0.1:$port/a.txt|a_list.conf
list_b|http://127.0.0.1:$port/b.txt|b_list.conf
ENVEOF
    iscript --status --json
    check "status --json: valid, nothing installed yet" \
        jcheck "$t/out" "d['schema']==1 and d['version'] and d['unbound']['running'] is False and d['running'] is False and [l['name'] for l in d['lists']]==['list_a','list_b']"

    iscript --progress; rc=$?
    check "progress: first run succeeds" [ "$rc" -eq 0 ]
    grep '^##PROGRESS ' "$t/out" | sed 's/^##PROGRESS //' > "$t/events"
    check "progress: every line is valid JSON" \
        python3 -I -c 'import json,sys; [json.loads(l) for l in open(sys.argv[1])]' "$t/events"
    ph=$(python3 -I -c '
import json,sys
seen=[]
for l in open(sys.argv[1]):
    p=json.loads(l)["phase"]
    if p not in seen: seen.append(p)
print(" ".join(seen))' "$t/events")
    check "progress: phases come in order (lock recover fetch build plan test install restart done)" \
        [ "$ph" == "lock recover fetch build plan test install restart done" ]
    check "progress: per-list events carry counts, and the run ends with its outcome" \
        python3 -I -c '
import json,sys
ev=[json.loads(l) for l in open(sys.argv[1])]
ok={e["list"]:e for e in ev if e["phase"]=="fetch" and e.get("state")=="ok"}
assert ok["list_a"]["domains"]==300 and ok["list_b"]["domains"]==200 and ok["list_a"]["n"]==2
assert ev[-1]=={"phase":"done","exit":0,"outcome":"updated","changed":1}, ev[-1]' "$t/events"
    check "progress: planned files are announced" \
        python3 -I -c '
import json,sys
ev=[json.loads(l) for l in open(sys.argv[1])]
items=sorted(e["file"] for e in ev if e["phase"]=="plan" and e.get("state")=="item" and e["action"]=="add")
assert items==["a_list.conf","b_list.conf"], items' "$t/events"

    # Without the flags a run prints what it always did (modulo time stamps and free space).
    local norm='s/^\[[^]]*\] //; s/[0-9]*MB available/NMB available/'
    iscript --force; rc=$?
    check "standalone: a run without --progress prints no ##PROGRESS lines" \
        bash -c "[ $rc -eq 0 ] && ! grep -q '##PROGRESS' '$t/out'"
    sed "$norm" "$t/out" > "$t/plain.norm"
    iscript --force --progress
    grep -v '^##PROGRESS ' "$t/out" | sed "$norm" > "$t/withflag.norm"
    check "standalone: --progress only adds lines, the normal output is unchanged" \
        diff -u "$t/plain.norm" "$t/withflag.norm"

    # --only
    for (( i = 1; i <= 5; i++ )); do
        echo "new$i.example" >> "$t/www/a.txt"
        echo "newtrk$i.example CNAME ." >> "$t/www/b.txt"
    done
    b_before=$(cksum < "$t/fw/config/unbound_local/b_list.conf")
    iscript --only list_a --progress; rc=$?
    check "only: succeeds" [ "$rc" -eq 0 ]
    check "only: the selected list is updated" grep -qi 'new3.example' "$t/fw/config/unbound_local/a_list.conf"
    check "only: other lists stay byte-identical (not downloaded)" \
        bash -c "[ \"\$(cksum < '$t/fw/config/unbound_local/b_list.conf')\" == '$b_before' ] && ! grep -qi newtrk3 '$t/fw/config/unbound_local/b_list.conf'"
    check "only: progress shows the other list as skipped with its cached count" \
        bash -c "grep -q '\"list\":\"list_b\".*\"state\":\"skipped\",\"domains\":200' '$t/out'"
    check "only: the unselected list keeps its last result in the state file" \
        grep -q '^list_b|[0-9]*|200|[0-9]*|ok' "$t/fw/config/huge_blocklists/state"
    iscript --only nope; rc=$?
    check "only: an unknown list stops before anything changes (exit 1)" \
        bash -c "[ $rc -eq 1 ] && [ \"\$(cksum < '$t/fw/config/unbound_local/b_list.conf')\" == '$b_before' ]"
    iscript --only "bad name"; rc=$?
    check "only: names are validated (exit 1)" [ "$rc" -eq 1 ]
    iscript; rc=$?
    check "only: a normal run afterwards brings the other list up to date" \
        bash -c "[ $rc -eq 0 ] && grep -q newtrk3 '$t/fw/config/unbound_local/b_list.conf'"

    # --only must not install an unselected list's old-URL cache under its new URL.
    { cat "$t/www/b.txt"; echo "moved1.example CNAME ."; } > "$t/www/c.txt"
    sed -i "s|/b.txt|/c.txt|" "$t/fw/config/blocklists.env"
    iscript --only list_a; rc=$?
    check "only: an unselected list with a new URL is downloaded, not taken from the old cache" \
        bash -c "[ $rc -eq 0 ] && grep -q moved1 '$t/fw/config/unbound_local/b_list.conf' && grep -q '^# Source: .*/c.txt' '$t/fw/config/unbound_local/b_list.conf'"
    sed -i "s|/c.txt|/b.txt|" "$t/fw/config/blocklists.env"
    iscript; rc=$?
    check "only: back on the old URL, a normal run restores that list" \
        bash -c "[ $rc -eq 0 ] && ! grep -q moved1 '$t/fw/config/unbound_local/b_list.conf'"

    # Leftovers of killed runs: cache temp files and old --check-url work dirs.
    printf 'half' > "$t/fw/config/huge_blocklists/cache/.list_a.domains.tmp.4242"
    mkdir -p "$t/fw/tmp/unbound_check.old111" "$t/fw/tmp/unbound_check.new222"
    touch -d '2 hours ago' "$t/fw/tmp/unbound_check.old111"
    iscript; rc=$?
    check "recovery: a cache temp file of a killed run is removed" \
        bash -c "[ $rc -eq 0 ] && [ ! -e '$t/fw/config/huge_blocklists/cache/.list_a.domains.tmp.4242' ]"
    check "recovery: an old --check-url work dir is removed, a recent one (maybe running) is kept" \
        bash -c "[ ! -e '$t/fw/tmp/unbound_check.old111' ] && [ -d '$t/fw/tmp/unbound_check.new222' ]"
    rm -rf "$t/fw/tmp/unbound_check.new222"

    # A failing list keeps its previous version and says so.
    sed -i "s|b.txt|missing.txt|" "$t/fw/config/blocklists.env"
    iscript --progress; rc=$?
    check "failed list: run ends with exit 2, previous version kept" \
        bash -c "[ $rc -eq 2 ] && grep -q newtrk3 '$t/fw/config/unbound_local/b_list.conf'"
    check "failed list: progress says kept, and the outcome is partial" \
        bash -c "grep -q '\"list\":\"list_b\".*\"state\":\"kept\"' '$t/out' && grep -q '\"phase\":\"done\",\"exit\":2,\"outcome\":\"partial\"' '$t/out'"
    iscript --status --json
    check "status --json: the failed list is reported with its result" \
        jcheck "$t/out" "[l['result'] for l in d['lists'] if l['name']=='list_b'][0].startswith('failed') and d['last_run']['result'].startswith('partial')"
    sed -i "s|missing.txt|b.txt|" "$t/fw/config/blocklists.env"

    # The caller stops reading (blocktop's timeout, a dropped SSH session): the run goes on,
    # and so must its log. tee used to die of SIGPIPE before it wrote the log file.
    : > "$t/update.log"
    env PATH="$t/bin:$PATH" NO_PROXY="127.0.0.1" no_proxy="127.0.0.1" FW_HOME="$t/fw" \
        UNBOUND_BIN=/nonexistent LOG_FILE="$t/update.log" LOCK_FILE="$t/update.lock" \
        FILE_OWNER="$(id -u):$(id -g)" RETRY_DELAY=0 MAX_RETRIES=1 \
        bash "$SCRIPT" --force --progress 2> /dev/null | head -n1 > /dev/null
    check "log: a run whose reader went away still logs to the end" \
        bash -c "grep -q 'Installed a_list.conf' '$t/update.log' && grep -q 'Update completed' '$t/update.log'"

    # A list file that disappears while --status --json runs (a concurrent run removing
    # it) must not cut the JSON short. stat fails for it here.
    echo "list_c|http://127.0.0.1:$port/a.txt|c_list.conf" >> "$t/fw/config/blocklists.env"
    printf '# Generated by update_dns.sh - DO NOT EDIT MANUALLY\nserver:\n' > "$t/fw/config/unbound_local/c_list.conf"
    # shellcheck disable=SC2016  # the stub expands $a itself
    printf '#!/bin/bash\nfor a; do case "$a" in *c_list.conf) exit 1 ;; esac; done\nexec %s "$@"\n' \
        "$(command -v stat)" > "$t/bin/stat"
    chmod +x "$t/bin/stat"
    iscript --status --json; rc=$?
    rm -f "$t/bin/stat" "$t/fw/config/unbound_local/c_list.conf"
    sed -i '/^list_c|/d' "$t/fw/config/blocklists.env"
    check "status --json: a list file vanishing mid-status gives valid JSON (no history for it)" \
        bash -c "[ $rc -eq 0 ] && python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); c=[l for l in d[\"lists\"] if l[\"name\"]==\"list_c\"][0]; assert c[\"last_success\"]==0 and c[\"age_days\"] is None' '$t/out'"

    # A closed terminal sends HUP to every process of the run, not only to bash: curl died
    # of it and the list failed (systemctl: a good update was rolled back).
    printf '#!/bin/bash\nsleep 2\nexec %s "$@"\n' "$(command -v curl)" > "$t/bin/curl"
    chmod +x "$t/bin/curl"
    env PATH="$t/bin:$PATH" NO_PROXY="127.0.0.1" no_proxy="127.0.0.1" FW_HOME="$t/fw" \
        UNBOUND_BIN=/nonexistent LOG_FILE="$t/update.log" LOCK_FILE="$t/update.lock" \
        FILE_OWNER="$(id -u):$(id -g)" RETRY_DELAY=0 MAX_RETRIES=1 \
        setsid bash "$SCRIPT" > "$t/out" 2> "$t/err" &
    local group=$!
    sleep 1
    kill -HUP -- "-$group"
    wait "$group"; rc=$?
    rm -f "$t/bin/curl"
    check "hangup: a closed terminal does not fail the download in progress" \
        bash -c "[ $rc -eq 0 ] && ! grep -q 'Download failed' '$t/out'"

    # The cached copy's URL is renamed into place (a hard link keeps the old content).
    ln "$t/fw/config/huge_blocklists/cache/list_a.url" "$t/url.before"
    sed -i "s|/a.txt|/a.txt?v=2|" "$t/fw/config/blocklists.env"
    iscript; rc=$?
    check "cache: the URL marker is replaced atomically, never truncated in place" \
        bash -c "[ $rc -eq 0 ] && grep -q 'a.txt\$' '$t/url.before' && grep -q 'v=2' '$t/fw/config/huge_blocklists/cache/list_a.url'"
    sed -i "s|/a.txt?v=2|/a.txt|" "$t/fw/config/blocklists.env"

    # An allowed parent covers nothing: subdomains that a list names stay blocked.
    printf 'shop.example\nevil.shop.example\n' >> "$t/www/a.txt"
    printf 'server:\n    local-zone: "shop.example." transparent\n' > "$t/fw/config/unbound_local/00-allow.conf"
    iscript; rc=$?
    check "allow: a listed subdomain of an allowed domain stays blocked" \
        bash -c "[ $rc -eq 0 ] && grep -q '\"evil.shop.example.\"' '$t/fw/config/unbound_local/a_list.conf' && ! grep -q '\"shop.example.\"' '$t/fw/config/unbound_local/a_list.conf'"

    # An output name that is already the user's own file: refused, by --validate too.
    cp "$t/fw/config/blocklists.env" "$t/good.env"
    echo "typo|http://127.0.0.1:$port/a.txt|00-allow.conf" >> "$t/fw/config/blocklists.env"
    iscript --validate; rc=$?
    check "validate: an output file that holds the user's own settings is refused" \
        bash -c "[ $rc -eq 2 ] && grep -q '00-allow.conf already exists' '$t/out'"
    iscript; rc=$?
    check "update: the user's own file is not overwritten (exit 2)" \
        bash -c "[ $rc -eq 2 ] && grep -q transparent '$t/fw/config/unbound_local/00-allow.conf'"
    cp "$t/good.env" "$t/fw/config/blocklists.env"

    # blocklists.env gone, or a typo in --env: not a first run. The template was written
    # and every other installed list removed, with exit 0.
    iscript --env "$t/fw/config/blocklist.env"; rc=$?
    check "missing env: a typo in --env stops the run, lists and cache stay" \
        bash -c "[ $rc -eq 1 ] && [ ! -e '$t/fw/config/blocklist.env' ] && [ -s '$t/fw/config/unbound_local/b_list.conf' ] && [ -s '$t/fw/config/huge_blocklists/cache/list_b.domains' ]"
    mv "$t/fw/config/blocklists.env" "$t/fw/config/blocklists.env.bak.1797000000"
    iscript; rc=$?
    check "missing env: a lost blocklists.env stops the run and names its backup" \
        bash -c "[ $rc -eq 1 ] && [ ! -e '$t/fw/config/blocklists.env' ] && [ -s '$t/fw/config/unbound_local/b_list.conf' ] && grep -q 'bak.1797000000' '$t/out'"
    cp "$t/good.env" "$t/fw/config/blocklists.env"

    # Cron knows neither --env nor ENV_FILE: the entry has to carry the file.
    # shellcheck disable=SC2016  # the stub expands $1 itself
    printf '#!/bin/bash\n[[ "$1" == -u ]] && shift 2\n[[ "$1" == - ]] && { cat > /dev/null; exit 0; }\necho "no crontab" >&2; exit 1\n' > "$t/bin/crontab"
    chmod +x "$t/bin/crontab"
    iscript --install-cron; rc=$?
    check "install-cron: the default blocklists.env is not spelled out" \
        bash -c "[ $rc -eq 0 ] && grep -q -- '--quiet # firewalla-huge-blocklists\$' '$t/fw/config/user_crontab'"
    iscript --install-cron --env "$t/good.env"; rc=$?
    check "install-cron: another --env file is kept in the entry" \
        bash -c "[ $rc -eq 0 ] && grep -q -- '--quiet --env $t/good.env # ' '$t/fw/config/user_crontab' && [ \"\$(wc -l < '$t/fw/config/user_crontab')\" -eq 1 ]"
    iscript --install-cron --env "$t/nope.env"; rc=$?
    check "install-cron: a missing --env file is refused, the old entry stays" \
        bash -c "[ $rc -eq 1 ] && grep -q good.env '$t/fw/config/user_crontab'"

    alert_tests

    if (( FAIL > 0 )); then
        echo "--- last output ---"
        cat "$t/out" "$t/err" 2> /dev/null
        tail -n 20 "$t/update.log" 2> /dev/null
    fi
    kill "$http_pid" 2> /dev/null
    rm -rf "$t"
}

# alert_tests - part of interface_tests (uses its $t, $port and iscript): scheduled runs
# against a local server that stores every message it gets.
alert_tests() {
    local conf="$t/fw/config/blocklists-notify.conf" hport=18082 hook_pid got="$t/hook.jsonl" rc
    local state="$t/fw/config/huge_blocklists" url="http://127.0.0.1:18082/secret-topic"
    echo "# Alerts"
    cat > "$t/hook.py" << 'PYEOF'
import http.server, json, pathlib, sys
base = pathlib.Path(sys.argv[2])
class Hook(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        with open(base / "hook.jsonl", "a") as f:
            f.write(json.dumps({"path": self.path, "headers": dict(self.headers), "body": body}) + "\n")
        status = base / "hook_status"
        code = int(status.read_text()) if status.exists() else 200
        self.send_response(code)
        if code in (301, 302):
            self.send_header("Location", "/moved")
        self.end_headers()
    do_GET = do_POST
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Hook).serve_forever()
PYEOF
    python3 -I "$t/hook.py" "$hport" "$t" & hook_pid=$!
    for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$hport/" && break; sleep 0.1; done
    : > "$got"
    # messages - what was received since the last call: "TITLE/PRIORITY ..."
    messages() {
        python3 -I -c 'import json,sys; print("; ".join("%s/%s" % (d["headers"].get("Title"), d["headers"].get("Priority")) for d in map(json.loads, open(sys.argv[1]))))' "$got"
        cp "$got" "$t/hook.last"; : > "$got"
    }
    last_body() { python3 -I -c 'import json,sys; print(json.loads(open(sys.argv[1]).read().splitlines()[-1])["body"])' "$t/hook.last"; }
    local ok_env="$t/good.env" env="$t/fw/config/blocklists.env"
    cp "$ok_env" "$env"

    iscript --test-notify; rc=$?
    check "alerts: --test-notify without settings says where they go" bash -c "[ $rc -eq 1 ] && grep -q 'NOTIFY_URL in $conf' '$t/out'"
    iscript --status
    check "alerts: --status shows that they are off" grep -q '^Alerts:     off$' "$t/out"
    printf '# my alerts\r\nNOTIFY_URL = "%s"\r\nNOTIFY_TOKEN=tk_abc123\r\n' "$url" > "$conf"
    chmod 644 "$conf"
    iscript --test-notify; rc=$?
    check "alerts: test message arrives (spaces, quotes and CRLF in the file)" \
        [ "$rc:$(messages)" == "0:Firewalla: test from update_dns.sh/default" ]
    check "alerts: the token goes along" grep -q '"Authorization": "Bearer tk_abc123"' "$t/hook.last"
    check "alerts: a settings file everyone can read is pointed out" grep -q "chmod 600 $conf" "$t/out"
    chmod 600 "$conf"
    iscript --status
    check "alerts: --status shows the server, not the topic or token" \
        bash -c "grep -q '^Alerts:     ntfy to http://127.0.0.1:$hport, repeated after 20 h$' '$t/out' && ! grep -qE 'secret|tk_abc' '$t/out'"

    # Several Firewallas: the name says which one it is.
    echo "NOTIFY_NAME = \"Dad's office (2)\"" >> "$conf"
    iscript --test-notify; rc=$?
    check "alerts: the title has the name" [ "$rc:$(messages)" == "0:Firewalla (Dad's office (2)): test from update_dns.sh/default" ]
    IENV="NOTIFY_KIND=webhook" iscript --test-notify
    messages > /dev/null
    last_body > "$t/body.json"
    check "alerts: the webhook JSON has it too" \
        jcheck "$t/body.json" "d['firewalla']==\"Dad's office (2)\" and d['title'].startswith('Firewalla (Dad') and d['source']=='update_dns.sh'"
    sed -i 's/^NOTIFY_NAME.*/NOTIFY_NAME=a: "b", c/' "$conf"
    iscript --test-notify; rc=$?
    check "alerts: a name that can't be used is left out, the message still goes" \
        bash -c "[ '$rc:$(messages)' == '0:Firewalla: test from update_dns.sh/default' ] && grep -q 'WARNING: NOTIFY_NAME' '$t/out'"
    sed -i '/^NOTIFY_NAME/d' "$conf"
    IENV="NOTIFY_KIND=webhook" iscript --test-notify
    messages > /dev/null
    last_body > "$t/body.json"
    check "alerts: no name, no field" jcheck "$t/body.json" "'firewalla' not in d"

    # Everything secret stays off the command line and out of the log.
    cat > "$t/bin/curl" << EOF
#!/bin/bash
printf '%s\\n' "\$*" >> "$t/curl_args"
[[ -f "$t/slow_curl" ]] && sleep 5
exec $(command -v curl) "\$@"
EOF
    chmod +x "$t/bin/curl"

    iscript --quiet; rc=$?
    check "alerts: a good scheduled run sends nothing" bash -c "[ $rc -eq 0 ] && [ ! -s '$got' ]"

    echo 'no pipes at all' >> "$env"
    iscript; rc=$?
    check "alerts: a run by hand sends nothing" bash -c "[ $rc -eq 2 ] && [ ! -s '$got' ]"
    iscript --quiet --dry-run
    iscript --quiet --progress
    check "alerts: neither does a dry run or one driven by another tool" [ ! -s "$got" ]
    iscript --quiet; rc=$?
    check "alerts: invalid lines are reported" [ "$rc:$(messages)" == "2:Firewalla: invalid lines in blocklists.env/high" ]
    iscript --quiet
    check "alerts: not again within the cooldown" [ -z "$(messages)" ]
    sed -i "s/|.*/|$(( $(date +%s) - 21 * 3600 ))/" "$state/notify_sent"
    iscript --quiet
    check "alerts: again after the cooldown" [ "$(messages)" == "Firewalla: invalid lines in blocklists.env/high" ]
    echo "lists_env|$(( $(date +%s) + 999999 ))" > "$state/notify_sent"
    iscript --quiet
    check "alerts: a time saved with a wrong clock does not silence them" [ "$(messages)" == "Firewalla: invalid lines in blocklists.env/high" ]

    # The run stops before it looks at anything: not called solved.
    mv "$env" "$t/env.away"
    iscript --quiet; rc=$?
    check "alerts: a run that stops is reported with its reason" [ "$rc:$(messages)" == "1:Firewalla: blocklist update failed/high" ]
    check "alerts: the reason is in the message" bash -c "grep -q 'does not exist, but lists are installed' <<< '$(last_body)'"
    check "alerts: what could not be checked is still open" grep -q '^lists_env|' "$state/notify_sent"
    cp "$ok_env" "$env"
    echo 500 > "$t/hook_status"
    iscript --quiet; rc=$?
    check "alerts: a server error does not change the result of the run" bash -c "[ $rc -eq 0 ] && grep -q 'Could not send an alert.*HTTP 500' '$t/update.log'"
    check "alerts: tried three times each" [ "$(wc -l < "$got")" -eq 6 ]
    messages > /dev/null
    rm -f "$t/hook_status"
    iscript --quiet
    check "alerts: resolved is sent by the next run" \
        [ "$(messages)" == "Firewalla: resolved: blocklist update failed/default; Firewalla: resolved: invalid lines in blocklists.env/default" ]
    check "alerts: nothing left to remember" [ ! -e "$state/notify_sent" ]

    # Stale: one failed download is none, a week of them is, and so is a list that never came.
    sed -i "s#/b.txt#/gone.txt#" "$env"
    iscript --quiet; rc=$?
    check "alerts: one failed download is not worth a message" bash -c "[ $rc -eq 2 ] && [ ! -s '$got' ]"
    sed -i -E "s/^(list_b)\|[0-9]+/\1|$(( $(date +%s) - 12 * 86400 ))/" "$state/state"
    echo "list_c|http://127.0.0.1:$port/nope.txt|c_list.conf" >> "$env"
    echo 'NOTIFY_KIND=webhook' >> "$conf"
    iscript --quiet
    messages > /dev/null
    last_body > "$t/body.json"
    check "alerts: stale and never downloaded lists, as webhook JSON" \
        jcheck "$t/body.json" "d['key']=='lists_stale' and d['state']=='firing' and d['source']=='update_dns.sh' and 'list_b (12 days: ' in d['message'] and 'list_c (never downloaded: ' in d['message'] and 'list_a' not in d['message']"
    cp "$ok_env" "$env"
    iscript --quiet
    messages > /dev/null
    last_body > "$t/body.json"
    check "alerts: resolved, as webhook JSON" jcheck "$t/body.json" "d['key']=='lists_stale' and d['state']=='resolved'"

    # Another run holds the lock: not a failure.
    ( exec 9> "$t/update.lock"; flock 9; iscript --quiet; echo $? > "$t/rc" )
    check "alerts: another run in progress is no alert" bash -c "[ \"\$(cat '$t/rc')\" == 1 ] && [ ! -s '$got' ]"

    # Stopped on purpose (Ctrl-C, a reboot): not a failure either.
    touch "$t/slow_curl"
    ITIMEOUT=1 iscript --quiet
    rm -f "$t/slow_curl"
    check "alerts: a run that was stopped with TERM is no alert" [ -z "$(messages)" ]

    echo 302 > "$t/hook_status"
    iscript --test-notify; rc=$?
    check "alerts: a redirect is not followed" bash -c "[ $rc -eq 1 ] && [ \"\$(wc -l < '$got')\" -eq 1 ] && grep -q 'put the final address' '$t/out'"
    rm -f "$t/hook_status"; : > "$got"
    check "alerts: URL and token never on a command line" bash -c "[ -s '$t/curl_args' ] && ! grep -qE 'secret|tk_abc' '$t/curl_args'"
    check "alerts: nor in the log" bash -c "! grep -qE 'secret-topic|tk_abc' '$t/update.log'"

    # Settings are data. A bad one is named, never run, and never stops an update.
    # shellcheck disable=SC2016  # the point is that nothing expands it
    printf 'NOTIFY_URL=http://127.0.0.1:%s/$(touch %s/pwned)\n' "$hport" "$t" > "$conf"
    iscript --quiet; rc=$?
    check "alerts: a command in the settings is refused, not executed" \
        bash -c "[ $rc -eq 0 ] && [ ! -e '$t/pwned' ] && grep -q 'Alerts are off: NOTIFY_URL must be' '$t/update.log'"
    printf '%s\nNOTIFY_COOLDOWN_HOURS=soon\n' "$url" > "$conf"
    iscript --status
    check "alerts: a pasted URL without its name is not printed" bash -c "grep -q '^Alerts:     ⚠ ' '$t/out' && ! grep -q secret '$t/out'"
    IENV="NOTIFY_URL=$url" iscript --test-notify
    check "alerts: the environment wins over the file" bash -c "grep -q 'using 20' '$t/out' && [ -s '$got' ]"
    rm -f "$conf" "$t/bin/curl"
    kill "$hook_pid" 2> /dev/null
}

# Runs --self-update against a made-up GitHub: github_api and capped_curl are replaced.
# shellcheck disable=SC2317,SC2329  # functions called by self_update or through check
self_update_tests() {
    local t before
    echo "# Self-update"
    t=$(mktemp -d)
    (
        # unit_tests has sourced the script already.
        mkdir "$t/dir"
        printf '#!/bin/bash\nreadonly SCRIPT_VERSION="%s"\n' "$SCRIPT_VERSION" > "$t/dir/update_dns.sh"
        chmod 750 "$t/dir/update_dns.sh"
        before=$(cat "$t/dir/update_dns.sh")
        script_path() { echo "$t/dir/update_dns.sh"; }
        github_api() {
            case "$1" in
                releases/latest) [[ -n "$TAG" ]] || { echo "curl: (6) Could not resolve host"; return 6; }
                                 printf '{\n  "url": "x",\n  "tag_name": "%s"\n}\n' "$TAG" ;;
                "contents/update_dns.sh?ref=v99.0.1") printf '{"name":"s","sha":"%s","size":1}' "$SHA" ;;
                *) return 22 ;;
            esac
        }
        # The new version arrives in the file after -o.
        capped_curl() { while [[ "$1" != -o ]]; do shift; done; cp "$t/release" "$2"; }
        # attempt EXPECTED_TEXT - self_update in a subshell says EXPECTED_TEXT.
        attempt() { grep -qF -- "$1" <<< "$( (trap cleanup EXIT; self_update) 2>&1)"; }
        same() { [[ "$(cat "$t/dir/update_dns.sh")" == "$before" ]]; }

        TAG="" SHA=""
        check "self-update: GitHub can't be reached" attempt "Could not ask GitHub for the newest release: curl: (6)"
        TAG="v$SCRIPT_VERSION"
        check "self-update: the newest already" attempt "Nothing to do"
        TAG=v1.0.0
        check "self-update: never to an older one" attempt "Nothing to do"
        TAG=v99.0.1
        printf '#!/bin/bash\nreadonly SCRIPT_VERSION="99.0.1"\n' > "$t/release"
        check "self-update: git's checksum" [ "$(blob_id "$t/release")" == "$(git hash-object "$t/release" 2>/dev/null || blob_id "$t/release")" ]
        SHA=0123456789012345678901234567890123456789
        check "self-update: wrong checksum" attempt "does not match GitHub's checksum"
        SHA=""
        check "self-update: no checksum" attempt "does not match GitHub's checksum"
        printf 'readonly SCRIPT_VERSION="99.0.1"\nif\n' > "$t/release"
        SHA=$(blob_id "$t/release")
        check "self-update: not valid bash" attempt "does not contain a valid script"
        printf 'readonly SCRIPT_VERSION="98.0.0"\n' > "$t/release"
        SHA=$(blob_id "$t/release")
        check "self-update: another version than the release" attempt "does not contain a valid script"
        check "self-update: refused, so unchanged" same
        check "self-update: and nothing left behind" [ "$(ls -A "$t/dir")" == update_dns.sh ]
        printf '#!/bin/bash\nreadonly SCRIPT_VERSION="99.0.1"\n' > "$t/release"
        SHA=$(blob_id "$t/release")
        check "self-update: done" attempt "Updated $t/dir/update_dns.sh to 99.0.1"
        check "self-update: new version in place" cmp -s "$t/release" "$t/dir/update_dns.sh"
        check "self-update: mode kept" [ "$(stat -c %a "$t/dir/update_dns.sh")" == 750 ]
        check "self-update: old version kept" [ "$(cat "$t/dir/update_dns.sh.previous")" == "$before" ]
        check "self-update: no other files" [ "$(find "$t/dir" -type f | wc -l)" -eq 2 ]
        mkdir "$t/dir/.git"
        check "self-update: not in a git checkout" attempt "part of a git checkout"
        echo "$PASS $FAIL" > "$t/counts"
    )
    read -r PASS FAIL < "$t/counts" || fail "self-update tests stopped early"
    rm -rf "$t"
}

unit_tests
self_update_tests
interface_tests
[[ "$MODE" == "unit" ]] || e2e_tests

echo
echo "passed: $PASS  failed: $FAIL"
(( FAIL == 0 ))
