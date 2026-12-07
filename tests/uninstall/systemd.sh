#!/usr/bin/env bash
# mode_uninstall under real systemd: install a worker with a FAKE sdm CLI,
# leave a debug session's runtime override and expiry timer behind, remove
# everything, run it again, then refuse a worker the kit did not install.
# Needs a systemd-booted container (tests/run-systemd.sh). Exit 0 = pass, 77 = skip.
KIT=${KIT:-/kit}
# shellcheck disable=SC1090,SC1091
. "$KIT/src/lib/common.sh"; . "$KIT/src/modes/install.sh"; . "$KIT/src/modes/debug.sh"
trap - EXIT
n=0; bad=0
t() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; bad=$((bad+1)); fi; }
has() { n=$((n+1)); if grep -qF -- "$3" "$2"; then echo "ok   $1"; else echo "FAIL $1: missing [$3]"; tail -20 "$2"; bad=$((bad+1)); fi; }
kit_has_systemd || { echo "SKIP: systemd not running (needs a systemd-booted container, see tests/run-systemd.sh)"; exit 77; }

fixture=$(mktemp /root/kit-fixture.XXXXXX)
cat > "$fixture" <<'F'
#!/bin/bash
case "$1" in
  --version) echo "sdm version 1.2.3 (fake)";;
  nodesecrets)
    [ "$(id -u)" != 0 ] || exit 3
    f="$SDM_HOME/secretenv.enc"
    case "$2" in
      list) [ -f "$f" ] && sort -u "$f" || echo "no sealed secrets file present" >&2;;
      set) shift 2; for k; do IFS= read -r v || exit 1; echo "$k" >> "$f"; done
           chown "$(stat -c %u:%g "$SDM_HOME")" "$f"; chmod 0600 "$f";;
    esac;;
  worker)
    echo 'level=info msg="[cli.Worker] running proxy worker" workerID=w-1'
    echo 'level=info msg="initial authsync complete"'; exec sleep 100000;;
esac
F
chmod 0755 "$fixture"
install_worker() (
  kit_in_container() { return 1; }
  inst_reach() { :; }
  inst_binary() { INST_NEW_BIN=$fixture; }
  KIT_NONINTERACTIVE=1; KIT_ASSUME_YES=1; KIT_DELINEA=no
  SDM_APP_DOMAIN=app.strongdm.com; SDM_PROXY_CLUSTER_ACCESS_KEY=pk-fixture; SDM_PROXY_CLUSTER_SECRET_KEY=example-cluster-value
  mode_install
)
out=$(install_worker 2>&1); rc=$?
t "fixture install completes" "$rc" 0
[ "$rc" = 0 ] || { printf '%s\n' "$out" | tail -20; exit 1; }
t "worker active" "$(systemctl is-active "$SDM_UNIT")" active
t "worker enabled" "$(systemctl is-enabled "$SDM_UNIT")" enabled

# A debug session that was never reverted: runtime drop-in plus expiry timer.
DBG_UNIT=$SDM_UNIT.service
kit_private_dir "$DBG_RUNTIME" && DBG_SESSION=$(mktemp -d "$DBG_RUNTIME/session.XXXXXXXX") && dbg_start_runtime 30
t "debug leftover armed" "$?" 0
timer=$(basename "$(ls /run/systemd/system/sdmkit-debug-*.timer)")
t "debug timer waiting" "$(systemctl show -p SubState "$timer" | cut -d= -f2)" waiting
t "debug drop-in loaded" "$(ls /run/systemd/system/"$SDM_UNIT".service.d/*sdmkit* | wc -l)" 1

S=/tmp/uninstall-kit.sh; cat "$KIT/src/lib/common.sh" "$KIT"/src/modes/*.sh "$KIT/src/main.sh" > "$S"
O=/tmp/uninstall-out.txt
remove() { env KIT_MODE=uninstall KIT_NONINTERACTIVE=1 NO_COLOR=1 "$@" bash "$S" > "$O" 2>&1 </dev/null; echo $?; }

# A proxy CA bundle as install writes it with KIT_CA_BUNDLE.
mkdir -p /etc/sdm-proxy-cluster-kit && printf -- '-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----\n' > /etc/sdm-proxy-cluster-kit/ca-bundle.pem
t "without KIT_REMOVE exits 2" "$(remove)" 2
t "without consent the worker keeps running" "$(systemctl is-active "$SDM_UNIT")" active
has "sessions warning" "$O" "DROPS every active session"
has "debug leftovers listed" "$O" "debug expiry unit /run/systemd/system/$timer"

t "removal exits 0" "$(remove KIT_REMOVE=yes)" 0
t "unit no longer known" "$(systemctl cat "$SDM_UNIT" >/dev/null 2>&1 && echo present || echo gone)" gone
t "nothing runs as sdm" "$(ps -eo user= | grep -cx sdm)" 0
t "debug timer gone" "$(systemctl list-timers --all --no-legend 2>/dev/null | grep -c sdmkit-debug)" 0
for p in /etc/systemd/system/$SDM_UNIT.service /etc/systemd/system/$SDM_UNIT.service.d /run/systemd/system/$SDM_UNIT.service.d \
    "/run/systemd/system/$timer" "/run/systemd/system/${timer%.timer}.service" "$DBG_RUNTIME" \
    /etc/systemd/system/multi-user.target.wants/$SDM_UNIT.service "$SDM_SYSCONFIG" "$SDM_USER_HOME" "$SDM_BIN" "$SDM_PREFIX" "$INST_STATE_FILE"; do
  t "removed $p" "$([ -e "$p" ] || [ -L "$p" ] && echo present || echo gone)" gone
done
has "CA bundle listed" "$O" "proxy CA bundle /etc/sdm-proxy-cluster-kit/ca-bundle.pem"
t "CA bundle directory removed" "$([ -e /etc/sdm-proxy-cluster-kit ] && echo present || echo gone)" gone
t "user sdm removed" "$(getent passwd sdm >/dev/null && echo present || echo gone)" gone
t "kit directory kept" "$([ -d "$KIT_DIR" ] && echo y)" y
t "kit logs kept" "$(ls /var/log/sdm-proxy-cluster-kit/install-*.log | wc -l | tr -d ' ')" 1
has "Admin UI reminder" "$O" "Networking > Proxy Clusters"
t "second run exits 0" "$(remove KIT_REMOVE=yes)" 0
has "second run is a no-op" "$O" "Nothing to remove"

# A worker the kit did not install: vendor unit path, root user.
mkdir -p /usr/local/lib/systemd/system
printf '%s\n' '[Service]' 'ExecStart=/bin/sleep 100000' '[Install]' 'WantedBy=multi-user.target' > /usr/local/lib/systemd/system/sdm-worker.service
systemctl daemon-reload; systemctl start sdm-worker
(umask 077; printf 'KEY_FP=0000\n' > "$INST_STATE_FILE")
t "foreign worker refused" "$(remove KIT_REMOVE=yes)" 3
has "foreign worker reason" "$O" "is loaded from /usr/local/lib/systemd/system/sdm-worker.service"
t "foreign worker left running" "$(systemctl is-active sdm-worker)" active

echo "== $((n-bad))/$n passed"
[ $bad = 0 ]
