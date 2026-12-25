import type {
  AuditCategory,
  AuditDetailValue,
  AuditEvent,
  AuditLogLevel,
  AuditOutcome,
  AuditQuery,
} from '../shared/api-types.ts';
import { formatBytes } from './format.ts';

export const DEFAULT_EXCLUDED_RPC_METHODS = ['ping', 'tools/list', 'resources/list'] as const;
export const DEFAULT_AUDIT_PAGE_LIMIT = 50;

export interface AuditFilterState {
  category: AuditCategory | 'all';
  minLevel: AuditLogLevel | 'all';
  outcome: AuditOutcome | 'all';
  leaseId: string;
  text: string;
  hideChatter: boolean;
  limit?: number | undefined;
}

export function createDefaultAuditQuery(overrides?: Partial<AuditQuery>): AuditQuery {
  return {
    category: 'all',
    outcome: 'all',
    excludeRpcMethods: [...DEFAULT_EXCLUDED_RPC_METHODS],
    limit: DEFAULT_AUDIT_PAGE_LIMIT,
    order: 'desc',
    ...overrides,
  };
}

export function isDefaultChatterExcluded(excludeRpcMethods: readonly string[] | undefined): boolean {
  if (!Array.isArray(excludeRpcMethods) || excludeRpcMethods.length === 0) {
    return false;
  }
  const set = new Set(excludeRpcMethods);
  return DEFAULT_EXCLUDED_RPC_METHODS.every((method) => set.has(method));
}

export function buildAuditQueryFromFilters(filters: AuditFilterState): AuditQuery {
  const query: AuditQuery = {
    category: filters.category,
    outcome: filters.outcome,
    limit: filters.limit ?? DEFAULT_AUDIT_PAGE_LIMIT,
    order: 'desc',
  };
  if (filters.minLevel !== 'all') {
    query.minLevel = filters.minLevel;
  }
  const cleanLeaseId = filters.leaseId.trim();
  if (cleanLeaseId !== '') {
    query.leaseId = cleanLeaseId;
  }
  const cleanText = filters.text.trim();
  if (cleanText !== '') {
    query.text = cleanText;
  }
  if (filters.hideChatter) {
    query.excludeRpcMethods = [...DEFAULT_EXCLUDED_RPC_METHODS];
  }
  return query;
}

export function auditToneOf(event: AuditEvent): 'ok' | 'warn' | 'danger' | 'idle' {
  if (event.level === 'error' || event.outcome === 'error') return 'danger';
  if (
    event.level === 'warning' ||
    event.outcome === 'unauthorized' ||
    event.outcome === 'forbidden' ||
    event.outcome === 'invalid-request' ||
    event.outcome === 'not-found'
  ) {
    return 'warn';
  }
  if (event.level === 'info') return 'ok';
  return 'idle';
}

export function formatAuditOperation(event: AuditEvent): string {
  if (event.mcp) {
    if (event.action === 'mcp.auth-failed' || event.action === 'mcp.scope-denied') {
      return event.mcp.toolName ? `${event.action} (${event.mcp.toolName})` : event.action;
    }
    if (event.mcp.toolName) {
      return event.mcp.toolName;
    }
    return event.mcp.rpcMethod;
  }
  return event.action;
}

function formatDetailScalar(val: AuditDetailValue): string {
  if (Array.isArray(val)) {
    return val.join(',');
  }
  return String(val);
}

function formatDetailPairs(detail: Record<string, AuditDetailValue> | undefined): string {
  if (!detail) return '';
  const entries = Object.entries(detail);
  if (entries.length === 0) return '';
  return entries
    .slice(0, 6)
    .map(([k, v]) => `${k}=${formatDetailScalar(v)}`)
    .join(', ');
}

function formatBriefArgValue(val: unknown): string {
  if (typeof val === 'string') {
    return val.length > 36 ? `${val.slice(0, 33)}...` : val;
  }
  if (Array.isArray(val)) {
    const joined = val.map((item) => (typeof item === 'string' ? item : JSON.stringify(item))).join(',');
    return joined.length > 36 ? `${joined.slice(0, 33)}...` : joined;
  }
  if (typeof val === 'object' && val !== null) {
    const serialized = JSON.stringify(val);
    return serialized.length > 36 ? `${serialized.slice(0, 33)}...` : serialized;
  }
  return String(val);
}

function formatBriefArgs(args: Record<string, unknown> | undefined): string {
  if (!args) return '';
  const priorityKeys = ['applicationId', 'id', 'eventId', 'snapshotId', 'kind', 'text', 'sessionTitle', 'mode', 'limit'];
  const parts: string[] = [];
  for (const key of priorityKeys) {
    const val = args[key];
    if (val === undefined || val === null || val === '') continue;
    parts.push(`${key}=${formatBriefArgValue(val)}`);
    if (parts.length >= 4) break;
  }
  return parts.join(', ');
}

function formatBriefResultSummary(
  toolName: string | undefined,
  summary: Record<string, AuditDetailValue> | undefined,
): string {
  if (!summary) return '';
  switch (toolName) {
    case 'history_search': {
      const parts: string[] = [];
      if (typeof summary.returnedCount === 'number') parts.push(`${summary.returnedCount} records`);
      if (summary.hasMore === true) parts.push('hasMore');
      if (summary.truncated === true) parts.push('truncated');
      return parts.join(', ');
    }
    case 'history_read': {
      if (summary.found === false) return 'not found';
      const parts = ['found'];
      if (typeof summary.kind === 'string') parts.push(summary.kind);
      if (typeof summary.applicationId === 'string') parts.push(summary.applicationId);
      return parts.join(', ');
    }
    case 'history_layout': {
      if (summary.found === false) return `unavailable (${String(summary.reason ?? 'not-found')})`;
      const parts: string[] = [];
      if (typeof summary.returnedNodes === 'number') {
        const total = typeof summary.totalNodes === 'number' ? `/${summary.totalNodes}` : '';
        parts.push(`${summary.returnedNodes}${total} nodes`);
      }
      if (summary.truncated === true) parts.push('truncated');
      return parts.join(', ');
    }
    case 'history_chat_stream': {
      const parts: string[] = [];
      if (typeof summary.sessionsReconstructed === 'number') parts.push(`${summary.sessionsReconstructed} sessions`);
      if (typeof summary.messagesReturned === 'number') parts.push(`${summary.messagesReturned} msgs`);
      if (typeof summary.draftsReturned === 'number' && summary.draftsReturned > 0) {
        parts.push(`${summary.draftsReturned} drafts`);
      }
      if (summary.truncated === true) parts.push('truncated');
      return parts.join(', ');
    }
    case 'history_status': {
      const parts: string[] = [];
      if (typeof summary.state === 'string') parts.push(`state=${summary.state}`);
      if (typeof summary.records === 'number') parts.push(`records=${summary.records}`);
      return parts.join(', ');
    }
    case 'history_layout_guide': {
      if (typeof summary.guideCount === 'number') return `${summary.guideCount} guides`;
      return summary.matched === true ? `guide=${String(summary.guideId ?? '-')}` : 'no match';
    }
    default:
      return formatDetailPairs(summary);
  }
}

export function summarizeAuditEvent(event: AuditEvent): string {
  if (event.mcp) {
    const m = event.mcp;
    if (event.outcome !== 'ok') {
      const code = m.errorCode !== undefined ? `[${m.errorCode}] ` : '';
      const msg = m.errorMessage ?? event.outcome;
      return `${code}${msg}`;
    }
    if (event.action === 'mcp.initialize') {
      const parts: string[] = [];
      if (m.clientInfo) {
        parts.push(`client=${m.clientInfo.name}${m.clientInfo.version ? ` ${m.clientInfo.version}` : ''}`);
      }
      if (m.protocolVersion) parts.push(`protocol=${m.protocolVersion}`);
      return parts.join(', ') || 'initialized';
    }
    if (event.action === 'mcp.resource-read') {
      const bytes = formatBytes(m.responseBytes);
      return `${m.resourceUri ?? '-'} (${bytes}, ${m.durationMs}ms)`;
    }
    const argsStr = formatBriefArgs(m.arguments);
    const resStr = formatBriefResultSummary(m.toolName, m.resultSummary);
    const metrics = `${formatBytes(m.responseBytes)}, ${m.durationMs}ms`;
    if (argsStr && resStr) return `${argsStr} -> ${resStr} (${metrics})`;
    if (resStr) return `${resStr} (${metrics})`;
    if (argsStr) return `${argsStr} (${metrics})`;
    return metrics;
  }

  if (event.action === 'permission.changed' && event.detail) {
    const field = String(event.detail.field ?? 'permission');
    const prev = String(event.detail.previous ?? '-');
    const curr = String(event.detail.current ?? '-');
    return `${field}: ${prev} -> ${curr}`;
  }

  if (event.action === 'permission.action' && event.detail) {
    const act = String(event.detail.permissionAction ?? 'action');
    if (event.outcome === 'error') {
      return `${act}: ${String(event.detail.error ?? 'error')}`;
    }
    return `${act} (acc=${String(event.detail.accessibility ?? '-')}, input=${String(event.detail.inputMonitoring ?? '-')}, screen=${String(event.detail.screenRecording ?? '-')})`;
  }

  return formatDetailPairs(event.detail) || event.outcome;
}
