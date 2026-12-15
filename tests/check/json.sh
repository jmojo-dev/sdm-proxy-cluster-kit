#!/usr/bin/env bash
# mode_check --json: exactly one JSON document on stdout, the human report on
# stderr, exit codes unchanged, no secret values, no prompts, awkward bytes
# escaped, and a document even when the check stops early. Validated with the
# image's python (json module). Exit 0 = pass, 77 = skip.
# shellcheck disable=SC1091
. /kit/tests/check/lib/fixtures.bash
ck_setup
O=$T_WORK/out; E=$T_WORK/err; V=$T_WORK/verdict

ck_json() { # OUT ERR [K=V ...] -> rc ; runs `check --json` like a fleet runner would
  local out=$1 err=$2; shift 2
  env KIT_NONINTERACTIVE=1 NO_COLOR=1 "$@" bash "$CK_KIT" check --json > "$out" 2> "$err" </dev/null
  echo $?
}

# ck_validate OUT ERR RC [expected-substring-in-a-finding] -> one "ok - ..." or "FAIL - ..." line per assertion in $V
ck_validate() {
  "$CK_PY" - "$@" > "$V" 2>&1 <<'EOF'
# -*- coding: utf-8 -*-
import io, json, re, sys
out, err, rc = sys.argv[1], sys.argv[2], int(sys.argv[3])
want = None
if len(sys.argv) > 4:   # the raw argument bytes, decoded as UTF-8 (python 2 str is bytes)
    a = sys.argv[4]
    if not isinstance(a, bytes):
        import os
        a = os.fsencode(a)
    want = a.decode("utf-8")
raw = io.open(out, "rb").read()
errtxt = io.open(err, "rb").read().decode("utf-8", "replace")
def check(desc, cond):
    print(("ok   - " if cond else "FAIL - ") + desc)
check("stdout is one line ending in a newline", raw.count(b"\n") == 1 and raw.endswith(b"\n"))
check("stdout is ASCII (non-ASCII escaped)", all(b < 128 for b in bytearray(raw)))
try:
    d = json.loads(raw.decode("ascii"))
except Exception as e:
    check("stdout parses as JSON (%s)" % e, False); sys.exit(0)
check("stdout parses as JSON", isinstance(d, dict))
keys = list(d.keys()) if sys.version_info >= (3, 7) else None
if keys is not None:
    order = ["ok", "certainty", "outcome", "message", "meta", "error", "attention", "attention_reasons", "report"]
    check("keys in ACS order: %s" % keys, keys == [k for k in order if k in d])
check("ok matches the exit code", d["ok"] is (rc == 0))
check("certainty read_only", d["certainty"] == "read_only")
check("meta", d["meta"] == {"contract": "1", "command": ["sdm-proxy-cluster-kit", "check"], "tool_version": d["report"]["version"]})
check("message is one line", "\n" not in d["message"] and d["message"].startswith("check on "))
check("error present iff not ok", ("error" in d) == (rc != 0))
if rc != 0:
    check("error.message equals message", d["error"]["message"] == d["message"])
    check("error.code", d["error"]["code"] in ("failed", "usage"))
    check("remediation text", len(d["error"]["remediation"]["text"]) > 20)
    check("stderr has the error: line", ("error: " + d["message"]) in errtxt)
r = d["report"]
check("report basics", r["kit"] == "sdm-proxy-cluster-kit" and r["mode"] == "check" and r["hostname"] and r["exit_code"] == rc)
check("worker_role always present", "worker_role" in r and r["worker_role"] in (None, "standard", "bridge", "bridged_proxy"))
check("health_check always present", "health_check" in r and (r["health_check"] is None or
      (set(r["health_check"]) == {"address", "liveness"} and r["health_check"]["liveness"] in ("ok", "failed", "not_checked"))))
check("resource_connectivity always present", isinstance(r.get("resource_connectivity"), list) and all(
      set(e) == {"target", "host", "port", "result", "addresses", "ssh_banner"} and
      e["result"] in ("reachable", "partly_reachable", "unreachable", "unresolved", "invalid") for e in r["resource_connectivity"]))
f = r["findings"]
check("findings well formed", all(set(x) == {"severity", "message", "fix"} and x["severity"] in ("fail", "warn")
                                  and isinstance(x["fix"], list) for x in f))
check("attention reasons are the finding messages", d.get("attention_reasons", []) == [x["message"] for x in f]
      and d.get("attention", False) == bool(f))
c = r["counts"]
check("fail count matches findings", c["fail"] == len([x for x in f if x["severity"] == "fail"]))
if r["result"] != "error":
    m = re.search(r"(\d+) ok\s+(\d+) warning\(s\)\s+(\d+) failure\(s\)", errtxt)
    check("counts match the human summary on stderr", m is not None and [int(g) for g in m.groups()] == [c["ok"], c["warn"], c["fail"]])
    check("result", r["result"] == ("fail" if c["fail"] else "warn" if c["warn"] else "pass"))
    check("human report went to stderr", "== Summary" in errtxt and "Most likely problems" in errtxt)
if want is not None:
    check("a finding decodes to %r" % want, any(want in x["message"] for x in f))
EOF
  cat "$V"
  grep -q '^FAIL' "$V" && T_FAILS=$((T_FAILS + $(grep -c '^FAIL' "$V")))
  return 0
}

# ---- 1: findings with fixes; a bind address full of awkward bytes; a plaintext key
printf 'SDM_HOME=/home/sdm/.sdm\nSDM_LOG_OUTPUT=stdout\nSDM_PROXY_CLUSTER_SECRET_KEY=SECRETKEYVALUE\n' > /etc/sysconfig/sdm-worker
chmod 600 /etc/sysconfig/sdm-worker
BIND=$'q"b\\s\tt\xc3\xa9\xe2\x80\x94\xff:x'
ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout "SDM_BIND_ADDRESS=$BIND" DELINEA_USERNAME=svc_sdm 'DELINEA_PASSWORD=S3cr&t +%x' \
  SDM_PROXY_CLUSTER_SECRET_KEY=SECRETKEYVALUE
rc=$(ck_json "$O" "$E" KIT_CHECK_DELINEA=yes)
t_eq "1: exit code unchanged (1 on failures)" "$rc" 1
# the expected decoded message: invalid \xff becomes U+FFFD
ck_validate "$O" "$E" "$rc" $'cannot parse SDM_BIND_ADDRESS \'q"b\\s\tt\xc3\xa9\xe2\x80\x94\xef\xbf\xbd:x\''
t_has "1: plaintext key finding" "$O" '"severity":"warn","message":"plaintext credential(s) in /etc/sysconfig/sdm-worker: SDM_PROXY_CLUSTER_SECRET_KEY"'
t_has "1: fix lines are an array" "$O" '"fix":["runuser -u sdm -- env SDM_HOME=/home/sdm/.sdm /opt/strongdm/bin/sdm nodesecrets set SDM_PROXY_CLUSTER_SECRET_KEY'
t_has "1: escaped quote, backslash, tab, UTF-8" "$O" 'q\"b\\s\tt\u00e9\u2014\ufffd:x'
t_has "1: transcript named" "$O" '"transcript":"/var/log/sdm-proxy-cluster-kit/check-'
t_has "1: human report on stderr" "$E" "== 3. Connectivity"
ck_no_secrets "1 stdout" "$O"
ck_no_secrets "1 stderr" "$E"

# ---- 2: KIT_OUTPUT=json with KIT_MODE=check is the same contract
rc=$(env KIT_MODE=check KIT_OUTPUT=json KIT_NONINTERACTIVE=1 NO_COLOR=1 KIT_CHECK_DELINEA=no bash "$CK_KIT" > "$O" 2> "$E" </dev/null; echo $?)
t_eq "2: exit 1" "$rc" 1
ck_validate "$O" "$E" "$rc"
rc=$(env KIT_MODE=check KIT_OUTPUT=bogus KIT_NONINTERACTIVE=1 NO_COLOR=1 KIT_CHECK_DELINEA=no bash "$CK_KIT" > "$O" 2> "$E" </dev/null; echo $?)
t_has "2: unknown KIT_OUTPUT warned about" "$E" "KIT_OUTPUT=bogus is not json or text"
t_has "2: unknown KIT_OUTPUT falls back to text" "$O" "== Summary"

# ---- 3: the check stops early (no safe transcript directory): still one document
chmod 0777 /var/log /opt
rc=$(ck_json "$O" "$E" KIT_CHECK_DELINEA=no)
chmod 0755 /var/log /opt
t_eq "3: kit_die exit code kept" "$rc" 3
ck_validate "$O" "$E" "$rc"
t_has "3: result error" "$O" '"result":"error"'
t_has "3: stopped early" "$O" "stopped before it finished (exit 3)"
t_has "3: reason on stderr" "$E" "Unsafe"

# ---- 4: --json never prompts, even with a terminal (needs a working script(1))
ck_script_ok() { local v; v=$(script --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1)
  [ -n "$v" ] && [ "${v%%.*}" -ge 2 ] && { [ "${v%%.*}" -gt 2 ] || [ "${v#*.}" -ge 25 ]; }; }
if prep_need script >/dev/null 2>&1 && ck_script_ok; then
  ck_worker SDM_HOME=/home/sdm/.sdm SDM_LOG_OUTPUT=stdout
  # KIT_TARGETS: script(1) delivers the pty one EOF, which only the first prompt can consume.
  env NO_COLOR=1 KIT_CHECK_DELINEA=no KIT_TARGETS=127.0.0.1:8443 timeout 120 script -qfec "bash $CK_KIT check" /dev/null > "$O" 2>&1 </dev/null
  t_has "4: without --json a terminal gets the prompt" "$O" "Advertised Address of the proxy cluster"
  env NO_COLOR=1 KIT_CHECK_DELINEA=no timeout 120 script -qfec "bash $CK_KIT check --json" /dev/null > "$O" 2>&1 </dev/null
  t_hasnt "4: --json does not prompt" "$O" "Advertised Address of the proxy cluster"
  t_has "4: --json document on the terminal" "$O" '{"ok":false,"certainty":"read_only"'
else t_note "4: skipped (no script(1) that can drive a pty from a pipe)"; fi

ck_kill_worker
t_done
