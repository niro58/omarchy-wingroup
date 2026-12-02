#!/usr/bin/env bats
#
# There are two ways for the restore to know what was open, and the tests come
# in two halves accordingly.
#
# The snapshot is a record the watcher wrote while the sessions were running,
# and it is what the restore uses whenever it has one. The rest is the fallback
# for a boot with no such record, which guesses from session file timestamps --
# still worth having, and still tested, but no longer the main path.

load helper

setup() {
  wg_setup_tmp
  wg_seed_state
  export WG_RESTORE_LOG="$WG_TMP/restore.log"
  : >"$WG_RESTORE_LOG"
  # The daemon looks for this exact path; it is spelled out here rather than
  # read off either script, so that the two agreeing on it is what is tested.
  WG_FLAG="$XDG_RUNTIME_DIR/wingroup-restoring"
  export WG_RESTORE_SCRIPT="$WG_ROOT/test/bin/restore-stub"
  export WG_RESTORE_SETTLE=0
  export PATH="$WG_ROOT/bin:$PATH"

  # The two snapshot paths, spelled out for the same reason $WG_FLAG is: the
  # watcher writes these files and the restore reads them, and what is being
  # tested is that the two agree on where they are.
  WG_SNAPSHOT="$WG_STATE_DIR/sessions-snapshot.json"
  WG_SNAPSHOT_PREVIOUS="$WG_STATE_DIR/sessions-snapshot.prev.json"

  # The kernel's boot id, faked. The whole safety question the restore asks is
  # "was this written before the machine came up", and a test reading the real
  # boot id could not write a snapshot from any boot but this one.
  WG_BOOT_NOW="4f8e2c10-boot-now"
  WG_BOOT_BEFORE="1a77bd93-boot-before"
  export WG_BOOT_ID_FILE="$WG_TMP/boot-id"
  printf '%s\n' "$WG_BOOT_NOW" >"$WG_BOOT_ID_FILE"
}

teardown() { wg_teardown_tmp; }

# Writes a snapshot the way the watcher does: the session map, stamped with a
# boot id. Every argument after the file and the boot is
# "<session id>:<dir>" or "<session id>:<dir>:<workspace>", and an empty id is a
# session that predates the hook -- all that was ever learned about it is the
# directory.
#
# The workspace is optional because leaving it off is a case of its own: the
# watcher records one only when a compositor answered for that session, and a
# row without one is a row the restore must not move.
wg_write_snapshot() {
  local file="$1" boot="$2"; shift 2
  local entry sessions='{}' n=0 rest cwd ws x y mon w h monw monh
  # "session:dir[:workspace[:x:y[:monitor[:w:h:monw:monh]]]]" -- the later fields
  # optional, as a record written before positions were is exactly a record
  # without them.
  for entry in ${@+"$@"}; do
    n=$(( n + 1 ))
    rest="${entry#*:}"
    cwd="${rest%%:*}"
    ws="" x="" y="" mon=""
    if [[ $rest == *:* ]]; then
      ws="${rest#*:}"
      # Only numbers after the workspace are a position: a workspace name can
      # hold a colon of its own, and special:magic is one.
      w="" h="" monw="" monh=""
      if [[ $ws =~ ^(.*):(-?[0-9]+):(-?[0-9]+):([^:]*):([0-9]+):([0-9]+):([0-9]+):([0-9]+)$ ]]; then
        ws="${BASH_REMATCH[1]}" x="${BASH_REMATCH[2]}" y="${BASH_REMATCH[3]}" mon="${BASH_REMATCH[4]}"
        w="${BASH_REMATCH[5]}" h="${BASH_REMATCH[6]}" monw="${BASH_REMATCH[7]}" monh="${BASH_REMATCH[8]}"
      elif [[ $ws =~ ^(.*):(-?[0-9]+):(-?[0-9]+)(:([^:]*))?$ ]]; then
        ws="${BASH_REMATCH[1]}" x="${BASH_REMATCH[2]}" y="${BASH_REMATCH[3]}" mon="${BASH_REMATCH[5]}"
      fi
    fi
    sessions="$(jq --arg scope "scope-$n.scope" --arg session "${entry%%:*}" \
                   --arg cwd "$cwd" --arg ws "$ws" --arg x "$x" --arg y "$y" --arg mon "$mon" \
                   --arg w "$w" --arg h "$h" --arg monw "$monw" --arg monh "$monh" \
                   '.[$scope] = ({session: $session, cwd: $cwd, source: "scan", seen: 0}
                                 + (if $ws == "" then {} else {workspace: $ws} end)
                                 + (if $x == "" then {} else {at: [($x | tonumber), ($y | tonumber)]} end)
                                 + (if $mon == "" then {} else {monitor: $mon} end)
                                 + (if $w == "" then {} else {size: [($w | tonumber), ($h | tonumber)]} end)
                                 + (if $monw == "" then {} else {mon_size: [($monw | tonumber), ($monh | tonumber)]} end))' \
                   <<<"$sessions")"
  done
  mkdir -p "$WG_STATE_DIR"
  jq -n --arg boot "$boot" --argjson sessions "$sessions" \
     '{boot: $boot, sessions: $sessions}' >"$file"
}

wg_snapshot_from_last_boot() {
  wg_write_snapshot "$WG_SNAPSHOT" "$WG_BOOT_BEFORE" ${@+"$@"}
}

# Makes the directories a snapshot's entries point at, so that "the directory
# is gone" is only ever true for a test that means it.
wg_make_dirs() {
  local entry rest
  for entry in ${@+"$@"}; do
    rest="${entry#*:}"
    mkdir -p "${rest%%:*}"
  done
}

# The compositor's answer, written for one test. Every argument is
# "<address>:<pid>:<workspace>".
#
# The shared clients.json describes a desktop that is already tidy, which is the
# right fixture for counting group membership and the wrong one for every test
# here: a tidy desktop gives tidy nothing to do, and a desktop of freshly
# restored terminals is not in the fixture at all.
wg_write_clients() {
  local entry addr pid ws x y sw sh clients='[]'
  # "address:pid:workspace[:x:y[:w:h]]"
  for entry in ${@+"$@"}; do
    IFS=: read -r addr pid ws x y sw sh <<<"$entry"
    clients="$(jq --arg a "$addr" --argjson p "$pid" --arg w "$ws" \
                  --argjson x "${x:-0}" --argjson y "${y:-0}" \
                  --argjson sw "${sw:-800}" --argjson sh "${sh:-900}" \
                  '. + [{address: $a, pid: $p, class: "Alacritty", title: "session",
                         floating: false, at: [$x, $y], size: [$sw, $sh],
                         workspace: {id: 1, name: $w}}]' <<<"$clients")"
  done
  printf '%s\n' "$clients" >"$WG_TMP/clients.json"
  export WG_FIXTURE_CLIENTS="$WG_TMP/clients.json"
}

# "monitor:width:height" for every monitor the compositor should report.
wg_write_monitors() {
  local entry mons='[]' name w h
  for entry in ${@+"$@"}; do
    IFS=: read -r name w h <<<"$entry"
    mons="$(jq --arg n "$name" --argjson w "$w" --argjson h "$h" \
               '. + [{id: 0, name: $n, width: $w, height: $h, focused: true,
                      activeWorkspace: {id: 1, name: "1"}}]' <<<"$mons")"
  done
  printf '%s\n' "$mons" >"$WG_TMP/monitors.json"
  export WG_FIXTURE_MONITORS="$WG_TMP/monitors.json"
}

# "workspace:monitor" for every workspace the compositor should report.
wg_write_workspaces() {
  local entry wss='[]'
  for entry in ${@+"$@"}; do
    wss="$(jq --arg n "${entry%%:*}" --arg m "${entry#*:}" '. + [{id: 1, name: $n, monitor: $m}]' <<<"$wss")"
  done
  printf '%s\n' "$wss" >"$WG_TMP/workspaces.json"
  export WG_FIXTURE_WORKSPACES="$WG_TMP/workspaces.json"
}

wg_fake_terminal() {
  local pid="$1" child="$2" cwd="$3" session="${4:-}"
  mkdir -p "$WG_PROC_DIR/$pid" "$WG_PROC_DIR/$child" "$cwd"
  # Field 4 of /proc/<pid>/stat is the parent, and that is the only field the
  # restore reads out of it -- the terminal is a child of nothing in particular,
  # the shell is a child of the terminal.
  printf '%s (Alacritty) S 1 1 1 34816 1 0\n' "$pid" >"$WG_PROC_DIR/$pid/stat"
  printf '%s (bash) S %s 1 1 34816 1 0\n' "$child" "$pid" >"$WG_PROC_DIR/$child/stat"
  ln -sfn "$cwd" "$WG_PROC_DIR/$child/cwd"
  # NUL separated, the way the kernel writes it.
  if [[ -n $session ]]; then
    printf 'bash\0-c\0claude --resume "$0" || exec bash\0%s\0' "$session" \
      >"$WG_PROC_DIR/$child/cmdline"
  else
    printf 'bash\0-c\0claude || exec bash\0' >"$WG_PROC_DIR/$child/cmdline"
  fi
}

# A cwd lookup of this test file's own: bin/wingroup sources whatever
# $WG_TEST_STUB_CWD points at, and the shared stub answers only for the pids in
# the cwd.map fixture. A test that needs tidy to want to move a window has to
# give that window a directory inside a project, for a pid of its own.
wg_stub_own_cwd() {
  cat >"$WG_TMP/cwd-stub.sh" <<'STUB'
wg_children_load() { WG_CHILDREN_LOADED=1; }
WG_CHILDREN_LOADED=1
wg_window_cwd() {
  local pid="$1" p c
  while IFS=$'\t' read -r p c; do
    [[ $p == "$pid" ]] && { printf '%s\n' "$c"; return 0; }
  done <"$WG_TMP/cwd.map"
  return 0
}
STUB
  export WG_TEST_STUB_CWD="$WG_TMP/cwd-stub.sh"
  : >"$WG_TMP/cwd.map"
}

wg_window_cwd_is() { printf '%s\t%s\n' "$1" "$2" >>"$WG_TMP/cwd.map"; }

# The terminals are spawned in the background, so the log can lag the script
# that asked for them. Bounded polling rather than a sleep: a sleep long enough
# to be safe here would be paid by every test in the file.
wait_until() {
  local i=0
  while (( i++ < 100 )); do
    "$@" && return 0
    sleep 0.1
  done
  return 1
}

launched_at_least() { (( $(wc -l <"$WG_LAUNCH_LOG") >= $1 )); }

launch_count() { wc -l <"$WG_LAUNCH_LOG"; }

# Matched against the whole launch line rather than a field of it, because the
# two facts that matter belong together: which directory the terminal was
# opened in, and which session it was told to pick up there.
launched_resume() {
  local cwd="$1" session="$2" line
  while IFS= read -r line; do
    [[ $line == *"--dir=$cwd"*"claude --resume"*$'\t'"$session"$'\t'* ]] && return 0
  done <"$WG_LAUNCH_LOG"
  return 1
}

# A terminal opened in $1 running a plain claude -- no id was recorded, so
# there is nothing to resume.
launched_fresh() {
  local cwd="$1" line
  while IFS= read -r line; do
    [[ $line == *"--dir=$cwd"* && $line != *--resume* ]] && return 0
  done <"$WG_LAUNCH_LOG"
  return 1
}

launched_in() {
  local cwd="$1" line
  while IFS= read -r line; do
    [[ $line == *"--dir=$cwd"* ]] && return 0
  done <"$WG_LAUNCH_LOG"
  return 1
}

# Also asserts that nothing was launched: the fallback is for a boot with no
# record of what was open, and the restore must not have relaunched anything
# out of a record it does not have.
@test "restore runs the session restore script" {
  "$WG_ROOT/bin/wingroup-restore"
  run cat "$WG_RESTORE_LOG"
  [[ "$output" == restore* ]]
  [ ! -s "$WG_LAUNCH_LOG" ]
}

# The desktop this asks about is an untidy one, written here rather than taken
# from the shared fixture: that fixture now describes a desktop where every
# window is already on its group's workspace, and tidy run on it moves nothing,
# which would make this test pass for the wrong reason.
#
# 0xaaa3 is the window an override sends to another group, and tidy leaves a
# hand-placed window alone; 0xaaa6 and 0xaaa7 are in no project. So four move.
wg_untidy_desktop() {
  wg_write_clients "0xaaa1:1001:1" "0xaaa2:1002:1" "0xaaa3:1003:3" \
                   "0xaaa4:1004:1" "0xaaa5:1005:1" "0xaaa6:1006:1" "0xaaa7:1007:1"
}

@test "restore tidies afterwards so restored terminals land in their groups" {
  wg_untidy_desktop
  "$WG_ROOT/bin/wingroup-restore"
  run bash -c "wc -l <'$WG_DISPATCH_LOG'"
  [ "$output" -eq 4 ]
}

@test "restore passes its arguments through and tidies nothing on a dry run" {
  "$WG_ROOT/bin/wingroup-restore" --dry-run
  run cat "$WG_RESTORE_LOG"
  [ "$output" = "restore --dry-run" ]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

@test "restore succeeds and tidies nothing when no restore script is installed" {
  export WG_RESTORE_SCRIPT="$WG_TMP/does-not-exist.sh"
  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# Fourteen terminals respawning at login, each one followed onto its group's
# workspace, is the desktop bouncing around for a minute. The flag is how the
# restore tells the daemon to keep filing them silently.
@test "restore suppresses following while it spawns terminals" {
  "$WG_ROOT/bin/wingroup-restore"
  run cat "$WG_RESTORE_LOG.flag"
  [ "$output" = "flag present" ]
}

@test "restore clears the suppression when it is done" {
  "$WG_ROOT/bin/wingroup-restore"
  [ ! -e "$WG_FLAG" ]
}

# A restore script that dies must not leave following switched off for the rest
# of the session -- the user would silently lose windows again, which is the bug
# this whole setting exists to fix.
@test "a failing restore script still clears the suppression" {
  printf '#!/usr/bin/env bash\nexit 3\n' >"$WG_TMP/failing-restore"
  chmod +x "$WG_TMP/failing-restore"
  export WG_RESTORE_SCRIPT="$WG_TMP/failing-restore"
  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 3 ]
  [ ! -e "$WG_FLAG" ]
}

@test "a dry run clears the suppression too" {
  "$WG_ROOT/bin/wingroup-restore" --dry-run
  [ ! -e "$WG_FLAG" ]
}

# tidy is a bulk move by definition, and it goes through bin/wingroup rather
# than the daemon: it stays silent whatever the follow setting says.
@test "the tidy pass files restored terminals silently" {
  wg_untidy_desktop
  "$WG_ROOT/bin/wingroup-restore"
  run bash -c "grep -c '^movetoworkspacesilent ' '$WG_DISPATCH_LOG'"
  [ "$output" -eq 4 ]
  run bash -c "grep -c '^movetoworkspace ' '$WG_DISPATCH_LOG' || true"
  [ "$output" -eq 0 ]
}

# --- the snapshot path -------------------------------------------------------
#
# What the fallback above gets wrong is why these exist. Measured on a real
# machine after a real reboot, guessing from timestamps dropped three sessions
# that were open -- idle 29 minutes and 2 hours, so outside the cluster it
# anchors on -- and reopened four that were not.

@test "the sessions in a previous boot's snapshot are relaunched from the record" {
  local shop="$WG_TMP/projects/shop-web" site="$WG_TMP/projects/site-platform"
  wg_make_dirs "abc-123:$shop" "def-456:$site"
  wg_snapshot_from_last_boot "abc-123:$shop" "def-456:$site"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"resume $shop  abc-123"* ]]
  [[ "$output" == *"resume $site  def-456"* ]]
  [[ "$output" == *"restored 2 session(s)"* ]]

  wait_until launched_at_least 2
  [ "$(launch_count)" -eq 2 ]
  launched_resume "$shop" "abc-123"
  launched_resume "$site" "def-456"
}

@test "one session recorded twice is opened in one window only" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop:misc" "abc-123:$shop:ads"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"same session already restored"* ]]
  [[ "$output" == *"restored 1 session(s)"* ]]

  wait_until launched_at_least 1
  sleep 0.5
  [ "$(launch_count)" -eq 1 ]
}

wg_lane_brief() {
  mkdir -p "$HOME/ci-verdicts/coordinators/lanes"
  : >"$HOME/ci-verdicts/coordinators/lanes/$1.prompt.md"
}

@test "a saved lane worktree window is not opened and a normal window still is" {
  local shop="$WG_TMP/projects/shop-web"
  local fresh="$shop/.claude/worktrees/lane-fresh" resumed="$shop/.claude/worktrees/lane-resumed"
  wg_lane_brief lane-fresh
  wg_lane_brief lane-resumed
  mkdir -p "$fresh/design" "$resumed" "$shop"
  wg_snapshot_from_last_boot ":$fresh" "def-456:$resumed" ":$fresh/design" "abc-123:$shop"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip   $fresh  (lane worktree"* ]]
  [[ "$output" == *"restored 1 session(s)"* ]]

  wait_until launched_at_least 1
  sleep 0.5
  [ "$(launch_count)" -eq 1 ]
  launched_resume "$shop" "abc-123"
}

@test "a worktree window that lane revive would not bring back is still opened" {
  local own="$WG_TMP/projects/shop-web/.claude/worktrees/my-own-idea"
  local standing="$WG_TMP/projects/shop-web/.claude/worktrees/coord-shop"
  wg_lane_brief coord-shop
  mkdir -p "$own" "$standing"
  wg_snapshot_from_last_boot "abc-123:$own" "def-456:$standing"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"restored 2 session(s)"* ]]
  wait_until launched_at_least 2
  launched_resume "$own" "abc-123"
  launched_resume "$standing" "def-456"
}

@test "a lane killed in a previous boot is not opened at login either" {
  local lane="$WG_TMP/projects/shop-web/.claude/worktrees/lane-killed"
  wg_lane_brief lane-killed
  mkdir -p "$lane"
  wg_write_crashed "$WG_BOOT_BEFORE" "dead-1:$lane:misc"
  wg_snapshot_from_last_boot

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip   $lane  (lane worktree"* ]]
  sleep 0.5
  [ "$(launch_count)" -eq 0 ]
}

# The row with no session id is the one the obvious way of splitting a tab
# separated line silently loses: tab is IFS whitespace, so `read -r session cwd`
# collapses the empty first column and slides the directory into the id, and the
# row is then dropped for having no directory. It is also the row that matters
# most to the user who has it -- a session from before the hook existed, whose
# directory is the only thing anyone ever learned about it.
@test "a snapshot entry with no session id opens a plain claude in its directory" {
  local legacy="$WG_TMP/projects/fleet-hub" shop="$WG_TMP/projects/shop-web"
  wg_make_dirs ":$legacy" "abc-123:$shop"
  wg_snapshot_from_last_boot ":$legacy" "abc-123:$shop"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fresh  $legacy"* ]]
  [[ "$output" == *"restored 2 session(s)"* ]]

  wait_until launched_at_least 2
  [ "$(launch_count)" -eq 2 ]
  launched_fresh "$legacy"
  launched_resume "$shop" "abc-123"
}

# A project that was deleted, moved, or lives on a drive that has not been
# mounted yet. Opening a terminal in a directory that is not there gets the
# user a shell somewhere they did not ask for, so say so and move on.
@test "a snapshot entry whose directory is gone is skipped and the rest still go" {
  local shop="$WG_TMP/projects/shop-web" site="$WG_TMP/projects/site-platform"
  local gone="$WG_TMP/projects/deleted-thing"
  wg_make_dirs "abc-123:$shop" "def-456:$site"
  wg_snapshot_from_last_boot "abc-123:$shop" "ghi-789:$gone" "def-456:$site"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip   $gone  (directory is gone)"* ]]
  [[ "$output" == *"restored 2 session(s)"* ]]

  wait_until launched_at_least 2
  [ "$(launch_count)" -eq 2 ]
  launched_resume "$shop" "abc-123"
  launched_resume "$site" "def-456"
  ! launched_in "$gone"
}

# The fallback guesses, and its guesses were wrong in both directions. With a
# record in hand there is nothing to guess about, so it must not run at all --
# every session it invented would be a second terminal on the user's screen.
@test "a usable snapshot means the fallback script is never asked" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [ ! -s "$WG_RESTORE_LOG" ]
  wait_until launched_at_least 1
  [ "$(launch_count)" -eq 1 ]
}

# The one a wrong answer costs the most. The watcher writes the snapshot after
# every scan, so on a machine that has been up for a minute there is always a
# file sitting there describing the sessions that are on screen right now.
# Restoring from it would open a duplicate terminal for every one of them.
@test "a snapshot stamped with the current boot is not restored from" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_write_snapshot "$WG_SNAPSHOT" "$WG_BOOT_NOW" "abc-123:$shop"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [ ! -s "$WG_LAUNCH_LOG" ]
  # Nothing is known to have been open before this boot, so this is a boot with
  # no record, and the fallback is exactly right here.
  [[ "$(cat "$WG_RESTORE_LOG")" == restore* ]]
}

# .prev is where the watcher puts the outgoing snapshot on the first scan of a
# new boot, so on a machine where the watcher came up before the restore did,
# this is the file the restore actually reads.
@test "the previous boot's record is read from .prev when the watcher has moved it" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_write_snapshot "$WG_SNAPSHOT_PREVIOUS" "$WG_BOOT_BEFORE" "abc-123:$shop"
  # And the live one the watcher wrote in its place, which describes now.
  wg_write_snapshot "$WG_SNAPSHOT" "$WG_BOOT_NOW"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"resume $shop  abc-123"* ]]
  wait_until launched_at_least 1
  [ "$(launch_count)" -eq 1 ]
  launched_resume "$shop" "abc-123"
}

@test "a dry run on the snapshot path says what would come back and spawns nothing" {
  local shop="$WG_TMP/projects/shop-web" legacy="$WG_TMP/projects/fleet-hub"
  wg_make_dirs "abc-123:$shop" ":$legacy"
  wg_snapshot_from_last_boot "abc-123:$shop" ":$legacy"

  run "$WG_ROOT/bin/wingroup-restore" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"resume $shop  abc-123"* ]]
  [[ "$output" == *"fresh  $legacy"* ]]
  [ ! -s "$WG_LAUNCH_LOG" ]
  [ ! -s "$WG_DISPATCH_LOG" ]
  [ ! -e "$WG_FLAG" ]
}

# The same bargain the fallback path makes: a dozen terminals coming back at
# once must not drag the desktop from workspace to workspace while the user
# watches. The snapshot path spawns them itself rather than handing off to a
# script, so it has to hold the flag over its own launches.
@test "the suppression is in place while the snapshot's terminals are spawned" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop"
  # A launcher of this test's own: the shared stub records the arguments, and
  # what this test needs recorded is what was true on disk at the moment the
  # terminal was asked for.
  cat >"$WG_TMP/flag-launcher" <<EOF
#!/usr/bin/env bash
if [[ -e "$WG_FLAG" ]]; then printf 'flag present\n' >>"$WG_TMP/launch.flag"; fi
EOF
  chmod +x "$WG_TMP/flag-launcher"
  export WG_LAUNCH_CMD="$WG_TMP/flag-launcher"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  wait_until test -s "$WG_TMP/launch.flag"
  [ "$(cat "$WG_TMP/launch.flag")" = "flag present" ]
  [ ! -e "$WG_FLAG" ]
}

# And it has to come off again however the restore ends. Following left switched
# off for the rest of the session is the bug the flag exists to avoid, and a
# tidy pass that dies once the terminals are already up is the easiest way there.
@test "a snapshot restore that dies on the way out still clears the suppression" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop"
  mkdir -p "$WG_TMP/bin"
  printf '#!/usr/bin/env bash\nexit 3\n' >"$WG_TMP/bin/wingroup"
  chmod +x "$WG_TMP/bin/wingroup"
  export PATH="$WG_TMP/bin:$PATH"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 3 ]
  [ ! -e "$WG_FLAG" ]
}

# Which of the two files holds the last boot's record depends on whether the
# watcher wrote before the restore ran, so both can be from earlier boots at
# once -- the main file from the boot that just ended, .prev from the one
# before it. Restoring from .prev there brings back a set of terminals that has
# been wrong for a whole session.
@test "the newer of two old snapshots is the one restored from" {
  local shop="$WG_TMP/projects/shop-web" stale="$WG_TMP/projects/fleet-hub"
  wg_make_dirs "abc-123:$shop" "old-999:$stale"
  wg_write_snapshot "$WG_SNAPSHOT_PREVIOUS" "0000aaaa-boot-older" "old-999:$stale"
  wg_snapshot_from_last_boot "abc-123:$shop"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"resume $shop  abc-123"* ]]
  wait_until launched_at_least 1
  [ "$(launch_count)" -eq 1 ]
  launched_resume "$shop" "abc-123"
  ! launched_in "$stale"
}

# "Nothing was open when you shut down" is an answer, and doing nothing is the
# right thing to do with it.
#
# This is the case that made the count the wrong thing to branch on. Close every
# Claude terminal, reboot, and the last scan writes a snapshot with no sessions
# in it -- a correct, complete record. Reading that as "no record" hands over to
# the guesser, which reopens whatever was written to most recently: the exact
# behaviour the snapshot exists to replace, arriving through the front door.
@test "a previous boot that recorded no open sessions restores nothing" {
  wg_snapshot_from_last_boot

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [ ! -s "$WG_RESTORE_LOG" ]
  [ ! -s "$WG_LAUNCH_LOG" ]
}

# Same distinction, reached the other way: there was a record, it named one
# session, and its directory has not come back -- an unmounted drive, a worktree
# that was removed. Nothing can be restored, but the record was still read, and
# guessing on top of it would invent terminals the record never mentioned.
@test "a record whose only directory is gone does not fall back to guessing" {
  wg_snapshot_from_last_boot "abc-123:$WG_TMP/projects/never-existed"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"directory is gone"* ]]
  [ ! -s "$WG_RESTORE_LOG" ]
  [ ! -s "$WG_LAUNCH_LOG" ]
}

# --- putting the terminals back ----------------------------------------------
#
# Where a window is, is the truth. The snapshot records the workspace each
# session was on, and handing the terminals to the daemon's filing by project
# instead gives back a desktop the user did not arrange: a session in a project
# no group claims lands wherever it opens, and one the user had deliberately
# moved is dragged back to its project's group.

@test "a restored session is put back on the workspace it was recorded on" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop:misc"
  wg_snapshot_from_last_boot "abc-123:$shop:misc"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"place  $shop  misc"* ]]
  run dispatches
  [ "$output" = "movetoworkspacesilent name:misc,address:0xbbb1" ]
}

# No compositor answered for this session when the snapshot was written, so
# nothing is known about where it was. Inventing a workspace would be worse than
# the daemon's filing by project, which has already happened by now.
@test "a session recorded with no workspace is not moved at all" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" != *place* ]]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# The daemon may well have filed it correctly already -- most sessions are in a
# project their group owns, and for those the two answers agree.
@test "a session already on its recorded workspace is not dispatched at" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop:misc"
  wg_snapshot_from_last_boot "abc-123:$shop:misc"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:misc"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" != *place* ]]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# A session from before the hook has no id on anyone's command line, so its
# window can only be recognised by the directory it was opened in.
@test "a session with no id is matched by its directory" {
  local legacy="$WG_TMP/projects/fleet-hub"
  wg_make_dirs ":$legacy:misc"
  wg_snapshot_from_last_boot ":$legacy:misc"
  wg_fake_terminal 2001 2002 "$legacy"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"place  $legacy  misc"* ]]
  run dispatches
  [ "$output" = "movetoworkspacesilent name:misc,address:0xbbb1" ]
}

# One conversation open in two terminals is two windows, and each goes back to
# its own workspace. The placement used to keep one workspace per session id, so
# both windows went wherever the later row said.
@test "two terminals on one conversation are each put back where they were" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop:misc"
  wg_snapshot_from_last_boot "abc-123:$shop:misc" "abc-123:$shop:ads"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_fake_terminal 2003 2004 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:1" "0xbbb2:2003:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [ "${lines[0]}" = "movetoworkspacesilent name:misc,address:0xbbb1" ]
  [ "${lines[1]}" = "movetoworkspacesilent name:ads,address:0xbbb2" ]
}

# A session that was on a numbered workspace goes back to that workspace, not to
# a new one that merely has the same name. The bar counted the window on the
# shadow; the user's own key went to the real one and found it empty.
@test "a session recorded on a numbered workspace goes back to the numbered one" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop:5"
  wg_snapshot_from_last_boot "abc-123:$shop:5"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [ "$output" = "movetoworkspacesilent 5,address:0xbbb1" ]
}

# And a group still goes back as a named workspace, which is what it is.
@test "a session recorded on a group goes back to the named workspace" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop:misc"
  wg_snapshot_from_last_boot "abc-123:$shop:misc"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [ "$output" = "movetoworkspacesilent name:misc,address:0xbbb1" ]
}

@test "a numbered workspace is moved to its monitor as a number too" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop:5:0:0:DP-1"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:5"
  wg_write_workspaces "5:eDP-2"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [ "$output" = "moveworkspacetomonitor 5 DP-1" ]
}

# --- the monitor a group was on ----------------------------------------------
#
# A workspace is created on whichever monitor has focus when it is first used,
# and at login that is one monitor for every group.

@test "a workspace that came back on the wrong monitor is moved to the one it was on" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop:misc:0:0:DP-1"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:misc"
  wg_write_workspaces "misc:eDP-2"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"monitor  misc  DP-1"* ]]
  run dispatches
  [ "$output" = "moveworkspacetomonitor name:misc DP-1" ]
}

@test "a workspace already on its recorded monitor is not moved" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop:misc:0:0:DP-1"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:misc"
  wg_write_workspaces "misc:DP-1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# Moving a group onto a screen that is not there any more would lose it.
@test "a workspace is not sent to a monitor that is no longer plugged in" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop:misc:0:0:HDMI-9"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:misc"
  wg_write_workspaces "misc:eDP-2"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# --- the order of the tiles inside a group -----------------------------------
#
# A restore cannot make terminals arrive in their original order, so it swaps
# their contents until each session is in the tile it was in. Hyprland's
# swapwindow acts on the focused window: focus the one in the tile, swap it with
# the one that belongs there. The fixture's active window is 0xaaa1, and it is
# given focus back once the swaps are done.

@test "restored terminals are swapped back into the tiles they were in" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0" "bbb-2:$b:misc:800:0"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  # They came back the other way round: b on the left, a on the right.
  wg_write_clients "0xbbb1:2001:misc:800:0" "0xbbb2:2003:misc:0:0"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"order  misc"* ]]
  run dispatches
  [ "${#lines[@]}" -eq 3 ]
  [ "${lines[0]}" = "focuswindow address:0xbbb2" ]
  [ "${lines[1]}" = "swapwindow address:0xbbb1" ]
  [ "${lines[2]}" = "focuswindow address:0xaaa1" ]
}

@test "terminals already in their recorded tiles are not swapped" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0" "bbb-2:$b:misc:800:0"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xbbb1:2001:misc:0:0" "0xbbb2:2003:misc:800:0"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" != *order* ]]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# Three tiles in reading order: a over b in the left column, c on the right.
# The positions differ between the record and the restore on purpose -- a tile
# is a position in the order, not a pixel coordinate.
@test "three terminals are put back in reading order, whatever the coordinates" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform" c="$WG_TMP/projects/fleet-hub"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b" "ccc-3:$c"
  wg_snapshot_from_last_boot "ccc-3:$c:misc:900:10" "aaa-1:$a:misc:10:10" "bbb-2:$b:misc:10:500"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_fake_terminal 2005 2006 "$c" "ccc-3"
  # Came back as c, a, b.
  wg_write_clients "0xccc3:2005:misc:3008:1273" "0xaaa1w:2001:misc:3008:1756" "0xbbb2:2003:misc:3804:1273"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  # Tile 0 holds c and wants a; tile 1 then holds c and wants b.
  [ "${lines[0]}" = "focuswindow address:0xccc3" ]
  [ "${lines[1]}" = "swapwindow address:0xaaa1w" ]
  [ "${lines[2]}" = "focuswindow address:0xccc3" ]
  [ "${lines[3]}" = "swapwindow address:0xbbb2" ]
  [ "${lines[4]}" = "focuswindow address:0xaaa1" ]
  [ "${#lines[@]}" -eq 5 ]
}

# A terminal the user opened by hand is not in the record, and keeps its tile.
@test "a terminal the record does not know keeps its tile" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform" own="$WG_TMP/projects/mine"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  mkdir -p "$own"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0" "bbb-2:$b:misc:800:0"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_fake_terminal 2007 2008 "$own"
  wg_write_clients "0xbbb2:2003:misc:0:0" "0xmine:2007:misc:400:0" "0xbbb1:2001:misc:800:0"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [ "${lines[0]}" = "focuswindow address:0xbbb2" ]
  [ "${lines[1]}" = "swapwindow address:0xbbb1" ]
  [[ "$output" != *0xmine* ]]
}

# A session that did not come back leaves one fewer to arrange, and the rest
# still go in their order around the gap.
@test "a session that did not come back does not stop the others being ordered" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform" c="$WG_TMP/projects/fleet-hub"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b" "ccc-3:$c"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0" "bbb-2:$b:misc:400:0" "ccc-3:$c:misc:800:0"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2005 2006 "$c" "ccc-3"
  wg_write_clients "0xccc3:2005:misc:0:0" "0xaaa1w:2001:misc:800:0"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [ "${lines[0]}" = "focuswindow address:0xccc3" ]
  [ "${lines[1]}" = "swapwindow address:0xaaa1w" ]
}

@test "a dry run says how it would reorder and swaps nothing" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0:DP-1" "bbb-2:$b:misc:800:0:DP-1"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xbbb1:2001:misc:800:0" "0xbbb2:2003:misc:0:0"
  wg_write_workspaces "misc:eDP-2"

  run "$WG_ROOT/bin/wingroup-restore" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"monitor  misc  DP-1"* ]]
  [[ "$output" == *"order  misc  bbb-2 <-> aaa-1"* ]]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# --- the size of each tile ---------------------------------------------------
#
# Order alone is not the arrangement: a group can come back with the right
# windows in the right places and every split even, when the user had one pane
# twice the size of the other. The record carries each tile's size and its
# monitor's size, and this pass resizes towards it.
#
# $WG_STUB_GEOMETRY makes the stub actually apply a resize to the client
# fixture, so the pass measures the result of its own dispatch the way it does
# against a real compositor.

@test "restored terminals are resized to the splits they had" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  # a had 1000 of the 1600, b had 600.
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0:eDP-2:1000:900:1600:900" \
                             "bbb-2:$b:misc:1000:0:eDP-2:600:900:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  # They came back evenly split.
  wg_write_clients "0xbbb1:2001:misc:0:0:800:900" "0xbbb2:2003:misc:800:0:800:900"
  wg_write_monitors "eDP-2:1600:900"
  wg_write_workspaces "misc:eDP-2"
  export WG_STUB_GEOMETRY=1 WG_PLACE_SIZE_POLL=0

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"size   misc  aaa-1  1000x900"* ]]
  [ "$(jq -r '.[] | select(.address == "0xbbb1") | .size[0]' "$WG_TMP/clients.json")" -eq 1000 ]
}

# The last window takes whatever the others leave it: asking for it as well only
# fights the resize before it.
@test "the last window on a workspace is not resized" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0:eDP-2:1000:900:1600:900" \
                             "bbb-2:$b:misc:1000:0:eDP-2:600:900:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xbbb1:2001:misc:0:0:800:900" "0xbbb2:2003:misc:800:0:800:900"
  wg_write_monitors "eDP-2:1600:900"
  wg_write_workspaces "misc:eDP-2"
  export WG_STUB_GEOMETRY=1 WG_PLACE_SIZE_POLL=0

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run grep -c 'resizewindowpixel.*0xbbb2' "$WG_DISPATCH_LOG"
  [ "$output" -eq 0 ]
}

@test "a window already the size it should be is not resized" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0:eDP-2:800:900:1600:900" \
                             "bbb-2:$b:misc:800:0:eDP-2:800:900:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xbbb1:2001:misc:0:0:800:900" "0xbbb2:2003:misc:800:0:800:900"
  wg_write_monitors "eDP-2:1600:900"
  wg_write_workspaces "misc:eDP-2"
  export WG_STUB_GEOMETRY=1 WG_PLACE_SIZE_POLL=0

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" != *size* ]]
  run grep -c resizewindowpixel "$WG_DISPATCH_LOG"
  [ "$output" -eq 0 ]
}

# A terminal squeezed below its own minimum can exit -- a resize to 65 pixels
# closed a live terminal while this was being written -- so a target that small
# is refused outright rather than clamped quietly.
@test "a tile too small for a terminal is left alone" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0:eDP-2:100:900:1600:900" \
                             "bbb-2:$b:misc:100:0:eDP-2:1500:900:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xbbb1:2001:misc:0:0:800:900" "0xbbb2:2003:misc:800:0:800:900"
  wg_write_monitors "eDP-2:1600:900"
  wg_write_workspaces "misc:eDP-2"
  export WG_STUB_GEOMETRY=1 WG_PLACE_SIZE_POLL=0

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run grep -c resizewindowpixel "$WG_DISPATCH_LOG"
  [ "$output" -eq 0 ]
}

# The same split is 774 pixels on the laptop and 1270 on the desk monitor, so
# the size is applied as a share of the screen, not pasted across.
@test "a tile is scaled when the screen is a different size now" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  # Recorded on an 800-wide screen, half of it; now on a 1600-wide one.
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0:eDP-2:500:450:800:450" \
                             "bbb-2:$b:misc:500:0:eDP-2:300:450:800:450"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xbbb1:2001:misc:0:0:800:900" "0xbbb2:2003:misc:800:0:800:900"
  wg_write_monitors "eDP-2:1600:900"
  wg_write_workspaces "misc:eDP-2"
  export WG_STUB_GEOMETRY=1 WG_PLACE_SIZE_POLL=0

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" == *"size   misc  aaa-1  1000x900"* ]]
}

@test "a dry run says what it would resize and resizes nothing" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot "aaa-1:$a:misc:0:0:eDP-2:1000:900:1600:900" \
                             "bbb-2:$b:misc:1000:0:eDP-2:600:900:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xbbb1:2001:misc:0:0:800:900" "0xbbb2:2003:misc:800:0:800:900"
  wg_write_monitors "eDP-2:1600:900"
  wg_write_workspaces "misc:eDP-2"

  run "$WG_ROOT/bin/wingroup-restore" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"size   misc  aaa-1  1000x900"* ]]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# --- the sessions oomd killed while nobody was looking -----------------------
#
# A crash is the one loss the snapshot cannot cover: being killed is precisely
# not being open at shutdown. The crash list is the only record, and it used to
# live on tmpfs -- so the reboot the user hoped would bring everything back was
# also what threw the record away.

wg_write_crashed() {
  local boot="$1"; shift
  local entry crashed='[]' n=0 session cwd ws
  # "session:dir[:workspace]"
  for entry in ${@+"$@"}; do
    n=$(( n + 1 ))
    session="${entry%%:*}"
    cwd="${entry#*:}"
    ws=""
    [[ $cwd == *:* ]] && { ws="${cwd#*:}"; cwd="${cwd%%:*}"; }
    crashed="$(jq --arg s "scope-c$n.scope" --arg id "$session" --arg cwd "$cwd" \
                  --arg ws "$ws" --arg b "$boot" \
                  '. + [({scope: $s, session: $id, cwd: $cwd, killed_at: "2026-09-17T20:00:00+0200"}
                         + (if $ws == "" then {} else {workspace: $ws} end)
                         + (if $b == "" then {} else {boot: $b} end))]' <<<"$crashed")"
  done
  mkdir -p "$WG_STATE_DIR"
  jq -n --argjson c "$crashed" '{crashed: $c}' >"$WG_STATE_DIR/crashed.json"
}

@test "a session killed in a previous boot is opened at login" {
  local gone="$WG_TMP/projects/shop-web"
  mkdir -p "$gone"
  wg_write_crashed "$WG_BOOT_BEFORE" "dead-1:$gone:misc"
  wg_snapshot_from_last_boot

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  wait_until launched_at_least 1
  run launched_resume "$gone" "dead-1"
  [ "$status" -eq 0 ]
}

@test "and its record is dropped, so it is not opened again at the next login" {
  local gone="$WG_TMP/projects/shop-web"
  mkdir -p "$gone"
  wg_write_crashed "$WG_BOOT_BEFORE" "dead-1:$gone:misc"
  wg_snapshot_from_last_boot

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run bash -c "jq '.crashed | length' '$WG_STATE_DIR/crashed.json'"
  [ "$output" -eq 0 ]
}

# The bar goes on flagging what died in this boot: the user has not dealt with
# those yet, and nothing has restarted underneath them.
@test "a crash from this boot is left alone" {
  local gone="$WG_TMP/projects/shop-web"
  mkdir -p "$gone"
  wg_write_crashed "$WG_BOOT_NOW" "dead-now:$gone:misc"
  wg_snapshot_from_last_boot

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [ "$(launch_count)" -eq 0 ]
  run bash -c "jq '.crashed | length' '$WG_STATE_DIR/crashed.json'"
  [ "$output" -eq 1 ]
}

# A session can be killed, restored by hand, and still be on screen at
# shutdown. Opening it twice is worse than not opening it at all.
@test "a crashed session the snapshot already brings back is not opened twice" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop:misc"
  wg_snapshot_from_last_boot "abc-123:$shop:misc"
  wg_write_crashed "$WG_BOOT_BEFORE" "abc-123:$shop:misc"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  wait_until launched_at_least 1
  [ "$(launch_count)" -eq 1 ]
}

@test "a crashed session whose directory is gone is skipped and its record kept" {
  wg_write_crashed "$WG_BOOT_BEFORE" "dead-1:$WG_TMP/projects/vanished:misc"
  wg_snapshot_from_last_boot

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [ "$(launch_count)" -eq 0 ]
}

@test "a crashed session is put back on the workspace it died on" {
  local gone="$WG_TMP/projects/shop-web"
  mkdir -p "$gone"
  wg_write_crashed "$WG_BOOT_BEFORE" "dead-1:$gone:misc"
  wg_snapshot_from_last_boot
  wg_fake_terminal 2001 2002 "$gone" "dead-1"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [ "$output" = "movetoworkspacesilent name:misc,address:0xbbb1" ]
}

@test "a dry run says which crashed sessions it would open, and opens none" {
  local gone="$WG_TMP/projects/shop-web"
  mkdir -p "$gone"
  wg_write_crashed "$WG_BOOT_BEFORE" "dead-1:$gone:misc"
  wg_snapshot_from_last_boot

  run "$WG_ROOT/bin/wingroup-restore" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"crashed $gone  dead-1"* ]]
  [ "$(launch_count)" -eq 0 ]
  run bash -c "jq '.crashed | length' '$WG_STATE_DIR/crashed.json'"
  [ "$output" -eq 1 ]
}

# A terminal the restore opens must not keep a copy of the restore alive.
#
# Every launch is backgrounded, and backgrounding a shell function forks a
# subshell to run it. When the function's last act is the launch, bash execs it
# and nothing is left; when anything follows -- a `return` did -- the subshell
# waits on the terminal for as long as the terminal lives. After one real login
# there were twenty bash processes named wingroup-restore, each the parent of
# one terminal, long after the restore itself had finished.
#
# Run the way login runs it: with no Claude variables in the environment. With
# them present the old code took its other branch, which bash happened to exec,
# and a test run from inside a Claude session passed on the broken code for
# exactly that reason.
wg_restore_as_at_login() {
  local -a strip=()
  local name
  while IFS= read -r name; do
    [[ -n $name ]] && strip+=("-u$name")
  done < <(env | sed -E 's/=.*//' | grep -E '^(CLAUDE|ANTHROPIC)')
  env ${strip[@]+"${strip[@]}"} "$WG_ROOT/bin/wingroup-restore"
}

@test "a restored terminal does not leave a copy of the restore running" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop"
  export WG_LAUNCH_CMD="$WG_ROOT/test/bin/launch-alive-stub" WG_LAUNCH_ALIVE_FOR=5

  run wg_restore_as_at_login
  [ "$status" -eq 0 ]
  wait_until launched_at_least 1
  sleep 0.5
  # The stand-in terminal is still up -- it lives five seconds -- and the
  # restore has returned. Anything still named wingroup-restore is a parked copy.
  run pgrep -f "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -ne 0 ]
}

# The ordering is the whole point, so the order of the dispatches is what is
# asserted. tidy files this window by its project, which the shop group owns;
# the record says the user had parked it on misc. Placing before tidy would
# have tidy quietly undo it, and the user would lose the arrangement again.
@test "the placement happens after tidy, so it wins over filing by project" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop:misc"
  wg_snapshot_from_last_boot "abc-123:$shop:misc"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:1"
  export WG_PROJECTS_DIR="$WG_TMP/projects"
  wg_stub_own_cwd
  wg_window_cwd_is 2001 "$shop"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "movetoworkspacesilent name:shop,address:0xbbb1" ]
  [ "${lines[1]}" = "movetoworkspacesilent name:misc,address:0xbbb1" ]
}

@test "a dry run says what it would put back and moves nothing" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop:misc"
  wg_snapshot_from_last_boot "abc-123:$shop:misc"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"place  $shop  misc"* ]]
  [ ! -s "$WG_DISPATCH_LOG" ]
  [ ! -s "$WG_LAUNCH_LOG" ]
}

# Everything else on the desktop: a window the user opened by hand, a browser,
# a session the snapshot never knew about. The restore has no claim on any of
# them, and moving one would be the bug this pass exists to fix, committed from
# the other side.
@test "a window that matches no recorded session is left alone" {
  local shop="$WG_TMP/projects/shop-web" other="$WG_TMP/projects/site-platform"
  wg_make_dirs "abc-123:$shop:misc"
  wg_snapshot_from_last_boot "abc-123:$shop:misc"
  wg_fake_terminal 2001 2002 "$other" "zzz-999"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  [[ "$output" != *place* ]]
  [ ! -s "$WG_DISPATCH_LOG" ]
}

# A scratchpad is not an arrangement.
#
# Hyprland reports those workspaces as "special:<name>", and Omarchy ships
# special:magic as the default scratchpad. "movetoworkspacesilent
# name:special:magic" does not send a window to the scratchpad -- it creates an
# ordinary workspace whose name happens to be "special:magic" and leaves the
# terminal somewhere reachable only by typing that. So a session recorded on one
# is left to the daemon to file by project instead.
@test "a session recorded on the scratchpad is not placed there" {
  local shop="$WG_TMP/projects/shop-web"
  wg_make_dirs "abc-123:$shop"
  wg_snapshot_from_last_boot "abc-123:$shop:special:magic"
  wg_fake_terminal 2001 2002 "$shop" "abc-123"
  wg_write_clients "0xbbb1:2001:1"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run bash -c "grep -c 'special' '$WG_DISPATCH_LOG' || true"
  [ "$output" -eq 0 ]
}

# --- rebuilding the arrangement itself ----------------------------------------
#
# Swapping tiles can only put the right sessions into the tiles that exist. When
# the tree Hyprland built differs from the one the record describes -- which it
# usually does, because the tree follows the order the windows arrived in --
# there is no set of swaps that produces the recorded arrangement, and the size
# pass then pushes against a shape that cannot hold it. One real restore ended
# with two windows six and ten pixels wide that way.
#
# So the arrangement is rebuilt: the group's windows are parked on a holding
# workspace and moved back one at a time, each against the window whose tile it
# has to share, with the split direction preselected. Verified against Hyprland
# 0.56.2 -- a window moved in from elsewhere obeys preselect exactly as a newly
# opened one does, which is what lets the restore keep launching in one burst.

@test "a group whose tree differs from the record is rebuilt" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform" c="$WG_TMP/projects/fleet-hub"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b" "ccc-3:$c"
  # Recorded: A down the left, B and C stacked on the right.
  wg_snapshot_from_last_boot \
    "aaa-1:$a:misc:0:0:eDP-1:800:900:1600:900" \
    "bbb-2:$b:misc:800:0:eDP-1:800:450:1600:900" \
    "ccc-3:$c:misc:800:450:eDP-1:800:450:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_fake_terminal 2005 2006 "$c" "ccc-3"
  # What Hyprland built instead: A and B stacked on the left, C down the right.
  wg_write_clients "0xaaa1:2001:misc:0:0:800:450" \
                   "0xbbb1:2003:misc:0:450:800:450" \
                   "0xccc1:2005:misc:800:0:800:900"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run dispatches
  [[ "$output" == *"movetoworkspacesilent name:wingroup-rebuild,address:0xaaa1"* ]]
  [[ "$output" == *"movetoworkspacesilent name:wingroup-rebuild,address:0xbbb1"* ]]
  [[ "$output" == *"movetoworkspacesilent name:wingroup-rebuild,address:0xccc1"* ]]
  # A goes back on its own, B to its right, C below B.
  run bash -c "grep -A 6 'name:misc,address:0xaaa1' '$WG_DISPATCH_LOG' | tr '\n' '|'"
  [ "$output" = "movetoworkspacesilent name:misc,address:0xaaa1|focuswindow address:0xaaa1|layoutmsg preselect r|movetoworkspacesilent name:misc,address:0xbbb1|focuswindow address:0xbbb1|layoutmsg preselect d|movetoworkspacesilent name:misc,address:0xccc1|" ]
}

@test "a group already arranged as the record has it is left alone" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot \
    "aaa-1:$a:misc:0:0:eDP-1:800:900:1600:900" \
    "bbb-2:$b:misc:800:0:eDP-1:800:900:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xaaa1:2001:misc:0:0:800:900" "0xbbb1:2003:misc:800:0:800:900"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run bash -c "grep -c 'wingroup-rebuild' '$WG_DISPATCH_LOG' || true"
  [ "$output" -eq 0 ]
}

# A window the record knows nothing about -- one the user opened by hand -- has
# no place in the plan, and rebuilding around it would tile it somewhere it
# never was. Rebuilding is for a workspace the record fully describes.
@test "a group holding a window the record does not know is not rebuilt" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot \
    "aaa-1:$a:misc:0:0:eDP-1:800:900:1600:900" \
    "bbb-2:$b:misc:800:0:eDP-1:800:450:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xaaa1:2001:misc:0:450:800:450" \
                   "0xbbb1:2003:misc:0:0:800:450" \
                   "0xddd1:9999:misc:800:0:800:900"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run bash -c "grep -c 'wingroup-rebuild' '$WG_DISPATCH_LOG' || true"
  [ "$output" -eq 0 ]
}

# The pinwheel: rectangles no sequence of splits can produce. The record is
# damaged or stale, and the group is left as it is rather than rearranged into
# something nobody asked for.
@test "an arrangement no tree can build leaves the group alone" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  local c="$WG_TMP/projects/fleet-hub" d="$WG_TMP/projects/ops-tools"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b" "ccc-3:$c" "ddd-4:$d"
  wg_snapshot_from_last_boot \
    "aaa-1:$a:misc:0:0:eDP-1:200:100:300:200" \
    "bbb-2:$b:misc:200:0:eDP-1:100:200:300:200" \
    "ccc-3:$c:misc:100:100:eDP-1:200:100:300:200" \
    "ddd-4:$d:misc:0:100:eDP-1:100:100:300:200"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_fake_terminal 2005 2006 "$c" "ccc-3"
  wg_fake_terminal 2007 2008 "$d" "ddd-4"
  wg_write_clients "0xaaa1:2001:misc:0:0:150:200" "0xbbb1:2003:misc:150:0:150:200" \
                   "0xccc1:2005:misc:0:0:150:100" "0xddd1:2007:misc:150:100:150:100"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  run bash -c "grep -c 'wingroup-rebuild' '$WG_DISPATCH_LOG' || true"
  [ "$output" -eq 0 ]
}

@test "the window that had focus has it again once the rebuild is done" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot \
    "aaa-1:$a:misc:0:0:eDP-1:800:900:1600:900" \
    "bbb-2:$b:misc:800:0:eDP-1:800:900:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  # Stacked rather than side by side, so a rebuild is needed.
  wg_write_clients "0xaaa1:2001:misc:0:0:800:450" "0xbbb1:2003:misc:0:450:800:450"

  run "$WG_ROOT/bin/wingroup-restore"
  [ "$status" -eq 0 ]
  # The line straight after the last window is put back, rather than the last
  # line of the run: the size pass goes on dispatching after this one is done.
  run bash -c "awk '/movetoworkspacesilent name:misc/ {n = NR} {l[NR] = \$0} END {print l[n + 1]}' '$WG_DISPATCH_LOG'"
  [ "$output" = "focuswindow address:0xaaa1" ]
}

@test "a dry run says which group it would rebuild and moves nothing" {
  local a="$WG_TMP/projects/shop-web" b="$WG_TMP/projects/site-platform"
  wg_make_dirs "aaa-1:$a" "bbb-2:$b"
  wg_snapshot_from_last_boot \
    "aaa-1:$a:misc:0:0:eDP-1:800:900:1600:900" \
    "bbb-2:$b:misc:800:0:eDP-1:800:900:1600:900"
  wg_fake_terminal 2001 2002 "$a" "aaa-1"
  wg_fake_terminal 2003 2004 "$b" "bbb-2"
  wg_write_clients "0xaaa1:2001:misc:0:0:800:450" "0xbbb1:2003:misc:0:450:800:450"

  run "$WG_ROOT/bin/wingroup-restore" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *rebuild*misc* ]]
  [ ! -s "$WG_DISPATCH_LOG" ]
}
