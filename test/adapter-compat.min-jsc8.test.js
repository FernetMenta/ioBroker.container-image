// Unit tests for the "js-controller >= 8 needs admin >= 8.3.25" rule.
import { describe, it, expect } from 'vitest';
import { execFileSync } from 'node:child_process';
import {
  ADMIN_MIN_VERSION_FOR_JSC8,
  minAdminVersionFor,
  classifyRecordedAdminSource,
  resolveCompatibleVersion,
} from '../lib/adapter-compat.js';
const cand = (version, controllerRange = '>=7.2.5') => ({ version, controllerRange });
const cli = (...args) =>
  execFileSync('node', ['lib/adapter-compat.js', ...args], { encoding: 'utf8' });
describe('minAdminVersionFor', () => {
  it('is 8.3.25 for controller majors >= 8, including pre-releases', () => {
    expect(ADMIN_MIN_VERSION_FOR_JSC8).toBe('8.3.25');
    expect(minAdminVersionFor('8.0.0')).toBe('8.3.25');
    expect(minAdminVersionFor('8.0.0-beta.6-20261204-286012a3c')).toBe('8.3.25');
    expect(minAdminVersionFor('9.1.0')).toBe('8.3.25');
  });
  it('is null for controllers < 8 or unparseable', () => {
    expect(minAdminVersionFor('7.2.5')).toBeNull();
    expect(minAdminVersionFor('7.9.9')).toBeNull();
    expect(minAdminVersionFor('')).toBeNull();
    expect(minAdminVersionFor('garbage')).toBeNull();
  });
});
describe('resolveCompatibleVersion with the jsc8 minimum', () => {
  const all = [cand('8.3.15'), cand('8.3.25'), cand('8.3.24'), cand('8.4.0-alpha.1')];
  it('picks the newest stable >= 8.3.25 for a v8 controller', () => {
    expect(resolveCompatibleVersion('8.0.0-beta.6-20261204-286012a3c', all).version).toBe('8.3.25');
  });
  it('skips versions below the minimum even when range-compatible', () => {
    const r = resolveCompatibleVersion('8.0.0', [cand('8.3.24'), cand('8.3.15')]);
    expect(r.version).toBeNull();
    expect(r.evaluated).toEqual([]);
  });
  it('still honors the controller range above the minimum', () => {
    const r = resolveCompatibleVersion('8.0.0', [cand('8.4.0', '>=9.0.0'), cand('8.3.25')]);
    expect(r.version).toBe('8.3.25');
  });
  it('leaves controllers < 8 unchanged', () => {
    expect(resolveCompatibleVersion('7.2.5', [cand('8.3.15')]).version).toBe('8.3.15');
  });
});
describe('CLI', () => {
  it('min prints the minimum or nothing', () => {
    expect(cli('min', '8.0.0-beta.0')).toBe('8.3.25');
    expect(cli('min', '7.2.5')).toBe('');
  });
  it('sort drops versions below the optional minimum', () => {
    const v = JSON.stringify(['8.3.15', '8.3.25', '8.3.30']);
    expect(cli('sort', v, '8.3.25')).toBe('8.3.30\n8.3.25\n');
    expect(cli('sort', v)).toBe('8.3.30\n8.3.25\n8.3.15\n');
  });
});

describe('classifyRecordedAdminSource', () => {
  const jsc8 = '8.0.0-beta.5-20261203-a3f6cec7d';
  it('flags a pin below the minimum', () => {
    expect(classifyRecordedAdminSource(jsc8, 'iobroker.admin@8.3.15')).toMatchObject({
      status: 'below',
      version: '8.3.15',
      min: '8.3.25',
    });
  });
  it('keeps a pin at or above the minimum', () => {
    expect(classifyRecordedAdminSource(jsc8, 'iobroker.admin@8.3.25').status).toBe('ok');
    expect(classifyRecordedAdminSource('8.1.0', 'iobroker.admin@9.0.0').status).toBe('ok');
  });
  it('reports tags for the caller to resolve', () => {
    expect(classifyRecordedAdminSource(jsc8, 'iobroker.admin@latest')).toMatchObject({
      status: 'tag',
      tag: 'latest',
    });
  });
  it('leaves URL/GitHub sources as unknown', () => {
    expect(classifyRecordedAdminSource(jsc8, 'ioBroker/ioBroker.admin').status).toBe('unknown');
    expect(classifyRecordedAdminSource(jsc8, 'https://x/y.tgz').status).toBe('unknown');
  });
  it('is not applicable for controller < 8, empty or bare sources', () => {
    expect(classifyRecordedAdminSource('7.2.5', 'iobroker.admin@8.3.15').status).toBe('not-applicable');
    expect(classifyRecordedAdminSource(jsc8, '').status).toBe('not-applicable');
    expect(classifyRecordedAdminSource(jsc8, 'iobroker.admin').status).toBe('not-applicable');
  });
  it('CLI prints status and version', () => {
    expect(cli('recorded', '8.0.0', 'iobroker.admin@8.3.15')).toBe('below 8.3.15');
    expect(cli('recorded', '8.0.0', 'iobroker.admin@latest')).toBe('tag latest');
    expect(cli('recorded', '7.2.5', 'iobroker.admin@8.3.15')).toBe('not-applicable');
  });
});
