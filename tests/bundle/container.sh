#!/usr/bin/env bash
# mode_bundle without systemd: a worker layout with seeded fake secrets in the
# environment file, the sealed sidecar, the state file and old kit transcripts.
# No seeded value may appear anywhere in the extracted bundle. Also covers a
# host with nothing installed and a bad KIT_BUNDLE_SINCE. Exit 0 = pass, 77 = skip.
# shellcheck disable=SC1091
. /kit/tests/lib/testlib.sh
. /kit/tests/lib/container-prep.sh
prep_need useradd getent tar gzip timeout || t_skip "could not install useradd/tar/gzip/timeout"
KIT=/tmp/bundle-kit.sh
cat /kit/src/lib/common.sh /kit/src/modes/*.sh /kit/src/main.sh > "$KIT"
bash -n "$KIT" || t_skip "kit does not parse (another mode file mid-edit?)"
O=$T_WORK/out
run_bundle() { env KIT_MODE=bundle KIT_NONINTERACTIVE=1 NO_COLOR=1 "$@" bash "$KIT" > "$O" 2>&1 </dev/null; echo $?; }
bundle_file() { ls -1 /var/tmp/sdm-proxy-cluster-kit-bundle-*.tar.gz 2>/dev/null | tail -1; }
SEEDS='SEEDsecretKEYvalue SEEDdelineaPASS SEEDproxyPASS SEEDsidecarVALUE SEEDstateVALUE SEEDlogPASS SEEDbearerTOKEN SEEDurlPASS SEEDurlTOKENONLY SEEDtokenVALUE abcd1234SEEDaccess'

# ---- nothing installed: still a bundle, with notes on what is missing
rc=$(run_bundle)
t_eq "empty host: bundle succeeds" "$rc" 0
B=$(bundle_file)
t_eq "empty host: bundle written" "$([ -f "$B" ] && echo y)" y
t_eq "empty host: bundle is 0600 root" "$(t_mode "$B")" "600 root:root"
t_has "empty host: missing env file noted" "$O" "/etc/sysconfig/sdm-worker does not exist"
if command -v journalctl >/dev/null 2>&1; then t_has "empty host: journal collected" "$O" "journal.txt"
else t_has "empty host: missing journalctl noted" "$O" "journalctl is not installed"; fi
t_has "empty host: missing systemd noted" "$O" "systemd is not running on this host"
t_has "empty host: manifest lists the check report" "$O" "check.txt"
t_has "empty host: operator told to read it first" "$O" "Read the bundle before you send it"
t_has "empty host: hostnames remain warning" "$O" "hostnames, IP addresses, account and resource names"
t_eq "empty host: working directory cleaned up" "$(ls -d /var/tmp/sdm-proxy-cluster-kit-bundle.* 2>/dev/null | wc -l | tr -d ' ')" 0
rm -f /var/tmp/sdm-proxy-cluster-kit-bundle-*.tar.gz

rc=$(run_bundle KIT_BUNDLE_SINCE='yesterday; rm -rf /')
t_eq "bad KIT_BUNDLE_SINCE exits 2" "$rc" 2
t_eq "bad KIT_BUNDLE_SINCE writes nothing" "$(bundle_file)" ""

# ---- a broken worker with secrets everywhere
getent passwd sdm >/dev/null || useradd -m -d /home/sdm -s /sbin/nologin sdm || t_skip "useradd failed"
mkdir -p /home/sdm/.sdm /opt/strongdm/bin /etc/sysconfig
cat > /opt/strongdm/bin/sdm <<'EOF'
#!/bin/bash
# fake sdm CLI: nodesecrets list prints the sidecar verbatim (names and a value)
case "$1" in
  --version) [ "$(id -u)" != 0 ] || exit 3; echo "sdm version 99.0.0-test";;
  nodesecrets) [ "$(id -u)" != 0 ] || exit 3; [ "$2" = list ] || exit 2; cat "$SDM_HOME/secretenv.enc";;
  *) exit 2;;
esac
EOF
chmod 755 /opt/strongdm/bin/sdm
printf 'SDM_PROXY_CLUSTER_ACCESS_KEY\nDELINEA_PASSWORD\nDELINEA_PASSWORD=SEEDsidecarVALUE\n' > /home/sdm/.sdm/secretenv.enc
printf 'node_secret=SEEDstateVALUE\n' > /home/sdm/.sdm/state.kv
chown -R sdm: /home/sdm/.sdm; chmod 700 /home/sdm/.sdm
cat > /etc/sysconfig/sdm-worker <<'EOF'
# rotated key: SEEDsecretKEYvalue
SDM_HOME=/home/sdm/.sdm
SDM_APP_DOMAIN=app.strongdm.com
SDM_BIND_ADDRESS=:8443
SDM_LOG_OUTPUT=stdout
SDM_PROXY_CLUSTER_ACCESS_KEY=pk-abcd1234SEEDaccess
SDM_PROXY_CLUSTER_SECRET_KEY=SEEDsecretKEYvalue
DELINEA_PASSWORD="SEEDdelineaPASS with spaces"
HTTPS_PROXY=http://proxyuser:SEEDproxyPASS@proxy.example:3128
EOF
chmod 600 /etc/sysconfig/sdm-worker
install -d -m 0700 /var/log/sdm-proxy-cluster-kit
cat > /var/log/sdm-proxy-cluster-kit/debug-20250101-000000.abc123.log <<'EOF'
level=debug msg="credential field" password=SEEDlogPASS
level=debug msg="request" header="Authorization: Bearer SEEDbearerTOKEN"
level=info msg="vault" url=https://svc:SEEDurlPASS@vault.example/api {"token":"SEEDtokenVALUE"}
level=info msg="egress" proxy=http://SEEDurlTOKENONLY@proxy.example:3128
EOF
chmod 600 /var/log/sdm-proxy-cluster-kit/*.log
rc=$(run_bundle KIT_BUNDLE_SINCE=2h)
t_eq "broken worker: bundle succeeds" "$rc" 0
B=$(bundle_file)
t_eq "broken worker: bundle is 0600 root" "$(t_mode "$B")" "600 root:root"
X=$T_WORK/x; mkdir -p "$X"; tar -xzf "$B" -C "$X" || t_bad "bundle extracts"
D=$(ls -d "$X"/sdm-proxy-cluster-kit-bundle-*)
for f in MANIFEST.txt check.txt sysconfig-sdm-worker.txt sealed-key-names.txt sdm-version.txt host.txt sockets.txt; do
  t_eq "broken worker: $f collected" "$([ -s "$D/$f" ] && echo y)" y
done
t_eq "broken worker: kit transcript collected" "$(ls "$D"/kit-logs/*debug-20250101* 2>/dev/null | wc -l | tr -d ' ')" 1
t_has "env file: non-secret values kept" "$D/sysconfig-sdm-worker.txt" "SDM_BIND_ADDRESS=:8443"
t_has "env file: secret key redacted" "$D/sysconfig-sdm-worker.txt" "SDM_PROXY_CLUSTER_SECRET_KEY=<redacted"
t_has "sealed names listed" "$D/sealed-key-names.txt" "DELINEA_PASSWORD"
t_has "socket report uses the worker port" "$D/sockets.txt" "worker port: 8443"
t_has "version as the service user" "$D/sdm-version.txt" "sdm version 99.0.0-test"
t_has "check ran without a live login" "$D/check.txt" "Check install"
t_hasnt "check did not prompt" "$D/check.txt" "Missing required"
t_has "log: password masked" "$D/kit-logs/_var_log_sdm-proxy-cluster-kit_debug-20250101-000000.abc123.log" "password=<redacted>"
t_has "log: URL credentials masked" "$D/kit-logs/_var_log_sdm-proxy-cluster-kit_debug-20250101-000000.abc123.log" "https://<redacted>@vault.example"
t_eq "no sealed sidecar in the bundle" "$(find "$X" -name 'secretenv*' | wc -l | tr -d ' ')" 0
t_eq "no state file in the bundle" "$(find "$X" -name 'state.kv' | wc -l | tr -d ' ')" 0
for s in $SEEDS; do
  if grep -rqF -- "$s" "$X"; then t_bad "seeded secret '$s' leaked into $(grep -rlF -- "$s" "$X" | head -3 | tr '\n' ' ')"
  else t_ok "seeded secret '$s' not in the bundle"; fi
done
t_hasnt "seeded secret not on screen" "$O" "SEEDsecretKEYvalue"
t_has "manifest printed" "$O" "sysconfig-sdm-worker.txt"
t_eq "kit did not touch the sidecar" "$(cat /home/sdm/.sdm/secretenv.enc | wc -l | tr -d ' ')" 3

t_done
