# shellcheck shell=bash
# Requires lib/state.sh to be sourced first (for the corrupt-file handling this
# mirrors), lib/hypr.sh for wg_scope_workspaces, and lib/resolve.sh for
# wg_crashed_group.
#
# Two runtime files, both keyed by terminal: the scope a terminal runs in and
# the terminal it owns, written "<scope>#<tty>".
#
# Omarchy launches every terminal through uwsm/xdg-terminal-exec, which puts it
# in a scope of its own -- "app-Hyprland-xdg\x2dterminal\x2dexec-<hash>.scope".
# That name is the one thing a live Claude session and the journal record of its
# death have in common: /proc/<pid>/cgroup ends in it while the session runs,
# and systemd-oomd names it when it kills the thing. So the scope is what joins
# a living session to its death.
#
# What the scope is not is one terminal. A terminal opened from inside another
# one -- foot's ctrl+shift+n, or any `foot &` from a shell -- is a child of that
# terminal's process and lands in its scope, and the two are then one key. The
# map held one entry, so the second session to start overwrote the first, and
# the overwritten ones were simply not in the record the next boot restored
# from. Measured on one real restart: thirty live sessions in twenty-five
# scopes, twenty-four entries, six sessions gone -- the sixth time sessions
# "did not come back". The tty is what separates them: sibling terminals each
# own a pty, while everything a session starts inside its own terminal shares
# that session's -- which is the distinction the map wanted all along.
#
# sessions.json is what is alive: terminal -> the session running in it. It has to
# be written while the process is still up, because none of it can be recovered
# afterwards -- /proc is gone, and the journal's launch line records the
# directory the terminal was *opened* in, which is not where the session ended
# up. crashed.json is what died: one record per scope systemd-oomd killed.
#
# Both live under $XDG_RUNTIME_DIR and are meant to die at reboot: they describe
# processes, and after a reboot there are no processes to describe.
#
# The snapshot is the exception, and lives in the state directory because its
# whole job is to outlive the boot. It is the same map, written out after every
# scan, so that after a reboot there is an exact record of what was open --
# which session, in which directory -- instead of the guess a restore otherwise
# has to make from file timestamps.

: "${WG_RUNTIME_DIR:=${XDG_RUNTIME_DIR:-/tmp}/wingroup}"
WG_SESSIONS_FILE="$WG_RUNTIME_DIR/sessions.json"
WG_RUNTIME_LOCK="$WG_RUNTIME_DIR/.runtime.lock"
: "${WG_RUNTIME_LOCK_WAIT:=5}"

# Where the process table is read from. A test points this at a fixture tree of
# <pid>/comm, <pid>/cgroup and <pid>/cwd instead of stubbing a function, so the
# code under test is the code that ships.
: "${WG_PROC_DIR:=/proc}"

# An entry no process has refreshed for this long is dropped by the next scan.
# It only has to outlive the gap between a session dying and the journal line
# about it being handled, which is immediate; six hours is slack, not a
# requirement, and the file is a few hundred bytes either way.
: "${WG_SESSIONS_TTL:=21600}"

# The snapshot, and the copy kept of the one the previous boot left behind.
# In the state directory, not the runtime one: everything else here is about
# processes that exist, and this is the one thing that has to survive them.
: "${WG_STATE_DIR:=$HOME/.local/state/omarchy/wingroup}"

# The crash list lives there too, for the same reason and a harder-won one.
#
# It used to sit in the runtime directory, which is tmpfs: a reboot emptied it.
# A session oomd killed while nobody was looking was therefore lost twice over
# -- it was not open at shutdown, so the snapshot never knew about it, and the
# one record that did was thrown away by the very reboot the user was hoping
# would bring everything back. Measured on a real desktop: nine terminals killed
# across two days, and the only one that stayed gone was the one still waiting
# on the bar when the machine went down.
WG_CRASHED_FILE="$WG_STATE_DIR/crashed.json"
WG_SNAPSHOT_FILE="$WG_STATE_DIR/sessions-snapshot.json"
WG_SNAPSHOT_PREV="$WG_STATE_DIR/sessions-snapshot.prev.json"

# Which boot we are on. The kernel makes a fresh one at every boot, so comparing
# it against the one stamped on a snapshot answers the only question a restore
# has: were these sessions open *before* this machine came up?
: "${WG_BOOT_ID_FILE:=/proc/sys/kernel/random/boot_id}"

# How recently the scan must have seen a session for the snapshot to count it as
# open. Comfortably more than one scan interval, so an entry is never dropped
# for having been refreshed a moment late, and far less than WG_SESSIONS_TTL,
# which is what the map keeps a dead scope around for.
: "${WG_SNAPSHOT_FRESH:=60}"

# How long the machine must look empty before the snapshot believes it.
#
# A scan that finds nothing means one of two things and cannot tell them apart:
# the user closed every session, or the machine is shutting down and the
# terminals have already been killed. Writing the empty answer straight out gets
# the second one catastrophically wrong -- it wipes the record seconds before
# the reboot that was about to read it.
#
# Observed: a snapshot written at 20:38:21 with zero sessions, nine seconds
# before the boot ended at 20:38:30, after a boot that had fourteen sessions
# open. The restore at the next boot did exactly as it was told and opened
# nothing.
#
# Shutdown does not leave two minutes between killing the terminals and cutting
# the power, so waiting that long before believing an empty machine costs
# nothing there. A user who really has closed everything and carries on working
# passes the same two minutes and the snapshot empties.
: "${WG_SNAPSHOT_EMPTY_GRACE:=120}"

wg_sessions_default() { printf '%s\n' '{"sessions":{}}'; }
wg_crashed_default()  { printf '%s\n' '{"crashed":[]}'; }

# Reads $1, replacing it with $2 (a default document) if it is missing or is not
# JSON. Same bargain wg_state_read strikes: a file we cannot parse is worse than
# no file, because every writer after it would build on garbage.
wg_runtime_read() {
  local file="$1" default="$2"
  mkdir -p "$WG_RUNTIME_DIR" 2>/dev/null || true
  if [[ ! -f $file ]]; then
    printf '%s\n' "$default"
    return 0
  fi
  if ! jq -e . "$file" >/dev/null 2>&1; then
    mv -f "$file" "$file.corrupt" 2>/dev/null || true
    printf '%s\n' "$default"
    return 0
  fi
  cat "$file"
}

# Read-modify-write of $1 under an exclusive lock, applying jq filter $3 with
# $2 as the fallback document. Anything after $3 goes to jq ahead of the filter.
#
# One lock file for both documents rather than one each: the writers are the
# watcher and the CLI, they write rarely, and a single lock cannot be taken in
# two orders and so cannot deadlock.
wg_runtime_update() {
  local file="$1" default="$2" filter="$3"; shift 3
  local fd doc updated tmp rc=0

  mkdir -p "$WG_RUNTIME_DIR" || return 1
  exec {fd}>>"$WG_RUNTIME_LOCK" || return 1
  if ! flock -w "$WG_RUNTIME_LOCK_WAIT" "$fd"; then
    printf 'wingroup: timed out waiting for %s; %s left unchanged\n' \
      "$WG_RUNTIME_LOCK" "$file" >&2
    exec {fd}>&-
    return 1
  fi

  doc="$(wg_runtime_read "$file" "$default")"
  if ! updated="$(jq "$@" "$filter" <<<"$doc")"; then
    exec {fd}>&-
    return 1
  fi
  # Written through a temporary and renamed, so a reader taking no lock -- the
  # bar, on every title change -- never sees a half-written document.
  #
  # The temporary goes beside the file it replaces, not in the runtime
  # directory. rename(2) cannot cross a filesystem, and these two documents no
  # longer live on the same one: the session map is on tmpfs and the crash list
  # is in the state directory, so a temporary made in the wrong place would fail
  # the move every time -- silently, on the path that records a lost session.
  mkdir -p "$(dirname "$file")" || { exec {fd}>&-; return 1; }
  if ! tmp="$(mktemp "$(dirname "$file")/.rt.XXXXXX")"; then
    exec {fd}>&-
    return 1
  fi
  if printf '%s\n' "$updated" >"$tmp" && mv -f "$tmp" "$file"; then
    :
  else
    rm -f "$tmp"
    rc=1
  fi
  exec {fd}>&-
  return "$rc"
}

wg_sessions_read() { wg_runtime_read "$WG_SESSIONS_FILE" "$(wg_sessions_default)"; }
wg_crashed_read()  { wg_runtime_read "$WG_CRASHED_FILE" "$(wg_crashed_default)"; }

# The scope a pid is in: the last path segment of its cgroup line.
#
# The whole unit name is the key, not the hex tail of it. The journal prints the
# same string, escapes and all, so keying on it needs no parsing on either side
# and keeps working for a terminal launched into a scope of some other shape.
WG_SCOPE=""

wg_proc_scope_set() {
  local pid="$1" line=""
  WG_SCOPE=""
  read -r line < "$WG_PROC_DIR/$pid/cgroup" 2>/dev/null || return 0
  line="${line##*/}"
  [[ $line == *.scope || $line == *.service ]] || return 0
  WG_SCOPE="$line"
}

wg_proc_scope() {
  wg_proc_scope_set "$1"
  [[ -z $WG_SCOPE ]] || printf '%s\n' "$WG_SCOPE"
}

# The key one terminal's entry lives under: its scope and the terminal itself.
#
# Written "<scope>#<tty>" so that the scope is still a prefix of it, which is
# what lets a kill -- which names a scope and takes every terminal in it -- find
# all of them again.
#
# A session with no controlling terminal keys on 0. Those are the ones running
# in the browser or inside another app, and they are excluded from the snapshot
# anyway; they get a key of their own here so that they cannot overwrite the
# entry of a terminal that happens to share their scope.
WG_SESSION_KEY=""

wg_sessions_key_set() {
  local scope="$1" tty="${2:-}"
  WG_SESSION_KEY=""
  [[ -n $scope ]] || return 0
  [[ $tty =~ ^[0-9]+$ ]] || tty=0
  WG_SESSION_KEY="$scope#$tty"
}

wg_sessions_key() {
  wg_sessions_key_set "$@"
  [[ -z $WG_SESSION_KEY ]] || printf '%s\n' "$WG_SESSION_KEY"
}

WG_PROC_CWD=""
WG_CWD_BUILTIN=""

wg_proc_cwd_set() {
  local pid="$1" lib
  local -a link=()
  WG_PROC_CWD=""
  if [[ -z $WG_CWD_BUILTIN ]]; then
    WG_CWD_BUILTIN=0
    for lib in /usr/lib/bash/realpath /usr/local/lib/bash/realpath /usr/lib/x86_64-linux-gnu/bash/realpath; do
      if [[ -f $lib ]] && enable -f "$lib" realpath 2>/dev/null; then
        WG_CWD_BUILTIN=1
        break
      fi
    done
  fi
  if [[ $WG_CWD_BUILTIN == 1 ]] && realpath -q -a link "$WG_PROC_DIR/$pid/cwd" 2>/dev/null && [[ -n ${link[0]:-} ]]; then
    WG_PROC_CWD="${link[0]}"
    return 0
  fi
  WG_PROC_CWD="$(readlink "$WG_PROC_DIR/$pid/cwd" 2>/dev/null)" || WG_PROC_CWD=""
}

# The controlling terminal of $1, as /proc/<pid>/stat reports it: 0 for a
# process that has none. Field 7, read positionally -- see the note in
# wg_sessions_scan for why that is safe and why it is not an awk.
wg_proc_tty() {
  local pid="$1"
  local -a stat=()
  [[ -r $WG_PROC_DIR/$pid/stat ]] || return 0
  # shellcheck disable=SC2034  # only field 7 is wanted, by position
  read -r -a stat < "$WG_PROC_DIR/$pid/stat" || return 0
  [[ ${stat[6]:-} =~ ^[0-9]+$ ]] || return 0
  printf '%s\n' "${stat[6]}"
}

# Where each scope's window is and how big it is, as
# "scope<TAB>workspace<TAB>x<TAB>y<TAB>w<TAB>h<TAB>monitor w<TAB>monitor h<TAB>monitor"
# lines: the workspace it is on, its tile's corner and size, and the monitor
# that workspace is shown on, with that monitor's own size.
#
# The monitor's size rides along because a tile's size means nothing without it:
# the same split is 774 pixels on one screen and 1270 on another, and a restore
# onto a different monitor has to scale rather than paste.
#
# A window and the claude session inside it are in the same systemd scope --
# the terminal was launched into it and everything it spawns inherits it -- so
# the window's own cgroup names the session it is showing, with no walking of
# the process tree and no guessing from working directories.
#
# This is what lets a restore put a session back where it was rather than where
# its project says it belongs. The two are not the same thing: a session in a
# project no group claims still sits somewhere, and that somewhere is what the
# user arranged and expects to get back.
#
# The position and the monitor are what a restore needs to bring back the
# arrangement and not only the membership. Hyprland tiles windows in the order
# they arrive, and a restore respawns them in whatever order the record happens
# to list them, so without the position a group came back with the right
# terminals shuffled into the wrong tiles. And a workspace is created on
# whichever monitor has focus when it is first used, which at login is one
# monitor for every group -- so without the monitor, the groups that lived on
# the second screen all came back on the first.
#
# The monitor is looked up by the workspace, not taken from the window: a group
# is a workspace, and the workspace is what gets moved back.
#
# Failure here is not fatal to anything. No compositor, no window for a session,
# a scope that cannot be read: the entry simply carries none of it, and the
# restore falls back to letting the daemon file it by project.
wg_scope_workspaces() {
  local pid ws x y w h mw mh mon
  # The monitor's name is last, because it is the one column that can be empty
  # -- a workspace the query did not list -- and read only shifts columns into
  # an empty field that has something after it.
  wg_hypr_query clients 2>/dev/null \
    | jq -r --argjson wss "$(wg_hypr_query workspaces 2>/dev/null || echo '[]')" \
           --argjson mons "$(wg_hypr_query monitors 2>/dev/null || echo '[]')" '
        ($wss | map({key: .name, value: (.monitor // "")}) | from_entries) as $on
        | ($mons | map({key: .name, value: [(.width // 0), (.height // 0)]}) | from_entries) as $dim
        | .[] | select(.pid != null)
        | (.workspace.name // "") as $ws
        | ($on[$ws] // "") as $m
        | [(.pid | tostring), $ws,
           ((.at // [0, 0])[0] | tostring), ((.at // [0, 0])[1] | tostring),
           ((.size // [0, 0])[0] | tostring), ((.size // [0, 0])[1] | tostring),
           (($dim[$m] // [0, 0])[0] | tostring), (($dim[$m] // [0, 0])[1] | tostring),
           $m]
        | @tsv' 2>/dev/null \
    | while IFS=$'\t' read -r pid ws x y w h mw mh mon; do
        [[ -n $pid && -n $ws ]] || continue
        scope="$(wg_proc_scope "$pid")"
        [[ -n $scope ]] || continue
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$scope" "$ws" "$x" "$y" "$w" "$h" "$mw" "$mh" "$mon"
      done
}

# shellcheck disable=SC2016  # jq variables, not shell ones
WG_SESSIONS_RECORD_DEF='
def wg_record($scope; $session; $cwd; $source; $tty; $ws; $resume; $at; $mon; $size; $msize; $fill; $now):
    .sessions[$scope] =
        {session: "", source: $source}
      + (.sessions[$scope] // {})
      + {cwd: $cwd, seen: ($now | tonumber)}
      + (if $session == "" then {} else {session: $session, source: $source} end)
      + (if $tty == "" then {} else {tty: ($tty | tonumber)} end)
      + (if $ws == "" then {} else {workspace: $ws} end)
      + (if $resume == "" then {} else {resume_cwd: $resume} end)
      + (if $at == "" then {} else {at: ($at | split(",") | map(tonumber))} end)
      + (if $mon == "" then {} else {monitor: $mon} end)
      + (if $size == "" then {} else {size: ($size | split(",") | map(tonumber))} end)
      + (if $msize == "" then {} else {mon_size: ($msize | split(",") | map(tonumber))} end)
    # ${12}: an id to use only when the entry has none. See wg_proc_resume_id --
    # it fills a gap and never overrides, so a conversation switched with
    # /resume inside a session keeps the id the hook recorded for the switch.
    | if $fill != "" and ((.sessions[$scope].session // "") == "")
      then .sessions[$scope] += ({session: $fill}
             + (if (.sessions[$scope].resume_cwd // "") == "" then {resume_cwd: $cwd} else {} end))
      else . end
;
'

# Records the session running in $1. $2 is its id (empty when the caller cannot
# know it), $3 its directory, $4 how we found out -- "hook" or "scan".
#
# A scan must not blank the id a hook wrote: the hook is told the session id by
# Claude itself, and the scan has no way to work it out. So an empty id leaves
# whatever is already there alone, and "hook" wins the source field only when it
# actually supplies one.
# $5 is the controlling terminal of the process this was learned from, as
# /proc/<pid>/stat reports it: 0 for a session with no terminal at all. $6 is
# the workspace its window is on. Only the scan can know either, so a caller
# without them leaves those fields alone -- which is why both are appended
# conditionally rather than merged in with the rest. $8 is the window's position
# as "x,y", $9 the monitor its workspace is on, ${10} the window's size as "w,h"
# and ${11} that monitor's size, under the same rule.
wg_sessions_record() {
  local scope="$1" session="$2" cwd="$3" source="${4:-scan}" tty="${5:-}" \
        workspace="${6:-}" resume_cwd="${7:-}" at="${8:-}" monitor="${9:-}" \
        size="${10:-}" mon_size="${11:-}" now
  [[ -n $scope ]] || return 0
  now="$(date +%s)"
  # Read the merge left to right: the empty defaults a brand-new entry needs,
  # then whatever is already recorded (so a hook's id survives a scan), then the
  # two facts every caller knows, then -- only for a caller that has an id --
  # the id and the source it came from.
  #
  # resume_cwd last, and it is the one field a scan must never touch. It is the
  # directory a session can be *resumed* from, which is not the directory it is
  # standing in: Claude finds a conversation by the directory that encodes to
  # its transcript folder, and the hook is handed exactly that. A session that
  # changes directory afterwards -- into a worktree, into a subdirectory -- has
  # moved, and the scan faithfully records where to; resuming from there finds
  # no conversation and quietly starts a new one. Two of twelve sessions after
  # one reboot, which from the outside looks like "they all came back empty".
  # shellcheck disable=SC2016  # jq variables, not shell ones
  wg_runtime_update "$WG_SESSIONS_FILE" "$(wg_sessions_default)" \
    "$WG_SESSIONS_RECORD_DEF"'
    wg_record($scope; $session; $cwd; $source; $tty; $ws; $resume; $at; $mon; $size; $msize; $fill; $now)
  ' --arg scope "$scope" --arg session "$session" --arg cwd "$cwd" \
    --arg source "$source" --arg now "$now" --arg tty "$tty" --arg ws "$workspace" \
    --arg resume "$resume_cwd" --arg at "$at" --arg mon "$monitor" \
    --arg size "$size" --arg msize "$mon_size" --arg fill "${12:-}"
}

# The session id a claude process was started with, when it was started as
# `claude --resume <id>` -- which every session a restore brings back is.
# Prints nothing otherwise. One read of /proc/<pid>/cmdline, NUL-separated.
#
# A second source for the one fact only the hook used to supply, and the one a
# restore cannot do without. The hook can miss: for a day it filed every id
# under a terminal of 0, apart from the entry the scan keeps, and a session
# whose id is not on its terminal's entry comes back from a restart as an empty
# claude. A relaunched session carries its id on its own command line, so the
# scan can put it back every fifteen seconds whatever the hook did.
#
# It fills a gap and never overrides one. Inside a running session, /resume
# switches to another conversation while the command line still names the
# first; the hook fires for the switch and records the new id, and from then on
# the command line is the one that is wrong.
WG_RESUME_ID=""

wg_proc_resume_id() {
  wg_proc_resume_id_set "$1"
  [[ -z $WG_RESUME_ID ]] || printf '%s\n' "$WG_RESUME_ID"
}

wg_proc_resume_id_set() {
  local pid="$1" arg want=0
  local -a args=()
  WG_RESUME_ID=""
  [[ -n $pid ]] || return 0
  # Readable first, and not `mapfile ... < file 2>/dev/null`: redirections are
  # applied left to right, so the complaint about a missing file is printed
  # before stderr is silenced -- onto the scan's stdout, which is its count.
  [[ -r $WG_PROC_DIR/$pid/cmdline ]] || return 0
  mapfile -d '' -t args < "$WG_PROC_DIR/$pid/cmdline" || return 0
  for arg in ${args[@]+"${args[@]}"}; do
    if (( want )); then
      [[ $arg =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] && WG_RESUME_ID="$arg"
      return 0
    fi
    [[ $arg == --resume || $arg == -r ]] && want=1
  done
  return 0
}

# The scan's whole write, in one jq run: every terminal it found, then the
# expiry. Each row is one terminal; rows are split on \x1e, fields on \x1f.
#
# Moves an entry written under a bare scope onto its terminal's key.
#
# Entries outlive the change that introduced the key: the hook writes the
# session id once, at the start of a session, and nothing rewrites it. Installed
# over a running desktop, every session already going would keep its id under
# the old key while the scan wrote a new one under the new -- two entries for
# one terminal, and a restore that opens the session twice, once resumable and
# once as a fresh claude in the same directory. That is a failure this project
# has already had once, from lingering scopes, and it is not worth having again
# for the sake of skipping twelve lines.
#
# The old entry is the base and the new one wins any field they share: the scan
# has just measured everything except the session id, and the id is the one
# thing only the old entry can have.
# shellcheck disable=SC2016  # jq variables, not shell ones
WG_SESSIONS_BATCH_FILTER='
def wg_migrate($old; $new):
  if (.sessions[$old] // null) == null then .
  else .sessions[$new] = (.sessions[$old] + (.sessions[$new] // {}))
       | del(.sessions[$old])
  end;
reduce ($rows | split("\u001e") | map(select(length > 0) | split("\u001f")))[] as $r (.;
  wg_migrate($r[1]; $r[0])
  | wg_record($r[0]; ""; $r[2]; "scan"; $r[3]; $r[4]; ""; $r[5]; $r[6]; $r[7]; $r[8]; $r[9]; $now))
| .sessions |= with_entries(select(
    (($now | tonumber) - (.value.seen // 0)) < ($ttl | tonumber)))
'

# Refreshes the map from every live claude process.
#
# Reads $WG_PROC_DIR directly rather than forking a ps: the pid list is a glob
# and each of the three facts is one builtin read, so a pass over a few hundred
# processes costs no processes at all. It runs every WG_SCAN_INTERVAL seconds,
# so paying a fork for it would be paying it forever.
#
# Sessions that were started before the hook was installed are the reason this
# exists at all: it cannot learn their session id, but it can still learn that
# *something* was running in that scope, and in which directory -- enough to
# tell you which project you lost.
# Whether a Claude process ($3 tty, $4 pid) is a better witness for its terminal
# than the one picked so far ($1 tty -- "unset" when nothing is picked yet -- and
# $2 pid).
#
# The one with a controlling terminal wins: that is the session, and anything
# without one in the same scope is something it started. Between two that agree
# on that, the lower pid wins -- the older process, which is the session rather
# than a child of it -- compared as numbers, not in the string order /proc hands
# them out in.
wg_sessions_scan_prefer() {
  local have_tty="$1" have_pid="$2" tty="$3" pid="$4" have_term cand_term
  [[ $have_tty != unset ]] || return 0
  have_term=0; [[ -n $have_tty && $have_tty != 0 ]] && have_term=1
  cand_term=0; [[ -n $tty && $tty != 0 ]] && cand_term=1
  (( cand_term != have_term )) && return $(( cand_term ? 0 : 1 ))
  (( pid < have_pid ))
}

wg_sessions_scan() {
  local dir pid comm scope cwd tty key fill rows='' found=0 now
  local -a stat=()
  local -A pick_pid=() pick_tty=() pick_cwd=() pick_scope=() terminals_in=()
  # One compositor query for the whole pass, not one per session: the answer is
  # the same for every scope and asking per process would be a fork each.
  local -A ws_of=() at_of=() mon_of=() size_of=() monsize_of=() windows_of=()
  local wscope wsname wx wy ww wh wmw wmh wmon
  while IFS=$'\t' read -r wscope wsname wx wy ww wh wmw wmh wmon; do
    [[ -n $wscope ]] || continue
    # How many windows the scope has, which decides whether the geometry below
    # can be trusted to belong to any one terminal in it. See where it is read.
    windows_of[$wscope]=$(( ${windows_of[$wscope]:-0} + 1 ))
    ws_of[$wscope]="$wsname"
    [[ -z $wx || -z $wy ]] || at_of[$wscope]="$wx,$wy"
    mon_of[$wscope]="$wmon"
    # A zero size is the compositor not answering, not a window with no width.
    [[ -z $ww || -z $wh || $ww == 0 || $wh == 0 ]] || size_of[$wscope]="$ww,$wh"
    [[ -z $wmw || -z $wmh || $wmw == 0 || $wmh == 0 ]] || monsize_of[$wscope]="$wmw,$wmh"
  done < <(wg_scope_workspaces)
  for dir in "$WG_PROC_DIR"/[0-9]*; do
    [[ -d $dir ]] || continue
    pid="${dir##*/}"
    read -r comm < "$dir/comm" 2>/dev/null || continue
    [[ $comm == "claude" ]] || continue
    wg_proc_scope_set "$pid"
    scope="$WG_SCOPE"
    [[ -n $scope ]] || continue
    wg_proc_cwd_set "$pid"
    cwd="$WG_PROC_CWD"
    [[ -n $cwd ]] || continue
    # Field 7 of /proc/<pid>/stat is the controlling terminal, and 0 means there
    # is none. That is what tells a session running in a terminal from one that
    # is not -- Claude in the browser, or inside another app -- and only the
    # first kind can be handed back by opening a terminal. Measured on a real
    # desktop: every terminal session had one, the browser's and the pen app's
    # were both 0.
    #
    # Read positionally rather than with awk, because this runs once per process
    # on the machine every scan and a fork each would be a fork per process.
    #
    # Positional splitting of /proc/<pid>/stat is only safe because field 2 is
    # the command name in brackets and this loop has already established it is
    # "claude": a name with a space in it would shift every field after it.
    # Readable first, and not `read ... 2>/dev/null`: redirections are applied
    # left to right, so the shell has already printed its complaint about the
    # missing file by the time stderr is silenced -- onto the stdout this
    # function's own count is read from.
    tty=""
    if [[ -r $dir/stat ]]; then
      # shellcheck disable=SC2034  # only field 7 is wanted, by position
      read -r -a stat < "$dir/stat" || true
      tty="${stat[6]:-}"
    fi
    [[ $tty =~ ^[0-9]+$ ]] || tty=""
    # Bucketed by terminal rather than by scope, which is the whole point: two
    # sibling terminals share a scope and are two sessions, while everything a
    # session starts inside its own terminal shares that terminal and is one.
    wg_sessions_key_set "$scope" "$tty"
    key="$WG_SESSION_KEY"
    [[ -z $tty || $tty == 0 ]] || terminals_in[$scope]=1
    # Not recorded yet: one terminal can hold several Claude processes, and only
    # one of them is the session. See below.
    if wg_sessions_scan_prefer "${pick_tty[$key]-unset}" "${pick_pid[$key]:-}" "$tty" "$pid"; then
      pick_pid[$key]="$pid"
      pick_tty[$key]="$tty"
      pick_cwd[$key]="$cwd"
      pick_scope[$key]="$scope"
    fi
  done

  # One entry per terminal, written from the process that is the session.
  #
  # A session is not always alone in its scope. The pen.dev CLI runs an Agent
  # SDK child, and subagents and `claude -p` runs are children too; they share
  # the terminal's scope but have no controlling terminal of their own, and
  # stand in whatever directory their tool was pointed at. Recording each of
  # them in turn let whichever /proc listed last decide the entry -- and /proc
  # is listed in string order, where 538572 comes after 2704, so a child started
  # later usually won. The terminal was then written down as tty 0, which the
  # snapshot reads as "not in a terminal", and the session was left out of the
  # record and did not come back after the reboot. Two live sessions were found
  # in exactly that state.
  for key in "${!pick_pid[@]}"; do
    scope="${pick_scope[$key]}"
    # A Claude process with no terminal of its own, in a scope where a terminal
    # is running: a subagent, a `claude -p`, the pen.dev CLI's Agent SDK child.
    # It is not a session -- it is something a session started -- and an entry
    # for it would be offered back as a crashed session of its own the next time
    # oomd took the scope. A scope with no terminal at all is a different thing
    # and keeps its entry: that is Claude running in the browser or inside
    # another app, which the snapshot drops later but the map is right to know.
    if [[ ${pick_tty[$key]:-0} == 0 && -n ${terminals_in[$scope]:-} ]]; then
      continue
    fi
    # Where the window is, but only when the scope has one window to speak of.
    #
    # The compositor answers "which window belongs to this scope", and for two
    # sibling terminals sharing a scope there are two answers and no way to tell
    # from here which is which -- the window's own process is the terminal, and
    # its controlling terminal is not the pty it hands to the shell inside it.
    # Recording either one's tile against both would put a session back on a
    # workspace it was never on, which is worse than not knowing: a session with
    # no recorded workspace is filed by its project, which is at least a rule
    # the user can predict. So geometry is left out for those, and they come
    # back filed rather than placed -- an arrangement lost, where before the
    # session itself was.
    # The id this terminal's claude was relaunched with, as a fallback for the
    # hook's -- folded into the one write the scan makes anyway.
    wg_proc_resume_id_set "${pick_pid[$key]}"
    fill="$WG_RESUME_ID"
    if (( ${windows_of[$scope]:-0} == 1 )); then
      rows+="$key"$'\x1f'"$scope"$'\x1f'"${pick_cwd[$key]}"$'\x1f'"${pick_tty[$key]}"$'\x1f'"${ws_of[$scope]:-}"$'\x1f'"${at_of[$scope]:-}"$'\x1f'"${mon_of[$scope]:-}"$'\x1f'"${size_of[$scope]:-}"$'\x1f'"${monsize_of[$scope]:-}"$'\x1f'"$fill"$'\x1e'
    else
      rows+="$key"$'\x1f'"$scope"$'\x1f'"${pick_cwd[$key]}"$'\x1f'"${pick_tty[$key]}"$'\x1f\x1f\x1f\x1f\x1f\x1f'"$fill"$'\x1e'
    fi
    found=$(( found + 1 ))
  done
  now="$(date +%s)"
  wg_runtime_update "$WG_SESSIONS_FILE" "$(wg_sessions_default)" \
    "$WG_SESSIONS_RECORD_DEF$WG_SESSIONS_BATCH_FILTER" \
    --arg rows "$rows" --arg now "$now" --arg ttl "$WG_SESSIONS_TTL"
  printf '%s\n' "$found"
}

# The `env` arguments that strip this process's Claude Code variables from a
# launch: "-uCLAUDE_CODE_CHILD_SESSION" and friends. Filled by
# wg_launch_env_init; a launch is then `env "${WG_LAUNCH_ENV[@]}" <command>`.
#
# Why strip at all: a Claude session launched from inside another one inherits
# its markers -- CLAUDE_CODE_CHILD_SESSION above all -- and a session that
# believes it is a child does not persist its transcript. So restoring a crash
# from a terminal that happens to be running Claude hands back a session that
# quietly saves nothing. Eleven sessions were reopened that way before anyone
# noticed.
#
# Why an array and not a function that runs the command: every launch is
# backgrounded, and backgrounding a shell function forks a whole bash subshell
# to run it, which then waits on the terminal for as long as the terminal lives.
# That was the first version of this. After one login there were twenty bash
# processes named wingroup-restore, each the parent of one terminal, long after
# the restore itself had finished. `env` is a program, so a backgrounded env is
# forked and exec'd and nothing is left behind.
#
# Read from `env` rather than /proc/self/environ: a shell that exports these
# after it starts has them in its environment and not in the process's initial
# image, and reading the image finds nothing to strip.
declare -ga WG_LAUNCH_ENV=()

wg_launch_env_init() {
  local name
  WG_LAUNCH_ENV=()
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    WG_LAUNCH_ENV+=("-u$name")
  done < <(env | sed -E 's/=.*//' | grep -E '^(CLAUDE|ANTHROPIC)' | sort -u)
}

# Files a crash for scope $1, killed at $2 (an ISO timestamp from the journal).
#
# Only a scope we have a session for is recorded. Every app on the desktop gets
# a scope of its own, and oomd kills whichever cgroup is biggest -- the browser,
# most days. Filtering on the map is what keeps this a list of lost Claude
# sessions rather than a log of everything the machine has ever killed.
#
# A headless lane (lane-<name>.scope with no terminal, "#0") is left out: there
# is no window to put it back into and its harness revives it, and the kill is
# often only a test run it left behind, announced as a lost Claude session.
#
# Returns 1 when the scope is unknown, so a caller can tell "ignored" from
# "recorded" without re-reading the file.
wg_crashed_add() {
  local scope="$1" killed_at="$2" entry session cwd workspace filed=0
  [[ -n $scope ]] || return 1
  # Every terminal in the scope, because that is what the kill took. systemd-oomd
  # kills the scope, not a process in it, so two sibling terminals sharing one
  # die together and both are owed back. Matched on the prefix rather than the
  # whole key, which is what the "<scope>#<tty>" shape is for; an entry written
  # before this shape existed is keyed on the scope alone and still matches.
  while IFS= read -r entry; do
    [[ -n $entry ]] || continue
    session="$(jq -r '.session // ""' <<<"$entry")"
  # Resumable directory over live directory, for the reason wg_snapshot_previous_rows
  # gives: this is what --resume will be run from.
    cwd="$(jq -r '.resume_cwd // .cwd // ""' <<<"$entry")"
    # And where it was, so it can be put back there.
    #
    # The map knows this at the moment of the kill and nothing else ever will --
    # the window is already gone. Without it a restored crash is filed by the
    # project its directory sits in, which is the wrong answer whenever that is
    # not where the user had it: a session in a project no group claims lands
    # nowhere in particular, and one that had been moved lands back where it was
    # moved from.
    workspace="$(jq -r '.workspace // ""' <<<"$entry")"
    # Stamped with the boot it died in, because the list outlives the boot now.
    # That is what lets the next login tell a session it still owes the user from
    # one killed since -- and a scope name is not enough to tell them apart, since
    # the scope is gone either way.
    #
    # Not deduplicated by scope any more: several terminals can die in one, and
    # one row each is the point. The session is what makes a row distinct, and
    # for the pre-hook entries that have no session id the directory stands in.
    # shellcheck disable=SC2016  # jq variables
    wg_runtime_update "$WG_CRASHED_FILE" "$(wg_crashed_default)" '
      if any(.crashed[]; .scope == $scope
                         and (.session // "") == $session
                         and (if $session == "" then (.cwd // "") == $cwd else true end))
      then .
      else .crashed += [({scope: $scope, session: $session, cwd: $cwd, killed_at: $at}
                         + (if $ws == "" then {} else {workspace: $ws} end)
                         + (if $boot == "" then {} else {boot: $boot} end))]
      end
    ' --arg scope "$scope" --arg session "$session" --arg cwd "$cwd" --arg at "$killed_at" \
      --arg ws "$workspace" --arg boot "$(wg_boot_id)"
    filed=1
  done < <(jq -c --arg s "$scope" '
    .sessions | to_entries[]
    | select(.key == $s or (.key | startswith($s + "#")))
    | select((.key | test("^lane-.*[.]scope#0$")) | not)
    | .value' <<<"$(wg_sessions_read)")

  (( filed )) || return 1
  return 0
}

# The crashes from boots that have ended: sessions oomd killed and nobody
# brought back before the machine went down. Same four columns wg_crashed_rows
# prints, so a caller can treat them the same way.
#
# A record with no boot id is left out rather than assumed old. It predates the
# stamp, which means it was written in this boot by the version that did not
# stamp -- relaunching it here would open a second terminal for a session that
# is very likely still on screen.
wg_crashed_previous_rows() {
  local boot
  boot="$(wg_boot_id)"
  [[ -n $boot ]] || return 0
  jq -r --arg b "$boot" '.crashed[]
    | select((.boot // "") != "" and (.boot != $b))
    | [.session, .cwd, .killed_at, .workspace // ""] | @tsv' <<<"$(wg_crashed_read)"
}

# Drops every crash from a boot that has ended, leaving this boot's alone -- the
# bar goes on flagging those until the user deals with them.
wg_crashed_drop_previous() {
  local boot
  boot="$(wg_boot_id)"
  [[ -n $boot ]] || return 0
  # shellcheck disable=SC2016  # jq variables
  wg_runtime_update "$WG_CRASHED_FILE" "$(wg_crashed_default)" \
    '.crashed |= map(select((.boot // "") == "" or .boot == $b))' --arg b "$boot"
}

# Empties the crash list by removing the file, not by writing an empty document.
#
# The bar reads this on every window-title change, and Claude's spinner glyph
# changes several times a second. "No file" is a test the bar can answer with a
# single [[ -f ]] and no processes at all; an empty document costs it a mkdir
# and a jq, forever, on a machine where nothing is wrong. Since the two states
# mean the same thing to every reader -- wg_runtime_read turns a missing file
# into the empty document -- the cheaper one is the one to leave behind.
#
# Still taken under the lock: a reader must never catch the file mid-removal.
wg_crashed_clear() {
  local fd
  mkdir -p "$WG_RUNTIME_DIR" || return 1
  exec {fd}>>"$WG_RUNTIME_LOCK" || return 1
  if ! flock -w "$WG_RUNTIME_LOCK_WAIT" "$fd"; then
    printf 'wingroup: timed out waiting for %s; %s left unchanged\n' \
      "$WG_RUNTIME_LOCK" "$WG_CRASHED_FILE" >&2
    exec {fd}>&-
    return 1
  fi
  rm -f "$WG_CRASHED_FILE"
  exec {fd}>&-
}

# Drops crash $1 -- counted from zero, in the order wg_crashed_rows prints them
# -- and leaves the rest.
#
# By position, and not by any field of the record, because the field that
# identifies one is the scope and the scope is the one thing that cannot be
# handed back here intact: it is full of literal backslashes, and @tsv escapes
# them, so a scope read out of a row is not the string that was written. The row
# order is the array order and jq's del() takes an index, so counting is exact
# and needs nothing round-tripped.
#
# The caller must therefore read the rows and act on them without anything else
# writing in between. Restoring one at a time from the picker does exactly that,
# and the watcher only ever appends.
wg_crashed_remove() {
  local index="$1"
  [[ $index =~ ^[0-9]+$ ]] || return 1
  # shellcheck disable=SC2016  # $i is a jq variable, not a shell one
  wg_runtime_update "$WG_CRASHED_FILE" "$(wg_crashed_default)" \
    'if ($i | tonumber) < (.crashed | length) then del(.crashed[$i | tonumber]) else . end' \
    --arg i "$index"
}

# How many crashes are on file. The bar asks this and nothing else when the
# answer is zero, which on a machine that is behaving is always.
wg_crashed_count() {
  jq -r '.crashed | length' <<<"$(wg_crashed_read)"
}

# When a crash happened, short enough to read: "09-10 22:54".
#
# The journal hands over a full ISO timestamp -- 2026-09-10T22:54:53+02:00 --
# which is 25 characters of which about five are the ones you want. In the
# picker that pushed the column off the end of the window and truncated it to
# "2026-09…", so the entry told you the year and not the time. The year is the
# one part you can already guess.
#
# The seconds and the offset go too. Nobody deciding whether to bring a session
# back is deciding on the second, and the offset is this machine's own.
#
# Parameter expansion only: this runs once per crash on the bar's path. Anything
# it cannot parse is passed through unchanged rather than mangled -- better a
# long timestamp than a wrong short one.
wg_crash_when() {
  local at="$1" day time
  [[ $at == *T* ]] || { printf '%s\n' "$at"; return 0; }
  day="${at%%T*}"          # 2026-09-10
  time="${at#*T}"          # 22:54:53+02:00
  time="${time%%[+-]*}"    # 22:54:53   (Z-suffixed times fall through to below)
  time="${time%:*}"        # 22:54
  printf '%s %s\n' "${day#*-}" "$time"
}

# One crash per line: session id, cwd, killed_at, tab separated.
#
# The scope stays in the file and out of the rows on purpose. It is the join key
# and the dedupe key, but it is also the one field full of backslashes -- @tsv
# escapes them, so a scope read back out of a row is not the string that was
# written, and would match nothing. Nothing downstream needs it: the bar counts
# and describes crashes, and the CLI relaunches the lot and clears the file.
wg_crashed_rows() {
  jq -r '.crashed[] | [.session, .cwd, .killed_at, .workspace // ""] | @tsv' <<<"$(wg_crashed_read)"
}

wg_boot_id() {
  local id=""
  read -r id < "$WG_BOOT_ID_FILE" 2>/dev/null || true
  printf '%s\n' "$id"
}

# Writes the live map out to the state directory, stamped with this boot.
#
# Called after every scan, so the file on disk is never more than one scan
# interval behind what is actually open. There is no shutdown hook to be had
# here -- a machine can lose power, and a session killed by oomd never gets to
# say goodbye either -- so "recent enough" is the whole design, and a scan
# interval of seconds makes it accurate enough to restore from.
#
# The first write of a new boot moves the file the previous boot left behind out
# of the way instead of overwriting it, because that file is exactly what a
# restore is about to want. Doing it here rather than in the restore removes the
# ordering problem between the two: whichever of them runs first, the previous
# boot's record survives -- as .prev if the watcher got there, and as the
# snapshot itself if it did not.
wg_snapshot_write() {
  local boot existing tmp
  boot="$(wg_boot_id)"
  [[ -n $boot ]] || return 0

  mkdir -p "$WG_STATE_DIR" || return 1
  if [[ -f $WG_SNAPSHOT_FILE ]]; then
    existing="$(jq -r '.boot // ""' "$WG_SNAPSHOT_FILE" 2>/dev/null || true)"
    if [[ $existing != "$boot" ]]; then
      mv -f "$WG_SNAPSHOT_FILE" "$WG_SNAPSHOT_PREV" 2>/dev/null || true
    fi
  fi

  tmp="$(mktemp "$WG_STATE_DIR/.snap.XXXXXX")" || return 1
  # What was open, not what has been open.
  #
  # The map is a six-hour history on purpose -- an entry outlives its process so
  # that a kill can still be matched to it -- and writing that out whole is what
  # made a restore open sessions twice. Measured on the snapshot that drove one
  # real reboot: fifteen entries refreshed by the last scan, and nine between
  # three and six hours stale, dead scopes the TTL had not reached yet. Two
  # conversations appeared under both an old scope and a new one, because
  # resuming a session gives it a new terminal and the old entry lingers. The
  # restore dutifully opened each of them twice.
  #
  # So: only entries the last scan actually saw. WG_SESSIONS_TTL keeps the map
  # forgiving for crash matching; the snapshot has the opposite job and wants
  # the live set.
  #
  # And only sessions that were in a terminal. A restore hands a session back by
  # opening one, which is the wrong thing to do with Claude running in the
  # browser or inside another app -- three such entries were restored as
  # terminals on that same reboot. A missing tty field means no scan has
  # classified it yet, which is treated as a terminal rather than dropped: the
  # cost of being wrong that way is a spare window, and the other way is a lost
  # session.
  #
  # Not deduplicated by session id, and that is deliberate. It used to be --
  # "two live terminals somehow holding the same conversation still only come
  # back once" -- and that was a guard against the lingering scopes described
  # above, which the freshness filter already removes on its own: an entry is
  # only refreshed while a live claude process sits in its scope. So by the time
  # the dedupe ran, the only duplicates left for it to remove were real windows.
  # One conversation open in two terminals on the same workspace was recorded
  # as one, and the group came back a terminal short.
  if jq --arg boot "$boot" \
        --arg now "$(date +%s)" \
        --arg fresh "$WG_SNAPSHOT_FRESH" '
      {boot: $boot,
       sessions: (.sessions
         | with_entries(select(
             (($now | tonumber) - (.value.seen // 0)) <= ($fresh | tonumber)
             and ((.value.tty // 1) != 0))))}
     ' <<<"$(wg_sessions_read)" >"$tmp" 2>/dev/null; then
    :
  else
    rm -f "$tmp"
    return 1
  fi

  # An empty answer has to hold still before it is believed. See the note on
  # WG_SNAPSHOT_EMPTY_GRACE: at shutdown the terminals die first and the watcher
  # gets one more scan, so writing "nothing is open" straight out destroys the
  # record the next boot is about to restore from.
  #
  # While the wait runs, the sessions already on file stay exactly as they are
  # and only a timestamp is added -- so a reboot in the middle of it archives a
  # snapshot that still knows what was open, which is the whole point.
  if ! wg_snapshot_may_empty "$tmp" "$boot"; then
    rm -f "$tmp"
    return 0
  fi

  if mv -f "$tmp" "$WG_SNAPSHOT_FILE"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# True when the document in $1 may replace the current snapshot for boot $2.
#
# Only ever false for the one case worth guarding: a newly empty set replacing a
# non-empty one from this same boot, before the grace period is up. Anything
# else -- a set with sessions in it, a boot change, no snapshot yet, an empty
# set replacing an empty one -- goes straight through.
#
# The first empty scan stamps empty_since onto the *existing* file and keeps its
# sessions. That stamp is what makes the wait survive the watcher restarting,
# and it is dropped the moment a scan finds a session again, because the new
# document is written without it.
wg_snapshot_may_empty() {
  local candidate="$1" boot="$2" existing_boot new_n old_n since now

  [[ -f $WG_SNAPSHOT_FILE ]] || return 0
  existing_boot="$(jq -r '.boot // ""' "$WG_SNAPSHOT_FILE" 2>/dev/null || true)"
  [[ $existing_boot == "$boot" ]] || return 0

  new_n="$(jq -r '.sessions | length' "$candidate" 2>/dev/null || echo 1)"
  [[ $new_n == 0 ]] || return 0
  old_n="$(jq -r '.sessions | length' "$WG_SNAPSHOT_FILE" 2>/dev/null || echo 0)"
  [[ $old_n != 0 ]] || return 0

  now="$(date +%s)"
  since="$(jq -r '.empty_since // ""' "$WG_SNAPSHOT_FILE" 2>/dev/null || true)"
  if [[ $since =~ ^[0-9]+$ ]] && (( now - since >= WG_SNAPSHOT_EMPTY_GRACE )); then
    return 0
  fi

  # Still waiting. Stamp the start of the wait if this is the first empty scan,
  # and leave the sessions where they are.
  if [[ ! $since =~ ^[0-9]+$ ]]; then
    local stamp
    if stamp="$(mktemp "$WG_STATE_DIR/.snap.XXXXXX")"; then
      if jq --arg t "$now" '.empty_since = ($t | tonumber)' \
           "$WG_SNAPSHOT_FILE" >"$stamp" 2>/dev/null; then
        mv -f "$stamp" "$WG_SNAPSHOT_FILE" || rm -f "$stamp"
      else
        rm -f "$stamp"
      fi
    fi
  fi
  return 1
}

# The sessions that were open when this machine last went down, one per line:
# session id, cwd, workspace, tab separated. Empty when there is no such record.
#
# The cwd here is the one to *resume from*, preferring what the hook recorded
# over where the scan last saw the process standing. Getting that the wrong way
# round is how a restore opens every terminal in the right place with none of
# the conversations in them: Claude looks a session up by the directory that
# encodes to its transcript folder, so resuming from a worktree the session
# happened to cd into finds nothing and quietly starts afresh.
#
# Falls back to the live cwd for a session that predates the hook, which is the
# best that can be done for one whose id was never recorded either.
#
# The workspace is what makes a restore reproduce the desktop rather than
# reconstruct it. Filing a restored terminal by its project puts it where the
# project says it belongs, which is not where it was: a session in a project no
# group claims was still somewhere, and a session deliberately moved somewhere
# else was somewhere else on purpose. Both are arrangements the user made and
# expects back.
#
# Both files are considered, and only a boot id that is not this one counts. A
# snapshot stamped with the current boot describes what is open *now*, which is
# the one thing a restore must not act on -- it would open a second terminal for
# every session already on screen.
#
# The main file is tried first, and the order is load-bearing. Which of the two
# holds the last boot's record depends on whether the watcher has written yet:
#
#   watcher first  snapshot = this boot, prev = last boot  -> prev is the answer
#   restore first  snapshot = last boot, prev = the boot before it
#
# In the second case .prev is a boot old and would restore a set of terminals
# that has been wrong for a whole session. Taking the main file when it is not
# this boot's, and only then falling back to .prev, is right in both orders --
# the current-boot test above is what makes trying it first safe.
#
# Returns 0 when a previous boot's record was found and 1 when there is none,
# and the distinction is the whole point: "the last boot recorded no open
# sessions" is an answer, and it is not the same answer as "there is no record".
# A caller that told them apart by counting rows would fall back to guessing
# every time you shut down with no sessions open -- and the guess reopens
# whatever was last written to, which is the behaviour this replaces.
wg_snapshot_previous_rows() {
  local file boot current
  current="$(wg_boot_id)"
  # No boot id, no comparison, and without one every stamped snapshot looks like
  # somebody else's -- including this boot's own, whose sessions are on screen
  # right now. Refusing to answer is the only safe way to be wrong here.
  [[ -n $current ]] || return 1
  for file in "$WG_SNAPSHOT_FILE" "$WG_SNAPSHOT_PREV"; do
    [[ -f $file ]] || continue
    boot="$(jq -r '.boot // ""' "$file" 2>/dev/null || true)"
    [[ -n $boot && $boot != "$current" ]] || continue
    jq -r '.sessions | to_entries[]
           | select((.value.cwd // "") != "")
           | [.value.session // "",
              (.value.resume_cwd // .value.cwd),
              .value.workspace // "",
              ((.value.at // [])[0] // "" | tostring),
              ((.value.at // [])[1] // "" | tostring),
              .value.monitor // "",
              ((.value.size // [])[0] // "" | tostring),
              ((.value.size // [])[1] // "" | tostring),
              ((.value.mon_size // [])[0] // "" | tostring),
              ((.value.mon_size // [])[1] // "" | tostring)] | @tsv' \
      "$file" 2>/dev/null || true
    return 0
  done
  return 1
}

# The group a crashed session's directory belongs to, resolved the same way a
# live window's is -- through the project the directory sits in, and the group
# that owns that project. Needs WG_STATE_MAP loaded by wg_state_map_load.
#
# Resolved at display time rather than stored on the record: a project can be
# moved between groups while a crash is still sitting unread, and the answer
# that matters is the one that is true when you look at the bar.
wg_crashed_group() {
  local cwd="$1" project
  project="$(wg_cwd_project "$cwd")"
  [[ -n $project ]] || return 0
  printf '%s\n' "${WG_STATE_MAP[p:$project]:-}"
}
