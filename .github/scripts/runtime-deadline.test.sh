#!/usr/bin/env bash
# R2940：CI job 的 6h 硬上限不得触发；显式时长限制仍允许热切换。
# 旧实现把 BUDGET 当每次 attempt 的 timeout，热切换 exec 后重新计时，长轮次会
# 一路顶到 workflow 的 timeout-minutes: 360。这里锁死整轮唯一绝对截止时间、
# 剩余时间 timeout、热切换时间闸，以及预算不再硬关热切换。纯离线，不联网。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run-opencode.sh"
WF="$HERE/../workflows/iterate.yml"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

grep -qF 'timeout-minutes: 360' "$WF"
ck "workflow 仍有 6h job 硬上限（不允许被触发）" $?
grep -qF 'CI_JOB_HARD_CAP_SECONDS=21600' "$SCRIPT"
ck "脚本用与 workflow 对齐的内部硬上限" $?
grep -qF 'RUN_OPENCODE_EXIT_MARGIN="${RUN_OPENCODE_EXIT_MARGIN:-600}"' "$SCRIPT"
ck "内部截止时间给收尾阶段留 10 分钟" $?
grep -qF 'RUN_OPENCODE_DEADLINE=$(( $(date +%s) + _deadline_window ))' "$SCRIPT"
ck "首次进入只计算一次绝对截止时间" $?
grep -qF 'export RUN_OPENCODE_DEADLINE' "$SCRIPT"
ck "绝对截止时间跨热切换 exec 延续" $?
grep -qF 'remaining_seconds()' "$SCRIPT"
ck "剩余时间只有一处口径" $?
grep -qF 'RUN_REMAIN=$(remaining_seconds)' "$SCRIPT"
ck "每次 opencode 前重算剩余时间" $?
grep -qF 'timeout --signal=TERM --kill-after=30s "$RUN_REMAIN"' "$SCRIPT"
ck "opencode timeout 用剩余时间而不是整段预算" $?
if grep -qF -- '--kill-after=30s "$BUDGET"' "$SCRIPT"; then
  ck "不再按 attempt 重置预算 timeout" 1
else
  ck "不再按 attempt 重置预算 timeout" 0
fi
grep -qF 'HOT_SWITCH_GATE_MARGIN="${RUN_OPENCODE_HOT_SWITCH_MARGIN:-240}"' "$SCRIPT"
ck "热切换时间闸独立于预算且可配置" $?
grep -qF 'HOT_SWITCH_REMAIN=$(remaining_seconds)' "$SCRIPT"
ck "热切换决策现读剩余时间" $?
grep -qF '[ "$HOT_SWITCH_TIME_OK" = "1" ]' "$SCRIPT"
ck "剩余时间不足时热切换回落 relay" $?
if grep -qF 'BUDGET:-0}" -gt 0' "$SCRIPT"; then
  ck "显式预算不再硬关热切换" 1
else
  ck "显式预算不再硬关热切换" 0
fi
grep -qF 'if [ "${CI_RECOVERY:-0}" = "1" ]; then HOT_SWITCH_HARD_OFF=1; fi' "$SCRIPT"
ck "干净恢复仍硬关热切换" $?
grep -qF 'echo "budget_timeout=true" >> "$GITHUB_OUTPUT"' "$SCRIPT"
ck "绝对预算到期仍按正常轮次收尾（budget_timeout）" $?
grep -qF 'exec bash "${BASH_SOURCE[0]}" "$@"' "$SCRIPT"
ck "热切换仍是同 run 内进程重启" $?

# 行为级：从现役脚本抽取同一份实现，验证截止时间计算与 HOT_SWITCH_GATE_MARGIN。
extract_deadline() { sed -n '/^CI_JOB_HARD_CAP_SECONDS=21600/,/^say "run deadline/p' "$SCRIPT" | sed '$d'; }
extract_remaining() { sed -n '/^remaining_seconds()/,/^}/p' "$SCRIPT"; }
extract_gate() { sed -n '/^HOT_SWITCH_TIMEOUT=/,/^export HOT_SWITCH_GATE_MARGIN/p' "$SCRIPT"; }

BUDGET_DEADLINE=$(
  unset RUN_OPENCODE_DEADLINE RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV
  BUDGET=1800
  eval "$(extract_deadline)"
  printf '%s' "$RUN_OPENCODE_DEADLINE"
)
NOW=$(date +%s)
[ "$BUDGET_DEADLINE" -ge "$((NOW + 1798))" ] && [ "$BUDGET_DEADLINE" -le "$((NOW + 1801))" ]
ck "显式预算 1800s → 绝对截止时间 now+1800（不是 per-attempt）" $?

DEFAULT_DEADLINE=$(
  unset RUN_OPENCODE_DEADLINE RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV
  BUDGET=0
  eval "$(extract_deadline)"
  printf '%s' "$RUN_OPENCODE_DEADLINE"
)
[ "$DEFAULT_DEADLINE" -ge "$((NOW + 20998))" ] && [ "$DEFAULT_DEADLINE" -le "$((NOW + 21001))" ]
ck "无显式预算 → now+21000s，早于 6h 硬上限 600s" $?

eval "$(extract_remaining)"
RUN_OPENCODE_DEADLINE=$(( $(date +%s) - 1 ))
[ "$(remaining_seconds)" = "0" ]
ck "截止时间已过 → 剩余 0，不再启动 opencode" $?
RUN_OPENCODE_DEADLINE=$(( $(date +%s) + 300 ))
REM=$(remaining_seconds)
[ "$REM" -le 300 ] && [ "$REM" -gt 290 ]
ck "剩余时间按当前时刻计算（不缓存、不重置）" $?

(
  unset EGRESS_HOT_SWITCH_TIMEOUT RUN_OPENCODE_HOT_SWITCH_MARGIN
  eval "$(extract_gate)"
  [ "$HOT_SWITCH_GATE_MARGIN" -gt "$HOT_SWITCH_TIMEOUT" ] || exit 1
)
ck "热切换闸值大于轮换超时（换完还有时间跑）" $?

if [ "$fail" -eq 0 ]; then
  echo "runtime-deadline: PASS ($total checks)"
else
  echo "runtime-deadline: FAIL"
fi
exit "$fail"
