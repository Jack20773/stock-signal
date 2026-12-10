"""沒真的寄出，notifier.main() 就不能以 0 結束（2026-12-10：補寄靠結束碼判斷有沒有寄過）。
SMTP 一律打樁，不連外、不寄任何信、不碰資料庫。"""
import os
import sys
import tempfile

import pytest

SIG = {"id": 1, "episode_id": "EP1", "stock_name": "A", "stock_code": "A", "action": "+1",
       "exact_quote": "q1", "entry_date": "2026-01-01"}
STATS = {"win_rate": 50, "wins": 1, "losses": 1, "decided": 2, "total": 2}


class FakeSMTP:
    login_ok, quit_ok, refuse, sent = True, True, (), []

    def __init__(self, *a, **k): pass
    def __enter__(self): return self
    def __exit__(self, *a): return False

    def login(self, u, p):
        if not self.login_ok:
            raise RuntimeError("535 登入失敗")

    def sendmail(self, frm, to, body):
        if any(t in self.refuse for t in to):
            raise RuntimeError("refused")
        FakeSMTP.sent.append(list(to))

    def quit(self):
        if not self.quit_ok:
            raise RuntimeError("disconnected")


@pytest.fixture
def run(monkeypatch):
    import notifier
    m = monkeypatch
    m.setattr(notifier.smtplib, "SMTP_SSL", FakeSMTP)
    for k, v in {"login_ok": True, "quit_ok": True, "refuse": (), "sent": []}.items():
        m.setattr(FakeSMTP, k, v)
    m.setenv("GMAIL_USER", "me@example.invalid")
    m.setenv("GMAIL_APP_PASSWORD", "x")
    m.setenv("REPORT_TO", "main@example.invalid")
    m.setattr(notifier, "_extra_recipients", lambda: [])
    m.setattr(notifier, "list_active_subscribers", lambda: [{"email": "sub@example.invalid", "token": "t"}])
    m.setattr(notifier, "save_latest_report", lambda s, h: None)
    m.setattr(notifier, "calc_performance", lambda: [dict(SIG)])
    m.setattr(notifier, "win_rate", lambda r: STATS)
    m.setattr(notifier, "generate_html_detail", lambda *a, **k: "")
    m.setattr(notifier, "generate_html_email", lambda *a, **k: "<body></body>")
    m.setattr(notifier, "compute_attention", lambda rows: [])
    m.setattr(notifier, "list_signals", lambda: [])
    m.setattr(notifier, "generate_html_transcripts", lambda e: "")
    m.setattr(notifier, "export_transcripts_data", lambda: 0)
    m.setattr(notifier, "screen_signals", lambda rs: {"passed": rs, "population": len(rs), "lines": [], "log_path": None})
    m.setattr(notifier, "apply_semantic_gate", lambda rs: (rs, [], [], []))
    m.setattr(sys, "argv", ["notifier.py", "--no-fill"])
    m.chdir(tempfile.mkdtemp())

    def go():
        try:
            notifier.main()
        except SystemExit as e:
            return e.code or 0
        return 0
    go.n, go.m = notifier, m
    return go


def test_sent(run):
    assert run() == 0 and FakeSMTP.sent == [["main@example.invalid"], ["sub@example.invalid"]]


def test_login_failure(run):
    run.m.setattr(FakeSMTP, "login_ok", False)
    assert run() == 2 and FakeSMTP.sent == []


def test_main_refused_does_not_mail_subscribers(run):
    run.m.setattr(FakeSMTP, "refuse", ("main@example.invalid",))
    assert run() == 2 and FakeSMTP.sent == []


def test_only_subscribers_fail(run):
    run.m.setattr(FakeSMTP, "refuse", ("sub@example.invalid",))
    assert run() == 3


def test_no_subscribers_is_fine(run):
    run.m.setattr(run.n, "list_active_subscribers", lambda: [])
    assert run() == 0


def test_quit_error_after_sending_is_still_sent(run):
    run.m.setattr(FakeSMTP, "quit_ok", False)
    assert run() == 0


def test_all_blocked_by_ad_gate(run):
    run.m.setattr(run.n, "screen_signals", lambda rs: {"passed": [], "population": len(rs), "lines": [], "log_path": "x"})
    assert run() == 2


def test_gate_outage(run):
    run.m.setattr(run.n, "apply_semantic_gate", lambda rs: ([], [(dict(SIG), {"verdict": "error"})], [], []))
    assert run() == 2


def test_population_zero(run):
    run.m.setattr(run.n, "calc_performance", lambda: [])
    assert run() == 2


@pytest.mark.parametrize("flag", ["--no-send", "--preview"])
def test_not_asked_to_send(run, flag):
    run.m.setattr(sys, "argv", ["notifier.py", "--no-fill", flag])
    assert run() == 0 and FakeSMTP.sent == []
