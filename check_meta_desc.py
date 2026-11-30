"""驗證：三頁產出都有 meta description（來源：Google AI features 文件要求頁面能以 snippet 呈現）。
用法：python -X utf8 check_meta_desc.py  → 缺就 exit 1"""
import re, sys
import report_html as r
pages = {}
try:
    pages["detail(首頁)"] = r.generate_html_detail([], "t", {"total":0,"wins":0,"losses":0,"decided":0,"win_rate":0})
except Exception as e:
    print("detail 產生失敗", repr(e)[:120]); sys.exit(2)
pages["attention"] = r.generate_html_attention([])
pages["transcripts"] = r.generate_html_transcripts([])
bad = 0
for k, h in pages.items():
    m = re.search(r'<meta name="description" content="([^"]{20,})"', h)
    print(k, "OK" if m else "缺 meta description"); bad += 0 if m else 1
sys.exit(1 if bad else 0)
