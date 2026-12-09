#!/bin/bash
# usage: run_case.sh <script.ps1> <casename> <seedlog> [FAKE_FAIL] [extra ps args...]
T="D:/All claude/300_Projects/stock-signal/ops/mail_catchup_test"
SRC="$1"; NAME="$2"; SEED="$3"; FAIL="${4:-0}"; shift 4
P="$T/cases/$NAME/proj"
rm -rf "$T/cases/$NAME"; mkdir -p "$P/ops/logs"
cp "$SRC" "$P/ops/run_daily_analysis.ps1"
cp "$SEED" "$P/ops/logs/daily_2026-12.log"
W=$(cygpath -w "$T/fakebin"); S=$(cygpath -w "$P/ops/run_daily_analysis.ps1"); FAKE_FAIL=$FAIL powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "\$env:PATH='$W;'+\$env:PATH; if ((Get-Command gh).Source -notlike '*fakebin*') { exit 99 }; & '$S' $*; exit \$LASTEXITCODE" >/dev/null 2>&1
echo "[$NAME] exit=$?"
grep -c . "$SEED" >/dev/null
diff <(cat "$SEED") "$P/ops/logs/daily_2026-12.log" | grep '^>' | sed 's/^> /    /' | grep -v '  | \|bt|'
