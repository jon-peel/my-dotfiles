#!/usr/bin/env bash
# org-sync-check.sh — keep an eye on ~/OneDrive/org actually syncing.
#
# Asks OneDrive's servers directly (rclone, remote "onedrive:") instead of
# trusting the OneDrive app's status, and compares every file's size and hash
# with the local copy. Run every 15 minutes by launchd (see setup-mac.sh);
# run it by hand to see the full result.
#
# The hash each file had when it last matched says which side changed since:
#
#   • Newer on OneDrive for SERVER_GRACE_MIN, and this Mac has no changes of
#     its own anywhere → restart OneDrive, at most once per RESTART_EVERY_MIN.
#     Still behind before then → notification.
#   • A file not uploaded, changed on both sides, or different with no earlier
#     match to judge by, GRACE_MIN after it was saved here → notification,
#     every run until it's fixed.
#   • The check itself failing (signed out, offline) → notification once no
#     check has succeeded for FAIL_HOURS, so an expired sign-in can't hide.
#
# Log: ~/Library/Logs/org-sync-check.log

set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORG="${ORG_SYNC_DIR:-$HOME/OneDrive/org}"   # override only for testing
REMOTE="onedrive:org"
FILTER="$HERE/../rclone/org-bisync.filter"   # same ignore rules as the Linux sync
GRACE_MIN=60
SERVER_GRACE_MIN=10
RESTART_EVERY_MIN=60
FAIL_HOURS=24
LAST_OK="$HOME/Library/Logs/org-sync-check.last-ok"
SYNCED="$HOME/Library/Logs/org-sync-check.synced"
RESTARTED="$HOME/Library/Logs/org-sync-check.restarted"

log()    { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M')" "$1"; }
notify() { # notify <message>
  local title="Org isn't syncing with OneDrive"
  # A notification, so it's listed in Notification Center…
  osascript -e 'on run argv' \
            -e 'display notification (item 2 of argv) with title (item 1 of argv) sound name "Basso"' \
            -e 'end run' "$title" "$1" >/dev/null 2>&1
  # …and, when run by launchd (not by hand in a terminal), an alert that stays
  # on screen until dismissed, because a banner is easy to miss. It blocks
  # until OK is clicked, and launchd never overlaps runs of the same job, so
  # alerts can't pile up.
  [[ -t 1 ]] || osascript -e 'on run argv' \
            -e 'display alert (item 1 of argv) message (item 2 of argv) & return & return & "Details: ~/Library/Logs/org-sync-check.log" as critical' \
            -e 'end run' "$title" "$1" >/dev/null 2>&1
}
cant_check() { # cant_check <reason>
  log "couldn't check: $1"
  if [[ ! -f $LAST_OK ]] || [[ -n $(find "$LAST_OK" -mmin +$((FAIL_HOURS * 60))) ]]; then
    notify "No successful check for over ${FAIL_HOURS}h: $1. Run org-sync-check.sh to see why."
  fi
  exit 2
}

[[ -d $ORG ]] || cant_check "$ORG doesn't exist"
command -v rclone >/dev/null || cant_check "rclone isn't installed"
rclone listremotes 2>/dev/null | grep -qx 'onedrive:' || cant_check "rclone isn't signed in to OneDrive"

quickxor()     { rclone hashsum quickxor "$@" 2>/dev/null; }
hash_of()      { quickxor "$1" | cut -d' ' -f1; }
synced_hash()  { awk -v p="$1" 'substr($0, index($0, "  ") + 2) == p { print $1 }' "$SYNCED"; }
saved_before() { [[ -n $(find "$ORG/$1" -prune -mmin +"$2" 2>/dev/null) ]]; }
server_settled() {
  rclone lsf "$REMOTE" -R --files-only --min-age "${SERVER_GRACE_MIN}m" 2>/dev/null | grep -qxF -- "$1"
}

remember_matches() {
  touch "$SYNCED"
  quickxor "$ORG" --filter-from "$FILTER" >"$RESULT.now"
  awk 'FNR == 1 { file++ }
       file == 1 { state[substr($0, 3)] = substr($0, 1, 1); next }
       { path = substr($0, index($0, "  ") + 2) }
       file == 2 { if (state[path] == "=") print; next }
       (path in state) && state[path] != "="' "$RESULT" "$RESULT.now" "$SYNCED" >"$RESULT.synced"
  mv "$RESULT.synced" "$SYNCED"
  rm -f "$RESULT.now"
}

changed_side() { # changed_side <check mark> <path>
  [[ $1 == "+" ]] && { echo "not uploaded"; return; }
  local synced; synced=$(synced_hash "$2")
  if [[ $1 != "*" || -z $synced ]]; then echo "differs"
  elif [[ $(hash_of "$ORG/$2") == "$synced" ]]; then echo "newer on OneDrive"
  elif [[ $(hash_of "$REMOTE/$2") == "$synced" ]]; then echo "not uploaded"
  else echo "changed on both sides"
  fi
}

restart_onedrive() {
  pkill -x OneDrive
  for _ in {1..30}; do pgrep -x OneDrive >/dev/null || break; sleep 1; done
  open -a OneDrive && touch "$RESTARTED"
}
restarted_recently() { [[ -n $(find "$RESTARTED" -mmin -"$RESTART_EVERY_MIN" 2>/dev/null) ]]; }

report() { # report <headline> <file (why)>...
  local headline=$1; shift
  log "$headline"
  local file; for file in "$@"; do log "  $file"; done
  local names; names=$(printf '%s, ' "${@:1:3}"); names=${names%, }
  (( $# > 3 )) && names="$names and $(( $# - 3 )) more"
  notify "$headline $names"
}

RESULT=$(mktemp); trap 'rm -f "$RESULT" "$RESULT".*' EXIT
# --combined writes one line per file: "= " same, "+ " only here (missing on
# OneDrive), "* " different, "! " couldn't compare ("- " = only on OneDrive,
# which --one-way doesn't report). Its exit code is non-zero both for
# differences and for real errors, so the lines are what count.
rclone check "$ORG" "$REMOTE" --one-way --filter-from "$FILTER" \
  --combined "$RESULT" --log-level ERROR 2>"$RESULT.err"
err=$(head -3 "$RESULT.err" | tr '\n' ' '); rm -f "$RESULT.err"
grep -q '^= ' "$RESULT" || cant_check "rclone couldn't compare any files ${err:+($err)}"

date > "$LAST_OK"
checked=$(grep -c '' "$RESULT")
remember_matches

behind=(); stuck=(); mac_has_changes=""
while IFS= read -r line; do
  path=${line:2}
  why=$(changed_side "${line:0:1}" "$path")
  if [[ $why == "newer on OneDrive" ]]; then
    server_settled "$path" && behind+=("$path ($why)")
  else
    mac_has_changes=yes
    saved_before "$path" "$GRACE_MIN" && stuck+=("$path ($why)")
  fi
done < <(grep -E '^[+*!] ' "$RESULT")

if (( ${#behind[@]} + ${#stuck[@]} == 0 )); then
  recent=$(grep -c -v '^= ' "$RESULT")
  if (( recent == 0 )); then log "ok: $checked files match OneDrive"
  else log "ok: waiting on $recent recently saved of $checked files"
  fi
  exit 0
fi

if (( ${#behind[@]} > 0 )) && [[ -z $mac_has_changes ]] && ! restarted_recently; then
  log "restarting OneDrive, this Mac is behind:"
  for file in "${behind[@]}"; do log "  $file"; done
  restart_onedrive || report "Couldn't reopen OneDrive." "${behind[@]}"
  exit 1
fi

files=(${behind[@]+"${behind[@]}"} ${stuck[@]+"${stuck[@]}"})
report "${#files[@]} of $checked files out of sync:" "${files[@]}"
exit 1
