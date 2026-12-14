import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const actionYml = fs.readFileSync(new URL('../action.yml', import.meta.url), 'utf8');
const fakeArchive = 'not a vault archive';

function extractInstallStep() {
  const lines = actionYml.split('\n');
  const start = lines.findIndex((line) => /^\s*- name: Install Vault CLI\s*$/.test(line));
  const runAt = lines.findIndex((line, i) => i > start && /^\s*run: \|\s*$/.test(line));
  const runIndent = lines[runAt].match(/^\s*/)[0].length;
  const body = [];
  for (const line of lines.slice(runAt + 1)) {
    if (line.trim() !== '' && line.match(/^\s*/)[0].length <= runIndent) break;
    body.push(line.slice(runIndent + 2));
  }
  return body.join('\n');
}

function hostTool(name) {
  try {
    return execFileSync('sh', ['-c', `command -v ${name}`], { encoding: 'utf8' }).trim();
  } catch {
    return null;
  }
}

function runInstallStep({ script, checksumTool }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'install-vault-'));
  const bin = path.join(dir, 'bin');
  fs.mkdirSync(bin);

  for (const tool of ['uname', 'tr', 'mkdir', 'chmod', 'rm', checksumTool]) {
    fs.symlinkSync(hostTool(tool), path.join(bin, tool));
  }
  fs.writeFileSync(
    path.join(bin, 'curl'),
    [
      '#!/bin/sh',
      'case "$*" in *--version*) exit 0 ;; esac',
      'while [ $# -gt 0 ]; do',
      '  if [ "$1" = "-o" ]; then out="$2"; fi',
      '  shift',
      'done',
      `printf '%s' '${fakeArchive}' > "$out"`,
      ''
    ].join('\n'),
    { mode: 0o755 }
  );
  fs.writeFileSync(
    path.join(bin, 'unzip'),
    [
      '#!/bin/sh',
      `echo "$@" >> "${dir}/unzip.log"`,
      'printf \'#!/bin/sh\\necho stub vault\\n\' > vault',
      ''
    ].join('\n'),
    { mode: 0o755 }
  );

  const scriptPath = path.join(dir, 'step.sh');
  fs.writeFileSync(scriptPath, script);
  const result = spawnSync(hostTool('bash'), ['--noprofile', '--norc', '-eo', 'pipefail', scriptPath], {
    encoding: 'utf8',
    env: {
      PATH: bin,
      RUNNER_TEMP: path.join(dir, 'runner-temp'),
      GITHUB_PATH: path.join(dir, 'github-path'),
      VAULT_VERSION: '1.20.4'
    }
  });

  return {
    status: result.status,
    output: `${result.stdout}${result.stderr}`,
    unzipCalled: fs.existsSync(path.join(dir, 'unzip.log')),
    extracted: fs.existsSync(path.join(dir, 'runner-temp', 'vault', 'vault'))
  };
}

const matchingHash = createHash('sha256').update(fakeArchive).digest('hex');
const supportedHost = ['Linux', 'Darwin'].includes(os.type());

describe.each(['sha256sum', 'shasum'])('Install Vault CLI checksum verification with %s', (checksumTool) => {
  const available = supportedHost && hostTool(checksumTool) !== null;
  const maybe = available ? test : test.skip;

  maybe('extracts the archive when the digest matches', () => {
    const script = extractInstallStep().replace(/VAULT_SHA256="[0-9a-f]{64}"/g, `VAULT_SHA256="${matchingHash}"`);
    const result = runInstallStep({ script, checksumTool });

    expect(result.output).toContain('stub vault');
    expect(result.status).toBe(0);
    expect(result.unzipCalled).toBe(true);
  });

  maybe('fails before extracting the archive when the digest does not match', () => {
    const result = runInstallStep({ script: extractInstallStep(), checksumTool });

    expect(result.output).toContain('FAILED');
    expect(result.status).not.toBe(0);
    expect(result.unzipCalled).toBe(false);
    expect(result.extracted).toBe(false);
  });
});
