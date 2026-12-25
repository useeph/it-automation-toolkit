"""Generates n8n/health_check_workflow.json.

The workflow is kept as Python so the embedded JavaScript and the JSON stay readable
and valid. Run:  python n8n/build_workflow.py
"""

import json
from pathlib import Path

PARSE_JS = r"""
// Parse the JSON printed by health_check.sh / Test-SystemHealth.ps1 / healthcheck.py
// and decide whether to alert. NOTIFY_ON: 'warning' or 'critical'.
const NOTIFY_ON = 'critical';
const rank = { ok: 0, unknown: 0, warning: 1, critical: 2, unreachable: 2, error: 2 };

return $input.all().map(item => {
  const ssh = item.json;
  let report;
  try {
    const text = String(ssh.stdout || '');
    report = JSON.parse(text.slice(text.indexOf('{')));
  } catch (e) {
    report = { status: 'error', host: 'unknown', checks: [],
               error: `could not parse output (exit ${ssh.code}): ${String(ssh.stderr || ssh.stdout || '').slice(0, 300)}` };
  }

  // healthcheck.py aggregates many hosts; the shell/PowerShell scripts report one
  const hosts = Array.isArray(report.hosts)
    ? report.hosts.map(h => ({ name: h.name, status: h.status, checks: (h.report || {}).checks || [], error: h.error }))
    : [{ name: report.host, status: report.status, checks: report.checks || [], error: report.error }];

  const failing = hosts.filter(h => (rank[h.status] ?? 0) >= rank[NOTIFY_ON]);
  const lines = [];
  for (const h of failing) {
    lines.push(`- ${h.name} [${h.status}]`);
    if (h.error) lines.push(`    ${h.error}`);
    for (const c of h.checks.filter(c => (rank[c.status] ?? 0) > 0)) {
      lines.push(`    ${c.name}: ${c.status} - ${c.message}`);
    }
  }

  return {
    json: {
      failed: failing.length > 0,
      status: report.status,
      exitCode: ssh.code,
      hostNames: failing.map(h => h.name).join(', '),
      summary: lines.join('\n'),
      report,
    },
  };
});
""".strip()

workflow = {
    "name": "IT Toolkit - Scheduled Health Check",
    "nodes": [
        {
            "parameters": {
                "rule": {"interval": [{"field": "cronExpression", "expression": "0 */4 * * *"}]}
            },
            "id": "5f0c1c4e-2a6b-4f1e-9d3a-1b2c3d4e5f01",
            "name": "Every 4 hours",
            "type": "n8n-nodes-base.scheduleTrigger",
            "typeVersion": 1.2,
            "position": [0, 300],
        },
        {
            "parameters": {
                "authentication": "privateKey",
                "command": "bash /opt/it-automation-toolkit/linux/health_check.sh --warn 80 --crit 90",
                "cwd": "/",
            },
            "id": "5f0c1c4e-2a6b-4f1e-9d3a-1b2c3d4e5f02",
            "name": "Run health_check.sh over SSH",
            "type": "n8n-nodes-base.ssh",
            "typeVersion": 1,
            "position": [240, 300],
            "credentials": {"sshPrivateKey": {"id": "REPLACE_ME", "name": "SSH - monitored host"}},
            # health_check.sh exits 1/2 on warnings/critical; keep going so we can alert
            "onError": "continueRegularOutput",
        },
        {
            "parameters": {"jsCode": PARSE_JS},
            "id": "5f0c1c4e-2a6b-4f1e-9d3a-1b2c3d4e5f03",
            "name": "Parse JSON report",
            "type": "n8n-nodes-base.code",
            "typeVersion": 2,
            "position": [480, 300],
        },
        {
            "parameters": {
                "conditions": {
                    "options": {"caseSensitive": True, "leftValue": "", "typeValidation": "strict"},
                    "conditions": [
                        {
                            "id": "8a1d2c3b-0000-4000-8000-000000000001",
                            "leftValue": "={{ $json.failed }}",
                            "rightValue": "",
                            "operator": {"type": "boolean", "operation": "true", "singleValue": True},
                        }
                    ],
                    "combinator": "and",
                },
                "options": {},
            },
            "id": "5f0c1c4e-2a6b-4f1e-9d3a-1b2c3d4e5f04",
            "name": "Check failed?",
            "type": "n8n-nodes-base.if",
            "typeVersion": 2,
            "position": [720, 300],
        },
        {
            "parameters": {
                "owner": "YOUR_GITHUB_OWNER",
                "repository": "YOUR_ALERTS_REPO",
                "title": "=Health check {{ $json.status }}: {{ $json.hostNames }}",
                "body": "=Automated health check from n8n detected problems:\n\n```\n{{ $json.summary }}\n```\n\n<details><summary>Full report</summary>\n\n```json\n{{ JSON.stringify($json.report, null, 2) }}\n```\n</details>",
                "additionalParameters": {"labels": [{"label": "health-check"}]},
            },
            "id": "5f0c1c4e-2a6b-4f1e-9d3a-1b2c3d4e5f05",
            "name": "Create GitHub issue",
            "type": "n8n-nodes-base.github",
            "typeVersion": 1,
            "position": [980, 200],
            "credentials": {"githubApi": {"id": "REPLACE_ME", "name": "GitHub - alerts"}},
        },
        {
            "parameters": {
                "authentication": "accessToken",
                "select": "channel",
                "channelId": {"__rl": True, "value": "#ops-alerts", "mode": "name"},
                "text": "=:rotating_light: *Health check {{ $json.status }}* on {{ $json.hostNames }}\n```{{ $json.summary }}```",
                "otherOptions": {},
            },
            "id": "5f0c1c4e-2a6b-4f1e-9d3a-1b2c3d4e5f06",
            "name": "Post to Slack",
            "type": "n8n-nodes-base.slack",
            "typeVersion": 2.2,
            "position": [980, 400],
            "credentials": {"slackApi": {"id": "REPLACE_ME", "name": "Slack - alerts bot"}},
        },
        {
            "parameters": {},
            "id": "5f0c1c4e-2a6b-4f1e-9d3a-1b2c3d4e5f07",
            "name": "All healthy",
            "type": "n8n-nodes-base.noOp",
            "typeVersion": 1,
            "position": [980, 600],
        },
    ],
    "connections": {
        "Every 4 hours": {"main": [[{"node": "Run health_check.sh over SSH", "type": "main", "index": 0}]]},
        "Run health_check.sh over SSH": {"main": [[{"node": "Parse JSON report", "type": "main", "index": 0}]]},
        "Parse JSON report": {"main": [[{"node": "Check failed?", "type": "main", "index": 0}]]},
        "Check failed?": {
            "main": [
                [
                    {"node": "Create GitHub issue", "type": "main", "index": 0},
                    {"node": "Post to Slack", "type": "main", "index": 0},
                ],
                [{"node": "All healthy", "type": "main", "index": 0}],
            ]
        },
    },
    "active": False,
    "settings": {"executionOrder": "v1"},
    "pinData": {},
    "meta": {"templateCredsSetupCompleted": False},
    "tags": [],
}

if __name__ == "__main__":
    out = Path(__file__).with_name("health_check_workflow.json")
    out.write_text(json.dumps(workflow, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(f"wrote {out.name}")
