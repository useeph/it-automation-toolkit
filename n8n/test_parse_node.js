// Runs the "Parse JSON report" Code-node script from the workflow against real
// sample outputs in docs/samples, outside n8n.  Usage: node n8n/test_parse_node.js
const fs = require('fs');
const path = require('path');
const assert = require('assert');

const root = path.join(__dirname, '..');
const wf = JSON.parse(fs.readFileSync(path.join(__dirname, 'health_check_workflow.json'), 'utf8'));
const code = wf.nodes.find(n => n.name === 'Parse JSON report').parameters.jsCode;

function runNode(items) {
  const $input = { all: () => items.map(json => ({ json })) };
  return new Function('$input', code)($input);
}
const sample = f => fs.readFileSync(path.join(root, 'docs', 'samples', f), 'utf8');

// 1. single-host report with warnings only -> no alert at NOTIFY_ON = 'critical'
let [r] = runNode([{ stdout: sample('linux_health_rocky.json'), stderr: '', code: 1 }]);
assert.strictEqual(r.json.failed, false);
assert.strictEqual(r.json.status, 'warning');

// 2. aggregated healthcheck.py report with an unreachable host -> alert
[r] = runNode([{ stdout: sample('python_ssh_demo_report.json'), stderr: '', code: 2 }]);
assert.strictEqual(r.json.failed, true);
assert.match(r.json.hostNames, /offline-host/);
assert.match(r.json.summary, /unreachable/);

// 3. garbage output (e.g. script missing) -> alert with the error
[r] = runNode([{ stdout: '', stderr: 'bash: /opt/x/health_check.sh: No such file or directory', code: 127 }]);
assert.strictEqual(r.json.failed, true);
assert.match(r.json.summary, /No such file/);

console.log('n8n Parse JSON report node: 3 scenarios passed');
console.log('example alert text:\n' + r.json.summary);
