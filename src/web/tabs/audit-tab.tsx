import * as React from 'react';
import {
  AUDIT_CATEGORIES,
  AUDIT_LOG_LEVELS,
  AUDIT_OUTCOMES,
} from '../../shared/api-types.ts';
import type {
  AuditCategory,
  AuditEvent,
  AuditLogLevel,
  AuditOutcome,
  AuditQuery,
  AuditQueryResult,
  ClientLease,
} from '../../shared/api-types.ts';
import {
  auditToneOf,
  buildAuditQueryFromFilters,
  createDefaultAuditQuery,
  formatAuditOperation,
  isDefaultChatterExcluded,
  summarizeAuditEvent,
} from '../audit-format.ts';
import { formatBytes, formatTime } from '../format.ts';
import type { MessageKey, Translate } from '../i18n.ts';
import { Button, Checkbox, ChoiceCards, Field, Input, Select } from '../ui.tsx';

const LEVEL_KEY: Record<AuditLogLevel, MessageKey> = {
  verbose: 'auditLevel_verbose',
  info: 'auditLevel_info',
  warning: 'auditLevel_warning',
  error: 'auditLevel_error',
};

const CATEGORY_KEY: Record<AuditCategory | 'all', MessageKey> = {
  all: 'auditCat_all',
  mcp: 'auditCat_mcp',
  permission: 'auditCat_permission',
  admin: 'auditCat_admin',
};

const OUTCOME_KEY: Record<AuditOutcome | 'all', MessageKey> = {
  all: 'auditOutcome_all',
  ok: 'auditOutcome_ok',
  unauthorized: 'auditOutcome_unauthorized',
  forbidden: 'auditOutcome_forbidden',
  'invalid-request': 'auditOutcome_invalid_request',
  'not-found': 'auditOutcome_not_found',
  error: 'auditOutcome_error',
};

type AuditTabProps = {
  result: AuditQueryResult | null;
  leases: ClientLease[];
  activeQuery: AuditQuery;
  inspectedEvent: AuditEvent | null;
  canPrevPage: boolean;
  busy: boolean;
  t: Translate;
  onQuery: (query: AuditQuery) => void;
  onPrevPage: () => void;
  onNextPage: () => void;
  onSelectEvent: (event: AuditEvent | null) => void;
  onChangeLogLevel: (level: AuditLogLevel) => void;
  onClearAudit: () => void;
  onInspectHistoryId?: ((id: string) => void) | undefined;
};

function translateCategory(category: AuditCategory, t: Translate): string {
  const key = CATEGORY_KEY[category];
  return (key ? t(key) : undefined) ?? category;
}

function translateOutcome(outcome: AuditOutcome, t: Translate): string {
  const key = OUTCOME_KEY[outcome];
  return (key ? t(key) : undefined) ?? outcome;
}

function renderActorCell(event: AuditEvent, t: Translate): React.ReactNode {
  const actor = event.actor;
  switch (actor.kind) {
    case 'lease':
      return (
        <div>
          <strong>{actor.label}</strong>
          {actor.leaseStatus !== 'active' ? (
            <>
              {' '}
              <span
                className={
                  actor.leaseStatus === 'revoked'
                    ? 'chmcp-badge chmcp-badge--danger'
                    : 'chmcp-badge chmcp-badge--warn'
                }
              >
                {t(`leaseStatus_${actor.leaseStatus}` as MessageKey) ?? actor.leaseStatus}
              </span>
            </>
          ) : null}
          <div className="chmcp-muted chmcp-mono">{actor.leaseId}</div>
        </div>
      );
    case 'admin':
      return <span className="chmcp-badge chmcp-badge--brand">{t('auditActorAdmin')}</span>;
    case 'system':
      return <span className="chmcp-badge">{t('auditActorSystem')}</span>;
    case 'unauthenticated':
      return (
        <div>
          <span className="chmcp-badge chmcp-badge--warn">{t('auditActorUnauth')}</span>
          {actor.tokenFingerprint ? (
            <div className="chmcp-muted chmcp-mono">sha256:{actor.tokenFingerprint}</div>
          ) : null}
        </div>
      );
  }
}

export function AuditTab({
  result,
  leases,
  activeQuery,
  inspectedEvent,
  canPrevPage,
  busy,
  t,
  onQuery,
  onPrevPage,
  onNextPage,
  onSelectEvent,
  onChangeLogLevel,
  onClearAudit,
  onInspectHistoryId,
}: AuditTabProps) {
  const [category, setCategory] = React.useState<AuditCategory | 'all'>(activeQuery.category ?? 'all');
  const [minLevel, setMinLevel] = React.useState<AuditLogLevel | 'all'>(activeQuery.minLevel ?? 'all');
  const [outcome, setOutcome] = React.useState<AuditOutcome | 'all'>(activeQuery.outcome ?? 'all');
  const [leaseId, setLeaseId] = React.useState<string>(activeQuery.leaseId ?? '');
  const [keyword, setKeyword] = React.useState<string>(activeQuery.text ?? '');
  const [hideChatter, setHideChatter] = React.useState<boolean>(() =>
    isDefaultChatterExcluded(activeQuery.excludeRpcMethods),
  );
  const [confirmClear, setConfirmClear] = React.useState(false);
  const detailRef = React.useRef<HTMLElement | null>(null);

  const activeQueryKey = JSON.stringify({
    category: activeQuery.category ?? 'all',
    minLevel: activeQuery.minLevel ?? 'all',
    outcome: activeQuery.outcome ?? 'all',
    leaseId: activeQuery.leaseId ?? '',
    text: activeQuery.text ?? '',
    hideChatter: isDefaultChatterExcluded(activeQuery.excludeRpcMethods),
  });

  React.useEffect(() => {
    setCategory(activeQuery.category ?? 'all');
    setMinLevel(activeQuery.minLevel ?? 'all');
    setOutcome(activeQuery.outcome ?? 'all');
    setLeaseId(activeQuery.leaseId ?? '');
    setKeyword(activeQuery.text ?? '');
    setHideChatter(isDefaultChatterExcluded(activeQuery.excludeRpcMethods));
  }, [activeQueryKey]);

  React.useEffect(() => {
    // Only auto-disarm confirmation if the log was cleared externally; live incoming events must not cancel confirmation.
    if (result?.status.bytes === 0 && result.status.slots === 0) {
      setConfirmClear(false);
    }
  }, [result?.status.bytes, result?.status.slots]);

  React.useEffect(() => {
    if (inspectedEvent && detailRef.current && typeof detailRef.current.scrollIntoView === 'function') {
      const reducedMotion =
        typeof window !== 'undefined' &&
        typeof window.matchMedia === 'function' &&
        window.matchMedia('(prefers-reduced-motion: reduce)').matches;
      detailRef.current.scrollIntoView({
        behavior: reducedMotion ? 'auto' : 'smooth',
        block: 'nearest',
      });
    }
  }, [inspectedEvent?.id]);

  const currentLogLevel: AuditLogLevel | '' = result?.config.logLevel ?? '';
  const status = result?.status ?? null;
  const hasUnlistedLease = leaseId !== '' && !leases.some((l) => l.id === leaseId);

  const handleSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    setConfirmClear(false);
    onQuery(
      buildAuditQueryFromFilters({
        category,
        minLevel,
        outcome,
        leaseId,
        text: keyword,
        hideChatter,
      }),
    );
  };

  const handleReset = () => {
    setConfirmClear(false);
    setCategory('all');
    setMinLevel('all');
    setOutcome('all');
    setLeaseId('');
    setKeyword('');
    setHideChatter(true);
    onQuery(createDefaultAuditQuery());
  };

  return (
    <div>
      <section className="chmcp-card" data-testid="audit-config-card">
        <div className="chmcp-card-header">
          <div>
            <h2>{t('auditConfigTitle')}</h2>
            <p className="chmcp-muted">{t('auditConfigDesc')}</p>
          </div>
          {status ? (
            <span className="chmcp-badge chmcp-mono">
              {formatBytes(status.bytes)} / {formatBytes(status.maxBytes)}
            </span>
          ) : null}
        </div>

        {status ? (
          <dl className="chmcp-stats">
            <div>
              <dt>{t('auditLevelLabel')}</dt>
              <dd className="chmcp-mono">{currentLogLevel}</dd>
            </div>
            <div>
              <dt>{t('sizeLabel')}</dt>
              <dd>{formatBytes(status.bytes)}</dd>
            </div>
            <div>
              <dt>{t('budgetLabel')}</dt>
              <dd>{formatBytes(status.maxBytes)}</dd>
            </div>
            <div>
              <dt>{t('auditSlotsLabel')}</dt>
              <dd>{status.slots}</dd>
            </div>
          </dl>
        ) : null}

        <ChoiceCards
          id="audit-log-level"
          label={t('auditLevelLabel')}
          compact
          disabled={busy || result === null}
          value={currentLogLevel as AuditLogLevel}
          onChange={(next) => {
            if (result && next !== result.config.logLevel) {
              setConfirmClear(false);
              onChangeLogLevel(next);
            }
          }}
          options={AUDIT_LOG_LEVELS.map((lvl) => ({
            value: lvl,
            label: t(LEVEL_KEY[lvl]),
          }))}
        />

        <div className="chmcp-actions">
          {!confirmClear ? (
            <Button variant="danger" disabled={busy || result === null} onClick={() => setConfirmClear(true)}>
              {t('auditClearBtn')}
            </Button>
          ) : (
            <>
              <Button
                variant="danger"
                disabled={busy}
                onClick={() => {
                  setConfirmClear(false);
                  onClearAudit();
                }}
              >
                {t('auditConfirmClearBtn')}
              </Button>
              <Button variant="ghost" disabled={busy} onClick={() => setConfirmClear(false)}>
                {t('auditCancelClearBtn')}
              </Button>
            </>
          )}
        </div>
      </section>

      <section className="chmcp-card" data-testid="audit-list-card">
        <h2>{t('auditListTitle')}</h2>
        <form onSubmit={handleSubmit}>
          <div className="chmcp-search-bar">
            <Field id="audit-category" label={t('auditCategoryLabel')}>
              <Select
                value={category}
                onChange={(e) => setCategory(e.target.value as AuditCategory | 'all')}
              >
                <option value="all">{t(CATEGORY_KEY.all)}</option>
                {AUDIT_CATEGORIES.map((cat) => (
                  <option key={cat} value={cat}>
                    {t(CATEGORY_KEY[cat])}
                  </option>
                ))}
              </Select>
            </Field>

            <Field id="audit-lease" label={t('auditLeaseFilterLabel')}>
              <Select value={leaseId} onChange={(e) => setLeaseId(e.target.value)}>
                <option value="">{t('auditLeaseAll')}</option>
                {hasUnlistedLease ? <option value={leaseId}>{leaseId}</option> : null}
                {leases.map((lease) => (
                  <option key={lease.id} value={lease.id}>
                    {lease.label} ({lease.id.slice(0, 14)})
                  </option>
                ))}
              </Select>
            </Field>

            <Field id="audit-min-level" label={t('auditMinLevelLabel')}>
              <Select
                value={minLevel}
                onChange={(e) => setMinLevel(e.target.value as AuditLogLevel | 'all')}
              >
                <option value="all">{t('auditMinLevel_all')}</option>
                {AUDIT_LOG_LEVELS.map((lvl) => (
                  <option key={lvl} value={lvl}>
                    {lvl}
                  </option>
                ))}
              </Select>
            </Field>

            <Field id="audit-outcome" label={t('auditOutcomeLabel')}>
              <Select
                value={outcome}
                onChange={(e) => setOutcome(e.target.value as AuditOutcome | 'all')}
              >
                <option value="all">{t(OUTCOME_KEY.all)}</option>
                {AUDIT_OUTCOMES.map((out) => (
                  <option key={out} value={out}>
                    {t(OUTCOME_KEY[out])}
                  </option>
                ))}
              </Select>
            </Field>

            <Field id="audit-keyword" label={t('keywordLabel')}>
              <Input
                value={keyword}
                onChange={(e) => setKeyword(e.target.value)}
                placeholder={t('auditKeywordPlaceholder')}
              />
            </Field>
          </div>

          <Checkbox
            id="audit-hide-chatter"
            label={t('auditHideChatterLabel')}
            checked={hideChatter}
            onChange={setHideChatter}
          />

          <div className="chmcp-actions">
            <Button type="submit" variant="primary" disabled={busy}>
              {t('searchBtn')}
            </Button>
            <Button disabled={busy} onClick={handleReset}>
              {t('clearFiltersBtn')}
            </Button>
          </div>
        </form>

        {!result || result.events.length === 0 ? (
          <div className="chmcp-empty">{t('auditEmpty')}</div>
        ) : (
          <>
            <div className="chmcp-table-wrap">
              <table className="chmcp-table">
                <thead>
                  <tr>
                    <th>{t('auditColTime')}</th>
                    <th>{t('auditColLevel')}</th>
                    <th>{t('auditColActor')}</th>
                    <th>{t('auditColAction')}</th>
                    <th>{t('auditColSummary')}</th>
                    <th>{t('colAction')}</th>
                  </tr>
                </thead>
                <tbody>
                  {result.events.map((ev) => {
                    const tone = auditToneOf(ev);
                    const isSelected = inspectedEvent?.id === ev.id;
                    return (
                      <tr
                        key={ev.id}
                        className="chmcp-table-row--selectable"
                        data-selected={isSelected ? '' : undefined}
                        onClick={() => {
                          if (typeof window !== 'undefined' && window.getSelection()?.toString()) {
                            return;
                          }
                          onSelectEvent(isSelected ? null : ev);
                        }}
                      >
                        <td className="chmcp-mono" style={{ whiteSpace: 'nowrap' }}>
                          {formatTime(ev.timeMs)}
                        </td>
                        <td>
                          <span className="chmcp-badge">
                            <span className="chmcp-dot" data-tone={tone} />
                            {ev.level}
                          </span>
                          {ev.outcome !== 'ok' ? (
                            <div style={{ marginTop: 4 }}>
                              <span
                                className={
                                  tone === 'danger'
                                    ? 'chmcp-badge chmcp-badge--danger'
                                    : 'chmcp-badge chmcp-badge--warn'
                                }
                              >
                                {translateOutcome(ev.outcome, t)}
                              </span>
                            </div>
                          ) : null}
                        </td>
                        <td>{renderActorCell(ev, t)}</td>
                        <td className="chmcp-mono">{formatAuditOperation(ev)}</td>
                        <td className="chmcp-layout-list-text">{summarizeAuditEvent(ev)}</td>
                        <td>
                          <Button
                            aria-pressed={isSelected}
                            onClick={(e) => {
                              e.stopPropagation();
                              onSelectEvent(isSelected ? null : ev);
                            }}
                          >
                            {t('auditDetailsBtn')}
                          </Button>
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>

            <div className="chmcp-actions" style={{ justifyContent: 'space-between' }}>
              <Button disabled={busy || !canPrevPage} onClick={onPrevPage}>
                {t('prevPage')}
              </Button>
              <Button disabled={busy || !result.hasMore} onClick={onNextPage}>
                {t('nextPage')}
              </Button>
            </div>
          </>
        )}
      </section>

      {inspectedEvent ? (
        <section ref={detailRef} className="chmcp-card" data-testid="audit-detail-card">
          <div className="chmcp-card-header">
            <div>
              <h2>{t('auditDetailTitle')}</h2>
              <p className="chmcp-muted chmcp-mono">
                {inspectedEvent.id} | {formatTime(inspectedEvent.timeMs)}
              </p>
            </div>
            <Button variant="ghost" onClick={() => onSelectEvent(null)}>
              {t('dismiss')}
            </Button>
          </div>

          <dl className="chmcp-stats">
            <div>
              <dt>{t('auditCategoryLabel')}</dt>
              <dd>{translateCategory(inspectedEvent.category, t)}</dd>
            </div>
            <div>
              <dt>{t('auditColLevel')}</dt>
              <dd className="chmcp-mono">
                {inspectedEvent.level} / {translateOutcome(inspectedEvent.outcome, t)}
              </dd>
            </div>
            <div>
              <dt>{t('auditColAction')}</dt>
              <dd className="chmcp-mono">{formatAuditOperation(inspectedEvent)}</dd>
            </div>
            <div>
              <dt>{t('auditColActor')}</dt>
              <dd>{renderActorCell(inspectedEvent, t)}</dd>
            </div>
            {inspectedEvent.actor.kind === 'lease' ? (
              <div>
                <dt>{t('colScopes')}</dt>
                <dd className="chmcp-mono">{inspectedEvent.actor.scopes.join(', ') || '-'}</dd>
              </div>
            ) : null}
            {inspectedEvent.mcp ? (
              <>
                <div>
                  <dt>{t('auditDetailDuration')}</dt>
                  <dd className="chmcp-mono">{inspectedEvent.mcp.durationMs} ms</dd>
                </div>
                <div>
                  <dt>{t('auditDetailBytes')}</dt>
                  <dd className="chmcp-mono">
                    {formatBytes(inspectedEvent.mcp.responseBytes)}
                    {inspectedEvent.mcp.truncated ? ' (truncated)' : ''}
                  </dd>
                </div>
              </>
            ) : null}
          </dl>

          {inspectedEvent.mcp?.errorMessage ? (
            <div className="chmcp-banner" data-tone="danger">
              <span className="chmcp-mono">
                {inspectedEvent.mcp.errorCode !== undefined ? `[${inspectedEvent.mcp.errorCode}] ` : ''}
                {inspectedEvent.mcp.errorMessage}
              </span>
            </div>
          ) : null}

          {inspectedEvent.mcp?.arguments ? (
            <div>
              <h3>{t('auditDetailArgs')}</h3>
              <pre className="chmcp-pre">{JSON.stringify(inspectedEvent.mcp.arguments, null, 2)}</pre>
            </div>
          ) : null}

          {inspectedEvent.mcp?.resultSummary ? (
            <div>
              <h3>{t('auditDetailResultSummary')}</h3>
              <pre className="chmcp-pre">{JSON.stringify(inspectedEvent.mcp.resultSummary, null, 2)}</pre>
            </div>
          ) : null}

          {inspectedEvent.detail ? (
            <div>
              <h3>{t('auditDetailMeta')}</h3>
              <pre className="chmcp-pre">{JSON.stringify(inspectedEvent.detail, null, 2)}</pre>
            </div>
          ) : null}

          {inspectedEvent.mcp?.referencedIds && inspectedEvent.mcp.referencedIds.length > 0 ? (
            <div>
              <h3>
                {t('auditDetailReferencedIds')} ({inspectedEvent.mcp.referencedIds.length}
                {inspectedEvent.mcp.referencedIdsTotal &&
                inspectedEvent.mcp.referencedIdsTotal > inspectedEvent.mcp.referencedIds.length
                  ? ` / ${inspectedEvent.mcp.referencedIdsTotal}`
                  : ''}
                )
              </h3>
              <p className="chmcp-muted">{t('auditDetailReferencedHint')}</p>
              <div className="chmcp-pill-list">
                {inspectedEvent.mcp.referencedIds.map((refId) =>
                  onInspectHistoryId ? (
                    <button
                      key={refId}
                      type="button"
                      className="chmcp-audit-id-pill chmcp-mono"
                      disabled={busy}
                      onClick={() => onInspectHistoryId(refId)}
                    >
                      {refId}
                    </button>
                  ) : (
                    <span key={refId} className="chmcp-badge chmcp-mono">
                      {refId}
                    </span>
                  ),
                )}
              </div>
            </div>
          ) : null}
        </section>
      ) : null}
    </div>
  );
}
