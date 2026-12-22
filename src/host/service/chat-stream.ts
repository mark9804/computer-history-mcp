import { Buffer } from 'node:buffer';
import type {
  ChatAppFamily,
  ChatAttributionBasis,
  ChatCoverageGap,
  ChatKind,
  ChatQuote,
  ChatRowKind,
  ChatSpeakerRole,
  ChatStreamProjectionStats,
  HistoryChatStreamRequest,
  HistoryChatStreamResult,
  NormalizedHistoryChatStreamRequest,
  ProjectedChatItem,
  ProjectedChatSession,
  UnsentComposerDraft,
} from '../../shared/chat-stream.ts';
import { classifyGap } from '../../shared/gap-classification.ts';
import type { Observation, SurfaceBounds, SurfaceNode, SurfaceSnapshot } from '../../shared/protocol/generated.ts';

export const HISTORY_CHAT_STREAM_MAX_BYTES = 56_000;
export const MAX_CHAT_STREAM_SCAN_RECORDS = 5_000;

const DEFAULT_MAX_MESSAGES_PER_SESSION = 120;
const MAX_ALLOWED_MESSAGES_PER_SESSION = 500;
const DEFAULT_MAX_SESSIONS = 10;
const MAX_ALLOWED_SESSIONS = 25;
const MAX_TAPE_ENTRIES_PER_SESSION = 2_000;
const MAX_GAPS_PER_SESSION = 64;
const MAX_LEVENSHTEIN_CHARS = 512;
const MAX_LEVENSHTEIN_EVALS = 128;

export type HistoryChatStreamErrorCode = 'invalid-chat-stream-query';

export class HistoryChatStreamError extends Error {
  readonly code: HistoryChatStreamErrorCode;

  constructor(code: HistoryChatStreamErrorCode) {
    super(code);
    this.name = 'HistoryChatStreamError';
    this.code = code;
  }
}

export interface ProjectChatStreamOptions {
  maxBytes?: number;
  scanTruncated?: boolean;
}

interface ExtractedChatRow {
  kind: ChatRowKind;
  rawText: string;
  normKey: string;
  heightBucket: number;
  y: number;
  height: number;
  geomRole?: 'self' | 'other' | 'center';
  explicitAuthor?: string;
  quote?: ChatQuote;
  firstPersonNotice?: boolean;
  isShortSingleLine?: boolean;
}

interface ExtractedChatFrame {
  eventId: string;
  snapshotId: string;
  eventTimeMs: number;
  appFamily: ChatAppFamily;
  sessionKey: string;
  sessionTitle: string;
  chatKindHint: ChatKind;
  memberCount?: number;
  selfNicknameHint?: string;
  composerText?: string;
  composerFocused: boolean;
  truncated: boolean;
  rows: ExtractedChatRow[];
}

interface TapeEntry {
  kind: ChatRowKind;
  text: string;
  normKey: string;
  height: number;
  geomRole?: 'self' | 'other' | 'center';
  explicitAuthor?: string;
  quote?: ChatQuote;
  firstPersonNotice: boolean;
  isShortSingleLine: boolean;
  wechatGroupOtherHeader: boolean;
  firstSeenMs: number;
  lastSeenMs: number;
  appearedLive: boolean;
  sourceEventId: string;
  speakerRole: ChatSpeakerRole;
  speakerName: string | null;
  attributionBasis: ChatAttributionBasis;
}

interface ComposerCommit {
  sessionKey: string;
  draftText: string;
  hadAttachment: boolean;
  trailingKeys: string;
  startMs: number;
  clearMs: number;
  sawReturn: boolean;
  claimedText: boolean;
  claimedAttachment: boolean;
}

interface SessionComposerState {
  episodeStartMs: number | null;
  latestNonEmptyText: string;
  lastNonEmptyMs: number;
  lastNonEmptyEventId: string;
  hadAttachment: boolean;
  trailingKeys: string;
  sawReturnAtMs: number | null;
  currentlyNonEmpty: boolean;
}

interface SessionBucket {
  sessionKey: string;
  sessionTitle: string;
  chatKindHint: ChatKind;
  memberCount?: number;
  selfNickname?: string;
  frameCount: number;
  firstObservedMs: number;
  lastObservedMs: number;
  lastNonEmptyFrameMs: number | null;
  tape: TapeEntry[];
  tapeTrimmed: boolean;
  gaps: ChatCoverageGap[];
  hasExplicitGroupSignal: boolean;
}

const ALLOWED_REQUEST_KEYS: readonly string[] = [
  'applicationId',
  'fromTimeMs',
  'toTimeMs',
  'sessionTitle',
  'maxMessagesPerSession',
  'maxSessions',
];

const WECHAT_APP_IDS = new Set(['com.tencent.xinwechat', 'wechat.exe', 'weixin.exe']);
const QQ_APP_IDS = new Set(['com.tencent.qq', 'qq.exe']);

const TIME_DIVIDER_RE =
  /^(?:(?:\d{4}年)?(?:\d{1,2}月\d{1,2}日(?:\s*(?:星期|周)[一二三四五六日天])?|\d{1,2}\/\d{1,2}|今天|昨天|前天|(?:星期|周)[一二三四五六日天]|Yesterday|Today)\s+)?([01]?\d|2[0-3]):([0-5]\d)$/iu;

const FIRST_PERSON_NOTICE_RE =
  /^你(?:撤回了一条消息(?:\s*重新编辑)?|拍了拍[^？?!！，,。]{1,40}|邀请[^？?!！，,。]{1,60}加入了群聊|修改群名为[“"][^”"]+[”"]|已添加了[^？?!！]{1,40}，现在可以开始聊天了|通过扫描[^？?!！，,。]{1,60}加入(?:了)?群聊|把[^？?!！，,。]{1,40}移出了群聊)$/u;

// Disjoint-class DFA for WeChat custom first-person pat notices, e.g. `我拍了拍 "Alice" 的肩膀`.
const FIRST_PERSON_PAT_QUOTE_RE = /^我拍了拍\s*[“"][^”"]{1,40}[”"][^”"？?]{0,40}$/u;

const GENERAL_SYSTEM_NOTICE_RE =
  /^(?!你)(?:[“"][^”"]{1,40}[”"]|[^“"？?!！，,。\s]{1,24})(?:撤回了一条消息|拍了拍[^？?!！，,。]{1,40}|邀请[^？?!！，,。]{1,60}加入了群聊|修改群名为[“"][^”"]+[”"]|加入了群聊)$/u;

const STATIC_SYSTEM_NOTICES = new Set([
  '以下是新消息',
  '以上是打招呼的内容',
  '你们已经成为好友，现在可以开始聊天了',
]);

const MEMBER_COUNT_ONLY_RE = /^\((\d{1,9})\)$/;
const QQ_ROLE_BADGES = new Set(['群主', '管理员']);
const QQ_REACTION_COUNT_RE = /^\d{1,3}$/;
const QQ_CENTERED_OVERLAY_TEXTS = new Set([
  '以文件形式发送',
  '保留格式与文件名，便于识别和管理。',
  '以图片形式发送',
  '支持图文混排，辅助表达更清晰。',
]);

const MEDIA_PLACEHOLDERS: ReadonlyMap<string, string> = new Map([
  ['图片', '图片'],
  ['[图片]', '图片'],
  ['动画表情', '动画表情'],
  ['[动画表情]', '动画表情'],
  ['视频', '视频'],
  ['[视频]', '视频'],
  ['语音', '语音'],
  ['[语音]', '语音'],
  ['[文件]', '文件'],
  ['文件', '文件'],
  ['聊天记录', '聊天记录'],
  ['[聊天记录]', '聊天记录'],
]);

function rejectQuery(): never {
  throw new HistoryChatStreamError('invalid-chat-stream-query');
}

function isPlainObject(value: unknown, allowedKeys: readonly string[]): value is Record<string, unknown> {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
  const proto = Object.getPrototypeOf(value);
  if (proto !== Object.prototype && proto !== null) return false;
  return Reflect.ownKeys(value).every((key) => {
    if (typeof key !== 'string' || !allowedKeys.includes(key)) return false;
    const desc = Object.getOwnPropertyDescriptor(value, key);
    return !!desc && 'value' in desc && desc.enumerable === true;
  });
}

function isWellFormedString(value: unknown, minLen: number, maxLen: number): value is string {
  return (
    typeof value === 'string' &&
    value.length >= minLen &&
    value.length <= maxLen &&
    value.isWellFormed()
  );
}

function isSafeInt(value: unknown, min: number, max: number): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= min && value <= max;
}

export function normalizeHistoryChatStreamRequest(input: unknown): NormalizedHistoryChatStreamRequest {
  if (!isPlainObject(input, ALLOWED_REQUEST_KEYS)) rejectQuery();

  if (!isWellFormedString(input.applicationId, 1, 200) || input.applicationId.trim().length === 0) {
    rejectQuery();
  }
  const applicationId = input.applicationId.trim();

  let fromTimeMs: number | undefined;
  if (Object.hasOwn(input, 'fromTimeMs') && input.fromTimeMs !== undefined) {
    if (!isSafeInt(input.fromTimeMs, 0, Number.MAX_SAFE_INTEGER)) rejectQuery();
    fromTimeMs = input.fromTimeMs;
  }

  let toTimeMs: number | undefined;
  if (Object.hasOwn(input, 'toTimeMs') && input.toTimeMs !== undefined) {
    if (!isSafeInt(input.toTimeMs, 0, Number.MAX_SAFE_INTEGER)) rejectQuery();
    toTimeMs = input.toTimeMs;
  }

  if (fromTimeMs !== undefined && toTimeMs !== undefined && fromTimeMs > toTimeMs) {
    rejectQuery();
  }

  let sessionTitle: string | undefined;
  if (Object.hasOwn(input, 'sessionTitle') && input.sessionTitle !== undefined) {
    if (!isWellFormedString(input.sessionTitle, 0, 200)) rejectQuery();
    const trimmed = input.sessionTitle.trim();
    if (trimmed.length > 0) sessionTitle = trimmed;
  }

  let maxMessagesPerSession = DEFAULT_MAX_MESSAGES_PER_SESSION;
  if (Object.hasOwn(input, 'maxMessagesPerSession') && input.maxMessagesPerSession !== undefined) {
    if (!isSafeInt(input.maxMessagesPerSession, 1, MAX_ALLOWED_MESSAGES_PER_SESSION)) rejectQuery();
    maxMessagesPerSession = input.maxMessagesPerSession;
  }

  let maxSessions = DEFAULT_MAX_SESSIONS;
  if (Object.hasOwn(input, 'maxSessions') && input.maxSessions !== undefined) {
    if (!isSafeInt(input.maxSessions, 1, MAX_ALLOWED_SESSIONS)) rejectQuery();
    maxSessions = input.maxSessions;
  }

  return {
    applicationId,
    ...(fromTimeMs !== undefined ? { fromTimeMs } : {}),
    ...(toTimeMs !== undefined ? { toTimeMs } : {}),
    ...(sessionTitle !== undefined ? { sessionTitle } : {}),
    maxMessagesPerSession,
    maxSessions,
  };
}

export function resolveChatAppFamily(applicationId: string): ChatAppFamily | null {
  const normalized = applicationId.trim().toLowerCase();
  if (WECHAT_APP_IDS.has(normalized)) return 'wechat';
  if (QQ_APP_IDS.has(normalized)) return 'qq';
  return null;
}

function parseTimeDivider(raw: string): string | null {
  const trimmed = raw.trim();
  if (trimmed.length === 0 || trimmed.length > 32 || trimmed.includes('\n')) return null;
  const match = TIME_DIVIDER_RE.exec(trimmed);
  if (!match) return null;
  const hours = match[1]!.padStart(2, '0');
  const minutes = match[2]!;
  return `${hours}:${minutes}`;
}

function classifySystemNotice(raw: string): { isNotice: boolean; firstPerson: boolean } {
  const trimmed = raw.trim();
  if (trimmed.length === 0 || trimmed.length > 96 || trimmed.includes('\n')) {
    return { isNotice: false, firstPerson: false };
  }
  if (FIRST_PERSON_NOTICE_RE.test(trimmed) || FIRST_PERSON_PAT_QUOTE_RE.test(trimmed)) {
    return { isNotice: true, firstPerson: true };
  }
  if (STATIC_SYSTEM_NOTICES.has(trimmed) || GENERAL_SYSTEM_NOTICE_RE.test(trimmed)) {
    return { isNotice: true, firstPerson: false };
  }
  return { isNotice: false, firstPerson: false };
}

function classifyMediaPlaceholder(raw: string): string | null {
  return MEDIA_PLACEHOLDERS.get(raw.trim()) ?? null;
}

function visualCols(text: string): number {
  let cols = 0;
  for (const ch of text) {
    const code = ch.codePointAt(0) ?? 0;
    cols += code > 0x2e80 ? 2 : 1;
  }
  return cols;
}

function normalizeMessageText(text: string): string {
  return text.replace(/\uFFFC/g, '').replace(/\r\n/g, '\n').trim();
}

function isEmptyComposer(text: string | undefined): boolean {
  if (text === undefined) return true;
  if (text.includes('\uFFFC')) return false;
  return text.replace(/[\r\n]/g, '').trim().length === 0;
}

function normalizeSessionKey(title: string): string {
  return title.trim().replace(/\s+/g, ' ');
}

function isHorizontalSpace(ch: string): boolean {
  return ch !== '\n' && ch !== '\r' && ch.trim().length === 0;
}

// Linear O(n) parser replacing WECHAT_QUOTE_RE to avoid polynomial backtracking.
function parseWeChatQuote(text: string): { body: string; quote: ChatQuote } | null {
  const marker = '\n引用';
  let searchFrom = 0;
  while (searchFrom < text.length) {
    const pos = text.indexOf(marker, searchFrom);
    if (pos === -1) return null;
    const afterMarker = pos + marker.length;
    const rawLineEnd = text.indexOf('\n', afterMarker);
    const lineEnd = rawLineEnd === -1 ? text.length : rawLineEnd;
    const headerLine = text.slice(afterMarker, lineEnd);

    // Next '\n引用' cannot start before lineEnd because headerLine contains no '\n'.
    searchFrom = lineEnd;

    if (headerLine.length === 0 || !isHorizontalSpace(headerLine[0]!)) {
      continue;
    }
    let authorStart = 1;
    while (authorStart < headerLine.length && isHorizontalSpace(headerLine[authorStart]!)) {
      authorStart++;
    }

    const tag = '的消息';
    let tagSearch = authorStart;
    while (tagSearch < headerLine.length) {
      const tagIdx = headerLine.indexOf(tag, tagSearch);
      if (tagIdx === -1) break;
      let colonIdx = tagIdx + tag.length;
      while (colonIdx < headerLine.length && isHorizontalSpace(headerLine[colonIdx]!)) {
        colonIdx++;
      }
      const colonChar = colonIdx < headerLine.length ? headerLine[colonIdx] : undefined;
      if (colonChar === ':' || colonChar === '：') {
        const author = headerLine.slice(authorStart, tagIdx).trim();
        if (author.length === 0) {
          tagSearch = colonIdx + 1;
          continue;
        }
        const quotedText = text.slice(afterMarker + colonIdx + 1).trim();
        if (quotedText.length > 0) {
          return {
            body: text.slice(0, pos).trim(),
            quote: { author, text: quotedText },
          };
        }
        tagSearch = colonIdx + 1;
        continue;
      }
      // Monotonic advance: colonIdx >= tagIdx + tag.length, so skipped spaces are never re-scanned.
      tagSearch = colonIdx;
    }
  }
  return null;
}

// Linear O(n) parser replacing MEMBER_COUNT_SUFFIX_RE to avoid polynomial backtracking.
function stripTrailingMemberCount(text: string): { title: string; memberCount: number } | null {
  if (!text.endsWith(')')) return null;
  const openIdx = text.lastIndexOf('(');
  if (openIdx <= 0) return null;
  const digits = text.slice(openIdx + 1, -1);
  if (digits.length === 0 || digits.length > 9) return null;
  for (let i = 0; i < digits.length; i++) {
    const code = digits.charCodeAt(i);
    if (code < 0x30 || code > 0x39) return null;
  }
  const title = text.slice(0, openIdx).trim();
  if (title.length === 0) return null;
  return { title, memberCount: Number.parseInt(digits, 10) };
}

function makeRowFromText(
  raw: string,
  y: number,
  height: number,
  extra: {
    geomRole?: 'self' | 'other' | 'center';
    explicitAuthor?: string;
    quote?: ChatQuote;
    parseWeChatQuote?: boolean;
  } = {},
): ExtractedChatRow {
  const trimmed = raw.trim();
  const hasBubbleAttribution =
    extra.geomRole === 'self' || extra.geomRole === 'other' || extra.explicitAuthor !== undefined;
  const dividerTime = !hasBubbleAttribution && extra.quote === undefined ? parseTimeDivider(trimmed) : null;
  if (dividerTime !== null) {
    return {
      kind: 'divider',
      rawText: trimmed,
      normKey: `divider:${dividerTime}`,
      heightBucket: 0,
      y,
      height,
      geomRole: extra.geomRole ?? 'center',
    };
  }

  const mediaLabel = extra.quote === undefined ? classifyMediaPlaceholder(trimmed) : null;
  if (mediaLabel !== null) {
    const heightBucket = Math.max(1, Math.round(height / 20));
    return {
      kind: 'media_placeholder',
      rawText: `[${mediaLabel}]`,
      normKey: `media:${mediaLabel}:h${heightBucket}`,
      heightBucket,
      y,
      height,
      ...(extra.geomRole !== undefined ? { geomRole: extra.geomRole } : {}),
      ...(extra.explicitAuthor !== undefined ? { explicitAuthor: extra.explicitAuthor } : {}),
    };
  }

  const notice =
    !hasBubbleAttribution && extra.quote === undefined
      ? classifySystemNotice(trimmed)
      : { isNotice: false, firstPerson: false };
  if (notice.isNotice) {
    return {
      kind: 'system_notice',
      rawText: trimmed,
      normKey: `sys:${trimmed}`,
      heightBucket: 0,
      y,
      height,
      firstPersonNotice: notice.firstPerson,
      ...(extra.geomRole !== undefined ? { geomRole: extra.geomRole } : {}),
    };
  }

  let body = trimmed;
  let quote = extra.quote;
  if (quote === undefined && extra.parseWeChatQuote) {
    const parsedQuote = parseWeChatQuote(trimmed);
    if (parsedQuote !== null) {
      body = parsedQuote.body;
      quote = parsedQuote.quote;
    }
  }

  const quoteKey = quote ? `|q:${quote.author ?? ''}:${quote.text.slice(0, 64)}` : '';
  const isShortSingleLine = !body.includes('\n') && quote === undefined && visualCols(body) <= 24;
  return {
    kind: 'message',
    rawText: body,
    normKey: `msg:${body}${quoteKey}`,
    heightBucket: 0,
    y,
    height,
    isShortSingleLine,
    ...(extra.geomRole !== undefined ? { geomRole: extra.geomRole } : {}),
    ...(extra.explicitAuthor !== undefined ? { explicitAuthor: extra.explicitAuthor } : {}),
    ...(quote !== undefined ? { quote } : {}),
  };
}

// Stage 1A: WeChat (macOS Qt + Windows Qt/DuiLib canonical AXList layout)
function extractWeChatFrame(obs: Observation, snap: SurfaceSnapshot): ExtractedChatFrame | null {
  const nodes = snap.nodes;
  const listNode = nodes.find((n) => (n.axRole ?? n.role) === 'AXList');
  if (!listNode) return null;

  const composerNode = nodes.find(
    (n) => n.role === 'editable' || n.axRole === 'AXTextArea' || n.axRole === 'AXTextField',
  );

  // Locate session header AXStaticText outside AXList (above list top when bounds exist).
  const titleNode = nodes.find((n) => {
    if (n.id === listNode.id || n.parentId === listNode.id || n.id === composerNode?.id) return false;
    if (n.role !== 'text' && n.axRole !== 'AXStaticText') return false;
    if (!n.text || n.text.trim().length === 0) return false;
    if (n.bounds && listNode.bounds) {
      if (n.bounds.y >= listNode.bounds.y + 16) return false;
      if (n.bounds.width >= listNode.bounds.width * 0.9) return false;
    }
    return true;
  });

  if (!titleNode || !titleNode.text) return null;

  let sessionTitle = titleNode.text.trim();
  let memberCount: number | undefined;
  let chatKindHint: ChatKind = 'unknown';
  const strippedCount = stripTrailingMemberCount(sessionTitle);
  if (strippedCount !== null) {
    sessionTitle = strippedCount.title;
    memberCount = strippedCount.memberCount;
    chatKindHint = 'group';
  }

  const rowNodes: Array<{ node: SurfaceNode; order: number }> = [];
  for (let i = 0; i < nodes.length; i++) {
    const node = nodes[i]!;
    if (node.parentId !== listNode.id) continue;
    if (!node.text || node.text.trim().length === 0) continue;
    // Reject <= 4pt virtual placeholder stubs while keeping partially scrolled negative-y rows with positive height.
    if (node.bounds && node.bounds.height <= 4) continue;
    rowNodes.push({ node, order: i });
  }
  rowNodes.sort((a, b) => {
    const ay = a.node.bounds?.y ?? a.order;
    const by = b.node.bounds?.y ?? b.order;
    return ay - by || a.order - b.order;
  });

  const rows = rowNodes.map(({ node, order }) =>
    makeRowFromText(node.text!, node.bounds?.y ?? order, node.bounds?.height ?? 57, {
      parseWeChatQuote: true,
    }),
  );

  return {
    eventId: obs.eventId,
    snapshotId: snap.snapshotId,
    eventTimeMs: obs.eventTimeMs,
    appFamily: 'wechat',
    sessionKey: normalizeSessionKey(sessionTitle),
    sessionTitle,
    chatKindHint,
    ...(memberCount !== undefined ? { memberCount } : {}),
    ...(composerNode?.text !== undefined ? { composerText: composerNode.text } : {}),
    composerFocused: composerNode?.focused === true,
    truncated: snap.coverage.truncated,
    rows,
  };
}

function boundsContainsVertically(outer: SurfaceBounds, inner: SurfaceBounds, tol = 2): boolean {
  const centerY = inner.y + inner.height / 2;
  return centerY >= outer.y - tol && centerY <= outer.y + outer.height + tol;
}

// Stage 1B: QQ NT (Electron two-column layout on macOS and Windows)
function findQQComposerNode(nodes: readonly SurfaceNode[]): SurfaceNode | undefined {
  // Prefer bottom multi-line AXTextArea so top search AXTextField controls ("搜索") are never selected.
  const textAreas = nodes.filter(
    (n) =>
      n.axRole === 'AXTextArea' &&
      n.bounds !== undefined &&
      n.bounds.width >= 120 &&
      n.bounds.height >= 40 &&
      n.bounds.y >= 120,
  );
  if (textAreas.length > 0) {
    textAreas.sort(
      (a, b) =>
        b.bounds!.y - a.bounds!.y ||
        b.bounds!.width * b.bounds!.height - a.bounds!.width * a.bounds!.height,
    );
    return textAreas[0];
  }
  const fallbackEditables = nodes.filter(
    (n) =>
      n.axRole === undefined &&
      n.role === 'editable' &&
      n.bounds !== undefined &&
      n.bounds.width >= 120 &&
      n.bounds.height >= 40 &&
      n.bounds.y >= 150,
  );
  if (fallbackEditables.length > 0) {
    fallbackEditables.sort(
      (a, b) =>
        b.bounds!.y - a.bounds!.y ||
        b.bounds!.width * b.bounds!.height - a.bounds!.width * a.bounds!.height,
    );
    return fallbackEditables[0];
  }
  return undefined;
}

function extractQQFrame(obs: Observation, snap: SurfaceSnapshot): ExtractedChatFrame | null {
  const nodes = snap.nodes;
  const composerNode = findQQComposerNode(nodes);
  // Merged-forward history popups have focused AXWebArea with no composer.
  if (!composerNode || !composerNode.bounds) return null;

  // Reject multi-select forward dialogs ("发送给:" + "[合并转发]" / "留言").
  const hasForwardSendTo = nodes.some((n) => n.text?.trim() === '发送给:');
  const hasForwardMarker = nodes.some(
    (n) => n.text?.includes('[合并转发]') || n.text?.trim() === '留言',
  );
  if (hasForwardSendTo && hasForwardMarker) return null;

  const paneLeft = composerNode.bounds.x;
  const paneWidth = composerNode.bounds.width;
  const paneRight = paneLeft + paneWidth;
  const composerTop = composerNode.bounds.y;
  const windowWidth = snap.geometry?.windowSize.width ?? paneRight;

  // Extract local user's own QQ nickname from top-left profile bar when present.
  let selfNicknameHint: string | undefined;
  for (const n of nodes) {
    if (!n.bounds || !n.text) continue;
    if (n.bounds.y < 36 && n.bounds.x >= 45 && n.bounds.x < paneLeft) {
      const trimmed = n.text.trim();
      if (n.axRole === 'AXButton' && trimmed.endsWith('的头像') && trimmed.length > 3) {
        selfNicknameHint = trimmed.slice(0, -3).trim();
        break;
      }
    }
  }
  if (!selfNicknameHint) {
    for (const n of nodes) {
      if (!n.bounds || !n.text) continue;
      if (
        (n.role === 'text' || n.axRole === 'AXStaticText') &&
        n.bounds.y < 30 &&
        n.bounds.x >= 85 &&
        n.bounds.x < Math.min(paneLeft, 230)
      ) {
        const trimmed = n.text.trim();
        if (trimmed.length > 0 && !trimmed.startsWith('个性签名')) {
          selfNicknameHint = trimmed;
          break;
        }
      }
    }
  }

  // Extract active session title and optional member count in chat header band.
  const headerCandidates = nodes
    .filter((n) => {
      if (!n.bounds || !n.text) return false;
      const trimmed = n.text.trim();
      if (trimmed.length === 0) return false;
      if (trimmed.startsWith('在线状态') || trimmed === '群公告' || trimmed === '搜索群成员') return false;
      if (n.axRole !== 'AXButton' && n.axRole !== 'AXStaticText' && n.role !== 'text') return false;
      return (
        n.bounds.x >= paneLeft - 8 &&
        n.bounds.x < paneRight - 40 &&
        n.bounds.y >= 36 &&
        n.bounds.y < 90
      );
    })
    .sort((a, b) => a.bounds!.x - b.bounds!.x || a.bounds!.y - b.bounds!.y);

  let memberCount: number | undefined;
  let rawTitle: string | undefined;
  let headerBottom = 90;

  for (const cand of headerCandidates) {
    const trimmed = cand.text!.trim();
    const bottom = cand.bounds!.y + cand.bounds!.height + 8;
    if (bottom > headerBottom && bottom <= 104) headerBottom = bottom;
    const onlyCount = MEMBER_COUNT_ONLY_RE.exec(trimmed);
    if (onlyCount) {
      memberCount = Number.parseInt(onlyCount[1]!, 10);
      continue;
    }
    if (rawTitle === undefined) {
      rawTitle = trimmed;
    }
  }

  if (!rawTitle) return null;

  let sessionTitle = rawTitle;
  const strippedSuffix = stripTrailingMemberCount(sessionTitle);
  if (strippedSuffix !== null) {
    sessionTitle = strippedSuffix.title;
    if (memberCount === undefined) {
      memberCount = strippedSuffix.memberCount;
    }
  }

  let chatKindHint: ChatKind = 'unknown';
  if (memberCount !== undefined || (windowWidth > 0 && paneWidth / windowWidth < 0.62)) {
    chatKindHint = 'group';
  } else if (windowWidth > 0 && paneWidth / windowWidth >= 0.65) {
    chatKindHint = '1on1';
  }

  const nodeById = new Map<string, SurfaceNode>();
  for (const n of nodes) nodeById.set(n.id, n);
  const paneCenterX = (paneLeft + paneRight) / 2;

  // Collect strictly in-viewport AXStaticText leaves (reject height <= 4 clipped stubs,
  // permanently mounted centered drag-drop overlays, and tiny emoji-reaction counters).
  const viewportLeaves = nodes.filter((n) => {
    if (!n.bounds || !n.text) return false;
    const trimmed = n.text.trim();
    if (trimmed.length === 0) return false;
    if (n.role !== 'text' && n.axRole !== 'AXStaticText') return false;
    const b = n.bounds;
    if (b.height <= 4) return false;
    if (b.x < paneLeft - 4 || b.x + b.width > paneRight + 4) return false;
    if (b.y < headerBottom - 2 || b.y + b.height > composerTop + 4) return false;
    const centerX = b.x + b.width / 2;
    if (QQ_CENTERED_OVERLAY_TEXTS.has(trimmed) && Math.abs(centerX - paneCenterX) <= 24) {
      return false;
    }
    if (b.height <= 14.5 && QQ_REACTION_COUNT_RE.test(trimmed)) {
      const parent = n.parentId ? nodeById.get(n.parentId) : undefined;
      if (parent?.bounds !== undefined && parent.bounds.width <= 28 && parent.bounds.height <= 20) {
        return false;
      }
    }
    return true;
  });

  if (viewportLeaves.length === 0) {
    return {
      eventId: obs.eventId,
      snapshotId: snap.snapshotId,
      eventTimeMs: obs.eventTimeMs,
      appFamily: 'qq',
      sessionKey: normalizeSessionKey(sessionTitle),
      sessionTitle,
      chatKindHint,
      ...(memberCount !== undefined ? { memberCount } : {}),
      ...(selfNicknameHint !== undefined ? { selfNicknameHint } : {}),
      ...(composerNode.text !== undefined ? { composerText: composerNode.text } : {}),
      composerFocused: composerNode.focused === true,
      truncated: snap.coverage.truncated,
      rows: [],
    };
  }

  const rows: ExtractedChatRow[] = [];
  const messageLeaves: SurfaceNode[] = [];

  for (const leaf of viewportLeaves) {
    const b = leaf.bounds!;
    const trimmed = leaf.text!.trim();
    const leafCenterX = b.x + b.width / 2;
    if (parseTimeDivider(trimmed) !== null && Math.abs(leafCenterX - paneCenterX) <= 48) {
      rows.push(makeRowFromText(trimmed, b.y, b.height, { geomRole: 'center' }));
      continue;
    }
    if ((trimmed === '新消息' || STATIC_SYSTEM_NOTICES.has(trimmed)) && Math.abs(leafCenterX - paneCenterX) <= 48) {
      rows.push({
        kind: 'system_notice',
        rawText: trimmed,
        normKey: `sys:${trimmed}`,
        heightBucket: 0,
        y: b.y,
        height: b.height,
        firstPersonNotice: false,
        geomRole: 'center',
      });
      continue;
    }
    messageLeaves.push(leaf);
  }

  const isShallowHeaderLeaf = (leaf: SurfaceNode): boolean => {
    const lb = leaf.bounds;
    if (!lb || lb.height > 15) return false;
    const parent = leaf.parentId ? nodeById.get(leaf.parentId) : undefined;
    if (
      parent?.bounds === undefined ||
      parent.bounds.height > 20 ||
      parent.bounds.width < 20 ||
      parent.bounds.width >= paneWidth * 0.85
    ) {
      return false;
    }
    // Reject bottom-clipped bubble leaves nested inside a >20pt bubble wrapper (e.g. h=10 text inside h=13 inner inside h=21 outer bubble).
    let curId = parent.parentId;
    const visited = new Set<string>([parent.id]);
    for (let hops = 0; curId !== undefined && hops < 16; hops++) {
      if (visited.has(curId)) break;
      visited.add(curId);
      const ancestor = nodeById.get(curId);
      if (!ancestor?.bounds || ancestor.bounds.width >= paneWidth * 0.85) break;
      if (ancestor.bounds.height > 20) return false;
      curId = ancestor.parentId;
    }
    return true;
  };

  // Outermost shallow header group (< 85% pane width, height <= 20) so badges and nickname in one
  // sender header stay unified even if the header spans across paneCenterX.
  const resolveHeaderGroupId = (leaf: SurfaceNode): string | undefined => {
    if (!isShallowHeaderLeaf(leaf)) return undefined;
    let curId = leaf.parentId;
    let bestId: string | undefined;
    const visited = new Set<string>();
    for (let hops = 0; curId !== undefined && hops < 16; hops++) {
      if (visited.has(curId)) break;
      visited.add(curId);
      const node = nodeById.get(curId);
      if (!node?.bounds || node.bounds.width >= paneWidth * 0.85 || node.bounds.height > 20) break;
      bestId = curId;
      curId = node.parentId;
    }
    return bestId;
  };

  const resolveBubbleRootId = (leaf: SurfaceNode): string | undefined => {
    if (isShallowHeaderLeaf(leaf)) return undefined;
    let curId = leaf.parentId;
    let bestId: string | undefined;
    const visited = new Set<string>();
    for (let hops = 0; curId !== undefined && hops < 16; hops++) {
      if (visited.has(curId)) break;
      visited.add(curId);
      const node = nodeById.get(curId);
      if (!node?.bounds || node.bounds.width >= paneWidth * 0.85) break;
      bestId = curId;
      curId = node.parentId;
    }
    return bestId;
  };

  type QQAlign = 'left' | 'right' | 'ambiguous';
  const alignOfBounds = (b: SurfaceBounds): QQAlign => {
    const distLeft = b.x - paneLeft;
    const distRight = paneRight - (b.x + b.width);
    if (distRight <= 95 && distLeft > distRight + 20) return 'right';
    if (distLeft <= 105 && distRight > distLeft + 20) return 'left';
    return 'ambiguous';
  };
  const alignsCompatible = (a: QQAlign, b: QQAlign): boolean =>
    a === 'ambiguous' || b === 'ambiguous' || a === b;

  // Locate full-width message-row containers and drop outer containers that wrap smaller full-width rows,
  // contain centered dividers/unread markers (including near top/bottom edges), or span multiple distinct sender headers.
  const fullWidthGroups = nodes.filter((n) => {
    if (n.axRole !== 'AXGroup' || !n.bounds) return false;
    const b = n.bounds;
    return (
      Math.abs(b.x - paneLeft) <= 10 &&
      b.width >= paneWidth * 0.85 &&
      b.y >= headerBottom - 6 &&
      b.y + b.height <= composerTop + 8 &&
      b.height >= 24
    );
  });

  const leafRowContainers = fullWidthGroups.filter((outer) => {
    const ob = outer.bounds!;
    const wrapsSmallerRow = fullWidthGroups.some((other) => {
      if (other.id === outer.id) return false;
      const ib = other.bounds!;
      return (
        ib.y >= ob.y - 1 &&
        ib.y + ib.height <= ob.y + ob.height + 1 &&
        ib.height < ob.height - 4
      );
    });
    if (wrapsSmallerRow) return false;
    const containsCenteredRow = rows.some((r) =>
      boundsContainsVertically(ob, { x: paneLeft, y: r.y, width: paneWidth, height: r.height }, 0),
    );
    if (containsCenteredRow) return false;
    let minHdrY = Infinity;
    let maxHdrY = -Infinity;
    for (const ml of messageLeaves) {
      if (!isShallowHeaderLeaf(ml)) continue;
      if (!boundsContainsVertically(ob, ml.bounds!, 2)) continue;
      const y = ml.bounds!.y;
      if (y < minHdrY) minHdrY = y;
      if (y > maxHdrY) maxHdrY = y;
    }
    if (maxHdrY - minHdrY >= 24) return false;
    return true;
  });

  interface QQCluster {
    topY: number;
    bottomY: number;
    leaves: SurfaceNode[];
  }

  const clustersByContainer = new Map<string, QQCluster>();
  const unclusteredLeaves: SurfaceNode[] = [];

  for (const leaf of messageLeaves) {
    const matched = leafRowContainers.find((c) => boundsContainsVertically(c.bounds!, leaf.bounds!, 2));
    if (matched) {
      let cluster = clustersByContainer.get(matched.id);
      if (!cluster) {
        cluster = {
          topY: matched.bounds!.y,
          bottomY: matched.bounds!.y + matched.bounds!.height,
          leaves: [],
        };
        clustersByContainer.set(matched.id, cluster);
      }
      cluster.leaves.push(leaf);
    } else {
      unclusteredLeaves.push(leaf);
    }
  }

  const clusters: QQCluster[] = [...clustersByContainer.values()];

  const hasCenteredRowBetween = (topY: number, bottomY: number): boolean =>
    rows.some((r) => {
      const midY = r.y + r.height / 2;
      return midY > topY && midY < bottomY;
    });

  // Precompute leaf-union bounds per shallow headerGroupId so CSS flex:1 header rows
  // (whose empty trailing width stretches near paneRight) align by their actual text leaves.
  const headerUnionBounds = new Map<string, SurfaceBounds>();
  for (const leaf of unclusteredLeaves) {
    const hgId = resolveHeaderGroupId(leaf);
    if (!hgId || !leaf.bounds) continue;
    const lb = leaf.bounds;
    const prev = headerUnionBounds.get(hgId);
    if (!prev) {
      headerUnionBounds.set(hgId, { x: lb.x, y: lb.y, width: lb.width, height: lb.height });
    } else {
      const minX = Math.min(prev.x, lb.x);
      const minY = Math.min(prev.y, lb.y);
      const maxX = Math.max(prev.x + prev.width, lb.x + lb.width);
      const maxY = Math.max(prev.y + prev.height, lb.y + lb.height);
      headerUnionBounds.set(hgId, { x: minX, y: minY, width: maxX - minX, height: maxY - minY });
    }
  }

  // Fallback clustering among unclustered leaves (never merging into explicit row containers).
  // Unifies multi-subgroup bubbles via outermost bubbleRootId (< 85% pane width), unifies badges +
  // nickname via headerGroupId, pairs unwrapped sender headers with the nearest bubble directly below
  // (<= 24pt, never crossing a centered divider or intermediate cluster), and keeps bubble-to-bubble merging tight.
  const fallbackClusters: Array<
    QQCluster & { bubbleRootId?: string; headerGroupId?: string; align: QQAlign; headerOnly: boolean }
  > = [];
  unclusteredLeaves.sort((a, b) => a.bounds!.y - b.bounds!.y || a.bounds!.x - b.bounds!.x);
  for (const leaf of unclusteredLeaves) {
    const lb = leaf.bounds!;
    const leafIsHeader = isShallowHeaderLeaf(leaf);
    const headerGroupId = resolveHeaderGroupId(leaf);
    const bubbleRootId = resolveBubbleRootId(leaf);
    const bubbleRootBounds = bubbleRootId ? nodeById.get(bubbleRootId)?.bounds : undefined;
    const anchorBounds =
      bubbleRootBounds ?? (headerGroupId ? headerUnionBounds.get(headerGroupId) : undefined) ?? lb;
    const align = alignOfBounds(anchorBounds);
    const bubbleTopY = bubbleRootBounds ? Math.min(lb.y, bubbleRootBounds.y) : lb.y;

    let existing =
      bubbleRootId !== undefined
        ? fallbackClusters.find((c) => c.bubbleRootId === bubbleRootId)
        : headerGroupId !== undefined
          ? fallbackClusters.find((c) => c.headerOnly && c.headerGroupId === headerGroupId)
          : undefined;

    if (!existing) {
      if (leafIsHeader) {
        for (let idx = fallbackClusters.length - 1; idx >= 0; idx--) {
          const c = fallbackClusters[idx]!;
          if (c.headerOnly && alignsCompatible(c.align, align) && Math.abs(lb.y - c.topY) <= 6) {
            existing = c;
            break;
          }
        }
      } else {
        // Pair with the nearest compatible cluster directly above (scanning in reverse so an
        // older orphan header never steals a bubble from a closer header below it).
        for (let idx = fallbackClusters.length - 1; idx >= 0; idx--) {
          const c = fallbackClusters[idx]!;
          if (!alignsCompatible(c.align, align)) continue;
          if (hasCenteredRowBetween(c.bottomY, bubbleTopY)) break;
          if (c.headerOnly) {
            if (bubbleTopY >= c.topY - 2 && bubbleTopY <= c.bottomY + 24) {
              existing = c;
            }
            break;
          }
          if (c.bubbleRootId === undefined && bubbleRootId === undefined) {
            if (lb.y <= c.bottomY + 12 && lb.y + lb.height >= c.topY - 4) {
              existing = c;
            }
            break;
          }
          // Another non-header bubble with a distinct bubbleRoot sits between any older header and this leaf.
          break;
        }
      }
    }

    if (existing) {
      existing.leaves.push(leaf);
      existing.topY = Math.min(existing.topY, lb.y);
      existing.bottomY = Math.max(existing.bottomY, lb.y + lb.height);
      if (existing.align === 'ambiguous' && align !== 'ambiguous') {
        existing.align = align;
      }
      if (!leafIsHeader) {
        existing.headerOnly = false;
        if (existing.bubbleRootId === undefined && bubbleRootId !== undefined) {
          existing.bubbleRootId = bubbleRootId;
        }
      } else if (existing.headerGroupId === undefined && headerGroupId !== undefined) {
        existing.headerGroupId = headerGroupId;
      }
    } else {
      fallbackClusters.push({
        topY: lb.y,
        bottomY: lb.y + lb.height,
        leaves: [leaf],
        ...(bubbleRootId !== undefined ? { bubbleRootId } : {}),
        ...(headerGroupId !== undefined ? { headerGroupId } : {}),
        align,
        headerOnly: leafIsHeader,
      });
    }
  }
  clusters.push(...fallbackClusters);

  for (const cluster of clusters) {
    cluster.leaves.sort((a, b) => a.bounds!.y - b.bounds!.y || a.bounds!.x - b.bounds!.x);

    // Separate shallow sender-header leaves using the unified isShallowHeaderLeaf check
    // (preserving >20pt bubble-ancestor protection for bottom-clipped headerless bubbles).
    const headerLeaves: SurfaceNode[] = [];
    const contentLeaves: SurfaceNode[] = [];
    const minLeafY = cluster.leaves[0]!.bounds!.y;

    for (const leaf of cluster.leaves) {
      const lb = leaf.bounds!;
      if (isShallowHeaderLeaf(leaf) && lb.y <= minLeafY + 10) {
        headerLeaves.push(leaf);
      } else {
        contentLeaves.push(leaf);
      }
    }

    // Drop orphan sender headers whose bubble body was clipped or omitted by node budget.
    if (contentLeaves.length === 0) continue;

    // Exclude LV-level badge subgroups (parent container holding 'LV') and exact role badges
    // ('群主'/'管理员'). Only fall back to height filtering when 'LV' shares a flat container
    // with the nickname (e.g. flat UIA/DOM headers) so equal-height nested badges never leak.
    const lvParentIds = new Set<string>();
    let lvMaxHeight = 0;
    for (const hl of headerLeaves) {
      if (hl.text!.trim() === 'LV') {
        if (hl.parentId) lvParentIds.add(hl.parentId);
        lvMaxHeight = Math.max(lvMaxHeight, hl.bounds!.height);
      }
    }
    const strictCandidates = headerLeaves.filter((hl) => {
      const text = hl.text!.trim();
      if (text.length === 0 || text === 'LV' || QQ_ROLE_BADGES.has(text)) return false;
      if (hl.parentId !== undefined && lvParentIds.has(hl.parentId)) return false;
      return true;
    });
    const authorCandidates =
      strictCandidates.length > 0 || lvParentIds.size === 0
        ? strictCandidates
        : headerLeaves.filter((hl) => {
            const text = hl.text!.trim();
            if (text.length === 0 || text === 'LV' || QQ_ROLE_BADGES.has(text)) return false;
            return hl.bounds!.height > lvMaxHeight + 0.5;
          });
    let explicitAuthor: string | undefined;
    if (authorCandidates.length > 0) {
      const maxHeight = Math.max(...authorCandidates.map((hl) => hl.bounds!.height));
      const tallest = authorCandidates.filter((hl) => hl.bounds!.height >= maxHeight - 0.5);
      const preferred = tallest.find((hl) => !QQ_REACTION_COUNT_RE.test(hl.text!.trim())) ?? tallest[0]!;
      explicitAuthor = preferred.text!.trim();
    }

    // Detect indented nested quoted-reply subgroup inside the bubble: must reside in a distinct
    // nested parent AXGroup above the bottom reply body AND be horizontally indented >= 6pt right of body text.
    const quoteLeaves: SurfaceNode[] = [];
    const bodyLeaves: SurfaceNode[] = [];

    const bottomLeaf = contentLeaves.reduce((best, cur) =>
      cur.bounds!.y > best.bounds!.y ? cur : best,
    );
    const bottomParentId = bottomLeaf.parentId;
    const maxBodyY = bottomLeaf.bounds!.y;
    const sameParentBodyMinX = Math.min(
      ...contentLeaves
        .filter(
          (l) =>
            bottomParentId === undefined ||
            l.parentId === bottomParentId ||
            Math.abs(l.bounds!.y - maxBodyY) <= 3,
        )
        .map((l) => l.bounds!.x),
    );

    for (const leaf of contentLeaves) {
      const lb = leaf.bounds!;
      const parent = leaf.parentId ? nodeById.get(leaf.parentId) : undefined;
      const inDistinctNestedGroup =
        leaf.parentId !== undefined &&
        bottomParentId !== undefined &&
        leaf.parentId !== bottomParentId;
      const isIndentedQuoteChild =
        contentLeaves.length >= 2 &&
        inDistinctNestedGroup &&
        parent !== undefined &&
        parent.bounds !== undefined &&
        lb.height <= 15 &&
        lb.x >= parent.bounds.x + 8 &&
        lb.x >= sameParentBodyMinX + 6 &&
        lb.y < maxBodyY - 4;
      if (isIndentedQuoteChild) {
        quoteLeaves.push(leaf);
      } else {
        bodyLeaves.push(leaf);
      }
    }

    const effectiveBodyLeaves = bodyLeaves.length > 0 ? bodyLeaves : contentLeaves;

    let quote: ChatQuote | undefined;
    if (quoteLeaves.length > 0 && bodyLeaves.length > 0) {
      quoteLeaves.sort((a, b) => a.bounds!.y - b.bounds!.y || a.bounds!.x - b.bounds!.x);
      if (quoteLeaves.length >= 2) {
        quote = {
          author: quoteLeaves[0]!.text!.trim(),
          text: quoteLeaves
            .slice(1)
            .map((l) => l.text!.trim())
            .join('\n'),
        };
      } else {
        quote = { text: quoteLeaves[0]!.text!.trim() };
      }
    }

    // Bucket inline spans into visual lines (|dy| <= 3pt) and sort left-to-right within each line
    // so 1px vertical jitter on punctuation/emoji spans never reverses text order.
    const ySorted = [...effectiveBodyLeaves].sort((a, b) => a.bounds!.y - b.bounds!.y || a.bounds!.x - b.bounds!.x);
    const visualLines: Array<{ anchorY: number; spans: SurfaceNode[] }> = [];
    for (const leaf of ySorted) {
      const lastLine = visualLines[visualLines.length - 1];
      if (lastLine && Math.abs(leaf.bounds!.y - lastLine.anchorY) <= 3) {
        lastLine.spans.push(leaf);
      } else {
        visualLines.push({ anchorY: leaf.bounds!.y, spans: [leaf] });
      }
    }
    const bodyText = visualLines
      .map((line) =>
        line.spans
          .sort((a, b) => a.bounds!.x - b.bounds!.x)
          .map((s) => s.text!.trim())
          .filter((t) => t.length > 0)
          .join(''),
      )
      .filter((l) => l.length > 0)
      .join('\n');
    if (bodyText.length === 0) continue;

    // Determine left/right column alignment symmetrically from bubble bounds, falling back to sender header for wide bubbles.
    let bubbleLeft = Math.min(...effectiveBodyLeaves.map((l) => l.bounds!.x));
    let bubbleRight = Math.max(...effectiveBodyLeaves.map((l) => l.bounds!.x + l.bounds!.width));
    const firstParent = effectiveBodyLeaves[0]!.parentId
      ? nodeById.get(effectiveBodyLeaves[0]!.parentId!)
      : undefined;
    if (firstParent?.bounds && firstParent.bounds.width < paneWidth * 0.85) {
      bubbleLeft = Math.min(bubbleLeft, firstParent.bounds.x);
      bubbleRight = Math.max(bubbleRight, firstParent.bounds.x + firstParent.bounds.width);
    }

    const distLeft = bubbleLeft - paneLeft;
    const distRight = paneRight - bubbleRight;
    let geomRole: 'self' | 'other' | undefined;
    if (distRight <= 95 && distLeft > distRight + 20) {
      geomRole = 'self';
    } else if (distLeft <= 105 && distRight > distLeft + 20) {
      geomRole = 'other';
    } else if (headerLeaves.length > 0) {
      const hdrLeft = Math.min(...headerLeaves.map((l) => l.bounds!.x));
      const hdrRight = Math.max(...headerLeaves.map((l) => l.bounds!.x + l.bounds!.width));
      const hdrDistLeft = hdrLeft - paneLeft;
      const hdrDistRight = paneRight - hdrRight;
      if (hdrDistRight <= 95 && hdrDistLeft > hdrDistRight + 20) {
        geomRole = 'self';
      } else if (hdrDistLeft <= 105 && hdrDistRight > hdrDistLeft + 20) {
        geomRole = 'other';
      }
    }

    const rowHeight = Math.max(16, cluster.bottomY - cluster.topY);
    rows.push(
      makeRowFromText(bodyText, cluster.topY, rowHeight, {
        ...(geomRole !== undefined ? { geomRole } : {}),
        ...(explicitAuthor !== undefined ? { explicitAuthor } : {}),
        ...(quote !== undefined ? { quote } : {}),
      }),
    );
  }

  rows.sort((a, b) => a.y - b.y);

  return {
    eventId: obs.eventId,
    snapshotId: snap.snapshotId,
    eventTimeMs: obs.eventTimeMs,
    appFamily: 'qq',
    sessionKey: normalizeSessionKey(sessionTitle),
    sessionTitle,
    chatKindHint,
    ...(memberCount !== undefined ? { memberCount } : {}),
    ...(selfNicknameHint !== undefined ? { selfNicknameHint } : {}),
    ...(composerNode.text !== undefined ? { composerText: composerNode.text } : {}),
    composerFocused: composerNode.focused === true,
    truncated: snap.coverage.truncated,
    rows,
  };
}

function rowsMatch(tapeItem: TapeEntry, frameRow: ExtractedChatRow): boolean {
  if (tapeItem.kind !== frameRow.kind || tapeItem.normKey !== frameRow.normKey) return false;
  if (tapeItem.geomRole && frameRow.geomRole && tapeItem.geomRole !== frameRow.geomRole) return false;
  if (tapeItem.explicitAuthor && frameRow.explicitAuthor && tapeItem.explicitAuthor !== frameRow.explicitAuthor) {
    return false;
  }
  return true;
}

function makeTapeEntry(row: ExtractedChatRow, frame: ExtractedChatFrame, appearedLive: boolean): TapeEntry {
  return {
    kind: row.kind,
    text: row.rawText,
    normKey: row.normKey,
    height: row.height,
    ...(row.geomRole !== undefined ? { geomRole: row.geomRole } : {}),
    ...(row.explicitAuthor !== undefined ? { explicitAuthor: row.explicitAuthor } : {}),
    ...(row.quote !== undefined ? { quote: row.quote } : {}),
    firstPersonNotice: row.firstPersonNotice === true,
    isShortSingleLine: row.isShortSingleLine === true,
    wechatGroupOtherHeader: false,
    firstSeenMs: frame.eventTimeMs,
    lastSeenMs: frame.eventTimeMs,
    appearedLive,
    sourceEventId: frame.eventId,
    speakerRole: 'uncertain',
    speakerName: null,
    attributionBasis: 'insufficient_evidence',
  };
}

function updateMatchedEntry(entry: TapeEntry, row: ExtractedChatRow, frame: ExtractedChatFrame): void {
  entry.lastSeenMs = Math.max(entry.lastSeenMs, frame.eventTimeMs);
  if (entry.explicitAuthor === undefined && row.explicitAuthor !== undefined) {
    entry.explicitAuthor = row.explicitAuthor;
  }
  if (entry.geomRole === undefined && row.geomRole !== undefined) {
    entry.geomRole = row.geomRole;
  }
  if (entry.quote === undefined && row.quote !== undefined) {
    entry.quote = row.quote;
  }
}

function computeLcsPairs(
  tape: readonly TapeEntry[],
  tapeStart: number,
  tapeEnd: number,
  rows: readonly ExtractedChatRow[],
): Array<{ tapeIdx: number; rowIdx: number }> {
  const m = tapeEnd - tapeStart;
  const n = rows.length;
  if (m <= 0 || n <= 0) return [];
  const dp = new Int32Array((m + 1) * (n + 1));
  const stride = n + 1;
  for (let i = 1; i <= m; i++) {
    const tItem = tape[tapeStart + i - 1]!;
    for (let j = 1; j <= n; j++) {
      if (rowsMatch(tItem, rows[j - 1]!)) {
        dp[i * stride + j] = dp[(i - 1) * stride + (j - 1)]! + 1;
      } else {
        const up = dp[(i - 1) * stride + j]!;
        const left = dp[i * stride + (j - 1)]!;
        dp[i * stride + j] = up >= left ? up : left;
      }
    }
  }
  const pairs: Array<{ tapeIdx: number; rowIdx: number }> = [];
  let i = m;
  let j = n;
  while (i > 0 && j > 0) {
    if (rowsMatch(tape[tapeStart + i - 1]!, rows[j - 1]!)) {
      pairs.push({ tapeIdx: tapeStart + i - 1, rowIdx: j - 1 });
      i -= 1;
      j -= 1;
    } else if (dp[(i - 1) * stride + j]! >= dp[i * stride + (j - 1)]!) {
      i -= 1;
    } else {
      j -= 1;
    }
  }
  pairs.reverse();
  return pairs;
}

function capBucketTape(bucket: SessionBucket): void {
  if (bucket.tape.length > MAX_TAPE_ENTRIES_PER_SESSION) {
    bucket.tape.splice(0, bucket.tape.length - MAX_TAPE_ENTRIES_PER_SESSION);
    bucket.tapeTrimmed = true;
  }
}

// Stage 2: App-agnostic ordered sliding-tape alignment.
function spliceFrameIntoBucket(bucket: SessionBucket, frame: ExtractedChatFrame): void {
  const rows = frame.rows;
  if (rows.length === 0) return;

  const prevFrameMs = bucket.lastNonEmptyFrameMs;
  bucket.lastNonEmptyFrameMs = frame.eventTimeMs;

  if (bucket.tape.length === 0) {
    for (const row of rows) {
      bucket.tape.push(makeTapeEntry(row, frame, false));
    }
    capBucketTape(bucket);
    return;
  }

  const tape = bucket.tape;

  // 1. Fast path: exact match at tail of tape.
  if (tape.length >= rows.length) {
    const tailStart = tape.length - rows.length;
    let exactTail = true;
    for (let i = 0; i < rows.length; i++) {
      if (!rowsMatch(tape[tailStart + i]!, rows[i]!)) {
        exactTail = false;
        break;
      }
    }
    if (exactTail) {
      for (let i = 0; i < rows.length; i++) {
        updateMatchedEntry(tape[tailStart + i]!, rows[i]!, frame);
      }
      return;
    }
  }

  // 2. Suffix-of-tape matches prefix-of-frame (live message append / scroll down).
  const maxTailOverlap = Math.min(tape.length, rows.length);
  for (let k = maxTailOverlap; k >= 1; k--) {
    let ok = true;
    for (let i = 0; i < k; i++) {
      if (!rowsMatch(tape[tape.length - k + i]!, rows[i]!)) {
        ok = false;
        break;
      }
    }
    if (ok) {
      if (k === 1 && rows.length >= 3) {
        const fullLcs = computeLcsPairs(tape, Math.max(0, tape.length - 48), tape.length, rows);
        if (fullLcs.length >= 2) break;
      }
      for (let i = 0; i < k; i++) {
        updateMatchedEntry(tape[tape.length - k + i]!, rows[i]!, frame);
      }
      for (let i = k; i < rows.length; i++) {
        tape.push(makeTapeEntry(rows[i]!, frame, true));
      }
      capBucketTape(bucket);
      return;
    }
  }

  // 3. Suffix-of-frame matches prefix-of-tape (user scrolled up to reveal older history).
  const maxHeadOverlap = Math.min(tape.length, rows.length);
  const minHeadOverlap = Math.min(2, maxHeadOverlap);
  for (let k = maxHeadOverlap; k >= minHeadOverlap; k--) {
    let ok = true;
    for (let i = 0; i < k; i++) {
      if (!rowsMatch(tape[i]!, rows[rows.length - k + i]!)) {
        ok = false;
        break;
      }
    }
    if (ok) {
      for (let i = 0; i < k; i++) {
        updateMatchedEntry(tape[i]!, rows[rows.length - k + i]!, frame);
      }
      const prepended: TapeEntry[] = [];
      for (let i = 0; i < rows.length - k; i++) {
        prepended.push(makeTapeEntry(rows[i]!, frame, false));
      }
      if (prepended.length > 0) {
        tape.unshift(...prepended);
        capBucketTape(bucket);
      }
      return;
    }
  }

  // 4. Interior / anchored LCS alignment (handles scrolling back and forth or 1-row recall replacement).
  const searchStart = Math.max(0, tape.length - 80);
  const pairs = computeLcsPairs(tape, searchStart, tape.length, rows);
  const requiredAnchors = rows.length <= 2 ? 1 : Math.min(2, rows.length);

  if (pairs.length >= requiredAnchors) {
    for (const pair of pairs) {
      updateMatchedEntry(tape[pair.tapeIdx]!, rows[pair.rowIdx]!, frame);
    }

    const firstPair = pairs[0]!;
    const lastPair = pairs[pairs.length - 1]!;

    const insertionGroups: Array<{ atIndex: number; entries: TapeEntry[] }> = [];
    let insertedBeforeTail = 0;
    for (let p = 0; p + 1 < pairs.length; p++) {
      const cur = pairs[p]!;
      const next = pairs[p + 1]!;
      if (next.rowIdx - cur.rowIdx > 1 && next.tapeIdx - cur.tapeIdx <= next.rowIdx - cur.rowIdx) {
        const entries: TapeEntry[] = [];
        for (let r = cur.rowIdx + 1; r < next.rowIdx; r++) {
          entries.push(makeTapeEntry(rows[r]!, frame, true));
        }
        insertionGroups.push({ atIndex: cur.tapeIdx + 1, entries });
        insertedBeforeTail += entries.length;
      }
    }
    for (let k = insertionGroups.length - 1; k >= 0; k--) {
      const group = insertionGroups[k]!;
      tape.splice(group.atIndex, 0, ...group.entries);
    }

    if (firstPair.tapeIdx === 0 && firstPair.rowIdx > 0) {
      const leading: TapeEntry[] = [];
      for (let r = 0; r < firstPair.rowIdx; r++) {
        leading.push(makeTapeEntry(rows[r]!, frame, false));
      }
      tape.unshift(...leading);
    }

    const adjustedLastTapeIdx =
      lastPair.tapeIdx + insertedBeforeTail + (firstPair.tapeIdx === 0 ? firstPair.rowIdx : 0);
    if (adjustedLastTapeIdx >= tape.length - 2 && lastPair.rowIdx < rows.length - 1) {
      for (let r = lastPair.rowIdx + 1; r < rows.length; r++) {
        tape.push(makeTapeEntry(rows[r]!, frame, true));
      }
    }
    capBucketTape(bucket);
    return;
  }

  // 5. Zero overlap: explicit viewport discontinuity; append without corrupting prior order.
  if (prevFrameMs !== null) {
    bucket.gaps.push({
      fromTimeMs: prevFrameMs,
      toTimeMs: frame.eventTimeMs,
      kind: 'viewport_discontinuity',
      detail: 'non-overlapping chat viewport jump',
    });
  }
  for (const row of rows) {
    tape.push(makeTapeEntry(row, frame, false));
  }
  capBucketTape(bucket);
}

function levenshteinDistance(rawA: string, rawB: string): number {
  const a = rawA.length > MAX_LEVENSHTEIN_CHARS ? rawA.slice(0, MAX_LEVENSHTEIN_CHARS) : rawA;
  const b = rawB.length > MAX_LEVENSHTEIN_CHARS ? rawB.slice(0, MAX_LEVENSHTEIN_CHARS) : rawB;
  if (a === b) return 0;
  if (a.length === 0) return b.length;
  if (b.length === 0) return a.length;
  const prev = new Int32Array(b.length + 1);
  const curr = new Int32Array(b.length + 1);
  for (let j = 0; j <= b.length; j++) prev[j] = j;
  for (let i = 1; i <= a.length; i++) {
    curr[0] = i;
    const ca = a.charCodeAt(i - 1);
    for (let j = 1; j <= b.length; j++) {
      const cost = ca === b.charCodeAt(j - 1) ? 0 : 1;
      const del = prev[j]! + 1;
      const ins = curr[j - 1]! + 1;
      const sub = prev[j - 1]! + cost;
      curr[j] = Math.min(del, ins, sub);
    }
    for (let j = 0; j <= b.length; j++) prev[j] = curr[j]!;
  }
  return prev[b.length]!;
}

function normalizedSimilarity(a: string, b: string): number {
  const lenA = Math.min(a.length, MAX_LEVENSHTEIN_CHARS);
  const lenB = Math.min(b.length, MAX_LEVENSHTEIN_CHARS);
  const maxLen = Math.max(lenA, lenB);
  if (maxLen === 0) return 1;
  return 1 - levenshteinDistance(a, b) / maxLen;
}

function targetAppId(obs: Observation): string | null {
  if (obs.target.kind === 'unresolved') return null;
  return obs.target.identity.applicationId;
}

function enforceByteBudget(result: HistoryChatStreamResult, maxBytes: number): void {
  const fits = (): boolean => Buffer.byteLength(JSON.stringify(result), 'utf8') <= maxBytes;
  if (fits()) return;

  result.truncated = true;
  result.truncationReason = 'byte-budget';

  // 1. Drop trailing (least-active) sessions while more than one session exists.
  while (result.sessions.length > 1 && !fits()) {
    result.sessions.pop();
    result.stats.sessionsReconstructed = result.sessions.length;
  }
  if (fits() || result.sessions.length === 0) return;

  // 2. Before discarding chat items, trim oversized coverageGaps so gap bursts never wipe out messages.
  const only = result.sessions[0]!;
  if (only.coverageGaps.length > 16 && !fits()) {
    only.coverageGaps = only.coverageGaps.slice(-16);
  }
  if (only.coverageGaps.length > 4 && !fits()) {
    only.coverageGaps = only.coverageGaps.slice(-4);
  }
  if (only.coverageGaps.length > 0 && !fits()) {
    only.coverageGaps = [];
  }
  if (fits()) return;

  // 2B. If an oversized unsentDraft alone exhausts maxBytes even with zero items, drop it before trimming items.
  if (only.unsentDraft !== null && !fits()) {
    const savedItems = only.items;
    only.items = [];
    const draftAloneOverBudget = !fits();
    only.items = savedItems;
    if (draftAloneOverBudget) {
      only.unsentDraft = null;
      if (fits()) return;
    }
  }

  // 3. Binary-search the largest newest suffix of items that fits in the remaining budget.
  if (only.items.length > 1) {
    const allItems = only.items;
    let low = 0;
    let high = allItems.length - 1;
    let bestKeep = 0;
    while (low <= high) {
      const mid = (low + high) >> 1;
      only.items = allItems.slice(allItems.length - mid);
      if (fits()) {
        bestKeep = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    only.items = bestKeep > 0 ? allItems.slice(allItems.length - bestKeep) : [];
    if (fits()) return;
  }

  // 4. Drop unsentDraft / final oversized single item if still above ceiling.
  if (!fits() && only.unsentDraft !== null) {
    only.unsentDraft = null;
  }
  if (!fits() && only.items.length > 0) {
    only.items = [];
  }
  if (!fits()) {
    result.sessions = [];
    result.stats.sessionsReconstructed = 0;
  }
}

export function projectChatStreams(
  observations: readonly Observation[],
  request: HistoryChatStreamRequest,
  projectionOptions: ProjectChatStreamOptions = {},
): HistoryChatStreamResult {
  const options = normalizeHistoryChatStreamRequest(request);
  const maxBytes = projectionOptions.maxBytes ?? HISTORY_CHAT_STREAM_MAX_BYTES;
  const scanTruncated = projectionOptions.scanTruncated === true;
  const appFamily = resolveChatAppFamily(options.applicationId);
  const normalizedTargetApp = options.applicationId.toLowerCase();

  if (appFamily === null) {
    return {
      source: 'encrypted-history',
      untrustedData: true,
      supported: false,
      applicationId: options.applicationId,
      appFamily: null,
      truncated: false,
      stats: {
        inputObservations: 0,
        surfaceFramesTotal: 0,
        chatFramesAccepted: 0,
        nonChatFramesSkipped: 0,
        budgetStarvedFrames: 0,
        sessionsReconstructed: 0,
        scanTruncated: false,
      },
      sessions: [],
    };
  }

  // Deduplicate and chronologically sort relevant observations.
  const seenEventIds = new Set<string>();
  const relevant: Observation[] = [];
  for (const obs of observations) {
    if (seenEventIds.has(obs.eventId)) continue;
    if (options.fromTimeMs !== undefined && obs.eventTimeMs < options.fromTimeMs) continue;
    if (options.toTimeMs !== undefined && obs.eventTimeMs > options.toTimeMs) continue;
    const obsApp = targetAppId(obs)?.toLowerCase() ?? null;
    const isTargetApp = obsApp === normalizedTargetApp;
    const isUnresolvedGap = obs.payload.kind === 'gap' && obs.target.kind === 'unresolved';
    if (!isTargetApp && !isUnresolvedGap) continue;
    seenEventIds.add(obs.eventId);
    relevant.push(obs);
  }
  relevant.sort(
    (a, b) => a.eventTimeMs - b.eventTimeMs || a.seq - b.seq || a.eventId.localeCompare(b.eventId),
  );

  const stats: ChatStreamProjectionStats = {
    inputObservations: relevant.length,
    surfaceFramesTotal: 0,
    chatFramesAccepted: 0,
    nonChatFramesSkipped: 0,
    budgetStarvedFrames: 0,
    sessionsReconstructed: 0,
    scanTruncated,
  };

  const buckets = new Map<string, SessionBucket>();
  const composerStates = new Map<string, SessionComposerState>();
  const commits: ComposerCommit[] = [];
  const collectorGaps: Array<{ timeMs: number; detail: string }> = [];

  let activeSessionKey: string | null = null;
  let activeSessionLastMs = 0;
  const sessionPresenceRanges = new Map<string, Array<{ fromMs: number; toMs: number }>>();

  function getComposerState(sessionKey: string): SessionComposerState {
    let state = composerStates.get(sessionKey);
    if (!state) {
      state = {
        episodeStartMs: null,
        latestNonEmptyText: '',
        lastNonEmptyMs: 0,
        lastNonEmptyEventId: '',
        hadAttachment: false,
        trailingKeys: '',
        sawReturnAtMs: null,
        currentlyNonEmpty: false,
      };
      composerStates.set(sessionKey, state);
    }
    return state;
  }

  function observeComposerSnapshot(
    sessionKey: string,
    rawText: string,
    eventTimeMs: number,
    eventId: string,
  ): void {
    const state = getComposerState(sessionKey);
    const empty = isEmptyComposer(rawText);
    if (!empty) {
      if (!state.currentlyNonEmpty) {
        state.episodeStartMs = eventTimeMs;
        state.hadAttachment = false;
        state.trailingKeys = '';
      }
      if (rawText.includes('\uFFFC')) {
        state.hadAttachment = true;
      }
      const cleaned = normalizeMessageText(rawText);
      if (
        cleaned.length > 0 ||
        state.latestNonEmptyText.length === 0 ||
        eventTimeMs - state.lastNonEmptyMs > 1500
      ) {
        state.latestNonEmptyText = cleaned;
      }
      state.lastNonEmptyMs = eventTimeMs;
      state.lastNonEmptyEventId = eventId;
      state.currentlyNonEmpty = true;
      state.trailingKeys = '';
    } else if (state.currentlyNonEmpty) {
      const draftText = state.latestNonEmptyText;
      if (draftText.length > 0 || state.hadAttachment) {
        commits.push({
          sessionKey,
          draftText,
          hadAttachment: state.hadAttachment,
          trailingKeys: state.trailingKeys,
          startMs: state.episodeStartMs ?? state.lastNonEmptyMs,
          clearMs: eventTimeMs,
          sawReturn: state.sawReturnAtMs !== null && eventTimeMs - state.sawReturnAtMs <= 2500,
          claimedText: false,
          claimedAttachment: false,
        });
      }
      state.episodeStartMs = null;
      state.latestNonEmptyText = '';
      state.hadAttachment = false;
      state.trailingKeys = '';
      state.sawReturnAtMs = null;
      state.currentlyNonEmpty = false;
    }
  }

  function recordSessionVisit(sessionKey: string, timeMs: number): void {
    let ranges = sessionPresenceRanges.get(sessionKey);
    if (!ranges) {
      ranges = [{ fromMs: timeMs, toMs: timeMs }];
      sessionPresenceRanges.set(sessionKey, ranges);
      return;
    }
    const last = ranges[ranges.length - 1]!;
    if (activeSessionKey === sessionKey) {
      last.toMs = Math.max(last.toMs, timeMs);
    } else {
      ranges.push({ fromMs: timeMs, toMs: timeMs });
    }
  }

  // Stage 1 + Stage 2 + Composer episode extraction in one chronological pass.
  for (const obs of relevant) {
    const payload = obs.payload;

    if (payload.kind === 'gap') {
      // Only treat real capture-loss exceptions as collector gaps; routine discarded boundaries
      // (such as focus changes or excluded private browser tabs) are not chat capture outages.
      if (classifyGap(payload) === 'exception') {
        const code = payload.diagnostic?.code ? `${payload.reason}:${payload.diagnostic.code}` : payload.reason;
        collectorGaps.push({ timeMs: obs.eventTimeMs, detail: code });
      }
      continue;
    }

    if (payload.kind === 'surface.snapshot') {
      stats.surfaceFramesTotal += 1;
      const extracted =
        appFamily === 'wechat' ? extractWeChatFrame(obs, payload) : extractQQFrame(obs, payload);
      if (!extracted) {
        stats.nonChatFramesSkipped += 1;
        continue;
      }
      stats.chatFramesAccepted += 1;
      if (extracted.rows.length === 0) {
        stats.budgetStarvedFrames += 1;
      }

      const prevSession = activeSessionKey;
      recordSessionVisit(extracted.sessionKey, obs.eventTimeMs);
      activeSessionKey = extracted.sessionKey;
      activeSessionLastMs = obs.eventTimeMs;

      let bucket = buckets.get(extracted.sessionKey);
      if (!bucket) {
        bucket = {
          sessionKey: extracted.sessionKey,
          sessionTitle: extracted.sessionTitle,
          chatKindHint: extracted.chatKindHint,
          ...(extracted.memberCount !== undefined ? { memberCount: extracted.memberCount } : {}),
          ...(extracted.selfNicknameHint !== undefined ? { selfNickname: extracted.selfNicknameHint } : {}),
          frameCount: 0,
          firstObservedMs: obs.eventTimeMs,
          lastObservedMs: obs.eventTimeMs,
          lastNonEmptyFrameMs: null,
          tape: [],
          tapeTrimmed: false,
          gaps: [],
          hasExplicitGroupSignal: extracted.chatKindHint === 'group',
        };
        buckets.set(extracted.sessionKey, bucket);
      }

      bucket.frameCount += 1;
      bucket.lastObservedMs = Math.max(bucket.lastObservedMs, obs.eventTimeMs);
      if (extracted.memberCount !== undefined) {
        bucket.memberCount = extracted.memberCount;
        bucket.hasExplicitGroupSignal = true;
      }
      if (extracted.chatKindHint === 'group') {
        bucket.chatKindHint = 'group';
        bucket.hasExplicitGroupSignal = true;
      } else if (bucket.chatKindHint === 'unknown' && extracted.chatKindHint === '1on1') {
        bucket.chatKindHint = '1on1';
      }
      if (extracted.selfNicknameHint && !bucket.selfNickname) {
        bucket.selfNickname = extracted.selfNicknameHint;
      }

      spliceFrameIntoBucket(bucket, extracted);

      // Update composer state only for the current frame's session (avoid cross-session clear false positives).
      if (
        extracted.composerText !== undefined &&
        (prevSession === null || prevSession === extracted.sessionKey || !isEmptyComposer(extracted.composerText))
      ) {
        observeComposerSnapshot(extracted.sessionKey, extracted.composerText, obs.eventTimeMs, obs.eventId);
      }
      continue;
    }

    if (payload.kind === 'text.snapshot' || payload.kind === 'text.changed') {
      const snap = payload.kind === 'text.changed' ? payload.after : payload;
      if (
        snap.valueState === 'read' &&
        snap.text !== undefined &&
        activeSessionKey !== null &&
        obs.eventTimeMs - activeSessionLastMs <= 20_000
      ) {
        observeComposerSnapshot(activeSessionKey, snap.text, obs.eventTimeMs, obs.eventId);
      }
      continue;
    }

    if (payload.kind === 'input.text') {
      if (activeSessionKey !== null && obs.eventTimeMs - activeSessionLastMs <= 20_000) {
        const state = getComposerState(activeSessionKey);
        if (payload.eventKind === 'return' && payload.modifiers.length === 0) {
          state.sawReturnAtMs = obs.eventTimeMs;
        } else if (payload.eventKind === 'text' && payload.text.length > 0) {
          if (!state.currentlyNonEmpty) {
            state.episodeStartMs = obs.eventTimeMs;
            state.lastNonEmptyMs = obs.eventTimeMs;
            state.lastNonEmptyEventId = obs.eventId;
          }
          state.trailingKeys = (state.trailingKeys + payload.text).slice(-64);
        }
      }
      continue;
    }
  }

  // Stage 3: Per-session chatKind resolution, attribution hierarchy, and coverage gaps.
  const filterTitle = options.sessionTitle?.toLowerCase();
  const projectedSessions: ProjectedChatSession[] = [];
  let truncated = scanTruncated;
  let truncationReason: string | undefined = scanTruncated ? 'scan-record-cap' : undefined;

  for (const bucket of buckets.values()) {
    if (filterTitle && !bucket.sessionTitle.toLowerCase().includes(filterTitle)) {
      continue;
    }

    // Stage 3A: Detect explicit WeChat group signals from deduplicated tape items before Pass A/B.
    let chatKind: ChatKind = bucket.chatKindHint;
    const shortSingleLineEntries = bucket.tape.filter(
      (e) => e.kind === 'message' && e.isShortSingleLine && e.height > 0,
    );
    if (appFamily === 'wechat' && chatKind !== 'group') {
      const hasGroupRowHeight = shortSingleLineEntries.some((e) => e.height >= 73 && e.height <= 86);
      const distinctQuotedAuthors = new Set(
        bucket.tape
          .map((e) => e.quote?.author)
          .filter((a): a is string => a !== undefined && a.length > 0),
      );
      if (bucket.hasExplicitGroupSignal || hasGroupRowHeight || distinctQuotedAuthors.size > 2) {
        chatKind = 'group';
      }
    }

    if (appFamily === 'wechat' && chatKind === 'group') {
      for (const entry of bucket.tape) {
        if (entry.kind === 'message' && entry.isShortSingleLine && entry.height >= 73 && entry.height <= 86) {
          entry.wechatGroupOtherHeader = true;
        }
      }
    }

    const ranges = sessionPresenceRanges.get(bucket.sessionKey) ?? [];
    for (let i = 1; i < ranges.length; i++) {
      const gapStart = ranges[i - 1]!.toMs;
      const gapEnd = ranges[i]!.fromMs;
      if (gapEnd - gapStart >= 2_000) {
        bucket.gaps.push({
          fromTimeMs: gapStart,
          toTimeMs: gapEnd,
          kind: 'session_switch',
          detail: 'switched to another chat session',
        });
      }
    }

    const sessionCollectorGaps = collectorGaps.filter(
      (g) => g.timeMs >= bucket.firstObservedMs && g.timeMs <= bucket.lastObservedMs,
    );
    for (const g of sessionCollectorGaps) {
      const prev = bucket.gaps[bucket.gaps.length - 1];
      if (prev && prev.kind === 'collector_gap' && g.timeMs - prev.toTimeMs <= 1500) {
        prev.toTimeMs = g.timeMs;
        if (!prev.detail.includes(g.detail)) prev.detail = `${prev.detail}, ${g.detail}`;
      } else {
        bucket.gaps.push({
          fromTimeMs: g.timeMs,
          toTimeMs: g.timeMs,
          kind: 'collector_gap',
          detail: g.detail,
        });
      }
    }
    bucket.gaps.sort((a, b) => a.fromTimeMs - b.fromTimeMs);
    if (bucket.gaps.length > MAX_GAPS_PER_SESSION) {
      bucket.gaps = bucket.gaps.slice(bucket.gaps.length - MAX_GAPS_PER_SESSION);
    }

    // Priority 1 & 2: Dividers, system notices, and 2D geometry (QQ).
    for (const entry of bucket.tape) {
      if (entry.kind === 'divider') {
        entry.speakerRole = 'system';
        entry.speakerName = null;
        entry.attributionBasis = 'insufficient_evidence';
        continue;
      }
      if (entry.kind === 'system_notice') {
        if (entry.firstPersonNotice) {
          entry.speakerRole = 'self';
          entry.speakerName = bucket.selfNickname ?? '我';
          entry.attributionBasis = 'system_first_person';
        } else {
          entry.speakerRole = 'system';
          entry.speakerName = null;
          entry.attributionBasis = 'insufficient_evidence';
        }
        continue;
      }
      if (entry.geomRole === 'self') {
        entry.speakerRole = 'self';
        entry.speakerName = entry.explicitAuthor ?? bucket.selfNickname ?? '我';
        if (entry.explicitAuthor && !bucket.selfNickname) {
          bucket.selfNickname = entry.explicitAuthor;
        }
        entry.attributionBasis = 'geometry_column';
      } else if (entry.geomRole === 'other') {
        entry.speakerRole = 'other';
        entry.speakerName = entry.explicitAuthor ?? (chatKind === '1on1' ? bucket.sessionTitle : null);
        entry.attributionBasis = 'geometry_column';
      }
    }

    // Priority 3: Composer commit matching bounded tightly around clearMs (never swallowing messages
    // from minutes earlier while a draft sat idle).
    const sessionCommits = commits.filter((c) => c.sessionKey === bucket.sessionKey);
    const commitInWindow = (commit: ComposerCommit, entry: TapeEntry): boolean => {
      const lowerBound = Math.max(commit.startMs - 500, commit.clearMs - 2500);
      return entry.firstSeenMs >= lowerBound && entry.firstSeenMs <= commit.clearMs + 4000;
    };

    for (const commit of sessionCommits) {
      if (commit.hadAttachment && !commit.claimedAttachment) {
        const mediaCandidate = bucket.tape.find(
          (entry) =>
            entry.kind === 'media_placeholder' &&
            entry.speakerRole === 'uncertain' &&
            entry.appearedLive &&
            commitInWindow(commit, entry),
        );
        if (mediaCandidate) {
          mediaCandidate.speakerRole = 'self';
          mediaCandidate.speakerName = bucket.selfNickname ?? '我';
          mediaCandidate.attributionBasis = 'composer_attachment';
          commit.claimedAttachment = true;
        }
      }

      if (commit.draftText.length > 0 && !commit.claimedText) {
        const exactCandidate = bucket.tape.find(
          (entry) =>
            entry.kind === 'message' &&
            entry.appearedLive &&
            !entry.wechatGroupOtherHeader &&
            (entry.speakerRole === 'uncertain' ||
              (entry.attributionBasis === 'geometry_column' && entry.speakerRole === 'self')) &&
            normalizeMessageText(entry.text) === commit.draftText &&
            commitInWindow(commit, entry),
        );
        if (exactCandidate) {
          if (exactCandidate.speakerRole === 'uncertain') {
            exactCandidate.speakerRole = 'self';
            exactCandidate.speakerName = bucket.selfNickname ?? '我';
            exactCandidate.attributionBasis = 'composer_exact';
          }
          commit.claimedText = true;
        }
      }
    }

    let levenshteinEvals = 0;
    for (const commit of sessionCommits) {
      if (commit.draftText.length === 0 || commit.claimedText) continue;
      let bestEntry: TapeEntry | null = null;
      let bestScore = 0;

      for (const entry of bucket.tape) {
        if (entry.kind !== 'message' || entry.speakerRole !== 'uncertain' || !entry.appearedLive) continue;
        if (entry.wechatGroupOtherHeader) continue;
        if (!commitInWindow(commit, entry)) continue;

        const normItem = normalizeMessageText(entry.text);
        if (normItem.length === 0) continue;

        let score = 0;
        const isPrefix = normItem.startsWith(commit.draftText);
        if (
          isPrefix &&
          (commit.draftText.length >= 4 ||
            (commit.draftText.length >= 1 && (commit.trailingKeys.length >= 2 || commit.sawReturn)))
        ) {
          score = 0.8 + Math.min(0.19, (commit.draftText.length / Math.max(normItem.length, 1)) * 0.19);
        } else if (Math.max(normItem.length, commit.draftText.length) >= 4) {
          const minLen = Math.min(normItem.length, commit.draftText.length, MAX_LEVENSHTEIN_CHARS);
          const maxLen = Math.min(Math.max(normItem.length, commit.draftText.length), MAX_LEVENSHTEIN_CHARS);
          if (maxLen > 0 && minLen / maxLen >= 0.72 && levenshteinEvals < MAX_LEVENSHTEIN_EVALS) {
            levenshteinEvals += 1;
            const sim = normalizedSimilarity(commit.draftText, normItem);
            if (sim >= 0.72) score = sim;
          }
        }

        if (score > bestScore) {
          bestScore = score;
          bestEntry = entry;
        }
      }

      if (bestEntry) {
        bestEntry.speakerRole = 'self';
        bestEntry.speakerName = bucket.selfNickname ?? '我';
        bestEntry.attributionBasis = 'composer_fuzzy_ime';
        commit.claimedText = true;
      }
    }

    const runQuotedAuthorAnchor = (selfOnly: boolean): void => {
      for (let i = 0; i < bucket.tape.length; i++) {
        const entry = bucket.tape[i]!;
        const quoteAuthor = entry.quote?.author;
        const quoteText = entry.quote?.text ? normalizeMessageText(entry.quote.text) : '';
        if (!quoteAuthor || quoteText.length === 0) continue;

        for (let j = i - 1; j >= 0; j--) {
          const prev = bucket.tape[j]!;
          if (prev.kind !== 'message') continue;
          const prevNorm = normalizeMessageText(prev.text);
          if (prevNorm.length === 0) continue;
          const matches =
            prevNorm === quoteText ||
            (prevNorm.length >= 8 &&
              quoteText.length >= 8 &&
              (prevNorm.startsWith(quoteText) || quoteText.startsWith(prevNorm)));
          if (!matches) continue;

          if (prev.speakerRole === 'self') {
            if (!bucket.selfNickname) bucket.selfNickname = quoteAuthor;
          } else if (prev.speakerRole === 'uncertain' || (prev.speakerRole === 'other' && prev.speakerName === null)) {
            const isSelf =
              bucket.selfNickname !== undefined &&
              normalizeSessionKey(quoteAuthor) === normalizeSessionKey(bucket.selfNickname);
            if (!selfOnly || isSelf) {
              prev.speakerRole = isSelf ? 'self' : 'other';
              prev.speakerName = quoteAuthor;
              prev.attributionBasis = 'quoted_author_anchor';
            }
          }
          break;
        }
      }
    };

    // Priority 4A: Learn selfNickname from already-confirmed self rows and anchor earlier self rows
    // BEFORE Stage 3B so headerless self-only group chats cannot slip past hasNonSelfShort.
    runQuotedAuthorAnchor(true);

    // Stage 3B: Confirm WeChat 1on1 only from >= 2 distinct tape entries all at ~57pt height,
    // including at least one non-self entry (preventing self-only group chats from misclassifying as 1on1).
    let inferredWeChatOneOnOne = false;
    if (appFamily === 'wechat' && chatKind === 'unknown') {
      const hasNonSelfShort = shortSingleLineEntries.some((e) => e.speakerRole !== 'self');
      if (
        shortSingleLineEntries.length >= 2 &&
        hasNonSelfShort &&
        shortSingleLineEntries.every((e) => e.height >= 48 && e.height <= 66)
      ) {
        chatKind = '1on1';
        inferredWeChatOneOnOne = true;
      }
    }

    // In a confirmed 1-on-1 chat without an explicit selfNickname, require positive evidence that
    // quotes use sessionTitle for the peer AND reference exactly one non-peer author before inferring
    // that unique non-peer author as self (avoids false positives if a peer's remark differs from nickname).
    // If >= 2 distinct non-peer authors are quoted in a WeChat session without a group header, reject 1on1.
    if (chatKind === '1on1') {
      let sawPeerQuotedAuthor = false;
      const nonPeerQuotedAuthors = new Map<string, string>();
      for (const entry of bucket.tape) {
        const qa = entry.quote?.author?.trim();
        if (!qa) continue;
        const normQa = normalizeSessionKey(qa);
        if (normQa === bucket.sessionKey) {
          sawPeerQuotedAuthor = true;
        } else if (!nonPeerQuotedAuthors.has(normQa)) {
          nonPeerQuotedAuthors.set(normQa, qa);
        }
      }
      if (nonPeerQuotedAuthors.size >= 2 && appFamily === 'wechat') {
        chatKind = 'unknown';
        inferredWeChatOneOnOne = false;
      } else if (sawPeerQuotedAuthor && nonPeerQuotedAuthors.size === 1 && !bucket.selfNickname) {
        bucket.selfNickname = [...nonPeerQuotedAuthors.values()][0]!;
      }
    }

    // Priority 4B: Full retroactive quoted-author anchoring (require >= 8 chars on both sides for prefix match).
    runQuotedAuthorAnchor(false);

    // Re-verify Stage 3B invariant after Priority 4B in case selfNickname inference promoted all short rows to self.
    if (inferredWeChatOneOnOne && !shortSingleLineEntries.some((e) => e.speakerRole !== 'self')) {
      chatKind = 'unknown';
    }

    // Priority 5 & 6: Remaining live rows vs pre-existing viewport rows.
    for (const entry of bucket.tape) {
      if (entry.kind === 'divider' || entry.kind === 'system_notice') continue;
      if (entry.speakerRole === 'self' && bucket.selfNickname && entry.speakerName === '我') {
        entry.speakerName = bucket.selfNickname;
      }
      if (entry.speakerRole !== 'uncertain') continue;

      if (entry.appearedLive) {
        const hasRecentCollectorGap = sessionCollectorGaps.some(
          (g) => g.timeMs <= entry.firstSeenMs && entry.firstSeenMs - g.timeMs <= 5000,
        );
        if (!hasRecentCollectorGap && chatKind === '1on1') {
          entry.speakerRole = 'other';
          entry.speakerName = bucket.sessionTitle;
          entry.attributionBasis = 'active_1on1_no_local_commit';
        } else if (!hasRecentCollectorGap && chatKind === 'group') {
          entry.speakerRole = 'other';
          entry.speakerName = null;
          entry.attributionBasis = 'insufficient_evidence';
        } else {
          entry.speakerRole = 'uncertain';
          entry.speakerName = null;
          entry.attributionBasis = 'insufficient_evidence';
        }
      }
    }

    const finalComposer = composerStates.get(bucket.sessionKey);
    const unsentDraft: UnsentComposerDraft | null =
      finalComposer && finalComposer.currentlyNonEmpty && finalComposer.latestNonEmptyText.length > 0
        ? {
            text: finalComposer.latestNonEmptyText,
            lastObservedMs: finalComposer.lastNonEmptyMs,
            sourceEventId: finalComposer.lastNonEmptyEventId,
          }
        : null;

    if (bucket.tapeTrimmed || bucket.tape.length > options.maxMessagesPerSession) {
      truncated = true;
      truncationReason ??= 'max-messages-per-session';
    }
    const slicedTape =
      bucket.tape.length > options.maxMessagesPerSession
        ? bucket.tape.slice(bucket.tape.length - options.maxMessagesPerSession)
        : bucket.tape;

    const items: ProjectedChatItem[] = slicedTape.map((entry, idx) => ({
      index: idx + 1,
      kind: entry.kind,
      text: entry.text,
      ...(entry.quote !== undefined ? { quote: entry.quote } : {}),
      speakerRole: entry.speakerRole,
      speakerName: entry.speakerName,
      attributionBasis: entry.attributionBasis,
      firstSeenMs: entry.firstSeenMs,
      lastSeenMs: entry.lastSeenMs,
      appearedLive: entry.appearedLive,
      sourceEventId: entry.sourceEventId,
    }));

    projectedSessions.push({
      sessionTitle: bucket.sessionTitle,
      chatKind,
      ...(bucket.memberCount !== undefined ? { memberCount: bucket.memberCount } : {}),
      ...(bucket.selfNickname !== undefined ? { selfNickname: bucket.selfNickname } : {}),
      frameCount: bucket.frameCount,
      firstObservedMs: bucket.firstObservedMs,
      lastObservedMs: bucket.lastObservedMs,
      items,
      unsentDraft,
      coverageGaps: bucket.gaps,
    });
  }

  projectedSessions.sort((a, b) => b.frameCount - a.frameCount || b.lastObservedMs - a.lastObservedMs);
  if (projectedSessions.length > options.maxSessions) {
    projectedSessions.length = options.maxSessions;
    truncated = true;
    truncationReason ??= 'max-sessions';
  }
  stats.sessionsReconstructed = projectedSessions.length;

  const result: HistoryChatStreamResult = {
    source: 'encrypted-history',
    untrustedData: true,
    supported: true,
    applicationId: options.applicationId,
    appFamily,
    truncated,
    ...(truncationReason !== undefined ? { truncationReason } : {}),
    stats,
    sessions: projectedSessions,
  };

  enforceByteBudget(result, maxBytes);
  return result;
}
