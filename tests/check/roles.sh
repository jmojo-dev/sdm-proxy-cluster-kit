#!/usr/bin/env bash
# mode_check for the worker's role in its proxy cluster (SDM_BRIDGE) and the
# load balancer health check (SDM_ORCHESTRATOR_PROBES), with fake
# systemctl/journalctl: a bridge is judged by "running bridge worker" and the
# tunnels in its "bridge monitor" line, a bridged proxy worker by a direct TCP
# path to the bridges, and /liveness must answer 200. Exit 0 = pass, 77 = skip.
# shellcheck disable=SC1091
. /kit/tests/check/lib/fixtures.bash
ck_setup
O=$T_WORK/out; E=$T_WORK/err
CKBIN=/tmp/ckbin-roles; mkdir -p /run/systemd/system "$CKBIN"
cat > "$CKBIN/systemctl" <<'SC'
#!/bin/bash
case "$1" in
  --version) echo "systemd 219 (fake)";;
  cat) [ "$2" = sdm-worker ] && echo "[Service]" || exit 1;;
  is-enabled) echo enabled;;
  show)
    [ "$2" = -p ] || exit 1; p=$3
    case "$p" in
      MainPID) echo "MainPID=$(cat /tmp/ck-mainpid)";;
      ActiveState) echo "ActiveState=active";;
      SubState) echo "SubState=running";;
      User) echo "User=sdm";;
      WorkingDirectory) echo "WorkingDirectory=/home/sdm/.sdm";;
      EnvironmentFiles) echo "EnvironmentFiles=/etc/sysconfig/sdm-worker (ignore_errors=no)";;
      ExecStart) echo "ExecStart={ path=/opt/strongdm/bin/sdm ; argv[]=/opt/strongdm/bin/sdm worker ; ignore_errors=no }";;
      FragmentPath) echo "FragmentPath=/etc/systemd/system/sdm-worker.service";;
      NRestarts) echo "NRestarts=0";;
      *) echo "$p=";;
    esac;;
  *) exit 1;;
esac
SC
printf '#!/bin/bash\ncat /tmp/ck-journal\n' > "$CKBIN/journalctl"
chmod 755 "$CKBIN"/*
P=PATH=$CKBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# role_worker [K=V ...] : env file and worker process with the same settings; the worker is the unit's main PID.
role_worker() {
  local a
  : > /etc/sysconfig/sdm-worker; chmod 600 /etc/sysconfig/sdm-worker
  for a in SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout "$@"; do printf '%s\n' "$a" >> /etc/sysconfig/sdm-worker; done
  ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout "$@"
  for d in /proc/[0-9]*; do [ "$(readlink "$d/exe" 2>/dev/null)" = "$CK_FAKE" ] && echo "${d#/proc/}" > /tmp/ck-mainpid; done
}
ck_json() { env KIT_NONINTERACTIVE=1 NO_COLOR=1 KIT_CHECK_DELINEA=no "$P" "$@" bash "$CK_KIT" check --json > "$O" 2> "$E" </dev/null; echo $?; }

# ---- 1: standard worker with a working health check
role_worker SDM_ORCHESTRATOR_PROBES=127.0.0.1:8080
printf '%s\n' 'level=info msg="[cli.Worker] running proxy worker"' 'level=info msg="initial authsync complete"' > /tmp/ck-journal
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$P")
t_has "1: standard role" "$O" "role: standard proxy worker (SDM_BRIDGE unset)"
t_has "1: health check answers" "$O" "health check http://127.0.0.1:8080/liveness answers 200 (SDM_ORCHESTRATOR_PROBES=127.0.0.1:8080)"
rc=$(ck_json)
t_has "1: json role" "$O" '"worker_role":"standard"'
t_has "1: json health check" "$O" '"health_check":{"address":"127.0.0.1:8080","liveness":"ok"}'

# ---- 2: health check that does not answer; none configured
role_worker SDM_ORCHESTRATOR_PROBES=127.0.0.1:8081
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$P")
t_eq "2: exit 1" "$rc" 1
t_has "2: dead health check fails" "$O" "health check http://127.0.0.1:8081/liveness answered nothing instead of 200"
rc=$(ck_json); t_has "2: json liveness failed" "$O" '"liveness":"failed"'
role_worker
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$P")
t_has "2: no health check noted" "$O" "no HTTP health check (SDM_ORCHESTRATOR_PROBES unset)"
rc=$(ck_json); t_has "2: json health check null" "$O" '"health_check":null'

# ---- 3: bridge with no tunnels, then with tunnels
role_worker SDM_BRIDGE=local SDM_BIND_ADDRESS=127.0.0.1:8443
printf '%s\n' 'level=info msg="Starting strongDM worker"' 'level=info msg="[cli.Worker] running bridge worker" workerID=w-1' \
  'level=info msg="bridge monitor" linkCount=0 clientConnectionCount=0' > /tmp/ck-journal
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$P")
t_eq "3: exit 1 without tunnels" "$rc" 1
t_has "3: bridge role" "$O" "role: bridge worker (SDM_BRIDGE=local), part of a bridged proxy cluster"
t_has "3: bridge startup line" "$O" "'running bridge worker' logged since the last start"
t_has "3: no authsync expected" "$O" "no 'initial authsync complete' is expected"
t_hasnt "3: authsync not demanded" "$O" "has not synced with the control plane"
t_hasnt "3: proxy startup line not demanded" "$O" "no 'running proxy worker' line"
t_has "3: no tunnels fails" "$O" "the bridge holds no tunnels from bridged proxy workers (linkCount=0"
t_has "3: listen port still checked" "$O" "something listens on tcp/8443"
rc=$(ck_json); t_has "3: json role" "$O" '"worker_role":"bridge"'
printf '%s\n' 'level=info msg="[cli.Worker] running bridge worker"' 'level=info msg="bridge monitor" linkCount=0 clientConnectionCount=0' \
  '{"level":"info","msg":"bridge monitor","linkCount":32,"clientConnectionCount":2}' > /tmp/ck-journal
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$P")
t_has "3: last monitor line wins (JSON log format)" "$O" "the bridge holds 32 tunnel(s) from bridged proxy workers, 2 carrying a client"
t_hasnt "3: earlier zero ignored" "$O" "linkCount=0"
printf '%s\n' 'level=info msg="[cli.Worker] running bridge worker"' 'level=info msg="bridge monitor" linkCount=3 clientConnectionCount=3' > /tmp/ck-journal
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$P")
t_has "3: all tunnels busy warns" "$O" "every tunnel from bridged proxy workers is carrying a client"
# A bridge with no tunnels accepts a client and holds it silently (up to 30 s) while it waits for one.
"$CK_PY" -c 'import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1",8444)); s.listen(5); c=[]
while True: c.append(s.accept()[0])' & holder=$!
role_worker SDM_BRIDGE=local SDM_BIND_ADDRESS=127.0.0.1:8444
printf '%s\n' 'level=info msg="[cli.Worker] running bridge worker"' 'level=info msg="bridge monitor" linkCount=0 clientConnectionCount=0' > /tmp/ck-journal
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_ADVERTISED_ADDRESS=127.0.0.1:8444 "$P")
t_has "3: stalled TLS on a bridge blames missing tunnels" "$O" "a bridge holds each client until a tunnel from a bridged proxy worker is free, so it probably has none"
t_hasnt "3: not called a non-worker" "$O" "whatever accepted it is not a worker answering TLS"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null

# ---- 4: bridged proxy worker: bridges reachable, then not; tunnel errors counted
role_worker SDM_BRIDGE=127.0.0.1:8443 SDM_BIND_ADDRESS=:9999
printf '%s\n' 'level=info msg="[cli.Worker] running proxy worker"' 'level=info msg="[cli.Worker] connecting to bridge" address=127.0.0.1:8443' \
  'level=info msg="initial authsync complete"' > /tmp/ck-journal
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no KIT_ADVERTISED_ADDRESS=proxy.example.com:443 "$P")
t_has "4: inside role" "$O" "role: bridged proxy worker that dials out to the bridges at 127.0.0.1:8443"
t_has "4: listen port skipped" "$O" "a bridged proxy worker listens on no port"
t_hasnt "4: unused bind port not demanded" "$O" "nothing listens on tcp/9999"
t_has "4: bridges reachable" "$O" "TCP 127.0.0.1:8443 (the bridges) reachable directly from this host"
t_has "4: advertised address skipped" "$O" "in a bridged cluster it points at the bridges"
t_has "4: no tunnel failures" "$O" "no failed connections to the bridges (127.0.0.1:8443) in the last hour"
rc=$(ck_json); t_has "4: json role" "$O" '"worker_role":"bridged_proxy"'
role_worker SDM_BRIDGE=127.0.0.1:9 HTTPS_PROXY=http://proxy.corp.example:3128
printf '%s\n' 'level=error msg="failed to connect to bridge" error="failed to dial bridge: dial tcp4 127.0.0.1:9: connect: connection refused"' \
  'level=error msg="[cli.Error]" error="cannot connect to bridge: context deadline exceeded"' > /tmp/ck-journal
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$P")
t_eq "4: exit 1 when the bridges are unreachable" "$rc" 1
t_has "4: unreachable bridges fail" "$O" "TCP 127.0.0.1:9 (the bridges) is not reachable directly from this host"
t_has "4: proxy is not used for tunnels" "$O" "bridge tunnels never use it"
t_has "4: tunnel failures counted" "$O" "2 failed connection(s) to the bridges (127.0.0.1:9) in the last hour"
t_has "4: last tunnel error shown" "$O" 'last: error="cannot connect to bridge: context deadline exceeded"'
role_worker SDM_BRIDGE=bridges-without-port
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$P")
t_has "4: malformed SDM_BRIDGE fails" "$O" "SDM_BRIDGE=bridges-without-port is not local or host:port"

ck_kill_worker
rm -rf /run/systemd/system "$CKBIN"
t_done
