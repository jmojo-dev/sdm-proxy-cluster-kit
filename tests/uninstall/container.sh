#!/usr/bin/env bash
# mode_uninstall without systemd: removes a seeded kit layout, refuses foreign
# installs, needs KIT_REMOVE=yes when non-interactive, finishes a half-removed
# install, is a no-op on a clean host and purges the kit only on request.
# Exit 0 = pass, 77 = skip.
# shellcheck disable=SC1091
. /kit/tests/lib/testlib.sh
. /kit/tests/lib/container-prep.sh
prep_need useradd getent || t_skip "could not install useradd"
command -v userdel >/dev/null || t_skip "userdel missing"
KIT=/tmp/uninstall-kit.sh
cat /kit/src/lib/common.sh /kit/src/modes/*.sh /kit/src/main.sh > "$KIT"
bash -n "$KIT" || t_skip "kit does not parse (another mode file mid-edit?)"
O=$T_WORK/out
UNIT=/etc/systemd/system/sdm-worker.service
run_remove() { env KIT_MODE=uninstall KIT_NONINTERACTIVE=1 NO_COLOR=1 "$@" bash "$KIT" > "$O" 2>&1 </dev/null; echo $?; }

# seed [foreign] : a worker as the kit installs it (or, with "foreign", without the kit's record)
seed() {
  getent passwd sdm >/dev/null || useradd -m -d /home/sdm -s /sbin/nologin sdm
  mkdir -p /home/sdm/.sdm /opt/strongdm/bin /etc/sysconfig /etc/systemd/system/multi-user.target.wants
  printf 'SDM_PROXY_CLUSTER_ACCESS_KEY\n' > /home/sdm/.sdm/secretenv.enc; : > /home/sdm/.sdm/state.kv
  chown -R sdm: /home/sdm; chmod 700 /home/sdm/.sdm
  printf '#!/bin/sh\necho fake\n' > /opt/strongdm/bin/sdm; chmod 755 /opt/strongdm/bin/sdm
  printf 'SDM_HOME=/home/sdm/.sdm\nSDM_BIND_ADDRESS=:443\nSDM_LOG_OUTPUT=stdout\n' > /etc/sysconfig/sdm-worker
  chmod 600 /etc/sysconfig/sdm-worker
  printf '%s\n' '[Unit]' 'Description=StrongDM worker' '[Service]' 'User=sdm' 'WorkingDirectory=/home/sdm/.sdm' \
    'ExecStart=/opt/strongdm/bin/sdm worker' 'EnvironmentFile=/etc/sysconfig/sdm-worker' 'Restart=always' \
    'AmbientCapabilities=CAP_NET_BIND_SERVICE' '[Install]' 'WantedBy=multi-user.target' > "$UNIT"
  mkdir -p "$UNIT.d"; printf '[Service]\nNice=5\n' > "$UNIT.d/override.conf"
  ln -sfn "$UNIT" /etc/systemd/system/multi-user.target.wants/sdm-worker.service
  install -d -m 0700 /opt/sdm-proxy-cluster-kit /var/log/sdm-proxy-cluster-kit /var/backups/sdm-proxy-cluster-kit
  printf '#!/bin/bash\n' > /opt/sdm-proxy-cluster-kit/sdm-proxy-cluster-kit.sh
  : > /var/log/sdm-proxy-cluster-kit/install-20250101-000000.abc.log
  mkdir -p /var/backups/sdm-proxy-cluster-kit/20250101-000000.abc; : > /var/backups/sdm-proxy-cluster-kit/20250101-000000.abc/COMPLETE
  if [ "${1:-}" != foreign ]; then
    (umask 077; printf 'KEY_FP=0000\nAPP_DOMAIN=app.strongdm.com\nBIND=:443\n' > /opt/sdm-proxy-cluster-kit/install.state)
  fi
}
gone() { # DESC PATH...
  local p left=""
  for p in "${@:2}"; do [ -e "$p" ] || [ -L "$p" ] && left="$left $p"; done
  t_eq "$1" "${left# }" ""
}
worker_gone() {
  gone "$1: worker files removed" "$UNIT" "$UNIT.d" /etc/systemd/system/multi-user.target.wants/sdm-worker.service \
    /etc/sysconfig/sdm-worker /home/sdm /opt/strongdm /opt/sdm-proxy-cluster-kit/install.state
  t_eq "$1: user sdm removed" "$(getent passwd sdm >/dev/null && echo present || echo gone)" gone
}

# ---- clean host
rc=$(run_remove)
t_eq "clean host: exits 0" "$rc" 0
t_has "clean host: nothing to remove" "$O" "Nothing to remove"
gone "clean host: creates no kit directories" /opt/sdm-proxy-cluster-kit /var/log/sdm-proxy-cluster-kit

# ---- consent
seed
rc=$(run_remove)
t_eq "non-interactive without KIT_REMOVE exits 2" "$rc" 2
t_has "lists what will be removed" "$O" "remove: user account sdm"
t_has "lists the capability" "$O" "CAP_NET_BIND_SERVICE"
t_has "says where backups are kept" "$O" "keep:   backups in /var/backups/sdm-proxy-cluster-kit"
t_has "explains KIT_REMOVE" "$O" "export KIT_REMOVE=yes"
t_eq "without consent nothing is removed" "$([ -f "$UNIT" ] && [ -d /home/sdm ] && getent passwd sdm >/dev/null && echo kept)" kept
rc=$(run_remove KIT_REMOVE=yes KIT_PURGE=maybe)
t_eq "bad KIT_PURGE exits 2" "$rc" 2
if prep_need script timeout; then
  # On a terminal the operator must type REMOVE; anything else aborts with 4.
  { sleep 2; printf 'remove\n'; sleep 3; } | TERM=dumb timeout 60 script -qec "KIT_MODE=uninstall NO_COLOR=1 bash $KIT" /dev/null > "$O" 2>&1
  t_eq "typed confirmation: wrong word exits 4" "$?" 4
  t_has "typed confirmation: prompt shown" "$O" "Type REMOVE to continue"
  t_eq "typed confirmation: nothing removed" "$([ -f "$UNIT" ] && getent passwd sdm >/dev/null && echo kept)" kept
else
  t_note "script(1) not available: typed confirmation not tested"
fi

# ---- removal
rc=$(run_remove KIT_REMOVE=yes)
t_eq "removal exits 0" "$rc" 0
worker_gone "removal"
t_eq "kit kept" "$([ -f /opt/sdm-proxy-cluster-kit/sdm-proxy-cluster-kit.sh ] && echo y)" y
t_eq "kit logs kept" "$([ -f /var/log/sdm-proxy-cluster-kit/install-20250101-000000.abc.log ] && echo y)" y
t_eq "backups kept" "$([ -f /var/backups/sdm-proxy-cluster-kit/20250101-000000.abc/COMPLETE ] && echo y)" y
t_has "Admin UI reminder" "$O" "Networking > Proxy Clusters"
rc=$(run_remove KIT_REMOVE=yes)
t_eq "second run exits 0" "$rc" 0
t_has "second run has nothing to remove" "$O" "Nothing to remove"

# ---- half-removed install finishes on rerun
seed
userdel sdm; rm -f "$UNIT"
rc=$(run_remove KIT_REMOVE=yes)
t_eq "half-removed: rerun exits 0" "$rc" 0
worker_gone "half-removed"

# ---- foreign installs are refused and left alone
seed foreign
rc=$(run_remove KIT_REMOVE=yes)
t_eq "no kit record: refused with 3" "$rc" 3
t_has "no kit record: says why" "$O" "was not installed by sdm-proxy-cluster-kit"
t_eq "no kit record: nothing removed" "$([ -f "$UNIT" ] && [ -f /etc/sysconfig/sdm-worker ] && getent passwd sdm >/dev/null && echo kept)" kept
(umask 077; printf 'KEY_FP=0000\n' > /opt/sdm-proxy-cluster-kit/install.state)
sed -i 's/^User=sdm$/User=root/' "$UNIT"
rc=$(run_remove KIT_REMOVE=yes)
t_eq "changed unit: refused with 3" "$rc" 3
t_has "changed unit: says why" "$O" "does not run /opt/strongdm/bin/sdm as sdm"
t_eq "changed unit: nothing removed" "$([ -f "$UNIT" ] && [ -d /home/sdm/.sdm ] && echo kept)" kept
sed -i 's/^User=root$/User=sdm/' "$UNIT"
printf 'SDM_HOME=/var/lib/other\n' > /etc/sysconfig/sdm-worker
rc=$(run_remove KIT_REMOVE=yes)
t_eq "foreign SDM_HOME: refused with 3" "$rc" 3
printf 'SDM_HOME=/home/sdm/.sdm\n' > /etc/sysconfig/sdm-worker

# ---- purge
mkdir -p /opt/strongdm/other; : > /opt/strongdm/other/keep
rc=$(run_remove KIT_REMOVE=yes KIT_PURGE=yes)
t_eq "purge exits 0" "$rc" 0
gone "purge removes the kit and its logs" /opt/sdm-proxy-cluster-kit /var/log/sdm-proxy-cluster-kit /home/sdm /etc/sysconfig/sdm-worker "$UNIT"
t_eq "purge keeps backups" "$([ -f /var/backups/sdm-proxy-cluster-kit/20250101-000000.abc/COMPLETE ] && echo y)" y
t_eq "unrelated files under /opt/strongdm kept" "$([ -f /opt/strongdm/other/keep ] && [ ! -e /opt/strongdm/bin/sdm ] && echo y)" y
t_has "non-empty /opt/strongdm reported" "$O" "/opt/strongdm still holds other files"
rc=$(run_remove KIT_REMOVE=yes KIT_PURGE=yes)
t_eq "purge rerun exits 0" "$rc" 0
gone "purge rerun creates nothing" /opt/sdm-proxy-cluster-kit /var/log/sdm-proxy-cluster-kit

t_done
