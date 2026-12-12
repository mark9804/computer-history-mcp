import * as React from 'react';
import type {
  AdapterMode,
  AdapterSummary,
  NormalizedCaptureStartOptions,
  PermissionStatus,
  ServiceStatus,
  VisualOcrLanguage,
} from '../../shared/api-types.ts';
import {
  applicationAllowed,
  BUILT_IN_ADAPTERS,
  defaultCaptureStartOptions,
  isBrowserApplicationId,
  isSystemUiApplicationId,
  MANDATORY_EXCLUDED_APPLICATION_IDS,
  mandatoryApplicationDenied,
  SUPPORTED_VISUAL_OCR_LANGUAGES,
  validApplicationId,
} from '../../shared/app-policy.ts';
import type { MessageKey, Translate } from '../i18n.ts';
import { Button, Checkbox, ChoiceCards, CollapsibleSection, Field, Input, Textarea, Toggle } from '../ui.tsx';

type ScopeTabProps = {
  status: ServiceStatus;
  permissions?: PermissionStatus | null;
  draft: NormalizedCaptureStartOptions;
  onChangeDraft: (next: NormalizedCaptureStartOptions) => void;
  onApplyStart: (next: NormalizedCaptureStartOptions) => void;
  busy: boolean;
  t: Translate;
};

const ADAPTER_MODE_KEY: Record<AdapterMode, MessageKey> = {
  declarative: 'adapterMode_declarative',
  custom: 'adapterMode_custom',
  fallback: 'adapterMode_fallback',
};

const OCR_LANG_KEY: Record<VisualOcrLanguage, MessageKey> = {
  'en-US': 'ocrLang_en_US',
  'zh-Hans': 'ocrLang_zh_Hans',
  'zh-Hant': 'ocrLang_zh_Hant',
  'ja-JP': 'ocrLang_ja_JP',
  'ko-KR': 'ocrLang_ko_KR',
};

function dedupeBundleIds(lines: readonly string[]): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const id of lines) {
    const lower = id.toLowerCase();
    if (!seen.has(lower)) {
      seen.add(lower);
      out.push(id);
    }
  }
  return out;
}

function parseBundleLines(raw: string): string[] {
  const lines = raw
    .split(/[\r\n,]+/)
    .map((s) => s.trim())
    .filter(Boolean);
  return dedupeBundleIds(lines);
}

function sameIdList(a: readonly string[], b: readonly string[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

export function ScopeTab({ status, permissions, draft, onChangeDraft, onApplyStart, busy, t }: ScopeTabProps) {
  const [bundleText, setBundleText] = React.useState<string>(() =>
    (draft.applicationScope === 'allowlist' ? draft.allowedApplicationIds : draft.excludedApplicationIds).join('\n'),
  );
  const [bundleError, setBundleError] = React.useState<string | undefined>(undefined);
  const [visualText, setVisualText] = React.useState<string>(() => draft.visualFallbackApplicationIds.join('\n'));
  const [visualError, setVisualError] = React.useState<string | undefined>(undefined);

  const bundleStateRef = React.useRef({ text: bundleText, error: bundleError });
  bundleStateRef.current = { text: bundleText, error: bundleError };
  const visualStateRef = React.useRef({ text: visualText, error: visualError });
  visualStateRef.current = { text: visualText, error: visualError };

  const activeFilterIds =
    draft.applicationScope === 'allowlist' ? draft.allowedApplicationIds : draft.excludedApplicationIds;

  React.useEffect(() => {
    const { text, error } = bundleStateRef.current;
    if (!error && !sameIdList(parseBundleLines(text), activeFilterIds)) {
      setBundleText(activeFilterIds.join('\n'));
    }
  }, [activeFilterIds]);

  React.useEffect(() => {
    const { text, error } = visualStateRef.current;
    if (!error && !sameIdList(parseBundleLines(text), draft.visualFallbackApplicationIds)) {
      setVisualText(draft.visualFallbackApplicationIds.join('\n'));
    }
  }, [draft.visualFallbackApplicationIds]);

  const syncMode = (mode: 'denylist' | 'allowlist') => {
    const list = mode === 'allowlist' ? draft.allowedApplicationIds : draft.excludedApplicationIds;
    setBundleText(list.join('\n'));
    setBundleError(undefined);
    onChangeDraft({
      ...draft,
      applicationScope: mode,
      allowBrowserContent: mode === 'denylist' ? draft.allowBrowserContent : false,
    });
  };

  const handleBundleTextChange = (raw: string) => {
    setBundleText(raw);
    const lines = raw
      .split(/[\r\n,]+/)
      .map((s) => s.trim())
      .filter(Boolean);
    if (lines.length > 64) {
      setBundleError(t('visualAppsLimitError'));
      return;
    }
    const invalid = lines.find((id) => !validApplicationId(id));
    if (invalid) {
      setBundleError(`${t('invalidBundleIdError')}: ${invalid}`);
      return;
    }
    setBundleError(undefined);
    const deduped = dedupeBundleIds(lines);
    if (draft.applicationScope === 'allowlist') {
      onChangeDraft({ ...draft, allowedApplicationIds: deduped });
    } else {
      onChangeDraft({ ...draft, excludedApplicationIds: deduped });
    }
  };

  const handleVisualTextChange = (raw: string) => {
    setVisualText(raw);
    const lines = raw
      .split(/[\r\n,]+/)
      .map((s) => s.trim())
      .filter(Boolean);
    if (lines.length > 64) {
      setVisualError(t('visualAppsLimitError'));
      return;
    }
    for (const id of lines) {
      if (!validApplicationId(id)) {
        setVisualError(`${t('invalidBundleIdError')}: ${id}`);
        return;
      }
      if (mandatoryApplicationDenied(id)) {
        setVisualError(`${t('visualAppsForbiddenMandatoryError')}: ${id}`);
        return;
      }
      if (isSystemUiApplicationId(id)) {
        setVisualError(`${t('visualAppsForbiddenSystemUiError')}: ${id}`);
        return;
      }
      if (isBrowserApplicationId(id)) {
        setVisualError(`${t('visualAppsForbiddenBrowserError')}: ${id}`);
        return;
      }
    }
    setVisualError(undefined);
    const deduped = dedupeBundleIds(lines);
    onChangeDraft({ ...draft, visualFallbackApplicationIds: deduped });
  };

  const handleQuickAddVisualApp = (appId: string) => {
    const lower = appId.toLowerCase();
    const nextVisual = draft.visualFallbackApplicationIds.some((id) => id.toLowerCase() === lower)
      ? draft.visualFallbackApplicationIds
      : [...draft.visualFallbackApplicationIds, appId];
    if (nextVisual.length > 64) {
      setVisualError(t('visualAppsLimitError'));
      return;
    }
    const nextAllowed =
      draft.applicationScope === 'allowlist' &&
      !draft.allowedApplicationIds.some((id) => id.toLowerCase() === lower)
        ? [...draft.allowedApplicationIds, appId]
        : draft.allowedApplicationIds;
    if (draft.applicationScope === 'allowlist' && nextAllowed.length > 64) {
      setBundleError(t('visualAppsLimitError'));
      return;
    }
    const nextExcluded =
      draft.applicationScope === 'denylist'
        ? draft.excludedApplicationIds.filter((id) => id.toLowerCase() !== lower)
        : draft.excludedApplicationIds;
    setVisualError(undefined);
    setVisualText(nextVisual.join('\n'));
    if (draft.applicationScope === 'allowlist' && !sameIdList(nextAllowed, draft.allowedApplicationIds)) {
      setBundleError(undefined);
      setBundleText(nextAllowed.join('\n'));
    } else if (draft.applicationScope === 'denylist' && !sameIdList(nextExcluded, draft.excludedApplicationIds)) {
      setBundleError(undefined);
      setBundleText(nextExcluded.join('\n'));
    }
    onChangeDraft({
      ...draft,
      allowedApplicationIds: nextAllowed,
      excludedApplicationIds: nextExcluded,
      visualFallbackApplicationIds: nextVisual,
    });
  };

  const handleToggleOcrLanguage = (lang: VisualOcrLanguage, checked: boolean) => {
    const current = new Set<VisualOcrLanguage>(draft.visualOcrLanguages);
    if (checked) {
      if (current.size >= 4) return;
      current.add(lang);
    } else {
      if (current.size <= 1) return;
      current.delete(lang);
    }
    const ordered = SUPPORTED_VISUAL_OCR_LANGUAGES.filter((code) => current.has(code));
    if (ordered.length >= 1 && ordered.length <= 4) {
      onChangeDraft({ ...draft, visualOcrLanguages: ordered });
    }
  };

  const handleReset = () => {
    const defaults = defaultCaptureStartOptions(status.platform);
    const fresh: NormalizedCaptureStartOptions = {
      ...defaults,
      allowedApplicationIds: [...defaults.allowedApplicationIds],
      excludedApplicationIds: [...defaults.excludedApplicationIds],
      visualFallbackApplicationIds: [...defaults.visualFallbackApplicationIds],
      visualOcrLanguages: [...defaults.visualOcrLanguages],
    };
    onChangeDraft(fresh);
    setBundleText(fresh.excludedApplicationIds.join('\n'));
    setBundleError(undefined);
    setVisualText(fresh.visualFallbackApplicationIds.join('\n'));
    setVisualError(undefined);
  };

  const handleSubmit = () => {
    if (bundleError || visualError) return;
    if (draft.applicationScope === 'allowlist' && draft.allowedApplicationIds.length === 0) {
      setBundleError(t('allowlistEmptyError'));
      return;
    }
    onApplyStart(draft);
  };

  const mandatoryIds =
    status.mandatoryExcludedApplicationIds.length > 0
      ? status.mandatoryExcludedApplicationIds
      : MANDATORY_EXCLUDED_APPLICATION_IDS;

  const adapters: readonly AdapterSummary[] =
    status.adapters.length > 0 ? status.adapters : BUILT_IN_ADAPTERS;

  const isActive = status.state === 'running' || status.state === 'paused' || status.state === 'starting';
  const isMac = permissions?.platform === 'darwin' || status.platform === 'darwin';
  const hasVisualApps = draft.visualFallbackApplicationIds.length > 0;
  const discoveredSuggestions = (status.collector?.opaqueApplicationIds ?? []).filter(
    (id) => !draft.visualFallbackApplicationIds.some((existing) => existing.toLowerCase() === id.toLowerCase()),
  );
  const filteredOutVisualApps = hasVisualApps
    ? draft.visualFallbackApplicationIds.filter(
        (id) =>
          !applicationAllowed(
            {
              enabled: true,
              applicationScope: draft.applicationScope,
              allowedApplicationIds: draft.allowedApplicationIds,
              excludedApplicationIds: draft.excludedApplicationIds,
              allowBrowserContent: draft.allowBrowserContent,
            },
            id,
          ),
      )
    : [];

  return (
    <div>
      <section className="chmcp-card">
        <div className="chmcp-card-header">
          <div>
            <h2>{t('scopeCardTitle')}</h2>
            <p className="chmcp-muted">{t('scopeCardDesc')}</p>
          </div>
          <div className="chmcp-actions" style={{ marginTop: 0 }}>
            <Button disabled={busy} onClick={handleReset}>
              {t('resetDefaults')}
            </Button>
            <Button
              variant="primary"
              disabled={busy || status.state === 'not-initialized' || Boolean(bundleError) || Boolean(visualError)}
              onClick={handleSubmit}
            >
              {isActive ? t('applyRestartCapture') : t('saveStartScope')}
            </Button>
          </div>
        </div>

        <ChoiceCards
          id="capture-scope"
          label={t('captureScopeLabel')}
          value={draft.captureScope}
          onChange={(captureScope) => onChangeDraft({ ...draft, captureScope })}
          options={[
            { value: 'focused', label: t('scope_focused') },
            { value: 'region', label: t('scope_region') },
            { value: 'window', label: t('scope_window') },
          ]}
        />

        <h3>{t('channelsTitle')}</h3>
        <Toggle
          id="ch-browser"
          label={t('chBrowser')}
          checked={draft.allowBrowserContent && draft.applicationScope === 'denylist'}
          disabled={draft.applicationScope === 'allowlist'}
          onChange={(allowBrowserContent) => onChangeDraft({ ...draft, allowBrowserContent })}
        />
        <Toggle
          id="ch-ax-compat"
          label={t('chAxCompat')}
          checked={draft.axCompatibility}
          onChange={(axCompatibility) => onChangeDraft({ ...draft, axCompatibility })}
        />
        <Toggle
          id="ch-markers"
          label={t('chTextMarkers')}
          checked={draft.textMarkers}
          onChange={(textMarkers) => onChangeDraft({ ...draft, textMarkers })}
        />
        <Toggle
          id="ch-selection"
          label={t('chSelection')}
          checked={draft.selectionCapture}
          onChange={(selectionCapture) => onChangeDraft({ ...draft, selectionCapture })}
        />
        <Toggle
          id="ch-input-text"
          label={t('chInputText')}
          checked={draft.inputText}
          onChange={(inputText) => onChangeDraft({ ...draft, inputText })}
        />
        <Toggle
          id="ch-input-activity"
          label={t('chInputActivity')}
          checked={draft.inputActivity}
          onChange={(inputActivity) => onChangeDraft({ ...draft, inputActivity })}
        />
        <Toggle
          id="ch-menu-actions"
          label={t('chMenuActions')}
          checked={draft.menuActions}
          onChange={(menuActions) => onChangeDraft({ ...draft, menuActions })}
        />

        <CollapsibleSection title={t('advancedSamplingTitle')}>
          <div className="chmcp-grid-2">
            <Field id="sample-interval" label={t('sampleIntervalLabel')}>
              <Input
                type="number"
                min={1000}
                max={30000}
                step={500}
                value={draft.sampleIntervalMs}
                onChange={(e) => {
                  const n = Number(e.target.value);
                  if (Number.isInteger(n) && n >= 1000 && n <= 30000) {
                    onChangeDraft({ ...draft, sampleIntervalMs: n });
                  }
                }}
              />
            </Field>
            <Field id="max-text-units" label={t('maxTextUnitsLabel')}>
              <Input
                type="number"
                min={256}
                max={8192}
                step={256}
                value={draft.maxTextCodeUnits}
                onChange={(e) => {
                  const n = Number(e.target.value);
                  if (Number.isInteger(n) && n >= 1 && n <= 8192) {
                    onChangeDraft({ ...draft, maxTextCodeUnits: n });
                  }
                }}
              />
            </Field>
            <Field id="max-tree-nodes" label={t('maxTreeNodesLabel')}>
              <Input
                type="number"
                min={1}
                max={96}
                value={draft.maxTreeNodes}
                onChange={(e) => {
                  const n = Number(e.target.value);
                  if (Number.isInteger(n) && n >= 1 && n <= 96) {
                    onChangeDraft({ ...draft, maxTreeNodes: n });
                  }
                }}
              />
            </Field>
          </div>
          <ChoiceCards
            id="text-range"
            label={t('textRangeLabel')}
            compact
            value={draft.textRange}
            onChange={(textRange) => onChangeDraft({ ...draft, textRange })}
            options={[
              { value: 'prefix', label: t('range_prefix') },
              { value: 'visible', label: t('range_visible') },
            ]}
          />
          <ChoiceCards
            id="field-security"
            label={t('fieldSecurityLabel')}
            value={draft.fieldSecurity}
            onChange={(fieldSecurity) => onChangeDraft({ ...draft, fieldSecurity })}
            options={[
              { value: 'denylist', label: t('security_denylist') },
              { value: 'strict', label: t('security_strict') },
            ]}
          />
        </CollapsibleSection>
      </section>

      <section className="chmcp-card">
        <h2>{t('appPolicyTitle')}</h2>
        <ChoiceCards
          id="app-mode"
          label={t('appModeLabel')}
          value={draft.applicationScope}
          onChange={syncMode}
          options={[
            { value: 'denylist', label: t('mode_denylist') },
            { value: 'allowlist', label: t('mode_allowlist') },
          ]}
        />

        <Field
          id="bundle-ids"
          label={draft.applicationScope === 'allowlist' ? t('allowedAppsLabel') : t('excludedAppsLabel')}
          description="com.google.antigravity-ide, com.microsoft.VSCode, com.tencent.qq"
          error={bundleError}
        >
          <Textarea
            value={bundleText}
            onChange={(e) => handleBundleTextChange(e.target.value)}
            placeholder="com.google.antigravity-ide"
          />
        </Field>

        <h3>{t('mandatoryExclusionsTitle')}</h3>
        <p className="chmcp-muted">{t('mandatoryExclusionsDesc')}</p>
        <div className="chmcp-pill-list">
          {mandatoryIds.map((id) => (
            <code key={id} className="chmcp-badge chmcp-mono">
              {id}
            </code>
          ))}
        </div>
      </section>

      <section className="chmcp-card" data-testid="visual-ocr-card">
        <h2>{t('visualOcrTitle')}</h2>
        <p className="chmcp-muted">{t('visualOcrDesc')}</p>

        {discoveredSuggestions.length > 0 ? (
          <div style={{ marginTop: 12 }}>
            <div className="chmcp-label">{t('opaqueDiscoveryQuickAddLabel')}</div>
            <div className="chmcp-actions" style={{ marginTop: 6 }}>
              {discoveredSuggestions.map((appId) => (
                <Button
                  key={appId}
                  disabled={busy}
                  onClick={() => handleQuickAddVisualApp(appId)}
                >
                  + <span className="chmcp-mono">{appId}</span>
                </Button>
              ))}
            </div>
          </div>
        ) : null}

        <Field
          id="visual-fallback-apps"
          label={t('visualAppsLabel')}
          description="org.blenderfoundation.blender, net.maxon.cinema4d, com.adobe.AfterEffects"
          error={visualError}
        >
          <Textarea
            value={visualText}
            onChange={(e) => handleVisualTextChange(e.target.value)}
            placeholder="org.blenderfoundation.blender"
          />
        </Field>

        {hasVisualApps && draft.captureScope !== 'window' ? (
          <div className="chmcp-banner" data-tone="warn" role="status" style={{ marginTop: 12 }}>
            <span>{t('visualRequiresWindowScopeNotice')}</span>
          </div>
        ) : null}
        {hasVisualApps && draft.fieldSecurity !== 'denylist' ? (
          <div className="chmcp-banner" data-tone="warn" role="status" style={{ marginTop: 12 }}>
            <span>{t('visualRequiresDenylistSecurityNotice')}</span>
          </div>
        ) : null}
        {hasVisualApps && isMac && permissions && permissions.screenRecording !== 'granted' ? (
          <div className="chmcp-banner" data-tone="warn" role="status" style={{ marginTop: 12 }}>
            <span>{t('visualRequiresScreenRecordingNotice')}</span>
          </div>
        ) : null}
        {filteredOutVisualApps.length > 0 ? (
          <div className="chmcp-banner" data-tone="warn" role="status" style={{ marginTop: 12 }}>
            <span>
              {t('visualAppFilteredOutNotice')}:{' '}
              <code className="chmcp-mono">{filteredOutVisualApps.join(', ')}</code>
            </span>
          </div>
        ) : null}
        {status.platform === 'win32' ? (
          <p className="chmcp-muted" style={{ marginTop: 8 }}>
            {t('visualPlatformMacOnlyNotice')}
          </p>
        ) : null}

        <h3>{t('visualOcrLanguagesLabel')}</h3>
        <p className="chmcp-muted">{t('visualOcrLanguagesDesc')}</p>
        <div className="chmcp-grid-2" style={{ marginTop: 10 }}>
          {SUPPORTED_VISUAL_OCR_LANGUAGES.map((code) => {
            const checked = draft.visualOcrLanguages.includes(code);
            const disableUncheck = checked && draft.visualOcrLanguages.length <= 1;
            const disableCheck = !checked && draft.visualOcrLanguages.length >= 4;
            return (
              <Checkbox
                key={code}
                id={`visual-ocr-lang-${code.toLowerCase()}`}
                label={t(OCR_LANG_KEY[code])}
                checked={checked}
                disabled={busy || disableUncheck || disableCheck}
                onChange={(nextChecked) => handleToggleOcrLanguage(code, nextChecked)}
              />
            );
          })}
        </div>
      </section>

      <section className="chmcp-card">
        <h2>{t('adaptersTitle')}</h2>
        <p className="chmcp-muted">{t('adaptersDesc')}</p>
        <div className="chmcp-table-wrap">
          <table className="chmcp-table">
            <thead>
              <tr>
                <th>{t('colName')}</th>
                <th>ID</th>
                <th>{t('colMode')}</th>
                <th>{t('colBundles')}</th>
              </tr>
            </thead>
            <tbody>
              {adapters.map((adapter) => (
                <tr key={adapter.id}>
                  <td>{adapter.name}</td>
                  <td>
                    <code>{adapter.id}</code>
                  </td>
                  <td>{t(ADAPTER_MODE_KEY[adapter.mode])}</td>
                  <td>
                    {adapter.bundleIds.length > 0 ? (
                      <div className="chmcp-pill-list" style={{ marginTop: 0 }}>
                        {adapter.bundleIds.map((bid) => (
                          <code key={bid} className="chmcp-badge chmcp-mono">
                            {bid}
                          </code>
                        ))}
                      </div>
                    ) : (
                      <span className="chmcp-muted">{t('adapterFallbackAll')}</span>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </section>
    </div>
  );
}
