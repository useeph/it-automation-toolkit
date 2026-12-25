"""Unit tests for healthcheck.py - no real network, SSH or disk access."""

import io
import json
import sys
from collections import namedtuple
from pathlib import Path
from unittest import mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import healthcheck as hc  # noqa: E402

Usage = namedtuple("Usage", "total used free")
GB = 1024**3


def linux_report(status="ok", checks=None, host="web01"):
    return {
        "tool": "health_check.sh",
        "host": host,
        "status": status,
        "exit_code": hc.SEVERITY[status],
        "checks": checks or [{"name": "disk:/", "status": status, "message": f"/ is {status}"}],
    }


# ------------------------------------------------------------------- inventory

def test_load_inventory_applies_defaults(tmp_path):
    inv = tmp_path / "hosts.yaml"
    inv.write_text(
        """
defaults:
  user: ops
  key_file: ~/.ssh/id_ed25519
  port: 2222
hosts:
  - name: web01
    address: 10.0.0.11
  - name: win01
    os: Windows
    user: administrator
  - name: me
    local: true
""",
        encoding="utf-8",
    )
    hosts = hc.load_inventory(inv)
    assert [h.name for h in hosts] == ["web01", "win01", "me"]
    web, win, me = hosts
    assert web.user == "ops" and web.port == 2222 and web.address == "10.0.0.11"
    assert web.key_file.endswith("id_ed25519") and "~" not in web.key_file
    assert win.os == "windows" and win.user == "administrator"
    assert win.address == "win01"  # falls back to the name
    assert "Test-SystemHealth.ps1" in win.effective_command
    assert "health_check.sh" in web.effective_command
    assert me.local is True


@pytest.mark.parametrize(
    "content, message",
    [
        ("hosts: notalist", "'hosts' list"),
        ("hosts:\n  - address: 1.2.3.4", "needs a 'name'"),
        ("hosts:\n  - name: a\n  - name: a", "duplicate"),
        ("hosts:\n  - name: a\n    os: solaris", "os must be"),
        ("hosts: [unclosed", "invalid YAML"),
    ],
)
def test_load_inventory_rejects_bad_files(tmp_path, content, message):
    inv = tmp_path / "bad.yaml"
    inv.write_text(content, encoding="utf-8")
    with pytest.raises(hc.InventoryError, match=message):
        hc.load_inventory(inv)


def test_load_inventory_missing_file(tmp_path):
    with pytest.raises(hc.InventoryError, match="not found"):
        hc.load_inventory(tmp_path / "nope.yaml")


def test_example_inventory_is_valid():
    example = Path(__file__).resolve().parents[1] / "hosts.example.yaml"
    hosts = hc.load_inventory(example)
    assert hosts, "example inventory should define hosts"


# ---------------------------------------------------------------- local checks

@pytest.mark.parametrize(
    "pct, expected",
    [(10, "ok"), (79.9, "ok"), (80, "warning"), (89.9, "warning"), (90, "critical"), (100, "critical")],
)
def test_classify_usage(pct, expected):
    assert hc.classify_usage(pct, 80, 90) == expected


def test_disk_checks_uses_injected_usage():
    data = {
        "/": Usage(100 * GB, 50 * GB, 50 * GB),
        "/data": Usage(100 * GB, 85 * GB, 15 * GB),
        "/full": Usage(100 * GB, 95 * GB, 5 * GB),
        "/empty": Usage(0, 0, 0),
    }

    def fake_usage(path):
        if path == "/gone":
            raise OSError("No such file or directory")
        return data[path]

    checks = hc.disk_checks(["/", "/data", "/full", "/empty", "/gone"], 80, 90, usage_fn=fake_usage)
    by_name = {c["name"]: c for c in checks}
    assert by_name["disk:/"]["status"] == "ok"
    assert by_name["disk:/data"]["status"] == "warning"
    assert by_name["disk:/full"]["status"] == "critical"
    assert by_name["disk:/full"]["free_gb"] == 5.0
    assert "disk:/empty" not in by_name
    assert by_name["disk:/gone"]["status"] == "unknown"


def test_overall_picks_worst_and_ignores_unknown():
    assert hc.overall([{"status": "ok"}, {"status": "unknown"}]) == ("ok", 0)
    assert hc.overall([{"status": "ok"}, {"status": "warning"}]) == ("warning", 1)
    assert hc.overall([{"status": "critical"}, {"status": "warning"}]) == ("critical", 2)
    assert hc.overall([]) == ("ok", 0)


def test_run_local_produces_report(monkeypatch):
    monkeypatch.setattr(hc, "disk_checks", lambda mounts, w, c: [{"name": "disk:/", "status": "warning", "message": "x"}])
    monkeypatch.setattr(hc, "reboot_check", lambda: {"name": "reboot", "status": "ok", "message": "y"})
    report = hc.run_local(80, 90, mounts=["/"])
    assert report["status"] == "warning"
    assert report["exit_code"] == 1
    assert [c["name"] for c in report["checks"]] == ["disk:/", "reboot"]


# --------------------------------------------------------------- remote checks

def test_parse_report_tolerates_banner():
    text = "Welcome to Ubuntu!\nLast login: today\n" + json.dumps(linux_report("warning")) + "\n"
    assert hc.parse_report(text)["status"] == "warning"


def test_parse_report_returns_none_without_json():
    assert hc.parse_report("bash: health_check.sh: No such file") is None
    assert hc.parse_report("") is None


def _fake_ssh(stdout_text, exit_code=0, stderr_text=""):
    client = mock.MagicMock()
    stdout = mock.MagicMock()
    stdout.read.return_value = stdout_text.encode()
    stdout.channel.recv_exit_status.return_value = exit_code
    stderr = mock.MagicMock()
    stderr.read.return_value = stderr_text.encode()
    client.exec_command.return_value = (mock.MagicMock(), stdout, stderr)
    return client


def test_run_remote_executes_default_linux_command():
    client = _fake_ssh(json.dumps(linux_report("warning")), exit_code=1)
    host = hc.HostSpec(name="web01", address="10.0.0.11", user="ops", key_file="/keys/id")
    report = hc.run_remote(host, client_factory=lambda: client)

    assert report["status"] == "warning"
    kwargs = client.connect.call_args.kwargs
    assert kwargs["hostname"] == "10.0.0.11"
    assert kwargs["username"] == "ops"
    assert kwargs["key_filename"] == "/keys/id"
    assert kwargs["look_for_keys"] is False
    assert client.exec_command.call_args.args[0] == hc.DEFAULT_COMMANDS["linux"]
    client.close.assert_called_once()


def test_run_remote_uses_strict_host_key_policy_by_default():
    import paramiko

    client = _fake_ssh(json.dumps(linux_report()))
    hc.run_remote(hc.HostSpec(name="a", address="a"), client_factory=lambda: client)
    policy = client.set_missing_host_key_policy.call_args.args[0]
    assert isinstance(policy, paramiko.RejectPolicy)

    client = _fake_ssh(json.dumps(linux_report()))
    hc.run_remote(hc.HostSpec(name="a", address="a", strict_host_key=False), client_factory=lambda: client)
    assert isinstance(client.set_missing_host_key_policy.call_args.args[0], paramiko.AutoAddPolicy)


def test_run_remote_reads_password_from_env(monkeypatch):
    monkeypatch.setenv("WIN01_PASSWORD", "s3cret")
    client = _fake_ssh(json.dumps(linux_report()))
    host = hc.HostSpec(name="win01", address="win01", os="windows", password_env="WIN01_PASSWORD")
    hc.run_remote(host, client_factory=lambda: client)
    assert client.connect.call_args.kwargs["password"] == "s3cret"
    assert "powershell.exe" in client.exec_command.call_args.args[0]


def test_run_remote_raises_on_non_json_output():
    client = _fake_ssh("", exit_code=127, stderr_text="bash: /opt/x: No such file or directory")
    with pytest.raises(RuntimeError, match="No such file"):
        hc.run_remote(hc.HostSpec(name="a", address="a"), client_factory=lambda: client)
    client.close.assert_called_once()


def test_run_remote_closes_client_when_connect_fails():
    client = _fake_ssh("")
    client.connect.side_effect = TimeoutError("timed out")
    with pytest.raises(TimeoutError):
        hc.run_remote(hc.HostSpec(name="a", address="a"), client_factory=lambda: client)
    client.close.assert_called_once()


def test_check_host_converts_exceptions_to_unreachable():
    def boom(host):
        raise ConnectionRefusedError("[Errno 111] Connection refused")

    result = hc.check_host(hc.HostSpec(name="db01", address="10.0.0.5"), 80, 90, remote_fn=boom)
    assert result["status"] == "unreachable"
    assert "Connection refused" in result["error"]


# ------------------------------------------------------------------ aggregation

def test_build_report_summary_and_exit_code():
    results = [
        {"name": "a", "status": "ok", "report": linux_report("ok")},
        {"name": "b", "status": "warning", "report": linux_report("warning")},
        {"name": "c", "status": "unreachable", "error": "timeout"},
    ]
    report = hc.build_report(results)
    assert report["summary"] == {"total": 3, "ok": 1, "warning": 1, "critical": 0, "unreachable": 1, "unknown": 0}
    assert report["status"] == "critical"
    assert report["exit_code"] == 2
    assert [h["name"] for h in hc.failing_hosts(report, "critical")] == ["c"]
    assert [h["name"] for h in hc.failing_hosts(report, "warning")] == ["b", "c"]


def test_format_summary_lists_problems_only():
    checks = [
        {"name": "disk:/", "status": "ok", "message": "fine"},
        {"name": "disk:/var", "status": "critical", "message": "/var is 97% used"},
    ]
    results = [{"name": "web01", "status": "critical", "report": linux_report("critical", checks)}]
    report = hc.build_report(results)
    text = hc.format_summary(report, results)
    assert "web01 [critical]" in text
    assert "/var is 97% used" in text
    assert "fine" not in text


# ---------------------------------------------------------------- notifications

class FakeResponse:
    def __init__(self, status=200, body=b""):
        self.status = status
        self._body = body

    def read(self):
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


@pytest.fixture
def failing_report():
    results = [{"name": "web01", "status": "critical",
                "report": linux_report("critical", [{"name": "disk:/", "status": "critical", "message": "/ is 99% used"}])}]
    report = hc.build_report(results)
    return report, results


def test_notify_slack_posts_payload(failing_report):
    report, failing = failing_report
    with mock.patch.object(hc.urllib.request, "urlopen", return_value=FakeResponse(200, b"ok")) as urlopen:
        assert hc.notify_slack("https://hooks.slack.com/services/T/B/X", report, failing) is True
    req = urlopen.call_args.args[0]
    assert req.full_url == "https://hooks.slack.com/services/T/B/X"
    assert req.get_method() == "POST"
    payload = json.loads(req.data)
    assert "CRITICAL" in payload["text"]
    assert "/ is 99% used" in json.dumps(payload["blocks"])


def test_notify_slack_handles_errors(failing_report):
    report, failing = failing_report
    err = hc.urllib.error.URLError("no route to host")
    with mock.patch.object(hc.urllib.request, "urlopen", side_effect=err):
        assert hc.notify_slack("https://hooks.slack.com/x", report, failing) is False


def test_github_issue_created_when_none_open(failing_report):
    report, failing = failing_report
    responses = [
        FakeResponse(200, b"[]"),
        FakeResponse(201, json.dumps({"number": 7, "html_url": "https://github.com/o/r/issues/7"}).encode()),
    ]
    with mock.patch.object(hc.urllib.request, "urlopen", side_effect=responses) as urlopen:
        url = hc.open_github_issue("o/r", "tkn", report, failing)
    assert url == "https://github.com/o/r/issues/7"
    list_req, create_req = [c.args[0] for c in urlopen.call_args_list]
    assert list_req.get_method() == "GET"
    assert "labels=health-check" in list_req.full_url
    assert create_req.full_url == "https://api.github.com/repos/o/r/issues"
    assert create_req.get_header("Authorization") == "Bearer tkn"
    body = json.loads(create_req.data)
    assert body["title"] == "Health check critical: web01"
    assert body["labels"] == ["health-check"]
    assert "/ is 99% used" in body["body"]


def test_github_issue_comment_when_duplicate_open(failing_report):
    report, failing = failing_report
    existing = [{"number": 3, "title": "Health check critical: web01", "html_url": "https://github.com/o/r/issues/3"}]
    responses = [FakeResponse(200, json.dumps(existing).encode()), FakeResponse(201, b"{}")]
    with mock.patch.object(hc.urllib.request, "urlopen", side_effect=responses) as urlopen:
        url = hc.open_github_issue("o/r", "tkn", report, failing)
    assert url == "https://github.com/o/r/issues/3"
    assert urlopen.call_args_list[1].args[0].full_url.endswith("/issues/3/comments")


def test_github_issue_failure_returns_none(failing_report):
    report, failing = failing_report
    err = hc.urllib.error.HTTPError("https://api.github.com", 401, "Bad credentials", {}, io.BytesIO(b""))
    with mock.patch.object(hc.urllib.request, "urlopen", side_effect=err):
        assert hc.open_github_issue("o/r", "bad", report, failing) is None


# ------------------------------------------------------------------------- CLI

def test_main_requires_a_target(capsys):
    assert hc.main([]) == 3


def test_main_rejects_bad_thresholds():
    assert hc.main(["--local", "--warn", "95", "--crit", "90"]) == 3


def test_main_end_to_end_with_notifications(tmp_path, monkeypatch, capsys):
    inv = tmp_path / "hosts.yaml"
    inv.write_text("hosts:\n  - name: web01\n  - name: web02\n  - name: db01\n", encoding="utf-8")
    out = tmp_path / "report.json"

    def fake_remote(host):
        if host.name == "db01":
            raise TimeoutError("timed out")
        return linux_report("ok" if host.name == "web01" else "warning", host=host.name)

    monkeypatch.setenv("GITHUB_TOKEN", "tkn")
    slack = mock.Mock(return_value=True)
    gh = mock.Mock(return_value="https://github.com/o/r/issues/1")
    monkeypatch.setattr(hc, "notify_slack", slack)
    monkeypatch.setattr(hc, "open_github_issue", gh)

    rc = hc.main(["-i", str(inv), "-o", str(out), "--slack-webhook", "https://hooks.example/x",
                  "--github-repo", "o/r", "--notify-on", "warning", "--quiet"], remote_fn=fake_remote)

    assert rc == 2
    report = json.loads(out.read_text(encoding="utf-8"))
    assert report["summary"]["ok"] == 1
    assert report["summary"]["warning"] == 1
    assert report["summary"]["unreachable"] == 1
    assert report["notifications"] == {"slack": True, "github_issue": "https://github.com/o/r/issues/1"}
    failing_names = [h["name"] for h in slack.call_args.args[2]]
    assert failing_names == ["web02", "db01"]
    assert capsys.readouterr().out == ""


def test_main_no_notifications_when_healthy(tmp_path, monkeypatch):
    inv = tmp_path / "hosts.yaml"
    inv.write_text("hosts:\n  - name: web01\n", encoding="utf-8")
    slack = mock.Mock()
    monkeypatch.setattr(hc, "notify_slack", slack)
    rc = hc.main(["-i", str(inv), "--slack-webhook", "https://hooks.example/x", "--quiet"],
                 remote_fn=lambda h: linux_report("ok"))
    assert rc == 0
    slack.assert_not_called()


def test_main_github_without_token_does_not_call_api(tmp_path, monkeypatch):
    inv = tmp_path / "hosts.yaml"
    inv.write_text("hosts:\n  - name: web01\n", encoding="utf-8")
    monkeypatch.delenv("GITHUB_TOKEN", raising=False)
    gh = mock.Mock()
    monkeypatch.setattr(hc, "open_github_issue", gh)
    rc = hc.main(["-i", str(inv), "--github-repo", "o/r", "--quiet"],
                 remote_fn=lambda h: linux_report("critical"))
    assert rc == 2
    gh.assert_not_called()
