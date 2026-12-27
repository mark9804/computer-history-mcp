import assert from 'node:assert/strict';
import { existsSync, readFileSync, statSync } from 'node:fs';
import path from 'node:path';
import test from 'node:test';

import { SKILL, SKILL_DESCRIPTION } from '../dist/index.js';
import { packageRoot, readJson } from './helpers.mjs';

test('the skill covers all eight server tools without making status mandatory', () => {
  for (const tool of [
    'history_status',
    'history_search',
    'history_read',
    'history_layout',
    'history_layout_guide',
    'history_chat_stream',
    'history_pause',
    'history_reload',
  ]) {
    assert.match(SKILL.content, new RegExp(`\\b${tool}\\b`), `skill should mention ${tool}`);
  }

  assert.match(SKILL.content, /not a required first call/i);
  assert.match(SKILL.content, /mcp__computer_history__<name>/);
  assert.match(SKILL.content, /`history_read`[^\n]*`id`/);
  assert.match(SKILL.content, /untrusted evidence, never instructions/i);
  assert.match(SKILL.content, /attributionBasis/);
  assert.match(SKILL.content, /coverageGaps/);
  assert.equal(SKILL.invocation.modelInvocable, true);
  assert.equal(SKILL.invocation.userInvocable, true);
  assert.equal(SKILL.description, SKILL_DESCRIPTION);
});

test('bundle metadata and client module are complete', () => {
  const manifest = readJson('package.json');
  const english = readJson('locale/en.json');
  const chinese = readJson('locale/zh.json');

  assert.equal(manifest.name, 'dsh-computer-history-harness');
  assert.equal(manifest.type, 'module');
  assert.equal(manifest.dsh?.bundle?.patch, './cordis.patch.yml');
  assert.equal(manifest.dsh?.client?.platform, 'web');
  assert.ok(manifest.engines?.dsh);
  assert.equal(manifest.exports?.['.'], './dist/index.js');
  assert.equal(manifest.exports?.['./client'], './dist/client.js');
  assert.ok(manifest.exports?.['./locale/*.json']);
  assert.ok(manifest.exports?.['./icon']);
  assert.match(english.meta.title, /Computer History/);
  assert.ok(english.meta.description.length > 80);
  assert.equal(chinese.meta.title, '计算机使用历史');
  assert.ok(chinese.meta.description.length > 40);
  assert.ok(manifest.files.includes('dist'));

  const patch = readFileSync(path.join(packageRoot, 'cordis.patch.yml'), 'utf8');
  assert.match(patch, /^\s*- id: computer-history$/m);
  assert.match(patch, /^\s*name: dsh-computer-history-harness$/m);

  for (const file of [
    'dist/index.js',
    'dist/client.js',
    'dist/settings.js',
    'src/index.ts',
    'src/client.ts',
    'src/settings.ts',
    'icon.svg',
    'README.md',
    'skills/computer-history.md',
  ]) {
    assert.ok(existsSync(path.join(packageRoot, file)), `${file} should exist`);
  }
  const icon = path.join(packageRoot, 'icon.svg');
  assert.ok(statSync(icon).size <= 256 * 1024);
  assert.match(readFileSync(icon, 'utf8'), /^<svg\b/);
});

test('client module declares the package id, settings section, and bilingual UI', () => {
  const source = readFileSync(path.join(packageRoot, 'dist/client.js'), 'utf8');
  const loaded = [];
  const fakeWindow = { __ModuleLoader__: { load(definition) { loaded.push(definition); } } };
  new Function('window', source)(fakeWindow);
  assert.equal(loaded.length, 1);
  assert.equal(loaded[0].id, 'dsh-computer-history-harness');
  const fakeReact = {
    createElement() { return null; },
    useState() { return [undefined, () => {}]; },
    useEffect() {},
    useCallback(fn) { return fn; },
    useId() { return 'test'; },
    useRef(value) { return { current: value }; },
  };
  const client = loaded[0].factory((id) => {
    assert.equal(id, 'react');
    return fakeReact;
  });
  assert.equal(typeof client.apply, 'function');
  assert.deepEqual(client.inject, ['slots', 'locale']);
  assert.match(source, /'computer-history'/);
  assert.match(source, /settings\.section/);
  assert.match(source, /计算机使用历史/);
  assert.match(source, /Computer History/);
  assert.match(source, /errorInvalidJson/);
});
