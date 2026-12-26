import * as React from 'react';
import type {
  AppBuildInfo,
  AuditEvent,
  AuditLogLevel,
  AuditQuery,
  AuditQueryResult,
  ClientLease,
  CreateLeaseRequest,
  CreateLeaseResponse,
  HistoryLayoutResult,
  HistoryQuery,
  HistoryQueryResult,
  NormalizedCaptureStartOptions,
  PermissionStatus,
  ServiceStatus,
  StatusApiResponse,
  StdioLauncherSpec,
  StorageInitProgress,
} from '../shared/api-types.ts';
import { defaultCaptureStartOptions } from '../shared/app-policy.ts';
import type { Observation } from '../shared/protocol/generated.ts';
import { ApiError, api, clearAdminToken, getAdminToken, setAdminToken } from './api.ts';
import { createDefaultAuditQuery } from './audit-format.ts';
import {
  AUTO_REFRESH_OPTIONS,
  createAutoRefreshLoop,
  initialAutoRefreshMs,
  parseAutoRefreshMs,
  persistAutoRefreshMs,
  shouldAutoRefreshAudit,
  shouldAutoRefreshHistory,
  storageWatermarkOf,
  type AutoRefreshIntervalMs,
} from './auto-refresh.ts';
import { formatClockTime } from './format.ts';
import { createTranslator, initialLanguage, persistLanguage, type Language, type MessageKey } from './i18n.ts';
import { INITIAL_KEY_PROGRESS } from './init-progress.ts';
import { mergeLayoutPages } from './layout-visual.ts';
import { AuditTab } from './tabs/audit-tab.tsx';
import { HistoryTab } from './tabs/history-tab.tsx';
import { McpTab } from './tabs/mcp-tab.tsx';
import { OverviewTab } from './tabs/overview-tab.tsx';
import { ScopeTab } from './tabs/scope-tab.tsx';
import { Button, Field, Input, Tabs } from './ui.tsx';

type TabKey = 'overview' | 'scope' | 'mcp' | 'audit' | 'history';
type Notice = { text: string; tone: 'info' | 'danger' | 'warn'; source?: 'poll' };

const AUTO_REFRESH_LABEL_KEY: Record<AutoRefreshIntervalMs, MessageKey> = {
  0: 'autoRefreshOff',
  2000: 'autoRefresh2s',
  5000: 'autoRefresh5s',
  15000: 'autoRefresh15s',
  30000: 'autoRefresh30s',
};

function cloneDefaultScope(platform?: string): NormalizedCaptureStartOptions {
  const defaults = defaultCaptureStartOptions(platform);
  return {
    ...defaults,
    allowedApplicationIds: [...defaults.allowedApplicationIds],
    excludedApplicationIds: [...defaults.excludedApplicationIds],
    visualFallbackApplicationIds: [...defaults.visualFallbackApplicationIds],
    visualOcrLanguages: [...defaults.visualOcrLanguages],
  };
}

export function App() {
  const [lang, setLang] = React.useState<Language>(initialLanguage);
  const t = React.useMemo(() => createTranslator(lang), [lang]);

  const [authenticated, setAuthenticated] = React.useState<boolean>(() => Boolean(getAdminToken()));
  const [tokenInput, setTokenInput] = React.useState('');
  const [authError, setAuthError] = React.useState<string | undefined>(undefined);

  const [tab, setTab] = React.useState<TabKey>('overview');
  const [busy, setBusy] = React.useState(false);
  const [initializingKey, setInitializingKey] = React.useState(false);
  const [initProgress, setInitProgress] = React.useState<StorageInitProgress | null>(null);
  const [notice, setNotice] = React.useState<Notice | null>(null);
  const [autoRefreshMs, setAutoRefreshMs] = React.useState<AutoRefreshIntervalMs>(initialAutoRefreshMs);
  const [lastUpdatedAtMs, setLastUpdatedAtMs] = React.useState<number | null>(null);

  const [status, setStatus] = React.useState<ServiceStatus | null>(null);
  const [permissions, setPermissions] = React.useState<PermissionStatus | null>(null);
  const [dataRoot, setDataRoot] = React.useState('');
  const [stdioLauncher, setStdioLauncher] = React.useState<StdioLauncherSpec | undefined>(undefined);
  const [appInfo, setAppInfo] = React.useState<AppBuildInfo | null>(null);
  const [draftScope, setDraftScope] = React.useState<NormalizedCaptureStartOptions>(() => cloneDefaultScope());
  const [dismissedOpaqueApps, setDismissedOpaqueApps] = React.useState<string[]>([]);
  const draftTouchedRef = React.useRef(false);
  const draftPlatformRef = React.useRef<string | null>(null);

  const [leases, setLeases] = React.useState<ClientLease[]>([]);
  const [createdToken, setCreatedToken] = React.useState<CreateLeaseResponse | null>(null);

  const [activeAuditQuery, setActiveAuditQuery] = React.useState<AuditQuery>(() => createDefaultAuditQuery());
  const [auditCursorStack, setAuditCursorStack] = React.useState<(string | undefined)[]>([undefined]);
  const [auditResult, setAuditResult] = React.useState<AuditQueryResult | null>(null);
  const [inspectedAuditEvent, setInspectedAuditEvent] = React.useState<AuditEvent | null>(null);

  const [activeQuery, setActiveQuery] = React.useState<HistoryQuery>({
    kind: 'all',
    limit: 25,
    order: 'desc',
  });
  const [cursorStack, setCursorStack] = React.useState<(string | undefined)[]>([undefined]);
  const [historyResult, setHistoryResult] = React.useState<HistoryQueryResult | null>(null);
  const [inspectedRecord, setInspectedRecord] = React.useState<Observation | null>(null);
  const [layoutResult, setLayoutResult] = React.useState<HistoryLayoutResult | null>(null);

  // Monotonic epochs fence off stale background polls, inspector requests, and post-logout responses.
  const sessionEpochRef = React.useRef(0);
  const syncEpochRef = React.useRef(0);
  const inspectorEpochRef = React.useRef(0);
  const auditEpochRef = React.useRef(0);
  const historyEpochRef = React.useRef(0);
  const auditInFlightRef = React.useRef(false);
  const pendingActionsRef = React.useRef(0);
  const lastHistoryWatermarkRef = React.useRef<string | null>(null);
  const initPollStopRef = React.useRef<(() => void) | null>(null);

  const beginBusy = React.useCallback(() => {
    pendingActionsRef.current += 1;
    setBusy(true);
  }, []);

  const endBusy = React.useCallback(() => {
    pendingActionsRef.current = Math.max(0, pendingActionsRef.current - 1);
    if (pendingActionsRef.current === 0) {
      setBusy(false);
    }
  }, []);

  const clearSessionState = React.useCallback(() => {
    sessionEpochRef.current += 1;
    syncEpochRef.current += 1;
    inspectorEpochRef.current += 1;
    auditEpochRef.current += 1;
    historyEpochRef.current += 1;
    auditInFlightRef.current = false;
    initPollStopRef.current?.();
    initPollStopRef.current = null;
    clearAdminToken();
    setAuthenticated(false);
    setTab('overview');
    setLeases([]);
    setInitializingKey(false);
    setInitProgress(null);
    setStatus(null);
    setPermissions(null);
    setAppInfo(null);
    setLastUpdatedAtMs(null);
    setCreatedToken(null);
    setActiveAuditQuery(createDefaultAuditQuery());
    setAuditCursorStack([undefined]);
    setAuditResult(null);
    setInspectedAuditEvent(null);
    setHistoryResult(null);
    setInspectedRecord(null);
    setLayoutResult(null);
    setCursorStack([undefined]);
    setDismissedOpaqueApps([]);
    draftTouchedRef.current = false;
    draftPlatformRef.current = null;
    lastHistoryWatermarkRef.current = null;
  }, []);
  const liveViewRef = React.useRef({
    tab,
    activeQuery,
    cursorStack,
    inspectorOpen: inspectedRecord !== null || layoutResult !== null,
    activeAuditQuery,
    auditCursorStack,
    auditInspectorOpen: inspectedAuditEvent !== null,
    busy,
    storageWatermark: storageWatermarkOf(status?.storage),
  });
  liveViewRef.current = {
    tab,
    activeQuery,
    cursorStack,
    inspectorOpen: inspectedRecord !== null || layoutResult !== null,
    activeAuditQuery,
    auditCursorStack,
    auditInspectorOpen: inspectedAuditEvent !== null,
    busy,
    storageWatermark: storageWatermarkOf(status?.storage),
  };

  const applyStatusResponse = React.useCallback((statusRes: StatusApiResponse) => {
      setStatus(statusRes.status);
      if (statusRes.permissions !== undefined) {
        setPermissions(statusRes.permissions);
      }
      setDataRoot(statusRes.dataRoot);
      setStdioLauncher(statusRes.stdioLauncher);
      setAppInfo(statusRes.appInfo ?? null);
      setLastUpdatedAtMs(Date.now());
      if (!draftTouchedRef.current) {
        if (statusRes.status.activeScope) {
          setDraftScope({
            ...statusRes.status.activeScope,
            allowedApplicationIds: [...statusRes.status.activeScope.allowedApplicationIds],
            excludedApplicationIds: [...statusRes.status.activeScope.excludedApplicationIds],
            visualFallbackApplicationIds: [...(statusRes.status.activeScope.visualFallbackApplicationIds ?? [])],
            visualOcrLanguages: [...(statusRes.status.activeScope.visualOcrLanguages ?? ['en-US'])],
          });
          draftPlatformRef.current = statusRes.status.platform;
        } else if (draftPlatformRef.current !== statusRes.status.platform) {
          setDraftScope(cloneDefaultScope(statusRes.status.platform));
          draftPlatformRef.current = statusRes.status.platform;
        }
      }
    },
    [],
  );

  const handleError = React.useCallback(
    (err: unknown, fromLogin = false) => {
      if (err instanceof ApiError && err.status === 401) {
        clearSessionState();
        if (fromLogin) setAuthError(t('authInvalid'));
        return;
      }
      const message = err instanceof Error ? err.message : String(err);
      setNotice({ text: message, tone: 'danger' });
    },
    [clearSessionState, t],
  );

  const refreshAll = React.useCallback(
    async (fromLogin = false) => {
      if (!getAdminToken()) {
        sessionEpochRef.current += 1;
        setAuthenticated(false);
        return;
      }
      const sessionEpoch = sessionEpochRef.current;
      const auditEpoch = auditEpochRef.current;
      const historyEpoch = historyEpochRef.current;
      syncEpochRef.current += 1;
      beginBusy();
      try {
        const [statusRes, leaseList] = await Promise.all([api.getStatus(), api.getLeases()]);
        if (sessionEpoch !== sessionEpochRef.current || !getAdminToken()) return;
        setAuthenticated(true);
        setAuthError(undefined);
        applyStatusResponse(statusRes);
        setLeases(leaseList);
        setNotice((prev) => (prev?.source === 'poll' ? null : prev));

        if (!fromLogin && liveViewRef.current.tab === 'audit' && auditEpoch === auditEpochRef.current) {
          const stack = liveViewRef.current.auditCursorStack;
          const currentCursor = stack[stack.length - 1];
          const req: AuditQuery = { ...liveViewRef.current.activeAuditQuery };
          if (currentCursor !== undefined) req.cursor = currentCursor;
          else delete req.cursor;
          const nextAudit = await api.queryAudit(req);
          if (
            sessionEpoch !== sessionEpochRef.current ||
            auditEpoch !== auditEpochRef.current ||
            !getAdminToken()
          ) {
            return;
          }
          setAuditResult(nextAudit);
        }

        if (!fromLogin && liveViewRef.current.tab === 'history' && historyEpoch === historyEpochRef.current) {
          if (statusRes.status.storage) {
            const stack = liveViewRef.current.cursorStack;
            const currentCursor = stack[stack.length - 1];
            const req: HistoryQuery = { ...liveViewRef.current.activeQuery };
            if (currentCursor !== undefined) req.cursor = currentCursor;
            else delete req.cursor;
            const searchRes = await api.searchHistory(req);
            if (
              sessionEpoch !== sessionEpochRef.current ||
              historyEpoch !== historyEpochRef.current ||
              !getAdminToken()
            ) {
              return;
            }
            setHistoryResult(searchRes);
            if (currentCursor === undefined) {
              lastHistoryWatermarkRef.current = storageWatermarkOf(statusRes.status.storage);
            }
          } else {
            setHistoryResult(null);
            setCursorStack([undefined]);
            lastHistoryWatermarkRef.current = 'none';
          }
        }
      } catch (err) {
        if (fromLogin || sessionEpoch === sessionEpochRef.current) {
          handleError(err, fromLogin);
        }
      } finally {
        endBusy();
      }
    },
    [applyStatusResponse, beginBusy, endBusy, handleError],
  );

  const pollOnce = React.useCallback(async () => {
    if (!getAdminToken() || pendingActionsRef.current > 0 || liveViewRef.current.busy) return;
    const sessionEpoch = sessionEpochRef.current;
    const syncEpoch = syncEpochRef.current;
    const auditEpoch = auditEpochRef.current;
    const fetchLeases = liveViewRef.current.tab === 'mcp' || liveViewRef.current.tab === 'audit';
    const fetchAudit = shouldAutoRefreshAudit({
      tab: liveViewRef.current.tab,
      cursorDepth: liveViewRef.current.auditCursorStack.length,
      inspectorOpen: liveViewRef.current.auditInspectorOpen,
    });
    const auditReq: AuditQuery | null = fetchAudit ? { ...liveViewRef.current.activeAuditQuery } : null;
    if (auditReq) delete auditReq.cursor;

    try {
      const [statusRes, leaseList, polledAudit] = await Promise.all([
        api.getStatus({ includePermissions: false }),
        fetchLeases ? api.getLeases() : Promise.resolve(null),
        auditReq ? api.queryAudit(auditReq) : Promise.resolve(null),
      ]);
      if (sessionEpoch !== sessionEpochRef.current || syncEpoch !== syncEpochRef.current || !getAdminToken()) {
        return;
      }
      applyStatusResponse(statusRes);
      if (leaseList !== null) {
        setLeases(leaseList);
      }
      if (
        polledAudit !== null &&
        auditEpoch === auditEpochRef.current &&
        shouldAutoRefreshAudit({
          tab: liveViewRef.current.tab,
          cursorDepth: liveViewRef.current.auditCursorStack.length,
          inspectorOpen: liveViewRef.current.auditInspectorOpen,
        })
      ) {
        setAuditResult(polledAudit);
      }
      setNotice((prev) => (prev?.source === 'poll' ? null : prev));

      const nextWatermark = storageWatermarkOf(statusRes.status.storage);
      if (liveViewRef.current.tab === 'history') {
        if (!statusRes.status.storage) {
          setHistoryResult(null);
          setCursorStack([undefined]);
          lastHistoryWatermarkRef.current = 'none';
        } else if (
          shouldAutoRefreshHistory({
            tab: liveViewRef.current.tab,
            hasStorage: true,
            cursorDepth: liveViewRef.current.cursorStack.length,
            inspectorOpen: liveViewRef.current.inspectorOpen,
            currentWatermark: nextWatermark,
            lastFetchedWatermark: lastHistoryWatermarkRef.current,
          })
        ) {
          const req: HistoryQuery = { ...liveViewRef.current.activeQuery };
          delete req.cursor;
          const searchRes = await api.searchHistory(req);
          if (
            sessionEpoch !== sessionEpochRef.current ||
            syncEpoch !== syncEpochRef.current ||
            !getAdminToken()
          ) {
            return;
          }
          setHistoryResult(searchRes);
          lastHistoryWatermarkRef.current = nextWatermark;
        }
      }
    } catch (err) {
      if (sessionEpoch !== sessionEpochRef.current || !getAdminToken()) return;
      if (err instanceof ApiError && err.status === 401) {
        handleError(err, false);
        return;
      }
      setNotice((prev) =>
        prev && prev.source !== 'poll' ? prev : { text: t('autoRefreshFailed'), tone: 'warn', source: 'poll' },
      );
    }
  }, [applyStatusResponse, handleError, t]);

  React.useEffect(() => {
    void refreshAll(false);
  }, [refreshAll]);

  React.useEffect(() => {
    return () => {
      initPollStopRef.current?.();
      initPollStopRef.current = null;
    };
  }, []);

  const readyForPolling = authenticated && status !== null && permissions !== null && autoRefreshMs > 0;
  React.useEffect(() => {
    if (!readyForPolling) return;
    const loop = createAutoRefreshLoop({
      intervalMs: autoRefreshMs,
      onTick: pollOnce,
    });
    return () => loop.stop();
  }, [readyForPolling, autoRefreshMs, pollOnce]);

  const pendingOpaqueApps = React.useMemo(() => {
    const discovered = status?.collector?.opaqueApplicationIds ?? [];
    if (discovered.length === 0) return [];
    const activeVisual = new Set(
      (status?.activeScope?.visualFallbackApplicationIds ?? []).map((id) => id.toLowerCase()),
    );
    const draftVisual = new Set(draftScope.visualFallbackApplicationIds.map((id) => id.toLowerCase()));
    const dismissed = new Set(dismissedOpaqueApps.map((id) => id.toLowerCase()));
    return discovered.filter((id) => {
      const lower = id.toLowerCase();
      return !activeVisual.has(lower) && !draftVisual.has(lower) && !dismissed.has(lower);
    });
  }, [status, draftScope.visualFallbackApplicationIds, dismissedOpaqueApps]);

  const handleAddVisualFallbackApp = React.useCallback(
    (appId: string) => {
      const lower = appId.toLowerCase();
      const nextVisual = draftScope.visualFallbackApplicationIds.some((id) => id.toLowerCase() === lower)
        ? draftScope.visualFallbackApplicationIds
        : [...draftScope.visualFallbackApplicationIds, appId];
      const nextAllowed =
        draftScope.applicationScope === 'allowlist' &&
        !draftScope.allowedApplicationIds.some((id) => id.toLowerCase() === lower)
          ? [...draftScope.allowedApplicationIds, appId]
          : draftScope.allowedApplicationIds;
      if (nextVisual.length > 64 || (draftScope.applicationScope === 'allowlist' && nextAllowed.length > 64)) {
        setNotice({
          text: t('visualAppsLimitError'),
          tone: 'warn',
        });
        return;
      }
      const nextExcluded =
        draftScope.applicationScope === 'denylist'
          ? draftScope.excludedApplicationIds.filter((id) => id.toLowerCase() !== lower)
          : draftScope.excludedApplicationIds;
      draftTouchedRef.current = true;
      setDraftScope({
        ...draftScope,
        allowedApplicationIds: nextAllowed,
        excludedApplicationIds: nextExcluded,
        visualFallbackApplicationIds: nextVisual,
      });
      setTab('scope');
      setNotice({
        text: `${t('opaqueDiscoveryAddedNotice')}: ${appId}`,
        tone: 'info',
      });
    },
    [draftScope, t],
  );

  const handleDismissOpaqueApps = React.useCallback(() => {
    if (pendingOpaqueApps.length === 0) return;
    setDismissedOpaqueApps((prev) => {
      const seen = new Set(prev.map((id) => id.toLowerCase()));
      const merged = [...prev];
      for (const appId of pendingOpaqueApps) {
        const lower = appId.toLowerCase();
        if (!seen.has(lower)) {
          seen.add(lower);
          merged.push(appId);
        }
      }
      return merged;
    });
  }, [pendingOpaqueApps]);

  const runAction = async (fn: (isCurrentSession: () => boolean) => Promise<void>) => {
    const sessionEpoch = sessionEpochRef.current;
    const isCurrentSession = () => sessionEpoch === sessionEpochRef.current && Boolean(getAdminToken());
    syncEpochRef.current += 1;
    beginBusy();
    setNotice(null);
    try {
      await fn(isCurrentSession);
    } catch (err) {
      if (isCurrentSession()) {
        handleError(err);
      }
    } finally {
      endBusy();
    }
  };

  const executeAuditQuery = async (
    query: AuditQuery,
    cursor: string | undefined,
    nextStack: (string | undefined)[],
  ) => {
    const auditEpoch = ++auditEpochRef.current;
    auditInFlightRef.current = true;
    try {
      await runAction(async (isCurrentSession) => {
        const req: AuditQuery = { ...query };
        if (cursor !== undefined) req.cursor = cursor;
        else delete req.cursor;
        const res = await api.queryAudit(req);
        if (!isCurrentSession() || auditEpoch !== auditEpochRef.current) return;
        setActiveAuditQuery(query);
        setAuditCursorStack(nextStack);
        setAuditResult(res);
        setLastUpdatedAtMs(Date.now());
      });
    } finally {
      if (auditEpoch === auditEpochRef.current) {
        auditInFlightRef.current = false;
      }
    }
  };

  const handleViewAuditForLease = (leaseId: string) => {
    const nextQuery = createDefaultAuditQuery({ category: 'mcp', leaseId });
    setActiveAuditQuery(nextQuery);
    setAuditCursorStack([undefined]);
    setInspectedAuditEvent(null);
    setTab('audit');
    void executeAuditQuery(nextQuery, undefined, [undefined]);
  };

  const handleInspectHistoryId = (id: string) => {
    if (!status?.storage) {
      setNotice({ text: t('storageUninitialized'), tone: 'warn' });
      return;
    }
    const epoch = ++inspectorEpochRef.current;
    const shouldLoadHistory = historyResult === null;
    const historyEpoch = shouldLoadHistory ? ++historyEpochRef.current : historyEpochRef.current;
    setTab('history');
    void runAction(async (isCurrentSession) => {
      const [readOutcome, historyOutcome] = await Promise.allSettled([
        api.readHistory(id),
        shouldLoadHistory ? api.searchHistory(activeQuery) : Promise.resolve(null),
      ]);
      if (!isCurrentSession()) return;

      if (
        shouldLoadHistory &&
        historyOutcome.status === 'fulfilled' &&
        historyOutcome.value !== null &&
        historyEpoch === historyEpochRef.current
      ) {
        setCursorStack([undefined]);
        setHistoryResult(historyOutcome.value);
        lastHistoryWatermarkRef.current = liveViewRef.current.storageWatermark;
      }

      if (epoch !== inspectorEpochRef.current || liveViewRef.current.tab !== 'history') return;

      if (readOutcome.status === 'rejected') {
        const err = readOutcome.reason;
        if (err instanceof ApiError && err.status === 401) {
          throw err;
        }
        setInspectedRecord(null);
        setLayoutResult(null);
        const msg = err instanceof Error ? err.message : String(err);
        setNotice({
          text: msg === 'snapshot-ambiguous' ? `${t('layoutUnavailable')}: ${msg}` : msg,
          tone: msg === 'snapshot-ambiguous' ? 'warn' : 'danger',
        });
        return;
      }

      const readRes = readOutcome.value;
      if (readRes.found && readRes.record) {
        setLayoutResult(null);
        setInspectedRecord(readRes.record);
      } else {
        setInspectedRecord(null);
        setLayoutResult(null);
        setNotice({ text: t('auditReferencedNotFoundNotice'), tone: 'warn' });
      }
    });
  };

  const executeSearch = async (query: HistoryQuery, cursor: string | undefined, nextStack: (string | undefined)[]) => {
    const historyEpoch = ++historyEpochRef.current;
    await runAction(async (isCurrentSession) => {
      const req: HistoryQuery = { ...query };
      if (cursor !== undefined) req.cursor = cursor;
      else delete req.cursor;
      const res = await api.searchHistory(req);
      if (!isCurrentSession() || historyEpoch !== historyEpochRef.current) return;
      setActiveQuery(query);
      setCursorStack(nextStack);
      setHistoryResult(res);
      setLastUpdatedAtMs(Date.now());
      if (cursor === undefined) {
        lastHistoryWatermarkRef.current = liveViewRef.current.storageWatermark;
      }
    });
  };

  const switchLang = (next: Language) => {
    setLang(next);
    persistLanguage(next);
  };

  const handleAutoRefreshChange = (raw: string) => {
    const parsed = parseAutoRefreshMs(raw);
    if (parsed === null) return;
    setAutoRefreshMs(parsed);
    persistAutoRefreshMs(parsed);
  };

  const handleInitKey = () => {
    if (initPollStopRef.current !== null) return;
    void runAction(async (isCurrentSession) => {
      setInitializingKey(true);
      setInitProgress(INITIAL_KEY_PROGRESS);
      let stopped = false;
      let timer: ReturnType<typeof setTimeout> | null = null;
      const stopPolling = () => {
        stopped = true;
        if (timer !== null) {
          clearTimeout(timer);
          timer = null;
        }
      };
      initPollStopRef.current = stopPolling;

      const schedulePoll = () => {
        if (stopped || !isCurrentSession()) return;
        timer = setTimeout(() => {
          timer = null;
          if (stopped || !isCurrentSession()) return;
          void api
            .getStatus({ includePermissions: false })
            .then((res) => {
              if (stopped || !isCurrentSession()) return;
              if (res.status.storageInitProgress) {
                setInitProgress(res.status.storageInitProgress);
              }
            })
            .catch(() => {
              // Best-effort progress poll; primary error handling belongs to initializeKey().
            })
            .finally(() => {
              schedulePoll();
            });
        }, 250);
      };
      schedulePoll();

      try {
        const nextStatus = await api.initializeKey();
        if (!isCurrentSession()) return;
        setStatus(nextStatus);
        setLastUpdatedAtMs(Date.now());
      } finally {
        stopPolling();
        if (initPollStopRef.current === stopPolling) {
          initPollStopRef.current = null;
          if (isCurrentSession()) {
            setInitializingKey(false);
            setInitProgress(null);
          }
        }
      }
    });
  };

  const handleLogin = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!tokenInput.trim()) return;
    setAdminToken(tokenInput);
    setTokenInput('');
    await refreshAll(true);
  };

  const handleSignOut = () => {
    clearSessionState();
    setNotice(null);
  };

  return (
    <div className="chmcp-shell">
      <header className="chmcp-header">
        <div className="chmcp-brand">
          <img src="/icon.svg" alt="" />
          <div>
            <div className="chmcp-brand-title-row">
              <h1>{t('appTitle')}</h1>
              {appInfo ? (
                <div className="chmcp-brand-meta">
                  <span
                    className="chmcp-version-pill chmcp-mono"
                    title={
                      appInfo.buildVersion
                        ? `${t('appBuildLabel')}: ${appInfo.buildVersion}`
                        : undefined
                    }
                  >
                    {appInfo.version.startsWith('v') || appInfo.version.startsWith('V')
                      ? appInfo.version
                      : `v${appInfo.version}`}
                  </span>
                  {appInfo.updateChannel ? (
                    <span
                      className="chmcp-channel-pill"
                      data-channel={appInfo.updateChannel}
                      title={`${t('updateChannelLabel')}: ${t(
                        appInfo.updateChannel === 'canary'
                          ? 'updateChannel_canary'
                          : 'updateChannel_stable',
                      )}`}
                    >
                      {t(
                        appInfo.updateChannel === 'canary'
                          ? 'updateChannel_canary'
                          : 'updateChannel_stable',
                      )}
                    </span>
                  ) : null}
                </div>
              ) : null}
            </div>
            <p className="chmcp-subtitle">{t('appSubtitle')}</p>
          </div>
        </div>
        <div className="chmcp-toolbar">
          <Button
            variant={lang === 'zh' ? 'primary' : 'default'}
            onClick={() => switchLang('zh')}
          >
            中文
          </Button>
          <Button
            variant={lang === 'en' ? 'primary' : 'default'}
            onClick={() => switchLang('en')}
          >
            EN
          </Button>
          {authenticated ? (
            <>
              <div className="chmcp-autorefresh">
                <span className="chmcp-dot" data-tone={autoRefreshMs > 0 ? 'ok' : 'idle'} aria-hidden="true" />
                <select
                  aria-label={t('autoRefreshLabel')}
                  className="chmcp-autorefresh-select"
                  value={String(autoRefreshMs)}
                  onChange={(e) => handleAutoRefreshChange(e.target.value)}
                >
                  {AUTO_REFRESH_OPTIONS.map((ms) => (
                    <option key={ms} value={String(ms)}>
                      {t(AUTO_REFRESH_LABEL_KEY[ms])}
                    </option>
                  ))}
                </select>
                {lastUpdatedAtMs !== null ? (
                  <span
                    className="chmcp-updated-at"
                    title={`${t('lastUpdatedLabel')}: ${formatClockTime(lastUpdatedAtMs)}`}
                  >
                    {formatClockTime(lastUpdatedAtMs)}
                  </span>
                ) : null}
              </div>
              <Button disabled={busy} onClick={() => void refreshAll(false)}>
                {t('refresh')}
              </Button>
              <Button variant="ghost" onClick={handleSignOut}>
                {t('signOut')}
              </Button>
            </>
          ) : null}
        </div>
      </header>

      {notice ? (
        <div className="chmcp-banner" data-tone={notice.tone} role="status">
          <span>{notice.text}</span>
          <Button variant="ghost" onClick={() => setNotice(null)}>
            {t('dismiss')}
          </Button>
        </div>
      ) : null}

      {!authenticated ? (
        <section className="chmcp-card" style={{ maxWidth: 520, margin: '40px auto' }}>
          <h2>{t('authTitle')}</h2>
          <p className="chmcp-muted">{t('authDesc')}</p>
          <form onSubmit={(e) => void handleLogin(e)}>
            <Field id="admin-token" label={t('authTokenLabel')} error={authError}>
              <Input
                type="password"
                value={tokenInput}
                onChange={(e) => setTokenInput(e.target.value)}
                placeholder="admin.token"
              />
            </Field>
            <div className="chmcp-actions">
              <Button type="submit" variant="primary" disabled={busy || !tokenInput.trim()}>
                {t('authSubmit')}
              </Button>
            </div>
          </form>
        </section>
      ) : !status || !permissions ? (
        <div className="chmcp-card">{t('loading')}</div>
      ) : (
        <Tabs.Root
          value={tab}
          onValueChange={(next) => {
            const nextTab = next as TabKey;
            if (tab === 'history' && nextTab !== 'history') {
              inspectorEpochRef.current += 1;
            }
            setTab(nextTab);
            if (nextTab === 'audit' && auditResult === null && !auditInFlightRef.current) {
              void executeAuditQuery(activeAuditQuery, undefined, [undefined]);
            }
            if (
              nextTab === 'history' &&
              status.storage &&
              (historyResult === null ||
                shouldAutoRefreshHistory({
                  tab: nextTab,
                  hasStorage: true,
                  cursorDepth: cursorStack.length,
                  inspectorOpen: inspectedRecord !== null || layoutResult !== null,
                  currentWatermark: storageWatermarkOf(status.storage),
                  lastFetchedWatermark: lastHistoryWatermarkRef.current,
                }))
            ) {
              void executeSearch(activeQuery, undefined, [undefined]);
            }
          }}
        >
          <Tabs.List className="chmcp-tablist">
            <Tabs.Tab value="overview" className="chmcp-tab">
              {t('tabOverview')}
            </Tabs.Tab>
            <Tabs.Tab value="scope" className="chmcp-tab">
              {t('tabScope')}
            </Tabs.Tab>
            <Tabs.Tab value="mcp" className="chmcp-tab">
              {t('tabMcp')}
            </Tabs.Tab>
            <Tabs.Tab value="audit" className="chmcp-tab">
              {t('tabAudit')}
            </Tabs.Tab>
            <Tabs.Tab value="history" className="chmcp-tab">
              {t('tabHistory')}
            </Tabs.Tab>
          </Tabs.List>

          <Tabs.Panel value="overview">
            <OverviewTab
              status={status}
              permissions={permissions}
              dataRoot={dataRoot}
              busy={busy}
              initializingKey={initializingKey}
              initProgress={initProgress}
              t={t}
              onInitKey={handleInitKey}
              onStart={() =>
                void runAction(async () => {
                  setStatus(await api.startCapture(draftScope));
                  setLastUpdatedAtMs(Date.now());
                })
              }
              onPause={() =>
                void runAction(async () => {
                  setStatus(await api.pauseCapture());
                  setLastUpdatedAtMs(Date.now());
                })
              }
              onResume={() =>
                void runAction(async () => {
                  setStatus(await api.resumeCapture());
                  setLastUpdatedAtMs(Date.now());
                })
              }
              onStop={() =>
                void runAction(async () => {
                  setStatus(await api.stopCapture());
                  setLastUpdatedAtMs(Date.now());
                })
              }
              onReloadCollector={() =>
                void runAction(async () => {
                  const res = await api.reloadService('collector');
                  if (res.status) {
                    setStatus(res.status);
                  } else {
                    const statusRes = await api.getStatus({ includePermissions: false });
                    setStatus(statusRes.status);
                  }
                  setLastUpdatedAtMs(Date.now());
                  setNotice({
                    text: res.resumed ? t('reloadCollectorResumed') : t('reloadCollectorDone'),
                    tone: 'info',
                  });
                })
              }
              onRecheckPermissions={() =>
                void runAction(async () => {
                  setPermissions(await api.checkPermissions());
                })
              }
              onPermissionAction={(action) =>
                void runAction(async () => {
                  setPermissions(await api.permissionAction(action));
                })
              }
              pendingOpaqueApps={pendingOpaqueApps}
              onAddVisualFallbackApp={handleAddVisualFallbackApp}
              onDismissOpaqueApps={handleDismissOpaqueApps}
            />
          </Tabs.Panel>

          <Tabs.Panel value="scope">
            <ScopeTab
              status={status}
              permissions={permissions}
              draft={draftScope}
              busy={busy}
              t={t}
              onChangeDraft={(next) => {
                draftTouchedRef.current = true;
                setDraftScope(next);
              }}
              onApplyStart={(next) =>
                void runAction(async (isCurrentSession) => {
                  const currentStatus = (await api.getStatus({ includePermissions: false })).status;
                  if (!isCurrentSession()) return;
                  if (
                    currentStatus.state === 'running' ||
                    currentStatus.state === 'paused' ||
                    currentStatus.state === 'starting'
                  ) {
                    const stoppedStatus = await api.stopCapture();
                    if (!isCurrentSession()) return;
                    setStatus(stoppedStatus);
                    setLastUpdatedAtMs(Date.now());
                  }
                  const nextStatus = await api.startCapture(next);
                  if (!isCurrentSession()) return;
                  draftTouchedRef.current = false;
                  setStatus(nextStatus);
                  if (nextStatus.activeScope) {
                    setDraftScope({
                      ...nextStatus.activeScope,
                      allowedApplicationIds: [...nextStatus.activeScope.allowedApplicationIds],
                      excludedApplicationIds: [...nextStatus.activeScope.excludedApplicationIds],
                      visualFallbackApplicationIds: [...nextStatus.activeScope.visualFallbackApplicationIds],
                      visualOcrLanguages: [...nextStatus.activeScope.visualOcrLanguages],
                    });
                  }
                  setLastUpdatedAtMs(Date.now());
                  setTab('overview');
                })
              }
            />
          </Tabs.Panel>

          <Tabs.Panel value="mcp">
            <McpTab
              leases={leases}
              createdToken={createdToken}
              stdioLauncher={stdioLauncher}
              busy={busy}
              t={t}
              onDismissCreated={() => setCreatedToken(null)}
              onNotify={(text, tone = 'info') => setNotice({ text, tone })}
              onCreateLease={(req: CreateLeaseRequest) =>
                void runAction(async () => {
                  const res = await api.createLease(req);
                  setCreatedToken(res);
                  setLeases(await api.getLeases());
                })
              }
              onRevokeLease={(id: string) =>
                void runAction(async () => {
                  await api.revokeLease(id);
                  setLeases(await api.getLeases());
                })
              }
              onViewAuditForLease={handleViewAuditForLease}
            />
          </Tabs.Panel>

          <Tabs.Panel value="audit">
            <AuditTab
              result={auditResult}
              leases={leases}
              activeQuery={activeAuditQuery}
              inspectedEvent={inspectedAuditEvent}
              canPrevPage={auditCursorStack.length > 1}
              busy={busy}
              t={t}
              onQuery={(query) => {
                setInspectedAuditEvent(null);
                void executeAuditQuery(query, undefined, [undefined]);
              }}
              onPrevPage={() => {
                if (auditCursorStack.length <= 1) return;
                const nextStack = auditCursorStack.slice(0, -1);
                setInspectedAuditEvent(null);
                void executeAuditQuery(activeAuditQuery, nextStack[nextStack.length - 1], nextStack);
              }}
              onNextPage={() => {
                if (!auditResult?.nextCursor) return;
                const nextCursor = auditResult.nextCursor;
                setInspectedAuditEvent(null);
                void executeAuditQuery(activeAuditQuery, nextCursor, [...auditCursorStack, nextCursor]);
              }}
              onSelectEvent={setInspectedAuditEvent}
              onChangeLogLevel={(nextLevel: AuditLogLevel) => {
                const auditEpoch = ++auditEpochRef.current;
                void runAction(async (isCurrentSession) => {
                  await api.setAuditConfig(nextLevel);
                  const req: AuditQuery = { ...activeAuditQuery };
                  delete req.cursor;
                  const refreshed = await api.queryAudit(req);
                  if (!isCurrentSession() || auditEpoch !== auditEpochRef.current) return;
                  setAuditCursorStack([undefined]);
                  setAuditResult(refreshed);
                  setLastUpdatedAtMs(Date.now());
                  setNotice({
                    text: `${t('auditLevelSavedNotice')}: ${nextLevel}`,
                    tone: 'info',
                  });
                });
              }}
              onClearAudit={() => {
                const auditEpoch = ++auditEpochRef.current;
                void runAction(async (isCurrentSession) => {
                  const res = await api.clearAudit();
                  if (!isCurrentSession() || auditEpoch !== auditEpochRef.current) return;
                  setInspectedAuditEvent(null);
                  setAuditCursorStack([undefined]);
                  setAuditResult({
                    events: [],
                    hasMore: false,
                    config: { logLevel: res.status.logLevel },
                    status: res.status,
                  });
                  setLastUpdatedAtMs(Date.now());
                  setNotice({ text: t('auditClearedNotice'), tone: 'info' });
                });
              }}
              onInspectHistoryId={handleInspectHistoryId}
            />
          </Tabs.Panel>

          <Tabs.Panel value="history">
            <HistoryTab
              result={historyResult}
              inspectedRecord={inspectedRecord}
              layoutResult={layoutResult}
              canPrevPage={cursorStack.length > 1}
              busy={busy}
              t={t}
              onSearch={(query) => void executeSearch(query, undefined, [undefined])}
              onPrevPage={() => {
                if (cursorStack.length <= 1) return;
                const nextStack = cursorStack.slice(0, -1);
                void executeSearch(activeQuery, nextStack[nextStack.length - 1], nextStack);
              }}
              onNextPage={() => {
                if (!historyResult?.nextCursor) return;
                const nextCursor = historyResult.nextCursor;
                void executeSearch(activeQuery, nextCursor, [...cursorStack, nextCursor]);
              }}
              onInspect={(eventId) => {
                const epoch = ++inspectorEpochRef.current;
                void runAction(async (isCurrentSession) => {
                  const res = await api.readHistory(eventId);
                  if (!isCurrentSession() || epoch !== inspectorEpochRef.current) return;
                  setLayoutResult(null);
                  setInspectedRecord(res.record);
                });
              }}
              onLoadLayout={(eventId) => {
                const epoch = ++inspectorEpochRef.current;
                void runAction(async (isCurrentSession) => {
                  const res = await api.getHistoryLayout({ eventId, maxNodes: 200 });
                  if (!isCurrentSession() || epoch !== inspectorEpochRef.current) return;
                  setInspectedRecord(null);
                  setLayoutResult(res);
                });
              }}
              onLoadMoreLayout={() => {
                if (!layoutResult?.found || !layoutResult.hasMore || !layoutResult.nextCursor) return;
                const { eventId, snapshotId, nextCursor } = layoutResult;
                const epoch = inspectorEpochRef.current;
                void runAction(async (isCurrentSession) => {
                  const next = await api.getHistoryLayout({ eventId, maxNodes: 200, cursor: nextCursor });
                  if (!isCurrentSession() || epoch !== inspectorEpochRef.current) return;
                  if (!next.found) {
                    setLayoutResult((prev) =>
                      prev?.found && prev.eventId === eventId && prev.snapshotId === snapshotId
                        ? next
                        : prev,
                    );
                    return;
                  }
                  setLayoutResult((prev) =>
                    prev?.found && prev.eventId === eventId && prev.snapshotId === snapshotId
                      ? mergeLayoutPages(prev, next)
                      : prev,
                  );
                });
              }}
              onCloseInspector={() => {
                inspectorEpochRef.current += 1;
                setInspectedRecord(null);
                setLayoutResult(null);
              }}
              onOpenSource={(eventId) =>
                void runAction(async (isCurrentSession) => {
                  const res = await api.openSource({ eventId });
                  if (!isCurrentSession()) return;
                  setNotice({
                    text: `${res.outcome}: ${res.reason}`,
                    tone: res.outcome === 'activated' ? 'info' : 'warn',
                  });
                })
              }
              onForgetOlderThan={(beforeMs) =>
                void runAction(async (isCurrentSession) => {
                  const res = await api.forgetHistory({ beforeMs });
                  const statusRes = await api.getStatus({ includePermissions: false });
                  if (!isCurrentSession()) return;
                  inspectorEpochRef.current += 1;
                  setStatus(statusRes.status);
                  setLastUpdatedAtMs(Date.now());
                  setInspectedRecord(null);
                  setLayoutResult(null);
                  setNotice({
                    text: `${t('forgetDoneSummary')}: -${res.deletedSegments} segments (${res.remainingRecords} remaining)`,
                    tone: 'info',
                  });
                  if (statusRes.status.storage) {
                    const searchRes = await api.searchHistory(activeQuery);
                    if (!isCurrentSession()) return;
                    setCursorStack([undefined]);
                    setHistoryResult(searchRes);
                    lastHistoryWatermarkRef.current = storageWatermarkOf(statusRes.status.storage);
                  } else {
                    setHistoryResult(null);
                    lastHistoryWatermarkRef.current = 'none';
                  }
                })
              }
              onForgetAll={() =>
                void runAction(async (isCurrentSession) => {
                  const res = await api.forgetHistory({ all: true });
                  const statusRes = await api.getStatus({ includePermissions: false });
                  if (!isCurrentSession()) return;
                  inspectorEpochRef.current += 1;
                  setStatus(statusRes.status);
                  setLastUpdatedAtMs(Date.now());
                  setHistoryResult(null);
                  setInspectedRecord(null);
                  setLayoutResult(null);
                  setCursorStack([undefined]);
                  lastHistoryWatermarkRef.current = storageWatermarkOf(statusRes.status.storage);
                  setNotice({
                    text: `${t('forgetDoneSummary')}: -${res.deletedSegments} segments`,
                    tone: 'info',
                  });
                })
              }
            />
          </Tabs.Panel>
        </Tabs.Root>
      )}
    </div>
  );
}
