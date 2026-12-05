import type { StorageInitPhase, StorageInitProgress } from '../shared/api-types.ts';

export interface InitProgressView {
  phase: StorageInitPhase;
  indeterminate: boolean;
  percent: number | null;
}

export const INITIAL_KEY_PROGRESS: StorageInitProgress = {
  phase: 'key',
  segmentsLoaded: 0,
  segmentsTotal: 0,
  bytesLoaded: 0,
  bytesTotal: 0,
};

export function computeInitProgressView(progress: StorageInitProgress | null): InitProgressView {
  if (!progress || progress.phase === 'key' || progress.phase === 'scanning') {
    return {
      phase: progress?.phase ?? 'key',
      indeterminate: true,
      percent: null,
    };
  }
  if (progress.phase === 'evicting') {
    return {
      phase: 'evicting',
      indeterminate: false,
      percent: 100,
    };
  }
  if (progress.bytesTotal > 0) {
    const pct = Math.round((progress.bytesLoaded / progress.bytesTotal) * 100);
    return {
      phase: 'loading',
      indeterminate: false,
      percent: Math.max(0, Math.min(100, pct)),
    };
  }
  if (progress.segmentsTotal > 0) {
    const pct = Math.round((progress.segmentsLoaded / progress.segmentsTotal) * 100);
    return {
      phase: 'loading',
      indeterminate: false,
      percent: Math.max(0, Math.min(100, pct)),
    };
  }
  return {
    phase: 'loading',
    indeterminate: true,
    percent: null,
  };
}
