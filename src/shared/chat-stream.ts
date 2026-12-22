export type ChatAppFamily = 'wechat' | 'qq';
export type ChatKind = '1on1' | 'group' | 'unknown';
export type ChatRowKind = 'message' | 'divider' | 'system_notice' | 'media_placeholder';
export type ChatSpeakerRole = 'self' | 'other' | 'system' | 'uncertain';

export type ChatAttributionBasis =
  | 'geometry_column'
  | 'composer_exact'
  | 'composer_fuzzy_ime'
  | 'composer_attachment'
  | 'system_first_person'
  | 'quoted_author_anchor'
  | 'active_1on1_no_local_commit'
  | 'insufficient_evidence';

export interface ChatQuote {
  author?: string;
  text: string;
}

export interface HistoryChatStreamRequest {
  applicationId: string;
  fromTimeMs?: number;
  toTimeMs?: number;
  sessionTitle?: string;
  maxMessagesPerSession?: number;
  maxSessions?: number;
}

export interface NormalizedHistoryChatStreamRequest {
  applicationId: string;
  fromTimeMs?: number;
  toTimeMs?: number;
  sessionTitle?: string;
  maxMessagesPerSession: number;
  maxSessions: number;
}

export interface ProjectedChatItem {
  index: number;
  kind: ChatRowKind;
  text: string;
  quote?: ChatQuote;
  speakerRole: ChatSpeakerRole;
  speakerName: string | null;
  attributionBasis: ChatAttributionBasis;
  firstSeenMs: number;
  lastSeenMs: number;
  appearedLive: boolean;
  sourceEventId: string;
}

export interface UnsentComposerDraft {
  text: string;
  lastObservedMs: number;
  sourceEventId: string;
}

export interface ChatCoverageGap {
  fromTimeMs: number;
  toTimeMs: number;
  kind: 'collector_gap' | 'viewport_discontinuity' | 'session_switch';
  detail: string;
}

export interface ProjectedChatSession {
  sessionTitle: string;
  chatKind: ChatKind;
  memberCount?: number;
  selfNickname?: string;
  frameCount: number;
  firstObservedMs: number;
  lastObservedMs: number;
  items: ProjectedChatItem[];
  unsentDraft: UnsentComposerDraft | null;
  coverageGaps: ChatCoverageGap[];
}

export interface ChatStreamProjectionStats {
  inputObservations: number;
  surfaceFramesTotal: number;
  chatFramesAccepted: number;
  nonChatFramesSkipped: number;
  budgetStarvedFrames: number;
  sessionsReconstructed: number;
  scanTruncated: boolean;
}

export interface HistoryChatStreamResult {
  source: 'encrypted-history';
  untrustedData: true;
  supported: boolean;
  applicationId: string;
  appFamily: ChatAppFamily | null;
  truncated: boolean;
  truncationReason?: string;
  stats: ChatStreamProjectionStats;
  sessions: ProjectedChatSession[];
}
