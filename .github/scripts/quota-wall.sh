#!/usr/bin/env bash
# R3075（运营者：「现在全部都是429，检查换出口和换会话的协同」）：
# 识别**账号级额度墙**，停止「换出口 → 换会话 → 再 429」的接力风暴。
#
# 背景：429 通常按「会话 + 出口 IP」计费，所以第一次 429 换 IP、同一会话第二次
# 429 才换会话是正确策略。但当免费额度在**账号级**耗尽时，provider 会对每个
# 新出口、每个新会话都返回同一个 reset_at（实测 2026-11-29 06:19–06:28Z：
# 8 个 relay 出口 + 6 个 successor 会话，retry_after 全部 ≈63200s，reset 全部
# 指向 2026-11-30 08:00 CST）。此时继续轮换只会：
#   * 把所有 relay 一次性拉黑到 reset；
#   * 每分钟新建一个 successor，每个首回合立即 429；
#   * 把「有 1 个健康回合」误当成恢复，永远触发不了 3 连败暂停。
#
# 判定口径（必须同时满足）：
#   1) 最近 WINDOW 秒内至少 MIN_SESSIONS 个不同会话、MIN_EGRESS 个不同出口
#      有未恢复的 429（healthyAt >= last429At 的会话已恢复，不算）；
#   2) 这些 429 属于同一个 reset 窗口（每个会话记录 resetAt；旧证据没有该字段
#      时退回 provider.resetAt / 最近时间窗口）；
#   3) reset 距离现在至少 MIN_RESET 秒（短 retry_after 的普通限流不按墙处理）。
#
# 默认 2 个会话 + 2 个出口 + reset >= 30 分钟。单会话第二次 429、双出口切换等
# 正常恢复路径不会触发；而跨 run 的 successor 链在第二个会话就能被拦住。
# WINDOW 默认 2 小时而不是 30 分钟：额度墙的 reset 往往在十几小时后，证据在
# 暂停期间会自然变旧；只按 30 分钟会让下一次手动/自动 run 忘记墙、重新轮换。
# 恢复过的会话（healthyAt）与已过期的 reset 都会被排除，所以放宽窗口不会把
# 普通限流误判成墙。
#
# Usage: quota-wall.sh
# Env:
#   GITHUB_RUN_ID                 仅用于日志/兼容；证据按 reset 窗口聚合，跨 run 生效
#   QUOTA_429_EVIDENCE_PATH       default $HOME/.config/opencode/quota-429-evidence.json
#   QUOTA_WALL_MIN_SESSIONS       default 2
#   QUOTA_WALL_MIN_EGRESS         default 2
#   QUOTA_WALL_WINDOW_SECONDS     default 7200
#   QUOTA_WALL_MIN_RESET_SECONDS  default 1800
#   QUOTA_WALL_RESET_TOLERANCE_SECONDS default 120
#   QUOTA_WALL_FALLBACK_SECONDS   default 21600（证据里完全没有 reset 时）
#
# Output (one line, stable for grep/sed):
#   wall=0 sessions=N egress=N until=0
#   wall=1 sessions=N egress=N until=EPOCH reset_at=...
set -u

CFG="${HOME:-/root}/.config/opencode"
EVID="${QUOTA_429_EVIDENCE_PATH:-$CFG/quota-429-evidence.json}"
RUN="${GITHUB_RUN_ID:-}"
NOW=$(date +%s)

num_or() {
  case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac
}
MIN_SESSIONS=$(num_or "${QUOTA_WALL_MIN_SESSIONS:-}" 2)
MIN_EGRESS=$(num_or "${QUOTA_WALL_MIN_EGRESS:-}" 2)
WINDOW=$(num_or "${QUOTA_WALL_WINDOW_SECONDS:-}" 7200)
MIN_RESET=$(num_or "${QUOTA_WALL_MIN_RESET_SECONDS:-}" 1800)
TOLERANCE=$(num_or "${QUOTA_WALL_RESET_TOLERANCE_SECONDS:-}" 120)
FALLBACK=$(num_or "${QUOTA_WALL_FALLBACK_SECONDS:-}" 21600)
[ "$MIN_SESSIONS" -gt 0 ] || MIN_SESSIONS=2
[ "$MIN_EGRESS" -gt 0 ] || MIN_EGRESS=2
[ "$WINDOW" -gt 0 ] || WINDOW=7200
[ "$MIN_RESET" -gt 0 ] || MIN_RESET=1800
[ "$TOLERANCE" -gt 0 ] || TOLERANCE=120
[ "$FALLBACK" -gt 0 ] || FALLBACK=21600

if ! command -v jq >/dev/null 2>&1 || [ ! -s "$EVID" ]; then
  printf 'wall=0 sessions=0 egress=0 until=0\n'
  exit 0
fi

# 只统计 last429At 落在最近 WINDOW 秒内、且没有被健康回合恢复的条目。
# 出口优先用 egress_ip（同一个 relay 入口可能轮换到不同出口；不同 relay 入口
# 也可能共享出口），缺失时退回 upstream。空值不参与出口计数，避免把「未知出口」
# 误当成多个出口。
OUT=$(jq -r \
  --arg run "$RUN" \
  --argjson now "$NOW" \
  --argjson window "$WINDOW" \
  --argjson min_sessions "$MIN_SESSIONS" \
  --argjson min_egress "$MIN_EGRESS" \
  --argjson min_reset "$MIN_RESET" \
  --argjson tolerance "$TOLERANCE" \
  --argjson fallback "$FALLBACK" '
  def num: if type == "number" and . > 0 then . else 0 end;
  def egress:
    (.egress_ip // "" | tostring) as $ip
    | if ($ip != "" and $ip != "?" and $ip != "unknown") then $ip
      else (.upstream // "" | tostring)
      end;
  [ (.sessions // {}) | to_entries[]
    | (.value // {}) as $v
    | ($v.last429At // 0 | num) as $last
    | select($last > 0)
    | select((($now * 1000) - $last) <= ($window * 1000))
    | ($v.healthyAt // 0 | num) as $healthy
    | select($healthy < $last)
    | {
        sid: .key,
        egress: ($v | egress),
        last: $last,
        reset: ((($v.resetAt // 0) | num) / 1000 | floor)
      }
  ] as $all
  | ((.provider.resetAt // 0 | num) / 1000 | floor) as $provider_reset
  | ([ $all[] | select(.reset > $now) | .reset ] | max // 0) as $max_session_reset
  | (if $provider_reset > $now then $provider_reset
     elif $max_session_reset > $now then $max_session_reset
     else 0 end) as $until0
  | (if $until0 > $now then $until0 else ($now + $fallback) end) as $until
  | (($provider_reset > 0) or ([ $all[] | select(.reset > 0) ] | length > 0)) as $had_reset
  | ($had_reset and $until0 <= $now) as $expired
  | [ $all[]
      | select(
          if .reset > 0 and $until0 > $now then
            (if .reset > $until0 then .reset - $until0 else $until0 - .reset end) <= $tolerance
          else true
          end
        )
    ] as $rows
  | ($rows | map(.sid) | unique | length) as $sessions
  | ($rows | map(select(.egress != "")) | map(.egress) | unique | length) as $egress
  | if (($expired | not) and $sessions >= $min_sessions and $egress >= $min_egress
        and ($until0 <= 0 or ($until - $now) >= $min_reset))
    then "wall=1 sessions=\($sessions) egress=\($egress) until=\($until)"
    else "wall=0 sessions=\($sessions) egress=\($egress) until=0"
    end
' "$EVID" 2>/dev/null || true)

[ -n "$OUT" ] || OUT='wall=0 sessions=0 egress=0 until=0'

# 人类可读的 reset 只用于日志/卡片；机器仍只依赖 until=。
UNTIL=$(printf '%s\n' "$OUT" | sed -n 's/.*until=\([0-9][0-9]*\).*/\1/p' | head -1)
if [ -n "$UNTIL" ] && [ "$UNTIL" -gt 0 ] 2>/dev/null; then
  RESET_AT=$(TZ="${TG_TZ:-Asia/Shanghai}" date -d "@$UNTIL" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || true)
  [ -n "$RESET_AT" ] && OUT="$OUT reset_at=$RESET_AT"
fi

printf '%s\n' "$OUT"
