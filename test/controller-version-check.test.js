// Tests for scripts/check-controller-version.sh: a mounted node_modules volume
// whose js-controller version differs from the image's must not start js-controller (the entrypoint idles),
// unless IOB_ALLOW_CONTROLLER_VERSION_MISMATCH=true.
import { describe, it, expect, beforeEach, afterEach } from 'vitest';
import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const SCRIPT = resolve(import.meta.dirname, '../scripts/check-controller-version.sh');

let dir;
let marker;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'jsc-check-'));
  marker = join(dir, 'marker');
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));

function setVolume(version, raw) {
  const d = join(dir, 'node_modules', 'iobroker.js-controller');
  mkdirSync(d, { recursive: true });
  writeFileSync(join(d, 'package.json'), raw ?? JSON.stringify({ version }));
}
function run(env = {}) {
  const r = spawnSync('bash', [SCRIPT], {
    encoding: 'utf8',
    env: { PATH: process.env.PATH, IOBROKER_DIR: dir, IOB_IMAGE_JSC_VERSION_FILE: marker, ...env },
  });
  return { code: r.status, err: r.stderr };
}

describe('check-controller-version.sh', () => {
  it('starts when versions match', () => {
    writeFileSync(marker, '7.0.7\n');
    setVolume('7.0.7');
    expect(run().code).toBe(0);
  });
  it('reports upgrade mismatch and names versions, reset commands and opt-out', () => {
    writeFileSync(marker, '8.0.0\n');
    setVolume('7.0.7');
    const r = run();
    expect(r.code).toBe(1);
    expect(r.err).toContain('7.0.7');
    expect(r.err).toContain('8.0.0');
    expect(r.err).toContain('docker volume rm');
    expect(r.err).toContain('iobroker-data');
    expect(r.err).toContain('IOB_ALLOW_CONTROLLER_VERSION_MISMATCH');
  });
  it('reports downgrade too', () => {
    writeFileSync(marker, '7.0.7\n');
    setVolume('8.0.0');
    expect(run().code).toBe(1);
  });
  it('starts with a loud warning when opted out', () => {
    writeFileSync(marker, '8.0.0\n');
    setVolume('7.0.7');
    const r = run({ IOB_ALLOW_CONTROLLER_VERSION_MISMATCH: 'true' });
    expect(r.code).toBe(0);
    expect(r.err).toContain('WARNING');
  });
  it('still reports a mismatch when opt-out is false', () => {
    writeFileSync(marker, '8.0.0\n');
    setVolume('7.0.7');
    expect(run({ IOB_ALLOW_CONTROLLER_VERSION_MISMATCH: 'false' }).code).toBe(1);
  });
  it('rejects an invalid opt-out value', () => {
    writeFileSync(marker, '8.0.0\n');
    setVolume('7.0.7');
    const r = run({ IOB_ALLOW_CONTROLLER_VERSION_MISMATCH: 'yes' });
    expect(r.code).toBe(2);
    expect(r.err).toContain("'yes'");
  });
  it('starts when the marker is missing (older image)', () => {
    setVolume('7.0.7');
    expect(run().code).toBe(0);
  });
  it('starts when the volume is empty (seeded from the image)', () => {
    writeFileSync(marker, '8.0.0\n');
    mkdirSync(join(dir, 'node_modules'), { recursive: true });
    expect(run().code).toBe(0);
  });
  it('starts when there is no node_modules at all', () => {
    writeFileSync(marker, '8.0.0\n');
    expect(run().code).toBe(0);
  });
  it('starts with a warning when the volume package.json is unreadable', () => {
    writeFileSync(marker, '8.0.0\n');
    setVolume(null, '{not json');
    const r = run();
    expect(r.code).toBe(0);
    expect(r.err).toContain('cannot read');
  });
});

describe('entrypoint idle path on mismatch', () => {
  const ENTRYPOINT = resolve(import.meta.dirname, '../scripts/entrypoint.sh');
  const HEALTHCHECK = resolve(import.meta.dirname, '../scripts/healthcheck.sh');

  const startEntrypoint = (blocked) =>
    spawn('bash', [ENTRYPOINT], {
      env: {
        PATH: process.env.PATH,
        IOBROKER_DIR: dir,
        IOB_IMAGE_JSC_VERSION_FILE: marker,
        IOB_BLOCKED_MARKER: blocked,
        IOB_BLOCKED_REMINDER_INTERVAL: '1',
      },
    });

  it('stays alive, logs once and again, runs no later step, exits promptly on SIGTERM, healthcheck is unhealthy', async () => {
    writeFileSync(marker, '8.0.0\n');
    setVolume('7.0.7');
    const blocked = join(dir, 'blocked');
    const child = startEntrypoint(blocked);
    let err = '';
    child.stderr.on('data', (d) => (err += d));
    let exited = null;
    child.on('exit', (code, sig) => (exited = { code, sig }));
    await new Promise((r) => setTimeout(r, 3500));
    expect(exited).toBeNull();
    expect(err.match(/js-controller version mismatch, not starting/g).length).toBeGreaterThanOrEqual(2);
    expect(err).toContain('IOB_ALLOW_CONTROLLER_VERSION_MISMATCH');
    expect(err).not.toContain('ensuring .npmrc');
    expect(err).not.toContain('running reconciliation');
    expect(err).not.toContain('starting js-controller (node flags');

    const hc = spawnSync('bash', [HEALTHCHECK], {
      encoding: 'utf8',
      env: { PATH: process.env.PATH, IOB_BLOCKED_MARKER: blocked, IOB_STATUS_CMD: 'true' },
    });
    expect(hc.status).toBe(1);
    expect(hc.stderr).toContain('startup blocked');

    const t0 = Date.now();
    child.kill('SIGTERM');
    await new Promise((r) => child.on('exit', r));
    expect(Date.now() - t0).toBeLessThan(2000);
    expect(exited.code).toBe(0);
  }, 15000);
});
