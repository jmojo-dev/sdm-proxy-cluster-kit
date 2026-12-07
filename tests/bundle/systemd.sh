#!/usr/bin/env bash
# mode_bundle against a worker the kit installed under real systemd, with a
# FAKE sdm CLI whose worker writes credentials into the journal. Needs a
# systemd-booted container (tests/run-systemd.sh) and the repo at /kit.
# Exit 0 = pass, 77 = skip.
KIT=${KIT:-/kit}
# shellcheck disable=SC1090,SC1091
. "$KIT/src/lib/common.sh"; . "$KIT/src/modes/install.sh"
trap - EXIT
n=0; bad=0
t() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; bad=$((bad+1)); fi; }
has() { n=$((n+1)); if grep -qF -- "$3" "$2"; then echo "ok   $1"; else echo "FAIL $1: missing [$3] in $2"; tail -15 "$2"; bad=$((bad+1)); fi; }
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
      list) [ -f "$f" ] && sort -u "$f" | cut -d= -f1 || echo "no sealed secrets file present" >&2;;
      set) shift 2; for k; do IFS= read -r v || exit 1; [ -n "$v" ] || exit 1; echo "$k=$v" >> "$f"; done
           chown "$(stat -c %u:%g "$SDM_HOME")" "$f"; chmod 0600 "$f";;
    esac;;
  worker)
    echo 'level=info msg="Starting strongDM worker"'
    echo 'level=info msg="[cli.Worker] running proxy worker" workerID=w-1'
    echo 'level=debug msg="dial" url=https://svc:SEEDjournalPASS@vault.example/api password=SEEDjournalPW'
    echo 'level=info msg="initial authsync complete"'; exec sleep 100000;;
esac
F
chmod 0755 "$fixture"
install_worker() (
  kit_in_container() { return 1; }
  inst_reach() { :; }
  inst_binary() { INST_NEW_BIN=$fixture; }
  KIT_NONINTERACTIVE=1; KIT_ASSUME_YES=1; KIT_DELINEA=yes
  DELINEA_USERNAME=svc-fixture; DELINEA_PASSWORD=SEEDdelineaPW
  SDM_APP_DOMAIN=app.strongdm.com; SDM_PROXY_CLUSTER_ACCESS_KEY=pk-fixture; SDM_PROXY_CLUSTER_SECRET_KEY=SEEDclusterSECRET
  SDM_BIND_ADDRESS=:8443
  mode_install
)
out=$(install_worker 2>&1); rc=$?
t "fixture install completes" "$rc" 0
[ "$rc" = 0 ] || { printf '%s\n' "$out" | tail -20; exit 1; }
t "worker is active" "$(systemctl is-active "$SDM_UNIT")" active
kit_envfile_set "$SDM_SYSCONFIG" HTTPS_PROXY http://proxyuser:SEEDproxyPW@proxy.example:3128
sleep 2

S=/tmp/bundle-kit.sh; cat "$KIT/src/lib/common.sh" "$KIT"/src/modes/*.sh "$KIT/src/main.sh" > "$S"
O=/tmp/bundle-out.txt
KIT_MODE=bundle KIT_NONINTERACTIVE=1 NO_COLOR=1 KIT_BUNDLE_SINCE=1h bash "$S" > "$O" 2>&1 </dev/null; rc=$?
t "bundle succeeds" "$rc" 0
B=$(ls -1 /var/tmp/sdm-proxy-cluster-kit-bundle-*.tar.gz | tail -1)
t "bundle is 0600 root" "$(stat -c '%a %U' "$B")" "600 root"
X=$(mktemp -d); tar -xzf "$B" -C "$X"; D=$(ls -d "$X"/sdm-proxy-cluster-kit-bundle-*)
has "journal collected" "$D/journal.txt" "initial authsync complete"
has "journal secret masked" "$D/journal.txt" "password=<redacted>"
has "unit collected" "$D/systemctl-cat.txt" "ExecStart=$SDM_BIN worker"
has "status collected" "$D/systemctl-status.txt" "active (running)"
has "env file collected" "$D/sysconfig-sdm-worker.txt" "SDM_BIND_ADDRESS=:8443"
has "sealed names collected" "$D/sealed-key-names.txt" "SDM_PROXY_CLUSTER_SECRET_KEY"
has "sealed Delinea names collected" "$D/sealed-key-names.txt" "DELINEA_PASSWORD"
has "check ran" "$D/check.txt" "Recent logs"
has "time sync collected" "$D/host.txt" "time synchronisation"
has "socket report" "$D/sockets.txt" "worker port: 8443"
has "install transcript collected" "$D/MANIFEST.txt" "earlier kit transcript(s)"
t "no sidecar in bundle" "$(find "$X" -name 'secretenv*' | wc -l)" 0
for s in SEEDjournalPASS SEEDjournalPW SEEDclusterSECRET SEEDdelineaPW SEEDproxyPW; do
  n=$((n+1))
  if grep -rqF -- "$s" "$X" "$O"; then echo "FAIL seeded secret $s leaked: $(grep -rlF -- "$s" "$X" "$O" | head -3 | tr '\n' ' ')"; bad=$((bad+1))
  else echo "ok   seeded secret $s not in the bundle"; fi
done
t "worker still active after the bundle" "$(systemctl is-active "$SDM_UNIT")" active

echo "== $((n-bad))/$n passed"
[ $bad = 0 ]
