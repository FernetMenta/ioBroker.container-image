// Tests for scripts/restore-backup.sh: encrypted backups (*.tar.gz.enc) are
// restored with the private key of IOB_BACKUP_KEY_FILE (--key-file) or the
// password of IOB_BACKUP_PASSWORD_FILE (--password-file); the key wins, and the
// start is refused without a usable secret file.
import { describe, it, expect, beforeEach, afterEach } from 'vitest';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, readFileSync, existsSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
const SCRIPT = resolve(import.meta.dirname, '../scripts/restore-backup.sh');
let dir;
let restoreDir;
let cli;
let argsFile;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'restore-'));
  restoreDir = join(dir, 'data', 'restore');
  mkdirSync(restoreDir, { recursive: true });
  argsFile = join(dir, 'args');
  cli = join(dir, 'iobroker');
  writeFileSync(cli, `#!/usr/bin/env bash\nprintf '%s\\n' "$@" > '${argsFile}'\n`);
  chmodSync(cli, 0o755);
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));
function run(env = {}) {
  const r = spawnSync('bash', [SCRIPT], {
    encoding: 'utf8',
    env: {
      PATH: process.env.PATH,
      IOB_ROOT: dir,
      IOB_DATA_DIR: join(dir, 'data'),
      IOB_LOG_DIR: join(dir, 'log'),
      IOB_CLI: cli,
      ...env,
    },
  });
  return { code: r.status, err: r.stderr };
}
const stage = (name) => writeFileSync(join(restoreDir, name), 'x');
function password(content = 'secret\n') {
  const f = join(dir, 'pw');
  writeFileSync(f, content);
  return f;
}
describe('restore-backup.sh encrypted backups', () => {
  it('restores an encrypted backup with --password-file', () => {
    stage('2026_01_01-00_00_00_backupiobroker.tar.gz.enc');
    const pw = password();
    const r = run({ IOB_BACKUP_PASSWORD_FILE: pw });
    expect(r.code).toBe(0);
    expect(readFileSync(argsFile, 'utf8').split('\n')).toEqual(
      expect.arrayContaining(['restore', '--yes', '--password-file', pw]),
    );
    expect(existsSync(restoreDir)).toBe(false);
    expect(r.err).not.toContain('secret');
  });
  it('fails without IOB_BACKUP_PASSWORD_FILE and keeps the folder', () => {
    stage('a_backupiobroker.tar.gz.enc');
    const r = run();
    expect(r.code).toBe(1);
    expect(r.err).toContain('neither IOB_BACKUP_KEY_FILE');
    expect(existsSync(restoreDir)).toBe(true);
    expect(existsSync(argsFile)).toBe(false);
  });
  it('fails when the password file is missing', () => {
    stage('a_backupiobroker.tar.gz.enc');
    const r = run({ IOB_BACKUP_PASSWORD_FILE: join(dir, 'nope') });
    expect(r.code).toBe(1);
    expect(r.err).toContain('not a readable file');
    expect(existsSync(argsFile)).toBe(false);
  });
  it('fails when the password file is empty', () => {
    stage('a_backupiobroker.tar.gz.enc');
    const r = run({ IOB_BACKUP_PASSWORD_FILE: password('') });
    expect(r.code).toBe(1);
    expect(r.err).toContain('is empty');
  });
  it('ignores the password file for an unencrypted backup', () => {
    stage('a_backupiobroker.tar.gz');
    const r = run({ IOB_BACKUP_PASSWORD_FILE: password() });
    expect(r.code).toBe(0);
    expect(readFileSync(argsFile, 'utf8')).not.toContain('--password-file');
  });
  it('restores with --key-file for a backup encrypted with a public key', () => {
    stage('a_backupiobroker.tar.gz.enc');
    const key = password('-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\n');
    const r = run({ IOB_BACKUP_KEY_FILE: key });
    expect(r.code).toBe(0);
    const args = readFileSync(argsFile, 'utf8').split('\n');
    expect(args).toEqual(expect.arrayContaining(['--key-file', key]));
    expect(args).not.toContain('--password-file');
    expect(r.err).not.toContain('abc');
  });
  it('prefers the private key over the password file', () => {
    stage('a_backupiobroker.tar.gz.enc');
    const key = password('PEM\n');
    const pw = join(dir, 'pw2');
    writeFileSync(pw, 'secret\n');
    const r = run({ IOB_BACKUP_KEY_FILE: key, IOB_BACKUP_PASSWORD_FILE: pw });
    expect(r.code).toBe(0);
    const args = readFileSync(argsFile, 'utf8').split('\n');
    expect(args).toContain('--key-file');
    expect(args).not.toContain('--password-file');
    expect(r.err).toContain('private key takes precedence');
  });
  it('fails when the key file is missing or empty', () => {
    stage('a_backupiobroker.tar.gz.enc');
    const missing = run({ IOB_BACKUP_KEY_FILE: join(dir, 'nope') });
    expect(missing.code).toBe(1);
    expect(missing.err).toContain('IOB_BACKUP_KEY_FILE');
    expect(missing.err).toContain('not a readable file');
    const empty = run({ IOB_BACKUP_KEY_FILE: password('') });
    expect(empty.code).toBe(1);
    expect(empty.err).toContain('is empty');
    expect(existsSync(argsFile)).toBe(false);
  });
});
