#!/usr/bin/env bash
# Egress proxy and proxy CA through the real install entry and a systemd unit.
# Run in a fresh systemd test container (tests/run-systemd.sh).
KIT_ROOT=${KIT_ROOT:-/kit}
# shellcheck disable=SC1090,SC1091
. "$KIT_ROOT/src/lib/common.sh"
# shellcheck disable=SC1090,SC1091
. "$KIT_ROOT/src/modes/install.sh"
# shellcheck disable=SC1090,SC1091
. "$KIT_ROOT/tests/lib/testlib.sh"
kit_has_systemd || t_skip "requires an isolated systemd boot"

fixture=$T_WORK/sdm
cat > "$fixture" <<'FIXTURE'
#!/usr/bin/env bash
case "$1" in
  --version) echo 'sdm version 1.2.3 (fixture)';;
  nodesecrets)
    file=$SDM_HOME/secretenv.enc
    case "$2" in
      list) sort -u "$file";;
      set)
        shift 2
        for key; do
          IFS= read -r value && [ -n "$value" ] || exit 1
          printf '%s\n' "$key"
        done > "$file"
        chmod 0600 "$file";;
    esac;;
  worker) printf '%s\n' 'running proxy worker' 'initial authsync complete'; exec sleep infinity;;
esac
FIXTURE
chmod 0755 "$fixture"

PXPW='Egress-pa55word'
PXURL="http://svc-egress:$PXPW@proxy.corp.example:3128"
ca=$T_WORK/proxy-ca.pem
openssl req -x509 -nodes -newkey rsa:2048 -subj "/CN=Kit Egress Test CA" -days 1 -keyout "$T_WORK/proxy-ca.key" -out "$ca" >/dev/null 2>&1 ||
  t_skip "openssl cannot create a test CA"

run_install() (
  kit_in_container() { return 1; }
  inst_reach() { :; }
  inst_binary() { INST_NEW_BIN=$fixture; }
  KIT_NONINTERACTIVE=1; KIT_ASSUME_YES=1; KIT_DELINEA=no; KIT_START_TIMEOUT=20
  SDM_APP_DOMAIN=${SDM_APP_DOMAIN:-app.strongdm.com}
  SDM_PROXY_CLUSTER_ACCESS_KEY=pk-fixture; SDM_PROXY_CLUSTER_SECRET_KEY='fixture-secret'
  mode_install
)
setting() { kit_envfile_get "$SDM_SYSCONFIG" "$1"; }
live() {
  local pid entry
  pid=$(kit_unit_main_pid "$SDM_UNIT") || return 1
  while IFS= read -r -d '' entry; do
    [[ $entry == "$1="* ]] && { printf '%s' "${entry#*=}"; return 0; }
  done < "/proc/$pid/environ"
}
newest_log() { ls -t /var/log/sdm-proxy-cluster-kit/install-*.log 2>/dev/null | head -1; }

result=$T_WORK/install.log
HTTPS_PROXY=$PXURL NO_PROXY='localhost, .corp.example' KIT_CA_BUNDLE=$ca run_install > "$result" 2>&1
t_eq "install behind a proxy with a proxy CA" "$?" 0
[ -z "${KIT_TEST_SHOW:-}" ] || cat "$result"
[ "$T_FAILS" -eq 0 ] || { t_tail "$result"; t_done; }
t_eq "worker environment has the proxy" "$(setting HTTPS_PROXY)" "$PXURL"
t_eq "worker environment has NO_PROXY without spaces" "$(setting NO_PROXY)" "localhost,.corp.example"
t_eq "worker environment points SSL_CERT_FILE at the kit bundle" "$(setting SSL_CERT_FILE)" "$INST_CA_FILE"
t_eq "running worker received the proxy" "$(live HTTPS_PROXY)" "$PXURL"
t_eq "running worker received SSL_CERT_FILE" "$(live SSL_CERT_FILE)" "$INST_CA_FILE"
t_eq "CA bundle is root-owned and world-readable" "$(t_mode "$INST_CA_FILE")" "644 root:root"
t_eq "CA directory is root-owned" "$(t_mode "$INST_CA_DIR")" "755 root:root"
t_eq "service account can read the CA bundle" "$(kit_as_worker "$SDM_HOME_DIR" test -r "$INST_CA_FILE"; echo $?)" 0
t_has "CA bundle contains the proxy CA" "$INST_CA_FILE" "$(sed -n 2p "$ca")"
t_eq "CA bundle keeps the system CAs" "$([ "$(grep -c 'BEGIN CERTIFICATE' "$INST_CA_FILE")" -gt 1 ] && echo y)" y
t_eq "environment file stays root 0600" "$(t_mode "$SDM_SYSCONFIG")" "600 root:root"
t_hasnt "output never shows the proxy password" "$result" "$PXPW"
t_hasnt "output never shows the proxy user" "$result" "svc-egress"
t_has "output shows the masked proxy" "$result" "http://proxy.corp.example:3128  (credentials hidden)"
t_has "output says the proxy credentials are stored in plaintext" "$result" "stored in plaintext in $SDM_SYSCONFIG"
t_has "final summary names the egress proxy" "$result" "egress proxy"
t_has "final summary names SSL_CERT_FILE" "$result" "SSL_CERT_FILE"
t_eq "install wrote a transcript" "$([ -s "$(newest_log)" ] && echo y)" y
t_hasnt "transcript never holds the proxy password" "$(newest_log)" "$PXPW"
pid=$(kit_unit_main_pid "$SDM_UNIT")

(unset HTTPS_PROXY https_proxy NO_PROXY no_proxy KIT_CA_BUNDLE; run_install) > "$result" 2>&1
t_eq "repair without proxy settings in the shell" "$?" 0
t_eq "repair keeps the worker proxy" "$(setting HTTPS_PROXY)" "$PXURL"
t_eq "repair keeps SSL_CERT_FILE" "$(setting SSL_CERT_FILE)" "$INST_CA_FILE"
t_eq "repair without changes does not restart the worker" "$(kit_unit_main_pid "$SDM_UNIT")" "$pid"
t_hasnt "repair asks nothing about a proxy" "$result" "HTTPS proxy"

HTTPS_PROXY=$PXURL NO_PROXY='localhost,.corp.example' KIT_CA_BUNDLE=$ca run_install > "$result" 2>&1
t_eq "rerun with the same proxy and CA" "$?" 0
t_eq "same proxy and CA do not restart the worker" "$(kit_unit_main_pid "$SDM_UNIT")" "$pid"

HTTPS_PROXY=http://other-proxy.example:8080 KIT_WORKER_PROXY=no run_install > "$result" 2>&1
t_eq "KIT_WORKER_PROXY=no with another proxy" "$?" 0
t_eq "KIT_WORKER_PROXY=no leaves the worker proxy alone" "$(setting HTTPS_PROXY)" "$PXURL"
t_eq "KIT_WORKER_PROXY=no does not restart the worker" "$(kit_unit_main_pid "$SDM_UNIT")" "$pid"

(unset HTTPS_PROXY https_proxy NO_PROXY no_proxy KIT_CA_BUNDLE; SDM_APP_DOMAIN=app.eu.strongdm.com run_install) > "$result" 2>&1
t_eq "re-install for a region change" "$?" 0
t_eq "re-install keeps the worker proxy" "$(live HTTPS_PROXY)" "$PXURL"
t_eq "re-install keeps SSL_CERT_FILE" "$(live SSL_CERT_FILE)" "$INST_CA_FILE"
t_eq "re-install keeps NO_PROXY" "$(live NO_PROXY)" "localhost,.corp.example"
pid=$(kit_unit_main_pid "$SDM_UNIT")

SDM_APP_DOMAIN=app.eu.strongdm.com HTTPS_PROXY=http://new-proxy.example:8080 run_install > "$result" 2>&1
t_eq "changing the proxy" "$?" 0
t_eq "changed proxy reaches the running worker" "$(live HTTPS_PROXY)" "http://new-proxy.example:8080"
t_eq "changed proxy restarts the worker" "$([ "$(kit_unit_main_pid "$SDM_UNIT")" != "$pid" ] && echo y)" y

t_done
