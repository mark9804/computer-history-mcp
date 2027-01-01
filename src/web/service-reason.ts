import type en from '../../locale/en.json';
import type { ServiceLifecycleState } from '../shared/api-types.ts';

type ServiceMessageKey = keyof typeof en.ui;
type ServiceTranslate = (key: ServiceMessageKey) => string;

const DESKTOP_LOCK_REASONS: ReadonlySet<string> = new Set([
  'screen-locked',
  'desktop-lock-transition',
  'desktop-unavailable',
  'session-unavailable',
  'console-unavailable',
  'login-incomplete',
  'lock-state-unavailable',
  'desktop-signal-invalid',
  'desktop-session-changed',
  'desktop-session-mismatch',
]);

const SERVICE_REASON_KEY: Readonly<Record<string, ServiceMessageKey>> = {
  'user-paused': 'reason_user_paused',
  'secure-input-suppressed': 'reason_secure_input',
  'secure-input-active': 'reason_secure_input_latched',
  'secure-input-indicated': 'reason_secure_input_latched',
  'read-timeout-recovering': 'reason_read_recovering',
  'permission-denied': 'reason_permission_denied',
  'input-monitoring-required': 'reason_input_monitoring_required',
  'input-monitoring-disabled': 'reason_input_monitoring_disabled',
  'input-monitoring-unavailable': 'reason_input_monitoring_disabled',
  'input-session-boundary-requires-resume': 'reason_worker_fault',
  'read-timeout-exhausted': 'reason_worker_fault',
  'read-timeout-unrecoverable': 'reason_worker_fault',
  'worker-retirement-ack-failed': 'reason_worker_fault',
  'worker-retirement-exit-unconfirmed': 'reason_worker_fault',
  'worker-exit-unconfirmed': 'reason_worker_fault',
};

export function formatServiceReason(
  reason: string,
  t: ServiceTranslate,
  state?: ServiceLifecycleState | undefined,
  platform?: string | undefined,
  pauseAutoResumable?: boolean | undefined,
): string {
  if (!reason) return '';
  if (DESKTOP_LOCK_REASONS.has(reason)) {
    const key: ServiceMessageKey =
      state === 'paused' && platform === 'darwin' && pauseAutoResumable !== false
        ? 'reason_desktop_locked'
        : 'reason_desktop_locked_manual';
    return `${t(key)} (${reason})`;
  }
  const key = SERVICE_REASON_KEY[reason];
  if (!key) return reason;
  if (
    state !== undefined &&
    state !== 'paused' &&
    (key === 'reason_secure_input' || key === 'reason_read_recovering')
  ) {
    return reason;
  }
  if (state === 'paused' && pauseAutoResumable === false) {
    if (key === 'reason_secure_input') {
      return `${t('reason_secure_input_latched')} (${reason})`;
    }
    if (key === 'reason_read_recovering') {
      return `${t('reason_worker_fault')} (${reason})`;
    }
  }
  return `${t(key)} (${reason})`;
}
