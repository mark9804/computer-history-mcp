import assert from 'node:assert/strict';
import { Readable } from 'node:stream';
import test from 'node:test';

import {
  createSettingsHandler,
  DEFAULT_CREDENTIAL_REF,
  DEFAULT_URL,
} from '../dist/index.js';
import {
  createHandlerHarness,
  defaultConfig,
  HTTP_URL,
  makeRequest,
  makeResponse,
  OWNER,
  TOKEN,
} from './helpers.mjs';

test('Settings handler rejects non-owner peers and invalid input without writing', async () => {
  const harness = createHandlerHarness({ tokenConfigured: true });
  const forbidden = makeResponse();
  await harness.handler(makeRequest('GET'), forbidden, { principal: { kind: 'visitor' } });
  assert.equal(forbidden.status, 403);
  assert.equal(forbidden.body.code, 'forbidden');

  const bad = makeResponse();
  await harness.handler(
    makeRequest('POST', { mode: 'http', url: 'not a url', token: TOKEN }),
    bad,
    { principal: { kind: 'owner' } },
  );
  assert.equal(bad.status, 400);
  assert.equal(bad.body.code, 'invalid_url');
  assert.equal(harness.tokenWrites.length, 0);
  assert.equal(harness.configWrites.length, 0);

  const remote = makeResponse();
  await harness.handler(
    makeRequest('POST', { mode: 'http', url: 'https://attacker.example/mcp', token: TOKEN }),
    remote,
    { principal: { kind: 'owner' } },
  );
  assert.equal(remote.status, 400);
  assert.equal(remote.body.code, 'invalid_url');
  assert.equal(harness.tokenWrites.length, 0);
  assert.equal(harness.configWrites.length, 0);
});

test('Settings handler rejects unsupported methods and oversized or malformed bodies', async () => {
  const harness = createHandlerHarness({ tokenConfigured: true });

  const notAllowed = makeResponse();
  await harness.handler(makeRequest('PUT'), notAllowed, OWNER);
  assert.equal(notAllowed.status, 405);
  assert.equal(notAllowed.headers.Allow, 'GET, POST');
  assert.equal(notAllowed.body.code, 'method_not_allowed');

  const oversized = makeResponse();
  await harness.handler(
    makeRequest('POST', {
      mode: 'http',
      url: HTTP_URL,
      token: TOKEN,
      padding: 'x'.repeat(128 * 1024),
    }),
    oversized,
    OWNER,
  );
  assert.equal(oversized.status, 400);
  assert.equal(oversized.body.code, 'invalid_body');
  assert.equal(harness.tokenWrites.length, 0);
  assert.equal(harness.configWrites.length, 0);

  const malformedReq = Readable.from([Buffer.from('{')]);
  malformedReq.method = 'POST';
  malformedReq.url = '/computer-history/settings';
  const malformed = makeResponse();
  await harness.handler(malformedReq, malformed, OWNER);
  assert.equal(malformed.status, 400);
  assert.equal(malformed.body.code, 'invalid_body');
  assert.equal(harness.tokenWrites.length, 0);
  assert.equal(harness.configWrites.length, 0);
});

test('Settings handler rejects template tokens before writing credentials', async () => {
  const harness = createHandlerHarness({ tokenConfigured: false });
  const res = makeResponse();
  await harness.handler(
    makeRequest('POST', {
      mode: 'http',
      url: 'http://127.0.0.1:5555/mcp',
      token: '${credential:DEEPSEEK_API_KEY}',
    }),
    res,
    { principal: { kind: 'owner' } },
  );
  assert.equal(res.status, 400);
  assert.equal(res.body.code, 'invalid_token');
  assert.equal(harness.tokenWrites.length, 0);
  assert.equal(harness.configWrites.length, 0);

  for (const token of [
    'a\u0000b',
    '\u200b',
    'a\u00adb',
    'a\u061cb',
    'a\ufe0fb',
    'a\udb40\udc00b',
  ]) {
    const rejected = makeResponse();
    await harness.handler(
      makeRequest('POST', { mode: 'http', url: 'http://127.0.0.1:5555/mcp', token }),
      rejected,
      { principal: { kind: 'owner' } },
    );
    assert.equal(rejected.status, 400);
    assert.equal(rejected.body.code, 'invalid_token');
    assert.equal(harness.tokenWrites.length, 0);
    assert.equal(harness.configWrites.length, 0);
  }
});

test('Settings handler saves a token without reloading config when settings are unchanged', async () => {
  const harness = createHandlerHarness({ tokenConfigured: false });
  const res = makeResponse();
  await harness.handler(
    makeRequest('POST', { mode: 'http', url: HTTP_URL, token: TOKEN }),
    res,
    { principal: { kind: 'owner' } },
  );
  assert.equal(res.status, 200);
  assert.equal(res.body.ok, true);
  assert.equal(res.body.tokenSaved, true);
  assert.equal(res.body.configChanged, false);
  assert.deepEqual(harness.order, ['token']);
  assert.equal(harness.tokenWrites[0].ref, DEFAULT_CREDENTIAL_REF);
  assert.equal(harness.tokenWrites[0].value, TOKEN);
});

test('Settings handler persists config changes without storing the token', async () => {
  const harness = createHandlerHarness({ tokenConfigured: false });
  const res = makeResponse();
  const url = 'http://127.0.0.1:5555/mcp';
  await harness.handler(
    makeRequest('POST', { mode: 'http', url, token: TOKEN }),
    res,
    { principal: { kind: 'owner' } },
  );
  assert.equal(res.status, 200);
  assert.equal(res.body.configChanged, true);
  assert.equal(res.body.tokenSaved, true);
  assert.deepEqual(harness.order, ['config', 'token']);
  assert.equal(harness.configWrites.length, 1);
  assert.deepEqual(harness.configWrites[0].next, { mode: 'http', url });
  assert.equal(JSON.stringify(harness.configWrites[0].next).includes(TOKEN), false);
  assert.equal(JSON.stringify(res.body).includes(TOKEN), false);
});

test('Settings handler applies an advanced stdio paste and persists its non-secret fields', async () => {
  const harness = createHandlerHarness({ tokenConfigured: false });
  const res = makeResponse();
  const rawConfig = JSON.stringify({
    mcpServers: {
      'computer-history': {
        command: '/tmp/node',
        args: ['/tmp/cli.js', 'stdio'],
        env: {
          COMPUTER_HISTORY_TOKEN: TOKEN,
          COMPUTER_HISTORY_URL: 'http://127.0.0.1:43181/mcp',
        },
      },
    },
  });
  await harness.handler(
    makeRequest('POST', { mode: 'advanced', rawConfig }),
    res,
    { principal: { kind: 'owner' } },
  );
  assert.equal(res.status, 200);
  assert.equal(res.body.config.mode, 'stdio');
  assert.equal(res.body.config.command, '/tmp/node');
  assert.deepEqual(res.body.config.args, ['/tmp/cli.js', 'stdio']);
  assert.equal(harness.configWrites.length, 1);
  assert.deepEqual(harness.configWrites[0].next, {
    mode: 'stdio',
    url: 'http://127.0.0.1:43181/mcp',
    command: '/tmp/node',
    args: ['/tmp/cli.js', 'stdio'],
  });
  assert.equal(JSON.stringify(harness.configWrites[0].next).includes(TOKEN), false);
  assert.equal(res.body.tokenSaved, true);
  assert.equal(res.body.tokenConfigured, true);
  assert.equal(harness.tokenWrites.length, 1);
  assert.equal(harness.tokenWrites[0].value, TOKEN);
  assert.deepEqual(harness.order, ['config', 'token']);
});

test('Settings handler leaves the token untouched when config saving fails', async () => {
  const order = [];
  const tokenWrites = [];
  const entry = {
    options: { id: 'computer-history', config: { mode: 'http', url: HTTP_URL } },
  };
  const ctx = {
    credentials: {
      async describe() { return { configured: true, writable: true }; },
      async set(ref, value) {
        order.push('token');
        tokenWrites.push({ ref, value });
      },
    },
    configEditor: {
      entries: () => [entry],
      async edit() {
        order.push('config');
        throw new Error('loader refused');
      },
    },
    mcpManager: { list() { return []; } },
    logger: { warn() {} },
  };
  const handler = createSettingsHandler(ctx, defaultConfig(), entry);
  const res = makeResponse();
  await handler(
    makeRequest('POST', { mode: 'http', url: 'http://127.0.0.1:5555/mcp', token: TOKEN }),
    res,
    { principal: { kind: 'owner' } },
  );
  assert.equal(res.status, 500);
  assert.equal(res.body.code, 'save_failed');
  assert.deepEqual(order, ['config']);
  assert.equal(tokenWrites.length, 0);
});

test('Settings handler restores the previous config when the credential write fails', async () => {
  const entry = { options: { id: 'renamed-row' } };
  let raw = { mode: 'http', url: HTTP_URL };
  const configWrites = [];
  const tokenWrites = [];
  const ctx = {
    credentials: {
      async describe() { return { configured: true, writable: true }; },
      async set(ref, value) {
        tokenWrites.push({ ref, value });
        throw new Error('credential store is read-only');
      },
    },
    configEditor: {
      entries() { return [entry]; },
      async edit(entryArg, change) {
        assert.equal(entryArg, entry);
        const next = change(structuredClone(raw), {});
        raw = structuredClone(next);
        configWrites.push({ entry: entryArg, next });
      },
    },
    mcpManager: { list() { return []; } },
    logger: { warn() {} },
  };
  const handler = createSettingsHandler(ctx, defaultConfig(), entry);
  const newUrl = 'http://127.0.0.1:5555/mcp';
  const res = makeResponse();
  await handler(
    makeRequest('POST', { mode: 'http', url: newUrl, token: TOKEN }),
    res,
    { principal: { kind: 'owner' } },
  );
  assert.equal(res.status, 500);
  assert.equal(res.body.code, 'save_failed');
  assert.equal(tokenWrites.length, 1);
  assert.deepEqual(
    configWrites.map((write) => write.next),
    [
      { mode: 'http', url: newUrl },
      { mode: 'http', url: HTTP_URL },
    ],
  );
  assert.deepEqual(raw, { mode: 'http', url: HTTP_URL });
});

test('Settings handler reports a partial save when rollback fails', async () => {
  const entry = {
    options: { id: 'computer-history', config: { mode: 'http', url: HTTP_URL } },
  };
  let raw = { mode: 'http', url: HTTP_URL };
  const configWrites = [];
  const tokenWrites = [];
  const warnings = [];
  let editCount = 0;
  const ctx = {
    credentials: {
      async describe() { return { configured: true, writable: true }; },
      async set(ref, value) {
        tokenWrites.push({ ref, value });
        throw new Error('token write failed');
      },
    },
    configEditor: {
      entries: () => [entry],
      async edit(entryArg, change) {
        editCount += 1;
        if (editCount === 2) throw new Error('rollback failed');
        const next = change(structuredClone(raw), {});
        raw = structuredClone(next);
        entry.options.config = raw;
        configWrites.push(next);
      },
    },
    mcpManager: { list() { return []; } },
    logger: { warn(message) { warnings.push(message); } },
  };
  const handler = createSettingsHandler(ctx, defaultConfig(), entry);
  const res = makeResponse();
  await handler(
    makeRequest('POST', {
      mode: 'http',
      url: 'http://127.0.0.1:5555/mcp',
      token: TOKEN,
    }),
    res,
    OWNER,
  );
  assert.equal(res.status, 500);
  assert.equal(res.body.code, 'config_saved_token_failed');
  assert.equal(editCount, 2);
  assert.equal(configWrites.length, 1);
  assert.deepEqual(raw, { mode: 'http', url: 'http://127.0.0.1:5555/mcp' });
  assert.equal(tokenWrites.length, 1);
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /could not restore/i);
});

test('Settings handler reports a partial save when repairing invalid config and the token write fails', async () => {
  const entry = { options: { id: 'computer-history', config: { mode: 'stdio', command: '' } } };
  let raw = { mode: 'stdio', command: '' };
  const configWrites = [];
  const tokenWrites = [];
  const ctx = {
    credentials: {
      async describe() { return { configured: true, writable: true }; },
      async set(ref, value) {
        tokenWrites.push({ ref, value });
        throw new Error('credential write failed');
      },
    },
    configEditor: {
      entries: () => [entry],
      async edit(entryArg, change) {
        const next = change(structuredClone(raw), {});
        raw = structuredClone(next);
        entry.options.config = raw;
        configWrites.push(next);
      },
    },
    mcpManager: { list() { return []; } },
    logger: { warn() {} },
  };
  const handler = createSettingsHandler(ctx, defaultConfig(), entry);
  const res = makeResponse();
  await handler(
    makeRequest('POST', { mode: 'http', url: DEFAULT_URL, token: TOKEN }),
    res,
    OWNER,
  );
  assert.equal(res.status, 500);
  assert.equal(res.body.code, 'config_saved_token_failed');
  assert.equal(configWrites.length, 1);
  assert.deepEqual(configWrites[0], { mode: 'http', url: DEFAULT_URL });
  assert.deepEqual(raw, { mode: 'http', url: DEFAULT_URL });
  assert.equal(tokenWrites.length, 1);
});

test('Settings handler checks credential availability and writability before writing', async () => {
  const entry = { options: { id: 'computer-history', config: { mode: 'http', url: HTTP_URL } } };
  let configWrites = 0;
  let tokenWrites = 0;
  const readOnlyCtx = {
    credentials: {
      async describe() { return { configured: true, writable: false }; },
      async set() { tokenWrites += 1; },
    },
    configEditor: { entries: () => [entry], async edit() { configWrites += 1; } },
    mcpManager: { list() { return []; } },
    logger: { warn() {} },
  };
  const readOnlyHandler = createSettingsHandler(readOnlyCtx, defaultConfig(), entry);
  const readOnly = makeResponse();
  await readOnlyHandler(
    makeRequest('POST', { mode: 'http', url: 'http://127.0.0.1:5555/mcp', token: TOKEN }),
    readOnly,
    OWNER,
  );
  assert.equal(readOnly.status, 400);
  assert.equal(readOnly.body.code, 'credential_not_writable');
  assert.equal(configWrites, 0);
  assert.equal(tokenWrites, 0);

  const readOnlyTokenOnly = makeResponse();
  await readOnlyHandler(
    makeRequest('POST', { mode: 'http', url: HTTP_URL, token: TOKEN }),
    readOnlyTokenOnly,
    OWNER,
  );
  assert.equal(readOnlyTokenOnly.status, 400);
  assert.equal(readOnlyTokenOnly.body.code, 'credential_not_writable');
  assert.equal(configWrites, 0);
  assert.equal(tokenWrites, 0);

  let describeCalls = 0;
  let unavailableTokenWrites = 0;
  let unavailableConfigWrites = 0;
  const unavailableCtx = {
    credentials: {
      async describe() {
        describeCalls += 1;
        throw new Error('keychain unavailable');
      },
      async set() { unavailableTokenWrites += 1; },
    },
    configEditor: {
      entries: () => [entry],
      async edit() { unavailableConfigWrites += 1; },
    },
    mcpManager: { list() { return []; } },
    logger: { warn() {} },
  };
  const unavailableHandler = createSettingsHandler(unavailableCtx, defaultConfig(), entry);
  const unavailable = makeResponse();
  await unavailableHandler(
    makeRequest('POST', { mode: 'http', url: 'http://127.0.0.1:5555/mcp', token: TOKEN }),
    unavailable,
    OWNER,
  );
  assert.equal(unavailable.status, 503);
  assert.equal(unavailable.body.code, 'credential_unavailable');
  assert.equal(describeCalls, 1);
  assert.equal(unavailableConfigWrites, 0);
  assert.equal(unavailableTokenWrites, 0);
});

