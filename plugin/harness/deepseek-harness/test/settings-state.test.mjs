import assert from 'node:assert/strict';
import test from 'node:test';

import { readSettingsState, SERVER_NAME } from '../dist/index.js';
import {
  createHandlerHarness,
  defaultConfig,
  HTTP_URL,
  makeRequest,
  makeResponse,
} from './helpers.mjs';

test('Settings handler reads the state and maps connection status', async () => {
  const harness = createHandlerHarness({
    serverStatus: { state: 'connected', toolCount: 8 },
  });
  const res = makeResponse();
  await harness.handler(makeRequest('GET'), res, { principal: { kind: 'owner' } });

  assert.equal(res.status, 200);
  assert.equal(res.body.ok, true);
  assert.equal(res.body.tokenConfigured, true);
  assert.equal(res.body.connection.state, 'connected');
  assert.equal(res.body.connection.toolCount, 8);
  assert.equal(res.body.config.mode, 'http');
  assert.equal(res.body.config.url, HTTP_URL);
  assert.equal(JSON.stringify(res.body).includes('chmcp_'), false);

  const state = await readSettingsState(
    {
      credentials: { async describe() { return { configured: false }; } },
      mcpManager: {
        list() {
          return [{ name: SERVER_NAME, status: { state: 'failed', reason: 'gave-up', lastError: 'boom' } }];
        },
      },
    },
    defaultConfig(),
  );
  assert.equal(state.connection.state, 'failed');
  assert.equal(state.connection.message, 'boom');
  assert.equal(state.tokenConfigured, false);
});

test('readSettingsState maps all connection states and tolerates service failures', async () => {
  const cases = [
    [{ state: 'connected', toolCount: 8 }, { state: 'connected', toolCount: 8 }],
    [{ state: 'connecting', lastError: 'dialing' }, { state: 'connecting', message: 'dialing' }],
    [{ state: 'waiting-credentials' }, { state: 'waiting-credentials' }],
    [
      { state: 'waiting-authorization', lastError: 'approve' },
      { state: 'waiting-authorization', message: 'approve' },
    ],
    [
      { state: 'reconnecting', attempt: 2, maxAttempts: 5, lastError: 'retry' },
      { state: 'reconnecting', attempt: 2, maxAttempts: 5, message: 'retry' },
    ],
    [
      { state: 'failed', reason: 'gave-up', lastError: 'boom' },
      { state: 'failed', reason: 'gave-up', message: 'boom' },
    ],
    [{ state: 'closed' }, { state: 'closed' }],
    [{ state: 'disabled' }, { state: 'disabled' }],
  ];
  for (const [status, expected] of cases) {
    const state = await readSettingsState(
      {
        credentials: { async describe() { return { configured: true }; } },
        mcpManager: { list() { return [{ name: SERVER_NAME, status }]; } },
      },
      defaultConfig(),
    );
    assert.equal(state.tokenConfigured, true);
    assert.deepEqual(state.connection, expected);
  }

  const missing = await readSettingsState(
    {
      credentials: { async describe() { return { configured: true }; } },
      mcpManager: { list() { return []; } },
    },
    defaultConfig(),
  );
  assert.deepEqual(missing.connection, { state: 'missing' });

  const listThrows = await readSettingsState(
    {
      credentials: { async describe() { return { configured: true }; } },
      mcpManager: { list() { throw new Error('list failed'); } },
    },
    defaultConfig(),
  );
  assert.equal(listThrows.tokenConfigured, true);
  assert.deepEqual(listThrows.connection, { state: 'missing' });

  const describeThrows = await readSettingsState(
    {
      credentials: { async describe() { throw new Error('store failed'); } },
      mcpManager: {
        list() {
          return [{ name: SERVER_NAME, status: { state: 'connected', toolCount: 8 } }];
        },
      },
    },
    defaultConfig(),
  );
  assert.equal(describeThrows.tokenConfigured, false);
  assert.deepEqual(describeThrows.connection, { state: 'connected', toolCount: 8 });
});

