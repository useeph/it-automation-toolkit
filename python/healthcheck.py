#!/usr/bin/env python3
"""Cross-platform health check aggregator.

Runs health checks locally and/or on remote hosts over SSH (paramiko), merges the
results into one JSON report and, when something is wrong, posts to a Slack
incoming webhook and/or opens (or comments on) a GitHub issue.

Remote hosts run the toolkit's own scripts and return JSON:
  * Linux:   linux/health_check.sh
  * Windows: windows/Test-SystemHealth.ps1 (via OpenSSH server)

Exit codes: 0 = all OK, 1 = warnings, 2 = critical or unreachable host, 3 = usage error.

Examples:
  python healthcheck.py --local
  python healthcheck.py --inventory hosts.yaml --output report.json
  SLACK_WEBHOOK_URL=... GITHUB_TOKEN=... python healthcheck.py -i hosts.yaml \
      --github-repo myorg/ops-alerts --notify-on warning
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import platform
import shutil
import socket
import string
import sys
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Optional

__version__ = "1.0.0"

LOG = logging.getLogger("healthcheck")

SEVERITY = {"ok": 0, "unknown": 0, "warning": 1, "critical": 2, "unreachable": 2, "error": 2}
STATUS_BY_RANK = {0: "ok", 1: "warning", 2: "critical"}

DEFAULT_COMMANDS = {
    "linux": "bash /opt/it-automation-toolkit/linux/health_check.sh",
    "windows": (
        "powershell.exe -NoProfile -ExecutionPolicy Bypass -File "
        "C:\\it-automation-toolkit\\windows\\Test-SystemHealth.ps1"
    ),
}

# Filesystems that are not real disks
PSEUDO_FS = {
    "proc", "sysfs", "devtmpfs", "devpts", "tmpfs", "cgroup", "cgroup2", "pstore", "bpf",
    "securityfs", "debugfs", "tracefs", "mqueue", "hugetlbfs", "configfs", "fusectl",
    "squashfs", "autofs", "binfmt_misc", "nsfs", "rpc_pipefs", "ramfs", "efivarfs",
    "selinuxfs", "fuse.lxcfs", "overlay", "shm",
}


# --------------------------------------------------------------------------- model

@dataclass
class HostSpec:
    name: str
    address: str = ""
    port: int = 22
    user: str = ""
    key_file: Optional[str] = None
    password_env: Optional[str] = None
    os: str = "linux"
    command: Optional[str] = None
    local: bool = False
    timeout: int = 60
    strict_host_key: bool = True
    extra: dict = field(default_factory=dict)

    @property
    def effective_command(self) -> str:
        return self.command or DEFAULT_COMMANDS.get(self.os, DEFAULT_COMMANDS["linux"])


class InventoryError(ValueError):
    pass


def load_inventory(path: str | Path) -> list[HostSpec]:
    """Load a hosts inventory YAML file.

    Format::

        defaults:
          user: ops
          key_file: ~/.ssh/id_ed25519
        hosts:
          - name: web01
            address: 10.0.0.11
          - name: win01
            address: 10.0.0.20
            os: windows
          - name: this-machine
            local: true
    """
    import yaml  # PyYAML; imported lazily so --local works without it

    try:
        data = yaml.safe_load(Path(path).read_text(encoding="utf-8")) or {}
    except FileNotFoundError as exc:
        raise InventoryError(f"inventory not found: {path}") from exc
    except yaml.YAMLError as exc:
        raise InventoryError(f"invalid YAML in {path}: {exc}") from exc

    if not isinstance(data, dict) or not isinstance(data.get("hosts"), list):
        raise InventoryError("inventory must be a mapping with a 'hosts' list")

    defaults = data.get("defaults") or {}
    known = set(HostSpec.__dataclass_fields__) - {"extra"}
    hosts: list[HostSpec] = []
    seen: set[str] = set()
    for i, raw in enumerate(data["hosts"]):
        if not isinstance(raw, dict) or not raw.get("name"):
            raise InventoryError(f"host #{i + 1} needs a 'name'")
        merged = {**defaults, **raw}
        if merged["name"] in seen:
            raise InventoryError(f"duplicate host name: {merged['name']}")
        seen.add(merged["name"])
        if not merged.get("local") and not merged.get("address"):
            merged["address"] = merged["name"]
        os_name = str(merged.get("os", "linux")).lower()
        if os_name not in DEFAULT_COMMANDS:
            raise InventoryError(f"host {merged['name']}: os must be linux or windows")
        merged["os"] = os_name
        kwargs = {k: v for k, v in merged.items() if k in known}
        kwargs["extra"] = {k: v for k, v in merged.items() if k not in known}
        if kwargs.get("key_file"):
            kwargs["key_file"] = os.path.expanduser(str(kwargs["key_file"]))
        hosts.append(HostSpec(**kwargs))
    return hosts


# ---------------------------------------------------------------- local checks

def _linux_mounts() -> list[str]:
    mounts = []
    try:
        with open("/proc/mounts", encoding="utf-8") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) < 3:
                    continue
                mnt, fstype = parts[1].replace("\\040", " "), parts[2]
                if fstype in PSEUDO_FS or mnt.startswith(("/proc", "/sys", "/dev", "/run")):
                    continue
                if os.path.isdir(mnt):
                    mounts.append(mnt)
    except OSError:
        pass
    return sorted(set(mounts)) or ["/"]


def discover_mounts() -> list[str]:
    """Return the local filesystems worth checking on this OS."""
    system = platform.system()
    if system == "Windows":
        return [f"{d}:\\" for d in string.ascii_uppercase if os.path.exists(f"{d}:\\")]
    if system == "Linux":
        return _linux_mounts()
    return ["/"]


def classify_usage(used_pct: float, warn: int, crit: int) -> str:
    if used_pct >= crit:
        return "critical"
    if used_pct >= warn:
        return "warning"
    return "ok"


def disk_checks(mounts: list[str], warn: int, crit: int,
                usage_fn: Callable[[str], Any] = shutil.disk_usage) -> list[dict]:
    checks = []
    for mnt in mounts:
        try:
            usage = usage_fn(mnt)
        except OSError as exc:
            checks.append({"name": f"disk:{mnt}", "status": "unknown", "message": str(exc)})
            continue
        if not usage.total:
            continue
        used_pct = round(usage.used / usage.total * 100, 1)
        checks.append({
            "name": f"disk:{mnt}",
            "status": classify_usage(used_pct, warn, crit),
            "message": f"{mnt} is {used_pct}% used (warn {warn}%, crit {crit}%)",
            "mount": mnt,
            "used_pct": used_pct,
            "free_gb": round(usage.free / 1024**3, 2),
            "size_gb": round(usage.total / 1024**3, 2),
        })
    return checks


def reboot_check() -> dict:
    if platform.system() == "Linux":
        flag = Path("/var/run/reboot-required")
        if flag.exists():
            return {"name": "reboot", "status": "warning", "message": "reboot required",
                    "reboot_required": True}
        return {"name": "reboot", "status": "ok", "message": "no reboot flag present",
                "reboot_required": False}
    return {"name": "reboot", "status": "unknown",
            "message": "reboot detection is only built in for Linux; run the OS script for full checks",
            "reboot_required": None}


def overall(checks: list[dict]) -> tuple[str, int]:
    rank = max((SEVERITY.get(c.get("status", "ok"), 0) for c in checks), default=0)
    return STATUS_BY_RANK[rank], rank


def os_description() -> str:
    """Distribution name on Linux (from /etc/os-release), otherwise system + release."""
    if platform.system() == "Linux":
        try:
            info = platform.freedesktop_os_release()
            return info.get("PRETTY_NAME") or info.get("NAME", "Linux")
        except (OSError, AttributeError):
            return "Linux"
    return f"{platform.system()} {platform.release()}"


def run_local(warn: int, crit: int, mounts: Optional[list[str]] = None) -> dict:
    """Python-native local checks (disk + reboot flag). Works on Linux, Windows, macOS."""
    checks = disk_checks(mounts or discover_mounts(), warn, crit)
    checks.append(reboot_check())
    status, code = overall(checks)
    return {
        "tool": "healthcheck.py",
        "version": __version__,
        "host": socket.gethostname(),
        "os": os_description(),
        "timestamp": utc_now(),
        "status": status,
        "exit_code": code,
        "thresholds": {"warn_pct": warn, "crit_pct": crit},
        "checks": checks,
    }


# --------------------------------------------------------------- remote checks

def _ssh_client_factory():
    import paramiko  # imported lazily: only needed for remote hosts
    return paramiko.SSHClient()


def run_remote(host: HostSpec, client_factory: Callable[[], Any] = _ssh_client_factory) -> dict:
    """Run the host's health script over SSH and return its parsed JSON report."""
    import paramiko

    client = client_factory()
    try:
        client.load_system_host_keys()
        if host.strict_host_key:
            client.set_missing_host_key_policy(paramiko.RejectPolicy())
        else:
            client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
        password = os.environ.get(host.password_env) if host.password_env else None
        client.connect(
            hostname=host.address,
            port=int(host.port),
            username=host.user or None,
            key_filename=host.key_file,
            password=password,
            timeout=host.timeout,
            banner_timeout=host.timeout,
            auth_timeout=host.timeout,
            look_for_keys=host.key_file is None and password is None,
        )
        _stdin, stdout, stderr = client.exec_command(host.effective_command, timeout=host.timeout)
        out = stdout.read().decode("utf-8", errors="replace")
        err = stderr.read().decode("utf-8", errors="replace")
        exit_code = stdout.channel.recv_exit_status()
    finally:
        client.close()

    report = parse_report(out)
    if report is None:
        raise RuntimeError(
            f"no JSON report in output (exit {exit_code}): {(err or out).strip()[:300]}"
        )
    report.setdefault("exit_code", exit_code)
    return report


def parse_report(text: str) -> Optional[dict]:
    """Find the JSON object in a script's stdout (tolerates banners/MOTD before it)."""
    text = text.strip()
    if not text:
        return None
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else None
    except json.JSONDecodeError:
        pass
    start = text.find("{")
    while start != -1:
        try:
            obj, _ = json.JSONDecoder().raw_decode(text[start:])
            if isinstance(obj, dict):
                return obj
        except json.JSONDecodeError:
            pass
        start = text.find("{", start + 1)
    return None


def check_host(host: HostSpec, warn: int, crit: int,
               remote_fn: Callable[[HostSpec], dict] = run_remote,
               local_paths: Optional[list[str]] = None) -> dict:
    """Run one host and normalise the outcome (never raises)."""
    try:
        if host.local:
            report = run_local(warn, crit, mounts=local_paths)
        else:
            report = remote_fn(host)
        status = str(report.get("status", "unknown"))
        return {
            "name": host.name,
            "address": host.address or "local",
            "status": status if status in SEVERITY else "unknown",
            "report": report,
        }
    except Exception as exc:  # noqa: BLE001 - one bad host must not stop the run
        LOG.warning("host %s failed: %s", host.name, exc)
        return {
            "name": host.name,
            "address": host.address or "local",
            "status": "unreachable",
            "error": f"{type(exc).__name__}: {exc}",
        }


def build_report(results: list[dict]) -> dict:
    summary = {"total": len(results), "ok": 0, "warning": 0, "critical": 0, "unreachable": 0, "unknown": 0}
    worst = 0
    for r in results:
        st = r["status"]
        key = st if st in summary else "unknown"
        if st == "error":
            key = "unreachable"
        summary[key] += 1
        worst = max(worst, SEVERITY.get(st, 0))
    return {
        "generated_at": utc_now(),
        "tool": "healthcheck.py",
        "version": __version__,
        "status": STATUS_BY_RANK[worst],
        "exit_code": worst,
        "summary": summary,
        "hosts": results,
    }


def failing_hosts(report: dict, notify_on: str = "critical") -> list[dict]:
    threshold = SEVERITY[notify_on]
    return [h for h in report["hosts"] if SEVERITY.get(h["status"], 0) >= threshold]


def problem_lines(host: dict) -> list[str]:
    if "error" in host:
        return [host["error"]]
    checks = host.get("report", {}).get("checks", [])
    return [f"{c['name']}: {c['status']} - {c.get('message', '')}"
            for c in checks if SEVERITY.get(c.get("status"), 0) > 0]


# --------------------------------------------------------------- notifications

def _post_json(url: str, payload: dict, headers: Optional[dict] = None,
               method: str = "POST", timeout: int = 15) -> tuple[int, Any]:
    body = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=body, method=method,
                                 headers={"Content-Type": "application/json", **(headers or {})})
    with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310 - https URLs from config
        raw = resp.read().decode("utf-8") or "null"
        try:
            return resp.status, json.loads(raw)
        except json.JSONDecodeError:
            return resp.status, raw


def format_summary(report: dict, failing: list[dict]) -> str:
    s = report["summary"]
    lines = [
        f"Health check {report['status'].upper()}: {len(failing)} of {s['total']} host(s) need attention "
        f"(ok {s['ok']}, warning {s['warning']}, critical {s['critical']}, unreachable {s['unreachable']})",
    ]
    for h in failing:
        lines.append(f"- {h['name']} [{h['status']}]")
        lines.extend(f"    {p}" for p in problem_lines(h)[:10])
    return "\n".join(lines)


def notify_slack(webhook_url: str, report: dict, failing: list[dict]) -> bool:
    text = format_summary(report, failing)
    payload = {
        "text": text.splitlines()[0],
        "blocks": [
            {"type": "section", "text": {"type": "mrkdwn", "text": f"*{text.splitlines()[0]}*"}},
            {"type": "section", "text": {"type": "mrkdwn",
                                         "text": "```" + "\n".join(text.splitlines()[1:])[:2900] + "```"}},
        ],
    }
    try:
        status, _ = _post_json(webhook_url, payload)
        LOG.info("Slack notification sent (HTTP %s)", status)
        return 200 <= status < 300
    except (urllib.error.URLError, OSError) as exc:
        LOG.error("Slack notification failed: %s", exc)
        return False


GITHUB_API = "https://api.github.com"


def open_github_issue(repo: str, token: str, report: dict, failing: list[dict],
                      label: str = "health-check", api: str = GITHUB_API) -> Optional[str]:
    """Open an issue, or comment on the existing open one with the same title.

    Returns the issue URL, or None on failure.
    """
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": f"it-automation-toolkit-healthcheck/{__version__}",
    }
    names = ", ".join(sorted(h["name"] for h in failing))
    title = f"Health check {report['status']}: {names}"[:240]
    body = (
        format_summary(report, failing)
        + "\n\n<details><summary>Full JSON report</summary>\n\n```json\n"
        + json.dumps(report, indent=2)[:60000]
        + "\n```\n</details>\n\n_Opened automatically by healthcheck.py_"
    )
    try:
        status, existing = _post_json(
            f"{api}/repos/{repo}/issues?state=open&labels={label}&per_page=50",
            None, headers, method="GET")
        if isinstance(existing, list):
            for issue in existing:
                if issue.get("title") == title and "pull_request" not in issue:
                    _post_json(f"{api}/repos/{repo}/issues/{issue['number']}/comments",
                               {"body": body}, headers)
                    LOG.info("Commented on existing issue %s", issue.get("html_url"))
                    return issue.get("html_url")
        status, created = _post_json(f"{api}/repos/{repo}/issues",
                                     {"title": title, "body": body, "labels": [label]}, headers)
        url = created.get("html_url") if isinstance(created, dict) else None
        LOG.info("Created GitHub issue %s (HTTP %s)", url, status)
        return url
    except (urllib.error.URLError, OSError) as exc:
        LOG.error("GitHub issue creation failed: %s", exc)
        return None


# ------------------------------------------------------------------------- CLI

def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_args(argv: Optional[list[str]] = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Aggregate health checks from local and SSH hosts.")
    p.add_argument("-i", "--inventory", help="hosts inventory YAML")
    p.add_argument("--local", action="store_true", help="also check the machine running this script")
    p.add_argument("--warn", type=int, default=80, help="disk used %% warning threshold (local checks)")
    p.add_argument("--crit", type=int, default=90, help="disk used %% critical threshold (local checks)")
    p.add_argument("--path", action="append", dest="paths", metavar="PATH",
                   help="filesystem/drive to check locally (repeatable; default: auto-discover)")
    p.add_argument("-o", "--output", help="write the JSON report to this file")
    p.add_argument("--workers", type=int, default=8, help="parallel SSH sessions")
    p.add_argument("--slack-webhook", default=os.environ.get("SLACK_WEBHOOK_URL"),
                   help="Slack incoming webhook URL (default: $SLACK_WEBHOOK_URL)")
    p.add_argument("--github-repo", default=os.environ.get("HEALTHCHECK_GITHUB_REPO"),
                   help="owner/repo to open issues in (token from $GITHUB_TOKEN)")
    p.add_argument("--notify-on", choices=["warning", "critical"], default="critical",
                   help="minimum host status that triggers notifications")
    p.add_argument("--quiet", action="store_true", help="do not print the report to stdout")
    p.add_argument("-v", "--verbose", action="store_true")
    p.add_argument("--version", action="version", version=__version__)
    args = p.parse_args(argv)
    if not args.inventory and not args.local:
        p.error("give --inventory and/or --local")
    if not 0 <= args.warn < args.crit <= 100:
        p.error("thresholds must satisfy 0 <= warn < crit <= 100")
    return args


def main(argv: Optional[list[str]] = None,
         remote_fn: Callable[[HostSpec], dict] = run_remote) -> int:
    try:
        args = parse_args(argv)
    except SystemExit as exc:
        return 3 if exc.code not in (0, None) else 0
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(levelname)s %(message)s", stream=sys.stderr)

    hosts: list[HostSpec] = []
    if args.inventory:
        try:
            hosts = load_inventory(args.inventory)
        except InventoryError as exc:
            LOG.error("%s", exc)
            return 3
    if args.local and not any(h.local for h in hosts):
        hosts.insert(0, HostSpec(name="localhost", local=True))

    with ThreadPoolExecutor(max_workers=max(1, args.workers)) as pool:
        results = list(pool.map(lambda h: check_host(h, args.warn, args.crit, remote_fn, args.paths), hosts))

    report = build_report(results)
    failing = failing_hosts(report, args.notify_on)
    notifications: dict[str, Any] = {}
    if failing:
        if args.slack_webhook:
            notifications["slack"] = notify_slack(args.slack_webhook, report, failing)
        token = os.environ.get("GITHUB_TOKEN")
        if args.github_repo:
            if token:
                notifications["github_issue"] = open_github_issue(args.github_repo, token, report, failing)
            else:
                LOG.error("--github-repo given but GITHUB_TOKEN is not set")
                notifications["github_issue"] = None
    report["notifications"] = notifications

    text = json.dumps(report, indent=2)
    if args.output:
        Path(args.output).write_text(text + "\n", encoding="utf-8")
        LOG.info("report written to %s", args.output)
    if not args.quiet:
        print(text)
    return report["exit_code"]


if __name__ == "__main__":
    sys.exit(main())
