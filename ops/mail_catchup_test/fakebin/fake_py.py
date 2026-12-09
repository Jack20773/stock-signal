# Test double for python in run_daily_analysis.ps1: never touches DB, network or mail.
import os, sys
args = " ".join(sys.argv[1:])
if "update.py" in args:
    fail = int(os.environ.get("FAKE_FAIL", "0"))
    print("[Step 2] fake batch")
    print(f"完成｜共 3 集｜分析 {0 if fail else 1}｜跳過 2｜失敗 {fail}")
    sys.exit(0)  # real update.py exits 0 even when an episode failed (see 12/06 log)
if "notifier.py" in args:
    print("FAKE NOTIFIER CALLED (no mail sent)")
    sys.exit(int(os.environ.get("FAKE_MAIL_EXIT", "0")))
print("fake python: unknown", args); sys.exit(0)
