import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { Readable } from 'node:stream';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  createSettingsHandler,
  DEFAULT_CREDENTIAL_REF,
  resolveConfig,
  SERVER_NAME,
} from '../dist/index.js';

export const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
export const TOKEN = 'chmcp_test-token';
export const HTTP_URL = 'http://127.0.0.1:43180/mcp';
export const OWNER = { principal: { kind: 'owner' } };

export function readJson(relativePath) {
  return JSON.parse(readFileSync(path.join(packageRoot, relativePath), 'utf8'));
}

export function defaultConfig(overrides = {}) {
  return resolveConfig({ mode: 'http', url: HTTP_URL, ...overrides });
}

export function makeRequest(method, body) {
  const req = Readable.from(body === undefined ? [] : [Buffer.from(JSON.stringify(body))]);
  req.method = method;
  req.url = '/computer-history/settings';
  return req;
}

export function makeResponse() {
  let status;
  let headers = {};
  const chunks = [];
  return {
    writeHead(nextStatus, nextHeaders) {
      status = nextStatus;
      headers = { ...headers, ...nextHeaders };
    },
    end(chunk) {
      if (chunk !== undefined) chunks.push(Buffer.from(chunk));
    },
    setHeader(key, value) {
      headers[key] = value;
    },
    get status() {
      return status;
    },
    get headers() {
      return headers;
    },
    get body() {
      return JSON.parse(Buffer.concat(chunks).toString('utf8'));
    },
  };
}

export function createHandlerHarness(options = {}) {
  let token = options.tokenConfigured === false ? undefined : (options.token ?? 'stored-token');
  const order = [];
  const tokenWrites = [];
  const configWrites = [];
  const serverStatus = options.serverStatus ?? { state: 'connected', toolCount: 8 };
  const entry = { options: { id: 'computer-history' } };
  const ctx = {
    credentials: {
      async describe(ref) {
        assert.equal(ref, DEFAULT_CREDENTIAL_REF);
        return { configured: token !== undefined, writable: true };
      },
      async set(ref, value) {
        order.push('token');
        tokenWrites.push({ ref, value });
        token = value;
      },
    },
    configEditor: {
      async edit(entryArg, change) {
        order.push('config');
        const next = change({}, {});
        configWrites.push({ entry: entryArg, next });
      },
    },
    mcpManager: {
      list() {
        return [{ name: SERVER_NAME, configured: false, status: serverStatus }];
      },
    },
    logger: { warn() {} },
  };
  const currentConfig = options.currentConfig ?? defaultConfig();
  const handler = createSettingsHandler(ctx, currentConfig, entry);
  return { handler, entry, tokenWrites, configWrites, order, getToken: () => token };
}
