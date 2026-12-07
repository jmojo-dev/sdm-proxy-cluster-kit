#!/usr/bin/env bash
# Proxy cluster key rotation through the real install entry and a systemd unit:
# success, a rejected new key (fallback to the previous pair), a failure that
# is not the key, and an interrupted rotation. Run in a fresh systemd test
# container (tests/run-systemd.sh).
KIT_ROOT=${KIT_ROOT:-/kit}
# shellcheck disable=SC1090,SC1091
. "$KIT_ROOT/src/lib/common.sh"
# shellcheck disable=SC1090,SC1091
. "$KIT_ROOT/src/modes/install.sh"
# shellcheck disable=SC1090,SC1091
. "$KIT_ROOT/tests/lib/testlib.sh"
kit_has_systemd || t_skip "requires an isolated systemd boot"

# The fixture seals a short digest of each value, never the value, and its
# worker rejects the secret "revoked-secret" the way sdm reports a bad key.
fixture=$T_WORK/sdm
cat > "$fixture" <<'FIXTURE'
#!/usr/bin/env bash
digest() { printf '%s' "$1" | sha256sum | cut -c1-16; }
case "$1" in
  --version) echo 'sdm version 1.2.3 (fixture)';;
  nodesecrets)
    file=$SDM_HOME/secretenv.enc
    case "$2" in
      list) sort -u "$file";;
      set)
        shift 2
        if [ -f "$file" ]; then cp "$file" "$file.new"; else : > "$file.new"; fi
        for key; do
          IFS= read -r value && [ -n "$value" ] || exit 1
          grep -v -e "^$key\$" -e "^$key=" "$file.new" > "$file.tmp"; mv "$file.tmp" "$file.new"
          printf '%s\n%s=%s\n' "$key" "$key" "$(digest "$value")" >> "$file.new"
        done
        chmod 0600 "$file.new"; mv "$file.new" "$file";;
    esac;;
  worker)
    if [ -e "$SDM_HOME/network-down" ]; then
      echo 'level=error msg="dial tcp: lookup app.strongdm.com: i/o timeout"'; exit 1
    fi
    if grep -qx "SDM_PROXY_CLUSTER_SECRET_KEY=$(digest revoked-secret)" "$SDM_HOME/secretenv.enc"; then
      echo 'level=error msg="[cli.Error]" error="failed to initialize proxy cluster key authentication: invalid proxy cluster key"'
      exit 2
    fi
    printf '%s\n' 'running proxy worker' 'initial authsync complete'
    exec sleep infinity;;
esac
FIXTURE
chmod 0755 "$fixture"

run_install() ( # ACCESS SECRET [interrupt]
  kit_in_container() { return 1; }
  inst_reach() { :; }
  inst_binary() { INST_NEW_BIN=$fixture; }
  if [ "${3:-}" = interrupt ]; then inst_rotation_activate() { kill -KILL "$BASHPID"; }; fi
  KIT_NONINTERACTIVE=1; KIT_ASSUME_YES=1; KIT_DELINEA=no; KIT_START_TIMEOUT=15
  SDM_APP_DOMAIN=app.strongdm.com; SDM_PROXY_CLUSTER_ACCESS_KEY=$1; SDM_PROXY_CLUSTER_SECRET_KEY=$2
  mode_install
)
digest() { printf '%s' "$1" | sha256sum | cut -c1-16; }
sealed_secret() { sed -n 's/^SDM_PROXY_CLUSTER_SECRET_KEY=//p' "$SDM_SIDECAR"; }
fp_of() { local SDM_PROXY_CLUSTER_ACCESS_KEY=$1 SDM_PROXY_CLUSTER_SECRET_KEY=$2; inst_key_fp; }
pid() { kit_unit_main_pid "$SDM_UNIT"; }
mid_rotation() { echo "rotate_from=$([ -n "$(inst_state_get ROTATE_FROM)" ] && echo set || echo none) copy=$([ -e "$INST_SIDECAR_PREV" ] && echo kept || echo none)"; }
all=$T_WORK/all-output.log
result=$T_WORK/install.log
run() { run_install "$@" > "$result" 2>&1; local rc=$?; cat "$result" >> "$all"; [ -z "${KIT_TEST_SHOW:-}" ] || cat "$result"; return $rc; }

run pk-original original-secret
t_eq "fresh worker" "$?" 0
[ "$T_FAILS" -eq 0 ] || { t_tail "$result"; t_done; }
kit_as_worker "$SDM_HOME_DIR" bash -c 'printf "worker-identity-fixture\n" > "$1/state.kv"' bash "$SDM_HOME_DIR"
identity=$(t_sha "$SDM_HOME_DIR/state.kv"); unit=$(t_sha /etc/systemd/system/sdm-worker.service)
binary=$(stat -c %Y "$SDM_BIN"); sealed=$(t_sha "$SDM_SIDECAR"); before=$(pid)

run pk-original original-secret
t_eq "same keys: install succeeds" "$?" 0
t_has "same keys: summary says the key is unchanged" "$result" "unchanged (matches the sealed pair)"
t_hasnt "same keys: no rotation" "$result" "ROTATING"
t_eq "same keys: nothing is resealed" "$(t_sha "$SDM_SIDECAR")" "$sealed"
t_eq "same keys: worker is not restarted" "$(pid)" "$before"

run pk-rotated rotated-secret
t_eq "rotation succeeds" "$?" 0
[ "$T_FAILS" -eq 0 ] || t_tail "$result"
t_has "summary announces the rotation" "$result" "ROTATING: the pair above replaces the sealed pair"
t_has "summary warns that sessions drop" "$result" "the worker restarts and its active sessions drop"
t_has "summary says the identity is kept" "$result" "the worker keeps its identity ($SDM_HOME_DIR/state.kv)"
t_has "rotation is verified against the new key" "$result" "the worker authenticated with the new proxy cluster key"
t_has "final summary reports the rotation" "$result" "rotated; delete the old key once every worker in the cluster uses the new one"
t_eq "new secret is sealed" "$(sealed_secret)" "$(digest rotated-secret)"
t_eq "fingerprint follows the new pair" "$(inst_state_get KEY_FP)" "$(fp_of pk-rotated rotated-secret)"
t_eq "rotation leaves no previous copy behind" "$(mid_rotation)" "rotate_from=none copy=none"
t_eq "rotation clears pending activation" "$([ ! -e "$INST_PENDING_FILE" ] && echo y)" y
t_eq "worker restarted onto the new key" "$([ "$(pid)" != "$before" ] && echo y)" y
t_eq "worker identity is untouched" "$(t_sha "$SDM_HOME_DIR/state.kv")" "$identity"
t_eq "rotation keeps the unit" "$(t_sha /etc/systemd/system/sdm-worker.service)" "$unit"
t_eq "rotation keeps the CLI" "$(stat -c %Y "$SDM_BIN")" "$binary"
sealed=$(t_sha "$SDM_SIDECAR"); before=$(pid)

run pk-rotated rotated-secret
t_eq "rerun after rotation is a no-op for the keys" "$(t_sha "$SDM_SIDECAR")/$(pid)" "$sealed/$before"

run pk-wrong revoked-secret
t_eq "rejected new key fails the install" "$?" 1
t_has "rejected key is diagnosed" "$result" "rejected the proxy cluster keys"
t_has "operator is told the worker is back on the old key" "$result" "This worker is back on its previous proxy cluster key and serving."
t_has "operator is told to keep the old key" "$result" "Keep the previous key in the Admin UI for now."
t_eq "previous secret is sealed again" "$(sealed_secret)" "$(digest rotated-secret)"
t_eq "fingerprint follows the restored pair" "$(inst_state_get KEY_FP)" "$(fp_of pk-rotated rotated-secret)"
t_eq "fallback clears the rotation record" "$(mid_rotation)" "rotate_from=none copy=none"
t_eq "worker serves on the previous key" "$(systemctl is-active "$SDM_UNIT")" active
t_eq "fallback clears pending activation" "$([ ! -e "$INST_PENDING_FILE" ] && echo y)" y
t_eq "worker identity survives the fallback" "$(t_sha "$SDM_HOME_DIR/state.kv")" "$identity"
before=$(pid)
run pk-rotated rotated-secret
t_eq "after the fallback, the working pair is a no-op" "$?/$(pid)" "0/$before"

touch "$SDM_HOME_DIR/network-down"
run pk-next next-secret
t_eq "rotation during an outage fails" "$?" 1
t_has "outage is not blamed on the key" "$result" "so the cause is probably not the key"
t_eq "outage: previous pair is sealed" "$(sealed_secret)" "$(digest rotated-secret)"
t_eq "outage: fingerprint follows the sealed pair" "$(inst_state_get KEY_FP)" "$(fp_of pk-rotated rotated-secret)"
t_eq "outage: previous copy is kept for the retry" "$(mid_rotation)" "rotate_from=set copy=kept"
rm -f "$SDM_HOME_DIR/network-down"
run pk-next next-secret
t_eq "retry after the outage succeeds" "$?" 0
t_eq "retry seals the new secret" "$(sealed_secret)" "$(digest next-secret)"
t_eq "retry clears the rotation record" "$(mid_rotation)" "rotate_from=none copy=none"

run pk-unfinished unfinished-secret interrupt
t_eq "test interrupted the rotation after sealing" "$?" 137
t_eq "interrupted rotation is recorded" "$(mid_rotation)" "rotate_from=set copy=kept"
run pk-next next-secret
t_eq "rerun with the previous pair finishes the interrupted rotation" "$?" 0
t_has "rerun says an earlier rotation did not finish" "$result" "an earlier rotation on this worker did not finish"
t_eq "previous pair is sealed after the rerun" "$(sealed_secret)" "$(digest next-secret)"
t_eq "rerun clears the rotation record" "$(mid_rotation)" "rotate_from=none copy=none"
t_eq "worker identity survives every rotation" "$(t_sha "$SDM_HOME_DIR/state.kv")" "$identity"

for v in original-secret rotated-secret revoked-secret next-secret unfinished-secret pk-rotated pk-wrong pk-next; do
  t_hasnt "output never shows $v" "$all" "$v"
done
t_done
