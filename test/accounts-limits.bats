#!/usr/bin/env bats

# The Codex and OpenCode Go blocks of the Claude accounts panel: what the reader
# script prints for them, run as the panel runs it, against fixture homes.

load helper

setup() {
  wg_setup_tmp
  command -v python3 >/dev/null || skip "python3 is not installed"
  READER="$WG_ROOT/shell/wingroup.accounts/other-limits"
  export WG_CODEX_HOME="$WG_TMP/codex" WG_MODEL_RUNS="$WG_TMP/model-runs.jsonl"
  mkdir -p "$WG_CODEX_HOME/sessions/2026/12/18"
}

teardown() { wg_teardown_tmp; }

reading() { "$READER" | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

rollout() {
  printf '%s\n' "$1" >"$WG_CODEX_HOME/sessions/2026/12/18/rollout-2026-12-18T10-00-00-x.jsonl"
}

@test "Codex without a login says it is not signed in" {
  run reading 'd["codex"]["state"]'
  [ "$status" -eq 0 ]
  [ "$output" = "signed-out" ]
}

@test "Codex signed in with no reading yet says so" {
  echo '{}' >"$WG_CODEX_HOME/auth.json"
  run reading 'd["codex"]["state"]'
  [ "$output" = "no-reading" ]
}

@test "Codex reports the newest window with its percent and reset" {
  echo '{}' >"$WG_CODEX_HOME/auth.json"
  rollout '{"timestamp":"2026-12-18T10:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":12.5,"window_minutes":10080,"resets_at":4102444800},"secondary":null}}}'
  run reading 'd["codex"]["state"], d["codex"]["windows"][0]["label"], d["codex"]["windows"][0]["percent"], d["codex"]["windows"][0]["resetsAt"]'
  [ "$output" = "ok Weekly 12.5 2100-01-01T00:00:00Z" ]
}

@test "Codex names a five-hour window as such" {
  echo '{}' >"$WG_CODEX_HOME/auth.json"
  rollout '{"timestamp":"2026-12-18T10:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":3,"window_minutes":300,"resets_at":4102444800},"secondary":{"used_percent":40,"window_minutes":10080,"resets_at":4102444800}}}}'
  run reading '[w["label"] for w in d["codex"]["windows"]]'
  [ "$output" = "['5-hour', 'Weekly']" ]
}

@test "OpenCode Go counts the runs of the last 24 hours and the limit hit" {
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  {
    echo '{"at":"2020-01-01T00:00:00Z","model":"opencode-go/x","result":"limit"}'
    echo "{\"at\":\"$now\",\"model\":\"opencode-go/x\",\"result\":\"ok\"}"
    echo "{\"at\":\"$now\",\"model\":\"opencode-go/x\",\"result\":\"limit\"}"
    echo "{\"at\":\"$now\",\"model\":\"sonnet\",\"result\":\"ok\"}"
  } >"$WG_MODEL_RUNS"
  run reading 'd["go"]["runs"], d["go"]["lastLimitHit"] is not None'
  [ "$output" = "2 True" ]
}

@test "OpenCode Go with no limit hit has no hit time" {
  : >"$WG_MODEL_RUNS"
  run reading 'd["go"]["runs"], d["go"]["lastLimitHit"]'
  [ "$output" = "0 None" ]
}
