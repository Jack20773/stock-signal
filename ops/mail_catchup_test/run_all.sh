#!/bin/bash
# Re-runnable proof for ops/run_daily_analysis.ps1 mail logic. Uses fake python/gh (fakebin/):
# no DB, no Claude, no mail, no publish. Old = commit 489f5c2 (expected FAIL on A,B); new = current file.
D="D:/All claude/300_Projects/stock-signal/ops/mail_catchup_test"; cd "D:/All claude/300_Projects/stock-signal"
for v in old new; do
  [ $v = old ] && S="$D/old_489f5c2.ps1" || S=ops/run_daily_analysis.ps1
  "$D/run_case.sh" "$S" ${v}_A "$D/seed_real.log" 0 >/dev/null; "$D/judge.sh" ${v}_A yes
  "$D/run_case.sh" "$S" ${v}_B "$D/seed_real.log" 1 >/dev/null; "$D/judge.sh" ${v}_B yes
  "$D/run_case.sh" "$S" ${v}_C "$D/seed_sent_1207.log" 0 >/dev/null; "$D/judge.sh" ${v}_C no
done
"$D/chain.sh" ops/run_daily_analysis.ps1
