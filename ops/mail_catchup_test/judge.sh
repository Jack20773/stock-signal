#!/bin/bash
# judge.sh <casename> <expect_mail yes|no>  -> PASS/FAIL line from the case's real log
T="D:/All claude/300_Projects/stock-signal/ops/mail_catchup_test"; L="$T/cases/$1/proj/ops/logs/daily_2026-12.log"
n=$(grep -c "MAIL START" <(grep "$(date +%F)" "$L" | grep -v "  | "))
got=no; [ "$n" -gt 0 ] && got=yes
st=$(python -X utf8 -c "import json,sys;d=json.load(open(sys.argv[1],encoding='utf-8-sig'));print(d['last_attempt_result'],'|',d['last_attempt_detail'])" "$T/cases/$1/proj/ops/last_run_status.json" 2>/dev/null)
[ "$got" = "$2" ] && r=PASS || r=FAIL
echo "$r $1 expect_mail=$2 got_mail=$got status=[$st]"
