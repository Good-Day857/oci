#!/usr/bin/env bash
# R2939：bot 不指定会话（sessionMode=unbound）必须在宿主启动层也生效。
# 桥侧已把路由/循环/resume 全部短路；若启动脚本仍从历史 front 推导 --session 或
# 把它 arm 进 RESUME_ONCE_SIDS，宿主会打开一个 Bot 声称「没有指定」的会话，
# 造成日志与界面口径漂移。这里用静态判据锁住两处闸门（纯离线，不联网）。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run-opencode.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

grep -qF '.sessionMode // empty' "$SCRIPT"
ck "启动脚本读取 sessionMode 模式位" $?

grep -qF '[ "$UNBOUND" = "unbound" ]' "$SCRIPT"
ck "unbound 时不从 front 推导 --session" $?

grep -qF 'SID=""' "$SCRIPT"
ck "unbound 时清空 RESUME_SID 来源" $?

grep -qF '[ "$mode" = "unbound" ] && return 0' "$SCRIPT"
ck "resume_front_of 跳过 unbound 状态文件" $?

MODE_LINE=$(grep -nF '[ "$UNBOUND" = "unbound" ]' "$SCRIPT" | head -1 | cut -d: -f1)
SID_LINE=$(grep -nF 'SID=$(jq -r' "$SCRIPT" | head -1 | cut -d: -f1)
[ -n "$MODE_LINE" ] && [ -n "$SID_LINE" ] && [ "$MODE_LINE" -lt "$SID_LINE" ]
ck "模式闸在 front 读取之前（gate=$MODE_LINE read=$SID_LINE）" $?

if [ "$fail" -eq 0 ]; then
  echo "unbound-startup: PASS ($total checks)"
else
  echo "unbound-startup: FAIL"
fi
exit "$fail"
