"""
Gmail HTML 報告寄送模組。

用法：
  python notifier.py --ep EP672           # 單集報告
  python notifier.py --last 50            # 最新 50 集匯總
  python notifier.py --preview            # 存 HTML 預覽，不寄信
  python notifier.py --detail-url URL     # email 附完整報告連結
  python notifier.py --to a@x.com,b@x.com # 只寄給指定的人（略過 REPORT_TO 與訂閱者清單）
"""
import json
import os
import re
import sys
import smtplib
import argparse
import logging
from collections import defaultdict
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText
from datetime import date
from urllib.parse import quote

sys.stdout.reconfigure(encoding="utf-8")

from dotenv import load_dotenv
from performance import _fill_entry_prices, calc_performance, win_rate
from prices import benchmark_for

load_dotenv(override=True)

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s",
                    handlers=[logging.StreamHandler(sys.stdout)])

from report_html import (
    generate_html_detail, generate_html_email, generate_html_attention,
    generate_html_transcripts, export_transcripts_data, _ep_num,
)
from database import list_active_subscribers, save_latest_report, list_signals
from attention import compute_attention
# 業配關卡（第二道，確定性關鍵字比對）——見 ad_guard.py 的檔頭與 2026-08-28 事故。
from ad_guard import screen_signals
# 語意覆核關卡（第三道，另一次獨立 claude -p 只問「是不是真的在對這檔股票表態」）——見 semantic_gate.py。
import html as _html
import semantic_gate

# ── 寄信 ────────────────────────────────────────────────────────────────────

EXTRA_RECIPIENTS_FILE = os.path.join(os.path.dirname(__file__), "extra_recipients.txt")


def _extra_recipients() -> list[str]:
    """額外收件人清單，獨立於 REPORT_TO（GitHub Secret，寫入後讀不回）與訂閱者資料庫（Railway Postgres）。
    一行一個 email，`#` 開頭當註解；直接進版控，方便之後查誰、何時被加進來。"""
    if not os.path.exists(EXTRA_RECIPIENTS_FILE):
        return []
    with open(EXTRA_RECIPIENTS_FILE, encoding="utf-8") as f:
        return [line.strip() for line in f if line.strip() and not line.strip().startswith("#")]


def send_email(subject: str, html_content: str, override_to: str = "") -> bool:
    user     = os.getenv("GMAIL_USER")
    password = os.getenv("GMAIL_APP_PASSWORD")
    # override_to 有值時（手動指定收件人）優先於 REPORT_TO 與額外名單；都支援多個收件人，用逗號分隔
    if override_to:
        to_list = [a.strip() for a in override_to.split(",") if a.strip()]
    else:
        to_raw  = os.getenv("REPORT_TO") or user or ""
        to_list = [a.strip() for a in to_raw.split(",") if a.strip()]
        for email in _extra_recipients():
            if email not in to_list:
                to_list.append(email)

    if not user or not password or not to_list:
        logging.error("未設定 GMAIL_USER / GMAIL_APP_PASSWORD / REPORT_TO，跳過寄信")
        return False

    msg = MIMEMultipart("alternative")
    msg["Subject"] = subject
    msg["From"]    = user
    msg["To"]      = ", ".join(to_list)
    msg.attach(MIMEText(html_content, "html", "utf-8"))

    try:
        with smtplib.SMTP_SSL("smtp.gmail.com", 465, timeout=15) as server:
            server.login(user, password)
            server.sendmail(user, to_list, msg.as_string())
        logging.info(f"報告已寄出 → {', '.join(to_list)}")
        return True
    except Exception as e:
        logging.error(f"寄信失敗：{e}")
        return False


# ── rijian-studio 訂閱名單（stock-signal 自己的 Postgres，linebot /subscribe 寫入） ──

def send_subscriber_emails(subject: str, html_content: str) -> bool:
    """回傳 False＝有訂閱者但一封都沒寄成（或名單讀不到）；沒有訂閱者算 True。
    把報告寄給 rijian-studio 訂閱名單，逐一寄送並附上各自的個人化退訂連結（token-based）"""
    try:
        subs = list_active_subscribers()
    except Exception as e:
        logging.error(f"讀取訂閱名單失敗：{e}")
        return False
    if not subs:
        return True

    user     = os.getenv("GMAIL_USER")
    password = os.getenv("GMAIL_APP_PASSWORD")
    unsub_base = os.getenv("UNSUBSCRIBE_BASE_URL")  # linebot 的 /unsubscribe 網址
    if not user or not password:
        logging.error("未設定 GMAIL_USER / GMAIL_APP_PASSWORD，跳過訂閱名單寄信")
        return False

    try:
        server = smtplib.SMTP_SSL("smtp.gmail.com", 465, timeout=15)
        server.login(user, password)
    except Exception as e:
        logging.error(f"訂閱名單寄信失敗（登入 SMTP 失敗）：{e}")
        return False

    sent = 0
    try:
        for sub in subs:
            email, token = sub["email"], sub["token"]
            try:
                footer = ""
                if unsub_base:
                    unsub_link = f"{unsub_base}?token={quote(token)}"
                    footer = (f'<p style="font-size:11px;color:#bbb;text-align:center;margin-top:16px;">'
                              f'不想再收到這份報告？<a href="{unsub_link}" style="color:#999;">點此退訂</a></p>')
                personalized = html_content.replace("</body>", footer + "</body>") if footer else html_content
                msg = MIMEMultipart("alternative")
                msg["Subject"] = subject
                msg["From"]    = user
                msg["To"]      = email
                msg.attach(MIMEText(personalized, "html", "utf-8"))
                server.sendmail(user, [email], msg.as_string())
                sent += 1
            except Exception as e:
                logging.error(f"訂閱者寄信失敗（{email}），跳過繼續下一位：{e}")
    finally:
        try:
            server.quit()
        except Exception as e:  # 信都寄完了，斷線出錯不能害整支變失敗而隔天重寄
            logging.warning(f"SMTP 收線失敗（不影響已寄出的信）：{e}")
    logging.info(f"訂閱名單報告已寄出 → {sent}/{len(subs)} 位")
    return sent > 0


# ── 主流程 ──────────────────────────────────────────────────────────────────

def run_report(ep_filter: str = None, last_n: int = 0, fill: bool = True,
               preview: bool = False, detail_url: str = "", no_send: bool = False,
               override_to: str = "", results: list[dict] | None = None,
               stats: dict | None = None) -> str:
    """results/stats：2026-08-02 索羅門新增可選參數（任務第2項）。update.py 的
    Step3 已經呼叫過 _fill_entry_prices()/calc_performance() 算出當次結果，
    Step4 生報告時直接把算好的傳進來，不用再重算一次（同一批訊號重複打
    calc_performance() 等於重複掃整張 signals 表+批次查價+一次 UPDATE）。
    預設 None 時維持原本「自己重算」的行為，notifier.py 被獨立呼叫（CLI／
    line_query.py 之類）時完全不受影響。

    回傳寄信結果（2026-12-10）：NO_MAIL_WANTED 沒要寄／SENT 主名單寄出／
    SENT_NO_SUBS 主名單寄出但訂閱者一封都沒成／NOT_SENT 要寄卻沒寄。main() 轉成
    結束碼，run_daily_analysis.ps1 的補寄才不會把「沒寄」當成寄過。"""
    if results is not None:
        all_results = results
        stats = stats if stats is not None else win_rate(all_results)
    else:
        if fill:
            logging.info("補抓進場價中...")
            n = _fill_entry_prices()
            logging.info(f"已更新 {n} 筆進場價")

        all_results = calc_performance()
        stats = win_rate(all_results)  # 勝率永遠用全集計算，email/詳細版才不會對不上

    results = all_results
    if ep_filter:
        results = [r for r in all_results if r.get("episode_id") == ep_filter]
        title = f"集數 {ep_filter}"
    elif last_n:
        eps  = sorted({r["episode_id"] for r in all_results if r.get("episode_id")}, key=_ep_num)
        keep = set(eps[-last_n:])
        results = [r for r in all_results if r.get("episode_id") in keep]
        title = f"最新 {last_n} 集匯總"
    else:
        title = "全集匯總"

    results.sort(key=lambda r: (r.get("entry_date") or "", r.get("episode_id") or ""))

    if not results:
        # 母體 0 不得被讀成「檢查通過」：這裡直接 return，業配關卡根本沒機會跑。
        # 講清楚是「沒東西可檢查」而不是「檢查過都乾淨」（見 ad_guard 檔頭）。
        logging.warning("無符合條件的訊號資料——母體 0 筆，本次不寄信，"
                        "且業配關卡沒有執行（沒有東西可以檢查，不等於檢查通過）")
        return "NO_MAIL_WANTED" if (preview or no_send) else "NOT_SENT"

    subject = f"【股癌訊號追蹤】{title}  勝率 {stats['win_rate']}%  Win {stats['wins']}/{stats['decided']}"

    if preview:
        html = generate_html_detail(results, title, stats)
        try:
            with open("report_preview.html", "w", encoding="utf-8") as f:
                f.write(html)
            logging.info("預覽已存至 report_preview.html（未寄送）")
        except OSError as e:
            logging.error(f"寫入 report_preview.html 失敗：{e}")
    else:
        # 儲存詳細版（供 workflow push 到 GitHub Pages）
        html_detail = generate_html_detail(results, title, stats)
        try:
            with open("report_detail.html", "w", encoding="utf-8") as f:
                f.write(html_detail)
        except OSError as e:
            logging.error(f"寫入 report_detail.html 失敗：{e}")

        # 目前關注度頁面（2026-08-02 索羅門新增，任務檔第8節）——獨立頁面，
        # 用全部歷史訊號重算（不受這次 report_detail 的 ep_filter/last_n 篩選
        # 影響，榜單本身有自己的60天下架規則，見 attention.compute_attention()）。
        # 這是為了讓這輪新增的功能真的會被產生出來的最小連帶修改（任務檔第8節
        # 沒有明講怎麼接進pipeline，索羅門判斷比照 report_detail.html 同一個
        # 產生時機最合理）；失敗只記警告，不影響主報告已經寫成功這件事。
        try:
            attention_rows = compute_attention(list_signals())
            # 2026-09-17 病歷卡（丹尼爾裁決「按公司加在熱度那一頁」）：掛 history／weekline。
            # 這一步失敗（DB 欄位缺、yfinance 掛掉…）只記警告，rows 沒 history 時
            # report_html 自動退回原本的卡片——不能因為附加資訊壞掉就讓整頁沒了。
            try:
                from company_notes import attach_history
                _cn = attach_history(attention_rows)
                logging.info(
                    f"病歷卡：{_cn['codes']} 檔／時間軸 {_cn['timeline_items']} 條／"
                    f"summary 有值 {_cn['summary_filled']}／股價抓到 {_cn['px_on_ok']}/{_cn['timeline_items']}"
                    + (f"／股價錯誤：{_cn['price_error']}" if _cn.get('price_error') else "")
                )
            except Exception as e:
                logging.error(f"病歷卡資料組裝失敗，attention.html 退回無時間軸版本：{e}")
            html_attention = generate_html_attention(attention_rows)
            with open("report_attention.html", "w", encoding="utf-8") as f:
                f.write(html_attention)
            logging.info(f"目前關注度頁面已更新：{len(attention_rows)} 檔標的")
        except Exception as e:
            logging.error(f"生成 report_attention.html 失敗（不影響主報告）：{e}")

        # 逐字稿詳細頁（2026-08-02 索羅門新增，任務1d）——同樣最小連帶修改，
        # 失敗只記警告不影響主報告，比照 report_attention.html 的錯誤處理模式。
        try:
            episodes_path = os.path.join(os.path.dirname(__file__), "episodes.json")
            with open(episodes_path, encoding="utf-8") as f:
                episodes = json.load(f)
            n_copied = export_transcripts_data()
            html_transcripts = generate_html_transcripts(episodes)
            with open("report_transcripts.html", "w", encoding="utf-8") as f:
                f.write(html_transcripts)
            logging.info(f"逐字稿頁面已更新：{len(episodes)} 集清單，transcripts_data/ 本次新複製 {n_copied} 個檔案")
        except Exception as e:
            logging.error(f"生成 report_transcripts.html 失敗（不影響主報告）：{e}")

        if not no_send:
            # ── 業配關卡（2026-09-03 新增，攔在寄信之前）────────────────────
            # 事故：2026-08-28 EP689 保險套業配裡的「誠心推薦特斯拉」被判成 TSLA
            # 看多訊號，從這一行寄給了 8 個人。prompt.py 的 Rule 1-B 是第一道，
            # 但它跟出事的那一步同樣是「模型自己判斷」；這裡是第二道、原理不同
            # 的關卡：確定性關鍵字比對，不問模型。
            # 位置刻意選在 generate_html_email() 之前——email 的內容本身就不該
            # 包含被擋的訊號，而不是寄完再說。
            # ⚠ 已知涵蓋範圍：只擋 email（含 save_latest_report 存給 linebot 補寄
            #   的那一份）。上面已經寫好的 report_detail.html 仍然包含全部訊號，
            #   那是公開頁面不是主動推送，這次不改它的行為。
            screened = screen_signals(results)
            for _line in screened["lines"]:
                logging.info(_line)
            email_results = screened["passed"]

            if screened["population"] > 0 and not email_results:
                # 全部被擋還硬寄一封空報告，等於把「今天全被擋下」偽裝成「今天沒
                # 訊號」。寧可不寄，讓人來看稽核檔。
                logging.error(
                    f"業配關卡把全部 {screened['population']} 筆訊號都擋下了，本次不寄信。"
                    f"請看 {screened['log_path']} 逐筆判讀後再決定。"
                )
                return "NOT_SENT"

            # ── 語意覆核關卡（2026-10-12 新增，第三道）──────────────────────
            # ad_guard 是關鍵字黑名單，擋不到沒有關鍵字的玩笑／雙關／舉例／轉述。
            # 這裡對「信裡真的會出現的訊號卡片」逐則另開一次 claude -p 問一題；
            # 「是」照寄；「不確定」照寄但卡片加標註；否／關卡失敗＝不寄。都列在信末與日誌。
            email_results, sg_blocked, sg_flagged, sg_lines = apply_semantic_gate(email_results)
            for _line in sg_lines:
                logging.info(_line)
            if (sg_blocked and not email_card_signals(email_results)
                    and all(v.get("verdict") == "error" for _s, v in sg_blocked)):
                # 關卡本身壞了（claude 沒登入、逾時…）且一則都沒覆核成功：這是維運
                # 故障，不寄一封「卡片全空＋一串覆核失敗」的信給 8 個人，留給人修。
                # 其他情況（有判決、只是被判否／不確定）照寄，被擋的列在信末。
                logging.error(
                    f"語意覆核關卡全部 {len(sg_blocked)} 則都覆核失敗（關卡故障），本次不寄信。"
                    f"請看 {semantic_gate.SEMANTIC_GATE_LOG} 的 reason 欄。"
                )
                return "NOT_SENT"

            # 寄送簡要版 email
            html_email = generate_html_email(email_results, title, stats, detail_url)
            html_email = _inject_gate_note(html_email, sg_blocked, sg_flagged)
            if not send_email(subject, html_email, override_to=override_to):
                # 同一個 Gmail 帳號，主名單寄不出就不試訂閱者：隔天整封補寄，才不會有人收兩次
                return "NOT_SENT"
            subs_ok = True
            if not override_to:
                # 手動指定收件人時視為一次性測試/單獨寄送，不連帶寄給全體訂閱者
                subs_ok = send_subscriber_emails(subject, html_email)
            try:
                save_latest_report(subject, html_email)
            except Exception as e:
                logging.error(f"存最新報告失敗（不影響本次寄信）：{e}")
            return "SENT" if subs_ok else "SENT_NO_SUBS"
    return "NO_MAIL_WANTED"


def email_card_signals(results: list[dict]) -> list[dict]:
    """信裡「本週最新訊號」卡片會用到的訊號——挑法必須跟
    report_html.generate_html_email 一模一樣（最新 2 集、action 為 +1/-1）。"""
    eps = sorted({r["episode_id"] for r in results if r.get("episode_id")}, key=_ep_num)
    latest = set(eps[-2:])
    return [r for r in results
            if r.get("episode_id") in latest and r.get("action") in ("+1", "-1")]


def apply_semantic_gate(results: list[dict], asker=None, log_path: str = None,
                        max_rounds: int = 5):
    """對信裡會出現的卡片跑語意覆核，回傳
    (留下的 results, 被擋 [(signal, verdict)], 標註照寄 [(signal, verdict)], 日誌行)。
    標註照寄的訊號在回傳的 results 裡換成帶 qc_note 欄位的複本（report_html 會畫成小字）。

    為什麼要繞圈：被擋的訊號拿掉後，如果某一集整集都被拿光，「最新 2 集」就會
    往前遞補一集，遞補上來的卡片也必須被覆核過才能寄。繞到卡片集合不再變動為止；
    超過 max_rounds 仍有沒覆核過的卡片，一律當 error 擋下（寧可不寄）。"""
    pool = list(results)
    blocked: list = []
    flagged: list = []
    lines: list = []
    judged: set = set()
    for _ in range(max_rounds):
        new = [c for c in email_card_signals(pool)
               if semantic_gate.signal_key(c) not in judged]
        if not new:
            break
        res = semantic_gate.screen(new, asker=asker, log_path=log_path)
        lines += res["lines"]
        judged.update(semantic_gate.signal_key(c) for c in new)
        bad = {id(s) for s, _v in res["blocked"]}
        blocked += res["blocked"]
        flagged += res.get("flagged", [])
        pool = [r for r in pool if id(r) not in bad]
    else:
        left = [c for c in email_card_signals(pool) if semantic_gate.signal_key(c) not in judged]
        if left:
            gone = {id(c) for c in left}
            blocked += [(c, {"verdict": "error", "reason": "覆核輪數用盡仍未覆核到"}) for c in left]
            pool = [r for r in pool if id(r) not in gone]
            lines.append(f"⚠ 語意覆核關卡繞了 {max_rounds} 輪仍有 {len(left)} 則卡片沒覆核到，一律不寄。")
    if not email_card_signals(results):
        lines.append("⚠ 語意覆核關卡：信裡沒有任何訊號卡片（母體 0）——沒東西可檢查，不等於檢查通過。")
    fl = {id(s) for s, _v in flagged}
    pool = [dict(r, qc_note=QC_UNCERTAIN_NOTE) if id(r) in fl else r for r in pool]
    return pool, blocked, flagged, lines


QC_UNCERTAIN_NOTE = "品管：AI 覆核不確定，請自行判斷"


def _inject_gate_note(html_email: str, blocked: list, flagged: list = ()) -> str:
    """信末列出品管結果：擋下 N（未列入）／標註 M（照寄、卡片有小字），不默默消失。"""
    flagged = list(flagged or [])
    if not blocked and not flagged:
        return html_email
    label = {"no": "覆核判定不是在對這檔股票表態", "uncertain": "覆核無法確定",
             "error": "覆核失敗，保守不列入"}
    items = ""
    for s, v in blocked:
        q = (s.get("exact_quote") or "").replace(chr(10), " ")
        q = q[:60] + ("…" if len(q) > 60 else "")
        items += (f'<li style="margin-bottom:6px;">{_html.escape(str(s.get("episode_id")))} '
                  f'{_html.escape(str(s.get("stock_name")))}：「{_html.escape(q)}」'
                  f'<br><span style="color:#aaa;">{label.get(v.get("verdict"), v.get("verdict"))}'
                  f'｜{_html.escape(str(v.get("reason", ""))[:60])}</span></li>')
    note = (f'<div style="max-width:600px;margin:16px auto;padding:12px 16px;font-size:13px;'
            f'color:#888;border-top:1px solid #eee;">'
            f'<b>品管覆核：擋下 {len(blocked)}／標註 {len(flagged)}</b>'
            + (f'<div style="margin-top:6px;">擋下（未列入上方）：</div>'
               f'<ul style="padding-left:18px;margin:4px 0 0;">{items}</ul>' if blocked else '')
            + (f'<div style="margin-top:6px;">標註（照寄，覆核不確定）：'
               + "、".join(_html.escape(f"{s.get('episode_id')} {s.get('stock_name')}") for s, _v in flagged)
               + '</div>' if flagged else '')
            + '</div>')
    if "</body>" in html_email:
        return html_email.replace("</body>", note + "</body>", 1)
    return html_email + note


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ep",         default="",  help="單集，如 --ep EP672")
    parser.add_argument("--last",       type=int, default=0, help="最新 N 集")
    parser.add_argument("--no-fill",    action="store_true", help="跳過補抓進場價")
    parser.add_argument("--preview",    action="store_true", help="只存 HTML 預覽，不寄信")
    parser.add_argument("--no-send",    action="store_true", help="只存 report_detail.html，不寄信")
    parser.add_argument("--detail-url", default="",  help="詳細版 URL（加在 email 按鈕）")
    parser.add_argument("--to",         default="",  help="手動指定收件人（逗號分隔），會取代 REPORT_TO 且不寄給訂閱者清單")
    args = parser.parse_args()
    if args.last < 0:
        # 負數不報錯，但 run_report() 內部靠 eps[-last_n:] 取集數清單，Python 切片
        # 語意是「除了前 N-1 筆外幾乎全部」，跟使用者想少看幾集的直覺相反。
        parser.error("--last 不可為負數")

    result = run_report(
        ep_filter   = args.ep or None,
        last_n      = args.last,
        fill        = not args.no_fill,
        preview     = args.preview,
        no_send     = args.no_send,
        detail_url  = args.detail_url,
        override_to = args.to,
    )
    sys.exit({"NOT_SENT": 2, "SENT_NO_SUBS": 3}.get(result, 0))


if __name__ == "__main__":
    main()
