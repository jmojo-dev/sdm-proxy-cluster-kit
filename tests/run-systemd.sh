#!/usr/bin/env bash
# ============================================================================
# tests/run-systemd.sh - run the tests that need a real systemd, each in a
# fresh privileged, systemd-booted Ubuntu 22.04 container (tests/systemd/).
#
#   tests/run-systemd.sh                       every systemd test
#   tests/run-systemd.sh -t install            tests whose "<dir>/<name>" contains a pattern
#   tests/run-systemd.sh --platform linux/amd64
#
# Discovers tests/<dir>/systemd.sh and tests/<dir>/*-systemd.sh, so a new
# lifecycle test is picked up without editing this file. tests/run.sh runs the
# same files without systemd, where they skip (exit 77). Here a skip means the
# container did not boot systemd, so it counts as a failure.
# Needs a cgroup v2 Docker host that allows --privileged and --cgroupns=host.
# Logs: tests/.work/logs/systemd/<dir>-<name>.log. Runs on macOS bash 3.2 and Linux.
# ============================================================================
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
PATTERNS=""; PLATFORM=""

usage() { sed -n '3,15p' "$0" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
  case $1 in
    -t|--test) PATTERNS="$PATTERNS $2"; shift 2;;
    --platform) PLATFORM=$2; shift 2;;
    -h|--help) usage; exit 0;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2;;
  esac
done

command -v docker >/dev/null 2>&1 || { echo "tests/run-systemd.sh: docker is required" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "tests/run-systemd.sh: docker daemon is not reachable" >&2; exit 2; }

TESTS=""
for f in $(cd "$REPO/tests" && find . -mindepth 2 -maxdepth 2 \( -name systemd.sh -o -name '*-systemd.sh' \) \
             ! -path './lib/*' | sed 's|^\./||' | LC_ALL=C sort); do
  id=${f%.sh}
  if [ -n "$PATTERNS" ]; then
    keep=0; for p in $PATTERNS; do case $id in *"$p"*) keep=1;; esac; done
    [ "$keep" = 1 ] || continue
  fi
  TESTS="$TESTS $id"
done
[ -n "$TESTS" ] || { echo "tests/run-systemd.sh: no systemd tests match:$PATTERNS" >&2; exit 2; }

PLAT_ARGS=""; [ -n "$PLATFORM" ] && PLAT_ARGS="--platform $PLATFORM"
IMG=sdmkit-systemd:22.04${PLATFORM:+-$(printf '%s' "$PLATFORM" | tr -c 'A-Za-z0-9.\n' '-')}
NAME=sdmkit-systemd-$$
LOGDIR=$REPO/tests/.work/logs/systemd
rm -rf "$LOGDIR"; mkdir -p "$LOGDIR"

echo "== image $IMG"
# shellcheck disable=SC2086
docker build -q $PLAT_ARGS -t "$IMG" "$REPO/tests/systemd" > "$LOGDIR/image-build.log" 2>&1 \
  || { echo "tests/run-systemd.sh: image build failed (see $LOGDIR/image-build.log)" >&2; exit 1; }

# Check-mode fixtures serve their test vault through this TLS frontend.
if [[ " $TESTS " == *" check/"* ]]; then
  command -v go >/dev/null 2>&1 \
    || { echo "tests/run-systemd.sh: Go is required to build the check fixture tests/check/lib/tlsproxy.go" >&2; exit 2; }
  mkdir -p "$REPO/tests/.work/bin"
  for arch in amd64 arm64; do
    CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -o "$REPO/tests/.work/bin/tlsproxy-$arch" "$REPO/tests/check/lib/tlsproxy.go" || exit 1
  done
fi

trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT
RESULTS=""; NPASS=0; NFAIL=0
for t in $TESTS; do
  log="$LOGDIR/$(printf '%s' "$t" | tr '/' '-').log"
  start=$(date +%s)
  # shellcheck disable=SC2086
  if ! docker run -d --name "$NAME" $PLAT_ARGS --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
       --tmpfs /run --tmpfs /run/lock -v "$REPO":/kit:ro "$IMG" > "$log" 2>&1; then
    st=FAIL; note="container did not start"
  else
    booted=0
    for _ in $(seq 1 30); do docker exec "$NAME" test -d /run/systemd/system 2>/dev/null && { booted=1; break; }; sleep 1; done
    if [ "$booted" = 0 ]; then
      st=FAIL; note="systemd did not boot within 30s"
      docker logs "$NAME" >> "$log" 2>&1
    else
      # Let boot finish first: systemd-tmpfiles empties /tmp at boot, which can
      # delete a test's work directory after the test has started.
      docker exec "$NAME" timeout 60 systemctl is-system-running --wait >/dev/null 2>&1 || true
      docker exec "$NAME" bash "/kit/tests/$t.sh" >> "$log" 2>&1
      case $? in
        0) st=PASS; note="";;
        77) st=FAIL; note="skipped inside the systemd container";;
        *) st=FAIL; note="";;
      esac
    fi
  fi
  docker rm -f "$NAME" >/dev/null 2>&1
  secs=$(( $(date +%s) - start ))
  case $st in PASS) NPASS=$((NPASS + 1));; *) NFAIL=$((NFAIL + 1));; esac
  printf '   %-4s %-26s %4ss %s\n' "$st" "$t" "$secs" "$note"
  if [ "$st" = FAIL ]; then grep '^FAIL' "$log" | head -8 | sed 's/^/        /'; fi
  RESULTS="$RESULTS
$t|$st|$secs|${log#"$REPO"/}"
done

echo
echo "== results"
printf '%-26s %-5s %5s  %s\n' TEST RESULT SECS LOG
printf '%s\n' "$RESULTS" | while IFS='|' read -r t s secs l; do
  [ -n "$t" ] && printf '%-26s %-5s %5s  %s\n' "$t" "$s" "$secs" "$l"
done
echo
echo "$NPASS passed, $NFAIL failed"
[ "$NFAIL" -eq 0 ]
