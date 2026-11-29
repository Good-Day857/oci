#!/usr/bin/env bash
# R3075（运营者：「现在全部都是429，检查换出口和换会话的协同」）：
# 账号级额度墙判据回归。锁死：
#   1) 单会话/单出口、同出口、已恢复、不同 reset 窗口、已过期都不算墙；
#   2) 两个不同会话 + 两个不同出口 + 同一个很远的 reset 才算墙；
#   3) 旧证据没有每会话 resetAt 时，退回 provider.resetAt / 最近窗口；
#   4) 墙一旦成立，run-opencode / egress-watch / 写入器 / workflow / watchdog
#      都必须接入，避免只修一处又继续换出口/换会话。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$HERE/quota-wall.sh"
WF="$ROOT/.github/workflows/iterate.yml"
WD="$ROOT/.github/workflows/watchdog.yml"
RUN="$HERE/run-opencode.sh"
WATCH="$HERE/egress-watch.sh"
WRITE="$HERE/write-rollover-requests.sh"
fail=0
ck() { if [ "$2" = 1 ]; then echo "PASS  $1"; else echo "FAIL  $1${3:+  $3}"; fail=1; fi; }

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP  quota-wall (jq not installed)"
  echo "quota-wall: SKIP"
  exit 0
fi
[ -x "$SCRIPT" ] || chmod +x "$SCRIPT" 2>/dev/null || true

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CFG="$TMP/home/.config/opencode"
EVID="$CFG/quota-429-evidence.json"
mkdir -p "$CFG"
NOW=$(date +%s)
RESET=$((NOW + 3600))

mk_evidence() {
  # $1 = JSON body for sessions, $2 = provider reset (0 = omit provider)
  local sessions="$1" reset="${2:-0}"
  if [ "$reset" -gt 0 ] 2>/dev/null; then
    jq -n --argjson now "$((NOW * 1000))" --argjson reset "$((reset * 1000))" --argjson sessions "$sessions" \
      '{updatedAt:$now,run:"r1",sessions:$sessions,provider:{retryAfterSec:3600,resetAt:$reset,sessionID:"ses_a",at:$now,run:"r1",updatedAt:$now}}' > "$EVID"
  else
    jq -n --argjson now "$((NOW * 1000))" --argjson sessions "$sessions" \
      '{updatedAt:$now,run:"r1",sessions:$sessions}' > "$EVID"
  fi
}
rec() {
  # $1 sid, $2 egress, $3 resetAt ms (0 = omit), $4 healthyAt ms (0 = omit)
  local sid="$1" eg="$2" reset="${3:-0}" healthy="${4:-0}"
  jq -cn --arg sid "$sid" --arg eg "$eg" --argjson last "$((NOW * 1000))" \
    --argjson reset "$reset" --argjson healthy "$healthy" \
    '{sid:$sid, rec:({first429At:$last,last429At:$last,streak:1,egress_ip:$eg,upstream:("relay:"+$eg),run:"r1",updatedAt:$last}
      + (if $reset > 0 then {resetAt:$reset} else {} end)
      + (if $healthy > 0 then {healthyAt:$healthy} else {} end))} | {(.sid): .rec}' \
    | jq -s 'add'
}
run_wall() { HOME="$TMP/home" bash "$SCRIPT" 2>/dev/null || true; }

: > "$EVID"
OUT=$(run_wall)
ck "无证据 => 不判墙" "$(printf '%s' "$OUT" | grep -qx 'wall=0 sessions=0 egress=0 until=0' && echo 1 || echo 0)" "$OUT"

mk_evidence "$(jq -s 'add' <(rec ses_a 1.1.1.1 $((RESET * 1000))) <(rec ses_b 2.2.2.2 $((RESET * 1000))))" "$RESET"
OUT=$(run_wall)
ck "两会话两出口同一 reset => 判墙" \
  "$(printf '%s' "$OUT" | grep -q '^wall=1 sessions=2 egress=2 until='"$RESET"' ' && echo 1 || echo 0)" "$OUT"

mk_evidence "$(jq -s 'add' <(rec ses_a 1.1.1.1 $((RESET * 1000))) <(rec ses_b 1.1.1.1 $((RESET * 1000))))" "$RESET"
OUT=$(run_wall)
ck "两会话同出口 => 不判墙（正常换出口仍有效）" \
  "$(printf '%s' "$OUT" | grep -qx 'wall=0 sessions=2 egress=1 until=0' && echo 1 || echo 0)" "$OUT"

mk_evidence "$(jq -s 'add' <(rec ses_a 1.1.1.1 $((RESET * 1000)) $((NOW * 1000 + 1))) <(rec ses_b 2.2.2.2 $((RESET * 1000))))" "$RESET"
OUT=$(run_wall)
ck "429 后已有健康回合的会话不算墙" \
  "$(printf '%s' "$OUT" | grep -qx 'wall=0 sessions=1 egress=1 until=0' && echo 1 || echo 0)" "$OUT"

mk_evidence "$(jq -s 'add' <(rec ses_a 1.1.1.1 $(((NOW + 60) * 1000))) <(rec ses_b 2.2.2.2 $(((NOW + 7200) * 1000))))" $((NOW + 7200))
OUT=$(run_wall)
ck "不同 reset 窗口不聚合" "$(printf '%s' "$OUT" | grep -qx 'wall=0 sessions=1 egress=1 until=0' && echo 1 || echo 0)" "$OUT"

mk_evidence "$(jq -s 'add' <(rec ses_a 1.1.1.1 $(((NOW - 1) * 1000))) <(rec ses_b 2.2.2.2 $(((NOW - 1) * 1000))))" $((NOW - 1))
OUT=$(run_wall)
ck "reset 已过期 => 不判墙" "$(printf '%s' "$OUT" | grep -qx 'wall=0 sessions=2 egress=2 until=0' && echo 1 || echo 0)" "$OUT"

mk_evidence "$(jq -s 'add' <(rec ses_a 1.1.1.1 0) <(rec ses_b 2.2.2.2 0))" 0
OUT=$(run_wall)
ck "旧证据没有 resetAt/provider => 按 6h 兜底判墙" \
  "$(printf '%s' "$OUT" | grep -q '^wall=1 sessions=2 egress=2 until=[0-9][0-9]*' && echo 1 || echo 0)" "$OUT"

# ── 接线门禁 ────────────────────────────────────────────────────────────
grep -qF 'quota-wall.sh' "$RUN"
ck "run-opencode 在热切换前调用 quota-wall" "$(grep -qF 'quota-wall.sh' "$RUN" && echo 1 || echo 0)"
grep -qF 'quota-wall.sh' "$WATCH"
ck "egress-watch 在拉黑出口前调用 quota-wall" "$(grep -qF 'quota-wall.sh' "$WATCH" && echo 1 || echo 0)"
grep -qF 'quota-wall.sh' "$WRITE"
ck "write-rollover-requests 在写请求前调用 quota-wall" "$(grep -qF 'quota-wall.sh' "$WRITE" && echo 1 || echo 0)"
grep -qF 'quota-wall.sh' "$WF"
ck "iterate failure_guard 独立复核额度墙" "$(grep -qF 'quota-wall.sh' "$WF" && echo 1 || echo 0)"
grep -qF 'CI_QUOTA_WALL_UNTIL' "$WF"
ck "iterate 把 reset 持久化给 watchdog" "$(grep -qF 'CI_QUOTA_WALL_UNTIL' "$WF" && echo 1 || echo 0)"
grep -qF 'CI_QUOTA_WALL_UNTIL' "$WD"
ck "watchdog 到 reset 自动恢复" "$(grep -qF 'CI_QUOTA_WALL_UNTIL' "$WD" && echo 1 || echo 0)"
grep -qF 'resumed_from_wall' "$WD"
ck "watchdog 额度墙恢复不被 cancelled 误判" "$(grep -qF 'resumed_from_wall' "$WD" && echo 1 || echo 0)"
grep -qF 'quota-wall.test.sh' "$WF"
ck "本门禁已接入 self-test" "$(grep -qF 'quota-wall.test.sh' "$WF" && echo 1 || echo 0)"

if [ "$fail" = 0 ]; then echo "quota-wall: PASS"; else echo "quota-wall: FAIL"; fi
exit "$fail"
