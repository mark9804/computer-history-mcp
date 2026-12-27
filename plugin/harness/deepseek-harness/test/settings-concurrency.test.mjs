import assert from 'node:assert/strict';
import test from 'node:test';

import { createSettingsHandler } from '../dist/index.js';
import { defaultConfig, HTTP_URL, makeRequest, makeResponse, OWNER } from './helpers.mjs';

test('Settings handler serializes overlapping saves', async () => {
  const entry = { options: { id: 'computer-history' } };
  let raw = { mode: 'http', url: HTTP_URL };
  const events = [];
  let releaseFirst;
  let signalFirst;
  const firstStarted = new Promise((resolve) => { signalFirst = resolve; });
  let editCount = 0;
  const ctx = {
    credentials: {
      async describe() { return { configured: true, writable: true }; },
      async set(ref, value) { events.push('token:' + value); },
    },
    configEditor: {
      entries: () => [entry],
      async edit(entryArg, change) {
        editCount += 1;
        const call = editCount;
        events.push('config:begin:' + call);
        if (call === 1) {
          signalFirst();
          await new Promise((resolve) => { releaseFirst = resolve; });
        }
        const next = change(structuredClone(raw), {});
        raw = structuredClone(next);
        events.push('config:end:' + call);
      },
    },
    mcpManager: { list() { return []; } },
    logger: { warn() {} },
  };
  const handler = createSettingsHandler(ctx, defaultConfig(), entry);
  const owner = { principal: { kind: 'owner' } };
  const first = handler(
    makeRequest('POST', {
      mode: 'http',
      url: 'http://127.0.0.1:5555/mcp',
      token: 'token-one',
    }),
    makeResponse(),
    owner,
  );
  await firstStarted;
  const second = handler(
    makeRequest('POST', {
      mode: 'http',
      url: 'http://127.0.0.1:5556/mcp',
      token: 'token-two',
    }),
    makeResponse(),
    owner,
  );
  await new Promise((resolve) => setTimeout(resolve, 20));
  releaseFirst();
  await Promise.all([first, second]);

  assert.deepEqual(events, [
    'config:begin:1',
    'config:end:1',
    'token:token-one',
    'config:begin:2',
    'config:end:2',
    'token:token-two',
  ]);
  assert.deepEqual(raw, { mode: 'http', url: 'http://127.0.0.1:5556/mcp' });
});

test('Settings handler uses the live row for queued saves on a stale handler', async () => {
  const entry = {
    options: { id: 'computer-history', config: { mode: 'http', url: HTTP_URL } },
  };
  let raw = { mode: 'http', url: HTTP_URL };
  const events = [];
  let releaseFirst;
  let signalFirst;
  const firstStarted = new Promise((resolve) => { signalFirst = resolve; });
  let editCount = 0;
  const ctx = {
    credentials: {
      async describe() { return { configured: true, writable: true }; },
      async set(ref, value) { events.push('token:' + value); },
    },
    configEditor: {
      entries: () => [entry],
      async edit(entryArg, change) {
        editCount += 1;
        const call = editCount;
        events.push('config:begin:' + call);
        if (call === 1) {
          signalFirst();
          await new Promise((resolve) => { releaseFirst = resolve; });
        }
        const next = change(structuredClone(raw), {});
        raw = structuredClone(next);
        entry.options.config = raw;
        events.push('config:end:' + call);
      },
    },
    mcpManager: { list() { return []; } },
    logger: { warn() {} },
  };
  const handler = createSettingsHandler(ctx, defaultConfig(), entry);
  const firstResponse = makeResponse();
  const secondResponse = makeResponse();
  const first = handler(
    makeRequest('POST', {
      mode: 'http',
      url: 'http://127.0.0.1:5555/mcp',
      token: 'token-one',
    }),
    firstResponse,
    OWNER,
  );
  await firstStarted;
  const second = handler(
    makeRequest('POST', { mode: 'http', url: HTTP_URL, token: 'token-two' }),
    secondResponse,
    OWNER,
  );
  await new Promise((resolve) => setTimeout(resolve, 20));
  releaseFirst();
  await Promise.all([first, second]);

  assert.deepEqual(events, [
    'config:begin:1',
    'config:end:1',
    'token:token-one',
    'config:begin:2',
    'config:end:2',
    'token:token-two',
  ]);
  assert.equal(firstResponse.status, 200);
  assert.equal(firstResponse.body.config.url, 'http://127.0.0.1:5555/mcp');
  assert.equal(secondResponse.status, 200);
  assert.equal(secondResponse.body.config.url, HTTP_URL);
  assert.equal(secondResponse.body.configChanged, true);
  assert.deepEqual(raw, { mode: 'http', url: HTTP_URL });
});

test('Settings handler serializes saves across handlers for the same profile patch', async () => {
  const entry = {
    options: { id: 'computer-history', config: { mode: 'http', url: HTTP_URL } },
  };
  const shared = { raw: { mode: 'http', url: HTTP_URL }, editCount: 0 };
  const events = [];
  let releaseFirst;
  let signalFirst;
  const firstStarted = new Promise((resolve) => { signalFirst = resolve; });
  const credentials = {
    async describe() { return { configured: true, writable: true }; },
    async set(ref, value) { events.push('token:' + value); },
  };
  const makeEditor = () => ({
    documentPath: '/tmp/dsh-profile/cordis.patch.yml',
    entries: () => [entry],
    async edit(entryArg, change) {
      shared.editCount += 1;
      const call = shared.editCount;
      events.push('config:begin:' + call);
      if (call === 1) {
        signalFirst();
        await new Promise((resolve) => { releaseFirst = resolve; });
      }
      const next = change(structuredClone(shared.raw), {});
      shared.raw = structuredClone(next);
      entry.options.config = shared.raw;
      events.push('config:end:' + call);
    },
  });
  const makeHandler = (configEditor) =>
    createSettingsHandler(
      {
        credentials,
        configEditor,
        mcpManager: { list() { return []; } },
        logger: { warn() {} },
      },
      defaultConfig(),
      entry,
    );
  const handlerA = makeHandler(makeEditor());
  const handlerB = makeHandler(makeEditor());
  const firstResponse = makeResponse();
  const secondResponse = makeResponse();
  const first = handlerA(
    makeRequest('POST', {
      mode: 'http',
      url: 'http://127.0.0.1:5555/mcp',
      token: 'token-one',
    }),
    firstResponse,
    OWNER,
  );
  await firstStarted;
  const second = handlerB(
    makeRequest('POST', {
      mode: 'http',
      url: 'http://127.0.0.1:5556/mcp',
      token: 'token-two',
    }),
    secondResponse,
    OWNER,
  );
  const deadline = Date.now() + 100;
  while (!events.includes('config:begin:2') && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  const overlapped = events.includes('config:begin:2');
  releaseFirst();
  await Promise.all([first, second]);

  assert.equal(overlapped, false);
  assert.deepEqual(events, [
    'config:begin:1',
    'config:end:1',
    'token:token-one',
    'config:begin:2',
    'config:end:2',
    'token:token-two',
  ]);
  assert.equal(secondResponse.status, 200);
  assert.equal(secondResponse.body.config.url, 'http://127.0.0.1:5556/mcp');
  assert.deepEqual(shared.raw, { mode: 'http', url: 'http://127.0.0.1:5556/mcp' });
});

