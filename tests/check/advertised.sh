#!/usr/bin/env bash
# mode_check, Advertised Address test. The TLS fixture listens on :443 on every
# interface (a worker, as far as a client can tell); the fake worker claims
# SDM_BIND_ADDRESS=:443. Scenarios: this host on the right port; this host on
# the wrong port (refused); loopback + plain HTTP (not TLS); ports that accept
# and close, or accept and never speak TLS; a load balancer address that drops traffic; DNS failure;
# malformed input; unset in automation. Exit 0 = pass, 77 = skip.
# shellcheck disable=SC1091
. /kit/tests/check/lib/fixtures.bash
ck_setup
O=$T_WORK/out
HN=$(hostname)
CIP=$(getent ahosts "$HN" | awk '$1 !~ /^127\./ && $1 !~ /:/ {print $1; exit}')
[ -n "$CIP" ] || t_skip "container hostname $HN does not resolve to a non-loopback IPv4 address"
grep -q 'lb.ck.test' /etc/hosts || printf '192.0.2.10 lb.ck.test\n' >> /etc/hosts
printf 'SDM_HOME=/home/sdm/.sdm\nSDM_LOG_OUTPUT=stdout\nSDM_BIND_ADDRESS=:443\n' > /etc/sysconfig/sdm-worker
chmod 600 /etc/sysconfig/sdm-worker
ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout SDM_BIND_ADDRESS=:443
LIMIT="limit: this test runs from inside the network"

# ---- 1: this host, the worker's port, TLS answers 404 like a worker
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "KIT_ADVERTISED_ADDRESS=$HN:443")
t_has "1: input used" "$O" "Advertised Address $HN:443 (clients connect here; this worker listens on port 443)"
t_has "1: resolves" "$O" "DNS $HN -> $CIP"
t_has "1: this host, right port" "$O" "Advertised Address points at this host ($CIP) on the worker's listen port 443"
t_has "1: TLS works" "$O" "TLS connection to $HN:443 works; HTTP 404 is what a StrongDM worker answers"
t_has "1: limit stated on a pass" "$O" "$LIMIT"
t_has "1: not proof" "$O" "a pass is not proof"
t_hasnt "1: no advertised failure" "$O" "[FAIL] Advertised"

# ---- 2: this host, wrong port, nothing listens there
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "KIT_ADVERTISED_ADDRESS=https://$HN:8443/")
t_eq "2: exit 1" "$rc" 1
t_has "2: scheme and slash tolerated" "$O" "Advertised Address $HN:8443 (clients"
t_has "2: port mismatch" "$O" "on port 8443, but the worker listens on port 443 (bind address :443)"
t_has "2: port fix" "$O" "fix: set the Advertised Address to $HN:443 in Admin UI > Networking > Proxy Clusters"
t_has "2: refused" "$O" "connection to the Advertised Address $HN:8443 was refused"
t_has "2: limit stated on a failure" "$O" "$LIMIT"

# ---- 3: loopback, plain HTTP on the port
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_ADVERTISED_ADDRESS=127.0.0.1:8080)
t_has "3: loopback" "$O" "resolves to loopback (127.0.0.1): clients on other machines cannot use it"
t_has "3: not TLS" "$O" "something answers on the Advertised Address 127.0.0.1:8080, but the TLS handshake failed"
t_has "3: LB listener fix" "$O" "a load balancer must use a TCP listener that passes TLS through"

# ---- 4: a port that accepts and closes at once (the mock's bare listener), then
# one that accepts and never answers (a listen queue nobody reads)
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_ADVERTISED_ADDRESS=127.0.0.1:8443)
t_has "4: closed before TLS" "$O" "the Advertised Address 127.0.0.1:8443 accepted the connection, then closed it before TLS completed"
t_has "4: no healthy targets hint" "$O" "a load balancer does this when it has no healthy targets"
"$CK_PY" -c 'import socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 8444)); s.listen(5); time.sleep(60)' >/dev/null 2>&1 &
sleep 1
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_ADVERTISED_ADDRESS=127.0.0.1:8444)
t_has "4: handshake stalls" "$O" "connected to the Advertised Address 127.0.0.1:8444, but the TLS handshake did not finish within 10s"

# ---- 5: not this host (a load balancer address that drops the traffic)
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_ADVERTISED_ADDRESS=lb.ck.test:443)
t_has "5: points elsewhere" "$O" "Advertised Address does not point at this host (192.0.2.10): it is a load balancer"
t_has "5: LB must forward" "$O" "whatever is in front must forward TCP 443 to port 443 on this worker"
if grep -qF 'no route from this host to the Advertised Address lb.ck.test:443' "$O"; then
  t_note "5: this network rejects 192.0.2.10 at once (no route) instead of dropping it"
  t_ok "5: unreachable address reported"
else
  t_has "5: timeout" "$O" "connection to the Advertised Address lb.ck.test:443 timed out"
  t_has "5: timeout fix" "$O" "fix: allow inbound tcp/443 to lb.ck.test"
fi

# ---- 6: DNS failure
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_ADVERTISED_ADDRESS=no-such-host.invalid:443)
t_eq "6: exit 1" "$rc" 1
t_has "6: no DNS" "$O" "Advertised Address host no-such-host.invalid does not resolve from this host"

# ---- 7: malformed input, then unset in automation
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_ADVERTISED_ADDRESS=proxy.example.com)
t_has "7: no port" "$O" "Advertised Address 'proxy.example.com' is not host:port, so it was not tested"
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no)
t_has "7: unset is skipped" "$O" "Advertised Address not tested (export KIT_ADVERTISED_ADDRESS=host:port"
t_hasnt "7: nothing tested" "$O" "$LIMIT"

ck_kill_worker
t_done
