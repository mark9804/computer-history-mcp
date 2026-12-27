import { constants, lstatSync, readFileSync } from 'node:fs';
import { lstat, open as openFile } from 'node:fs/promises';
import { hostname } from 'node:os';
import { isAbsolute, join, resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath } from 'node:url';
import type {
  CaptureStartOptions,
  HistoryChatStreamRequest,
  HistoryChatStreamResult,
  HistoryForgetRequest,
  HistoryForgetResult,
  HistoryLayoutRequest,
  HistoryLayoutResult,
  HistoryQuery,
  HistoryQueryResult,
  HistoryReadResult,
  HistorySearchExecutionOptions,
  HistoryServiceContract,
  NormalizedCaptureStartOptions,
  OpenSourceRequest,
  OpenSourceResult,
  PermissionStatus,
  ServiceStatus,
  StorageInitProgress,
  SystemLifecycleEvent,
} from '../../shared/api-types.ts';
import {
  BUILT_IN_ADAPTERS,
  MANDATORY_EXCLUDED_APPLICATION_IDS,
  validateCaptureStartOptions,
} from '../../shared/app-policy.ts';
import type { CapturePolicy, Observation } from '../../shared/protocol/generated.ts';
import { KEY_ERROR_CODES, KeyProviderError, safeKeyDiagnostic } from '../../storage/errors.ts';
import type { KeyDiagnostic } from '../../storage/errors.ts';
import { createPlatformKeyProvider } from '../../storage/key-provider.ts';
import type { KeyProvider } from '../../storage/key-provider.ts';
import { assertExistingSafeDirectory, assertSafeFileStat, defaultDataRoot } from '../../storage/platform-paths.ts';
import { HISTORY_MAX_BYTES, HISTORY_RETENTION_MS, SegmentStore } from '../../storage/segment-store.ts';
import { acquireStorageLock } from '../../storage/storage-lock.ts';
import { CollectorDebugLog } from '../collectors/debug-log.ts';
import { EvidenceCorrelator } from '../collectors/evidence-correlator.ts';
import { spawnLocal } from '../collectors/local-process.ts';
import type { SpawnManaged } from '../collectors/process.ts';
import { CollectorSupervisor, NATIVE_REASONS } from '../collectors/supervisor.ts';
import { verifyNativeBinary } from './binaries.ts';
import { markCaptureStateStoppedIfRunning, readCaptureState, writeCaptureState } from './capture-state.ts';
import { createPermissionActions, PermissionActionError, toPermissionStatus } from './permissions.ts';
import type { PermissionAction } from './permissions.ts';
import { createSourceNavigation } from './source-navigation.ts';

export type { HistoryQuery } from '../../shared/api-types.ts';

export class HistoryOperationError extends Error {
  readonly code: string;
  readonly diagnostic: KeyDiagnostic | undefined;

  constructor(code: string, diagnostic?: KeyDiagnostic) {
    super(code);
    this.name = 'HistoryOperationError';
    this.code = code;
    this.diagnostic = safeKeyDiagnostic(diagnostic);
  }
}

export interface HistoryServiceOptions {
  root?: string;
  dataRoot?: string;
  helperPath?: string;
  collectorPath?: string;
  keyHelperPath?: string;
  keyStorePath?: string;
  deviceId?: string;
  debugTrace?: boolean;
  keyProvider?: KeyProvider;
  spawn?: SpawnManaged;
  platform?: NodeJS.Platform;
  retentionMs?: number;
  maxBytes?: number;
  maxSegmentBytes?: number;
  onLifecycleEvent?: (event: SystemLifecycleEvent) => void;
}

const DEVICE_ID_FILENAME = 'device.id';
const DEVICE_ID_PATTERN = /^[A-Za-z0-9._-]{1,96}$/;

function defaultDeviceId(): string {
  const cleaned = hostname()
    .replace(/[^A-Za-z0-9._-]/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 64);
  return cleaned.length > 0 ? cleaned : 'local-device';
}

function readPersistedDeviceId(dataRoot: string): string | null {
  const filePath = join(dataRoot, DEVICE_ID_FILENAME);
  try {
    const stat = lstatSync(filePath);
    if (!stat.isFile() || stat.isSymbolicLink() || stat.size === 0 || stat.size > 128) {
      return null;
    }
    const raw = readFileSync(filePath, 'utf8').trim();
    return DEVICE_ID_PATTERN.test(raw) ? raw : null;
  } catch {
    return null;
  }
}

async function persistDeviceIdIfMissing(dataRoot: string, deviceId: string, platform: NodeJS.Platform): Promise<void> {
  const filePath = join(dataRoot, DEVICE_ID_FILENAME);
  const flags =
    constants.O_CREAT |
    constants.O_EXCL |
    constants.O_WRONLY |
    (typeof constants.O_NOFOLLOW === 'number' ? constants.O_NOFOLLOW : 0);
  try {
    const handle = await openFile(filePath, flags, platform === 'win32' ? undefined : 0o600);
    try {
      await handle.writeFile(`${deviceId}\n`, 'utf8');
      await handle.datasync();
    } finally {
      await handle.close();
    }
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'EEXIST') {
      return;
    }
  }
}

export const SAFE_REASONS: ReadonlySet<string> = new Set<string>([
  ...NATIVE_REASONS,
  'content-capability-unavailable',
  'input-activity-policy-invalid',
  'input-activity-identity-changed',
  'text-range-policy-invalid',
  'sample-interval-invalid',
  'text-visible-range-unavailable',
  'invalid-capture-options',
  'invalid-allowed-application-ids',
  'invalid-excluded-application-ids',
  'invalid-input',
  'invalid-cursor',
  'cursor-expired',
  'invalid-layout-query',
  'invalid-layout-position',
  'layout-budget-too-small',
  'invalid-chat-stream-query',
  'snapshot-ambiguous',
  'navigation-cancelled',
  ...KEY_ERROR_CODES,
  'already-owned',
  'native-lock-unavailable',
  'unsafe-path',
  'unsafe-permissions',
  'authentication-failed',
  'invalid-store',
  'budget-exceeded',
  'io-failure',
  'stale-generation',
  'configuration-invalid',
  'unsupported-platform',
  'native-path-must-be-absolute',
  'unsafe-native-file',
  'unsafe-native-manifest',
  'native-manifest-mismatch',
  'native-manifest-entry-missing',
  'native-hash-mismatch',
  'application-allowlist-invalid',
  'text-budget-invalid',
  'start-cancelled',
  'user-resume-required',
  'already-running',
  'collector-not-running',
  'collector-not-paused',
  'stop-failed',
  'pause-failed',
  'permission-action-busy',
  'permission-action-cancelled',
  'permission-action-timeout',
  'permission-helper-unavailable',
  'permission-helper-exit-failed',
  'permission-helper-exit-unconfirmed',
  'permission-response-invalid',
  'helper-exit-unconfirmed',
]);

function safeReason(error: unknown): string {
  const code =
    error && typeof error === 'object' && 'code' in error
      ? error.code
      : error instanceof Error
        ? error.message
        : undefined;
  return typeof code === 'string' && SAFE_REASONS.has(code) ? code : 'operation-failed';
}

function toWireCapturePolicy(scope: NormalizedCaptureStartOptions): CapturePolicy {
  return {
    enabled: true,
    applicationScope: scope.applicationScope,
    allowedApplicationIds: [...scope.allowedApplicationIds],
    excludedApplicationIds: [...scope.excludedApplicationIds],
    allowBrowserContent: scope.allowBrowserContent,
    fieldSecurity: scope.fieldSecurity,
    axCompatibility: scope.axCompatibility,
    textMarkers: scope.textMarkers,
    captureScope: scope.captureScope,
    maxTreeNodes: scope.maxTreeNodes,
    inputText: scope.inputText,
    selectionCapture: scope.selectionCapture,
    inputActivity: scope.inputActivity,
    menuActions: scope.menuActions,
    textRange: scope.textRange,
    maxTextCodeUnits: scope.maxTextCodeUnits,
    sampleIntervalMs: scope.sampleIntervalMs,
    visualFallbackApplicationIds: [...scope.visualFallbackApplicationIds],
    visualOcrLanguages: [...scope.visualOcrLanguages],
    maxPending: 16,
    debounceMs: 150,
    maxWaitMs: 1000,
    readTimeoutMs: 1500,
  };
}

export function createHistoryService(options: HistoryServiceOptions = {}): HistoryServiceContract {
  const platform = options.platform ?? process.platform;
  const dataRoot = options.dataRoot ?? options.root ?? defaultDataRoot(platform);
  const exeSuffix = platform === 'win32' ? '.exe' : '';
  const defaultCollectorPath = fileURLToPath(
    new URL(`../../../native-bin/computer-history-collector${exeSuffix}`, import.meta.url),
  );
  const defaultKeyHelperPath = fileURLToPath(
    new URL(`../../../native-bin/computer-history-key-store${exeSuffix}`, import.meta.url),
  );
  const helperPath = options.helperPath ?? options.collectorPath ?? defaultCollectorPath;
  const explicitKeyHelperPath = options.keyHelperPath ?? options.keyStorePath;
  const keyHelperPath = explicitKeyHelperPath ?? defaultKeyHelperPath;
  const deviceId = options.deviceId ?? readPersistedDeviceId(dataRoot) ?? defaultDeviceId();
  const debugTrace = options.debugTrace === true;
  const spawn = options.spawn ?? spawnLocal;
  const retentionMs = options.retentionMs ?? HISTORY_RETENTION_MS;
  const maxBytes = options.maxBytes ?? HISTORY_MAX_BYTES;

  if (!isAbsolute(dataRoot) || !DEVICE_ID_PATTERN.test(deviceId)) {
    throw new Error('configuration-invalid');
  }

  const usesCustomKeyProvider = options.keyProvider !== undefined;
  const isDefaultKeyHelperPath =
    explicitKeyHelperPath === undefined ||
    (isAbsolute(explicitKeyHelperPath) &&
      (platform === 'win32'
        ? resolve(explicitKeyHelperPath).toLowerCase() === resolve(defaultKeyHelperPath).toLowerCase()
        : resolve(explicitKeyHelperPath) === resolve(defaultKeyHelperPath)));

  let useNativeWindowsKeyHelper = false;
  if (!usesCustomKeyProvider && platform === 'win32') {
    if (!isDefaultKeyHelperPath) {
      useNativeWindowsKeyHelper = true;
    } else {
      try {
        lstatSync(keyHelperPath);
        useNativeWindowsKeyHelper = true;
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== 'ENOENT') {
          useNativeWindowsKeyHelper = true;
        }
      }
    }
  }

  const keyProvider: KeyProvider =
    options.keyProvider ??
    createPlatformKeyProvider({
      platform,
      dataRoot,
      ...(platform !== 'win32' || useNativeWindowsKeyHelper ? { keyHelperPath } : {}),
      deviceId,
      spawn,
    });

  const permissions = createPermissionActions({ executable: helperPath, spawn, platform });
  const navigator = createSourceNavigation({ executable: helperPath, spawn });
  const correlator = new EvidenceCorrelator();
  const debugLogDir = join(dataRoot, 'debug-log');
  // High-frequency IPC trace ring (8 MiB) separated from durable low-frequency lifecycle/recovery log (1 MiB).
  const debugLog = new CollectorDebugLog(debugLogDir, debugTrace, {
    filePrefix: 'trace',
    maxFiles: 8,
    maxFileBytes: 1_048_576,
  });
  const lifecycleLog = new CollectorDebugLog(debugLogDir, debugTrace, {
    filePrefix: 'lifecycle',
    maxFiles: 4,
    maxFileBytes: 262_144,
  });
  let lifecycleListener: ((event: SystemLifecycleEvent) => void) | undefined = options.onLifecycleEvent;
  let lifecycleListenerEverAttached = options.onLifecycleEvent !== undefined;
  const earlyLifecycleEvents: SystemLifecycleEvent[] = [];
  const MAX_EARLY_LIFECYCLE_EVENTS = 32;

  const emitLifecycle = (
    event: string,
    detail?: Record<string, string | number | boolean | null>,
    timeMs = Date.now(),
  ) => {
    const entry: SystemLifecycleEvent = {
      timeMs,
      event,
      ...(detail ? { detail: { ...detail } } : {}),
    };
    if (lifecycleListener) {
      try {
        lifecycleListener(entry);
      } catch {
        // Best-effort observer isolation.
      }
      return;
    }
    if (lifecycleListenerEverAttached || closed) {
      return;
    }
    if (earlyLifecycleEvents.length >= MAX_EARLY_LIFECYCLE_EVENTS) {
      earlyLifecycleEvents.shift();
    }
    earlyLifecycleEvents.push(entry);
  };

  const logLifecycle = (event: string, detail?: Record<string, string | number | boolean | null>) => {
    const timeMs = Date.now();
    emitLifecycle(event, detail, timeMs);
    if (!debugTrace) return;
    lifecycleLog.append({
      timeMs,
      event,
      ...(detail ? { detail } : {}),
    });
  };

  let store: SegmentStore | undefined;
  let storageInitProgress: StorageInitProgress | null = null;
  let collector: CollectorSupervisor | undefined;
  let activeScope: NormalizedCaptureStartOptions | null = null;
  let closed = false;
  let reason = '';
  let operations: Promise<void> = Promise.resolve();
  let sourceGeneration = 0;
  let controlEpoch = 0;
  let navigationEpoch = 0;
  let navigationPending = false;
  let retentionTimer: ReturnType<typeof setInterval> | undefined;
  let pruning = false;

  const exclusive = <T>(task: () => Promise<T>): Promise<T> => {
    const next = operations.then(async () => {
      if (closed) throw new Error('service-closed');
      try {
        return await task();
      } catch (error) {
        if (error instanceof PermissionActionError) {
          reason = safeReason(error);
          throw new HistoryOperationError(reason);
        }
        reason = safeReason(error);
        const diag = error instanceof KeyProviderError ? error.diagnostic : undefined;
        throw new HistoryOperationError(reason, diag);
      }
    });
    operations = next.then(
      () => undefined,
      () => undefined,
    );
    return next;
  };

  async function verifyKeyHelperIfNeeded(): Promise<void> {
    if (!usesCustomKeyProvider && (platform === 'darwin' || (platform === 'win32' && useNativeWindowsKeyHelper))) {
      await verifyNativeBinary(keyHelperPath, 'computer-history-key-store');
    }
  }

  async function persistCaptureStateBestEffort(
    desiredState: 'running' | 'stopped',
    scope: NormalizedCaptureStartOptions | null,
  ): Promise<void> {
    // Only persist while SegmentStore holds store.lock on a validated dataRoot.
    if (!store) return;
    try {
      await writeCaptureState(dataRoot, { desiredState, scope }, { platform });
    } catch {
      logLifecycle('capture-state-write-failed', { desiredState });
    }
  }

  async function markExistingStoppedWithoutOpenStore(): Promise<void> {
    // When stop() runs before openStore() succeeded (e.g. startup auto-resume cancelled or keychain-ui-required),
    // update capture-state.json ONLY under an ephemeral store.lock on an already-initialized safe dataRoot.
    try {
      const safeRoot = await assertExistingSafeDirectory(dataRoot, platform);
      const lockPath = join(safeRoot, 'store.lock');
      assertSafeFileStat(await lstat(lockPath), platform);
      const lock = await acquireStorageLock(lockPath, { platform });
      try {
        await markCaptureStateStoppedIfRunning(safeRoot, activeScope, { platform });
      } finally {
        await lock.release();
      }
    } catch {
      // Never create directories/locks or race a live daemon owner.
    }
  }

  async function openStore(assertActive: () => void = () => {}): Promise<SegmentStore> {
    assertActive();
    if (store) return store;
    const ownsProgress = storageInitProgress === null;
    if (ownsProgress) {
      storageInitProgress = {
        phase: 'key',
        segmentsLoaded: 0,
        segmentsTotal: 0,
        bytesLoaded: 0,
        bytesTotal: 0,
      };
    }
    try {
      await verifyKeyHelperIfNeeded();
      assertActive();
      const openStartedMs = performance.now();
      let opened: SegmentStore;
      try {
        opened = await SegmentStore.open({
          root: dataRoot,
          keyProvider,
          retentionMs,
          maxBytes,
          ...(options.maxSegmentBytes !== undefined ? { maxSegmentBytes: options.maxSegmentBytes } : {}),
          platform,
          onProgress: (progress) => {
            storageInitProgress = { ...progress };
          },
        });
      } catch (error) {
        const failureReason = safeReason(error);
        // Record open failures only under an ephemeral store.lock on an already-initialized safe dataRoot
        // so failed probes never create directories, follow symlinks, race a live daemon, or leak open FDs.
        if (debugTrace) {
          try {
            const safeRoot = await assertExistingSafeDirectory(dataRoot, platform);
            const lockPath = join(safeRoot, 'store.lock');
            assertSafeFileStat(await lstat(lockPath), platform);
            const failureLock = await acquireStorageLock(lockPath, { platform });
            try {
              const failureLog = new CollectorDebugLog(join(safeRoot, 'debug-log'), true, {
                filePrefix: 'lifecycle',
                maxFiles: 4,
                maxFileBytes: 262_144,
              });
              try {
                await failureLog.prepare();
                failureLog.append({
                  timeMs: Date.now(),
                  event: 'storage-open-failed',
                  detail: { reason: failureReason },
                });
              } finally {
                await failureLog.close();
              }
            } finally {
              await failureLock.release();
            }
          } catch {
            // Best-effort diagnostic only; preserve original open error.
          }
        }
        throw error;
      }
      await persistDeviceIdIfMissing(dataRoot, deviceId, platform);
      const openMs = Math.round(performance.now() - openStartedMs);
      const summary = opened.status();
      const recovery = opened.lastRecovery;
      if (debugTrace) {
        await lifecycleLog.prepare();
        if (recovery) {
          logLifecycle('storage-tail-healed', {
            segmentSeq: recovery.segmentSeq,
            action: recovery.action,
            originalBytes: recovery.originalBytes,
            healedBytes: recovery.healedBytes,
            droppedBytes: recovery.droppedBytes,
            recoveredAtMs: recovery.recoveredAtMs,
          });
        }
        logLifecycle('storage-opened', {
          segments: summary.segments,
          records: summary.records,
          bytes: summary.bytes,
          openMs,
          healed: recovery !== null,
        });
        await lifecycleLog.flush();
      }
      store = opened;
      if (activeScope === null) {
        const persisted = await readCaptureState(dataRoot, { platform });
        if (persisted?.scope && activeScope === null) {
          activeScope = structuredClone(persisted.scope);
        }
      }
      if (!closed && !retentionTimer) {
        retentionTimer = setInterval(() => {
          if (!store || closed || pruning) return;
          pruning = true;
          void store
            .pruneExpired()
            .catch(() => {
              reason = 'retention-failed';
              logLifecycle('retention-failed', { reason: 'retention-failed' });
              void lifecycleLog.flush();
              sourceGeneration++;
              controlEpoch++;
              correlator.clear();
              void collector?.stop().catch(() => {
                reason = 'helper-exit-unconfirmed';
              });
            })
            .finally(() => {
              pruning = false;
            });
        }, 60_000);
        retentionTimer.unref();
      }
      return store;
    } finally {
      if (ownsProgress) {
        storageInitProgress = null;
      }
    }
  }

  function snapshotStatus(): ServiceStatus {
    const collectorState = collector?.status() ?? null;
    const lifecycleState = closed
      ? 'stopped'
      : collectorState?.state ?? (store ? 'stopped' : 'not-initialized');

    return {
      state: lifecycleState,
      reason: collectorState?.reason || reason || '',
      platform,
      deviceId,
      dataRoot,
      activeScope: activeScope ? structuredClone(activeScope) : null,
      mandatoryExcludedApplicationIds: [...MANDATORY_EXCLUDED_APPLICATION_IDS],
      storage: store?.status() ?? null,
      ...(!closed && storageInitProgress ? { storageInitProgress: { ...storageInitProgress } } : {}),
      collector: collectorState,
      adapters: BUILT_IN_ADAPTERS.map((adapter) => ({
        ...adapter,
        bundleIds: [...adapter.bundleIds],
      })),
    };
  }

  async function runPermissionAction(action: PermissionAction): Promise<PermissionStatus> {
    if (platform === 'darwin') {
      const report = await permissions.perform(action);
      return toPermissionStatus(report, platform);
    }
    if (platform === 'win32') {
      if (action === 'check') {
        const report = await permissions.perform('check');
        return toPermissionStatus(report, platform);
      }
      return {
        platform,
        accessibility: 'not-applicable',
        inputMonitoring: 'not-applicable',
        screenRecording: 'not-applicable',
        desktopStatus: 'unknown',
        desktopReason: 'lock-state-unavailable',
        promptRequested: false,
        settingsOpened: false,
        checkedAtMs: Date.now(),
      };
    }
    return {
      platform,
      accessibility: 'not-applicable',
      inputMonitoring: 'not-applicable',
      screenRecording: 'not-applicable',
      desktopStatus: 'unlocked',
      desktopReason: 'ready',
      promptRequested: false,
      settingsOpened: false,
      checkedAtMs: Date.now(),
    };
  }

  async function startInternal(
    normalized: NormalizedCaptureStartOptions,
    expectedEpoch: number,
  ): Promise<ServiceStatus> {
    const assertCurrent = () => {
      if (closed || expectedEpoch !== controlEpoch) {
        throw new Error('start-cancelled');
      }
    };

    assertCurrent();
    if (collector && collector.status().state !== 'stopped' && collector.status().state !== 'failed') {
      throw new Error('already-running');
    }
    if (collector) {
      const stopped = await collector.stop();
      if (stopped.reason === 'helper-exit-unconfirmed') {
        throw new Error(stopped.reason);
      }
    }

    assertCurrent();
    const persistence = await openStore(assertCurrent);
    assertCurrent();
    const binary = await verifyNativeBinary(helperPath, 'computer-history-collector');
    assertCurrent();

    if (debugTrace) {
      await debugLog.prepare();
      await lifecycleLog.prepare();
      assertCurrent();
    }

    correlator.clear();
    const activeGeneration = ++sourceGeneration;
    const storageGeneration = persistence.generation;
    let starting = true;

    activeScope = structuredClone(normalized);
    const wirePolicy = toWireCapturePolicy(normalized);

    collector = new CollectorSupervisor({
      helperPath: binary.path,
      cwd: dataRoot,
      deviceId,
      spawn,
      debugTrace,
      ...(debugTrace ? { debugLog, lifecycleLog } : {}),
      onLifecycleEvent: (ev) => {
        emitLifecycle(ev.event, ev.detail, ev.timeMs);
      },
      onObservation: async (observation: Observation, isCurrent) => {
        const stillAllowed = () => {
          if (closed || activeGeneration !== sourceGeneration || !isCurrent()) return false;
          try {
            if (starting) assertCurrent();
            return true;
          } catch {
            return false;
          }
        };
        if (!stillAllowed()) return;
        try {
          const related = correlator.preview(observation);
          await persistence.append(related, {
            generation: storageGeneration,
            isCurrent: stillAllowed,
          });
          if (stillAllowed()) {
            correlator.commit(related);
          }
        } catch (error) {
          if (error && typeof error === 'object' && 'code' in error && error.code === 'stale-generation') {
            return;
          }
          throw new Error('history-write-failed');
        }
      },
    });

    try {
      await collector.start(wirePolicy);
      try {
        assertCurrent();
      } catch (error) {
        if (sourceGeneration === activeGeneration) sourceGeneration++;
        await collector.stop();
        throw error;
      }
      starting = false;
      reason = '';
      await persistCaptureStateBestEffort('running', normalized);
      return snapshotStatus();
    } catch (error) {
      reason =
        collector.status().reason ||
        (error instanceof Error && error.message === 'start-cancelled' ? 'start-cancelled' : 'start-failed');
      throw new Error(reason);
    }
  }

  const service: HistoryServiceContract = {
    status: async () => snapshotStatus(),

    setLifecycleListener: (listener) => {
      lifecycleListener = listener;
      if (listener) {
        lifecycleListenerEverAttached = true;
      }
      if (listener && earlyLifecycleEvents.length > 0) {
        const pending = earlyLifecycleEvents.splice(0, earlyLifecycleEvents.length);
        for (const ev of pending) {
          try {
            listener(ev);
          } catch {
            // Best-effort observer isolation.
          }
        }
      }
    },

    initializeKey: () =>
      exclusive(async () => {
        storageInitProgress = {
          phase: 'key',
          segmentsLoaded: 0,
          segmentsTotal: 0,
          bytesLoaded: 0,
          bytesTotal: 0,
        };
        try {
          await verifyKeyHelperIfNeeded();
          const key = await keyProvider.getOrCreateKey();
          key.fill(0);
          await openStore();
          reason = '';
        } finally {
          storageInitProgress = null;
        }
        return snapshotStatus();
      }),

    authorizeKey: () =>
      exclusive(async () => {
        storageInitProgress = {
          phase: 'key',
          segmentsLoaded: 0,
          segmentsTotal: 0,
          bytesLoaded: 0,
          bytesTotal: 0,
        };
        try {
          await verifyKeyHelperIfNeeded();
          await keyProvider.authorizeKeyAccess?.();
          const key = await keyProvider.getOrCreateKey();
          key.fill(0);
          await openStore();
          reason = '';
        } finally {
          storageInitProgress = null;
        }
        return snapshotStatus();
      }),

    openExistingStoreIfPresent: () =>
      exclusive(async () => {
        if (store) return snapshotStatus();
        try {
          await lstat(dataRoot);
        } catch (error) {
          if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
            return snapshotStatus();
          }
          throw error;
        }
        try {
          const safeRoot = await assertExistingSafeDirectory(dataRoot, platform);
          const metaStat = await lstat(join(safeRoot, 'store.meta'));
          assertSafeFileStat(metaStat, platform);
        } catch (error) {
          if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
            return snapshotStatus();
          }
          throw error;
        }
        await openStore();
        reason = '';
        return snapshotStatus();
      }),

    checkPermissions: () => exclusive(() => runPermissionAction('check')),
    requestAccessibility: () => exclusive(() => runPermissionAction('request-accessibility')),
    openAccessibilitySettings: () => exclusive(() => runPermissionAction('open-accessibility-settings')),
    requestInputMonitoring: () => exclusive(() => runPermissionAction('request-input-monitoring')),
    openInputMonitoringSettings: () => exclusive(() => runPermissionAction('open-input-monitoring-settings')),
    requestScreenRecording: () => exclusive(() => runPermissionAction('request-screen-recording')),
    openScreenRecordingSettings: () => exclusive(() => runPermissionAction('open-screen-recording-settings')),

    start: (input: CaptureStartOptions) => {
      const epoch = controlEpoch;
      return exclusive(async () => {
        const normalized = validateCaptureStartOptions(input, platform);
        return startInternal(normalized, epoch);
      });
    },

    pause: () => {
      const running = collector;
      sourceGeneration++;
      controlEpoch++;
      navigationEpoch++;
      navigator.cancel();
      correlator.clear();
      const pausing = running?.pause().then(
        () => true,
        () => false,
      );
      return exclusive(async () => {
        if (!pausing) throw new Error('collector-not-running');
        if (!(await pausing)) throw new Error('pause-failed');
        await store?.barrier();
        await persistCaptureStateBestEffort('stopped', activeScope);
        await debugLog.flush();
        await lifecycleLog.flush();
        reason = '';
        return snapshotStatus();
      });
    },

    resume: () => {
      const epoch = controlEpoch;
      return exclusive(async () => {
        if (!collector || collector.status().state !== 'paused' || !activeScope) {
          throw new Error('collector-not-paused');
        }
        const savedScope = structuredClone(activeScope);
        const stopped = await collector.stop();
        if (stopped.reason === 'helper-exit-unconfirmed') {
          throw new Error(stopped.reason);
        }
        return startInternal(savedScope, epoch);
      });
    },

    stop: () => {
      sourceGeneration++;
      controlEpoch++;
      navigationEpoch++;
      navigator.cancel();
      correlator.clear();
      const running = collector;
      const stopping = running?.stop().then(
        (value) => ({ ok: true as const, value }),
        () => ({ ok: false as const }),
      );
      return exclusive(async () => {
        if (stopping) {
          const res = await stopping;
          if (!res.ok) throw new Error('stop-failed');
          if (res.value.reason === 'helper-exit-unconfirmed') {
            throw new Error(res.value.reason);
          }
        }
        await store?.barrier();
        if (store) {
          await persistCaptureStateBestEffort('stopped', activeScope);
        } else {
          await markExistingStoppedWithoutOpenStore();
        }
        await debugLog.flush();
        await lifecycleLog.flush();
        reason = '';
        return snapshotStatus();
      });
    },

    reloadCollector: () => {
      const epoch = controlEpoch;
      return exclusive(async () => {
        const wasRunning = collector?.status().state === 'running';
        const hadCollector = collector !== undefined;
        const priorScope = activeScope ? structuredClone(activeScope) : null;

        if (collector) {
          sourceGeneration++;
          correlator.clear();
          const stopped = await collector.stop();
          if (stopped.reason === 'helper-exit-unconfirmed') {
            throw new Error(stopped.reason);
          }
          collector = undefined;
          await store?.barrier();
          await debugLog.flush();
        }
        logLifecycle('service-reload-collector', {
          wasRunning,
          resumed: wasRunning && priorScope !== null,
        });
        await lifecycleLog.flush();

        // Never start capture if the service was stopped, paused, failed, or not-initialized.
        if (wasRunning && priorScope) {
          return startInternal(priorScope, epoch);
        }
        if (hadCollector && store) {
          await persistCaptureStateBestEffort('stopped', activeScope);
        }

        return snapshotStatus();
      });
    },

    search: (query: HistoryQuery = {}, options?: HistorySearchExecutionOptions) =>
      exclusive(async () => {
        const persistence = await openStore();
        return persistence.search(query, options);
      }),

    read: (id: string): Promise<HistoryReadResult> =>
      exclusive(async () => {
        if (typeof id !== 'string' || id.length === 0 || id.length > 256) {
          throw new Error('invalid-input');
        }
        const persistence = await openStore();
        const record = await persistence.read(id);
        return { found: record !== null, record };
      }),

    layout: (req: HistoryLayoutRequest): Promise<HistoryLayoutResult> =>
      exclusive(async () => {
        const persistence = await openStore();
        return persistence.layout(req);
      }),

    chatStream: (req: HistoryChatStreamRequest): Promise<HistoryChatStreamResult> =>
      exclusive(async () => {
        const persistence = await openStore();
        return persistence.chatStream(req);
      }),

    forget: (req: HistoryForgetRequest): Promise<HistoryForgetResult> => {
      sourceGeneration++;
      controlEpoch++;
      navigationEpoch++;
      navigator.cancel();
      correlator.clear();
      const requested = structuredClone(req);
      const stopping = collector?.stop().then(
        (value) => ({ ok: true as const, value }),
        () => ({ ok: false as const }),
      );
      return exclusive(async () => {
        if (stopping) {
          const res = await stopping;
          if (!res.ok) throw new Error('stop-failed');
          if (res.value.reason === 'helper-exit-unconfirmed') {
            throw new Error(res.value.reason);
          }
        }
        const persistence = await openStore();
        const result = await persistence.forget(requested);
        if (requested.all === true) {
          activeScope = null;
          await persistCaptureStateBestEffort('stopped', null);
        } else {
          await persistCaptureStateBestEffort('stopped', activeScope);
        }
        collector?.clearOpaqueCandidates();
        reason = 'stopped-after-forget';
        return result;
      });
    },

    openSource: (req: OpenSourceRequest): Promise<OpenSourceResult> => {
      if (navigationPending) {
        return Promise.resolve({ outcome: 'refused', reason: 'navigation-busy' });
      }
      if (platform !== 'darwin' && platform !== 'win32') {
        return Promise.resolve({ outcome: 'refused', reason: 'unsupported-platform' });
      }
      if (
        !req ||
        typeof req !== 'object' ||
        (req.eventId === undefined && req.applicationId === undefined)
      ) {
        return Promise.resolve({ outcome: 'refused', reason: 'invalid-input' });
      }

      navigationPending = true;
      const epoch = navigationEpoch;
      return exclusive(async () => {
        const assertCurrent = () => {
          if (closed || navigationEpoch !== epoch) {
            throw new Error('navigation-cancelled');
          }
        };
        assertCurrent();

        const persistence = await openStore(assertCurrent);
        assertCurrent();

        let targetIdentity;
        if (req.eventId !== undefined) {
          if (typeof req.eventId !== 'string' || req.eventId.length === 0 || req.eventId.length > 256) {
            return { outcome: 'refused' as const, reason: 'invalid-input' };
          }
          const record = await persistence.read(req.eventId);
          assertCurrent();
          if (!record) {
            return { outcome: 'refused' as const, reason: 'source-not-found' };
          }
          if (record.target.kind === 'unresolved' || record.target.identity.deviceId !== deviceId) {
            return { outcome: 'refused' as const, reason: 'navigation-target-unavailable' };
          }
          targetIdentity = record.target.identity;
        } else {
          if (
            typeof req.applicationId !== 'string' ||
            req.applicationId.length === 0 ||
            req.applicationId.length > 256
          ) {
            return { outcome: 'refused' as const, reason: 'invalid-input' };
          }
          const latest = await persistence.latestApplicationTarget(req.applicationId);
          assertCurrent();
          if (!latest) {
            return { outcome: 'refused' as const, reason: 'source-not-found' };
          }
          if (latest.deviceId !== deviceId) {
            return { outcome: 'refused' as const, reason: 'navigation-target-unavailable' };
          }
          targetIdentity = latest;
        }

        const report = await navigator.navigate(targetIdentity, undefined, assertCurrent);
        return { outcome: report.outcome, reason: report.reason };
      }).finally(() => {
        navigationPending = false;
      });
    },

    close: async () => {
      if (closed) return;
      closed = true;
      sourceGeneration++;
      controlEpoch++;
      navigationEpoch++;
      navigator.cancel();
      correlator.clear();
      if (retentionTimer) clearInterval(retentionTimer);
      retentionTimer = undefined;

      let failed = false;
      try {
        await permissions.close();
      } catch {
        failed = true;
      }
      try {
        await navigator.close();
      } catch {
        failed = true;
      }
      try {
        if ((await collector?.stop())?.reason === 'helper-exit-unconfirmed') {
          failed = true;
        }
      } catch {
        failed = true;
      }
      await operations;
      logLifecycle('service-close', { failed });
      earlyLifecycleEvents.length = 0;
      await debugLog.close();
      await lifecycleLog.close();
      try {
        await store?.close();
      } catch {
        failed = true;
      }
      store = undefined;
      if (failed) {
        throw new Error('shutdown-unconfirmed');
      }
    },
  };

  return service;
}
