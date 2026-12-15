#!/usr/bin/env bash
# mode_check section 6: resource reachability, a network connectivity check only
# (DNS + TCP). Targets come from KIT_TARGETS (and KIT_RDP_HOST); each result names
# its likely cause, and report.resource_connectivity carries one entry per target.
# Exit 0 = pass, 77 = skip.
# shellcheck disable=SC1091
. /kit/tests/check/lib/fixtures.bash
ck_setup
O=$T_WORK/out; E=$T_WORK/err; J=$T_WORK/json
ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout
printf 'SDM_HOME=/home/sdm/.sdm\nSDM_LOG_OUTPUT=stdout\n' > /etc/sysconfig/sdm-worker

# The section always says what it does not test.
ck_run "$O" KIT_CHECK_DELINEA=no >/dev/null
t_has "section is labelled network-only" "$O" "6. Resource reachability (network connectivity only: DNS and TCP)"
t_has "says it does not log in" "$O" "It does not log in, check credentials, or connect through StrongDM"
t_has "no targets, unattended: says how" "$O" "no resources tested (export KIT_TARGETS="

rc=$(ck_run "$O" KIT_CHECK_DELINEA=no 'KIT_TARGETS=127.0.0.1:8443, localhost:8443')
t_has "open port reachable" "$O" "resource 127.0.0.1:8443 accepts TCP connections from this host (127.0.0.1 open ("
t_has "name resolved first" "$O" "DNS localhost -> 127.0.0.1"

rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_TARGETS=127.0.0.1:1)
t_eq "refused port fails the check" "$rc" 1
t_has "refused explained" "$O" "resource 127.0.0.1:1 is NOT reachable (TCP) from this host: refused: the host answered, but nothing listens on port 1"
t_has "refused fix" "$O" "check that the service runs and listens on 1 on 127.0.0.1"

rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_TARGETS=no-such-host.invalid:5432)
t_eq "unresolvable name fails" "$rc" 1
t_has "DNS failure explained" "$O" "resource no-such-host.invalid does not resolve from this host (DNS), so nothing was connected to"
t_has "DNS fix" "$O" "getent ahosts no-such-host.invalid"

ck_run "$O" KIT_CHECK_DELINEA=no 'KIT_TARGETS=db.internal 127.0.0.1:99999 bad$(touch${IFS}/tmp/pwned):1' >/dev/null
t_has "missing port refused" "$O" "resource 'db.internal' is not host:port, so it was not tested"
t_has "bad port refused" "$O" "resource '127.0.0.1:99999' is not host:port"
t_eq "no command substitution from targets" "$([ -e /tmp/pwned ] && echo ran || echo not-run)" not-run

ck_run "$O" KIT_CHECK_DELINEA=no 'KIT_TARGETS=127.0.0.1:22 127.0.0.2:22' >/dev/null
t_has "SSH greeting shown" "$O" "it greets as an SSH server: SSH-2.0-OpenSSH_fixture"
t_has "silent port 22 warned" "$O" "resource 127.0.0.2:22 accepts TCP, but sent no SSH greeting within 3 s"

# A name with a working and a refusing address is partly reachable (needs getent to return both).
printf '127.0.0.1 multi.kit.test\n127.0.0.3 multi.kit.test\n' >> /etc/hosts
if [ "$(getent ahosts multi.kit.test | awk '!s[$1]++ {print $1}' | wc -l)" -ge 2 ]; then
  ck_run "$O" KIT_CHECK_DELINEA=no KIT_TARGETS=multi.kit.test:8443 >/dev/null
  t_has "partly reachable warned" "$O" "resource multi.kit.test:8443: 1 of 2 addresses accept TCP from this host"
else t_note "partly reachable: skipped (this image's resolver returns one address per /etc/hosts name)"; fi

env KIT_NONINTERACTIVE=1 NO_COLOR=1 KIT_CHECK_DELINEA=no 'KIT_TARGETS=127.0.0.1:8443 127.0.0.1:1 no-such-host.invalid:1 nope 127.0.0.1:22' \
  bash "$CK_KIT" check --json > "$J" 2> "$E" </dev/null
"$CK_PY" - "$J" > "$T_WORK/verdict" 2>&1 <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))["report"]["resource_connectivity"]
def check(desc, cond): print(("ok   - " if cond else "FAIL - ") + desc)
check("five entries in order", [e["target"] for e in r] == ["127.0.0.1:8443", "127.0.0.1:1", "no-such-host.invalid:1", "nope", "127.0.0.1:22"])
check("results", [e["result"] for e in r] == ["reachable", "unreachable", "unresolved", "invalid", "reachable"])
check("open address has connect_ms", r[0]["addresses"][0]["tcp"] == "open" and isinstance(r[0]["addresses"][0]["connect_ms"], int))
check("refused address", r[1]["addresses"] == [{"address": "127.0.0.1", "tcp": "refused", "connect_ms": None}])
check("unresolved has no addresses", r[2]["addresses"] == [] and r[2]["host"] == "no-such-host.invalid" and r[2]["port"] == 1)
check("invalid has null host and port", r[3]["host"] is None and r[3]["port"] is None and r[3]["addresses"] == [])
check("ssh banner only on 22", r[4]["ssh_banner"] == "SSH-2.0-OpenSSH_fixture" and all(e["ssh_banner"] is None for e in r[:4]))
check("same keys everywhere", all(set(e) == {"target", "host", "port", "result", "addresses", "ssh_banner"} for e in r))
PY
while IFS= read -r line; do case $line in "ok   - "*) t_ok "json: ${line#ok   - }";; *) t_bad "json: ${line#FAIL - }";; esac; done < "$T_WORK/verdict"

# KIT_RDP_HOST (Delinea section) goes through the same test and lands in the same array.
ck_run "$O" KIT_CHECK_DELINEA=yes KIT_RDP_HOST=127.0.0.1 >/dev/null
t_has "RDP default port 3389" "$O" "RDP target 127.0.0.1:3389 is NOT reachable (TCP) from this host"

ck_kill_worker
t_done
