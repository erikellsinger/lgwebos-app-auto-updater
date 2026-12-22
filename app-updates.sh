#!/opt/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Erik Ellsinger. Licensed under the MIT License; see LICENSE.
# app-updates.sh — check and apply homebrew app updates on a rooted webOS TV.
# Mirrors the Homebrew Channel flow: fetch repo manifest, compare versions,
# download ipk, verify sha256, install via appInstallService/dev/install.
# Never touches Homebrew Channel itself.
#
# Usage: app-updates.sh [--check] [--apply] [--list-installed] [--help]
set -u

VERSION="0.3.3"
CONF="${APP_UPDATES_CONF:-/opt/etc/app-updates.conf}"
LOG="${APP_UPDATES_LOG:-/opt/var/log/app-updates.log}"
STATE="${APP_UPDATES_STATE:-/opt/etc/app-updates.enrolled}"
WORKDIR="/tmp/app-updates"

# Hard exclusions: apps this script must never touch (self-update has
# root-loss history; the updater app manages itself).
NEVER_TOUCH="org.webosbrew.hbchannel org.webosbrew.safeupdate"

# Defaults, overridable in the config file.
REPOS=()
WHITELIST=()
GOTIFY_URL=""
GOTIFY_TOKEN=""
TOAST="yes"
LOG_MAX_BYTES="262144"
AUTO_ENROLL="no"
INSTALL_TIMEOUT_MS="300000"
MIN_FREE_MB="32"
MIN_TMP_MB="256"
REPAIR_STALE_STATE="yes"
KEEP_FAILED_IPK="yes"

# ---------------------------------------------------------------- helpers

log() {
  mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG" 2>/dev/null || echo "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}
enrolled_now=()

# Keep the log bounded: past LOG_MAX_BYTES (default 256 KiB), discard the
# oldest content in place — only the most recent LOG_MAX_BYTES survive.
rotate_log() {
  [ -f "$LOG" ] || return 0
  local size
  size=$(wc -c < "$LOG" 2>/dev/null) || return 0
  if [ "$size" -gt "$LOG_MAX_BYTES" ]; then
    tail -c "$LOG_MAX_BYTES" "$LOG" > "$LOG.tmp" 2>/dev/null && \
      sed -i '1{/^[0-9]\{4\}-/!d}' "$LOG.tmp" 2>/dev/null; \
      mv -f "$LOG.tmp" "$LOG" 2>/dev/null || rm -f "$LOG.tmp"
  fi
  return 0
}

# ar_write_member OUT NAME FILE — append one member to a System V ar archive.
# GNU ar writes trailing-slash member names and mode bits that some webOS
# parsers reject, so the repack path writes the 60-byte headers itself.
ar_write_member() {
  local out="$1" name="$2" file="$3" size
  size=$(wc -c < "$file" 2>/dev/null) || return 1
  [ -n "$size" ] || return 1
  printf '%-16s%-12s%-6s%-6s%-8s%-10s\140\n' \
    "$name" "1760000000" "0" "0" "100644" "$size" >> "$out" || return 1
  cat "$file" >> "$out" || return 1
  [ $((size % 2)) -eq 1 ] && printf '\n' >> "$out"
  return 0
}

# normalize_ipk — repack packages whose tar members carry zeroed
# (1970-01-01) timestamps, which webOS rejects as "implausibly old".
# The archive is rebuilt with bare member names, mode 100644, and fixed
# timestamps, matching what appinstalld accepts. No-op otherwise.
# Needs GNU tar and binutils ar (opkg install tar binutils); without them the
# original package is installed unchanged.
normalize_ipk() {
  local ipk="$1" work out
  command -v ar >/dev/null 2>&1 || return 0
  command -v gzip >/dev/null 2>&1 || return 0
  tar --version 2>/dev/null | grep -q GNU || return 0

  work=$(mktemp -d /tmp/ipkrepack.XXXXXX 2>/dev/null) || return 0
  if ! ( cd "$work" && ar x "$ipk" ) 2>/dev/null; then
    rm -rf "$work"
    return 0
  fi
  if [ ! -f "$work/debian-binary" ] || [ ! -f "$work/control.tar.gz" ] || [ ! -f "$work/data.tar.gz" ]; then
    rm -rf "$work"
    return 0
  fi

  # Check both archives. A package can carry epoch times only in data.
  if ! { tar tvzf "$work/control.tar.gz" 2>/dev/null
         tar tvzf "$work/data.tar.gz" 2>/dev/null; } | grep -qE '1970[-/]01[-/]01'; then
    rm -rf "$work"
    return 0
  fi

  log "Repacking $(basename "$ipk"): epoch timestamps detected"
  mkdir -p "$work/ctl" "$work/dat"
  if ! tar xzf "$work/control.tar.gz" -C "$work/ctl" 2>/dev/null || \
     ! tar xzf "$work/data.tar.gz" -C "$work/dat" 2>/dev/null; then
    log "WARN: repack failed for $(basename "$ipk"), installing original"
    rm -rf "$work"
    return 0
  fi

  if ! tar --mtime='2026-01-01 00:00:00' --owner=0 --group=0 --numeric-owner \
         -czf "$work/control.new.tar.gz" -C "$work/ctl" . 2>/dev/null || \
     ! tar --mtime='2026-01-01 00:00:00' --owner=0 --group=0 --numeric-owner \
         -czf "$work/data.new.tar.gz" -C "$work/dat" . 2>/dev/null; then
    log "WARN: repack failed for $(basename "$ipk"), installing original"
    rm -rf "$work"
    return 0
  fi

  out="$work/repacked.ipk"
  if ! printf '!<arch>\n' > "$out" || \
     ! ar_write_member "$out" debian-binary "$work/debian-binary" || \
     ! ar_write_member "$out" control.tar.gz "$work/control.new.tar.gz" || \
     ! ar_write_member "$out" data.tar.gz "$work/data.new.tar.gz"; then
    log "WARN: repack failed for $(basename "$ipk"), installing original"
    rm -rf "$work"
    return 0
  fi

  if ! ar t "$out" >/dev/null 2>&1; then
    log "WARN: repack produced an unreadable archive, installing original"
    rm -rf "$work"
    return 0
  fi

  if ! mv "$out" "$ipk"; then
    log "WARN: could not replace $(basename "$ipk"), installing original"
    rm -rf "$work"
    return 0
  fi
  log "Repacked $(basename "$ipk") with normalized timestamps"
  rm -rf "$work"
}

# Auto-enroll state ($STATE): one app id per line; a "!" prefix marks an id
# the user opted out of while it stayed installed. Entries for apps that are
# no longer installed are dropped, so a reinstall is treated as new again.
declare -A STATE_IN STATE_OUT

load_state() {
  STATE_IN=(); STATE_OUT=()
  [ -f "$STATE" ] || return 0
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      '!'*) STATE_OUT["${line#!}"]=1 ;;
      *)    STATE_IN["$line"]=1 ;;
    esac
  done < "$STATE"
}

save_state() {
  local id
  {
    for id in "${!STATE_IN[@]}"; do echo "$id"; done
    for id in "${!STATE_OUT[@]}"; do echo "!$id"; done
  } > "$STATE" 2>/dev/null || true
}

# enroll_apps — with AUTO_ENROLL="yes", every installed app that is not yet
# tracked in $STATE, not already in WHITELIST, and not excluded gets
# enrolled. --apply persists the state; --check only reports (enrolled_now).
# State entries for uninstalled apps are pruned, and enrolled ids count as
# whitelisted for the rest of the run.
enroll_apps() {
  enrolled_now=()
  [ "$AUTO_ENROLL" != "yes" ] && return 0
  load_state
  local iid
  for iid in "${!STATE_IN[@]}"; do
    if [ -z "${INSTALLED_VER[$iid]:-}" ] || is_excluded "$iid"; then
      unset 'STATE_IN[$iid]'
    fi
  done
  for iid in "${!STATE_OUT[@]}"; do
    if [ -z "${INSTALLED_VER[$iid]:-}" ] || is_excluded "$iid"; then
      unset 'STATE_OUT[$iid]'
    fi
  done
  for iid in "${!INSTALLED_VER[@]}"; do
    is_excluded "$iid" && continue
    if [ -n "${STATE_IN[$iid]:-}" ] || [ -n "${STATE_OUT[$iid]:-}" ]; then
      continue
    fi
    if [ ${#WHITELIST[@]} -gt 0 ] && \
       printf '%s\n' "${WHITELIST[@]}" | grep -qx "$iid"; then
      continue
    fi
    enrolled_now+=("$iid")
    [ "$ACTION" = "--apply" ] && STATE_IN["$iid"]=1
  done
  if [ "$ACTION" = "--apply" ]; then
    save_state
    if [ ${#STATE_IN[@]} -gt 0 ]; then
      WHITELIST+=("${!STATE_IN[@]}")
    fi
  fi
}

usage() {
  cat <<EOF
app-updates.sh $VERSION — homebrew app updater for rooted webOS TVs

  --check          list available updates (default; installs nothing)
  --apply          download, verify and install updates for whitelisted apps
  --list-installed print all installed dev apps with id and version
  --help           this help

Config: $CONF  (repos, WHITELIST, AUTO_ENROLL, Gotify)
Log:    $LOG
EOF
}

# versionHigher OLD NEW — exit 0 if NEW > OLD (numeric segment compare,
# same idea as Homebrew Channel's versionHigher).
version_higher() {
  local old="$1" new="$2"
  local o n i len
  read -r -a o <<< "$(printf '%s' "$old" | tr -c '0-9' ' ')"
  read -r -a n <<< "$(printf '%s' "$new" | tr -c '0-9' ' ')"
  local len=${#o[@]}
  [ ${#n[@]} -gt $len ] && len=${#n[@]}
  for ((i = 0; i < len; i++)); do
    local a=${o[$i]:-0}
    local b=${n[$i]:-0}
    if [ "$b" -gt "$a" ]; then return 0; fi
    if [ "$b" -lt "$a" ]; then return 1; fi
  done
  return 1
}

# Installed dev apps: prints "id<TAB>version<TAB>path"
installed_apps() {
  local dir f
  for dir in /media/developer/apps/usr/palm/applications \
             /media/developer/usr/palm/applications; do
    [ -d "$dir" ] || continue
    for f in "$dir"/*/appinfo.json; do
      [ -f "$f" ] || continue
      jq -r '[.id, .version, input_filename] | @tsv' "$f" 2>/dev/null || true
    done
  done
}

is_excluded() {
  local id="$1" x
  for x in $NEVER_TOUCH; do
    [ "$id" = "$x" ] && return 0
  done
  return 1
}

# fetch_repo URL NAME — prints "id<TAB>version<TAB>ipkUrl<TAB>sha256"
fetch_repo() {
  local url="$1" name="$2"
  curl -fsSL --max-time 60 "$url" 2>>"$LOG" | \
    jq -r --arg repo "$name" '
      .packages[]?
      | . as $p
      | ($p.manifest // $p) as $m
      | [$m.id // $p.id, $m.version // "", $m.ipkUrl // "",
         ($m.ipkHash.sha256 // ""), $repo] | @tsv' 2>>"$LOG" || {
    log "WARN: failed to fetch repo $name ($url)"
    return 1
  }
}

toast() {
  local msg="$1"
  [ "$TOAST" = "yes" ] || return 0
  # Strip characters that would break the JSON payload.
  msg=$(echo "$msg" | tr -d '"\')
  luna-send -n 1 -f luna://com.webos.notification/createToast \
    "{\"sourceId\":\"app-updates\",\"message\":\"$msg\"}" >/dev/null 2>&1 || true
}

gotify() {
  local title="$1" body="$2" priority="${3:-5}"
  [ -n "$GOTIFY_URL" ] && [ -n "$GOTIFY_TOKEN" ] || return 0
  jq -n --arg t "$title" --arg b "$body" --argjson p "$priority" \
    '{title: $t, message: $b, priority: $p}' 2>/dev/null | \
    curl -fsS --max-time 20 \
      -H 'Content-Type: application/json' \
      -X POST "${GOTIFY_URL%/}/message?token=${GOTIFY_TOKEN}" \
      --data-binary @- >/dev/null 2>>"$LOG" || \
    log "WARN: Gotify notification failed"
}

# ---------------------------------------------------------------- install helpers

INSTALL_ERROR=""

free_kb() {
  df -k "$1" 2>/dev/null | awk 'NR==2 {print $4}'
}

ipk_data_bytes() {
  local ipk="$1" work size
  command -v ar >/dev/null 2>&1 || return 1
  command -v gzip >/dev/null 2>&1 || return 1
  work=$(mktemp -d /tmp/ipk-size.XXXXXX 2>/dev/null) || return 1
  if ! ( cd "$work" && ar p "$ipk" data.tar.gz > data.tar.gz ) 2>/dev/null; then
    rm -rf "$work"
    return 1
  fi
  if ! gzip -t "$work/data.tar.gz" 2>/dev/null; then
    rm -rf "$work"
    return 1
  fi
  size=$(gzip -dc "$work/data.tar.gz" 2>/dev/null | wc -c)
  rm -rf "$work"
  [ -n "$size" ] && [ "$size" -gt 0 ] && printf '%s\n' "$size"
}

opkg_status_state() {
  local id="$1" status=/media/developer/apps/var/lib/opkg/status
  [ -f "$status" ] || return 0
  awk -v pkg="$id" '
    BEGIN { RS=""; FS="\n" }
    $1 == "Package: " pkg {
      for (i = 1; i <= NF; i++)
        if ($i ~ /^Status: /) { sub(/^Status: /, "", $i); print $i; exit }
    }
  ' "$status"
}

# repair_stale_state ID — a failed install can leave the package registered at
# the target version as "half-installed" while the app directory still holds
# the old version. appinstalld then refuses every retry. Remove only that
# package's status stanza, after backing up the database.
repair_stale_state() {
  local id="$1" status=/media/developer/apps/var/lib/opkg/status state mode
  [ -f "$status" ] || return 0
  state=$(opkg_status_state "$id")
  [ "$state" = "install ok half-installed" ] || return 0
  if [ "${REPAIR_STALE_STATE:-yes}" != "yes" ]; then
    log "WARN: $id has a stale half-installed record; set REPAIR_STALE_STATE=yes to repair"
    return 1
  fi
  cp -p "$status" "$status.before-app-updates" || return 1
  mode=$(stat -c '%a' "$status" 2>/dev/null || echo 644)
  if ! sed -i "/^Package: ${id}$/,/^\$/d" "$status"; then
    log "WARN: could not remove stale record for $id"
    return 1
  fi
  chmod "$mode" "$status" 2>/dev/null || true
  sync
  log "Repaired stale half-installed record for $id (backup: $status.before-app-updates)"
  return 0
}

# install_ipk ID IPK TARGET APPINFO — wait for the terminal install state
# instead of firing and forgetting. Returns 0 only when appinstalld reports
# "installed" and the appinfo version matches TARGET.
install_ipk() {
  local id="$1" ipk="$2" target="$3" appinfo="$4"
  local out="$WORKDIR/install-$id.log"
  local timeout="${INSTALL_TIMEOUT_MS:-300000}"
  local line state err rc=0 saw_installed=0 now i

  INSTALL_ERROR=""
  : > "$out" 2>/dev/null || true

  luna-send -i -w "$timeout" luna://com.webos.appInstallService/dev/install \
    "{\"id\":\"$id\",\"ipkUrl\":\"$ipk\",\"subscribe\":true}" >> "$out" 2>&1 || rc=$?

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    state=$(printf '%s\n' "$line" | jq -r '.details.state // empty' 2>/dev/null) || state=""
    [ "$state" = "installed" ] && saw_installed=1

    err=$(printf '%s\n' "$line" | jq -r '.errorText // .details.errorText // empty' 2>/dev/null) || err=""
    if [ -n "$err" ] && [ "$saw_installed" -eq 0 ]; then
      case "$err" in
        *disconnected*) : ;;
        *) INSTALL_ERROR="$err" ;;
      esac
    fi

    if [ "$saw_installed" -eq 0 ] && \
       printf '%s\n' "$line" | grep -q '"errorCode"[[:space:]]*:[[:space:]]*-'; then
      [ -n "$INSTALL_ERROR" ] || INSTALL_ERROR="install service error"
    fi
  done < "$out"

  if [ "$saw_installed" -eq 0 ] && grep -q '"state"[[:space:]]*:[[:space:]]*"installed"' "$out"; then
    saw_installed=1
  fi

  if [ "$saw_installed" -eq 0 ]; then
    [ -n "$INSTALL_ERROR" ] || INSTALL_ERROR="no terminal installed state (luna-send rc=$rc)"
    return 1
  fi

  for i in 1 2 3 4 5 6 7 8 9 10; do
    now=$(jq -r '.version // empty' "$appinfo" 2>/dev/null) || now=""
    [ "$now" = "$target" ] && return 0
    sleep 1
  done

  INSTALL_ERROR="installed state seen but appinfo version is ${now:-unknown}, expected $target"
  return 1
}

# ---------------------------------------------------------------- startup

[ -f "$CONF" ] && . "$CONF"

rotate_log

command -v jq >/dev/null || die "jq not found — run: opkg install jq"
command -v curl >/dev/null || die "curl not found — run: opkg install curl"

mkdir -p "$WORKDIR" 2>/dev/null || die "cannot create $WORKDIR"
tmp_free_kb=$(free_kb /tmp)
if [ -n "$tmp_free_kb" ] && [ "$tmp_free_kb" -lt $(( ${MIN_TMP_MB:-256} * 1024 )) ]; then
  die "/tmp has less than ${MIN_TMP_MB:-256} MiB free; refusing to download packages"
fi

ACTION="${1:---check}"
case "$ACTION" in
  --help|-h) usage; exit 0 ;;
  --list-installed)
    installed_apps | sort
    exit 0
    ;;
  --check|--apply) ;;
  *) usage; die "unknown option: $ACTION" ;;
esac

[ ${#REPOS[@]} -gt 0 ] || die "no repos configured in $CONF"

# Build the candidate table: id -> newest available (version, ipk, sha, repo).
MANIFEST_CACHE="$WORKDIR/repos.tsv"
mkdir -p "$WORKDIR"
: > "$MANIFEST_CACHE"
for entry in "${REPOS[@]}"; do
  url="${entry%%|*}"
  name="${entry#*|}"
  [ "$url" = "$name" ] && name=$(echo "$url" | sed 's#https\?://##; s#/.*##')
  fetch_repo "$url" "$name" >> "$MANIFEST_CACHE" || true
done
[ -s "$MANIFEST_CACHE" ] || die "no repo data could be fetched"

# ---------------------------------------------------------------- check

declare -A INSTALLED_PATH
declare -A INSTALLED_VER
while IFS=$'\t' read -r iid iver ipath; do
  [ -n "$iid" ] || continue
  INSTALLED_PATH[$iid]="$ipath"
  INSTALLED_VER[$iid]="$iver"
done < <(installed_apps)

enroll_apps

# Best available version per app across repos.
declare -A BEST_VER BEST_IPK BEST_SHA BEST_REPO
while IFS=$'\t' read -r rid rver ripk rsha rrepo; do
  [ -n "$rid" ] || continue
  if [ -z "${BEST_VER[$rid]+x}" ] || version_higher "${BEST_VER[$rid]}" "$rver"; then
    BEST_VER[$rid]="$rver"
    BEST_IPK[$rid]="$ripk"
    BEST_SHA[$rid]="$rsha"
    BEST_REPO[$rid]="$rrepo"
  fi
done < "$MANIFEST_CACHE"

updates=()
for iid in "${!INSTALLED_VER[@]}"; do
  is_excluded "$iid" && continue
  [ -n "${BEST_VER[$iid]+x}" ] || continue
  if version_higher "${INSTALLED_VER[$iid]}" "${BEST_VER[$iid]}"; then
    updates+=("$iid")
  fi
done

# --check: report and exit.
if [ "$ACTION" = "--check" ]; then
  if [ ${#enrolled_now[@]} -gt 0 ]; then
    echo "New apps that would be auto-enrolled on next --apply:"
    for iid in "${enrolled_now[@]}"; do
      echo "  $iid"
    done
    echo
  fi
  [ ${#updates[@]} -eq 0 ] && echo "All apps up to date." && exit 0
  echo "Updates available:"
  for iid in "${updates[@]}"; do
    echo "  $iid: ${INSTALLED_VER[$iid]} -> ${BEST_VER[$iid]}  [${BEST_REPO[$iid]}]"
  done
  exit 0
fi

# ---------------------------------------------------------------- apply

if [ ${#WHITELIST[@]} -eq 0 ]; then
  die "WHITELIST is empty — edit $CONF to opt in apps, or set AUTO_ENROLL=\"yes\" to enroll installed apps automatically"
fi

ok=()
failed=()
warned=()
skipped=()
for iid in "${updates[@]}"; do
  if ! printf '%s\n' "${WHITELIST[@]}" | grep -qx "$iid"; then
    skipped+=("$iid")
    continue
  fi
  log "Updating $iid: ${INSTALLED_VER[$iid]} -> ${BEST_VER[$iid]}"

  ipk="$WORKDIR/$iid.ipk"
  rm -f "$ipk"

  tmp_free_kb=$(free_kb /tmp)
  if [ -n "$tmp_free_kb" ] && [ "$tmp_free_kb" -lt $(( ${MIN_TMP_MB:-256} * 1024 )) ]; then
    log "FAIL: not enough space in /tmp for $iid"
    failed+=("$iid (/tmp space)")
    continue
  fi

  if ! curl -fsSL --max-time 600 -o "$ipk" "${BEST_IPK[$iid]}"; then
    log "FAIL: download failed for $iid"
    failed+=("$iid (download)")
    rm -f "$ipk"
    continue
  fi
  if [ -n "${BEST_SHA[$iid]}" ]; then
    actual=$(sha256sum "$ipk" | awk '{print $1}')
    if [ "$actual" != "${BEST_SHA[$iid]}" ]; then
      log "FAIL: sha256 mismatch for $iid"
      failed+=("$iid (sha256)")
      rm -f "$ipk"
      continue
    fi
  fi
  normalize_ipk "$ipk"

  data_bytes=$(ipk_data_bytes "$ipk" || true)
  if [ -n "$data_bytes" ]; then
    app_free_kb=$(free_kb /media/developer/apps)
    if [ -n "$app_free_kb" ]; then
      reserve_kb=$(( ${MIN_FREE_MB:-32} * 1024 ))
      data_kb=$(( (data_bytes + 1023) / 1024 ))
      if [ "$app_free_kb" -lt $((data_kb + reserve_kb)) ]; then
        log "FAIL: not enough space for $iid: needs about $((data_kb / 1024)) MiB, $((app_free_kb / 1024)) MiB free"
        failed+=("$iid (space)")
        rm -f "$ipk"
        continue
      fi
      log "Space check: $iid needs about $((data_kb / 1024)) MiB, $((app_free_kb / 1024)) MiB free"
    fi
  else
    log "WARN: could not determine unpacked size for $iid; skipping space check"
  fi

  if ! repair_stale_state "$iid"; then
    failed+=("$iid (stale state)")
    rm -f "$ipk"
    continue
  fi

  if install_ipk "$iid" "$ipk" "${BEST_VER[$iid]}" "${INSTALLED_PATH[$iid]}"; then
    log "OK: $iid updated to ${BEST_VER[$iid]}"
    ok+=("$iid (${INSTALLED_VER[$iid]} -> ${BEST_VER[$iid]})")
    rm -f "$ipk"
  else
    log "FAIL: $iid install failed: $INSTALL_ERROR"
    failed+=("$iid (install: $INSTALL_ERROR)")
    if [ "${KEEP_FAILED_IPK:-yes}" = "yes" ]; then
      mv "$ipk" "$WORKDIR/failed-$iid.ipk" 2>/dev/null || true
      log "Kept failed package: $WORKDIR/failed-$iid.ipk"
    else
      rm -f "$ipk"
    fi
  fi
done

# ---------------------------------------------------------------- notify

summary=""
[ ${#ok[@]} -gt 0 ] && summary+=$(printf 'Updated:\n  %s\n' "${ok[@]}")
[ ${#enrolled_now[@]} -gt 0 ] && summary+=$(printf 'Auto-enrolled:\n  %s\n' "${enrolled_now[@]}")
[ ${#warned[@]} -gt 0 ] && summary+=$(printf 'Version unchanged (install reported ok):\n  %s\n' "${warned[@]}")
[ ${#failed[@]} -gt 0 ] && summary+=$(printf 'Failed:\n  %s\n' "${failed[@]}")
[ ${#skipped[@]} -gt 0 ] && summary+=$(printf 'Skipped (not whitelisted):\n  %s\n' "${skipped[@]}")
[ -z "$summary" ] && summary="No updates were available."

echo "$summary"
log "Run finished. $(echo "$summary" | head -c 400 | tr '\n' ' ')"

if [ ${#ok[@]} -gt 0 ] || [ ${#enrolled_now[@]} -gt 0 ]; then
  [ ${#ok[@]} -gt 0 ] && toast "App updates installed: ${ok[*]}"
  gotify "webOS TV app updates" "$summary" 5
fi
if [ ${#failed[@]} -gt 0 ] || [ ${#warned[@]} -gt 0 ]; then
  toast "App update problems: ${failed[*]} ${warned[*]}"
  gotify "webOS TV app update PROBLEMS" "$summary" 8
fi

[ ${#failed[@]} -eq 0 ] || exit 1
