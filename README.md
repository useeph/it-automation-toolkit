# IT Automation Toolkit

[![CI](https://github.com/useeph/it-automation-toolkit/actions/workflows/ci.yml/badge.svg)](https://github.com/useeph/it-automation-toolkit/actions/workflows/ci.yml)

Scripts for three everyday sysadmin jobs, written for both Windows and Linux, plus a Python
aggregator and an n8n workflow that raise alerts when something breaks:

| Task | Windows (PowerShell 5.1 / 7) | Linux (Bash) |
|---|---|---|
| **Onboard a user**: account, random password, groups, home/share folders with restricted permissions, dry-run, CSV bulk mode | `windows/New-OnboardUser.ps1` | `linux/onboard_user.sh` |
| **Software inventory** to CSV/JSON | `windows/Get-SoftwareInventory.ps1` (64- and 32-bit uninstall registry keys) | `linux/software_inventory.sh` (dpkg or rpm) |
| **Health check**: disk thresholds, pending updates, reboot pending, JSON output, non-zero exit code | `windows/Test-SystemHealth.ps1` (Windows Update COM API and registry flags) | `linux/health_check.sh` (df, apt/dnf, reboot-required) |

On top of those:

* **`python/healthcheck.py`** runs the checks on the local machine, or on many hosts over SSH
  (paramiko, using a YAML inventory). It merges the results into one JSON report and, when a host
  fails, **posts to Slack** and/or **opens a GitHub issue**. If an open issue already has the same
  title it adds a comment instead of opening a duplicate.
* **`n8n/health_check_workflow.json`** is the same alerting loop as a no-code workflow:
  Schedule, then SSH, then Parse, then IF failed, then a GitHub issue and a Slack message.
* **CI** (GitHub Actions) runs ShellCheck, Linux integration tests in Ubuntu and Rocky containers,
  PSScriptAnalyzer and Pester on Windows PowerShell 5.1, PowerShell 7 and pwsh on Linux, pytest on
  Linux and Windows, and a check that the n8n workflow is up to date.

All scripts use the same exit codes: **0 = OK, 1 = warning, 2 = critical, 3 = usage/script error**.
The JSON reports from the Bash, PowerShell and Python tools all have the same shape
(`host`, `status`, `exit_code`, `checks[]`), so any of them can feed the aggregator or n8n.

---

## Repository layout

```
it-automation-toolkit/
├── windows/
│   ├── ITToolkit.psm1              # shared, mockable functions (all logic lives here)
│   ├── New-OnboardUser.ps1         # SupportsShouldProcess (-WhatIf/-Confirm), -CsvPath bulk mode
│   ├── Get-SoftwareInventory.ps1   # -Format Csv|Json|Object
│   ├── Test-SystemHealth.ps1       # JSON + exit code
│   ├── PSScriptAnalyzerSettings.psd1
│   └── tests/
│       ├── ITToolkit.Tests.ps1     # Pester 5, every OS call mocked
│       └── Invoke-Tests.ps1        # analyzer + Pester runner (local and CI)
├── linux/
│   ├── onboard_user.sh             # --dry-run, --csv, --create-groups, --password-file
│   ├── software_inventory.sh       # --format csv|json
│   ├── health_check.sh             # --warn/--crit, --security-crit, --refresh
│   └── tests/container_test.sh     # 35 assertions; refuses to run outside a container
├── python/
│   ├── healthcheck.py              # aggregator: local + SSH, Slack, GitHub issues
│   ├── hosts.example.yaml
│   ├── requirements*.txt, pyproject.toml
│   └── tests/test_healthcheck.py   # pytest, no real network/SSH
├── n8n/
│   ├── health_check_workflow.json  # import this into n8n
│   ├── build_workflow.py           # generates the JSON (keeps the embedded JS readable)
│   └── test_parse_node.js          # runs the workflow's Code node against real samples
├── examples/
│   ├── new_users.csv / new_users_windows.csv
│   └── ssh-demo/                   # docker compose: aggregator -> 2 SSH targets + 1 offline host
├── scripts/capture_samples.sh      # regenerates docs/samples from throwaway containers
├── docs/samples/                   # real outputs (see below)
└── .github/workflows/ci.yml
```

---

## Windows

Requirements: Windows PowerShell 5.1 or PowerShell 7+. Onboarding needs an elevated session
(`-WhatIf` does not). The health check and inventory scripts only read; they change nothing.

```powershell
# Preview what onboarding would do. Nothing is changed.
.\windows\New-OnboardUser.ps1 -UserName jdoe -FullName 'Jane Doe' -Group Users,'Remote Desktop Users' -WhatIf

# Real run (elevated): random 16-char password, must change at next logon,
# C:\Users\Home\jdoe and C:\Shares\jdoe restricted to jdoe + Administrators + SYSTEM
.\windows\New-OnboardUser.ps1 -UserName jdoe -FullName 'Jane Doe' -Group Users

# Bulk mode. Initial passwords go to a CSV you must protect, then delete.
.\windows\New-OnboardUser.ps1 -CsvPath .\examples\new_users_windows.csv -CredentialOutputPath D:\secure\initial.csv

# Software inventory
.\windows\Get-SoftwareInventory.ps1 -Format Csv  -OutputPath .\inventory.csv
.\windows\Get-SoftwareInventory.ps1 -Format Json -IncludeCurrentUser

# Health check: JSON on stdout, exit code 0/1/2/3
powershell.exe -NoProfile -File .\windows\Test-SystemHealth.ps1 -WarnFreePercent 20 -CritFreePercent 10
echo $LASTEXITCODE
```

Design notes:

* **Passwords** come from `System.Security.Cryptography.RandomNumberGenerator`, using rejection
  sampling and a Fisher-Yates shuffle. Each one is guaranteed to contain an upper-case letter, a
  lower-case letter, a digit and a symbol, and look-alike characters (`0 O 1 l I`) are excluded.
  The password stays a `SecureString` until it is shown once or written to `-CredentialOutputPath`.
* **ACLs**: inheritance is turned off and only the user, Administrators (`S-1-5-32-544`) and
  SYSTEM (`S-1-5-18`) get access. These are referenced by well-known SID, so the script also works
  on non-English Windows.
* **Pending updates** are read from the Windows Update Agent COM API
  (`Microsoft.Update.Session`, `IsInstalled=0 and Type='Software' and IsHidden=0`). The search uses
  the cached scan (`Online = $false`) so it finishes in seconds.
* **Reboot pending** is detected from `Component Based Servicing\RebootPending`,
  `WindowsUpdate\Auto Update\RebootRequired` and `PendingFileRenameOperations`.
* **Testability**: the scripts are thin wrappers around `ITToolkit.psm1`. Every call that touches
  the OS (`Get-ItemProperty`, `Get-CimInstance`, `Test-Path`, `New-LocalUser`,
  `Invoke-ITUpdateSearch`, ...) is a separate command that Pester can mock. That is why the same
  54 tests run on Windows PowerShell 5.1, PowerShell 7 and pwsh on Linux.

Run the tests:

```powershell
./windows/tests/Invoke-Tests.ps1            # installs Pester 5 + PSScriptAnalyzer for the current user if missing
```
```bash
# or without installing anything on your machine:
docker run --rm -v "$PWD:/src" -w /src mcr.microsoft.com/powershell:7.5-ubuntu-24.04 pwsh -File windows/tests/Invoke-Tests.ps1
```

## Linux

Requirements: bash 4+, coreutils, and `apt-get` or `dnf`/`yum`. `onboard_user.sh` needs root
unless you pass `--dry-run`.

```bash
# Onboarding: preview, then for real
sudo linux/onboard_user.sh --username jdoe --full-name "Jane Doe" --groups devs,support --create-groups --dry-run
sudo linux/onboard_user.sh --username jdoe --full-name "Jane Doe" --groups devs,support --create-groups \
     --password-file /root/initial-passwords.csv
sudo linux/onboard_user.sh --csv examples/new_users.csv --password-file /root/initial-passwords.csv

# Inventory
linux/software_inventory.sh --format csv --output inventory.csv
linux/software_inventory.sh --format json

# Health check (no root needed; apt is only simulated)
linux/health_check.sh --warn 80 --crit 90 --pretty; echo "exit: $?"
linux/health_check.sh --refresh --security-crit   # refresh metadata; security updates = critical
```

What onboarding does: it validates the name, runs `useradd -m` with a comment, shell and groups,
generates a random 20-character password, sets it with `chpasswd` and forces a change at first
login (`chage -d 0`). It then creates `/srv/shares/<user>` owned by the user with mode `0700`, plus
a default ACL if `setfacl` exists. The initial password goes to a `0600` file or is printed once.

Run the integration tests in a throwaway container. They create real users, so the script
refuses to run outside a container:

```bash
docker run --rm -v "$PWD:/toolkit:ro" rockylinux:9 bash /toolkit/linux/tests/container_test.sh
docker run --rm -v "$PWD:/toolkit:ro" ubuntu:24.04 bash -c \
  'apt-get update -qq && apt-get install -y -qq python3 >/dev/null; bash /toolkit/linux/tests/container_test.sh'
docker run --rm -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:v0.11.0 -x linux/*.sh
```

## Python aggregator

```bash
cd python
pip install -r requirements.txt          # paramiko, PyYAML
cp hosts.example.yaml hosts.yaml         # edit addresses/users
python healthcheck.py --local                               # this machine only
python healthcheck.py -i hosts.yaml -o report.json          # all hosts over SSH

# Alerting (only fires when at least one host reaches --notify-on, default "critical")
export SLACK_WEBHOOK_URL=https://hooks.slack.com/services/...
export GITHUB_TOKEN=ghp_...              # fine-grained token with "Issues: read and write" on the alerts repo
python healthcheck.py -i hosts.yaml --github-repo myorg/ops-alerts --notify-on warning
```

* Remote Linux hosts need the toolkit at `/opt/it-automation-toolkit`. Remote Windows hosts need
  the OpenSSH Server feature and the toolkit at `C:\it-automation-toolkit`. You can override the
  command per host with `command:`.
* SSH host keys are checked strictly by default (`RejectPolicy` plus `known_hosts`). Set
  `strict_host_key: false` only in labs.
* Passwords are never stored in the inventory. `password_env:` names an environment variable to
  read the password from.
* A host that cannot be reached is reported as `unreachable` (counted as critical) and does not
  stop the run. Hosts are checked in parallel (`--workers`).

Tests: `pip install -r requirements-dev.txt && pytest` (37 tests, 86% coverage, all network and SSH calls mocked).

### SSH demo (all containers)

`examples/ssh-demo` starts an Ubuntu and a Rocky SSH target with the toolkit installed, plus a
runner container that creates a throwaway key, pins the targets' host keys and runs the aggregator
against them and a host that does not exist:

```bash
docker compose -f examples/ssh-demo/docker-compose.yml up --build --abort-on-container-exit --exit-code-from runner
docker compose -f examples/ssh-demo/docker-compose.yml down -v
```

## n8n setup

1. In n8n, go to **Workflows → Import from File** and pick `n8n/health_check_workflow.json`.
2. Create three credentials and select them in the matching nodes (the IDs in the file are
   placeholders):
   * **SSH (Private Key)** for *Run health_check.sh over SSH*: host, port, user (for example a
     dedicated `svc-health` account) and that user's private key. On the target, clone this repo to
     `/opt/it-automation-toolkit`. To check many hosts, point this node at a monitoring box and
     change the command to `python3 /opt/it-automation-toolkit/python/healthcheck.py -i hosts.yaml --quiet -o /dev/stdout`.
     The Code node understands both report formats.
   * **GitHub API** for *Create GitHub issue*: a fine-grained personal access token with
     **Issues: Read and write** on the alerts repository. Set `owner` and `repository` in the node.
   * **Slack API** for *Post to Slack*: create a Slack app, add the `chat:write` bot scope, install
     it in the workspace, paste the **Bot User OAuth Token** (`xoxb-…`), and invite the bot to
     `#ops-alerts` (or change the channel in the node).
3. Change the schedule if needed (default cron `0 */4 * * *`). In the Code node, set
   `NOTIFY_ON = 'warning'` if warnings should alert too. Then activate the workflow.

The SSH node is set to *continue on error*, so exit codes 1 and 2 from `health_check.sh` still
reach the parser. Output that cannot be parsed (missing script, permission denied) is treated as
a failure and raises an alert.

How the workflow was checked: it was imported into n8n 3.7.6 in a container with
`n8n import:workflow`, and the Code node's JavaScript was run against the real sample reports
(`n8n/test_parse_node.js`, see `docs/samples/n8n_validation.txt`). The Slack and GitHub nodes were
**not** run against live services.

---

## Sample outputs

Everything in [`docs/samples/`](docs/samples) is real output, regenerated with
`bash scripts/capture_samples.sh`. Every sample was produced inside a disposable Docker container
(ubuntu:24.04, rockylinux:9, python:3.12-slim, mcr.microsoft.com/powershell, n8nio/n8n). None
of it comes from a workstation.

| File | What it shows |
|---|---|
| `linux_health_ubuntu.json`, `linux_health_rocky.json` | `health_check.sh` against real apt/dnf metadata (both exit 1 because of pending updates) |
| `linux_inventory_ubuntu.csv`, `linux_inventory_rocky.json` | dpkg and rpm inventories |
| `linux_onboard_ubuntu.txt` | dry-run, then real CSV onboarding, then `id`/`stat`/`chage` proving the result |
| `linux_tests_ubuntu.txt`, `linux_tests_rocky.txt` | 35/35 integration assertions on each distro |
| `shellcheck.txt` | no findings |
| `pester_pwsh_linux.txt` | PSScriptAnalyzer clean, 54/54 Pester tests on pwsh 7.5 (Linux, mocked) |
| `pytest.txt` | 37 tests, coverage report |
| `python_local_report.json` | `healthcheck.py --local` inside a container |
| `python_ssh_demo_report.json`, `ssh_demo_compose.log` | aggregator over real SSH to Ubuntu and Rocky containers, plus one unreachable host |
| `n8n_validation.txt` | workflow import into n8n and the Code-node test |

Excerpt from `linux_health_rocky.json`:

```json
{
    "tool": "health_check.sh",
    "host": "demo-rocky",
    "os": "Rocky Linux 9.9 (Blue Onyx)",
    "status": "warning",
    "exit_code": 1,
    "checks": [
        { "name": "disk:/", "status": "ok", "message": "/ is 4% used (warn 80%, crit 90%)", "...": "..." },
        { "name": "updates", "status": "warning", "message": "29 pending update(s), 23 security",
          "manager": "dnf", "pending": 29, "security": 23 },
        { "name": "reboot", "status": "unknown",
          "message": "cannot determine reboot state (no flag file, needs-restarting not installed)" }
    ]
}
```

Summary of `python_ssh_demo_report.json` (exit code 2 because one host is unreachable):

```
summary: total 3, ok 0, warning 2, critical 0, unreachable 1
ubuntu-target  warning      updates: 6 pending update(s), 6 security
rocky-target   warning      updates: 30 pending update(s), 21 security
offline-host   unreachable  gaierror: [Errno -2] Name or service not known
```

Windows scripts were syntax-checked with the PowerShell parser on Windows PowerShell 5.1, and
`New-OnboardUser.ps1` was run with `-WhatIf` only. No Windows sample output is committed. The
Windows logic is covered by the mocked Pester suite, which CI runs on `windows-latest` under both
5.1 and 7.

---

## Security notes

* Initial passwords are random, shown or stored once, and must be changed at first logon.
  Credential files are created `0600` on Linux, and `*creds*.csv` is git-ignored.
* Tokens and webhooks come only from environment variables or n8n credentials, never from files
  in this repo.
* The health check and inventory scripts are read-only. Onboarding supports `-WhatIf` and
  `--dry-run`.

## What I learned

_To fill in honestly. Topic ideas to write about:_

- [ ] `SupportsShouldProcess` / `-WhatIf`, and why preference variables don't cross module boundaries
- [ ] Designing PowerShell code for Pester mocking (thin scripts, mockable wrappers around COM/CIM/registry)
- [ ] Differences between Windows PowerShell 5.1 and PowerShell 7 (StrictMode, `$IsWindows`, module availability)
- [ ] Windows Update Agent COM API and the different "reboot pending" indicators
- [ ] NTFS ACLs: inheritance, well-known SIDs
- [ ] apt vs dnf: simulating upgrades, counting security updates, `needs-restarting`
- [ ] Writing ShellCheck-clean Bash; exit-code conventions for monitoring
- [ ] paramiko host-key policies and SSH automation safety
- [ ] GitHub REST API (issues, deduplication) and Slack incoming webhooks / bot tokens
- [ ] n8n: credentials, the SSH node, Code-node data shapes, IF branching
- [ ] Testing destructive scripts safely with disposable containers
- [ ] GitHub Actions matrices across Windows/Linux and shells

## License

MIT, see [LICENSE](LICENSE).
