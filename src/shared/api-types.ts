import type { CaptureDiagnostics, GapDiagnostic, Observation } from './protocol/generated.ts';
import type {
  ChatAppFamily,
  ChatAttributionBasis,
  ChatCoverageGap,
  ChatKind,
  ChatQuote,
  ChatRowKind,
  ChatSpeakerRole,
  ChatStreamProjectionStats,
  HistoryChatStreamRequest,
  HistoryChatStreamResult,
  NormalizedHistoryChatStreamRequest,
  ProjectedChatItem,
  ProjectedChatSession,
  UnsentComposerDraft,
} from './chat-stream.ts';
import type {
  HistoryLayoutNode,
  HistoryLayoutPage,
  HistoryLayoutRequest,
  HistoryLayoutResult,
  HistoryLayoutUnavailable,
} from './history-layout.ts';

export type {
  ChatAppFamily,
  ChatAttributionBasis,
  ChatCoverageGap,
  ChatKind,
  ChatQuote,
  ChatRowKind,
  ChatSpeakerRole,
  ChatStreamProjectionStats,
  HistoryChatStreamRequest,
  HistoryChatStreamResult,
  HistoryLayoutNode,
  HistoryLayoutPage,
  HistoryLayoutRequest,
  HistoryLayoutResult,
  HistoryLayoutUnavailable,
  NormalizedHistoryChatStreamRequest,
  ProjectedChatItem,
  ProjectedChatSession,
  UnsentComposerDraft,
};

export const SUPPORTED_VISUAL_OCR_LANGUAGES = ['en-US', 'zh-Hans', 'zh-Hant', 'ja-JP', 'ko-KR'] as const;

export type VisualOcrLanguage = (typeof SUPPORTED_VISUAL_OCR_LANGUAGES)[number];

export interface NormalizedCaptureStartOptions {
  applicationScope: 'allowlist' | 'denylist';
  allowedApplicationIds: string[];
  excludedApplicationIds: string[];
  allowBrowserContent: boolean;
  fieldSecurity: 'strict' | 'denylist';
  axCompatibility: boolean;
  textMarkers: boolean;
  captureScope: 'focused' | 'region' | 'window';
  maxTreeNodes: number;
  inputText: boolean;
  selectionCapture: boolean;
  inputActivity: boolean;
  menuActions: boolean;
  textRange: 'prefix' | 'visible';
  maxTextCodeUnits: number;
  sampleIntervalMs: number;
  visualFallbackApplicationIds: string[];
  visualOcrLanguages: VisualOcrLanguage[];
}

export type CaptureStartOptions = {
  [K in keyof NormalizedCaptureStartOptions]?: NormalizedCaptureStartOptions[K] | undefined;
};

export type ServiceLifecycleState =
  | 'not-initialized'
  | 'stopped'
  | 'starting'
  | 'running'
  | 'paused'
  | 'failed';

export type PermissionGrantState = 'granted' | 'not-granted' | 'unknown' | 'not-applicable';

export interface PermissionStatus {
  platform: string;
  accessibility: PermissionGrantState;
  inputMonitoring: PermissionGrantState;
  screenRecording: PermissionGrantState;
  desktopStatus: 'unlocked' | 'locked' | 'unknown';
  desktopReason: string;
  promptRequested?: boolean;
  settingsOpened?: boolean;
  checkedAtMs: number;
}

export interface StorageRecordCounts {
  text: number;
  surface: number;
  selection: number;
  inputText: number;
  activity: number;
  menu: number;
  context: number;
  gap: number;
  gapDiscarded: number;
  gapException: number;
}

export type StorageInitPhase = 'key' | 'scanning' | 'loading' | 'evicting';

export interface StorageInitProgress {
  phase: StorageInitPhase;
  segmentsLoaded: number;
  segmentsTotal: number;
  bytesLoaded: number;
  bytesTotal: number;
}

export type StorageRecoveryAction = 'truncated-tail' | 'removed-short-tail';

export interface StorageRecoveryEvent {
  segmentSeq: number;
  action: StorageRecoveryAction;
  originalBytes: number;
  healedBytes: number;
  droppedBytes: number;
  recoveredAtMs: number;
}

export interface StorageStatusSummary {
  state: 'open' | 'closed' | 'failed';
  storeId: string;
  generation: number;
  segments: number;
  records: number;
  bytes: number;
  retentionMs: number;
  maxBytes: number;
  forgetBeforeMs: number;
  retainedTimeRange: { fromTimeMs: number; toTimeMs: number } | null;
  counts: StorageRecordCounts;
  lastRecovery?: StorageRecoveryEvent;
}

export interface CollectorAcceptedCounts {
  text: number;
  surface: number;
  selection: number;
  inputText: number;
  activity: number;
  menu: number;
  gaps: number;
  gapsDiscarded: number;
  gapsException: number;
}

export interface CollectorStatusSummary {
  state: 'stopped' | 'starting' | 'running' | 'paused' | 'failed';
  reason: string;
  pauseAutoResumable?: boolean;
  instanceId: string | null;
  received: number;
  dropped: number;
  pending: number;
  accepted: CollectorAcceptedCounts;
  lastGapReason: string | null;
  lastGapDiagnostic: GapDiagnostic | null;
  lastExceptionReason: string | null;
  lastExceptionDiagnostic: GapDiagnostic | null;
  captureDiagnostics: CaptureDiagnostics | null;
  opaqueApplicationIds?: string[];
}

export type AdapterMode = 'declarative' | 'custom' | 'fallback';

export interface AdapterSummary {
  id: string;
  name: string;
  bundleIds: string[];
  mode: AdapterMode;
}

export interface ServiceStatus {
  state: ServiceLifecycleState;
  reason: string;
  platform: string;
  deviceId: string;
  dataRoot: string;
  activeScope: NormalizedCaptureStartOptions | null;
  mandatoryExcludedApplicationIds: string[];
  storage: StorageStatusSummary | null;
  storageInitProgress?: StorageInitProgress | null;
  collector: CollectorStatusSummary | null;
  adapters: AdapterSummary[];
}

export interface StdioLauncherSpec {
  command: string;
  args: string[];
}

export type UpdateChannel = 'stable' | 'canary';

export interface AppBuildInfo {
  version: string;
  buildVersion?: string;
  updateChannel?: UpdateChannel;
}

export interface StatusApiResponse {
  status: ServiceStatus;
  permissions?: PermissionStatus;
  dataRoot: string;
  stdioLauncher?: StdioLauncherSpec;
  appInfo?: AppBuildInfo;
}

export const HISTORY_QUERY_KINDS = [
  'all',
  'text',
  'gap',
  'exception',
  'discarded',
  'context',
  'activity',
  'menu',
  'surface',
  'selection',
  'input',
] as const;

export type HistoryQueryKind = (typeof HISTORY_QUERY_KINDS)[number];

export type HistoryTextView = 'full' | 'delta';

export interface HistoryTextDelta {
  baseEventId: string;
  start: number;
  deleteCount: number;
  insert: string;
  totalLength: number;
}

export interface HistoryQuery {
  fromTimeMs?: number;
  toTimeMs?: number;
  applicationId?: string;
  text?: string;
  kind?: HistoryQueryKind;
  textView?: HistoryTextView;
  limit?: number;
  maxBytes?: number;
  order?: 'asc' | 'desc';
  cursor?: string;
}

export interface HistorySearchExecutionOptions {
  cursorScope?: string;
  maxProjectedBytes?: number;
  measureRecordBytes?: (record: Observation, delta?: HistoryTextDelta) => number;
}

export interface HistoryQueryResult {
  records: Observation[];
  truncated: boolean;
  bytes: number;
  hasMore: boolean;
  nextCursor?: string;
  textDeltas?: Record<string, HistoryTextDelta>;
}

export interface HistoryReadResult {
  found: boolean;
  record: Observation | null;
}

export interface HistoryForgetRequest {
  beforeMs?: number;
  all?: boolean;
}

export interface HistoryForgetResult {
  deletedSegments: number;
  remainingRecords: number;
  remainingBytes: number;
  forgetBeforeMs: number;
  generation: number;
}

export interface OpenSourceRequest {
  eventId?: string;
  applicationId?: string;
}

export interface OpenSourceResult {
  outcome: 'activated' | 'refused' | 'uncertain';
  reason: string;
}

export type ClientScope = 'read' | 'pause' | 'reload';

export type ReloadMode = 'collector' | 'server';

export interface ReloadResult {
  ok: true;
  mode: ReloadMode;
  restarted: boolean;
  resumed: boolean;
  status?: ServiceStatus;
}

export interface ClientLease {
  id: string;
  label: string;
  scopes: ClientScope[];
  createdAtMs: number;
  expiresAtMs: number | null;
  revokedAtMs: number | null;
  lastUsedAtMs: number | null;
}

export interface StoredClientLease extends ClientLease {
  tokenSha256: string;
}

export interface CreateLeaseRequest {
  label: string;
  scopes: ClientScope[];
  ttlMs: number | null;
}

export interface CreateLeaseResponse {
  lease: ClientLease;
  token: string;
}

export const AUDIT_LOG_LEVELS = ['verbose', 'info', 'warning', 'error'] as const;
export type AuditLogLevel = (typeof AUDIT_LOG_LEVELS)[number];

export const AUDIT_CATEGORIES = ['mcp', 'permission', 'admin'] as const;
export type AuditCategory = (typeof AUDIT_CATEGORIES)[number];

export const AUDIT_OUTCOMES = [
  'ok',
  'unauthorized',
  'forbidden',
  'invalid-request',
  'not-found',
  'error',
] as const;
export type AuditOutcome = (typeof AUDIT_OUTCOMES)[number];

export type AuditDetailValue = string | number | boolean | null | string[];

export type AuditActor =
  | {
      kind: 'lease';
      leaseId: string;
      label: string;
      scopes: ClientScope[];
      leaseStatus: 'active' | 'expired' | 'revoked';
    }
  | {
      kind: 'admin';
    }
  | {
      kind: 'system';
    }
  | {
      kind: 'unauthenticated';
      authPresent: boolean;
      tokenFingerprint?: string;
    };

export interface McpAuditDetail {
  rpcMethod: string;
  toolName?: string;
  resourceUri?: string;
  clientInfo?: {
    name: string;
    version?: string;
  };
  protocolVersion?: string;
  arguments?: Record<string, unknown>;
  durationMs: number;
  responseBytes: number;
  truncated?: boolean;
  errorCode?: number | string;
  errorMessage?: string;
  resultSummary?: Record<string, AuditDetailValue>;
  referencedIds?: string[];
  referencedIdsTotal?: number;
}

export interface AuditEvent {
  id: string;
  seq: number;
  timeMs: number;
  level: AuditLogLevel;
  category: AuditCategory;
  action: string;
  outcome: AuditOutcome;
  actor: AuditActor;
  mcp?: McpAuditDetail;
  detail?: Record<string, AuditDetailValue>;
}

export interface AuditConfig {
  logLevel: AuditLogLevel;
}

export interface AuditStoreStatus {
  logLevel: AuditLogLevel;
  bytes: number;
  slots: number;
  maxBytes: number;
}

export interface AuditQuery {
  category?: AuditCategory | 'all';
  minLevel?: AuditLogLevel;
  leaseId?: string;
  outcome?: AuditOutcome | 'all';
  toolName?: string;
  rpcMethod?: string;
  excludeRpcMethods?: string[];
  text?: string;
  fromTimeMs?: number;
  toTimeMs?: number;
  limit?: number;
  order?: 'asc' | 'desc';
  cursor?: string;
}

export interface AuditQueryResult {
  events: AuditEvent[];
  hasMore: boolean;
  nextCursor?: string;
  config: AuditConfig;
  status: AuditStoreStatus;
}

export interface AuditReadResult {
  found: boolean;
  event: AuditEvent | null;
}

export interface SystemLifecycleEvent {
  timeMs: number;
  event: string;
  detail?: Record<string, string | number | boolean | null>;
}

export interface HistoryServiceContract {
  status(): Promise<ServiceStatus>;
  initializeKey(): Promise<ServiceStatus>;
  authorizeKey(): Promise<ServiceStatus>;
  openExistingStoreIfPresent?(): Promise<ServiceStatus>;
  setLifecycleListener?(listener: ((ev: SystemLifecycleEvent) => void) | undefined): void;
  checkPermissions(): Promise<PermissionStatus>;
  requestAccessibility(): Promise<PermissionStatus>;
  openAccessibilitySettings(): Promise<PermissionStatus>;
  requestInputMonitoring(): Promise<PermissionStatus>;
  openInputMonitoringSettings(): Promise<PermissionStatus>;
  requestScreenRecording(): Promise<PermissionStatus>;
  openScreenRecordingSettings(): Promise<PermissionStatus>;
  start(options: CaptureStartOptions): Promise<ServiceStatus>;
  pause(): Promise<ServiceStatus>;
  resume(): Promise<ServiceStatus>;
  stop(): Promise<ServiceStatus>;
  reloadCollector(): Promise<ServiceStatus>;
  search(query: HistoryQuery, options?: HistorySearchExecutionOptions): Promise<HistoryQueryResult>;
  read(id: string): Promise<HistoryReadResult>;
  layout(req: HistoryLayoutRequest): Promise<HistoryLayoutResult>;
  chatStream(req: HistoryChatStreamRequest): Promise<HistoryChatStreamResult>;
  forget(req: HistoryForgetRequest): Promise<HistoryForgetResult>;
  openSource(req: OpenSourceRequest): Promise<OpenSourceResult>;
  close(): Promise<void>;
}
