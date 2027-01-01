import * as React from 'react';
import type {
  PermissionGrantState,
  PermissionStatus,
  ServiceLifecycleState,
  ServiceStatus,
  StorageInitPhase,
  StorageInitProgress,
  StorageRecoveryAction,
} from '../../shared/api-types.ts';
import { formatBytes, formatDurationDays, formatTime } from '../format.ts';
import type { MessageKey, Translate } from '../i18n.ts';
import { computeInitProgressView, INITIAL_KEY_PROGRESS } from '../init-progress.ts';
import { formatServiceReason } from '../service-reason.ts';
import { Button } from '../ui.tsx';

export { formatServiceReason };

type OverviewTabProps = {
  status: ServiceStatus;
  permissions: PermissionStatus;
  dataRoot: string;
  busy: boolean;
  initializingKey: boolean;
  initProgress: StorageInitProgress | null;
  t: Translate;
  onInitKey: () => void;
  onStart: () => void;
  onPause: () => void;
  onResume: () => void;
  onStop: () => void;
  onReloadCollector: () => void;
  onRecheckPermissions: () => void;
  onPermissionAction: (
    action:
      | 'request-accessibility'
      | 'open-accessibility'
      | 'request-input-monitoring'
      | 'open-input-monitoring'
      | 'request-screen-recording'
      | 'open-screen-recording',
  ) => void;
  pendingOpaqueApps?: readonly string[];
  onAddVisualFallbackApp?: (appId: string) => void;
  onDismissOpaqueApps?: () => void;
};

const STATE_KEY: Record<ServiceLifecycleState, MessageKey> = {
  'not-initialized': 'state_not_initialized',
  stopped: 'state_stopped',
  starting: 'state_starting',
  running: 'state_running',
  paused: 'state_paused',
  failed: 'state_failed',
};

const STATE_TONE: Record<ServiceLifecycleState, 'ok' | 'warn' | 'danger' | 'idle'> = {
  'not-initialized': 'warn',
  stopped: 'idle',
  starting: 'warn',
  running: 'ok',
  paused: 'warn',
  failed: 'danger',
};

const PERM_KEY: Record<PermissionGrantState, MessageKey> = {
  granted: 'perm_granted',
  'not-granted': 'perm_not_granted',
  unknown: 'unknown',
  'not-applicable': 'perm_not_applicable',
};

const DESKTOP_KEY: Record<PermissionStatus['desktopStatus'], MessageKey> = {
  unlocked: 'desktop_unlocked',
  locked: 'desktop_locked',
  unknown: 'unknown',
};

const INIT_PHASE_KEY: Record<StorageInitPhase, MessageKey> = {
  key: 'initPhase_key',
  scanning: 'initPhase_scanning',
  loading: 'initPhase_loading',
  evicting: 'initPhase_evicting',
};

const RECOVERY_ACTION_KEY: Record<StorageRecoveryAction, MessageKey> = {
  'truncated-tail': 'recoveryAction_truncated_tail',
  'removed-short-tail': 'recoveryAction_removed_short_tail',
};

export function OverviewTab({
  status,
  permissions,
  dataRoot,
  busy,
  initializingKey,
  initProgress,
  t,
  onInitKey,
  onStart,
  onPause,
  onResume,
  onStop,
  onReloadCollector,
  onRecheckPermissions,
  onPermissionAction,
  pendingOpaqueApps,
  onAddVisualFallbackApp,
  onDismissOpaqueApps,
}: OverviewTabProps) {
  const storage = status.storage;
  const collector = status.collector;
  const isMac = permissions.platform === 'darwin' || status.platform === 'darwin';
  const hasConfiguredVisualApps = (status.activeScope?.visualFallbackApplicationIds?.length ?? 0) > 0;
  const screenRecordingTone: 'ok' | 'warn' | 'idle' =
    permissions.screenRecording === 'granted'
      ? 'ok'
      : isMac && permissions.screenRecording !== 'not-applicable' && hasConfiguredVisualApps
        ? 'warn'
        : 'idle';
  const activeInitProgress = initializingKey
    ? initProgress ?? INITIAL_KEY_PROGRESS
    : status.storageInitProgress ?? null;
  const initView = activeInitProgress ? computeInitProgressView(activeInitProgress) : null;

  return (
    <div>
      {pendingOpaqueApps && pendingOpaqueApps.length > 0 ? (
        <div className="chmcp-banner" role="status" data-testid="opaque-discovery-banner">
          <div>
            <div>{t('opaqueDiscoveryNotice')}</div>
            <div className="chmcp-actions" style={{ marginTop: 8 }}>
              {pendingOpaqueApps.map((appId) => (
                <Button
                  key={appId}
                  disabled={busy}
                  onClick={() => onAddVisualFallbackApp?.(appId)}
                >
                  {t('opaqueDiscoveryAddBtn')}: <span className="chmcp-mono">{appId}</span>
                </Button>
              ))}
            </div>
          </div>
          {onDismissOpaqueApps ? (
            <Button variant="ghost" disabled={busy} onClick={onDismissOpaqueApps}>
              {t('dismiss')}
            </Button>
          ) : null}
        </div>
      ) : null}
      <div className="chmcp-grid-2">
        <section className="chmcp-card">
          <div className="chmcp-card-header">
            <div>
              <h2>{t('serviceStateTitle')}</h2>
              <p className="chmcp-muted">
                {formatServiceReason(
                  status.reason,
                  t,
                  status.state,
                  status.platform,
                  status.collector?.pauseAutoResumable,
                )}
              </p>
            </div>
            <span className="chmcp-badge">
              <span className="chmcp-dot" data-tone={STATE_TONE[status.state]} />
              {t(STATE_KEY[status.state])}
            </span>
          </div>

          <dl className="chmcp-stats">
            <div>
              <dt>{t('platformLabel')}</dt>
              <dd>{status.platform}</dd>
            </div>
            <div>
              <dt>{t('deviceLabel')}</dt>
              <dd className="chmcp-mono">{status.deviceId}</dd>
            </div>
            <div style={{ gridColumn: '1 / -1' }}>
              <dt>{t('dataRootLabel')}</dt>
              <dd className="chmcp-mono">{dataRoot || status.dataRoot}</dd>
            </div>
          </dl>

          <div className="chmcp-actions">
            {status.state === 'not-initialized' ? (
              <Button variant="primary" disabled={busy || activeInitProgress !== null} onClick={onInitKey}>
                {initializingKey || activeInitProgress !== null ? t('initializingKey') : t('initKey')}
              </Button>
            ) : null}
            {(status.state === 'stopped' || status.state === 'failed') ? (
              <Button variant="primary" disabled={busy} onClick={onStart}>
                {t('startCapture')}
              </Button>
            ) : null}
            {status.state === 'running' ? (
              <Button disabled={busy} onClick={onPause}>
                {t('pauseCapture')}
              </Button>
            ) : null}
            {status.state === 'paused' ? (
              <Button variant="primary" disabled={busy} onClick={onResume}>
                {t('resumeCapture')}
              </Button>
            ) : null}
            {(status.state === 'running' || status.state === 'paused' || status.state === 'starting') ? (
              <Button variant="danger" disabled={busy} onClick={onStop}>
                {t('stopCapture')}
              </Button>
            ) : null}
            {status.state !== 'not-initialized' ? (
              <Button disabled={busy} onClick={onReloadCollector}>
                {t('reloadCollector')}
              </Button>
            ) : null}
          </div>

          {activeInitProgress && initView ? (
            <div className="chmcp-init-progress">
              <div className="chmcp-init-progress-head">
                <span aria-live="polite">{t(INIT_PHASE_KEY[initView.phase])}</span>
                {initView.percent !== null ? (
                  <span className="chmcp-init-progress-pct">{initView.percent}%</span>
                ) : null}
              </div>
              <div
                className="chmcp-progress-track"
                role="progressbar"
                aria-label={t('initProgressAria')}
                aria-valuemin={0}
                aria-valuemax={100}
                aria-valuenow={initView.percent ?? undefined}
              >
                <div
                  className={
                    initView.indeterminate
                      ? 'chmcp-progress-fill chmcp-progress-fill--indeterminate'
                      : 'chmcp-progress-fill'
                  }
                  style={initView.indeterminate ? undefined : { width: `${initView.percent ?? 0}%` }}
                />
              </div>
              {activeInitProgress.segmentsTotal > 0 ? (
                <p className="chmcp-muted chmcp-init-progress-meta">
                  {activeInitProgress.segmentsLoaded} / {activeInitProgress.segmentsTotal}{' '}
                  {t('initSegmentsUnit')}
                  {activeInitProgress.bytesTotal > 0
                    ? ` (${formatBytes(activeInitProgress.bytesLoaded)} / ${formatBytes(activeInitProgress.bytesTotal)})`
                    : ''}
                </p>
              ) : null}
            </div>
          ) : null}
        </section>

        <section className="chmcp-card">
          <div className="chmcp-card-header">
            <div>
              <h2>{t('permissionsTitle')}</h2>
              <p className="chmcp-muted">{t('permissionsDesc')}</p>
            </div>
            <Button disabled={busy} onClick={onRecheckPermissions}>
              {t('recheckPermissions')}
            </Button>
          </div>

          <dl className="chmcp-stats">
            <div>
              <dt>{t('permAccessibility')}</dt>
              <dd>
                <span className="chmcp-badge">
                  <span
                    className="chmcp-dot"
                    data-tone={permissions.accessibility === 'granted' ? 'ok' : 'warn'}
                  />
                  {t(PERM_KEY[permissions.accessibility])}
                </span>
              </dd>
            </div>
            <div>
              <dt>{t('permInputMonitoring')}</dt>
              <dd>
                <span className="chmcp-badge">
                  <span
                    className="chmcp-dot"
                    data-tone={permissions.inputMonitoring === 'granted' ? 'ok' : 'idle'}
                  />
                  {t(PERM_KEY[permissions.inputMonitoring])}
                </span>
              </dd>
            </div>
            <div>
              <dt>{t('permScreenRecording')}</dt>
              <dd>
                <span className="chmcp-badge">
                  <span
                    className="chmcp-dot"
                    data-tone={screenRecordingTone}
                  />
                  {t(PERM_KEY[permissions.screenRecording])}
                </span>
              </dd>
            </div>
            <div>
              <dt>{t('desktopStateLabel')}</dt>
              <dd>{t(DESKTOP_KEY[permissions.desktopStatus])}</dd>
            </div>
          </dl>

          {isMac ? (
            <div className="chmcp-actions">
              <Button disabled={busy} onClick={() => onPermissionAction('request-accessibility')}>
                {t('permAccessibility')}: {t('requestPermission')}
              </Button>
              <Button disabled={busy} onClick={() => onPermissionAction('open-accessibility')}>
                {t('permAccessibility')}: {t('openSystemSettings')}
              </Button>
              <Button disabled={busy} onClick={() => onPermissionAction('request-input-monitoring')}>
                {t('permInputMonitoring')}: {t('requestPermission')}
              </Button>
              <Button disabled={busy} onClick={() => onPermissionAction('open-input-monitoring')}>
                {t('permInputMonitoring')}: {t('openSystemSettings')}
              </Button>
              <Button disabled={busy} onClick={() => onPermissionAction('request-screen-recording')}>
                {t('permScreenRecording')}: {t('requestPermission')}
              </Button>
              <Button disabled={busy} onClick={() => onPermissionAction('open-screen-recording')}>
                {t('permScreenRecording')}: {t('openSystemSettings')}
              </Button>
            </div>
          ) : null}
        </section>
      </div>

      <section className="chmcp-card">
        <h2>{t('storageTitle')}</h2>
        {!storage ? (
          <p className="chmcp-muted">{t('storageUninitialized')}</p>
        ) : (
          <dl className="chmcp-stats">
            <div>
              <dt>{t('colStatus')}</dt>
              <dd>{storage.state}</dd>
            </div>
            <div>
              <dt>{t('segmentsLabel')}</dt>
              <dd>{storage.segments}</dd>
            </div>
            <div>
              <dt>{t('recordsLabel')}</dt>
              <dd>{storage.records}</dd>
            </div>
            <div>
              <dt>{t('sizeLabel')}</dt>
              <dd>{formatBytes(storage.bytes)}</dd>
            </div>
            <div>
              <dt>{t('retentionLabel')}</dt>
              <dd>{formatDurationDays(storage.retentionMs)}</dd>
            </div>
            <div>
              <dt>{t('budgetLabel')}</dt>
              <dd>{formatBytes(storage.maxBytes)}</dd>
            </div>
            <div>
              <dt>{t('gapCountsLabel')}</dt>
              <dd>
                exception {storage.counts.gapException} / discarded {storage.counts.gapDiscarded}
              </dd>
            </div>
            <div style={{ gridColumn: '1 / -1' }}>
              <dt>{t('timeRangeLabel')}</dt>
              <dd>
                {storage.retainedTimeRange
                  ? `${formatTime(storage.retainedTimeRange.fromTimeMs)} -> ${formatTime(storage.retainedTimeRange.toTimeMs)}`
                  : '-'}
              </dd>
            </div>
            {storage.lastRecovery ? (
              <div style={{ gridColumn: '1 / -1' }}>
                <dt>{t('lastRecoveryLabel')}</dt>
                <dd className="chmcp-mono">
                  seg #{storage.lastRecovery.segmentSeq}: {t(RECOVERY_ACTION_KEY[storage.lastRecovery.action])} (-
                  {formatBytes(storage.lastRecovery.droppedBytes)}, {formatTime(storage.lastRecovery.recoveredAtMs)})
                </dd>
              </div>
            ) : null}
          </dl>
        )}

        {collector ? (
          <>
            <h3>{t('collectorTitle')}</h3>
            <dl className="chmcp-stats">
              <div>
                <dt>{t('acceptedCountsLabel')}</dt>
                <dd>
                  text {collector.accepted.text} / surface {collector.accepted.surface} / selection{' '}
                  {collector.accepted.selection} / input {collector.accepted.inputText} / activity{' '}
                  {collector.accepted.activity} / menu {collector.accepted.menu} / exception{' '}
                  {collector.accepted.gapsException} / discarded {collector.accepted.gapsDiscarded}
                </dd>
              </div>
              <div>
                <dt>{t('lastExceptionLabel')}</dt>
                <dd className="chmcp-mono">
                  {collector.lastExceptionDiagnostic?.code ?? collector.lastExceptionReason ?? '-'}
                </dd>
              </div>
            </dl>
          </>
        ) : null}
      </section>
    </div>
  );
}
