# shellcheck shell=bash
# ============================================================================
# sdm-proxy-cluster-kit :: src/modes/bundle.sh   (mode_bundle)
#
# Collects logs, configuration and a check-mode report into one root-only
# tarball for StrongDM support. Changes nothing on the worker. Secret values
# are removed twice: when a file is collected and in a final pass over every
# collected file. Never reads the sealed sidecar or the worker's state file.
# Works on a broken or missing worker: each item that cannot be collected is
# listed as missing instead of failing the bundle. Private helpers use bnd_.
#
# @env KIT_BUNDLE_SINCE  journal window for the support bundle: 24h, 90m, 7d or a date such as 2026-01-31 08:00 (default 24h)
# ============================================================================

BND_DIR=""; BND_NAME=""; BND_MANIFEST=()

# bnd_since VALUE -> a journalctl --since argument, or return 1.
bnd_since() {
  local v=$1
  if [[ $v =~ ^[1-9][0-9]{0,4}(s|m|min|h|d|w)$ ]]; then printf -- '-%s' "$v"
  elif [[ $v =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}([ T][0-9]{2}:[0-9]{2}(:[0-9]{2})?)?$ ]]; then printf '%s' "${v/T/ }"
  else return 1; fi
}

# bnd_add FILE "description" : record a collected file in the manifest.
bnd_add() { BND_MANIFEST+=("$1|$2"); }
# bnd_missing FILE "why" : leave a note in the bundle instead of the file.
bnd_missing() {
  printf 'not collected: %s\n' "$2" > "$BND_DIR/$1.missing"
  BND_MANIFEST+=("$1.missing|not collected: $2")
  note "$1 not collected ($2)"
}

# bnd_run FILE "description" CMD... : save the command's output, any exit code.
bnd_run() {
  local f=$1 d=$2 rc
  shift 2
  { printf '$ %s\n' "$*"; "$@"; } > "$BND_DIR/$f" 2>&1 </dev/null; rc=$?
  [ "$rc" = 0 ] || printf '\n(exit %s)\n' "$rc" >> "$BND_DIR/$f"
  bnd_add "$f" "$d"
}

# Check mode in-process, without prompts, transcript or a live Delinea login.
bnd_check() (
  kit_log_init() { :; }
  KIT_LOG_FILE=""; KIT_ON_EXIT=(); KIT_SECRET_VARS=()
  trap kit_run_exit_handlers EXIT
  KIT_NONINTERACTIVE=1; KIT_DELINEA_LIVE=no; NO_COLOR=1
  unset KIT_DELINEA_SVC_USERNAME KIT_DELINEA_SVC_PASSWORD KIT_DELINEA_USERNAME_PATH KIT_DELINEA_PASSWORD_PATH KIT_RDP_HOST
  kit_init_colors
  KIT_PASS=0; KIT_WARN=0; KIT_FAIL=0
  mode_check
)

# bnd_port -> the worker's listen port from its environment file.
bnd_port() {
  local b
  b=$(kit_envfile_get "$SDM_SYSCONFIG" SDM_BIND_ADDRESS 2>/dev/null); b=${b//[\"\']/}
  b=${b:-$SDM_BUILTIN_BIND}; b=${b##*:}
  [[ $b =~ ^[0-9]{1,5}$ ]] && printf '%s' "$b"
}

bnd_sockets() {
  local port=$1
  echo "worker port: $port (from SDM_BIND_ADDRESS in $SDM_SYSCONFIG, else the built-in $SDM_BUILTIN_BIND)"
  if kit_have ss; then
    echo; echo "\$ ss -ltnp 'sport = :$port'"; ss -ltnp "sport = :$port" 2>&1
    echo; echo "\$ ss -tn state established 'sport = :$port' | wc -l"
    ss -tnH state established "sport = :$port" 2>/dev/null | wc -l
  else
    echo "ss is not installed; listening sockets from /proc/net/tcp*:"
    awk -v p="$(printf '%04X' "$port")" '$4 == "0A" { split($2, a, ":"); if (a[2] == p) print FILENAME ": " $2 }' /proc/net/tcp /proc/net/tcp6 2>/dev/null
  fi
}

bnd_host() {
  echo "== /etc/os-release"; cat /etc/os-release 2>&1
  echo; echo "== uname -a"; uname -a
  echo; echo "== uptime"; uptime 2>/dev/null || cat /proc/uptime
  echo; echo "== date"; date; date -u
  echo; echo "== time synchronisation"
  if kit_have timedatectl; then timedatectl status 2>&1; else echo "timedatectl not installed"; fi
  if kit_have chronyc; then echo; chronyc tracking 2>&1; fi
  if kit_have ntpq; then echo; ntpq -pn 2>&1; fi
  echo; echo "== SELinux"; kit_selinux_mode
}

# Kit transcripts from the standard and the fallback log directory. This
# run's own transcript is still being written, so it is left out.
bnd_kit_logs() {
  local d f n=0
  mkdir -m 0700 "$BND_DIR/kit-logs" || return 1
  for d in /var/log/sdm-proxy-cluster-kit "$KIT_DIR/logs"; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    for f in "$d"/*.log; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      [ "$f" != "${KIT_LOG_FILE:-}" ] || continue
      cp -- "$f" "$BND_DIR/kit-logs/${d//\//_}_${f##*/}" && n=$((n + 1))
    done
  done
  if [ "$n" = 0 ]; then rmdir "$BND_DIR/kit-logs"; return 1; fi
  bnd_add "kit-logs/" "$n earlier kit transcript(s)"
}

# Final pass over every collected file. Masks values after secret-looking key
# names (SECRET, PASSWORD, PASSWD, TOKEN, CREDENTIAL with = or :, and KEY with
# = or as a quoted JSON key), URL credentials and bearer tokens. A KEY=VALUE
# line is masked to its end, so spaces in a value cannot hide its tail. Four
# characters of a pk- access key are kept; \x01 shields that prefix from the
# later rules. Values that already start with < are left as they are.
bnd_scrub() {
  local f
  local ks='[A-Za-z0-9_.-]*([Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo]?[Rr]?[Dd]|[Tt][Oo][Kk][Ee][Nn]|[Cc][Rr][Ee][Dd][Ee][Nn][Tt][Ii][Aa][Ll])[A-Za-z0-9_.-]*'
  local kk='[A-Za-z0-9_.-]*[Kk][Ee][Yy][A-Za-z0-9_.-]*' q="[\"']" sp='[[:space:]]*'
  local v='[^<\x01"'"'"'[:space:]][^"'"'"'[:space:]]*' a='^([[:space:]]*(export[[:space:]]+)?'
  local n=0
  # Every regular file under BND_DIR, found with a bash glob rather than find(1),
  # which minimal images lack; a missing tool must not skip the masking silently.
  for f in $(bnd_files); do
    LC_ALL=C sed -E -i \
      -e "s/${a}${kk}=)pk-([A-Za-z0-9]{1,4}).*$/\\1\\x01\\3<redacted>/" \
      -e "s/${a}(${ks}|${kk})=)[^<\x01].*$/\\1<redacted>/" \
      -e "s/(${kk}${q}?${sp}[=:]${sp}${q}?)pk-([A-Za-z0-9]{1,4})[A-Za-z0-9]*/\\1\\x01\\2<redacted>/g" \
      -e "s/(${ks}${q}?${sp}[=:]${sp}\")[^\"<\x01][^\"]*\"/\\1<redacted>\"/g" \
      -e "s/(${ks}${q}?${sp}[=:]${sp}')[^'<\x01][^']*'/\\1<redacted>'/g" \
      -e "s/(${ks}${q}?${sp}[=:]${sp})${v}/\\1<redacted>/g" \
      -e "s/(${kk}${sp}=${sp}\"|\"${kk}\"${sp}:${sp}\")[^\"<\x01][^\"]*\"/\\1<redacted>\"/g" \
      -e "s/(${kk}${sp}=${sp}')[^'<\x01][^']*'/\\1<redacted>'/g" \
      -e "s/(${kk}${sp}=${sp})${v}/\\1<redacted>/g" \
      -e 's/\x01/pk-/g' \
      -e 's#([A-Za-z][A-Za-z0-9+.-]*://)[^/@[:space:]"'"'"']+@#\1<redacted>@#g' \
      -e 's/([Bb]earer[[:space:]]+)[A-Za-z0-9._~+\/=-]+/\1<redacted>/g' \
      -- "$f" || return 1
    n=$((n + 1))
  done
  [ "$n" -gt 0 ] || return 1   # a bundle always has files; zero means the walk failed
}

# bnd_files - every regular, non-symlink file under BND_DIR, one per line. The
# names are made by this mode and contain no whitespace. Runs in a subshell so
# the glob options never leak into the rest of the kit.
bnd_files() (
  shopt -s globstar dotglob nullglob
  for f in "$BND_DIR"/**; do [ -f "$f" ] && [ ! -L "$f" ] && printf '%s\n' "$f"; done
)

bnd_report() {
  local e f d sz
  {
    printf 'StrongDM proxy cluster kit %s support bundle\n' "$KIT_VERSION"
    printf 'host %s, created %s\n\n' "$(kit_hostname)" "$(date '+%F %T %Z')"
    for e in "${BND_MANIFEST[@]}"; do
      f=${e%%|*}; d=${e#*|}
      sz=$(du -sk -- "$BND_DIR/$f" 2>/dev/null | awk '{print $1}')
      printf '%-34s %6s KB  %s\n' "$f" "${sz:-0}" "$d"
    done
    printf '\nNever included: %s, %s/state.kv and any secret value.\n' "$SDM_SIDECAR" "$SDM_HOME_DIR"
  } > "$BND_DIR/MANIFEST.txt"
}

mode_bundle() {
  local since host ts out tmp rc port e f
  kit_log_init bundle
  kit_banner "Support bundle - logs and config for support, secrets removed"
  kit_require_root
  since=$(bnd_since "${KIT_BUNDLE_SINCE:-24h}") || kit_die $KIT_EXIT_USAGE "KIT_BUNDLE_SINCE='${KIT_BUNDLE_SINCE:-}' is not a time window." \
    "Use a number with s, m, h, d or w, or a date such as 2026-01-31 08:00." "export KIT_BUNDLE_SINCE=24h"
  kit_have tar && kit_have gzip || kit_die $KIT_EXIT_PRECOND "tar and gzip are required to build the bundle." "" \
    "dnf install -y tar gzip      # or: apt-get install -y tar gzip"
  host=$(printf '%s' "$(kit_hostname)" | tr -c 'A-Za-z0-9.-' '_'); ts=$(date +%Y%m%d-%H%M%S)
  BND_NAME="sdm-proxy-cluster-kit-bundle-$host-$ts"
  out="/var/tmp/$BND_NAME.tar.gz"
  # Root-owned /var/tmp, private (0755 or tighter) or sticky (1777).
  kit_trusted_dir /var && [ ! -L /var/tmp ] && [ "$(stat -c %u /var/tmp 2>/dev/null)" = 0 ] &&
    { kit_trusted_dir /var/tmp || [ "$(stat -c %a /var/tmp)" = 1777 ]; } ||
    kit_die $KIT_EXIT_PRECOND "/var/tmp is not a safe place for the bundle." "" "ls -ld /var/tmp"
  tmp=$(mktemp -d /var/tmp/sdm-proxy-cluster-kit-bundle.XXXXXX) ||
    kit_die $KIT_EXIT_FAIL "Cannot create a private working directory in /var/tmp." "" "df -h /var/tmp"
  printf -v e 'rm -rf -- %q' "$tmp"; kit_on_exit "$e"
  BND_DIR="$tmp/$BND_NAME"
  (umask 077; mkdir "$BND_DIR") || kit_die $KIT_EXIT_FAIL "Cannot create the bundle directory." "" "df -h /var/tmp"
  umask 077

  kit_section "Collecting"
  info "check mode, without prompts and without a live Delinea login"
  bnd_check > "$BND_DIR/check.txt" 2>&1 </dev/null; rc=$?
  bnd_add check.txt "check mode report (exit $rc)"

  if kit_have journalctl; then
    info "journal for $SDM_UNIT since $since"
    bnd_run journal.txt "journalctl -u $SDM_UNIT --since '$since'" journalctl -u "$SDM_UNIT" --since "$since" --no-pager -o short-iso
  else
    bnd_missing journal.txt "journalctl is not installed"
  fi
  if kit_has_systemd; then
    info "systemd unit and status"
    bnd_run systemctl-cat.txt "systemctl cat $SDM_UNIT" systemctl cat "$SDM_UNIT"
    bnd_run systemctl-status.txt "systemctl status $SDM_UNIT" systemctl status --no-pager -l -n 30 "$SDM_UNIT"
  else
    bnd_missing systemctl.txt "systemd is not running on this host"
  fi

  if [ -f "$SDM_SYSCONFIG" ]; then
    info "$SDM_SYSCONFIG, secret values redacted"
    { printf '# %s (owner %s, mode %s); credential values, comments and unparsed lines are not shown\n' \
        "$SDM_SYSCONFIG" "$(stat -c %U:%G "$SDM_SYSCONFIG")" "$(stat -c %a "$SDM_SYSCONFIG")"
      kit_envfile_redacted "$SDM_SYSCONFIG"; } > "$BND_DIR/sysconfig-sdm-worker.txt"
    bnd_add sysconfig-sdm-worker.txt "$SDM_SYSCONFIG with secret values redacted"
  else
    bnd_missing sysconfig-sdm-worker.txt "$SDM_SYSCONFIG does not exist"
  fi

  # Names only: the CLI lists the sealed keys, and anything that is not a bare
  # key name is dropped.
  if [ ! -f "$SDM_SIDECAR" ]; then bnd_missing sealed-key-names.txt "no sealed secrets file at $SDM_SIDECAR"
  elif [ ! -x "$SDM_BIN" ] || ! getent passwd "$SDM_USER" >/dev/null 2>&1; then
    bnd_missing sealed-key-names.txt "$SDM_BIN or user $SDM_USER is missing, so the names cannot be listed"
  else
    info "names of the sealed node secrets (values are never read)"
    { echo "# names of the sealed node secrets in $SDM_SIDECAR (values are not included)"
      kit_as_worker "$SDM_HOME_DIR" timeout 20 "$SDM_BIN" nodesecrets list </dev/null 2>/dev/null | grep -E '^[A-Za-z_][A-Za-z0-9_]*$'
    } > "$BND_DIR/sealed-key-names.txt"
    bnd_add sealed-key-names.txt "names of the sealed node secrets"
  fi

  if [ -x "$SDM_BIN" ] && getent passwd "$SDM_USER" >/dev/null 2>&1; then
    bnd_run sdm-version.txt "sdm --version" kit_as_worker "$SDM_HOME_DIR" timeout 20 "$SDM_BIN" --version
  else
    bnd_missing sdm-version.txt "$SDM_BIN or user $SDM_USER is missing"
  fi

  info "OS, kernel, uptime and time synchronisation"
  bnd_host > "$BND_DIR/host.txt" 2>&1 </dev/null
  bnd_add host.txt "OS release, kernel, uptime, time sync"
  if port=$(bnd_port); then
    bnd_sockets "$port" > "$BND_DIR/sockets.txt" 2>&1 </dev/null
    bnd_add sockets.txt "listening sockets on the worker port $port"
  else
    bnd_missing sockets.txt "SDM_BIND_ADDRESS in $SDM_SYSCONFIG is not host:port"
  fi
  bnd_kit_logs || bnd_missing kit-logs "no earlier kit transcripts in /var/log/sdm-proxy-cluster-kit or $KIT_DIR/logs"

  kit_section "Removing secrets"
  # Defence in depth: these files must never be collected.
  for f in $(bnd_files); do
    case ${f##*/} in secretenv.enc|secretenv.enc.*|state.kv) rm -f -- "$f" || kit_die $KIT_EXIT_FAIL "Could not remove $f from the bundle." "No bundle was written." "";; esac
  done
  bnd_scrub || kit_die $KIT_EXIT_FAIL "Could not redact the collected files." "No bundle was written." "df -h /var/tmp"
  ok "masked values after secret-like keys, URL credentials and Authorization headers"
  bnd_report

  [ ! -e "$out" ] && [ ! -L "$out" ] || kit_die $KIT_EXIT_FAIL "$out already exists." "" "Wait a second and run the bundle again."
  tar -C "$tmp" -czf "$tmp/bundle.tar.gz" "$BND_NAME" && chmod 0600 "$tmp/bundle.tar.gz" &&
    mv -T -- "$tmp/bundle.tar.gz" "$out" || kit_die $KIT_EXIT_FAIL "Could not write $out." "" "df -h /var/tmp"
  ok "bundle written: $out ($(du -k "$out" | awk '{print $1}') KB, mode 0600 root)"

  kit_section "Manifest"
  sed -n '4,$p' "$BND_DIR/MANIFEST.txt" | while IFS= read -r e; do note "$e"; done
  printf '\n'
  warn "Read the bundle before you send it. Secret values are removed, but hostnames, IP addresses, account and resource names, and configuration remain."
  note "tar -tzf $out    # list the files"
  note "mkdir /tmp/review && tar -xzf $out -C /tmp/review    # unpack to read"
  kit_summary
}
