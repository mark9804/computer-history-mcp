import assert from 'node:assert/strict';
import test from 'node:test';
import enLocale from '../../locale/en.json' with { type: 'json' };
import zhLocale from '../../locale/zh.json' with { type: 'json' };
import { formatServiceReason } from '../../src/web/service-reason.ts';

type MessageKey = keyof typeof enLocale.ui;

const dictionaries: Record<'en' | 'zh', Record<MessageKey, string>> = {
  en: enLocale.ui,
  zh: zhLocale.ui,
};

function makeTranslator(lang: 'en' | 'zh') {
  const dict = dictionaries[lang];
  return (key: MessageKey) => dict[key];
}

test('formatServiceReason distinguishes auto-resumable darwin desktop locks from latched, non-darwin, and failed states', () => {
  for (const lang of ['en', 'zh'] as const) {
    const t = makeTranslator(lang);

    assert.equal(formatServiceReason('', t, 'paused', 'darwin', true), '');

    // Live darwin desktop lock (auto-resumable) shows auto-resume copy.
    for (const reason of ['screen-locked', 'desktop-lock-transition', 'console-unavailable', 'lock-state-unavailable']) {
      assert.equal(
        formatServiceReason(reason, t, 'paused', 'darwin', true),
        `${t('reason_desktop_locked')} (${reason})`,
      );
      assert.equal(
        formatServiceReason(reason, t, 'paused', 'darwin', undefined),
        `${t('reason_desktop_locked')} (${reason})`,
      );
      // Latched pause (e.g. read-timeout recovery interrupted by screen-locked) shows manual-action copy.
      assert.equal(
        formatServiceReason(reason, t, 'paused', 'darwin', false),
        `${t('reason_desktop_locked_manual')} (${reason})`,
      );
      // Non-darwin platforms show manual-action copy even when paused.
      assert.equal(
        formatServiceReason(reason, t, 'paused', 'win32', true),
        `${t('reason_desktop_locked_manual')} (${reason})`,
      );
      // Failed / stopped states always show manual-action copy.
      assert.equal(
        formatServiceReason(reason, t, 'failed', 'darwin', false),
        `${t('reason_desktop_locked_manual')} (${reason})`,
      );
      assert.equal(
        formatServiceReason(reason, t, 'stopped', 'darwin', false),
        `${t('reason_desktop_locked_manual')} (${reason})`,
      );
    }
  }
});

test('formatServiceReason handles secure-input, read-recovery, latched faults, and non-paused fallbacks', () => {
  for (const lang of ['en', 'zh'] as const) {
    const t = makeTranslator(lang);

    // Transient vs latched vs non-paused secure-input-suppressed.
    assert.equal(
      formatServiceReason('secure-input-suppressed', t, 'paused', 'darwin', true),
      `${t('reason_secure_input')} (secure-input-suppressed)`,
    );
    assert.equal(
      formatServiceReason('secure-input-suppressed', t, 'paused', 'darwin', false),
      `${t('reason_secure_input_latched')} (secure-input-suppressed)`,
    );
    assert.equal(formatServiceReason('secure-input-suppressed', t, 'failed', 'darwin', false), 'secure-input-suppressed');

    // Transient vs latched vs non-paused read-timeout-recovering.
    assert.equal(
      formatServiceReason('read-timeout-recovering', t, 'paused', 'darwin', true),
      `${t('reason_read_recovering')} (read-timeout-recovering)`,
    );
    assert.equal(
      formatServiceReason('read-timeout-recovering', t, 'paused', 'darwin', false),
      `${t('reason_worker_fault')} (read-timeout-recovering)`,
    );
    assert.equal(formatServiceReason('read-timeout-recovering', t, 'failed', 'darwin', false), 'read-timeout-recovering');

    // Owner pause, permissions, latched faults, and unknown codes.
    assert.equal(
      formatServiceReason('user-paused', t, 'paused', 'darwin', false),
      `${t('reason_user_paused')} (user-paused)`,
    );
    assert.equal(
      formatServiceReason('permission-denied', t, 'paused', 'darwin', false),
      `${t('reason_permission_denied')} (permission-denied)`,
    );
    assert.equal(
      formatServiceReason('worker-exit-unconfirmed', t, 'paused', 'darwin', false),
      `${t('reason_worker_fault')} (worker-exit-unconfirmed)`,
    );
    assert.equal(formatServiceReason('custom-unknown-reason', t, 'paused', 'darwin', false), 'custom-unknown-reason');
  }
});
