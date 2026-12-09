#!/bin/bash
# Same project dir across days: Sun 12/06 (episode fails + mail fails), Mon 12/07 (both fail again),
# Tue 12/08 (ok), Wed 12/09 (ok). Expect: mail tried 12/06, 12/07, 12/08; NOT 12/09 (12/08 got MAIL OK).
T="D:/All claude/300_Projects/stock-signal/ops/mail_catchup_test"; P="$T/cases/chain/proj"
rm -rf "$T/cases/chain"; mkdir -p "$P/ops/logs"; cp "$1" "$P/ops/run_daily_analysis.ps1"
grep -E "^2026-12-0[1-5]" "$T/seed_real.log" > "$P/ops/logs/daily_2026-12.log"   # last MAIL OK = 12/03
W=$(cygpath -w "$T/fakebin"); S=$(cygpath -w "$P/ops/run_daily_analysis.ps1"); L="$P/ops/logs/daily_2026-12.log"
day() { # asof fail mailexit expect
  before=$(wc -l < "$L")
  FAKE_FAIL=$2 FAKE_MAIL_EXIT=$3 powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "\$env:PATH='$W;'+\$env:PATH; if ((Get-Command gh).Source -notlike '*fakebin*') { exit 99 }; & '$S' -AsOfDate $1; exit \$LASTEXITCODE" >/dev/null 2>&1; ec=$?
  new=$(tail -n +$((before+1)) "$L" | grep -v "  | \|bt|")
  got=no; echo "$new" | grep -q "MAIL START" && got=yes
  res=$(echo "$new" | grep -o "MAIL OK\|MAIL FAILED\|MAIL CATCH-UP[^-]*" | tr '\n' ' ')
  [ "$got" = "$4" ] && r=PASS || r=FAIL
  echo "$r day=$1 ep_fail=$2 mail_exit=$3 expect_mail=$4 got_mail=$got exit=$ec :: $res"
}
day 2026-12-06 1 1 yes
day 2026-12-07 1 1 yes
day 2026-12-08 0 0 yes
day 2026-12-09 0 0 no
