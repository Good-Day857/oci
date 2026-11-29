# R3052（D5）：取消回执只认**本桥派发**的继任 run。
#
# iterate.yml 曾在取消分支把「除 self 外任一 queued/in_progress run」当作
# successor；间隔调度排在前面的无关 run、或运营者手动派发的无关 run 都会被
# 误认，于是 CI_LOOP_PAUSED 不置位、运营者「取消即停」被吃掉。
#
# 判据（三者同时成立才输出 run id，否则空串 → fail closed 暂停）：
#   1. 状态仍在飞行（与 watchdog.yml 的 in-flight 口径一致）；
#   2. event == workflow_dispatch（schedule 触发的 run 永远不算继任）；
#   3. run-name 里带独立的 recovery_run=<当前 GITHUB_RUN_ID> token —— 只有
#      requestCiRestart / clean-room recovery 会用这个 input 派发，天然排除无关
#      manual run。R3071：必须按空白 token 边界匹配，子串 contains 会把
#      recovery_run=1010 / recovery_run=101-extra 误认成 101 的继任。
# run-name 由 iterate.yml 顶层固化，见 workflow 的 run-name 表达式。
if ($self | test("^[0-9]+$") | not) then empty
else
  [ .[]
    | select((.databaseId | tostring) != $self)
    | select(.status == "in_progress" or .status == "queued"
             or .status == "pending" or .status == "waiting"
             or .status == "requested")
    | select(.event == "workflow_dispatch")
    | select(((.displayTitle // "") | test("(^|\\s)recovery_run=" + $self + "(\\s|$)")))
  ]
  | (.[0].databaseId // empty) | tostring
end
