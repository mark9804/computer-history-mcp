import assert from 'node:assert/strict';
import test from 'node:test';

import { apply, DEFAULT_URL, inject, SERVER_NAME, SKILL_NAME } from '../dist/index.js';
import { makeRequest, makeResponse, OWNER, TOKEN } from './helpers.mjs';

test('readLiveConfig uses the fiber evaluated config for !!js rows', async () => {
  const evaluated = { mode: 'http', url: 'http://127.0.0.1:5555/mcp' };
  const entry = {
    options: {
      id: 'computer-history',
      config: { mode: 'http', url: { __jsExpr: "'http://127.0.0.1:5555/mcp'" } },
    },
    fiber: { effectiveConfig: evaluated },
  };
  let route;
  const ctx = {
    fiber: { entry },
    configEditor: { entries: () => [entry] },
    credentials: { async describe() { return { configured: true, writable: true }; } },
    skills: { register() { return () => {}; } },
    mcpManager: {
      register() { return () => {}; },
      list() { return [{ name: SERVER_NAME, status: { state: 'connected', toolCount: 8 } }]; },
    },
    webServer: { register(value) { route = value; return () => {}; } },
    effect(fn) { return fn(); },
    logger: { warn() {} },
  };
  apply(ctx, evaluated);
  const state = makeResponse();
  await route.handler(makeRequest('GET'), state, OWNER);
  assert.equal(state.status, 200);
  assert.equal(state.body.config.url, 'http://127.0.0.1:5555/mcp');
  assert.equal(state.body.connection.state, 'connected');
  assert.equal(state.body.configError, undefined);
});

test('apply registers skill, MCP server, and the settings route for the plugin lifetime', () => {
  const disposers = [];
  const calls = [];
  const entry = { options: { id: 'computer-history' } };
  const ctx = {
    fiber: { entry },
    configEditor: { entries: () => [entry] },
    effect(fn, label) {
      const dispose = fn();
      calls.push({ label, dispose });
      return dispose;
    },
    skills: {
      register(skill) {
        calls.push({ skill });
        return () => calls.push({ disposed: 'skill' });
      },
    },
    mcpManager: {
      register(name, serverEntry) {
        calls.push({ name, serverEntry });
        return () => calls.push({ disposed: 'server' });
      },
    },
    webServer: {
      register(route) {
        calls.push({ route });
        return () => calls.push({ disposed: 'route' });
      },
    },
  };

  apply(ctx, {});

  assert.deepEqual(inject, ['skills', 'mcpManager', 'credentials', 'configEditor', 'webServer']);
  const skill = calls.find((call) => call.skill)?.skill;
  const server = calls.find((call) => call.serverEntry);
  const route = calls.find((call) => call.route)?.route;
  assert.equal(skill.name, SKILL_NAME);
  assert.equal(server.name, SERVER_NAME);
  assert.equal(server.serverEntry.transport, 'streamable-http');
  assert.equal(server.serverEntry.url, DEFAULT_URL);
  assert.equal(
    server.serverEntry.headers.Authorization,
    'Bearer ${credential:COMPUTER_HISTORY_MCP_TOKEN}',
  );
  assert.equal(route.kind, 'exact');
  assert.equal(route.path, '/computer-history/settings');
  assert.equal(typeof route.handler, 'function');
  assert.equal(JSON.stringify(calls.map((call) => call.serverEntry ?? null)).includes(TOKEN), false);

  for (const call of calls) if (typeof call.dispose === 'function') call.dispose();
  assert.ok(calls.some((call) => call.disposed === 'skill'));
  assert.ok(calls.some((call) => call.disposed === 'server'));
  assert.ok(calls.some((call) => call.disposed === 'route'));
});

test('apply registers stdio mode using defaults and explicit command fields', () => {
  const calls = [];
  const entry = { options: { id: 'computer-history' } };
  const ctx = {
    fiber: { entry },
    configEditor: { entries: () => [entry] },
    effect(fn) { return fn(); },
    skills: { register() { return () => {}; } },
    mcpManager: { register(name, serverEntry) { calls.push(serverEntry); return () => {}; } },
    webServer: { register() { return () => {}; } },
  };
  apply(ctx, {
    mode: 'stdio',
    url: 'http://127.0.0.1:5555/mcp',
    command: '/tmp/node',
    args: ['/tmp/cli.js', 'stdio'],
  });
  assert.equal(calls[0].transport, 'stdio');
  assert.equal(calls[0].command, '/tmp/node');
  assert.deepEqual(calls[0].args, ['/tmp/cli.js', 'stdio']);
  assert.equal(calls[0].env.COMPUTER_HISTORY_TOKEN, '${credential:COMPUTER_HISTORY_MCP_TOKEN}');
  assert.equal(calls[0].env.COMPUTER_HISTORY_URL, 'http://127.0.0.1:5555/mcp');
});

test('apply keeps the settings route available when the stored config is invalid', async () => {
  const entry = { options: { id: 'computer-history', config: { mode: 'stdio', command: '' } } };
  let route;
  let serverRegistrations = 0;
  let skillRegistrations = 0;
  const configWrites = [];
  let raw = { mode: 'stdio', command: '' };
  const ctx = {
    fiber: { entry },
    configEditor: {
      entries: () => [entry],
      async edit(entryArg, change) {
        const next = change(structuredClone(raw), {});
        raw = structuredClone(next);
        entry.options.config = raw;
        configWrites.push({ entry: entryArg, next });
      },
    },
    credentials: { async describe() { return { configured: true, writable: true }; } },
    skills: { register() { skillRegistrations += 1; return () => {}; } },
    mcpManager: {
      register() { serverRegistrations += 1; return () => {}; },
      list() { return []; },
    },
    webServer: { register(value) { route = value; return () => {}; } },
    effect(fn) { return fn(); },
    logger: { warn() {} },
  };
  assert.doesNotThrow(() => apply(ctx, raw));
  assert.ok(route);
  assert.equal(serverRegistrations, 0);
  assert.equal(skillRegistrations, 1);

  const state = makeResponse();
  await route.handler(makeRequest('GET'), state, { principal: { kind: 'owner' } });
  assert.equal(state.status, 200);
  assert.equal(state.body.connection.state, 'failed');
  assert.match(state.body.connection.message, /requires a command/i);
  assert.match(state.body.configError, /requires a command/i);
  assert.equal(state.body.config.mode, 'stdio');
  assert.equal(state.body.config.command, '');

  const saved = makeResponse();
  await route.handler(
    makeRequest('POST', { mode: 'http', url: DEFAULT_URL }),
    saved,
    { principal: { kind: 'owner' } },
  );
  assert.equal(saved.status, 200);
  assert.equal(saved.body.configChanged, true);
  assert.equal(configWrites.length, 1);
  assert.deepEqual(configWrites[0].next, { mode: 'http', url: DEFAULT_URL });
});

test('apply preserves valid stored fields when repairing an invalid row', async () => {
  const invalid = {
    mode: 'http',
    url: 'http://127.0.0.1:5555/mcp',
    headers: { 'X-Good': '1', 'X-Bad': '${credential:DEEPSEEK_API_KEY}' },
  };
  const entry = { options: { id: 'computer-history', config: structuredClone(invalid) } };
  let raw = structuredClone(invalid);
  let route;
  const configWrites = [];
  const ctx = {
    fiber: { entry },
    configEditor: {
      entries: () => [entry],
      async edit(entryArg, change) {
        const next = change(structuredClone(raw), {});
        raw = structuredClone(next);
        entry.options.config = raw;
        configWrites.push(next);
      },
    },
    credentials: { async describe() { return { configured: true, writable: true }; } },
    skills: { register() { return () => {}; } },
    mcpManager: { register() { return () => {}; }, list() { return []; } },
    webServer: { register(value) { route = value; return () => {}; } },
    effect(fn) { return fn(); },
    logger: { warn() {} },
  };
  assert.doesNotThrow(() => apply(ctx, raw));
  const state = makeResponse();
  await route.handler(makeRequest('GET'), state, OWNER);
  assert.equal(state.status, 200);
  assert.equal(state.body.connection.state, 'failed');
  assert.equal(state.body.config.mode, 'http');
  assert.equal(state.body.config.url, 'http://127.0.0.1:5555/mcp');

  const saved = makeResponse();
  await route.handler(
    makeRequest('POST', { mode: 'http', url: 'http://127.0.0.1:5555/mcp' }),
    saved,
    OWNER,
  );
  assert.equal(saved.status, 200);
  assert.equal(configWrites.length, 1);
  assert.deepEqual(configWrites[0], {
    mode: 'http',
    url: 'http://127.0.0.1:5555/mcp',
    headers: { 'X-Good': '1' },
  });
});

test('apply keeps the settings route available when MCP registration fails', async () => {
  const entry = { options: { id: 'computer-history' } };
  let route;
  let skillRegistrations = 0;
  const ctx = {
    fiber: { entry },
    configEditor: { entries: () => [entry] },
    credentials: { async describe() { return { configured: true, writable: true }; } },
    skills: { register() { skillRegistrations += 1; return () => {}; } },
    mcpManager: {
      register() {
        throw new Error('mcp-manager: server "computer_history" is already configured or registered');
      },
      list() { return []; },
    },
    webServer: { register(value) { route = value; return () => {}; } },
    effect(fn) { return fn(); },
    logger: { warn() {} },
  };
  assert.doesNotThrow(() => apply(ctx, { mode: 'http', url: DEFAULT_URL }));
  assert.ok(route);
  assert.equal(skillRegistrations, 1);

  const state = makeResponse();
  await route.handler(makeRequest('GET'), state, { principal: { kind: 'owner' } });
  assert.equal(state.status, 200);
  assert.equal(state.body.connection.state, 'failed');
  assert.match(state.body.connection.message, /already configured or registered/);
  assert.match(state.body.registrationError, /already configured or registered/);
});

