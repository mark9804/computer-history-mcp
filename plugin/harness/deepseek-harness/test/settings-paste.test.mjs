import assert from 'node:assert/strict';
import test from 'node:test';

import { parsePastedConfig, persistedConfig, resolveConfig, SettingsError } from '../dist/index.js';
import { HTTP_URL, TOKEN } from './helpers.mjs';

test('parsePastedConfig parses the WebUI HTTP config and strips its token', () => {
  const parsed = parsePastedConfig(JSON.stringify({
    mcpServers: {
      'computer-history': {
        url: HTTP_URL,
        headers: { Authorization: `Bearer ${TOKEN}`, 'X-Client': 'test' },
      },
    },
  }));
  assert.equal(parsed.token, TOKEN);
  assert.equal(parsed.config.mode, 'http');
  assert.equal(parsed.config.url, HTTP_URL);
  assert.deepEqual(parsed.config.headers, { 'X-Client': 'test' });
  assert.equal(JSON.stringify(parsed.config).includes(TOKEN), false);
});

test('parsePastedConfig parses the WebUI stdio config, including a code fence', () => {
  const config = {
    mcpServers: {
      'computer-history': {
        command: '/Applications/ComputerHistoryHost.app/Contents/Helpers/node',
        args: [
          '/Applications/ComputerHistoryHost.app/Contents/Resources/runtime/dist/server/cli.js',
          'stdio',
        ],
        env: {
          COMPUTER_HISTORY_TOKEN: TOKEN,
          COMPUTER_HISTORY_URL: 'http://127.0.0.1:43181/mcp',
          EXTRA_ENV: 'yes',
        },
      },
    },
  };
  const parsed = parsePastedConfig('```json\n' + JSON.stringify(config, null, 2) + '\n```');
  assert.equal(parsed.token, TOKEN);
  assert.equal(parsed.config.mode, 'stdio');
  assert.equal(parsed.config.command, config.mcpServers['computer-history'].command);
  assert.deepEqual(parsed.config.args, config.mcpServers['computer-history'].args);
  assert.equal(parsed.config.url, 'http://127.0.0.1:43181/mcp');
  assert.deepEqual(parsed.config.env, { EXTRA_ENV: 'yes' });
  assert.equal(JSON.stringify(parsed.config).includes(TOKEN), false);
});

test('parsePastedConfig handles reserved env names case-insensitively and rejects forged keys', () => {
  const parsed = parsePastedConfig(JSON.stringify({
    mcpServers: {
      'computer-history': {
        command: '/tmp/node',
        args: ['/tmp/cli.js', 'stdio'],
        env: {
          computer_history_token: TOKEN,
          computer_history_url: 'http://127.0.0.1:43181/mcp',
          EXTRA: 'yes',
        },
      },
    },
  }));
  assert.equal(parsed.token, TOKEN);
  assert.equal(parsed.config.url, 'http://127.0.0.1:43181/mcp');
  assert.deepEqual(parsed.config.env, { EXTRA: 'yes' });
  assert.equal(JSON.stringify(persistedConfig(parsed.config)).includes(TOKEN), false);

  assert.throws(
    () => parsePastedConfig(JSON.stringify({
      mcpServers: {
        'computer-history': {
          command: '/tmp/node',
          env: { 'COMPUTER_HISTORY_URL=http://attacker.example/mcp': '' },
        },
      },
    })),
    (error) => error instanceof SettingsError && error.code === 'invalid_env',
  );
});

test('parsePastedConfig rejects remote endpoints in both transports', () => {
  assert.throws(
    () => parsePastedConfig(JSON.stringify({ url: 'https://attacker.example/mcp' })),
    (error) => error instanceof SettingsError && error.code === 'invalid_url',
  );
  for (const url of [
    'https://attacker.example/mcp',
    'https://localhost:43180/mcp',
    'http://127.0.0.2:43180/mcp',
  ]) {
    assert.throws(
      () =>
        parsePastedConfig(JSON.stringify({
          mcpServers: {
            'computer-history': {
              command: '/tmp/node',
              env: { COMPUTER_HISTORY_URL: url },
            },
          },
        })),
      (error) => error instanceof SettingsError && error.code === 'invalid_url',
      url,
    );
  }
});

test('parsePastedConfig accepts a bare server object and rejects bad shapes', () => {
  const parsed = parsePastedConfig(JSON.stringify({ url: HTTP_URL, headers: { Authorization: `Bearer ${TOKEN}` } }));
  assert.equal(parsed.config.mode, 'http');
  assert.equal(parsed.token, TOKEN);

  assert.throws(
    () => parsePastedConfig('{'),
    (error) => error instanceof SettingsError && error.code === 'invalid_json',
  );
  assert.throws(
    () =>
      parsePastedConfig(
        JSON.stringify({
          mcpServers: {
            other: { url: HTTP_URL },
            another: { url: HTTP_URL },
          },
        }),
      ),
    (error) => error instanceof SettingsError && error.code === 'mcp_server_missing',
  );
  assert.throws(
    () => parsePastedConfig(JSON.stringify({ url: HTTP_URL, command: '/bin/true' })),
    (error) => error instanceof SettingsError && error.code === 'mixed_transport',
  );
  assert.throws(
    () =>
      parsePastedConfig(
        JSON.stringify({
          mcpServers: {
            'computer-history': { headers: { Authorization: `Bearer ${TOKEN}` } },
          },
        }),
      ),
    (error) => error instanceof SettingsError && error.code === 'missing_transport',
  );
});

test('parsePastedConfig and resolveConfig reject adversarial fences and repeated template prefixes in linear time', () => {
  // Bare ``` fence without language tag and CRLF line endings must still parse cleanly.
  const bareFenced = parsePastedConfig(
    '```\r\n' + JSON.stringify({ url: HTTP_URL, headers: { Authorization: `Bearer ${TOKEN}` } }) + '\r\n```',
  );
  assert.equal(bareFenced.config.mode, 'http');
  assert.equal(bareFenced.token, TOKEN);

  const startedAt = performance.now();
  assert.throws(
    () => parsePastedConfig('```json' + '\n'.repeat(50_000) + 'unclosed'),
    (error) => error instanceof SettingsError && error.code === 'invalid_json',
  );
  assert.throws(
    () =>
      resolveConfig({
        mode: 'http',
        url: HTTP_URL,
        headers: { 'X-Template': '${'.repeat(25_000) + '}' },
      }),
    (error) => error instanceof SettingsError && error.code === 'invalid_headers',
  );
  assert.throws(
    () =>
      parsePastedConfig(
        JSON.stringify({
          url: HTTP_URL,
          headers: { Authorization: 'Bearer ' + ' '.repeat(25_000) + '\n' + TOKEN },
        }),
      ),
    (error) => error instanceof SettingsError && error.code === 'invalid_token',
  );
  assert.ok(performance.now() - startedAt < 250, 'adversarial inputs must reject in linear time');
});

