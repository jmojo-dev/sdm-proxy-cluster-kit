#!/usr/bin/env bash
# mode_check, auto-update visibility. The worker's control plane is the TLS
# fixture (SDM_APP_DOMAIN=app.ck.test on 127.0.0.1:443), which says the latest
# sdm is 100.0.0; the fake CLI is 99.0.0-test. Scenarios: updates disabled in
# the env file; disabled only in the process env; enabled and behind; enabled
# and current. Exit 0 = pass, 77 = skip.
# shellcheck disable=SC1091
. /kit/tests/check/lib/fixtures.bash
ck_setup
O=$T_WORK/out
grep -q 'app.ck.test' /etc/hosts || printf '127.0.0.1 app.ck.test\n' >> /etc/hosts
CA=CURL_CA_BUNDLE=/etc/ck-test-ca.pem
LATEST="latest sdm for linux/"

# ---- 1: disabled in the env file (and so in the worker's environment)
printf 'SDM_HOME=/home/sdm/.sdm\nSDM_LOG_OUTPUT=stdout\nSDM_APP_DOMAIN=app.ck.test\nSDM_DISABLE_UPDATE=true\n' > /etc/sysconfig/sdm-worker
chmod 600 /etc/sysconfig/sdm-worker
ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout SDM_APP_DOMAIN=app.ck.test SDM_DISABLE_UPDATE=true
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$CA")
t_has "1: latest looked up from the worker's control plane" "$O" "${LATEST}"
t_has "1: disabled warning with versions" "$O" "[WARN] SDM_DISABLE_UPDATE=true: the worker will not update itself (installed 99.0.0-test, latest 100.0.0)"
t_has "1: env-file fix" "$O" "fix: sed -i '/^SDM_DISABLE_UPDATE=/d' /etc/sysconfig/sdm-worker"
t_has "1: pinning is a choice" "$O" "or keep it pinned on purpose and update sdm on your own schedule"
t_hasnt "1: no self-update promise" "$O" "the worker updates itself"
env KIT_NONINTERACTIVE=1 NO_COLOR=1 KIT_CHECK_DELINEA=no "$CA" bash "$CK_KIT" check --json > "$O" 2>/dev/null </dev/null
t_has "1: JSON says auto_update disabled" "$O" '"sdm":{"installed":"99.0.0-test","latest":"100.0.0","auto_update":"disabled"}'

# ---- 2: disabled only in the process environment (container style): different fix
printf 'SDM_HOME=/home/sdm/.sdm\nSDM_LOG_OUTPUT=stdout\nSDM_APP_DOMAIN=app.ck.test\n' > /etc/sysconfig/sdm-worker
ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout SDM_APP_DOMAIN=app.ck.test SDM_DISABLE_UPDATE=1
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$CA")
t_has "2: 1 counts as true" "$O" "SDM_DISABLE_UPDATE=1: the worker will not update itself"
t_has "2: environment fix" "$O" "fix: remove SDM_DISABLE_UPDATE from the unit's Environment= lines or the container's env"

# ---- 3: enabled and behind: info only, no warning
ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout SDM_APP_DOMAIN=app.ck.test SDM_DISABLE_UPDATE=false
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$CA")
t_has "3: behind is info" "$O" "[INFO] sdm 99.0.0-test is behind the latest 100.0.0; the worker updates itself"
t_hasnt "3: no warning" "$O" "will not update itself"

# ---- 4: enabled and current (the fixture's CLI reports the latest version)
sed -i 's/99.0.0-test/100.0.0/' /opt/strongdm/bin/sdm
ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout SDM_APP_DOMAIN=app.ck.test
rc=$(ck_run "$O" KIT_CHECK_DELINEA=no "$CA")
t_has "4: installed version read" "$O" "binary /opt/strongdm/bin/sdm: 100.0.0"
t_hasnt "4: current is quiet" "$O" "is behind the latest"
t_hasnt "4: no warning" "$O" "will not update itself"

ck_kill_worker
t_done
