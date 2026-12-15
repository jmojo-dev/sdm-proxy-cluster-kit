#!/usr/bin/env bash
# Unit tests for src/modes/install.sh helpers. Run as root in a plain container
# (no systemd needed) with the repo at /kit. Needs: useradd, curl, unzip, zip,
# sha256sum (installed below if missing). Exit 0 = pass.
#   docker run --rm -v "$PWD":/kit:ro ubuntu:22.04 bash /kit/tests/install/unit.sh
KIT=${KIT:-/kit}
# shellcheck disable=SC1090,SC1091
. "$KIT/src/lib/common.sh"; . "$KIT/src/modes/install.sh"
trap - EXIT
n=0; bad=0
t() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; bad=$((bad+1)); fi; }
has() { n=$((n+1)); if printf '%s' "$2" | grep -qF -- "$3"; then echo "ok   $1"; else echo "FAIL $1: missing [$3]"; bad=$((bad+1)); fi; }
hasnt() { n=$((n+1)); if printf '%s' "$2" | grep -qF -- "$3"; then echo "FAIL $1: unexpected [$3]"; bad=$((bad+1)); else echo "ok   $1"; fi; }

for c in curl unzip zip sha256sum useradd openssl; do kit_have "$c" || need=1; done
if [ -n "${need:-}" ]; then
  if kit_have apt-get; then apt-get -qq update >/dev/null 2>&1; DEBIAN_FRONTEND=noninteractive apt-get -qq install -y curl unzip zip passwd openssl >/dev/null 2>&1
  elif kit_have dnf; then dnf -q install -y --allowerasing curl unzip zip shadow-utils openssl >/dev/null 2>&1
  elif kit_have yum; then yum -q install -y curl unzip zip shadow-utils openssl >/dev/null 2>&1
  elif kit_have apk; then apk add -q curl unzip zip shadow coreutils >/dev/null 2>&1; fi
fi
SEC='S3cr3t-VALUE-xyz/+='; ACC='pk-ACCESSKEY12345'; DPW='d3l!nea pass"word'; DUS='svc-delinea'

# ---- 1. collect: non-interactive missing input -> exit 2, secrets never printed
run_collect() { ( exec 2>&1; KIT_NONINTERACTIVE=1; inst_collect ) </dev/null; }
out=$(env -u SDM_APP_DOMAIN bash -c '. /kit/src/lib/common.sh; . /kit/src/modes/install.sh; trap - EXIT; KIT_NONINTERACTIVE=1 inst_collect' 2>&1 </dev/null); rc=$?
t "no region -> 2" "$rc" 2; has "no region msg" "$out" "SDM_APP_DOMAIN"
out=$(SDM_APP_DOMAIN=app.example.com run_collect); t "bad region -> 2" "$?" 2
out=$(SDM_APP_DOMAIN=app.eu.strongdm.com run_collect); t "no access key -> 2" "$?" 2; has "access key hint" "$out" "SDM_PROXY_CLUSTER_ACCESS_KEY"
out=$(SDM_APP_DOMAIN=app.eu.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC run_collect); t "no secret -> 2" "$?" 2; has "secret hint" "$out" "SDM_PROXY_CLUSTER_SECRET_KEY"
out=$(SDM_APP_DOMAIN=app.eu.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC run_collect); t "no assume-yes -> 2" "$?" 2; has "assume-yes hint" "$out" "KIT_ASSUME_YES=1"
out=$(SDM_APP_DOMAIN=app.eu.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC KIT_DELINEA=yes KIT_ASSUME_YES=1 run_collect); t "delinea w/o user -> 2" "$?" 2
out=$(SDM_APP_DOMAIN=app.eu.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$ACC KIT_ASSUME_YES=1 run_collect); t "same keys -> 2" "$?" 2
out=$(SDM_APP_DOMAIN=app.eu.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=auth-x1 SDM_PROXY_CLUSTER_SECRET_KEY=$SEC KIT_ASSUME_YES=1 run_collect); t "no pk- prefix -> 2" "$?" 2; has "prefix msg" "$out" "pk-"
out=$(SDM_APP_DOMAIN=app.eu.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$SEC SDM_PROXY_CLUSTER_SECRET_KEY=$ACC KIT_ASSUME_YES=1 run_collect); t "swapped -> 2" "$?" 2; has "swapped msg" "$out" "swapped"
out=$(SDM_APP_DOMAIN=app.eu.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC SDM_BIND_ADDRESS=8443 KIT_ASSUME_YES=1 run_collect); t "bad bind -> 2" "$?" 2
out=$(SDM_APP_DOMAIN=app.uk.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=" $ACC " SDM_PROXY_CLUSTER_SECRET_KEY=$SEC \
      DELINEA_USERNAME=$DUS DELINEA_PASSWORD=$DPW DELINEA_SERVER_URL=https://x.secretservercloud.com KIT_ASSUME_YES=1 run_collect); rc=$?
t "full env -> 0" "$rc" 0
has "delinea inferred" "$out" "Delinea server URL"
has "trim warned" "$out" "removed leading/trailing whitespace"
hasnt "secret key not printed" "$out" "$SEC"
hasnt "delinea pw not printed" "$out" "$DPW"
hasnt "delinea user not printed" "$out" "$DUS"
hasnt "access key hidden" "$out" "$ACC"
hasnt "access key prefix hidden" "$out" "pk-ACC"
out=$(SDM_APP_DOMAIN=app.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC DELINEA_SERVER_URL=http://x KIT_DELINEA=yes \
      DELINEA_USERNAME=$DUS DELINEA_PASSWORD=$DPW KIT_ASSUME_YES=1 run_collect); t "http delinea url -> 2" "$?" 2

# ---- 1b. listen port: a new worker asks how clients reach it; an existing worker keeps its port
bind_collect() { # SYSCONFIG_CONTENT(""=no env file) CHOICE(direct|lb|other|y|n) PORT_ANSWER -> BIND= / REACH= lines
  ( exec 2>&1
    SDM_SYSCONFIG=$(mktemp -u); [ -n "$1" ] && printf '%s\n' "$1" > "$SDM_SYSCONFIG"
    kit_noninteractive() { return 1; }
    kit_confirm() { echo "Q: $1"; case $1 in *"Change the port"*) [ "$CHOICE" = y ];; *"health check"*) [ "${PROBE_ANSWER:-y}" = y ];; *) return 0;; esac; }
    kit_pick() { [ -n "${!1:-}" ] && return 0; case $CHOICE in direct) printf -v "$1" '%s' "$3";; lb) printf -v "$1" '%s' "$4";; other) printf -v "$1" '%s' "$5";;
                 *) echo "unexpected menu: $2"; return 1;; esac; }
    kit_ask() { [ "$1" = port_in ] && printf -v port_in '%s' "$PORT"; }
    CHOICE=$2 PORT=$3 SDM_APP_DOMAIN=app.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC KIT_DELINEA=no
    inst_collect && printf 'BIND=%s\nREACH=%s\nPROBES=%s\n' "$INST_BIND" "$INST_REACH" "$INST_PROBES"; rc=$?; rm -f "$SDM_SYSCONFIG"; exit $rc ) </dev/null
}
bind_of() { sed -n 's/^BIND=//p'; }
probes_of() { sed -n 's/^PROBES=//p'; }
out=$(bind_collect "" direct "");  t "direct clients -> :443" "$(bind_of <<<"$out")" :443
has "direct summary names this host as the advertised address" "$out" "this host's DNS name:443"
out=$(bind_collect "" lb "");      t "load balancer -> :8443" "$(bind_of <<<"$out")" :8443
has "LB summary names the load balancer as the advertised address" "$out" "the load balancer's DNS name"
has "LB summary names the HTTP health check" "$out" "TCP target group on port 8443, HTTP health check on port 9090 path /liveness"
t "LB worker gets the health check by default" "$(probes_of <<<"$out")" :9090
out=$(PROBE_ANSWER=n bind_collect "" lb "")
t "LB health check can be declined" "$(probes_of <<<"$out")" ""
has "declined: summary points the TCP check at the worker port" "$out" "TCP health check at port 8443"
out=$(bind_collect "" direct "")
t "direct worker has no health check" "$(probes_of <<<"$out")" ""
hasnt "direct worker is not asked about a health check" "$out" "Q: Serve an HTTP health check"
out=$(bind_collect "SDM_BIND_ADDRESS=:8443
SDM_ORCHESTRATOR_PROBES=:9191" n "")
t "existing health check kept" "$(probes_of <<<"$out")" :9191
hasnt "existing worker is not asked about a health check" "$out" "Q: Serve an HTTP health check"
out=$(SDM_ORCHESTRATOR_PROBES=none bind_collect "SDM_BIND_ADDRESS=:8443
SDM_ORCHESTRATOR_PROBES=:9191" n "")
t "none turns the health check off" "$(probes_of <<<"$out")" ""
has "turning it off is shown" "$out" "turned off (was SDM_ORCHESTRATOR_PROBES=:9191)"
has "turning it off warns about the restart" "$out" "changing the health check restarts the worker"
out=$(SDM_ORCHESTRATOR_PROBES=:9292 bind_collect "SDM_BIND_ADDRESS=:8443" n "")
t "env turns the health check on for an existing worker" "$(probes_of <<<"$out")" :9292
out=$(SDM_ORCHESTRATOR_PROBES=:80 bind_collect "" lb ""); t "privileged health check port -> 2" "$?" 2; has "low port msg" "$out" "1024 to 65535"
out=$(SDM_ORCHESTRATOR_PROBES=:8443 bind_collect "" lb ""); t "health check on the listen port -> 2" "$?" 2; has "same port msg" "$out" "is the worker's listen port"
out=$(SDM_ORCHESTRATOR_PROBES=9090 bind_collect "" lb ""); t "health check without colon -> 2" "$?" 2
out=$(bind_collect "SDM_BIND_ADDRESS=:8443
SDM_ORCHESTRATOR_PROBES=:8443" n ""); t "existing health check on the listen port -> 2" "$?" 2
has "names where the bad value came from" "$out" "SDM_ORCHESTRATOR_PROBES in "
t "another port answer is used" "$(bind_collect "" other " 9443 " | bind_of)" :9443
t "existing worker keeps its port" "$(bind_collect "SDM_BIND_ADDRESS=:8443" n "" | bind_of)" :8443
t "existing worker with no bind keeps sdm's built-in port" "$(bind_collect "SDM_LOG_OUTPUT=stdout" n "" | bind_of)" :8443
t "existing worker can change its port" "$(bind_collect "SDM_BIND_ADDRESS=:8443" y "10443" | bind_of)" :10443
hasnt "existing worker is not shown the new-worker menu" "$(bind_collect "SDM_BIND_ADDRESS=:8443" n "")" "unexpected menu"
out=$(bind_collect "" other "eighty"); t "non-numeric custom port -> 2" "$?" 2; has "non-numeric port msg" "$out" "is not a number"
out=$(bind_collect "" other "70000"); t "out-of-range custom port -> 2" "$?" 2
out=$(SDM_SYSCONFIG=/nonexistent SDM_APP_DOMAIN=app.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC KIT_ASSUME_YES=1 run_collect)
has "non-interactive default bind :443" "$out" ":443"

# ---- 1d. a host set up for a bridged proxy cluster is refused before any input
guard() { ( exec 2>&1; inst_refuse_bridge ) </dev/null; }
mkdir -p /etc/sysconfig; gb=""; [ -e /etc/sysconfig/sdm-worker ] && { gb=$(mktemp); cp -p /etc/sysconfig/sdm-worker "$gb"; }
rm -f /etc/sysconfig/sdm-worker
out=$(env -u SDM_BRIDGE bash -c '. /kit/src/lib/common.sh; . /kit/src/modes/install.sh; trap - EXIT; inst_refuse_bridge' 2>&1 </dev/null)
t "no SDM_BRIDGE anywhere -> continue" "$?" 0; has "clean host reported" "$out" "no bridge or bridged proxy worker settings"
printf 'SDM_HOME=/home/sdm/.sdm
SDM_BRIDGE=local
' > /etc/sysconfig/sdm-worker
out=$(guard); t "bridge env file -> 3" "$?" 3
has "bridge named with its file" "$out" "/etc/sysconfig/sdm-worker: SDM_BRIDGE=local, a bridge worker"
has "says nothing changed" "$out" "Nothing has been changed."
has "points at sdm install --bridge" "$out" "sdm install --worker --bridge"
printf 'SDM_BRIDGE=""
' > /etc/sysconfig/sdm-worker
out=$(env -u SDM_BRIDGE bash -c '. /kit/src/lib/common.sh; . /kit/src/modes/install.sh; trap - EXIT; inst_refuse_bridge' 2>&1 </dev/null)
t "empty SDM_BRIDGE is a standard worker" "$?" 0
rm -f /etc/sysconfig/sdm-worker
out=$(SDM_BRIDGE=bridges.internal:443 guard); t "SDM_BRIDGE in the shell -> 3" "$?" 3
has "inside worker named" "$out" "your shell: SDM_BRIDGE=bridges.internal:443, a bridged proxy worker that dials out to the bridges at bridges.internal:443"
mkdir -p /tmp/kit-fake-sdm; cp /bin/bash /tmp/kit-fake-sdm/sdm
SDM_BRIDGE=bridges.internal:8443 /tmp/kit-fake-sdm/sdm -c 'sleep 30; :' worker & gp1=$!
/tmp/kit-fake-sdm/sdm -c 'sleep 30; :' worker --bridge local & gp2=$!
sleep 0.5
out=$(env -u SDM_BRIDGE bash -c '. /kit/src/lib/common.sh; . /kit/src/modes/install.sh; trap - EXIT; inst_refuse_bridge' 2>&1 </dev/null)
t "running bridged workers -> 3" "$?" 3
has "process environment found" "$out" "process $gp1 environment: SDM_BRIDGE=bridges.internal:8443, a bridged proxy worker"
has "process --bridge flag found" "$out" "process $gp2 arguments: SDM_BRIDGE=local, a bridge worker"
kill "$gp1" "$gp2" 2>/dev/null; wait "$gp1" "$gp2" 2>/dev/null; rm -rf /tmp/kit-fake-sdm
[ -z "$gb" ] || { cp -p "$gb" /etc/sysconfig/sdm-worker; rm -f "$gb"; }
t "role names" "$(kit_bridge_role ''),$(kit_bridge_role local),$(kit_bridge_role b:1)" "standard,bridge,bridged_proxy"

# ---- 1c. egress proxy and proxy CA: one question only when this shell has a proxy
PXPW='Pr0xy-pa55'; PXURL="http://svc-proxy:$PXPW@proxy.corp.example:3128"
openssl req -x509 -nodes -newkey rsa:2048 -subj "/CN=Kit Test Proxy CA" -days 1 -keyout /root/kit-test-ca.key -out /root/kit-test-ca.pem >/dev/null 2>&1 || exit 1
proxy_collect() { # SYSCONFIG_CONTENT ANSWER(y|n) CA_ANSWER -> Q: lines for every question, then WORKER=/CA= lines
  ( exec 2>&1
    SDM_SYSCONFIG=$(mktemp -u); [ -n "$1" ] && printf '%s\n' "$1" > "$SDM_SYSCONFIG"
    INST_STATE_FILE=$(mktemp -u)
    kit_noninteractive() { return 1; }
    kit_confirm() { echo "Q: $1"; case $1 in *proxy*) [ "$ANSWER" = y ];; *"Change the port"*) return 1;; *) return 0;; esac; }
    kit_pick() { [ -n "${!1:-}" ] && return 0; echo "Q: $2"; printf -v "$1" '%s' "$3"; }
    kit_ask() { echo "Q: $2"; [ "$1" = KIT_CA_BUNDLE ] && printf -v KIT_CA_BUNDLE '%s' "$CA_ANSWER"; }
    ANSWER=$2 CA_ANSWER=$3 SDM_APP_DOMAIN=app.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC KIT_DELINEA=no
    inst_collect && printf 'WORKER=%s\nCA=%s\n' "$INST_WORKER_PROXY" "$INST_CA_COUNT"; rc=$?; rm -f "$SDM_SYSCONFIG"; exit $rc ) </dev/null
}
out=$(unset HTTPS_PROXY https_proxy; proxy_collect '' y '')
hasnt "no proxy: no proxy question" "$out" "Should the worker use it too"
hasnt "no proxy: no proxy summary" "$out" "HTTPS proxy"
hasnt "no proxy: no CA question" "$out" "CA certificate"
out=$(HTTPS_PROXY=$PXURL NO_PROXY='localhost, .corp.example' proxy_collect '' y '')
has "proxy: one question, default yes" "$out" "Q: This shell uses the HTTPS proxy http://proxy.corp.example:3128  (credentials hidden). Should the worker use it too?"
t "proxy: only one proxy question" "$(grep -c '^Q: .*Should the worker use it too' <<<"$out")" 1
has "proxy: CA question offered" "$out" "Q: CA certificate (PEM file) if the proxy inspects TLS, Enter to skip"
has "proxy: worker gets it" "$out" "WORKER=yes"
has "proxy: summary masks the URL" "$out" "http://proxy.corp.example:3128  (credentials hidden)"
has "proxy: summary says credentials are plaintext" "$out" "stored in plaintext in"
hasnt "proxy: password never printed" "$out" "$PXPW"
hasnt "proxy: user never printed" "$out" "svc-proxy"
t "proxy: Enter skips the CA" "$(sed -n 's/^CA=//p' <<<"$out")" 0
out=$(HTTPS_PROXY=$PXURL proxy_collect '' n ''); has "declined proxy stays out of the worker" "$out" "WORKER=no"
has "declined proxy summary" "$out" "not written (the kit's downloads only)"
out=$(HTTPS_PROXY=$PXURL proxy_collect "HTTPS_PROXY=$PXURL" n '')
t "proxy already in the worker: no question" "$(grep -c '^Q: .*Should the worker' <<<"$out")" 0
has "proxy already in the worker: kept" "$out" "WORKER=yes"
out=$(https_proxy=proxy.corp.example:8080 proxy_collect '' y /root/kit-test-ca.pem)
has "bare host:port gets http://" "$out" "http://proxy.corp.example:8080"
t "CA answer is read" "$(sed -n 's/^CA=//p' <<<"$out")" 1
has "CA subject shown" "$out" "Kit Test Proxy CA"
pc() { ( exec 2>&1; KIT_NONINTERACTIVE=1; SDM_SYSCONFIG=/nonexistent; INST_STATE_FILE=/nonexistent
         SDM_APP_DOMAIN=app.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC KIT_ASSUME_YES=1 KIT_DELINEA=no
         inst_collect && echo "WORKER=$INST_WORKER_PROXY CA=$INST_CA_COUNT" ) </dev/null; }
out=$(HTTPS_PROXY=$PXURL pc); has "unattended proxy defaults to yes" "$out" "WORKER=yes CA=0"; hasnt "unattended hides password" "$out" "$PXPW"
out=$(HTTPS_PROXY=$PXURL KIT_WORKER_PROXY=no pc); has "KIT_WORKER_PROXY=no" "$out" "WORKER=no"
out=$(unset HTTPS_PROXY https_proxy; KIT_WORKER_PROXY=yes pc); t "KIT_WORKER_PROXY=yes without a proxy -> 2" "$?" 2
out=$(HTTPS_PROXY=$PXURL KIT_WORKER_PROXY=maybe pc); t "KIT_WORKER_PROXY=maybe -> 2" "$?" 2
out=$(HTTPS_PROXY='ftp://proxy:21' pc); t "non-http proxy -> 2" "$?" 2
out=$(HTTPS_PROXY='http://user:pa"ss@proxy:3128' pc); t "quoted proxy password -> 2" "$?" 2; hasnt "bad proxy password not printed" "$out" 'pa"ss'
out=$(HTTPS_PROXY=$PXURL KIT_CA_BUNDLE=/root/kit-test-ca.pem pc); has "unattended CA" "$out" "CA=1"
out=$(KIT_CA_BUNDLE=/root/kit-test-ca.key pc); t "private key as CA -> 2" "$?" 2; has "private key msg" "$out" "contains a private key"
out=$(KIT_CA_BUNDLE=/etc/hostname pc); t "non-PEM CA -> 2" "$?" 2
out=$(KIT_CA_BUNDLE=/nonexistent.pem pc); t "missing CA -> 2" "$?" 2
t "display without credentials" "$(inst_proxy_display https://proxy:8443/)" "https://proxy:8443"
t "display with an @ in the password" "$(inst_proxy_display 'http://u:p@ss@proxy:3128')" "http://proxy:3128  (credentials hidden)"
# The kit's own curl calls go through the proxy and trust the staged CA bundle.
SDM_APP_DOMAIN=app.strongdm.com
out=$(HTTPS_PROXY=http://127.0.0.1:9 kit_http GET https://app.strongdm.com/; echo "$HE")
t "kit_http uses HTTPS_PROXY (refused proxy connection)" "$out" 7
openssl req -nodes -newkey rsa:2048 -subj /CN=localhost -keyout /root/kit-test-srv.key -out /root/kit-test-srv.csr >/dev/null 2>&1
printf 'subjectAltName=DNS:localhost\n' > /root/kit-test-srv.ext
openssl x509 -req -in /root/kit-test-srv.csr -CA /root/kit-test-ca.pem -CAkey /root/kit-test-ca.key -CAcreateserial -days 1 \
  -extfile /root/kit-test-srv.ext -out /root/kit-test-srv.pem >/dev/null 2>&1
openssl s_server -quiet -accept 18443 -www -cert /root/kit-test-srv.pem -key /root/kit-test-srv.key </dev/null >/dev/null 2>&1 & srv=$!
for i in 1 2 3 4 5 6 7 8 9 10; do kit_tcp_ok localhost 18443 && break; sleep 0.5; done
out=$(env -u CURL_CA_BUNDLE bash -c ". $KIT/src/lib/common.sh; trap - EXIT; kit_http GET https://localhost:18443/; echo \$HE"); t "proxy CA untrusted by default (curl 60, or 77 without system CAs)" "$(case $out in 60|77) echo y;; esac)" y
out=$( KIT_DIR=/root/kit-test-dir; INST_CA_PEM=$(cat /root/kit-test-ca.pem); inst_ca_stage >/dev/null
       kit_http GET https://localhost:18443/; echo "$HE/$HC/$(grep -c 'BEGIN CERTIFICATE' "$CURL_CA_BUNDLE")" )
has "staged CA bundle is trusted by the kit's curl" "$out" "0/200/"
if [ -s /etc/pki/tls/certs/ca-bundle.crt ] || [ -s /etc/ssl/certs/ca-certificates.crt ]; then
  t "staged CA bundle includes the system CAs" "$([ "${out##*/}" -gt 1 ] && echo y)" y
else
  t "without system CAs the bundle is the proxy CA alone" "${out##*/}" 1
fi
kill "$srv" 2>/dev/null; wait "$srv" 2>/dev/null

# ---- 1d. the summary says whether the cluster key is rotated (shapes only)
st=$(mktemp); printf 'KEY_FP=%s\n' "$(SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$SEC inst_key_fp)" > "$st"
kc() { INST_STATE_FILE=${KC_STATE:-$st} SDM_SYSCONFIG=/nonexistent SDM_APP_DOMAIN=app.strongdm.com SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC SDM_PROXY_CLUSTER_SECRET_KEY=$1 \
       KIT_ASSUME_YES=1 KIT_DELINEA=no run_collect; }
out=$(kc "$SEC"); has "same pair: unchanged" "$out" "unchanged (matches the sealed pair)"; hasnt "same pair: no rotation" "$out" "ROTATING"
out=$(kc "new-$SEC"); has "new pair: rotation announced" "$out" "ROTATING: the pair above replaces the sealed pair"
has "new pair: sessions drop" "$out" "active sessions drop"; has "new pair: identity kept" "$out" "keeps its identity ($SDM_HOME_DIR/state.kv)"
hasnt "new pair: secret not printed" "$out" "new-$SEC"
printf 'ROTATE_FROM=%064d\n' 0 >> "$st"
out=$(kc "$SEC"); has "unfinished rotation: same pair is resealed" "$out" "ROTATING"; has "unfinished rotation explained" "$out" "did not finish"
out=$(KC_STATE=/nonexistent kc "$SEC"); hasnt "no recorded fingerprint: no rotation claim" "$out" "ROTATING"; hasnt "no recorded fingerprint: no unchanged claim" "$out" "matches the sealed pair"
rm -f "$st"

# ---- 2. user creation + idempotency
userdel -r sdm >/dev/null 2>&1
out=$(inst_ensure_user 2>&1); t "create user rc" "$?" 0
outer_session=$(awk '{print $6}' /proc/self/stat)
worker_session=$(kit_as_worker "$SDM_HOME_DIR" awk '{print $6}' /proc/self/stat)
t "worker runs outside operator terminal session" "$([ -n "$worker_session" ] && [ "$outer_session" != "$worker_session" ] && echo y)" y
runuser -u nobody -- bash -c '. /kit/src/lib/common.sh; kit_as_worker "$SDM_HOME_DIR" id -u' >/dev/null
t "unrelated non-root account cannot execute the worker CLI" "$?" 1
t "home" "$(getent passwd sdm | cut -d: -f6)" /home/sdm
t "shell nologin/false" "$(getent passwd sdm | cut -d: -f7 | grep -cE "nologin|/bin/false")" 1
t "SDM_HOME mode" "$(stat -c '%a %U' /home/sdm/.sdm)" "700 sdm"
t "password locked" "$(getent shadow sdm | cut -d: -f2 | cut -c1)" "!"
touch /home/sdm/.sdm/state.kv; chown sdm: /home/sdm/.sdm/state.kv
out=$(inst_ensure_user 2>&1); t "second run rc" "$?" 0; has "second run says exists" "$out" "user sdm exists"
t "state.kv untouched" "$(stat -c %U /home/sdm/.sdm/state.kv)" sdm
usermod -d /srv/sdm sdm
out=$( (inst_ensure_user) 2>&1); t "wrong home -> 3" "$?" 3; has "fix cmd" "$out" "usermod -m -d /home/sdm sdm"
SDM_APP_DOMAIN=app.strongdm.com; INST_BIND=:8443
out=$( (inst_analyze) 2>&1); t "analyze wrong home -> 3" "$?" 3
usermod -d /home/sdm sdm

# ---- 3. foreign install detection + backup with redaction
rm -rf /var/backups/sdm-proxy-cluster-kit /opt/sdm-proxy-cluster-kit; mkdir -p /root/.sdm /etc/sysconfig
printf 'sealed-bytes' > /root/.sdm/secretenv.enc; printf 'id' > /root/.sdm/state.kv
cat > /etc/sysconfig/sdm-worker <<ENV
SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC
SDM_PROXY_CLUSTER_SECRET_KEY=$SEC
SDM_HOME=/root/.sdm
SDM_LOG_OUTPUT=stdout
DELINEA_PASSWORD=$DPW
DELINEA_SERVER_URL=https://keep.example.com
HTTPS_PROXY=http://proxy:3128
ENV
cat > /etc/sysconfig/sdm-proxy <<ENV
SDM_RELAY_TOKEN=tok-$SEC
SDM_HOME=/root/.sdm
ENV
inst_analyze
t "class FOREIGN" "$INST_CLASS" FOREIGN
t "foreign dirs" "${INST_FOREIGN_DIRS[*]}" "/root/.sdm"
t "foreign envs" "${INST_FOREIGN_ENVS[*]}" "/etc/sysconfig/sdm-proxy /etc/sysconfig/sdm-worker"
has "findings name keys" "${INST_FINDINGS[*]}" "SDM_RELAY_TOKEN"
hasnt "findings hide values" "${INST_FINDINGS[*]}" "$SEC"
has "prev env kept url" "${INST_PREV_ENV[*]}" "DELINEA_SERVER_URL=https://keep.example.com"
has "prev env kept proxy" "${INST_PREV_ENV[*]}" "HTTPS_PROXY=http://proxy:3128"
KIT_BACKUP_CERT=/root/kit-test-backup.pem
openssl req -x509 -nodes -newkey rsa:2048 -subj /CN=fixture -days 1 -keyout /root/kit-test-backup.key -out "$KIT_BACKUP_CERT" >/dev/null 2>&1 || exit 1
original_env_hash=$(sha256sum </etc/sysconfig/sdm-worker)
out=$( (trap kit_run_exit_handlers EXIT; inst_replace_foreign; inst_replacement_commit) 2>&1); t "replace rc" "$?" 0
b=$(ls -d /var/backups/sdm-proxy-cluster-kit/*/ | head -1)
t "backup perms" "$(stat -c %a /var/backups/sdm-proxy-cluster-kit)" 700
t "backup dir copied" "$(openssl cms -decrypt -binary -inform DER -in "$b/dirs/root_.sdm.tar.cms" -inkey /root/kit-test-backup.key | tar -xO ./secretenv.enc)" "sealed-bytes"

t "backup env verified" "$(openssl cms -decrypt -binary -inform DER -in "$b/env/etc_sysconfig_sdm-worker.cms" -inkey /root/kit-test-backup.key | sha256sum)" "$original_env_hash"
t "no plaintext in persistent backups" "$(grep -aFrq -- "$SEC" "$b" || echo y)" y
t "overlapping environment is retired" "$([ ! -e /etc/sysconfig/sdm-worker ] && echo y)" y
t "original dir untouched" "$(cat /root/.sdm/secretenv.enc)" "sealed-bytes"
# Re-run: sdm install would have rewritten sdm-worker as ours; previously replaced items are not FOREIGN again.
printf 'SDM_HOME=/home/sdm/.sdm\nSDM_LOG_OUTPUT=stdout\n' > /etc/sysconfig/sdm-worker
inst_analyze
t "rerun class" "$INST_CLASS" NONE
has "rerun info" "${INST_INFO[*]}" "replaced by an earlier run"
# A new foreign sidecar elsewhere is still detected.
mkdir -p /home/alice/.sdm; : > /home/alice/.sdm/secretenv.enc
inst_analyze; t "new sidecar FOREIGN" "$INST_CLASS" FOREIGN; t "new sidecar dir" "${INST_FOREIGN_DIRS[*]}" /home/alice/.sdm
rm -rf /home/alice /root/.sdm /etc/sysconfig/sdm-proxy /etc/sysconfig/sdm-worker

# ---- 5. Simulate the vendor network response in this test process only.
m=$(mktemp -d); mkdir "$m/z"
printf '#!/bin/bash\n[ "$EUID" != 0 ] || exit 1\necho "sdm version 9.9.9 (fixture)"\n' > "$m/z/sdm"; chmod 0755 "$m/z/sdm"
(cd "$m/z" && zip -q ../sdm.zip sdm) || exit 1
SHA=$(sha256sum "$m/sdm.zip" | cut -d' ' -f1)
kit_http() { HE=0; HC=200; HB=$(printf '{"url":"%s","version":"9.9.9","sha256":"%s"}' "$mock_url" "$SHA"); }
curl() { local out; while [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then out=$2; shift; fi; shift; done; cp "$m/sdm.zip" "$out"; }
mock_url=https://downloads.example/sdm.zip
inst_fetch_release "file://$m/release"; t "local metadata refused" "$?" 1
mock_url=http://downloads.example/sdm.zip
inst_fetch_release https://app.strongdm.com/fixture; t "cleartext archive refused" "$?" 1
mock_url=https://downloads.example/sdm.zip
inst_fetch_release https://app.strongdm.com/fixture; t "vendor metadata" "$?" 0
INST_TMP=""; out=$( (inst_download_verify) 2>&1); t "download ok rc" "$?" 0; has "runs" "$out" "sdm version 9.9.9"
INST_REL_SHA=$(printf '%064d' 0)
out=$( (inst_download_verify) 2>&1); t "sha mismatch -> 1" "$?" 1; has "mismatch msg" "$out" "Checksum mismatch"
unset -f curl kit_http

# ---- 6. misc
bash -ec '. /kit/src/lib/common.sh; :'
t "empty cleanup preserves success with errexit" "$?" 0
SDM_PROXY_CLUSTER_ACCESS_KEY=$ACC; SDM_PROXY_CLUSTER_SECRET_KEY=$SEC
a=$(inst_key_fp); t "fp stable" "$(inst_key_fp)" "$a"; t "fp len" "${#a}" 64
SDM_PROXY_CLUSTER_SECRET_KEY=other; t "fp changes" "$([ "$(inst_key_fp)" != "$a" ] && echo y)" y
f=$(mktemp); printf 'A=1\nB=%s\n' "$SEC" > "$f"
inst_file_contains "$f" "$SEC"; t "contains" "$?" 0; inst_file_contains "$f" "nope"; t "not contains" "$?" 1
t "env keys" "$(inst_env_keys "$f")" "A B "
printf 'CUSTOM="first\nembedded_identifier=part of the value"\nNEXT=two\n' > "$f"
t "reported names exclude text inside a multiline value" "$(inst_env_keys "$f")" "CUSTOM NEXT "
printf 'UNRELATED="unfinished\nSDM_HOME=inside\n' > "$f"
before=$(sha256sum "$f")
kit_envfile_set "$f" SDM_HOME /wanted; t "incomplete record fails update" "$?" 1
t "failed update preserves original" "$(sha256sum "$f")" "$before"
kit_envfile_unset "$f" SDM_HOME; t "incomplete record fails removal" "$?" 2
t "bind port" "$(inst_bind_port 0.0.0.0:9443)" 9443
t "no tabs in source" "$(grep -c "$(printf '\t')" "$KIT/src/modes/install.sh")" 0

echo "== $((n-bad))/$n passed"
[ $bad = 0 ]
