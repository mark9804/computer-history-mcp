/**
 * Configuration and paste-parsing helpers shared by the Host adapter and its
 * settings route. The module has no runtime dependencies, so tests can run
 * against the compiled dist/ output with plain `node --test`.
 */

import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

import type { McpServerRegistration } from '@deepseek-ai/dsh-mcp-manager';

export const SERVER_NAME = 'computer_history';
export const DEFAULT_URL = 'http://127.0.0.1:43180/mcp';
export const DEFAULT_CREDENTIAL_REF = 'COMPUTER_HISTORY_MCP_TOKEN';
export const SETTINGS_PATH = '/computer-history/settings';
export const ROW_ID = 'computer-history';
export const TOKEN_ENV = 'COMPUTER_HISTORY_TOKEN';
export const URL_ENV = 'COMPUTER_HISTORY_URL';

const ENV_NAME_PATTERN = /^[A-Za-z_][A-Za-z0-9_]*$/;
const HEADER_NAME_PATTERN = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;
const RESERVED_ENV_NAMES = new Set([TOKEN_ENV.toLowerCase(), URL_ENV.toLowerCase()]);

function hasTemplateSyntax(value: string): boolean {
  const open = value.indexOf('${');
  return open !== -1 && value.indexOf('}', open + 2) !== -1;
}

export type ConnectionMode = 'http' | 'stdio';
export type SettingsMode = ConnectionMode | 'advanced';

export interface ConnectionConfig {
  readonly mode: ConnectionMode;
  readonly url: string;
  readonly command: string;
  readonly args: readonly string[];
  /** Extra stdio environment values. Reserved token/URL entries are never stored here. */
  readonly env: Readonly<Record<string, string>>;
  /** Extra HTTP headers. Authorization is supplied from DSH credentials at runtime. */
  readonly headers: Readonly<Record<string, string>>;
}

export interface PublicConfig {
  readonly mode: ConnectionMode;
  readonly url: string;
  readonly command: string;
  readonly args: string[];
}

export interface ParsedPastedConfig {
  readonly config: ConnectionConfig;
  readonly token: string | undefined;
}

export interface NormalizedSettingsInput {
  readonly config: ConnectionConfig;
  readonly token: string | undefined;
}

export type SettingsErrorCode =
  | 'invalid_body'
  | 'invalid_json'
  | 'invalid_config'
  | 'invalid_mode'
  | 'invalid_url'
  | 'invalid_command'
  | 'invalid_args'
  | 'invalid_env'
  | 'invalid_headers'
  | 'invalid_token'
  | 'missing_token'
  | 'missing_command'
  | 'missing_transport'
  | 'mcp_server_missing'
  | 'unsupported_shape'
  | 'mixed_transport'
  | 'reserved_env'
  | 'reserved_header'
  | 'credential_unavailable'
  | 'credential_not_writable'
  | 'config_not_editable'
  | 'config_saved_token_failed'
  | 'save_failed';

/** Thrown for user-correctable settings or pasted-config problems. */
export class SettingsError extends Error {
  readonly code: SettingsErrorCode;

  constructor(code: SettingsErrorCode, message: string) {
    super(message);
    this.name = 'SettingsError';
    this.code = code;
  }
}

type JsonObject = Record<string, unknown>;

function isReservedEnvName(name: string): boolean {
  return RESERVED_ENV_NAMES.has(name.toLowerCase());
}

function isPlainObject(value: unknown): value is JsonObject {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function isLoopbackHostname(hostname: string): boolean {
  const host = hostname.toLowerCase();
  if (host === 'localhost' || host === '[::1]') return true;
  if (!/^127(?:\.\d{1,3}){3}$/.test(host)) return false;
  return host
    .split('.')
    .slice(1)
    .every((part) => Number(part) <= 255);
}

function normalizeHttpUrl(value: unknown): string {
  if (typeof value !== 'string' || value.trim().length === 0) {
    throw new SettingsError('invalid_url', 'The service URL must be a non-empty string.');
  }
  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    throw new SettingsError('invalid_url', 'The service URL is not a valid HTTP(S) URL.');
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new SettingsError('invalid_url', 'The service URL must use http: or https:.');
  }
  if (parsed.username !== '' || parsed.password !== '') {
    throw new SettingsError('invalid_url', 'The service URL must not contain credentials.');
  }
  if (hasTemplateSyntax(value) || hasTemplateSyntax(parsed.toString())) {
    throw new SettingsError(
      'invalid_url',
      'The service URL must not contain ${...} credential template syntax.',
    );
  }
  if (!isLoopbackHostname(parsed.hostname)) {
    throw new SettingsError(
      'invalid_url',
      'The service URL must point to this computer (localhost, 127.0.0.0/8, or [::1]).',
    );
  }
  return parsed.toString();
}

function normalizeConnectionUrl(value: unknown, mode: ConnectionMode): string {
  const url = normalizeHttpUrl(value);
  if (mode === 'stdio') {
    const parsed = new URL(url);
    const host = parsed.hostname.toLowerCase();
    if (
      parsed.protocol !== 'http:' ||
      (host !== '127.0.0.1' && host !== 'localhost' && host !== '[::1]')
    ) {
      throw new SettingsError(
        'invalid_url',
        'stdio mode requires an http:// loopback URL (127.0.0.1, localhost, or [::1]).',
      );
    }
  }
  return url;
}

function normalizeStringArray(value: unknown, field: string): string[] {
  if (!Array.isArray(value)) {
    throw new SettingsError('invalid_args', `"${field}" must be an array of strings.`);
  }
  if (value.length > 64) {
    throw new SettingsError('invalid_args', `"${field}" has too many entries.`);
  }
  const out: string[] = [];
  for (const item of value) {
    if (typeof item !== 'string') {
      throw new SettingsError('invalid_args', `"${field}" must contain only strings.`);
    }
    if (item.length > 8192 || item.includes('\0')) {
      throw new SettingsError('invalid_args', `"${field}" contains an invalid argument.`);
    }
    if (hasTemplateSyntax(item)) {
      throw new SettingsError(
        'invalid_args',
        `"${field}" must not contain \${...} credential template syntax.`,
      );
    }
    out.push(item);
  }
  return out;
}

function normalizeStringMap(
  value: unknown,
  field: string,
  code: SettingsErrorCode,
): Record<string, string> {
  if (value === undefined || value === null) return {};
  if (!isPlainObject(value)) {
    throw new SettingsError(code, `"${field}" must be an object of string values.`);
  }
  const out: Record<string, string> = {};
  for (const [key, item] of Object.entries(value)) {
    if (key.length === 0 || key === '__proto__' || typeof item !== 'string') {
      throw new SettingsError(code, `"${field}" must be an object of string values.`);
    }
    if (key.includes('\0') || item.includes('\0')) {
      throw new SettingsError(code, `"${field}" contains an invalid character.`);
    }
    if (hasTemplateSyntax(item)) {
      throw new SettingsError(
        code,
        `"${field}" must not contain \${...} credential template syntax.`,
      );
    }
    out[key] = item;
  }
  return out;
}

function stripLeadingHorizontalSpaces(value: string, start: number): string {
  let idx = start;
  while (idx < value.length && (value[idx] === ' ' || value[idx] === '\t')) {
    idx += 1;
  }
  return value.slice(idx);
}

function validateBareToken(token: string): string {
  if (token.length === 0 || token.length > 4096 || !/^[\x21-\x7E]+$/.test(token)) {
    throw new SettingsError(
      'invalid_token',
      'The client token must be 1-4096 printable ASCII characters with no whitespace or control characters.',
    );
  }
  if (hasTemplateSyntax(token)) {
    throw new SettingsError(
      'invalid_token',
      'The client token must not contain ${...} credential template syntax.',
    );
  }
  return token;
}

/**
 * Normalize a client token. Accepts a bare token or an "Authorization: Bearer"
 * value pasted into the token field.
 */
export function normalizeToken(value: unknown): string {
  if (typeof value !== 'string') {
    throw new SettingsError('invalid_token', 'The client token must be a string.');
  }
  let token = value.trim();
  if (/^bearer[ \t]/i.test(token)) {
    token = stripLeadingHorizontalSpaces(token, 6);
  }
  return validateBareToken(token);
}

/**
 * Default stdio helper paths for the installed macOS ComputerHistoryHost app.
 * Returns empty fields when the app is not in a known location.
 */
export function defaultStdioPaths(): { command: string; args: string[] } {
  const roots = [
    join(homedir(), 'Applications', 'ComputerHistoryHost.app', 'Contents'),
    '/Applications/ComputerHistoryHost.app/Contents',
  ];
  for (const root of roots) {
    const command = join(root, 'Helpers', 'node');
    const cli = join(root, 'Resources', 'runtime', 'dist', 'server', 'cli.js');
    if (existsSync(command) && existsSync(cli)) {
      return { command, args: [cli, 'stdio'] };
    }
  }
  return { command: '', args: [] };
}

function stripReservedHeaders(headers: Record<string, string>): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [key, value] of Object.entries(headers)) {
    if (key.toLowerCase() === 'authorization') continue;
    out[key] = value;
  }
  return out;
}

function stripReservedEnv(env: Record<string, string>): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [key, value] of Object.entries(env)) {
    if (isReservedEnvName(key)) continue;
    out[key] = value;
  }
  return out;
}

function reservedEnvValue(env: Record<string, string>, name: string): string | undefined {
  if (Object.hasOwn(env, name)) return env[name];
  for (const [key, value] of Object.entries(env)) {
    if (key.toLowerCase() === name.toLowerCase()) return value;
  }
  return undefined;
}

function validateExtras(config: Pick<ConnectionConfig, 'env' | 'headers'>): void {
  for (const key of Object.keys(config.env)) {
    if (isReservedEnvName(key)) {
      throw new SettingsError(
        'reserved_env',
        `"env" must not contain ${TOKEN_ENV} or ${URL_ENV}; the plugin supplies those values.`,
      );
    }
    if (!ENV_NAME_PATTERN.test(key)) {
      throw new SettingsError(
        'invalid_env',
        '"env" contains an invalid variable name; use letters, digits, and underscores.',
      );
    }
  }
  for (const [key, value] of Object.entries(config.headers)) {
    if (key.toLowerCase() === 'authorization') {
      throw new SettingsError(
        'reserved_header',
        '"headers" must not contain Authorization; the plugin supplies the Bearer token.',
      );
    }
    if (!HEADER_NAME_PATTERN.test(key)) {
      throw new SettingsError('invalid_headers', '"headers" contains an invalid header name.');
    }
    if (/[\u0000-\u0008\u000a-\u001f\u007f-\u009f]/.test(value)) {
      throw new SettingsError('invalid_headers', '"headers" contains an invalid header value.');
    }
  }
}

/** Resolve a stored or submitted connection config with local defaults. */
export function resolveConfig(raw: unknown): ConnectionConfig {
  if (raw !== undefined && raw !== null && !isPlainObject(raw)) {
    throw new SettingsError('invalid_config', 'Plugin config must be an object.');
  }
  const config: JsonObject = raw ?? {};
  const rawMode = config.mode === undefined ? 'http' : config.mode;
  if (rawMode !== 'http' && rawMode !== 'stdio') {
    throw new SettingsError('invalid_mode', 'Config.mode must be "http" or "stdio".');
  }
  const mode: ConnectionMode = rawMode;
  const url = normalizeConnectionUrl(
    config.url === undefined ? DEFAULT_URL : config.url,
    mode,
  );
  const defaults = defaultStdioPaths();
  const rawCommand = config.command === undefined ? defaults.command : config.command;
  if (typeof rawCommand !== 'string') {
    throw new SettingsError('invalid_command', 'Config.command must be a string.');
  }
  const command = rawCommand.trim();
  if (command.includes('\0')) {
    throw new SettingsError('invalid_command', 'Config.command contains an invalid character.');
  }
  if (hasTemplateSyntax(command)) {
    throw new SettingsError(
      'invalid_command',
      'Config.command must not contain ${...} credential template syntax.',
    );
  }
  const args =
    config.args === undefined ? [...defaults.args] : normalizeStringArray(config.args, 'args');
  const env = normalizeStringMap(config.env, 'env', 'invalid_env');
  const headers = normalizeStringMap(config.headers, 'headers', 'invalid_headers');
  validateExtras({ env, headers });
  if (mode === 'stdio' && command.length === 0) {
    throw new SettingsError('missing_command', 'stdio mode requires a command.');
  }
  return { mode, url, command, args, env, headers };
}

/**
 * Best-effort view of a stored config that failed validation, used by the
 * settings page for display and as a base when preserving valid extras.
 */
export function salvageConfig(raw: unknown): ConnectionConfig {
  const config: JsonObject = isPlainObject(raw) ? raw : {};
  const mode: ConnectionMode = config.mode === 'stdio' ? 'stdio' : 'http';
  const defaults = defaultStdioPaths();

  let url = DEFAULT_URL;
  if (typeof config.url === 'string' && config.url.trim() !== '') {
    const trimmed = config.url.trim();
    try {
      url = normalizeHttpUrl(trimmed);
    } catch {
      url = trimmed;
    }
  }
  const rawCommand = config.command === undefined ? defaults.command : config.command;
  const command = typeof rawCommand === 'string' ? rawCommand.trim() : defaults.command;
  const args = Array.isArray(config.args)
    ? config.args.filter(
        (item): item is string => typeof item === 'string' && !item.includes('\0'),
      )
    : [...defaults.args];

  const headers: Record<string, string> = {};
  if (isPlainObject(config.headers)) {
    for (const [key, value] of Object.entries(config.headers)) {
      if (typeof value !== 'string' || key.toLowerCase() === 'authorization') continue;
      if (!HEADER_NAME_PATTERN.test(key)) continue;
      if (/[\u0000-\u0008\u000a-\u001f\u007f-\u009f]/.test(value)) continue;
      if (hasTemplateSyntax(value)) continue;
      headers[key] = value;
    }
  }
  const env: Record<string, string> = {};
  if (isPlainObject(config.env)) {
    for (const [key, value] of Object.entries(config.env)) {
      if (typeof value !== 'string' || isReservedEnvName(key)) continue;
      if (!ENV_NAME_PATTERN.test(key) || value.includes('\0')) continue;
      if (hasTemplateSyntax(value)) continue;
      env[key] = value;
    }
  }
  return { mode, url, command, args, env, headers };
}

/** Build the object handed to `mcpManager.register`. */
export function buildMcpServerEntry(
  config: ConnectionConfig,
  credentialRef: string = DEFAULT_CREDENTIAL_REF,
): McpServerRegistration {
  const credentialTemplate = '${credential:' + credentialRef + '}';
  if (config.mode === 'http') {
    return {
      transport: 'streamable-http',
      url: config.url,
      headers: {
        ...config.headers,
        Authorization: 'Bearer ' + credentialTemplate,
      },
      toolLoading: 'eager',
    };
  }
  return {
    transport: 'stdio',
    command: config.command,
    args: [...config.args],
    env: {
      ...config.env,
      [TOKEN_ENV]: credentialTemplate,
      [URL_ENV]: config.url,
    },
    toolLoading: 'eager',
  };
}

/** The user-editable, non-secret shape returned to the settings page. */
export function toPublicConfig(config: ConnectionConfig): PublicConfig {
  return {
    mode: config.mode,
    url: config.url,
    command: config.command,
    args: [...config.args],
  };
}

/** The raw config persisted through DSH's config editor. Secrets are never included. */
export function persistedConfig(config: ConnectionConfig): Record<string, unknown> {
  if (config.mode === 'http') {
    return {
      mode: 'http',
      url: config.url,
      ...(Object.keys(config.headers).length > 0 ? { headers: { ...config.headers } } : {}),
    };
  }
  return {
    mode: 'stdio',
    url: config.url,
    command: config.command,
    args: [...config.args],
    ...(Object.keys(config.env).length > 0 ? { env: { ...config.env } } : {}),
  };
}

/** Whether two resolved configs would persist the same connection details. */
export function samePersistedConfig(left: ConnectionConfig, right: ConnectionConfig): boolean {
  return JSON.stringify(persistedConfig(left)) === JSON.stringify(persistedConfig(right));
}

function stripCodeFence(text: string): string {
  const trimmed = text.trim();
  if (!trimmed.startsWith('```') || !trimmed.endsWith('```')) return trimmed;
  const firstNewline = trimmed.indexOf('\n');
  const lastNewline = trimmed.lastIndexOf('\n', trimmed.length - 4);
  if (firstNewline === -1 || lastNewline <= firstNewline) return trimmed;
  const openTag = trimmed.slice(3, firstNewline).trim().toLowerCase();
  if (openTag !== '' && openTag !== 'json') return trimmed;
  if (trimmed.slice(lastNewline + 1, trimmed.length - 3) !== '') return trimmed;
  const inner = trimmed.slice(firstNewline + 1, lastNewline);
  return inner.endsWith('\r') ? inner.slice(0, -1) : inner;
}

function selectServer(doc: unknown): JsonObject {
  if (!isPlainObject(doc)) {
    throw new SettingsError('unsupported_shape', 'The MCP config must be a JSON object.');
  }
  if (isPlainObject(doc.mcpServers)) {
    const servers = doc.mcpServers;
    if (Object.hasOwn(servers, 'computer-history')) {
      const entry = servers['computer-history'];
      if (!isPlainObject(entry)) {
        throw new SettingsError(
          'unsupported_shape',
          'The computer-history entry must be an object.',
        );
      }
      return entry;
    }
    const keys = Object.keys(servers);
    if (keys.length === 1) {
      const only = servers[keys[0]];
      if (!isPlainObject(only)) {
        throw new SettingsError('unsupported_shape', 'The server entry must be an object.');
      }
      return only;
    }
    throw new SettingsError(
      'mcp_server_missing',
      'Expected mcpServers["computer-history"] or one server entry.',
    );
  }
  if (Object.hasOwn(doc, 'url') || Object.hasOwn(doc, 'command')) return doc;
  throw new SettingsError('mcp_server_missing', 'No MCP server entry was found.');
}

function bearerToken(value: unknown): string {
  if (typeof value !== 'string') {
    throw new SettingsError('invalid_token', 'Authorization must be a string.');
  }
  const trimmed = value.trim();
  if (!/^bearer[ \t]/i.test(trimmed)) {
    throw new SettingsError('invalid_token', 'Authorization must use the Bearer scheme.');
  }
  const rest = stripLeadingHorizontalSpaces(trimmed, 6);
  if (rest.length === 0 || /[\r\n]/.test(rest)) {
    throw new SettingsError('invalid_token', 'Authorization must use the Bearer scheme.');
  }
  return validateBareToken(rest);
}

/**
 * Parse an MCP config copied from the computer-history WebUI. Both the outer
 * `{ "mcpServers": { ... } }` form and a bare server entry are accepted, along
 * with a surrounding Markdown code fence.
 */
export function parsePastedConfig(rawText: unknown): ParsedPastedConfig {
  if (typeof rawText !== 'string' || rawText.trim().length === 0) {
    throw new SettingsError('invalid_json', 'Paste an MCP config JSON document.');
  }
  let doc: unknown;
  try {
    doc = JSON.parse(stripCodeFence(rawText));
  } catch {
    throw new SettingsError('invalid_json', 'The pasted MCP config is not valid JSON.');
  }
  const server = selectServer(doc);
  const hasCommand = typeof server.command === 'string' && server.command.trim().length > 0;
  const hasUrl = typeof server.url === 'string' && server.url.trim().length > 0;
  if (hasCommand && hasUrl) {
    throw new SettingsError('mixed_transport', 'The entry has both "url" and "command".');
  }
  if (!hasCommand && !hasUrl) {
    throw new SettingsError(
      'missing_transport',
      'The entry must contain either "url" or "command".',
    );
  }

  if (hasUrl) {
    if (server.command !== undefined) {
      throw new SettingsError(
        'unsupported_shape',
        '"command" is not valid for an HTTP MCP entry.',
      );
    }
    const url = normalizeHttpUrl(server.url);
    const headers = normalizeStringMap(server.headers, 'headers', 'invalid_headers');
    let token: string | undefined;
    for (const [key, value] of Object.entries(headers)) {
      if (key.toLowerCase() === 'authorization') {
        token = bearerToken(value);
      }
    }
    const config = resolveConfig({
      mode: 'http',
      url,
      headers: stripReservedHeaders(headers),
    });
    return { config, token };
  }

  if (server.url !== undefined) {
    throw new SettingsError('unsupported_shape', '"url" is not valid for a stdio MCP entry.');
  }
  if (typeof server.command !== 'string' || server.command.trim().length === 0) {
    throw new SettingsError('missing_command', 'stdio config requires a non-empty "command".');
  }
  const args = normalizeStringArray(server.args === undefined ? [] : server.args, 'args');
  const env = normalizeStringMap(server.env, 'env', 'invalid_env');
  const extraEnv = stripReservedEnv(env);
  let token: string | undefined;
  const tokenValue = reservedEnvValue(env, TOKEN_ENV);
  if (tokenValue !== undefined) token = normalizeToken(tokenValue);
  const rawUrl = reservedEnvValue(env, URL_ENV);
  const url =
    rawUrl !== undefined && rawUrl.trim() !== '' ? normalizeHttpUrl(rawUrl) : DEFAULT_URL;
  const config = resolveConfig({
    mode: 'stdio',
    url,
    command: server.command.trim(),
    args,
    env: extraEnv,
  });
  return { config, token };
}

/**
 * Validate a settings POST body and turn it into a resolved config plus an
 * optional new token. `hasToken` permits leaving the token blank when one is
 * already stored.
 */
export function normalizeSettingsInput(
  body: unknown,
  currentConfig: ConnectionConfig,
  hasToken: boolean,
): NormalizedSettingsInput {
  if (!isPlainObject(body)) {
    throw new SettingsError('invalid_body', 'The settings request body must be an object.');
  }
  const mode = body.mode;
  let token: string | undefined;
  if (typeof body.token === 'string' && body.token.trim().length > 0) {
    token = normalizeToken(body.token);
  } else if (body.token !== undefined && body.token !== null && typeof body.token !== 'string') {
    throw new SettingsError('invalid_token', 'The client token must be a string.');
  }

  if (mode === 'advanced') {
    const parsed = parsePastedConfig(body.rawConfig);
    const nextToken = parsed.token ?? token;
    if (nextToken === undefined && !hasToken) {
      throw new SettingsError(
        'missing_token',
        'The pasted config has no token and no token is stored.',
      );
    }
    return { config: parsed.config, token: nextToken };
  }

  if (mode !== 'http' && mode !== 'stdio') {
    throw new SettingsError('invalid_mode', 'Unknown call mode.');
  }
  if (token === undefined && !hasToken) {
    throw new SettingsError('missing_token', 'Enter a client token.');
  }

  if (mode === 'http') {
    const config = resolveConfig({
      mode: 'http',
      url: body.url,
      headers: currentConfig.headers,
    });
    return { config, token };
  }
  const config = resolveConfig({
    mode: 'stdio',
    url: body.url,
    command: body.command,
    args: body.args,
    env: currentConfig.env,
  });
  return { config, token };
}
