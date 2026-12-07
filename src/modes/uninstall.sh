# shellcheck shell=bash
# ============================================================================
# sdm-proxy-cluster-kit :: src/modes/uninstall.sh   (mode_uninstall)
#
# Stops the worker and removes everything the kit installed for it, for hosts
# that are decommissioned or reused. Only an install the kit recorded in its
# state file is removed; anything else is refused. Each step skips what is
# already gone and the state file is removed last, so a rerun finishes an
# interrupted removal. Private helpers use unin_.
#
# @env KIT_REMOVE  yes = allow removing the worker when non-interactive (instead of typing REMOVE)
# @env KIT_PURGE  yes = also remove the kit in /opt/sdm-proxy-cluster-kit and its run logs (backups are always kept)
# ============================================================================

UNIN_STATE="$KIT_DIR/install.state"            # written by install (INST_STATE_FILE)
UNIN_PENDING="$KIT_DIR/activation.pending"     # written by install (INST_PENDING_FILE)
UNIN_UNIT_FILE="/etc/systemd/system/$SDM_UNIT.service"
UNIN_DEBUG_RUNTIME=/run/sdm-proxy-cluster-kit-debug   # debug mode's DBG_RUNTIME
UNIN_CA_DIR=/etc/sdm-proxy-cluster-kit           # install's INST_CA_DIR (proxy CA bundle, KIT_CA_BUNDLE)
UNIN_PLAN=(); UNIN_FOREIGN=(); UNIN_OTHERS=()

unin_failed() {
  kit_die $KIT_EXIT_FAIL "$1" "${2:-}" "Correct the problem, then run the kit again and choose Remove worker. Finished steps are skipped."
}

# unin_user_pids USER -> PIDs of processes running as USER.
unin_user_pids() {
  local uid d
  uid=$(id -u "$1" 2>/dev/null) || return 0
  for d in /proc/[0-9]*; do
    [ "$(awk '/^Uid:/{print $2; exit}' "$d/status" 2>/dev/null)" = "$uid" ] && printf '%s\n' "${d#/proc/}"
  done
}

# Debug-mode leftovers: runtime drop-ins for the worker, expiry timers and
# their session state. They only exist until the next boot.
unin_debug_units() {
  local f
  for f in /run/systemd/system/sdmkit-debug-*.timer /run/systemd/system/sdmkit-debug-*.service; do
    [ -e "$f" ] || [ -L "$f" ] && printf '%s\n' "$f"
  done
}

# unin_unit_is_ours FILE -> 0 when FILE runs the worker the way install
# recognises its own: this kit's unit, or the `sdm install` unit of 0.1.x.
unin_unit_is_ours() {
  grep -qx "User=$SDM_USER" "$1" && grep -qx "ExecStart=$SDM_BIN worker" "$1" &&
    grep -Eqx "EnvironmentFile=-?$SDM_SYSCONFIG" "$1"
}

# Fills UNIN_PLAN (what exists and will be removed), UNIN_FOREIGN (reasons
# to refuse) and UNIN_OTHERS (StrongDM items that are left alone).
unin_inspect() {
  local h u frag pid user role exe ours=0 f
  UNIN_PLAN=(); UNIN_FOREIGN=(); UNIN_OTHERS=()
  { kit_trusted_file "$UNIN_STATE" || kit_trusted_file "$UNIN_PENDING"; } && ours=1

  if kit_has_systemd && kit_unit_exists "$SDM_UNIT"; then
    frag=$(kit_unit_prop "$SDM_UNIT" FragmentPath)
    if [ -n "$frag" ] && [ "$frag" != "$UNIN_UNIT_FILE" ]; then
      UNIN_FOREIGN+=("unit $SDM_UNIT is loaded from $frag, not $UNIN_UNIT_FILE")
    fi
  fi
  if [ -e "$UNIN_UNIT_FILE" ] || [ -L "$UNIN_UNIT_FILE" ]; then
    if [ -L "$UNIN_UNIT_FILE" ] || ! unin_unit_is_ours "$UNIN_UNIT_FILE"; then
      UNIN_FOREIGN+=("$UNIN_UNIT_FILE does not run $SDM_BIN as $SDM_USER the way the kit writes it")
    fi
    UNIN_PLAN+=("systemd unit $UNIN_UNIT_FILE (stopped and disabled first)")
    grep -qx 'AmbientCapabilities=CAP_NET_BIND_SERVICE' "$UNIN_UNIT_FILE" 2>/dev/null &&
      UNIN_PLAN+=("capability CAP_NET_BIND_SERVICE for ports below 1024 (granted by that unit only)")
  fi
  for f in "$UNIN_UNIT_FILE.d" "/run/systemd/system/$SDM_UNIT.service.d"; do
    [ -e "$f" ] || [ -L "$f" ] && UNIN_PLAN+=("unit drop-ins $f")
  done
  while IFS= read -r f; do [ -n "$f" ] && UNIN_PLAN+=("debug expiry unit $f"); done < <(unin_debug_units)
  [ -e "$UNIN_DEBUG_RUNTIME" ] && UNIN_PLAN+=("debug session state $UNIN_DEBUG_RUNTIME")
  if [ -e "$SDM_SYSCONFIG" ]; then
    h=$(kit_envfile_get "$SDM_SYSCONFIG" SDM_HOME 2>/dev/null); h=${h//[\"\']/}
    [ -z "$h" ] || [ "$h" = "$SDM_HOME_DIR" ] || UNIN_FOREIGN+=("$SDM_SYSCONFIG sets SDM_HOME=$h, not $SDM_HOME_DIR")
    UNIN_PLAN+=("worker environment $SDM_SYSCONFIG")
  fi
  [ -e "$UNIN_CA_DIR/ca-bundle.pem" ] && UNIN_PLAN+=("proxy CA bundle $UNIN_CA_DIR/ca-bundle.pem (the worker's SSL_CERT_FILE)")
  if getent passwd "$SDM_USER" >/dev/null 2>&1; then
    h=$(getent passwd "$SDM_USER" | awk -F: '{print $6; exit}')
    [ "$h" = "$SDM_USER_HOME" ] || UNIN_FOREIGN+=("user $SDM_USER has home $h, not $SDM_USER_HOME")
    [ "$(id -u "$SDM_USER")" != 0 ] || UNIN_FOREIGN+=("user $SDM_USER has UID 0")
    UNIN_PLAN+=("user account $SDM_USER")
  fi
  if [ -e "$SDM_USER_HOME" ] || [ -L "$SDM_USER_HOME" ]; then
    [ -d "$SDM_USER_HOME" ] && [ ! -L "$SDM_USER_HOME" ] || UNIN_FOREIGN+=("$SDM_USER_HOME is not a plain directory")
    UNIN_PLAN+=("$SDM_USER_HOME with the worker identity and sealed secrets ($SDM_HOME_DIR)")
  fi
  if [ -e "$SDM_BIN" ] || [ -L "$SDM_BIN" ]; then UNIN_PLAN+=("StrongDM CLI $SDM_BIN, and $SDM_PREFIX when nothing else is in it"); fi
  for f in "$SDM_PREFIX" "$SDM_PREFIX/bin"; do
    [ ! -L "$f" ] || UNIN_FOREIGN+=("$f is a symbolic link")
  done
  if [ -d "$KIT_DIR/replacement" ] && [ -n "$(ls -A "$KIT_DIR/replacement" 2>/dev/null)" ]; then
    UNIN_FOREIGN+=("an interrupted replacement of another StrongDM install is recorded in $KIT_DIR/replacement; run install to recover it first")
  fi

  # Other StrongDM services and processes are reported and left alone. One
  # running as the service account would lose its account, so that refuses.
  for u in "${KIT_FOREIGN_UNITS[@]}"; do
    [ "$u" != "$SDM_UNIT" ] && kit_unit_exists "$u" && UNIN_OTHERS+=("systemd unit $u")
  done
  while IFS='|' read -r pid user role exe _ _; do
    [[ $pid =~ ^[0-9]+$ ]] || continue
    [ "$(sed -n 's#.*/\([^/]*\)\.service.*#\1#p' "/proc/$pid/cgroup" 2>/dev/null | head -1)" = "$SDM_UNIT" ] && continue
    if [ "$user" = "$SDM_USER" ] && [ "$role" != worker ]; then
      UNIN_FOREIGN+=("sdm $role process $pid runs as $SDM_USER outside $SDM_UNIT")
    elif [ "$user" != "$SDM_USER" ]; then
      UNIN_OTHERS+=("sdm $role process $pid ($exe) as $user")
    fi
  done < <(kit_find_node_procs)

  if [ "$ours" = 0 ] && [ ${#UNIN_PLAN[@]} -gt 0 ]; then
    UNIN_FOREIGN=("no kit record in $UNIN_STATE: this worker was not installed by $KIT_NAME" "${UNIN_FOREIGN[@]}")
  fi
  [ "$ours" = 1 ] && UNIN_PLAN+=("installation record $UNIN_STATE")
  return 0
}

# ---------------------------------------------------------------- removal steps
unin_stop_debug() {
  local f u
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    u=${f##*/}
    if kit_has_systemd; then timeout 30s systemctl stop "$u" </dev/null >/dev/null 2>&1 || true; fi
    rm -f -- "$f" || unin_failed "Cannot remove $f."
    ok "removed debug expiry unit $u"
  done < <(unin_debug_units)
  f="/run/systemd/system/$SDM_UNIT.service.d"
  if [ -e "$f" ] || [ -L "$f" ]; then rm -rf -- "$f" || unin_failed "Cannot remove $f."; ok "removed runtime drop-ins $f"; fi
  if [ -e "$UNIN_DEBUG_RUNTIME" ] || [ -L "$UNIN_DEBUG_RUNTIME" ]; then
    rm -rf -- "$UNIN_DEBUG_RUNTIME" || unin_failed "Cannot remove $UNIN_DEBUG_RUNTIME."
    ok "removed debug session state $UNIN_DEBUG_RUNTIME"
  fi
}

unin_stop_worker() {
  local pids i
  if kit_has_systemd && kit_unit_exists "$SDM_UNIT"; then
    systemctl stop "$SDM_UNIT" </dev/null || unin_failed "Cannot stop $SDM_UNIT." "systemctl status $SDM_UNIT shows why."
    ok "stopped $SDM_UNIT"
    systemctl disable "$SDM_UNIT" </dev/null >/dev/null 2>&1 || unin_failed "Cannot disable $SDM_UNIT."
    if [ "$(systemctl is-enabled "$SDM_UNIT" 2>/dev/null </dev/null)" = enabled-runtime ]; then
      systemctl disable --runtime "$SDM_UNIT" </dev/null >/dev/null 2>&1 || unin_failed "Cannot disable runtime enablement for $SDM_UNIT."
    fi
    ok "disabled $SDM_UNIT"
  elif ! kit_has_systemd; then
    info "systemd is not running; skipping stop and disable"
  fi
  # Enablement links left behind when the unit file was removed earlier.
  for i in /etc/systemd/system/*.wants/"$SDM_UNIT.service"; do
    [ -L "$i" ] || continue
    rm -f -- "$i" || unin_failed "Cannot remove $i."
    ok "removed enablement link $i"
  done
  # The service account must be idle before it is deleted.
  pids=$(unin_user_pids "$SDM_USER" | tr '\n' ' ')
  if [ -n "${pids// /}" ]; then
    warn "stopping processes still running as $SDM_USER: $pids"
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null
    for i in 1 2 3 4 5 6 7 8 9 10; do [ -z "$(unin_user_pids "$SDM_USER")" ] && break; sleep 1; done
    pids=$(unin_user_pids "$SDM_USER" | tr '\n' ' ')
    # shellcheck disable=SC2086
    [ -z "${pids// /}" ] || { kill -KILL $pids 2>/dev/null; sleep 1; }
    [ -z "$(unin_user_pids "$SDM_USER")" ] || unin_failed "Processes running as $SDM_USER did not stop." "PIDs: $(unin_user_pids "$SDM_USER" | tr '\n' ' ')"
  fi
}

unin_remove_unit() {
  local f changed=0
  for f in "$UNIN_UNIT_FILE" "$UNIN_UNIT_FILE.d"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rm -rf -- "$f" || unin_failed "Cannot remove $f."
    ok "removed $f"; changed=1
  done
  if kit_has_systemd; then
    systemctl daemon-reload </dev/null || unin_failed "systemctl daemon-reload failed."
    systemctl reset-failed "$SDM_UNIT" </dev/null >/dev/null 2>&1 || true
    [ "$changed" = 0 ] || ok "systemd reloaded; $SDM_UNIT is gone"
  fi
}

unin_remove_config() {
  local f
  for f in "$SDM_SYSCONFIG" "$SDM_SYSCONFIG".??????; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    rm -f -- "$f" || unin_failed "Cannot remove $f."
    ok "removed $f"
  done
  # Only the files install writes there; the directory goes only if nothing else is in it.
  for f in "$UNIN_CA_DIR/ca-bundle.pem" "$UNIN_CA_DIR"/.ca-bundle.??????; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    rm -f -- "$f" || unin_failed "Cannot remove $f."
    ok "removed $f"
  done
  if [ -d "$UNIN_CA_DIR" ] && [ ! -L "$UNIN_CA_DIR" ]; then
    if rmdir -- "$UNIN_CA_DIR" 2>/dev/null; then ok "removed $UNIN_CA_DIR"
    else info "kept $UNIN_CA_DIR: it holds files the kit did not put there"; fi
  fi
}

unin_remove_account() {
  local uid="" owner f
  if getent passwd "$SDM_USER" >/dev/null 2>&1; then uid=$(id -u "$SDM_USER"); fi
  if [ -d "$SDM_USER_HOME" ] && [ ! -L "$SDM_USER_HOME" ]; then
    owner=$(stat -c %u "$SDM_USER_HOME")
    if [ -n "$uid" ] && [ "$owner" != "$uid" ] && [ "$owner" != 0 ]; then
      unin_failed "$SDM_USER_HOME belongs to UID $owner, not $SDM_USER." "It was left in place."
    fi
    rm -rf --one-file-system -- "$SDM_USER_HOME" || unin_failed "Cannot remove $SDM_USER_HOME."
    ok "removed $SDM_USER_HOME (worker identity and sealed secrets)"
  fi
  [ -n "$uid" ] || return 0
  for f in "/var/mail/$SDM_USER" "/var/spool/mail/$SDM_USER"; do
    [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %u "$f")" = "$uid" ] && rm -f -- "$f"
  done
  userdel "$SDM_USER" </dev/null || unin_failed "Cannot delete user $SDM_USER." "userdel printed the reason above."
  ok "deleted user $SDM_USER"
  if getent group "$SDM_USER" >/dev/null 2>&1; then
    info "group $SDM_USER remains; it may predate the kit. Remove it with: groupdel $SDM_USER"
  fi
}

unin_remove_binary() {
  local f
  [ -d "$SDM_PREFIX" ] && [ ! -L "$SDM_PREFIX" ] || return 0
  if [ -d "$SDM_PREFIX/bin" ] && [ ! -L "$SDM_PREFIX/bin" ]; then
    for f in "$SDM_BIN" "$SDM_PREFIX/bin"/.sdm.??????; do
      [ -e "$f" ] || [ -L "$f" ] || continue
      rm -f -- "$f" || unin_failed "Cannot remove $f."
      ok "removed $f"
    done
    rmdir -- "$SDM_PREFIX/bin" 2>/dev/null || true
  fi
  if rmdir -- "$SDM_PREFIX" 2>/dev/null; then ok "removed $SDM_PREFIX"
  elif [ -d "$SDM_PREFIX" ]; then info "$SDM_PREFIX still holds other files and was left in place: $(ls -A "$SDM_PREFIX" | tr '\n' ' ')"; fi
}

unin_remove_records() {
  local f
  for f in "$UNIN_PENDING" "$KIT_DIR/tmp"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rm -rf -- "$f" || unin_failed "Cannot remove $f."
  done
  if [ -e "$UNIN_STATE" ]; then rm -f -- "$UNIN_STATE" || unin_failed "Cannot remove $UNIN_STATE."; ok "removed the installation record $UNIN_STATE"; fi
}

unin_purge() {
  local d
  for d in "$KIT_DIR" "$KIT_LOG_DIR" /var/log/sdm-proxy-cluster-kit; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    rm -rf -- "$d" || unin_failed "Cannot remove $d."
    ok "removed $d"
  done
}

mode_uninstall() {
  local i purge=no total=3
  kit_require_root
  case ${KIT_PURGE:-no} in
    yes) purge=yes;;
    no|"") ;;
    *) kit_die $KIT_EXIT_USAGE "KIT_PURGE must be yes or no." "" "export KIT_PURGE=yes   # also remove the kit and its logs";;
  esac
  unin_inspect
  if [ ${#UNIN_PLAN[@]} -eq 0 ] && [ ${#UNIN_FOREIGN[@]} -eq 0 ] && { [ "$purge" = no ] || [ ! -e "$KIT_DIR" ]; }; then
    kit_banner "Remove worker - stop it and remove everything the kit installed"
    ok "No StrongDM worker installed by the kit was found. Nothing to remove."
    return 0
  fi
  kit_log_init uninstall
  kit_banner "Remove worker - stop it and remove everything the kit installed"
  if [ -d "$KIT_DIR" ]; then kit_lock_changes; unin_inspect; fi

  kit_step 1 $total "What will be removed"
  if [ ${#UNIN_FOREIGN[@]} -gt 0 ]; then
    for i in "${UNIN_FOREIGN[@]}"; do fail "$i"; done
    kit_die $KIT_EXIT_PRECOND "This StrongDM install was not made by the kit, or was changed since." \
      "Remove worker only removes what the kit installed and recorded in $UNIN_STATE. Nothing was changed." \
      "Remove the other install with the tool that created it, or review the items listed above."
  fi
  for i in "${UNIN_PLAN[@]}"; do note "remove: $i"; done
  if [ "$purge" = yes ]; then
    note "remove: the kit in $KIT_DIR and its run logs in $KIT_LOG_DIR (KIT_PURGE=yes)"
  else
    note "keep:   the kit in $KIT_DIR and its run logs in $KIT_LOG_DIR"
  fi
  note "keep:   backups in $KIT_BACKUP_DIR (never removed)"
  for i in "${UNIN_OTHERS[@]}"; do note "keep:   $i (not installed by the kit)"; done
  if kit_has_systemd && [ "$(systemctl is-active "$SDM_UNIT" 2>/dev/null </dev/null)" = active ]; then
    warn "$SDM_UNIT is running. Removing it DROPS every active session going through this worker."
    note "(other workers in the proxy cluster keep serving; users reconnect through them)"
  fi

  kit_step 2 $total "Confirm"
  if kit_noninteractive; then
    [ "${KIT_REMOVE:-}" = yes ] || kit_die $KIT_EXIT_USAGE "Removing the worker needs explicit consent." \
      "There is no terminal to type REMOVE on. Nothing was changed." "export KIT_REMOVE=yes and re-run (review the list above first)"
    ok "KIT_REMOVE=yes"
  else
    kit_confirm_typed REMOVE "Remove the worker and everything listed above?" ||
      kit_die $KIT_EXIT_ABORTED "Stopped at your request." "Nothing was changed." ""
    ok "operator confirmed REMOVE"
  fi

  kit_step 3 $total "Removing"
  unin_stop_debug
  unin_stop_worker
  unin_remove_unit
  unin_remove_config
  unin_remove_account
  unin_remove_binary
  unin_remove_records
  if [ "$purge" = yes ]; then unin_purge; KIT_LOG_FILE="(removed with KIT_PURGE=yes)"; fi

  kit_section "Done"
  ok "the worker and everything the kit installed for it are removed"
  if [ "$purge" = no ]; then info "kept: the kit in $KIT_DIR and its run logs in $KIT_LOG_DIR (KIT_PURGE=yes removes them)"; fi
  info "kept: backups in $KIT_BACKUP_DIR"
  warn "The proxy cluster key this worker used is still valid. This host can no longer use it."
  note "If no other worker uses that key, remove it in the Admin UI: Networking > Proxy Clusters > (your cluster)."
  kit_summary
}
