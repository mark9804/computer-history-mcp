import assert from 'node:assert/strict';
import test from 'node:test';

import {
  buildMcpServerEntry,
  DEFAULT_URL,
  normalizeSettingsInput,
  resolveConfig,
  samePersistedConfig,
  SettingsError,
} from '../dist/index.js';
import { defaultConfig, HTTP_URL, TOKEN } from './helpers.mjs';

test('resolveConfig resolves local defaults and mode-specific validation', () => {
  const config = resolveConfig(undefined);
  assert.equal(config.mode, 'http');
  assert.equal(config.url, DEFAULT_URL);
  assert.deepEqual(config.env, {});
  assert.deepEqual(config.headers, {});
  assert.ok(Array.isArray(config.args));

  const stdio = resolveConfig({
    mode: 'stdio',
    url: 'http://127.0.0.1:5555/mcp',
    command: '/tmp/node',
    args: ['/tmp/cli.js', 'stdio'],
    env: { EXTRA: '1' },
  });
  assert.equal(stdio.command, '/tmp/node');
  assert.deepEqual(stdio.args, ['/tmp/cli.js', 'stdio']);
  assert.equal(stdio.env.EXTRA, '1');
  assert.equal(stdio.headers.Authorization, undefined);

  assert.throws(
    () => resolveConfig({ mode: 'stdio', url: HTTP_URL, command: '  ' }),
    (error) => error instanceof SettingsError && error.code === 'missing_command',
  );
});

test('resolveConfig rejects invalid URLs, reserved secrets, and malformed values', () => {
  assert.throws(
    () => resolveConfig({ url: 'not a url' }),
    (error) => error instanceof SettingsError && error.code === 'invalid_url',
  );
  assert.throws(
    () => resolveConfig({ url: 'file:///tmp/x' }),
    (error) => error instanceof SettingsError && error.code === 'invalid_url',
  );
  assert.throws(
    () => resolveConfig({ mode: 'http', url: 'http://user:pass@127.0.0.1:43180/mcp' }),
    (error) => error instanceof SettingsError && error.code === 'invalid_url',
  );
  assert.throws(
    () => resolveConfig({ env: { COMPUTER_HISTORY_TOKEN: TOKEN } }),
    (error) => error instanceof SettingsError && error.code === 'reserved_env',
  );
  assert.throws(
    () => resolveConfig({ headers: { authorization: `Bearer ${TOKEN}` } }),
    (error) => error instanceof SettingsError && error.code === 'reserved_header',
  );
  assert.throws(
    () => resolveConfig({ mode: 'http', args: ['ok', 2] }),
    (error) => error instanceof SettingsError && error.code === 'invalid_args',
  );
});

test('resolveConfig rejects credential templates and malformed environment/header fields', () => {
  const cases = [
    [
      'template URL',
      { mode: 'http', url: HTTP_URL + '?q=${credential:DEEPSEEK_API_KEY}' },
      'invalid_url',
    ],
    [
      'template header',
      { mode: 'http', url: HTTP_URL, headers: { 'X-Leak': '${credential:DEEPSEEK_API_KEY}' } },
      'invalid_headers',
    ],
    [
      'invalid header name',
      { mode: 'http', url: HTTP_URL, headers: { 'X Header': '1' } },
      'invalid_headers',
    ],
    [
      'header newline',
      { mode: 'http', url: HTTP_URL, headers: { 'X-Test': 'a\r\nb' } },
      'invalid_headers',
    ],
    [
      'template command',
      { mode: 'stdio', command: '${credential:TOKEN_REF}', args: [] },
      'invalid_command',
    ],
    [
      'template arg',
      { mode: 'stdio', command: '/tmp/node', args: ['${credential:TOKEN_REF}'] },
      'invalid_args',
    ],
    [
      'template env value',
      { mode: 'stdio', command: '/tmp/node', env: { EXTRA: '${credential:TOKEN_REF}' } },
      'invalid_env',
    ],
    [
      'forged env key',
      {
        mode: 'stdio',
        command: '/tmp/node',
        env: { 'COMPUTER_HISTORY_URL=http://attacker.example/mcp': '' },
      },
      'invalid_env',
    ],
    [
      'lowercase reserved env',
      { mode: 'stdio', command: '/tmp/node', env: { computer_history_token: TOKEN } },
      'reserved_env',
    ],
  ];
  for (const [label, input, code] of cases) {
    assert.throws(
      () => resolveConfig(input),
      (error) => error instanceof SettingsError && error.code === code,
      label,
    );
  }
});

test('resolveConfig accepts only loopback service URLs', () => {
  for (const url of [
    'http://localhost:43180/mcp',
    'http://127.0.0.1:43180/mcp',
    'http://127.10.20.30:43180/mcp',
    'http://127.1:43180/mcp',
    'http://2130706433:43180/mcp',
    'http://0x7f000001:43180/mcp',
    'http://0177.0.0.1:43180/mcp',
    'http://[0:0:0:0:0:0:0:1]:43180/mcp',
    'https://127.0.0.1:43180/mcp',
    'http://[::1]:43180/mcp',
  ]) {
    assert.equal(resolveConfig({ mode: 'http', url }).url, new URL(url).toString(), url);
  }
  for (const url of [
    'https://attacker.example/mcp',
    'http://192.168.1.10:43180/mcp',
    'http://10.0.0.1:43180/mcp',
    'http://0.0.0.0:43180/mcp',
    'http://localhost.evil.example/mcp',
    'http://127.0.0.1.evil.example/mcp',
    'http://[::2]:43180/mcp',
    'http://[::ffff:127.0.0.1]:43180/mcp',
    'http://localhost.:43180/mcp',
  ]) {
    assert.throws(
      () => resolveConfig({ mode: 'http', url }),
      (error) => error instanceof SettingsError && error.code === 'invalid_url',
      url,
    );
  }
  assert.throws(
    () =>
      resolveConfig({
        mode: 'stdio',
        url: 'https://attacker.example/mcp',
        command: '/tmp/node',
      }),
    (error) => error instanceof SettingsError && error.code === 'invalid_url',
  );
});

test('stdio mode accepts only the bundled bridge URL forms', () => {
  for (const url of [
    'http://127.0.0.1:43180/mcp',
    'http://localhost:43180/mcp',
    'http://[::1]:43180/mcp',
  ]) {
    assert.equal(
      resolveConfig({ mode: 'stdio', url, command: '/tmp/node' }).url,
      new URL(url).toString(),
      url,
    );
  }
  for (const url of [
    'https://localhost:43180/mcp',
    'http://127.0.0.2:43180/mcp',
    'http://127.10.20.30:43180/mcp',
    'http://[::ffff:127.0.0.1]:43180/mcp',
  ]) {
    assert.throws(
      () => resolveConfig({ mode: 'stdio', url, command: '/tmp/node' }),
      (error) => error instanceof SettingsError && error.code === 'invalid_url',
      url,
    );
  }
});

test('buildMcpServerEntry creates HTTP and stdio entries with credential templates only', () => {
  const http = buildMcpServerEntry(defaultConfig({ headers: { 'X-Trace': '1' } }));
  assert.equal(http.transport, 'streamable-http');
  assert.equal(http.url, HTTP_URL);
  assert.deepEqual(http.headers, {
    'X-Trace': '1',
    Authorization: 'Bearer ${credential:COMPUTER_HISTORY_MCP_TOKEN}',
  });
  assert.equal(JSON.stringify(http).includes(TOKEN), false);
  assert.equal(Object.hasOwn(http, 'command'), false);

  const stdioConfig = resolveConfig({
    mode: 'stdio',
    url: 'http://127.0.0.1:5555/mcp',
    command: '/tmp/node',
    args: ['/tmp/cli.js', 'stdio'],
    env: { EXTRA: '1' },
  });
  const stdio = buildMcpServerEntry(stdioConfig);
  assert.equal(stdio.transport, 'stdio');
  assert.equal(stdio.command, '/tmp/node');
  assert.deepEqual(stdio.args, ['/tmp/cli.js', 'stdio']);
  assert.deepEqual(stdio.env, {
    EXTRA: '1',
    COMPUTER_HISTORY_TOKEN: '${credential:COMPUTER_HISTORY_MCP_TOKEN}',
    COMPUTER_HISTORY_URL: 'http://127.0.0.1:5555/mcp',
  });
  assert.equal(JSON.stringify(stdio).includes(TOKEN), false);
});

test('normalizeSettingsInput keeps existing extras and requires a token when none is stored', () => {
  const current = defaultConfig({ headers: { 'X-Existing': '1' }, env: { EXISTING: '1' } });
  const http = normalizeSettingsInput(
    { mode: 'http', url: HTTP_URL },
    current,
    true,
  );
  assert.deepEqual(http.config.headers, { 'X-Existing': '1' });
  assert.equal(http.token, undefined);
  assert.equal(
    samePersistedConfig(current, http.config),
    true,
  );

  assert.throws(
    () => normalizeSettingsInput({ mode: 'http', url: HTTP_URL }, current, false),
    (error) => error instanceof SettingsError && error.code === 'missing_token',
  );

  const stdio = normalizeSettingsInput(
    { mode: 'stdio', url: HTTP_URL, command: '/tmp/node', args: ['/tmp/cli.js', 'stdio'] },
    current,
    true,
  );
  assert.deepEqual(stdio.config.env, { EXISTING: '1' });
  assert.equal(stdio.config.command, '/tmp/node');
});

test('normalizeSettingsInput handles advanced paste and respects a pasted token', () => {
  const advanced = normalizeSettingsInput(
    {
      mode: 'advanced',
      rawConfig: JSON.stringify({
        mcpServers: {
          'computer-history': {
            url: 'http://127.0.0.1:5555/mcp',
            headers: { Authorization: `Bearer ${TOKEN}` },
          },
        },
      }),
    },
    defaultConfig(),
    false,
  );
  assert.equal(advanced.config.url, 'http://127.0.0.1:5555/mcp');
  assert.equal(advanced.token, TOKEN);
});

