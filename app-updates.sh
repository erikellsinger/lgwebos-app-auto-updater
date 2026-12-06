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

VERSION="0.3.1"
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

# ---------------------------------------------------------------- startup

[ -f "$CONF" ] && . "$CONF"

rotate_log

command -v jq >/dev/null || die "jq not found — run: opkg install jq"
command -v curl >/dev/null || die "curl not found — run: opkg install curl"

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
skipped=()
for iid in "${updates[@]}"; do
  if ! printf '%s\n' "${WHITELIST[@]}" | grep -qx "$iid"; then
    skipped+=("$iid")
    continue
  fi
  log "Updating $iid: ${INSTALLED_VER[$iid]} -> ${BEST_VER[$iid]}"
  ipk="$WORKDIR/$iid.ipk"
  if ! curl -fsSL --max-time 600 -o "$ipk" "${BEST_IPK[$iid]}"; then
    log "FAIL: download failed for $iid"
    failed+=("$iid (download)")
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
  resp=$(luna-send -n 1 -f luna://com.webos.appInstallService/dev/install \
    "{\"id\":\"$iid\",\"ipkUrl\":\"$ipk\",\"subscribe\":false}" 2>&1)
  echo "$resp" | grep -q '"returnValue"[[:space:]]*:[[:space:]]*true' || {
    log "FAIL: install service refused $iid: $resp"
    failed+=("$iid (install)")
    continue
  }
  sleep 3
  nowver=$(jq -r '.version' "${INSTALLED_PATH[$iid]}" 2>/dev/null || echo "?")
  if [ "$nowver" = "${BEST_VER[$iid]}" ]; then
    log "OK: $iid updated to $nowver"
    ok+=("$iid (${INSTALLED_VER[$iid]} -> $nowver)")
  else
    log "WARN: $iid install returned ok but version is $nowver (expected ${BEST_VER[$iid]})"
    ok+=("$iid (version now $nowver)")
  fi
  rm -f "$ipk"
done

# ---------------------------------------------------------------- notify

summary=""
[ ${#ok[@]} -gt 0 ] && summary+=$(printf 'Updated:\n  %s\n' "${ok[@]}")
[ ${#enrolled_now[@]} -gt 0 ] && summary+=$(printf 'Auto-enrolled:\n  %s\n' "${enrolled_now[@]}")
[ ${#failed[@]} -gt 0 ] && summary+=$(printf 'Failed:\n  %s\n' "${failed[@]}")
[ ${#skipped[@]} -gt 0 ] && summary+=$(printf 'Skipped (not whitelisted):\n  %s\n' "${skipped[@]}")
[ -z "$summary" ] && summary="No updates were available."

echo "$summary"
log "Run finished. $(echo "$summary" | head -c 400 | tr '\n' ' ')"

if [ ${#ok[@]} -gt 0 ] || [ ${#enrolled_now[@]} -gt 0 ]; then
  [ ${#ok[@]} -gt 0 ] && toast "App updates installed: ${ok[*]}"
  gotify "webOS TV app updates" "$summary" 5
fi
if [ ${#failed[@]} -gt 0 ]; then
  toast "App update failures: ${failed[*]}"
  gotify "webOS TV app update FAILURES" "$summary" 8
fi
