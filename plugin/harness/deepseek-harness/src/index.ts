/**
 * DeepSeek Harness adapter for computer-history-mcp.
 *
 * The plugin owns no history storage. It contributes a managed MCP server
 * registration through DSH's official MCP manager, an on-demand skill with
 * cross-tool usage guidance, and one settings section for connection setup.
 * Tool discovery, scope filtering, resources, server instructions, calls, and
 * reconnection remain owned by DSH's MCP client stack.
 */

import { readFileSync } from 'node:fs';
import type { IncomingMessage, ServerResponse } from 'node:http';

import type { Context } from '@deepseek-ai/cordis';
import type { CredentialRef } from '@deepseek-ai/dsh-credentials';
import type { SkillRegistration } from '@deepseek-ai/dsh-skill';

// Type-only imports bring in the Context augmentations owned by DSH services.
import type {} from '@deepseek-ai/dsh-config-editor';
import type {} from '@deepseek-ai/dsh-credentials';
import type {} from '@deepseek-ai/dsh-host-webserver';
import type {} from '@deepseek-ai/dsh-mcp-manager';
import type {} from '@deepseek-ai/dsh-skill';

import {
  DEFAULT_CREDENTIAL_REF,
  ROW_ID,
  SERVER_NAME,
  SETTINGS_PATH,
  SettingsError,
  buildMcpServerEntry,
  normalizeSettingsInput,
  persistedConfig,
  resolveConfig,
  salvageConfig,
  samePersistedConfig,
  toPublicConfig,
} from './settings.js';
import type { ConnectionConfig, PublicConfig, SettingsErrorCode } from './settings.js';

export {
  DEFAULT_CREDENTIAL_REF,
  DEFAULT_URL,
  SERVER_NAME,
  SettingsError,
  buildMcpServerEntry,
  normalizeSettingsInput,
  parsePastedConfig,
  persistedConfig,
  resolveConfig,
  salvageConfig,
  samePersistedConfig,
  toPublicConfig,
} from './settings.js';
export type {
  ConnectionConfig,
  ConnectionMode,
  NormalizedSettingsInput,
  ParsedPastedConfig,
  PublicConfig,
  SettingsErrorCode,
  SettingsMode,
} from './settings.js';

export const name = 'computer-history';
export const inject = ['skills', 'mcpManager', 'credentials', 'configEditor', 'webServer'] as const;

export const SKILL_NAME = 'computer-history';
export const SKILL_DESCRIPTION =
  'Use when the user asks about past desktop activity outside this conversation: what they did earlier, where they saw something in another app, or to reconstruct a WeChat/QQ chat from captured computer history (刚才、之前、昨天、另一个窗口、在哪里见过). Not for the current screen.';

const SKILL_CONTENT = readFileSync(new URL('../skills/computer-history.md', import.meta.url), 'utf8');

/** The single model- and user-invocable skill contributed by this bundle. */
export const SKILL: SkillRegistration = Object.freeze({
  name: SKILL_NAME,
  description: SKILL_DESCRIPTION,
  whenToUse:
    'Questions about earlier desktop work, another app or window, or a WeChat/QQ conversation captured by the computer-history MCP server.',
  source: 'runtime',
  invocation: {
    modelInvocable: true,
    userInvocable: true,
  },
  content: SKILL_CONTENT,
});

const MAX_BODY_BYTES = 128 * 1024;
const CREDENTIAL_REF = DEFAULT_CREDENTIAL_REF as CredentialRef;

type ConfigEntry = ReturnType<Context['configEditor']['entries']>[number];

/** Structural shape of the web-server Peer needed for the owner check. */
export interface SettingsPeer {
  readonly principal?: { readonly kind?: string };
}

/** Live connection state exposed to the settings page. */
export interface ConnectionView {
  readonly state: string;
  readonly toolCount?: number;
  readonly message?: string;
  readonly reason?: string;
  readonly attempt?: number;
  readonly maxAttempts?: number;
}

/** Non-secret state returned by the settings GET route. */
export interface SettingsState {
  readonly config: PublicConfig;
  readonly tokenConfigured: boolean;
  readonly connection: ConnectionView;
  readonly configError?: string;
  readonly registrationError?: string;
}

/** Problems that keep the plugin usable for repair while MCP is unavailable. */
export interface SettingsDiagnostics {
  configError?: string;
  registrationError?: string;
  needsConfigRepair?: boolean;
}

type ConnectionStatusLike = {
  readonly state?: unknown;
  readonly lastError?: unknown;
  readonly toolCount?: unknown;
  readonly attempt?: unknown;
  readonly maxAttempts?: unknown;
  readonly reason?: unknown;
};

function sendJson(res: ServerResponse, status: number, payload: unknown): void {
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
  });
  res.end(JSON.stringify(payload));
}

function describeConnection(status: ConnectionStatusLike | undefined): ConnectionView {
  if (!status || typeof status !== 'object') return { state: 'missing' };
  const state = typeof status.state === 'string' ? status.state : 'unknown';
  const message =
    typeof status.lastError === 'string' && status.lastError.length > 0
      ? status.lastError
      : undefined;
  switch (state) {
    case 'connected':
      return {
        state,
        toolCount: typeof status.toolCount === 'number' ? status.toolCount : 0,
      };
    case 'connecting':
    case 'waiting-credentials':
    case 'waiting-authorization':
      return {
        state,
        ...(message === undefined ? {} : { message }),
      };
    case 'reconnecting':
      return {
        state,
        ...(typeof status.attempt === 'number' ? { attempt: status.attempt } : {}),
        ...(typeof status.maxAttempts === 'number'
          ? { maxAttempts: status.maxAttempts }
          : {}),
        ...(message === undefined ? {} : { message }),
      };
    case 'failed':
      return {
        state,
        ...(typeof status.reason === 'string' ? { reason: status.reason } : {}),
        ...(message === undefined ? {} : { message }),
      };
    case 'closed':
    case 'disabled':
      return { state };
    default:
      return { state };
  }
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function settingsErrorStatus(code: SettingsErrorCode): number {
  if (code === 'config_saved_token_failed') return 500;
  if (code === 'credential_unavailable') return 503;
  return 400;
}

function logWarning(ctx: Context, message: string): void {
  try {
    ctx.logger?.warn(message);
  } catch {
    // Diagnostics must never break settings recovery.
  }
}

const settingsQueues = new Map<string, Promise<unknown>>();

/** Serialize settings mutations across handlers that share the same profile patch file. */
function withSettingsQueue<T>(key: string, operation: () => Promise<T>): Promise<T> {
  const previous = settingsQueues.get(key) ?? Promise.resolve();
  const result = previous.catch(() => undefined).then(operation);
  settingsQueues.set(key, result);
  const cleanup = (): void => {
    if (settingsQueues.get(key) === result) settingsQueues.delete(key);
  };
  void result.then(cleanup, cleanup);
  return result;
}

interface LiveConfigState {
  readonly entry: ConfigEntry | undefined;
  readonly config: ConnectionConfig;
  readonly repair: boolean;
  readonly error?: string;
}

/** Read the row currently on disk, which may be newer than this handler's apply-time snapshot. */
function readLiveConfig(
  configEditor: Context['configEditor'],
  entryHint: ConfigEntry | undefined,
  fallback: ConnectionConfig,
  fallbackRepair: boolean,
): LiveConfigState {
  let liveEntry = entryHint;
  try {
    const entries = configEditor.entries();
    if (entryHint !== undefined) {
      liveEntry =
        entries.find((candidate) => candidate === entryHint) ??
        entries.find((candidate) => candidate.options.id === entryHint.options.id) ??
        entryHint;
    } else {
      liveEntry = entries.find((candidate) => candidate.options.id === ROW_ID);
    }
  } catch {
    // Keep the apply-time entry when the loader cannot be inspected.
  }
  if (liveEntry === undefined) {
    return { entry: undefined, config: fallback, repair: fallbackRepair };
  }
  // Loader hooks may have evaluated `!!js` expressions in the raw row config.
  // The fiber keeps the last successfully evaluated config, matching what
  // apply() received; fall back to the raw row when no fiber is available.
  const evaluatedConfig = liveEntry.fiber?.effectiveConfig;
  const rawConfig = evaluatedConfig !== undefined ? evaluatedConfig : liveEntry.options.config;
  if (rawConfig === undefined) {
    return { entry: liveEntry, config: fallback, repair: fallbackRepair };
  }
  try {
    return { entry: liveEntry, config: resolveConfig(rawConfig), repair: false };
  } catch (error) {
    return {
      entry: liveEntry,
      config: salvageConfig(rawConfig),
      repair: true,
      error: errorMessage(error),
    };
  }
}

async function restorePreviousConfig(
  configEditor: Context['configEditor'],
  entryId: string,
  previous: Record<string, unknown>,
  logger: Context['logger'] | undefined,
): Promise<boolean> {
  try {
    const entry = configEditor.entries().find((candidate) => candidate.options.id === entryId);
    if (entry === undefined) {
      throw new Error('The computer-history configuration entry is no longer available.');
    }
    await configEditor.edit(entry, () => structuredClone(previous));
    return true;
  } catch (error) {
    try {
      logger?.warn(
        'computer-history: could not restore the previous config after a credential write failed: ' +
          errorMessage(error),
      );
    } catch {
      // The rollback is best effort; the caller reports the partial outcome.
    }
    return false;
  }
}

interface SettingsServices {
  readonly credentials: Context['credentials'];
  readonly mcpManager: Context['mcpManager'] | undefined;
}

async function readSettingsStateFor(
  services: SettingsServices,
  currentConfig: ConnectionConfig,
  diagnostics?: SettingsDiagnostics,
): Promise<SettingsState> {
  let tokenConfigured = false;
  try {
    const tokenInfo = await services.credentials.describe(CREDENTIAL_REF);
    tokenConfigured = Boolean(tokenInfo.configured);
  } catch {
    tokenConfigured = false;
  }
  let status: ConnectionStatusLike | undefined;
  if (diagnostics?.configError !== undefined || diagnostics?.registrationError !== undefined) {
    status = {
      state: 'failed',
      reason:
        diagnostics.configError !== undefined ? 'invalid-config' : 'registration-failed',
      lastError: diagnostics.configError ?? diagnostics.registrationError,
    };
  } else {
    try {
      status = services.mcpManager?.list().find((entry) => entry.name === SERVER_NAME)?.status;
    } catch {
      status = undefined;
    }
  }
  return {
    config: toPublicConfig(currentConfig),
    tokenConfigured,
    connection: describeConnection(status),
    ...(diagnostics?.configError !== undefined ? { configError: diagnostics.configError } : {}),
    ...(diagnostics?.registrationError !== undefined
      ? { registrationError: diagnostics.registrationError }
      : {}),
  };
}

/** Read the non-secret state shown by the settings page. */
export async function readSettingsState(
  ctx: Context,
  currentConfig: ConnectionConfig,
  diagnostics?: SettingsDiagnostics,
): Promise<SettingsState> {
  return readSettingsStateFor(
    { credentials: ctx.credentials, mcpManager: ctx.mcpManager },
    currentConfig,
    diagnostics,
  );
}

async function readJsonBody(req: IncomingMessage): Promise<unknown> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of req) {
    const buffer: Buffer = Buffer.isBuffer(chunk)
      ? chunk
      : Buffer.from(chunk as string | Uint8Array);
    size += buffer.length;
    if (size > MAX_BODY_BYTES) {
      throw new SettingsError('invalid_body', 'The settings request body is too large.');
    }
    chunks.push(buffer);
  }
  const text = Buffer.concat(chunks).toString('utf8');
  try {
    return JSON.parse(text) as unknown;
  } catch {
    throw new SettingsError('invalid_body', 'The settings request body is not valid JSON.');
  }
}

/**
 * Build the owner-only settings route handler. The default WebServer auth
 * admits a live Peer; the handler additionally restricts access to the local
 * owner.
 */
export function createSettingsHandler(
  ctx: Context,
  currentConfig: ConnectionConfig,
  entry: ConfigEntry | undefined,
  diagnostics?: SettingsDiagnostics,
): (req: IncomingMessage, res: ServerResponse, peer?: SettingsPeer) => Promise<void> {
  // Capture the services before a config edit can reload this plugin. The
  // services outlive the handler, while the plugin's own fiber does not.
  const configEditor = ctx.configEditor;
  const credentials = ctx.credentials;
  const logger = ctx.logger;
  const mcpManager = ctx.mcpManager;
  const profileDocument = (configEditor as { readonly documentPath?: unknown }).documentPath;
  const queueKey =
    typeof profileDocument === 'string' && profileDocument.length > 0
      ? profileDocument
      : ROW_ID;

  return async function settingsHandler(
    req: IncomingMessage,
    res: ServerResponse,
    peer?: SettingsPeer,
  ): Promise<void> {
    if (peer?.principal?.kind !== 'owner') {
      sendJson(res, 403, {
        ok: false,
        code: 'forbidden',
        message: 'Only the owner of this DSH Host can change computer-history settings.',
      });
      return;
    }
    try {
      if (req.method === 'GET') {
        const live = readLiveConfig(
          configEditor,
          entry,
          currentConfig,
          diagnostics?.needsConfigRepair === true,
        );
        const liveDiagnostics: SettingsDiagnostics = {};
        if (live.error !== undefined) {
          liveDiagnostics.configError = live.error;
        } else if (live.entry === undefined && diagnostics?.configError !== undefined) {
          liveDiagnostics.configError = diagnostics.configError;
        }
        if (live.error === undefined && diagnostics?.registrationError !== undefined) {
          liveDiagnostics.registrationError = diagnostics.registrationError;
        }
        sendJson(res, 200, {
          ok: true,
          ...(await readSettingsStateFor(
            { credentials, mcpManager },
            live.config,
            liveDiagnostics,
          )),
        });
        return;
      }
      if (req.method !== 'POST') {
        res.setHeader('Allow', 'GET, POST');
        sendJson(res, 405, {
          ok: false,
          code: 'method_not_allowed',
          message: 'Use GET or POST for computer-history settings.',
        });
        return;
      }

      const body = await readJsonBody(req);
      const result = await withSettingsQueue(queueKey, async () => {
        let tokenInfo;
        try {
          tokenInfo = await credentials.describe(CREDENTIAL_REF);
        } catch {
          throw new SettingsError(
            'credential_unavailable',
            'Could not read the DSH credential store; no settings were changed.',
          );
        }
        const hasToken = Boolean(tokenInfo.configured);
        const tokenWritable = tokenInfo.writable;
        const live = readLiveConfig(
          configEditor,
          entry,
          currentConfig,
          diagnostics?.needsConfigRepair === true,
        );
        const { config: nextConfig, token } = normalizeSettingsInput(
          body,
          live.config,
          hasToken,
        );
        const repair = live.repair;
        const configChanged =
          repair || !samePersistedConfig(live.config, nextConfig);
        if (configChanged && live.entry === undefined) {
          throw new SettingsError(
            'config_not_editable',
            'This plugin config row cannot be edited in the active profile; nothing was changed.',
          );
        }
        if (token !== undefined && !tokenWritable) {
          throw new SettingsError(
            'credential_not_writable',
            'The DSH credential store is not writable; nothing was changed.',
          );
        }

        let previousConfig: Record<string, unknown> | undefined;
        let editedEntryId: string | undefined;
        if (configChanged) {
          const activeEntry = live.entry;
          if (activeEntry === undefined) {
            throw new SettingsError(
              'config_not_editable',
              'This plugin config row cannot be edited in the active profile; nothing was changed.',
            );
          }
          editedEntryId = activeEntry.options.id;
          await configEditor.edit(activeEntry, (current) => {
            previousConfig = current;
            return persistedConfig(nextConfig);
          });
        }
        if (token !== undefined) {
          try {
            await credentials.set(CREDENTIAL_REF, token);
          } catch (error) {
            let restored = false;
            if (
              configChanged &&
              !repair &&
              previousConfig !== undefined &&
              editedEntryId !== undefined
            ) {
              restored = await restorePreviousConfig(
                configEditor,
                editedEntryId,
                previousConfig,
                logger,
              );
            }
            if (configChanged && !restored) {
              throw new SettingsError(
                'config_saved_token_failed',
                'The configuration changed, but the new token could not be stored. Check the settings and try again.',
              );
            }
            throw error;
          }
        }
        return { nextConfig, token, hasToken, configChanged };
      });
      sendJson(res, 200, {
        ok: true,
        config: toPublicConfig(result.nextConfig),
        tokenConfigured: result.hasToken || result.token !== undefined,
        tokenSaved: result.token !== undefined,
        configChanged: result.configChanged,
      });
    } catch (error) {
      if (error instanceof SettingsError) {
        sendJson(res, settingsErrorStatus(error.code), {
          ok: false,
          code: error.code,
          message: error.message,
        });
        return;
      }
      try {
        logger.warn(
          'computer-history: settings save failed: ' + errorMessage(error),
        );
      } catch {
        // Logging must never turn a recoverable failure into an unhandled one.
      }
      sendJson(res, 500, {
        ok: false,
        code: 'save_failed',
        message: 'Could not save the computer-history connection settings.',
      });
    }
  };
}

/**
 * Register the managed MCP server, the computer-history skill, and the settings
 * route for this plugin's lifetime. DSH's MCP client discovers the
 * scope-filtered tool list, so pause/reload and the other tools appear exactly
 * when the client token grants their scopes.
 */
export function apply(ctx: Context, config?: unknown): void {
  const diagnostics: SettingsDiagnostics = {};
  let resolved: ConnectionConfig;
  try {
    resolved = resolveConfig(config);
  } catch (error) {
    diagnostics.configError = errorMessage(error);
    diagnostics.needsConfigRepair = true;
    resolved = salvageConfig(config);
    logWarning(
      ctx,
      'computer-history: stored configuration is invalid; keeping settings available for repair: ' +
        diagnostics.configError,
    );
  }
  // The Loader adds `entry` to its Fiber at runtime; the public Cordis type
  // does not include that augmentation without the loader package's types.
  const fiberEntry = (ctx.fiber as unknown as { readonly entry?: ConfigEntry } | undefined)?.entry;
  const entry =
    fiberEntry ??
    ctx.configEditor.entries().find((candidate) => candidate.options.id === ROW_ID);

  // Register the settings route first so a bad persisted config or an MCP
  // registration failure still leaves the owner a way to repair the row.
  ctx.effect(
    () =>
      ctx.webServer.register({
        kind: 'exact',
        path: SETTINGS_PATH,
        handler: createSettingsHandler(ctx, resolved, entry, diagnostics),
      }),
    'computer-history: settings route',
  );

  ctx.effect(
    () => ctx.skills.register(SKILL),
    'computer-history: register computer-history skill',
  );

  if (diagnostics.configError === undefined) {
    ctx.effect(
      () => {
        try {
          return ctx.mcpManager.register(SERVER_NAME, buildMcpServerEntry(resolved));
        } catch (error) {
          diagnostics.registrationError = errorMessage(error);
          logWarning(
            ctx,
            'computer-history: MCP server registration failed; keeping settings available: ' +
              diagnostics.registrationError,
          );
          return () => {};
        }
      },
      'computer-history: register computer-history MCP server',
    );
  }
}
