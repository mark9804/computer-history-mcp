import {
  SUPPORTED_VISUAL_OCR_LANGUAGES,
  type CaptureStartOptions,
  type NormalizedCaptureStartOptions,
  type VisualOcrLanguage,
} from './api-types.ts';
import type { CapturePolicy, Observation } from './protocol/generated.ts';
import {
  BROWSER_APPLICATION_FAMILIES,
  BUILT_IN_ADAPTERS,
  DEFAULT_EXCLUDED_APPLICATION_IDS,
  MANDATORY_EXCLUDED_APPLICATION_IDS,
  PRIVATE_CHROME_EXACT_LABELS,
  PRIVATE_CHROME_INDICATORS,
  PRIVATE_WINDOW_INDICATORS,
  SYSTEM_UI_SKIP_APPLICATION_IDS,
} from './policy/generated-policy.ts';

export {
  BROWSER_APPLICATION_FAMILIES,
  BUILT_IN_ADAPTERS,
  DEFAULT_EXCLUDED_APPLICATION_IDS,
  MANDATORY_EXCLUDED_APPLICATION_IDS,
  PRIVATE_CHROME_EXACT_LABELS,
  PRIVATE_CHROME_INDICATORS,
  PRIVATE_WINDOW_INDICATORS,
  SUPPORTED_VISUAL_OCR_LANGUAGES,
  SYSTEM_UI_SKIP_APPLICATION_IDS,
};
export type { VisualOcrLanguage };

const VISUAL_OCR_LANGUAGE_SET: ReadonlySet<string> = new Set(SUPPORTED_VISUAL_OCR_LANGUAGES);

export const DEFAULT_CAPTURE_START_OPTIONS: Readonly<NormalizedCaptureStartOptions> =
  Object.freeze<NormalizedCaptureStartOptions>({
    applicationScope: 'denylist',
    allowedApplicationIds: [],
    excludedApplicationIds: [...DEFAULT_EXCLUDED_APPLICATION_IDS],
    allowBrowserContent: true,
    fieldSecurity: 'denylist',
    axCompatibility: true,
    textMarkers: true,
    captureScope: 'window',
    maxTreeNodes: 48,
    inputText: true,
    selectionCapture: true,
    inputActivity: true,
    menuActions: true,
    textRange: 'prefix',
    maxTextCodeUnits: 4096,
    sampleIntervalMs: 1000,
    visualFallbackApplicationIds: [],
    visualOcrLanguages: ['en-US'],
  });

function detectRuntimePlatform(): string {
  const proc = (globalThis as { process?: { platform?: unknown } }).process;
  return typeof proc?.platform === 'string' ? proc.platform : 'darwin';
}

export function defaultCaptureStartOptions(
  platform: string = detectRuntimePlatform(),
): Readonly<NormalizedCaptureStartOptions> {
  if (platform === 'win32') {
    return Object.freeze({
      ...DEFAULT_CAPTURE_START_OPTIONS,
      allowedApplicationIds: [],
      excludedApplicationIds: [...DEFAULT_EXCLUDED_APPLICATION_IDS],
      visualFallbackApplicationIds: [],
      visualOcrLanguages: [...DEFAULT_CAPTURE_START_OPTIONS.visualOcrLanguages],
      textMarkers: false,
      inputText: true,
      inputActivity: true,
      menuActions: true,
    });
  }
  return Object.freeze({
    ...DEFAULT_CAPTURE_START_OPTIONS,
    allowedApplicationIds: [],
    excludedApplicationIds: [...DEFAULT_EXCLUDED_APPLICATION_IDS],
    visualFallbackApplicationIds: [],
    visualOcrLanguages: [...DEFAULT_CAPTURE_START_OPTIONS.visualOcrLanguages],
  });
}

export function validApplicationId(id: unknown): id is string {
  return typeof id === 'string' && id.length >= 1 && id.length <= 256 && /^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(id);
}

export function applicationFamilyMatches(id: string, family: string): boolean {
  const value = id.toLowerCase();
  const prefix = family.toLowerCase();
  return value === prefix || value.startsWith(prefix + '.');
}

export function mandatoryApplicationDenied(id: string): boolean {
  return MANDATORY_EXCLUDED_APPLICATION_IDS.some((family) => applicationFamilyMatches(id, family));
}

export function isSystemUiApplicationId(id: string): boolean {
  return SYSTEM_UI_SKIP_APPLICATION_IDS.some((family) => applicationFamilyMatches(id, family));
}

export function isBrowserApplicationId(id: string): boolean {
  return BROWSER_APPLICATION_FAMILIES.some((family) => applicationFamilyMatches(id, family));
}

export const knownBrowser = isBrowserApplicationId;

export const MAX_OPAQUE_DISCOVERY_APPS = 16;

const OPAQUE_MIN_WINDOW_WIDTH_PT = 200;
const OPAQUE_MIN_WINDOW_HEIGHT_PT = 150;
const OPAQUE_MAX_TITLEBAR_TEXT_Y_PT = 44;
const BENIGN_OPAQUE_MISSING_REASONS: ReadonlySet<string> = new Set([
  'bounded-ax-tree',
  'tree-role-unsupported',
]);

export function hasDedicatedBuiltInAdapter(id: string): boolean {
  return BUILT_IN_ADAPTERS.some(
    (adapter) =>
      adapter.mode !== 'fallback' &&
      adapter.bundleIds.some((bundleId) => applicationFamilyMatches(id, bundleId)),
  );
}

/**
 * Pure structural & privacy-gate predicate detecting whether an admitted
 * AX/UIA full-window snapshot comes from an opaque GPU-rendered application
 * eligible for opt-in Layer 1 visual OCR discovery. Mirrors
 * `OpaqueSurfaceClassifier` on macOS without extending Wire v1 or touching pixels.
 */
export function isOpaqueWindowDiscoveryCandidate(
  observation: Observation,
  policy: Pick<
    CapturePolicy,
    | 'enabled'
    | 'allowedApplicationIds'
    | 'applicationScope'
    | 'excludedApplicationIds'
    | 'allowBrowserContent'
    | 'visualFallbackApplicationIds'
  >,
): string | null {
  if (observation.target.kind !== 'resolved') return null;
  if (observation.payload.kind !== 'surface.snapshot') return null;
  const snap = observation.payload;
  if (
    (snap.source !== 'ax.tree' && snap.source !== 'uia.tree') ||
    snap.scope !== 'window' ||
    snap.mode !== 'full' ||
    snap.gate.privateState !== 'normal'
  ) {
    return null;
  }

  const appId = observation.target.identity.applicationId;
  if (
    !validApplicationId(appId) ||
    mandatoryApplicationDenied(appId) ||
    isSystemUiApplicationId(appId) ||
    isBrowserApplicationId(appId) ||
    hasDedicatedBuiltInAdapter(appId) ||
    !applicationAllowed(policy, appId)
  ) {
    return null;
  }
  const lower = appId.toLowerCase();
  if ((policy.visualFallbackApplicationIds ?? []).some((id) => id.toLowerCase() === lower)) {
    return null;
  }

  const windowSize = snap.geometry?.windowSize;
  if (
    !windowSize ||
    !Number.isFinite(windowSize.width) ||
    !Number.isFinite(windowSize.height) ||
    windowSize.width < OPAQUE_MIN_WINDOW_WIDTH_PT ||
    windowSize.height < OPAQUE_MIN_WINDOW_HEIGHT_PT
  ) {
    return null;
  }

  if (
    (snap.coverage.truncated === true && snap.coverage.missingReasons.length === 0) ||
    !snap.coverage.missingReasons.every((reason) => BENIGN_OPAQUE_MISSING_REASONS.has(reason))
  ) {
    return null;
  }

  const nodes = snap.nodes;
  if (nodes.length === 0 || nodes.some((node) => node.focused === true)) {
    return null;
  }
  const isWindowNode = (node: (typeof nodes)[number]): boolean =>
    node.axRole === 'AXWindow';
  const rootWindow =
    nodes.find((node) => node.parentId === undefined && isWindowNode(node)) ??
    (nodes[0] && isWindowNode(nodes[0]) ? nodes[0] : undefined);
  if (!rootWindow) {
    return null;
  }
  const rootText = rootWindow.text?.trim() ?? '';

  for (const node of nodes) {
    if (node.id === rootWindow.id) continue;
    const trimmed = node.text?.trim() ?? '';
    if (trimmed.length === 0) continue;

    // Exclude standard titlebar duplicate static text mirroring the window title.
    if (
      (node.axRole === 'AXStaticText' || (node.axRole === undefined && node.role === 'text')) &&
      (node.bounds === undefined || node.bounds.y <= OPAQUE_MAX_TITLEBAR_TEXT_Y_PT) &&
      rootText.length > 0 &&
      (rootText === trimmed || rootText.startsWith(`${trimmed} (`))
    ) {
      continue;
    }
    return null;
  }

  return appId;
}

export function applicationAllowed(
  policy: Pick<
    CapturePolicy,
    'enabled' | 'allowedApplicationIds' | 'applicationScope' | 'excludedApplicationIds' | 'allowBrowserContent'
  >,
  id: string,
): boolean {
  if (!policy.enabled || !validApplicationId(id) || mandatoryApplicationDenied(id) || isSystemUiApplicationId(id)) {
    return false;
  }
  if (policy.excludedApplicationIds?.some((family) => applicationFamilyMatches(id, family))) return false;
  if (isBrowserApplicationId(id) && !(policy.applicationScope === 'denylist' && policy.allowBrowserContent === true)) {
    return false;
  }
  if (policy.applicationScope === 'denylist') return true;
  if (policy.applicationScope !== undefined && policy.applicationScope !== 'allowlist') return false;
  return policy.allowedApplicationIds.some((allowed) => allowed.toLowerCase() === id.toLowerCase());
}

export function visualFallbackAllowed(
  policy: Pick<
    CapturePolicy,
    | 'enabled'
    | 'allowedApplicationIds'
    | 'applicationScope'
    | 'excludedApplicationIds'
    | 'allowBrowserContent'
    | 'captureScope'
    | 'fieldSecurity'
    | 'visualFallbackApplicationIds'
  >,
  id: string,
): boolean {
  if (
    policy.captureScope !== 'window' ||
    policy.fieldSecurity !== 'denylist' ||
    !applicationAllowed(policy, id) ||
    mandatoryApplicationDenied(id) ||
    isSystemUiApplicationId(id) ||
    isBrowserApplicationId(id)
  ) {
    return false;
  }
  const lower = id.toLowerCase();
  return (policy.visualFallbackApplicationIds ?? []).some((allowed) => allowed.toLowerCase() === lower);
}

export function validApplicationPolicy(
  policy: Pick<
    CapturePolicy,
    | 'allowedApplicationIds'
    | 'applicationScope'
    | 'excludedApplicationIds'
    | 'allowBrowserContent'
    | 'visualFallbackApplicationIds'
    | 'visualOcrLanguages'
  >,
): boolean {
  const mode = policy.applicationScope ?? 'allowlist';
  if (mode !== 'allowlist' && mode !== 'denylist') return false;
  if (policy.excludedApplicationIds !== undefined && !Array.isArray(policy.excludedApplicationIds)) return false;
  if (policy.visualFallbackApplicationIds !== undefined && !Array.isArray(policy.visualFallbackApplicationIds)) {
    return false;
  }
  for (const list of [
    policy.allowedApplicationIds,
    policy.excludedApplicationIds ?? [],
    policy.visualFallbackApplicationIds ?? [],
  ]) {
    if (
      !Array.isArray(list) ||
      list.length > 64 ||
      list.some((id) => !validApplicationId(id)) ||
      new Set(list.map((id) => id.toLowerCase())).size !== list.length
    ) {
      return false;
    }
  }
  if (
    (policy.visualFallbackApplicationIds ?? []).some(
      (id) => mandatoryApplicationDenied(id) || isSystemUiApplicationId(id) || isBrowserApplicationId(id),
    )
  ) {
    return false;
  }
  if (policy.visualOcrLanguages !== undefined) {
    if (
      !Array.isArray(policy.visualOcrLanguages) ||
      policy.visualOcrLanguages.length < 1 ||
      policy.visualOcrLanguages.length > 4 ||
      policy.visualOcrLanguages.some((lang) => typeof lang !== 'string' || !VISUAL_OCR_LANGUAGE_SET.has(lang)) ||
      new Set(policy.visualOcrLanguages).size !== policy.visualOcrLanguages.length
    ) {
      return false;
    }
  }
  if (mode === 'allowlist' && policy.allowedApplicationIds.length === 0) return false;
  return (
    policy.allowBrowserContent === undefined ||
    (typeof policy.allowBrowserContent === 'boolean' && (!policy.allowBrowserContent || mode === 'denylist'))
  );
}

function normalizeAppIdList(raw: unknown, fieldName: string): string[] {
  if (raw === undefined) return [];
  if (!Array.isArray(raw) || raw.length > 64) {
    throw new Error(`invalid-${fieldName}`);
  }
  const seen = new Set<string>();
  const out: string[] = [];
  for (const item of raw) {
    if (!validApplicationId(item)) {
      throw new Error(`invalid-${fieldName}`);
    }
    const lower = item.toLowerCase();
    if (!seen.has(lower)) {
      seen.add(lower);
      out.push(item);
    }
  }
  return out;
}

function normalizeVisualFallbackAppIds(raw: unknown): string[] {
  if (raw === undefined) return [];
  if (!Array.isArray(raw) || raw.length > 64) {
    throw new Error('invalid-capture-options');
  }
  const seen = new Set<string>();
  const out: string[] = [];
  for (const item of raw) {
    if (
      !validApplicationId(item) ||
      mandatoryApplicationDenied(item) ||
      isSystemUiApplicationId(item) ||
      isBrowserApplicationId(item)
    ) {
      throw new Error('invalid-capture-options');
    }
    const lower = item.toLowerCase();
    if (!seen.has(lower)) {
      seen.add(lower);
      out.push(item);
    }
  }
  return out;
}

function normalizeVisualOcrLanguages(
  raw: unknown,
  fallback: readonly VisualOcrLanguage[],
): VisualOcrLanguage[] {
  if (raw === undefined) return [...fallback];
  if (!Array.isArray(raw) || raw.length < 1 || raw.length > 4) {
    throw new Error('invalid-capture-options');
  }
  const seen = new Set<string>();
  const out: VisualOcrLanguage[] = [];
  for (const item of raw) {
    if (typeof item !== 'string' || !VISUAL_OCR_LANGUAGE_SET.has(item) || seen.has(item)) {
      throw new Error('invalid-capture-options');
    }
    seen.add(item);
    out.push(item as VisualOcrLanguage);
  }
  return out;
}

function normalizeBoolean(raw: unknown, fallback: boolean): boolean {
  if (raw === undefined) return fallback;
  if (typeof raw !== 'boolean') throw new Error('invalid-capture-options');
  return raw;
}

function normalizeInt(raw: unknown, fallback: number, min: number, max: number, errorCode: string): number {
  if (raw === undefined) return fallback;
  if (typeof raw !== 'number' || !Number.isSafeInteger(raw) || raw < min || raw > max) {
    throw new Error(errorCode);
  }
  return raw;
}

export function validateCaptureStartOptions(
  input: unknown,
  platform: string = detectRuntimePlatform(),
): NormalizedCaptureStartOptions {
  if (input === null || typeof input !== 'object' || Array.isArray(input)) {
    throw new Error('invalid-capture-options');
  }
  const defaults = defaultCaptureStartOptions(platform);
  const raw = input as CaptureStartOptions & Record<string, unknown>;

  const allowedApplicationIds = normalizeAppIdList(raw.allowedApplicationIds, 'allowed-application-ids');
  const excludedApplicationIds = normalizeAppIdList(
    raw.excludedApplicationIds === undefined ? DEFAULT_EXCLUDED_APPLICATION_IDS : raw.excludedApplicationIds,
    'excluded-application-ids',
  );

  const defaultScope = allowedApplicationIds.length > 0 ? 'allowlist' : 'denylist';
  const applicationScope = raw.applicationScope === undefined ? defaultScope : raw.applicationScope;
  if (applicationScope !== 'allowlist' && applicationScope !== 'denylist') {
    throw new Error('application-allowlist-invalid');
  }
  if (applicationScope === 'allowlist' && allowedApplicationIds.length === 0) {
    throw new Error('application-allowlist-invalid');
  }

  const allowBrowserContent = normalizeBoolean(
    raw.allowBrowserContent,
    applicationScope === 'denylist' ? defaults.allowBrowserContent : false,
  );
  if (allowBrowserContent && applicationScope !== 'denylist') {
    throw new Error('application-allowlist-invalid');
  }

  const fieldSecurity = raw.fieldSecurity === undefined ? defaults.fieldSecurity : raw.fieldSecurity;
  if (fieldSecurity !== 'strict' && fieldSecurity !== 'denylist') {
    throw new Error('invalid-capture-options');
  }

  const captureScope = raw.captureScope === undefined ? defaults.captureScope : raw.captureScope;
  if (captureScope !== 'focused' && captureScope !== 'region' && captureScope !== 'window') {
    throw new Error('invalid-capture-options');
  }

  const textRange = raw.textRange === undefined ? defaults.textRange : raw.textRange;
  if (textRange !== 'prefix' && textRange !== 'visible') {
    throw new Error('text-range-policy-invalid');
  }

  const visualFallbackApplicationIds = normalizeVisualFallbackAppIds(raw.visualFallbackApplicationIds);
  const visualOcrLanguages = normalizeVisualOcrLanguages(raw.visualOcrLanguages, defaults.visualOcrLanguages);

  return {
    applicationScope,
    allowedApplicationIds,
    excludedApplicationIds,
    allowBrowserContent,
    fieldSecurity,
    axCompatibility: normalizeBoolean(raw.axCompatibility, defaults.axCompatibility),
    textMarkers: normalizeBoolean(raw.textMarkers, defaults.textMarkers),
    captureScope,
    maxTreeNodes: normalizeInt(raw.maxTreeNodes, defaults.maxTreeNodes, 1, 96, 'invalid-capture-options'),
    inputText: normalizeBoolean(raw.inputText, defaults.inputText),
    selectionCapture: normalizeBoolean(raw.selectionCapture, defaults.selectionCapture),
    inputActivity: normalizeBoolean(raw.inputActivity, defaults.inputActivity),
    menuActions: normalizeBoolean(raw.menuActions, defaults.menuActions),
    textRange,
    maxTextCodeUnits: normalizeInt(raw.maxTextCodeUnits, defaults.maxTextCodeUnits, 1, 8192, 'text-budget-invalid'),
    sampleIntervalMs: normalizeInt(raw.sampleIntervalMs, defaults.sampleIntervalMs, 1000, 30000, 'sample-interval-invalid'),
    visualFallbackApplicationIds,
    visualOcrLanguages,
  };
}
