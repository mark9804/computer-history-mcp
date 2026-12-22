import assert from 'node:assert/strict';
import { mkdtemp, realpath, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import {
  HistoryChatStreamError,
  normalizeHistoryChatStreamRequest,
  projectChatStreams,
} from '../../src/host/service/chat-stream.ts';
import { AuthStore } from '../../src/server/auth-store.ts';
import { startHttpServer } from '../../src/server/http-server.ts';
import { buildBoundedToolResult, MAX_MCP_TOOL_OUTPUT_BYTES } from '../../src/server/mcp-handler.ts';
import type { CreateLeaseResponse } from '../../src/shared/api-types.ts';
import type { Observation, SurfaceNode } from '../../src/shared/protocol/generated.ts';
import { MemoryKeyProvider } from '../../src/storage/key-provider.ts';
import { SegmentStore } from '../../src/storage/segment-store.ts';
import { createMockHistoryService } from './mock-service.ts';

let seqCounter = 1;

function makeSurfaceObs(opts: {
  appId: string;
  timeMs: number;
  windowSize: { width: number; height: number };
  nodes: SurfaceNode[];
  truncated?: boolean;
  windowId?: string;
}): Observation {
  const seq = seqCounter++;
  return {
    protocolVersion: 1,
    type: 'observation',
    eventId: `inst:${seq}`,
    instanceId: 'inst',
    seq,
    eventTimeMs: opts.timeMs,
    monotonicMs: opts.timeMs,
    target: {
      kind: 'resolved',
      identity: {
        deviceId: 'Mac',
        osSessionId: 'os-1',
        desktopId: 'desk-1',
        processId: 1001,
        processStartTime: 'unix-ms:1000',
        applicationId: opts.appId,
        windowId: opts.windowId ?? `win-${seq}`,
        windowGeneration: seq,
      },
    },
    stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
    actor: 'unknown',
    relatedActionIds: [],
    payload: {
      kind: 'surface.snapshot',
      snapshotId: `snap-${seq}`,
      surfaceId: `surf-${seq}`,
      revision: 1,
      source: 'ax.tree',
      scope: 'window',
      mode: 'full',
      nodes: opts.nodes,
      geometry: {
        coordinateSpace: 'window-top-left-point',
        windowSize: opts.windowSize,
        observedAtMs: opts.timeMs,
      },
      captureStartMs: opts.timeMs - 10,
      captureEndMs: opts.timeMs,
      coverage: {
        status: opts.truncated ? 'partial' : 'complete',
        truncated: opts.truncated ?? false,
        missingReasons: opts.truncated ? ['bounded-ax-tree'] : [],
      },
      gate: { policyRevision: 1, privateState: 'normal', secure: 'not-declared-sensitive' },
      consistency: 'non-atomic',
    },
  };
}

function makeTextObs(appId: string, timeMs: number, text: string): Observation {
  const seq = seqCounter++;
  return {
    protocolVersion: 1,
    type: 'observation',
    eventId: `inst:${seq}`,
    instanceId: 'inst',
    seq,
    eventTimeMs: timeMs,
    monotonicMs: timeMs,
    target: {
      kind: 'resolved',
      identity: {
        deviceId: 'Mac',
        osSessionId: 'os-1',
        desktopId: 'desk-1',
        processId: 1001,
        processStartTime: 'unix-ms:1000',
        applicationId: appId,
        windowId: `win-${seq}`,
        windowGeneration: seq,
      },
    },
    stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
    actor: 'unknown',
    relatedActionIds: [],
    payload: {
      kind: 'text.snapshot',
      snapshotId: `tsnap-${seq}`,
      editSessionId: 'edit-1',
      nodeId: 'composer',
      source: 'ax.value',
      scope: 'field',
      valueState: 'read',
      text,
      range: { unit: 'utf16', start: 0, length: text.length },
      totalLength: text.length,
      composition: 'not-composing',
      captureStartMs: timeMs - 5,
      captureEndMs: timeMs,
      coverage: { status: 'complete', truncated: false, missingReasons: [] },
      gate: { policyRevision: 1, privateState: 'normal', secure: 'not-declared-sensitive' },
    },
  };
}

function makeInputObs(
  appId: string,
  timeMs: number,
  eventKind: 'text' | 'return',
  text: string,
): Observation {
  const seq = seqCounter++;
  return {
    protocolVersion: 1,
    type: 'observation',
    eventId: `inst:${seq}`,
    instanceId: 'inst',
    seq,
    eventTimeMs: timeMs,
    monotonicMs: timeMs,
    target: {
      kind: 'resolved',
      identity: {
        deviceId: 'Mac',
        osSessionId: 'os-1',
        desktopId: 'desk-1',
        processId: 1001,
        processStartTime: 'unix-ms:1000',
        applicationId: appId,
        windowId: `win-${seq}`,
        windowGeneration: seq,
      },
    },
    stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
    actor: 'unknown',
    relatedActionIds: [],
    payload: {
      kind: 'input.text',
      source: 'cg.unicode',
      scope: 'field',
      eventKind,
      text,
      modifiers: [],
      intervalStartMs: timeMs - 20,
      intervalEndMs: timeMs,
      eventCount: 1,
      surfaceId: 'surf-input',
      gate: { policyRevision: 1, privateState: 'normal', secure: 'not-declared-sensitive' },
      secureInput: 'inactive',
      coverage: { status: 'complete', truncated: false, missingReasons: [] },
      effect: 'unverified',
    },
  };
}

function makeWeChatFrame(
  timeMs: number,
  sessionTitle: string,
  rows: Array<{ text: string; y: number; h: number }>,
  composerText = '',
): Observation {
  const nodes: SurfaceNode[] = [
    {
      id: 'win',
      role: 'container',
      axRole: 'AXWindow',
      observedAtMs: timeMs,
      bounds: { x: 0, y: 0, width: 1002, height: 714 },
      boundsObservedAtMs: timeMs,
    },
    {
      id: 'title',
      parentId: 'win',
      role: 'text',
      axRole: 'AXStaticText',
      text: sessionTitle,
      observedAtMs: timeMs,
      bounds: { x: 316, y: 17, width: 180, height: 21 },
      boundsObservedAtMs: timeMs,
    },
    {
      id: 'list',
      parentId: 'win',
      role: 'container',
      axRole: 'AXList',
      observedAtMs: timeMs,
      bounds: { x: 300, y: 52, width: 698, height: 457 },
      boundsObservedAtMs: timeMs,
    },
    ...rows.map((r, i) => ({
      id: `row-${i}`,
      parentId: 'list',
      role: 'text' as const,
      axRole: 'AXStaticText',
      text: r.text,
      observedAtMs: timeMs,
      bounds: { x: 300, y: r.y, width: 698, height: r.h },
      boundsObservedAtMs: timeMs,
    })),
    {
      id: 'composer',
      parentId: 'win',
      role: 'editable',
      axRole: 'AXTextArea',
      text: composerText,
      focused: true,
      observedAtMs: timeMs,
      bounds: { x: 320, y: 518, width: 662, height: 140 },
      boundsObservedAtMs: timeMs,
    },
  ];
  return makeSurfaceObs({
    appId: 'com.tencent.xinWeChat',
    timeMs,
    windowSize: { width: 1002, height: 714 },
    nodes,
    truncated: true,
  });
}

test('WeChat 1-on-1 handles pre-existing history, upscroll prepend, divider expansion, IME race, U+FFFC, popups, and unsent draft', () => {
  const appId = 'com.tencent.xinWeChat';
  const t0 = 1_700_000_000_000;

  const observations: Observation[] = [
    // Initial viewport with pre-existing rows (appearedLive: false -> uncertain).
    makeWeChatFrame(t0, '联系人甲', [
      { text: 'Earlier note one', y: -20, h: 57 },
      { text: '15:28', y: 40, h: 41 },
      { text: '历史记录第二条消息', y: 81, h: 57 },
    ]),
    // Popup "图片和视频" (no AXList) must be skipped cleanly.
    makeSurfaceObs({
      appId,
      timeMs: t0 + 1000,
      windowSize: { width: 1824, height: 922 },
      nodes: [
        {
          id: 'pwin',
          role: 'container',
          axRole: 'AXWindow',
          text: '图片和视频',
          observedAtMs: t0 + 1000,
          bounds: { x: 0, y: 0, width: 1824, height: 922 },
        },
      ],
    }),
    // User scrolls UP revealing older message "旧消息零" -> prepended with appearedLive: false.
    makeWeChatFrame(t0 + 2000, '联系人甲', [
      { text: '旧消息零', y: 12, h: 57 },
      { text: 'Earlier note one', y: 69, h: 57 },
      { text: '15:28', y: 126, h: 41 },
    ]),
    // User pastes image U+FFFC and sends -> composer_attachment.
    makeTextObs(appId, t0 + 5000, '\uFFFC'),
    makeInputObs(appId, t0 + 5200, 'return', '\n'),
    makeTextObs(appId, t0 + 5300, ''),
    makeWeChatFrame(t0 + 5600, '联系人甲', [
      { text: '15:28', y: 40, h: 41 },
      { text: '历史记录第二条消息', y: 81, h: 57 },
      { text: '15:56', y: 138, h: 41 },
      { text: '图片', y: 179, h: 180 },
    ]),
    // IME Space+Return race: composer only snapshots prefix before clearing while trailing pinyin hits input.text.
    makeTextObs(appId, t0 + 9000, '我'),
    makeInputObs(appId, t0 + 9120, 'text', 'ceshifasong '),
    makeInputObs(appId, t0 + 9180, 'return', '\n'),
    makeTextObs(appId, t0 + 9250, ''),
    makeWeChatFrame(t0 + 9600, '联系人甲', [
      { text: '历史记录第二条消息', y: 24, h: 57 },
      // Transient WeChat time divider expansion must align with "15:56" without duplicating rows.
      { text: '5月10日 星期六 15:56', y: 81, h: 41 },
      { text: '图片', y: 122, h: 180 },
      { text: '我测试发送消息', y: 302, h: 57 },
    ]),
    // Collaborator replies (zero local commit -> active_1on1_no_local_commit).
    makeWeChatFrame(t0 + 15000, '联系人甲', [
      { text: '15:56', y: 40, h: 41 },
      { text: '图片', y: 81, h: 180 },
      { text: '我测试发送消息', y: 261, h: 57 },
      { text: '收到没问题', y: 318, h: 57 },
    ]),
    // User types English word inside Chinese sentence: IME return confirms "draft" without clearing composer!
    makeTextObs(appId, t0 + 20000, '正在编写示例 draft'),
    makeInputObs(appId, t0 + 20100, 'return', '\n'),
    makeTextObs(appId, t0 + 21000, '正在编写示例 draft 尚未发送'),
    makeWeChatFrame(
      t0 + 22000,
      '联系人甲',
      [
        { text: '15:56', y: 40, h: 41 },
        { text: '图片', y: 81, h: 180 },
        { text: '我测试发送消息', y: 261, h: 57 },
        { text: '收到没问题', y: 318, h: 57 },
      ],
      '正在编写示例 draft 尚未发送',
    ),
  ];

  const res = projectChatStreams(observations, { applicationId: appId });
  assert.equal(res.supported, true);
  assert.equal(res.appFamily, 'wechat');
  assert.equal(res.stats.nonChatFramesSkipped, 1);
  assert.equal(res.sessions.length, 1);

  const session = res.sessions[0]!;
  assert.equal(session.sessionTitle, '联系人甲');
  assert.equal(session.chatKind, '1on1');

  const texts = session.items.map((i) => i.text);
  assert.deepEqual(texts, [
    '旧消息零',
    'Earlier note one',
    '15:28',
    '历史记录第二条消息',
    '15:56',
    '[图片]',
    '我测试发送消息',
    '收到没问题',
  ]);

  // Pre-existing + upscrolled items remain honestly uncertain.
  assert.equal(session.items[0]!.appearedLive, false);
  assert.equal(session.items[0]!.speakerRole, 'uncertain');
  assert.equal(session.items[3]!.speakerRole, 'uncertain');

  // Attachment send, IME fuzzy send, and 1-on-1 collaborator reply.
  assert.equal(session.items[5]!.speakerRole, 'self');
  assert.equal(session.items[5]!.attributionBasis, 'composer_attachment');
  assert.equal(session.items[6]!.speakerRole, 'self');
  assert.equal(session.items[6]!.attributionBasis, 'composer_fuzzy_ime');
  assert.equal(session.items[7]!.speakerRole, 'other');
  assert.equal(session.items[7]!.speakerName, '联系人甲');
  assert.equal(session.items[7]!.attributionBasis, 'active_1on1_no_local_commit');

  // Unsent draft survives IME return confirmation without emitting a false commit.
  assert.ok(session.unsentDraft);
  assert.equal(session.unsentDraft.text, '正在编写示例 draft 尚未发送');
});

test('WeChat group chat detects +22pt other-member header height and handles mixed U+FFFC + text split', () => {
  const appId = 'com.tencent.xinWeChat';
  const t0 = 1_700_001_000_000;

  const observations: Observation[] = [
    makeWeChatFrame(t0, '工程讨论组', [
      { text: '早上好', y: 0, h: 79 },
      { text: '进度正常', y: 79, h: 79 },
      { text: '15:30', y: 158, h: 41 },
      { text: '进度正常', y: 199, h: 57 },
    ]),
    // User sends mixed attachment + text in a single Return -> WeChat splits into 2 rows!
    makeTextObs(appId, t0 + 3000, '\uFFFC附加上传后的说明文本'),
    makeInputObs(appId, t0 + 3100, 'return', '\n'),
    makeTextObs(appId, t0 + 3200, ''),
    makeWeChatFrame(t0 + 3600, '工程讨论组', [
      { text: '15:30', y: 40, h: 41 },
      { text: '进度正常', y: 81, h: 57 },
      { text: '图片', y: 138, h: 170 },
      { text: '附加上传后的说明文本', y: 308, h: 57 },
    ]),
    // Another group member replies (h=79, no local commit) -> must NOT be named "工程讨论组"!
    makeWeChatFrame(t0 + 8000, '工程讨论组', [
      { text: '进度正常', y: 24, h: 57 },
      { text: '图片', y: 81, h: 170 },
      { text: '附加上传后的说明文本', y: 251, h: 57 },
      { text: '收到更新', y: 308, h: 79 },
    ]),
  ];

  const res = projectChatStreams(observations, { applicationId: appId });
  assert.equal(res.sessions.length, 1);
  const group = res.sessions[0]!;
  assert.equal(group.chatKind, 'group');

  const imgRow = group.items.find((i) => i.text === '[图片]')!;
  const textRow = group.items.find((i) => i.text === '附加上传后的说明文本')!;
  const otherRow = group.items.find((i) => i.text === '收到更新')!;

  assert.equal(imgRow.speakerRole, 'self');
  assert.equal(imgRow.attributionBasis, 'composer_attachment');
  assert.equal(textRow.speakerRole, 'self');
  assert.equal(textRow.attributionBasis, 'composer_exact');
  assert.equal(otherRow.speakerRole, 'other');
  assert.equal(otherRow.speakerName, null);
  assert.equal(otherRow.attributionBasis, 'insufficient_evidence');
});

test('QQ NT extracts 2-column alignment, quoted replies, profile self nickname, and ignores clipped stubs and budget-starved frames', () => {
  const appId = 'com.tencent.qq';
  const t0 = 1_700_002_000_000;

  const messageFrame = makeSurfaceObs({
    appId,
    timeMs: t0,
    windowSize: { width: 970, height: 784 },
    truncated: true,
    nodes: [
      { id: 'win', role: 'container', axRole: 'AXWindow', text: 'QQ', observedAtMs: t0, bounds: { x: 0, y: 0, width: 970, height: 784 } },
      // Composer defining chat pane [278..786], y >= 623.
      { id: 'comp', role: 'editable', axRole: 'AXTextArea', text: '\n', focused: true, observedAtMs: t0, bounds: { x: 278, y: 623, width: 508, height: 157 } },
      // Header band: group title + member count.
      { id: 'hdr-btn', role: 'container', axRole: 'AXButton', text: '每周同步群', observedAtMs: t0, bounds: { x: 294, y: 57, width: 108, height: 22 } },
      { id: 'hdr-txt', parentId: 'hdr-btn', role: 'text', axRole: 'AXStaticText', text: '每周同步群', observedAtMs: t0, bounds: { x: 296, y: 58, width: 71, height: 19 } },
      { id: 'hdr-cnt', parentId: 'hdr-btn', role: 'text', axRole: 'AXStaticText', text: '(17)', observedAtMs: t0, bounds: { x: 371, y: 58, width: 29, height: 19 } },
      // Clipped height=1 off-screen stubs stacked at y=92 (must be dropped).
      { id: 'clip-1', role: 'text', axRole: 'AXStaticText', text: '顶部裁切占位文本', observedAtMs: t0, bounds: { x: 348, y: 92, width: 84, height: 1 } },
      { id: 'clip-t', role: 'text', axRole: 'AXStaticText', text: '21:18', observedAtMs: t0, bounds: { x: 517, y: 92, width: 30, height: 2 } },
      // Orphan top-clipped sender header with no bubble body (must be dropped).
      { id: 'orphan-row', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 278, y: 103, width: 508, height: 164 } },
      { id: 'orphan-hdr', parentId: 'orphan-row', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 109, width: 150, height: 18 } },
      { id: 'orphan-name', parentId: 'orphan-hdr', role: 'text', axRole: 'AXStaticText', text: 'Alice', observedAtMs: t0, bounds: { x: 338, y: 111, width: 43, height: 14 } },
      // Left-aligned other message from Alice.
      { id: 'r1', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 278, y: 355, width: 508, height: 72 } },
      { id: 'r1-hdr', parentId: 'r1', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 361, width: 83, height: 18 } },
      { id: 'r1-name', parentId: 'r1-hdr', role: 'text', axRole: 'AXStaticText', text: 'Alice', observedAtMs: t0, bounds: { x: 338, y: 363, width: 43, height: 14 } },
      { id: 'r1-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 381, width: 76, height: 38 } },
      { id: 'r1-txt', parentId: 'r1-bub', role: 'text', axRole: 'AXStaticText', text: '稍后同步进度', observedAtMs: t0, bounds: { x: 348, y: 392, width: 56, height: 16 } },
      // Right-aligned self message with nested indented quoted reply.
      { id: 'r2', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 278, y: 435, width: 508, height: 140 } },
      { id: 'r2-hdr', parentId: 'r2', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 614, y: 441, width: 112, height: 18 } },
      { id: 'r2-name', parentId: 'r2-hdr', role: 'text', axRole: 'AXStaticText', text: 'UserSelf', observedAtMs: t0, bounds: { x: 654, y: 443, width: 72, height: 14 } },
      { id: 'r2-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 594, y: 461, width: 132, height: 106 } },
      { id: 'r2-in', parentId: 'r2-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 604, y: 471, width: 112, height: 86 } },
      { id: 'r2-q', parentId: 'r2-in', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 604, y: 471, width: 112, height: 54 } },
      { id: 'r2-qa', parentId: 'r2-q', role: 'text', axRole: 'AXStaticText', text: 'Alice', observedAtMs: t0, bounds: { x: 616, y: 477, width: 43, height: 14 } },
      { id: 'r2-qt', parentId: 'r2-q', role: 'text', axRole: 'AXStaticText', text: '稍后同步进度', observedAtMs: t0, bounds: { x: 616, y: 499, width: 48, height: 14 } },
      { id: 'r2-body', parentId: 'r2-in', role: 'text', axRole: 'AXStaticText', text: '好的收到马上处理', observedAtMs: t0, bounds: { x: 604, y: 538, width: 112, height: 16 } },
    ],
  });

  // Subsequent frame where focus moves to left nav button "空间" -> 0 message rows, but provides top-left profile nickname.
  const starvedFrame = makeSurfaceObs({
    appId,
    timeMs: t0 + 4800,
    windowSize: { width: 970, height: 784 },
    truncated: true,
    nodes: [
      { id: 'win2', role: 'container', axRole: 'AXWindow', text: 'QQ', observedAtMs: t0 + 4800, bounds: { x: 0, y: 0, width: 970, height: 784 } },
      { id: 'avatar', role: 'container', axRole: 'AXButton', text: 'UserSelf的头像', observedAtMs: t0 + 4800, bounds: { x: 68, y: 8, width: 24, height: 24 } },
      { id: 'nav', role: 'container', axRole: 'AXButton', text: '空间', focused: true, observedAtMs: t0 + 4800, bounds: { x: 12, y: 128, width: 36, height: 36 } },
      { id: 'hdr2', role: 'container', axRole: 'AXButton', text: '每周同步群', observedAtMs: t0 + 4800, bounds: { x: 294, y: 57, width: 108, height: 22 } },
      { id: 'comp2', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0 + 4800, bounds: { x: 278, y: 623, width: 508, height: 157 } },
    ],
  });

  const res = projectChatStreams([messageFrame, starvedFrame], { applicationId: appId });
  assert.equal(res.supported, true);
  assert.equal(res.appFamily, 'qq');
  assert.equal(res.stats.chatFramesAccepted, 2);
  assert.equal(res.stats.budgetStarvedFrames, 1);
  assert.equal(res.sessions.length, 1);

  const session = res.sessions[0]!;
  assert.equal(session.sessionTitle, '每周同步群');
  assert.equal(session.chatKind, 'group');
  assert.equal(session.memberCount, 17);
  assert.equal(session.selfNickname, 'UserSelf');
  assert.equal(session.unsentDraft, null);
  assert.equal(session.coverageGaps.length, 0);

  // Only the 2 real in-viewport bubbles remain (clipped stubs and orphan sender header dropped).
  assert.equal(session.items.length, 2);
  assert.equal(session.items[0]!.text, '稍后同步进度');
  assert.equal(session.items[0]!.speakerRole, 'other');
  assert.equal(session.items[0]!.speakerName, 'Alice');
  assert.equal(session.items[0]!.attributionBasis, 'geometry_column');

  assert.equal(session.items[1]!.text, '好的收到马上处理');
  assert.equal(session.items[1]!.speakerRole, 'self');
  assert.equal(session.items[1]!.speakerName, 'UserSelf');
  assert.equal(session.items[1]!.attributionBasis, 'geometry_column');
  assert.deepEqual(session.items[1]!.quote, { author: 'Alice', text: '稍后同步进度' });
});

test('Discarded gaps do not veto 1-on-1 attribution and QQ same-line inline spans join cleanly', () => {
  const appId = 'com.tencent.xinWeChat';
  const t0 = 1_700_003_000_000;
  const gapSeq = seqCounter++;
  const discardedGap: Observation = {
    protocolVersion: 1,
    type: 'observation',
    eventId: `inst:${gapSeq}`,
    instanceId: 'inst',
    seq: gapSeq,
    eventTimeMs: t0 + 1500,
    monotonicMs: t0 + 1500,
    target: { kind: 'unresolved', reason: 'policy-boundary' },
    stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
    actor: 'unknown',
    relatedActionIds: [],
    payload: {
      kind: 'gap',
      reason: 'policy-boundary',
      count: 1,
      diagnostic: { code: 'browser-excluded' },
    },
  };
  const res = projectChatStreams(
    [
      makeWeChatFrame(t0, '联系人甲', [
        { text: '你好', y: 40, h: 57 },
        { text: '测试', y: 97, h: 57 },
      ]),
      discardedGap,
      makeWeChatFrame(t0 + 2000, '联系人甲', [
        { text: '你好', y: 40, h: 57 },
        { text: '测试', y: 97, h: 57 },
        { text: '收到', y: 154, h: 57 },
      ]),
    ],
    { applicationId: appId },
  );
  const s = res.sessions[0]!;
  assert.equal(s.coverageGaps.length, 0);
  assert.equal(s.items[2]!.speakerRole, 'other');
  assert.equal(s.items[2]!.speakerName, '联系人甲');
  assert.equal(s.items[2]!.attributionBasis, 'active_1on1_no_local_commit');

  // QQ inline spans on identical y join without artificial newlines.
  const qqInline = makeSurfaceObs({
    appId: 'com.tencent.qq',
    timeMs: t0,
    windowSize: { width: 970, height: 784 },
    nodes: [
      { id: 'c', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0, bounds: { x: 278, y: 623, width: 680, height: 157 } },
      { id: 'h', role: 'container', axRole: 'AXButton', text: '联系人乙', observedAtMs: t0, bounds: { x: 294, y: 57, width: 80, height: 22 } },
      { id: 'r', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 278, y: 300, width: 680, height: 60 } },
      { id: 'b', parentId: 'r', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 306, width: 160, height: 48 } },
      { id: 's1', parentId: 'b', role: 'text', axRole: 'AXStaticText', text: '第一段文本', observedAtMs: t0, bounds: { x: 348, y: 312, width: 56, height: 16 } },
      { id: 's2', parentId: 'b', role: 'text', axRole: 'AXStaticText', text: '，', observedAtMs: t0, bounds: { x: 404, y: 312, width: 10, height: 16 } },
      { id: 's3', parentId: 'b', role: 'text', axRole: 'AXStaticText', text: '第二段', observedAtMs: t0, bounds: { x: 414, y: 312, width: 42, height: 16 } },
    ],
  });
  const qqRes = projectChatStreams([qqInline], { applicationId: 'com.tencent.qq' });
  assert.equal(qqRes.sessions[0]!.items[0]!.text, '第一段文本，第二段');
});

test('SegmentStore.chatStream supports case-insensitive lookup, text.changed, unsupported apps, and forget erasure', async (t) => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'chmcp-chat-store-')));
  t.after(async () => {
    await rm(dir, { recursive: true, force: true });
  });

  const keyProvider = new MemoryKeyProvider();
  await keyProvider.getOrCreateKey();
  const store = await SegmentStore.open({
    root: dir,
    keyProvider,
  });
  t.after(async () => {
    await store.close();
  });

  const baseMs = Date.now() - 60_000;
  const f1 = makeWeChatFrame(baseMs, '合作者A', [
    { text: '早安', y: 40, h: 57 },
    { text: '准备开会', y: 97, h: 57 },
  ]);
  const draftSnap = makeTextObs('com.tencent.xinWeChat', baseMs + 1000, '好的马上到');
  const clearChanged: Observation = {
    ...makeTextObs('com.tencent.xinWeChat', baseMs + 1200, ''),
    target: draftSnap.target,
    payload: {
      kind: 'text.changed',
      baseSnapshotId: draftSnap.payload.kind === 'text.snapshot' ? draftSnap.payload.snapshotId : 'base',
      after: {
        kind: 'text.snapshot',
        snapshotId: `tsnap-after-${seqCounter++}`,
        editSessionId: 'edit-1',
        nodeId: 'composer',
        source: 'ax.value',
        scope: 'field',
        valueState: 'read',
        text: '',
        range: { unit: 'utf16', start: 0, length: 0 },
        totalLength: 0,
        composition: 'not-composing',
        captureStartMs: baseMs + 1195,
        captureEndMs: baseMs + 1200,
        coverage: { status: 'complete', truncated: false, missingReasons: [] },
        gate: { policyRevision: 1, privateState: 'normal', secure: 'not-declared-sensitive' },
      },
    },
  };
  const f2 = makeWeChatFrame(baseMs + 1600, '合作者A', [
    { text: '早安', y: 40, h: 57 },
    { text: '准备开会', y: 97, h: 57 },
    { text: '好的马上到', y: 154, h: 57 },
  ]);

  for (const obs of [f1, draftSnap, clearChanged, f2]) {
    await store.append(obs);
  }

  // Case-insensitive lookup ("com.tencent.xinwechat" matches stored "com.tencent.xinWeChat").
  const res = await store.chatStream({
    applicationId: 'com.tencent.xinwechat',
    fromTimeMs: baseMs - 1000,
    toTimeMs: baseMs + 5000,
  });
  assert.equal(res.supported, true);
  assert.equal(res.source, 'encrypted-history');
  assert.equal(res.untrustedData, true);
  assert.equal(res.sessions.length, 1);
  assert.equal(res.sessions[0]!.items[2]!.text, '好的马上到');
  assert.equal(res.sessions[0]!.items[2]!.speakerRole, 'self');
  assert.equal(res.sessions[0]!.items[2]!.attributionBasis, 'composer_exact');

  // Unsupported application fast-path.
  const unsupported = await store.chatStream({ applicationId: 'org.blenderfoundation.blender' });
  assert.equal(unsupported.supported, false);
  assert.equal(unsupported.appFamily, null);
  assert.deepEqual(unsupported.sessions, []);

  // Forget all immediately erases stored sessions from chatStream.
  await store.forget({ all: true });
  const afterForget = await store.chatStream({ applicationId: 'com.tencent.xinWeChat' });
  assert.equal(afterForget.supported, true);
  assert.equal(afterForget.sessions.length, 0);
});

test('MCP history_chat_stream enforces read scope, strict argument validation, and 64 KiB structured truncation', async () => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'chmcp-chat-mcp-')));

  const service = createMockHistoryService(dir);
  await service.initializeKey();

  const t0 = 1_700_003_000_000;
  service.seedObservation(
    makeWeChatFrame(t0, '测试联系人', [
      { text: '第一句', y: 40, h: 57 },
      { text: '第二句', y: 97, h: 57 },
    ]),
  );

  const authStore = await AuthStore.open({ dataDir: dir });
  const srv = await startHttpServer({ dataDir: dir, authStore, service, port: 0 });
  try {
  const readLease: CreateLeaseResponse = await authStore.createLease({ label: 'reader', scopes: ['read'], ttlMs: null });
  const pauseLease: CreateLeaseResponse = await authStore.createLease({ label: 'pauser', scopes: ['pause'], ttlMs: null });

  const callMcp = async (token: string, body: unknown) => {
    const r = await fetch(srv.mcpUrl, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/json',
        Accept: 'application/json',
      },
      body: JSON.stringify(body),
    });
    return (await r.json()) as {
      result?: { content?: Array<{ text: string }>; isError?: boolean };
      error?: { code: number; message: string };
    };
  };

  // Valid read call succeeds with untrustedData + safetyNote.
  const okRes = await callMcp(readLease.token, {
    jsonrpc: '2.0',
    id: 1,
    method: 'tools/call',
    params: {
      name: 'history_chat_stream',
      arguments: { applicationId: 'com.tencent.xinWeChat', sessionTitle: '测试' },
    },
  });
  assert.ok(okRes.result?.content?.[0]?.text);
  const parsed = JSON.parse(okRes.result!.content![0]!.text) as {
    safetyNote: string;
    supported: boolean;
    untrustedData: boolean;
    sessions: Array<{ sessionTitle: string; items: Array<{ text: string }> }>;
  };
  assert.equal(parsed.supported, true);
  assert.equal(parsed.untrustedData, true);
  assert.ok(parsed.safetyNote.includes('untrusted'));
  assert.equal(parsed.sessions[0]!.sessionTitle, '测试联系人');

  // Pause-only lease rejected with -32003.
  const forbidden = await callMcp(pauseLease.token, {
    jsonrpc: '2.0',
    id: 2,
    method: 'tools/call',
    params: { name: 'history_chat_stream', arguments: { applicationId: 'com.tencent.xinWeChat' } },
  });
  assert.equal(forbidden.error?.code, -32003);

  // Invalid parameters rejected with -32602.
  for (const badArgs of [
    { applicationId: '' },
    { applicationId: 'com.tencent.xinWeChat', fromTimeMs: 200, toTimeMs: 100 },
    { applicationId: 'com.tencent.xinWeChat', unknownFlag: true },
  ]) {
    const bad = await callMcp(readLease.token, {
      jsonrpc: '2.0',
      id: 3,
      method: 'tools/call',
      params: { name: 'history_chat_stream', arguments: badArgs },
    });
    assert.equal(bad.error?.code, -32602);
  }

  // Request validator rejects inverted range and unknown keys directly.
  assert.throws(
    () => normalizeHistoryChatStreamRequest({ applicationId: 'com.tencent.qq', fromTimeMs: 5, toTimeMs: 1 }),
    (err: unknown) => err instanceof HistoryChatStreamError && err.code === 'invalid-chat-stream-query',
  );

  // Byte-budget truncation keeps newest messages under maxBytes.
  const bigFrames: Observation[] = [];
  const bigRows: Array<{ text: string; y: number; h: number }> = [];
  for (let i = 0; i < 40; i++) {
    bigRows.push({ text: `msg-${String(i).padStart(2, '0')}-${'a'.repeat(120)}`, y: i * 60, h: 57 });
  }
  bigFrames.push(makeWeChatFrame(t0, '长对话', bigRows));
  const budgeted = projectChatStreams(bigFrames, { applicationId: 'com.tencent.xinWeChat' }, { maxBytes: 2400 });
  assert.equal(budgeted.truncated, true);
  assert.equal(budgeted.truncationReason, 'byte-budget');
  assert.ok(Buffer.byteLength(JSON.stringify(budgeted), 'utf8') <= 2400);
  const keptTexts = budgeted.sessions[0]!.items.map((i) => i.text);
  assert.ok(keptTexts[keptTexts.length - 1]!.startsWith('msg-39-'));

  // MCP buildBoundedToolResult trims oversized multi-session payloads structurally <= 64 KiB.
  const hugePayload = {
    safetyNote: 'note',
    source: 'encrypted-history',
    untrustedData: true,
    supported: true,
    applicationId: 'com.tencent.xinWeChat',
    appFamily: 'wechat',
    truncated: false,
    stats: { sessionsReconstructed: 10 },
    sessions: Array.from({ length: 10 }, (_, idx) => ({
      sessionTitle: `S${idx}`,
      items: Array.from({ length: 25 }, (__, j) => ({
        index: j + 1,
        text: `session-${idx}-item-${j}-${'x'.repeat(350)}`,
      })),
    })),
  };
  const bounded = buildBoundedToolResult(hugePayload, 99);
  const envelopeBytes = Buffer.byteLength(JSON.stringify({ jsonrpc: '2.0', id: 99, result: bounded }), 'utf8');
  assert.ok(envelopeBytes <= MAX_MCP_TOOL_OUTPUT_BYTES);
  const boundedObj = JSON.parse(bounded.content[0]!.text) as {
    truncated: boolean;
    truncationReason: string;
    sessions: unknown[];
  };
  assert.equal(boundedObj.truncated, true);
  assert.equal(boundedObj.truncationReason, 'mcp-output-ceiling-64kib');
  assert.ok(Array.isArray(boundedObj.sessions) && boundedObj.sessions.length >= 1 && boundedObj.sessions.length < 10);

  // Single-session > 64 KiB payload trims oldest leading items while keeping valid structured JSON <= 64 KiB.
  const singleHugePayload = {
    safetyNote: 'note',
    source: 'encrypted-history',
    untrustedData: true,
    supported: true,
    applicationId: 'com.tencent.xinWeChat',
    appFamily: 'wechat',
    truncated: false,
    stats: { sessionsReconstructed: 1 },
    sessions: [
      {
        sessionTitle: 'GiantSession',
        items: Array.from({ length: 120 }, (_, j) => ({
          index: j + 1,
          text: `item-${String(j).padStart(3, '0')}-${'z'.repeat(700)}`,
        })),
      },
    ],
  };
  const singleBounded = buildBoundedToolResult(singleHugePayload, 100);
  const singleBytes = Buffer.byteLength(JSON.stringify({ jsonrpc: '2.0', id: 100, result: singleBounded }), 'utf8');
  assert.ok(singleBytes <= MAX_MCP_TOOL_OUTPUT_BYTES);
  const singleObj = JSON.parse(singleBounded.content[0]!.text) as {
    truncated: boolean;
    truncationReason: string;
    sessions: Array<{ items: Array<{ text: string }> }>;
  };
  assert.equal(singleObj.truncated, true);
  assert.equal(singleObj.truncationReason, 'mcp-output-ceiling-64kib');
  assert.ok(singleObj.sessions[0]!.items.length >= 1 && singleObj.sessions[0]!.items.length < 120);
  assert.ok(singleObj.sessions[0]!.items.at(-1)!.text.startsWith('item-119-'));

  // Prototype pollution and malformed UTF-16 surrogate rejected by request validator.
  const protoPolluted = JSON.parse('{"applicationId":"com.tencent.qq","__proto__":{"polluted":true}}');
  assert.throws(() => normalizeHistoryChatStreamRequest(protoPolluted), HistoryChatStreamError);
  assert.throws(
    () => normalizeHistoryChatStreamRequest({ applicationId: 'com.tencent.qq', sessionTitle: '\uD800' }),
    HistoryChatStreamError,
  );
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('Regression: LCS multi-row interior insertion, long-lived draft window, quote min-length, self-only group, and gap-first byte budget', () => {
  const appId = 'com.tencent.xinWeChat';
  const t0 = 1_700_004_000_000;

  // P1-2: Multi-row interior insertion between LCS anchors preserves exact order [A, X, Y, B, C].
  const lcsRes = projectChatStreams(
    [
      makeWeChatFrame(t0, '顺序测试', [
        { text: 'A', y: 0, h: 57 },
        { text: 'B', y: 57, h: 57 },
        { text: 'C', y: 114, h: 57 },
      ]),
      makeWeChatFrame(t0 + 1000, '顺序测试', [
        { text: 'A', y: 0, h: 57 },
        { text: 'X', y: 57, h: 57 },
        { text: 'Y', y: 114, h: 57 },
        { text: 'B', y: 171, h: 57 },
        { text: 'C', y: 228, h: 57 },
      ]),
    ],
    { applicationId: appId },
  );
  assert.deepEqual(
    lcsRes.sessions[0]!.items.map((i) => i.text),
    ['A', 'X', 'Y', 'B', 'C'],
  );

  // P1-5: Long-lived draft typed at t=0 and deleted at t=90s must NEVER steal other's "好的" from t=60s.
  const staleDraftRes = projectChatStreams(
    [
      makeWeChatFrame(t0, '草稿测试', [
        { text: '你好', y: 0, h: 57 },
        { text: '在吗', y: 57, h: 57 },
      ]),
      makeTextObs(appId, t0 + 1000, '好的'),
      makeWeChatFrame(
        t0 + 60_000,
        '草稿测试',
        [
          { text: '你好', y: 0, h: 57 },
          { text: '在吗', y: 57, h: 57 },
          { text: '好的', y: 114, h: 57 },
        ],
        '好的',
      ),
      makeTextObs(appId, t0 + 90_000, ''),
      makeWeChatFrame(t0 + 90_500, '草稿测试', [
        { text: '你好', y: 0, h: 57 },
        { text: '在吗', y: 57, h: 57 },
        { text: '好的', y: 114, h: 57 },
      ]),
    ],
    { applicationId: appId },
  );
  const incomingOk = staleDraftRes.sessions[0]!.items[2]!;
  assert.equal(incomingOk.text, '好的');
  assert.equal(incomingOk.speakerRole, 'other');
  assert.equal(incomingOk.attributionBasis, 'active_1on1_no_local_commit');

  // P2-2 + P2-4: Anchored first-person notice does not flip "你撤回了一条消息？" to self;
  // short 1-char "我" is never prefix-matched by an 8+ char quote to poison selfNickname.
  const quoteRes = projectChatStreams(
    [
      makeWeChatFrame(t0, '引文测试', [
        { text: '开场', y: 0, h: 57 },
        { text: '你好', y: 57, h: 57 },
      ]),
      makeTextObs(appId, t0 + 1000, '我'),
      makeTextObs(appId, t0 + 1200, ''),
      makeWeChatFrame(t0 + 1500, '引文测试', [
        { text: '开场', y: 0, h: 57 },
        { text: '你好', y: 57, h: 57 },
        { text: '我', y: 114, h: 57 },
      ]),
      makeWeChatFrame(t0 + 3000, '引文测试', [
        { text: '开场', y: 0, h: 57 },
        { text: '你好', y: 57, h: 57 },
        { text: '我', y: 114, h: 57 },
        { text: '你撤回了一条消息？', y: 171, h: 57 },
        { text: '同意\n引用 别人昵称 的消息 : 我今天下午三点开会', y: 228, h: 80 },
      ]),
    ],
    { applicationId: appId },
  );
  const qs = quoteRes.sessions[0]!;
  assert.equal(qs.selfNickname, undefined);
  assert.equal(qs.items[3]!.speakerRole, 'other');
  assert.equal(qs.items[2]!.speakerName, '我');

  // P2-5: A single short self message repeated over multiple frames must NOT classify unknown chat as 1on1.
  const singleSelfRes = projectChatStreams(
    [
      makeWeChatFrame(t0, '未知群名', [{ text: '图片', y: 0, h: 160 }]),
      makeTextObs(appId, t0 + 500, '嗯'),
      makeTextObs(appId, t0 + 700, ''),
      makeWeChatFrame(t0 + 1000, '未知群名', [
        { text: '图片', y: 0, h: 160 },
        { text: '嗯', y: 160, h: 57 },
      ]),
      makeWeChatFrame(t0 + 2000, '未知群名', [
        { text: '图片', y: 0, h: 160 },
        { text: '嗯', y: 160, h: 57 },
      ]),
    ],
    { applicationId: appId },
  );
  assert.equal(singleSelfRes.sessions[0]!.chatKind, 'unknown');

  // P1-6: enforceByteBudget trims coverageGaps before dropping real chat messages.
  const gapFloodObs: Observation[] = [
    makeWeChatFrame(t0, '断流压测', [
      { text: '消息一', y: 0, h: 57 },
      { text: '消息二', y: 57, h: 57 },
    ]),
  ];
  for (let i = 0; i < 60; i++) {
    const gs = seqCounter++;
    gapFloodObs.push({
      protocolVersion: 1,
      type: 'observation',
      eventId: `inst:${gs}`,
      instanceId: 'inst',
      seq: gs,
      eventTimeMs: t0 + 2000 + i * 2000,
      monotonicMs: t0 + 2000 + i * 2000,
      target: { kind: 'unresolved', reason: 'policy-boundary' },
      stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
      actor: 'unknown',
      relatedActionIds: [],
      payload: { kind: 'gap', reason: 'timeout', count: 1, diagnostic: { code: 'read-deadline' } },
    });
  }
  gapFloodObs.push(
    makeWeChatFrame(t0 + 130_000, '断流压测', [
      { text: '消息一', y: 0, h: 57 },
      { text: '消息二', y: 57, h: 57 },
      { text: '消息三', y: 114, h: 57 },
    ]),
  );
  const gapBudgeted = projectChatStreams(gapFloodObs, { applicationId: appId }, { maxBytes: 2200 });
  assert.equal(gapBudgeted.truncated, true);
  assert.ok(Buffer.byteLength(JSON.stringify(gapBudgeted), 'utf8') <= 2200);
  assert.equal(gapBudgeted.sessions[0]!.items.length, 3);
  assert.ok(gapBudgeted.sessions[0]!.coverageGaps.length <= 16);

  // R2 P2-1 & P2-3: Colloquial sentences starting with "你通过扫描..." / "你拍了拍我？" / "我刚拍了拍他，他没回"
  // must stay ordinary messages, and an oversized unsentDraft must be dropped before wiping items.
  const noticeAndDraftRes = projectChatStreams(
    [
      makeWeChatFrame(t0, '正则与草稿测试', [
        { text: '早安', y: 0, h: 57 },
        { text: '测试', y: 57, h: 57 },
      ]),
      makeWeChatFrame(
        t0 + 2000,
        '正则与草稿测试',
        [
          { text: '早安', y: 0, h: 57 },
          { text: '测试', y: 57, h: 57 },
          { text: '你通过扫描什么二维码进的群？', y: 114, h: 57 },
          { text: '你拍了拍我？', y: 171, h: 57 },
          { text: '我刚拍了拍他，他没回', y: 228, h: 57 },
        ],
        'd'.repeat(2200),
      ),
    ],
    { applicationId: appId },
    { maxBytes: 2400 },
  );
  const ndSession = noticeAndDraftRes.sessions[0]!;
  assert.equal(ndSession.unsentDraft, null);
  assert.equal(ndSession.items.length, 5);
  assert.equal(ndSession.items[2]!.kind, 'message');
  assert.equal(ndSession.items[2]!.speakerRole, 'other');
  assert.equal(ndSession.items[3]!.kind, 'message');
  assert.equal(ndSession.items[3]!.speakerRole, 'other');
  assert.equal(ndSession.items[4]!.kind, 'message');
  assert.equal(ndSession.items[4]!.speakerRole, 'other');
});

test('Regression: QQ top search field, wide self bubble alignment, bubble "15:30" / notice protection, multiline non-quote, jitter spans, and cluster isolation', () => {
  const appId = 'com.tencent.qq';
  const t0 = 1_700_005_000_000;

  const frame = makeSurfaceObs({
    appId,
    timeMs: t0,
    windowSize: { width: 970, height: 784 },
    truncated: true,
    nodes: [
      { id: 'win', role: 'container', axRole: 'AXWindow', text: 'QQ', observedAtMs: t0, bounds: { x: 0, y: 0, width: 970, height: 784 }, boundsObservedAtMs: t0 },
      // P1-4: Top-left search AXTextField appears BEFORE bottom chat AXTextArea.
      { id: 'search', role: 'editable', axRole: 'AXTextField', text: '', observedAtMs: t0, bounds: { x: 68, y: 16, width: 180, height: 28 }, boundsObservedAtMs: t0 },
      { id: 'comp', role: 'editable', axRole: 'AXTextArea', text: '\n', focused: true, observedAtMs: t0, bounds: { x: 278, y: 623, width: 508, height: 157 }, boundsObservedAtMs: t0 },
      { id: 'hdr', role: 'container', axRole: 'AXButton', text: '每周同步群', observedAtMs: t0, bounds: { x: 294, y: 57, width: 108, height: 22 }, boundsObservedAtMs: t0 },
      { id: 'cnt', parentId: 'hdr', role: 'text', axRole: 'AXStaticText', text: '(17)', observedAtMs: t0, bounds: { x: 371, y: 58, width: 29, height: 19 }, boundsObservedAtMs: t0 },
      // P1-3: Wide right-aligned self bubble (x=356..721 -> distRight=65, distLeft=78) must NOT flip to other.
      { id: 'r1', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 278, y: 110, width: 508, height: 72 }, boundsObservedAtMs: t0 },
      { id: 'r1-hdr', parentId: 'r1', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 614, y: 116, width: 112, height: 18 }, boundsObservedAtMs: t0 },
      { id: 'r1-name', parentId: 'r1-hdr', role: 'text', axRole: 'AXStaticText', text: 'UserSelf', observedAtMs: t0, bounds: { x: 654, y: 118, width: 72, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'r1-bub', parentId: 'r1', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 356, y: 136, width: 365, height: 40 }, boundsObservedAtMs: t0 },
      { id: 'r1-txt', parentId: 'r1-bub', role: 'text', axRole: 'AXStaticText', text: '这是一条比较长的本人右对齐测试消息内容确认不会被反转', observedAtMs: t0, bounds: { x: 366, y: 146, width: 345, height: 16 }, boundsObservedAtMs: t0 },
      // P2-2: Left-aligned other replying "15:30" must stay other message, never divider.
      { id: 'r2', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 278, y: 200, width: 508, height: 72 }, boundsObservedAtMs: t0 },
      { id: 'r2-hdr', parentId: 'r2', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 206, width: 80, height: 18 }, boundsObservedAtMs: t0 },
      { id: 'r2-name', parentId: 'r2-hdr', role: 'text', axRole: 'AXStaticText', text: 'Alice', observedAtMs: t0, bounds: { x: 338, y: 208, width: 43, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'r2-bub', parentId: 'r2', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 226, width: 64, height: 38 }, boundsObservedAtMs: t0 },
      { id: 'r2-txt', parentId: 'r2-bub', role: 'text', axRole: 'AXStaticText', text: '15:30', observedAtMs: t0, bounds: { x: 348, y: 236, width: 40, height: 16 }, boundsObservedAtMs: t0 },
      // P2-3: Normal multi-line bubble with h=14 leaves inside same bubble parent (NOT quote) + 1px y-jitter spans.
      { id: 'r3', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 278, y: 290, width: 508, height: 90 }, boundsObservedAtMs: t0 },
      { id: 'r3-hdr', parentId: 'r3', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 296, width: 80, height: 18 }, boundsObservedAtMs: t0 },
      { id: 'r3-name', parentId: 'r3-hdr', role: 'text', axRole: 'AXStaticText', text: 'Bob', observedAtMs: t0, bounds: { x: 338, y: 298, width: 40, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'r3-bub', parentId: 'r3', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 316, width: 160, height: 56 }, boundsObservedAtMs: t0 },
      { id: 'r3-l1a', parentId: 'r3-bub', role: 'text', axRole: 'AXStaticText', text: '第一行', observedAtMs: t0, bounds: { x: 348, y: 322, width: 42, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'r3-l1b', parentId: 'r3-bub', role: 'text', axRole: 'AXStaticText', text: '！', observedAtMs: t0, bounds: { x: 390, y: 321, width: 12, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'r3-l2', parentId: 'r3-bub', role: 'text', axRole: 'AXStaticText', text: '第二行', observedAtMs: t0, bounds: { x: 348, y: 344, width: 42, height: 14 }, boundsObservedAtMs: t0 },
      // P2-1: Unclustered right-side leaf right below r3 (within 15pt) must NOT merge into r3's explicit container!
      { id: 'u-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 640, y: 390, width: 86, height: 34 }, boundsObservedAtMs: t0 },
      { id: 'u-txt', parentId: 'u-bub', role: 'text', axRole: 'AXStaticText', text: '收到', observedAtMs: t0, bounds: { x: 650, y: 398, width: 40, height: 16 }, boundsObservedAtMs: t0 },
    ],
  });

  const res = projectChatStreams([frame], { applicationId: appId });
  assert.equal(res.sessions.length, 1);
  const items = res.sessions[0]!.items;
  assert.equal(items.length, 4);

  assert.equal(items[0]!.speakerRole, 'self');
  assert.equal(items[0]!.speakerName, 'UserSelf');

  assert.equal(items[1]!.kind, 'message');
  assert.equal(items[1]!.text, '15:30');
  assert.equal(items[1]!.speakerRole, 'other');
  assert.equal(items[1]!.speakerName, 'Alice');

  assert.equal(items[2]!.quote, undefined);
  assert.equal(items[2]!.text, '第一行！\n第二行');
  assert.equal(items[2]!.speakerRole, 'other');
  assert.equal(items[2]!.speakerName, 'Bob');

  assert.equal(items[3]!.text, '收到');
  assert.equal(items[3]!.speakerRole, 'self');

  // R2 P2-2: Two unclustered leaves sharing a full-width list parentId 300pt apart never merge.
  const fullListFrame = makeSurfaceObs({
    appId,
    timeMs: t0 + 1000,
    windowSize: { width: 970, height: 784 },
    nodes: [
      { id: 'comp2', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0 + 1000, bounds: { x: 278, y: 623, width: 508, height: 157 }, boundsObservedAtMs: t0 + 1000 },
      { id: 'hdr2', role: 'container', axRole: 'AXButton', text: '列表隔离', observedAtMs: t0 + 1000, bounds: { x: 294, y: 57, width: 108, height: 22 }, boundsObservedAtMs: t0 + 1000 },
      { id: 'msg-list', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 1000, bounds: { x: 278, y: 90, width: 508, height: 520 }, boundsObservedAtMs: t0 + 1000 },
      { id: 'inner-row', parentId: 'msg-list', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 1000, bounds: { x: 278, y: 240, width: 508, height: 60 }, boundsObservedAtMs: t0 + 1000 },
      { id: 'mid-txt', parentId: 'inner-row', role: 'text', axRole: 'AXStaticText', text: '中间消息', observedAtMs: t0 + 1000, bounds: { x: 348, y: 260, width: 56, height: 16 }, boundsObservedAtMs: t0 + 1000 },
      { id: 'top-un', parentId: 'msg-list', role: 'text', axRole: 'AXStaticText', text: '顶部消息', observedAtMs: t0 + 1000, bounds: { x: 348, y: 140, width: 56, height: 16 }, boundsObservedAtMs: t0 + 1000 },
      { id: 'bot-un', parentId: 'msg-list', role: 'text', axRole: 'AXStaticText', text: '底部消息', observedAtMs: t0 + 1000, bounds: { x: 348, y: 440, width: 56, height: 16 }, boundsObservedAtMs: t0 + 1000 },
    ],
  });
  const listRes = projectChatStreams([fullListFrame], { applicationId: appId });
  assert.deepEqual(
    listRes.sessions[0]!.items.map((i) => i.text),
    ['顶部消息', '中间消息', '底部消息'],
  );
});

test('Regression: SegmentStore.chatStream isolates target-app scan cap from unrelated exception gaps', async (t) => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'chmcp-chat-gap-iso-')));
  t.after(async () => {
    await rm(dir, { recursive: true, force: true });
  });
  const keyProvider = new MemoryKeyProvider();
  await keyProvider.getOrCreateKey();
  const store = await SegmentStore.open({ root: dir, keyProvider });
  t.after(async () => {
    await store.close();
  });

  const baseMs = Date.now() - 120_000;
  await store.append(makeWeChatFrame(baseMs, '隔离测试', [{ text: '保留消息', y: 40, h: 57 }]));

  // Append unrelated unresolved exception gaps strictly AFTER the WeChat window.
  for (let i = 0; i < 20; i++) {
    const gs = seqCounter++;
    await store.append({
      protocolVersion: 1,
      type: 'observation',
      eventId: `inst:${gs}`,
      instanceId: 'inst',
      seq: gs,
      eventTimeMs: baseMs + 10_000 + i * 1000,
      monotonicMs: baseMs + 10_000 + i * 1000,
      target: { kind: 'unresolved', reason: 'policy-boundary' },
      stamp: { captureEpoch: 1, foregroundGeneration: 1, focusGeneration: 1, policyRevision: 1 },
      actor: 'unknown',
      relatedActionIds: [],
      payload: { kind: 'gap', reason: 'timeout', count: 1, diagnostic: { code: 'read-deadline' } },
    });
  }

  const res = await store.chatStream({ applicationId: 'com.tencent.xinWeChat' });
  assert.equal(res.sessions.length, 1);
  assert.equal(res.sessions[0]!.items[0]!.text, '保留消息');
  assert.equal(res.sessions[0]!.coverageGaps.length, 0);
  assert.equal(res.stats.scanTruncated, false);
});

test('Regression: linear quote and member-count parsers handle edge cases and adversarial ReDoS inputs in O(n)', () => {
  const wechatApp = 'com.tencent.xinWeChat';
  const qqApp = 'com.tencent.qq';
  const t0 = 1_700_006_000_000;

  // 1. Member-count suffix edge cases on WeChat and QQ.
  const memberRes = projectChatStreams(
    [
      makeWeChatFrame(t0, 'Project (Alpha) (17)', [{ text: 'm1', y: 0, h: 57 }]),
      makeWeChatFrame(t0 + 1000, 'Project (Alpha)', [{ text: 'm2', y: 0, h: 57 }]),
      makeWeChatFrame(t0 + 2000, '(17)', [{ text: 'm3', y: 0, h: 57 }]),
    ],
    { applicationId: wechatApp },
  );
  const byTitle = new Map(memberRes.sessions.map((s) => [s.sessionTitle, s]));
  assert.equal(byTitle.get('Project (Alpha)')?.memberCount, 17);
  assert.equal(byTitle.get('(17)')?.memberCount, undefined);

  const qqSuffixFrame = makeSurfaceObs({
    appId: qqApp,
    timeMs: t0,
    windowSize: { width: 970, height: 784 },
    nodes: [
      { id: 'c', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0, bounds: { x: 278, y: 623, width: 508, height: 157 }, boundsObservedAtMs: t0 },
      { id: 'h', role: 'container', axRole: 'AXButton', text: '研发群 (Beta) (42)', observedAtMs: t0, bounds: { x: 294, y: 57, width: 180, height: 22 }, boundsObservedAtMs: t0 },
      { id: 'm', role: 'text', axRole: 'AXStaticText', text: 'hello', observedAtMs: t0, bounds: { x: 348, y: 200, width: 60, height: 16 }, boundsObservedAtMs: t0 },
    ],
  });
  const qqSuffixRes = projectChatStreams([qqSuffixFrame], { applicationId: qqApp });
  assert.equal(qqSuffixRes.sessions[0]!.sessionTitle, '研发群 (Beta)');
  assert.equal(qqSuffixRes.sessions[0]!.memberCount, 42);

  // 2. WeChat quote edge cases: fullwidth colon + multiline quote, nickname containing "的消息",
  // and non-quote "\n引用" line inside message body before the real quote block.
  const quoteEdgeRes = projectChatStreams(
    [
      makeWeChatFrame(t0, '引用边界', [
        { text: '第一行\n第二行\n引用\t张三的消息：\n引文第一行\n引文第二行', y: 0, h: 96 },
        { text: '好的\n引用 谁的消息 的消息 : 测试原文', y: 100, h: 80 },
        { text: '请看\n引用 文献1\n引用 李四 的消息 : 真正原文', y: 190, h: 90 },
      ]),
    ],
    { applicationId: wechatApp },
  );
  const qItems = quoteEdgeRes.sessions[0]!.items;
  assert.equal(qItems[0]!.text, '第一行\n第二行');
  assert.deepEqual(qItems[0]!.quote, { author: '张三', text: '引文第一行\n引文第二行' });
  assert.equal(qItems[1]!.text, '好的');
  assert.deepEqual(qItems[1]!.quote, { author: '谁的消息', text: '测试原文' });
  assert.equal(qItems[2]!.text, '请看\n引用 文献1');
  assert.deepEqual(qItems[2]!.quote, { author: '李四', text: '真正原文' });

  // 3. Adversarial CodeQL js/polynomial-redos inputs (100k+ chars each) must run linearly (< 100 ms total).
  const advSpaces = ' '.repeat(100_000);
  const advFrames = [
    makeWeChatFrame(t0 + 10_000, `群聊${advSpaces}测试`, [
      { text: `正文\n引用 ${'  '.repeat(50_000)}x`, y: 0, h: 60 },
      { text: `正文\n引用 a${advSpaces}x`, y: 70, h: 60 },
      { text: `正文\n引用 a的消息:${advSpaces}`, y: 140, h: 60 },
      { text: `正文\n引用 a${'的消息   '.repeat(20_000)}x`, y: 210, h: 60 },
    ]),
    makeWeChatFrame(t0 + 11_000, `群聊${advSpaces}(abc)`, [{ text: 'ok', y: 0, h: 57 }]),
  ];
  const startedMs = performance.now();
  const advRes = projectChatStreams(advFrames, { applicationId: wechatApp }, { maxBytes: 1_000_000 });
  const elapsedMs = performance.now() - startedMs;
  assert.ok(elapsedMs < 100, `Expected linear parsing (< 100ms), took ${elapsedMs.toFixed(1)}ms`);
  assert.equal(advRes.sessions.length, 2);
  assert.equal(advRes.sessions[0]!.memberCount, undefined);
  assert.equal(advRes.sessions[0]!.items.every((item) => item.quote === undefined), true);
  assert.equal(advRes.sessions[1]!.memberCount, undefined);
});

test('Regression: QQ centered dropzone overlays, unread marker, reaction pills, level badges, unsplit wrappers, and orphan headers', () => {
  const appId = 'com.tencent.qq';
  const t0 = 1_700_007_000_000;

  // Frame 1 synthetic QQ NT group geometry fixture:
  // - Centered drag-drop overlay labels at paneCenterX=532 must be ignored.
  // - Left-aligned genuine message saying "以文件形式发送" must be preserved.
  // - Unwrapped sender headers ("LV"/"100"/"活跃达人" + "成员甲", "LV"/"100"/"资深" + "Charlie")
  //   must pair with bubbles 15-20pt below without leaking badge glyphs as author or body.
  // - Multi-subgroup bubble root wrapping tall quote + @mention + reply text must unify.
  const frame1 = makeSurfaceObs({
    appId,
    timeMs: t0,
    windowSize: { width: 970, height: 784 },
    truncated: true,
    nodes: [
      { id: 'comp', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0, bounds: { x: 278, y: 623, width: 508, height: 157 }, boundsObservedAtMs: t0 },
      { id: 'hdr-btn', role: 'container', axRole: 'AXButton', text: '架构讨论群', observedAtMs: t0, bounds: { x: 294, y: 57, width: 157, height: 22 }, boundsObservedAtMs: t0 },
      { id: 'hdr-cnt', role: 'text', axRole: 'AXStaticText', text: '(86)', observedAtMs: t0, bounds: { x: 416, y: 58, width: 33, height: 19 }, boundsObservedAtMs: t0 },
      // Centered hidden drag-drop overlay (paneCenterX = 532)
      { id: 'ov1-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 483, y: 346, width: 98, height: 21 }, boundsObservedAtMs: t0 },
      { id: 'ov1-t', parentId: 'ov1-g', role: 'text', axRole: 'AXStaticText', text: '以文件形式发送', observedAtMs: t0, bounds: { x: 483, y: 348, width: 98, height: 17 }, boundsObservedAtMs: t0 },
      { id: 'ov2-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 430, y: 368, width: 204, height: 17 }, boundsObservedAtMs: t0 },
      { id: 'ov2-t', parentId: 'ov2-g', role: 'text', axRole: 'AXStaticText', text: '保留格式与文件名，便于识别和管理。', observedAtMs: t0, bounds: { x: 430, y: 369, width: 204, height: 15 }, boundsObservedAtMs: t0 },
      // Message 1: Genuine left-aligned chat bubble that happens to say "以文件形式发送"
      { id: 'm1-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 225, width: 242, height: 18 }, boundsObservedAtMs: t0 },
      { id: 'm1-bdg', parentId: 'm1-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 226, width: 81, height: 16 }, boundsObservedAtMs: t0 },
      { id: 'm1-lv', parentId: 'm1-bdg', role: 'text', axRole: 'AXStaticText', text: 'LV', observedAtMs: t0, bounds: { x: 342, y: 228, width: 13, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'm1-num', parentId: 'm1-bdg', role: 'text', axRole: 'AXStaticText', text: '100', observedAtMs: t0, bounds: { x: 354, y: 228, width: 19, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'm1-rank', parentId: 'm1-bdg', role: 'text', axRole: 'AXStaticText', text: '活跃达人', observedAtMs: t0, bounds: { x: 374, y: 228, width: 41, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'm1-name', parentId: 'm1-hdr', role: 'text', axRole: 'AXStaticText', text: '成员甲', observedAtMs: t0, bounds: { x: 422, y: 227, width: 25, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'm1-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 253, width: 98, height: 22 }, boundsObservedAtMs: t0 },
      { id: 'm1-txt', parentId: 'm1-bub', role: 'text', axRole: 'AXStaticText', text: '以文件形式发送', observedAtMs: t0, bounds: { x: 348, y: 256, width: 98, height: 16 }, boundsObservedAtMs: t0 },
      // Message 2: Unwrapped header ("Charlie") + 20pt gap to 142pt multi-subgroup bubble with tall quote + @mention + reply
      { id: 'm2-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 305, width: 428, height: 18 }, boundsObservedAtMs: t0 },
      { id: 'm2-bdg', parentId: 'm2-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 306, width: 81, height: 16 }, boundsObservedAtMs: t0 },
      { id: 'm2-lv', parentId: 'm2-bdg', role: 'text', axRole: 'AXStaticText', text: 'LV', observedAtMs: t0, bounds: { x: 342, y: 308, width: 13, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'm2-num', parentId: 'm2-bdg', role: 'text', axRole: 'AXStaticText', text: '100', observedAtMs: t0, bounds: { x: 354, y: 308, width: 19, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'm2-rank', parentId: 'm2-bdg', role: 'text', axRole: 'AXStaticText', text: '资深', observedAtMs: t0, bounds: { x: 374, y: 308, width: 21, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'm2-name', parentId: 'm2-hdr', role: 'text', axRole: 'AXStaticText', text: 'Charlie', observedAtMs: t0, bounds: { x: 422, y: 307, width: 49, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'm2-root', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 335, width: 214, height: 142 }, boundsObservedAtMs: t0 },
      { id: 'm2-qbox', parentId: 'm2-root', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 335, width: 214, height: 110 }, boundsObservedAtMs: t0 },
      { id: 'm2-qtxt', parentId: 'm2-qbox', role: 'text', axRole: 'AXStaticText', text: '前序议题', observedAtMs: t0, bounds: { x: 360, y: 341, width: 74, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'm2-atg', parentId: 'm2-root', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 458, width: 214, height: 16 }, boundsObservedAtMs: t0 },
      { id: 'm2-att', parentId: 'm2-atg', role: 'text', axRole: 'AXStaticText', text: '@MemberD', observedAtMs: t0, bounds: { x: 348, y: 458, width: 74, height: 16 }, boundsObservedAtMs: t0 },
      { id: 'm2-body', parentId: 'm2-root', role: 'text', axRole: 'AXStaticText', text: ' 请确认', observedAtMs: t0, bounds: { x: 423, y: 458, width: 56, height: 16 }, boundsObservedAtMs: t0 },
      // Tiny reaction pill "1" below bubble must be ignored (not author "1" or standalone message).
      { id: 'm2-rx-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 373, y: 496, width: 6, height: 16 }, boundsObservedAtMs: t0 },
      { id: 'm2-rx-t', parentId: 'm2-rx-g', role: 'text', axRole: 'AXStaticText', text: '1', observedAtMs: t0, bounds: { x: 373, y: 497, width: 6, height: 14 }, boundsObservedAtMs: t0 },
    ],
  });

  // Frame 2 synthetic unsplit 184pt full-width wrapper straddling centered "新消息" + "21:25" + 2 headers.
  const frame2 = makeSurfaceObs({
    appId,
    timeMs: t0 + 5000,
    windowSize: { width: 970, height: 784 },
    truncated: true,
    nodes: [
      { id: 'comp2', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0 + 5000, bounds: { x: 278, y: 623, width: 508, height: 157 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'hdr2-btn', role: 'container', axRole: 'AXButton', text: '设计评审群', observedAtMs: t0 + 5000, bounds: { x: 294, y: 57, width: 162, height: 22 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'hdr2-cnt', role: 'text', axRole: 'AXStaticText', text: '(190)', observedAtMs: t0 + 5000, bounds: { x: 460, y: 58, width: 40, height: 19 }, boundsObservedAtMs: t0 + 5000 },
      // Unsplit full-width section wrapper spanning y=352..536 containing "新消息", "21:25", and a message below
      { id: 'sec', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 5000, bounds: { x: 278, y: 352, width: 508, height: 184 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'unread', parentId: 'sec', role: 'text', axRole: 'AXStaticText', text: '新消息', observedAtMs: t0 + 5000, bounds: { x: 514, y: 361, width: 36, height: 14 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'div-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 5000, bounds: { x: 278, y: 400, width: 508, height: 16 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'div-t', parentId: 'div-g', role: 'text', axRole: 'AXStaticText', text: '21:25', observedAtMs: t0 + 5000, bounds: { x: 516, y: 401, width: 32, height: 14 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a1-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 5000, bounds: { x: 338, y: 430, width: 174, height: 18 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a1-bdg', parentId: 'a1-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 5000, bounds: { x: 338, y: 431, width: 38, height: 16 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a1-role', parentId: 'a1-bdg', role: 'text', axRole: 'AXStaticText', text: '管理员', observedAtMs: t0 + 5000, bounds: { x: 342, y: 433, width: 30, height: 12 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a1-name', parentId: 'a1-hdr', role: 'text', axRole: 'AXStaticText', text: 'Diana', observedAtMs: t0 + 5000, bounds: { x: 380, y: 432, width: 47, height: 14 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a1-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 5000, bounds: { x: 348, y: 458, width: 154, height: 22 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a1-txt', parentId: 'a1-bub', role: 'text', axRole: 'AXStaticText', text: '第一条普通群聊测试消息', observedAtMs: t0 + 5000, bounds: { x: 348, y: 461, width: 154, height: 16 }, boundsObservedAtMs: t0 + 5000 },
      // Bottom-clipped real bubble (h=10) below a second header must stay intact!
      { id: 'a2-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 5000, bounds: { x: 338, y: 542, width: 174, height: 18 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a2-name', parentId: 'a2-hdr', role: 'text', axRole: 'AXStaticText', text: 'Diana', observedAtMs: t0 + 5000, bounds: { x: 380, y: 544, width: 47, height: 14 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a2-outer', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 5000, bounds: { x: 338, y: 562, width: 174, height: 21 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a2-inner', parentId: 'a2-outer', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 5000, bounds: { x: 348, y: 570, width: 154, height: 13 }, boundsObservedAtMs: t0 + 5000 },
      { id: 'a2-txt', parentId: 'a2-inner', role: 'text', axRole: 'AXStaticText', text: '第二条底部裁切测试消息', observedAtMs: t0 + 5000, bounds: { x: 348, y: 573, width: 154, height: 10 }, boundsObservedAtMs: t0 + 5000 },
    ],
  });

  const res = projectChatStreams([frame1, frame2], { applicationId: appId });
  const byTitle = new Map(res.sessions.map((s) => [s.sessionTitle, s]));

  const groupA = byTitle.get('架构讨论群')!;
  assert.equal(groupA.items.length, 2);
  assert.equal(groupA.items[0]!.text, '以文件形式发送');
  assert.equal(groupA.items[0]!.speakerRole, 'other');
  assert.equal(groupA.items[0]!.speakerName, '成员甲');
  assert.equal(groupA.items[1]!.text, '@MemberD请确认');
  assert.equal(groupA.items[1]!.speakerRole, 'other');
  assert.equal(groupA.items[1]!.speakerName, 'Charlie');
  assert.deepEqual(groupA.items[1]!.quote, { text: '前序议题' });

  const groupB = byTitle.get('设计评审群')!;
  assert.deepEqual(
    groupB.items.map((i) => ({ kind: i.kind, text: i.text, role: i.speakerRole, name: i.speakerName })),
    [
      { kind: 'system_notice', text: '新消息', role: 'system', name: null },
      { kind: 'divider', text: '21:25', role: 'system', name: null },
      { kind: 'message', text: '第一条普通群聊测试消息', role: 'other', name: 'Diana' },
      { kind: 'message', text: '第二条底部裁切测试消息', role: 'other', name: 'Diana' },
    ],
  );
});

test('Regression: WeChat 1-on-1 self-quote inference, non-peer ambiguity guard, and custom first-person pat notice', () => {
  const appId = 'com.tencent.xinWeChat';
  const t0 = 1_700_008_000_000;

  // 1. Confirmed 1-on-1 chat with no local typing commits: quotes reference BOTH sessionTitle (peer)
  //    and unique second author ("UserSelf") -> infer selfNickname and anchor self vs other accurately.
  const oneOnOneRes = projectChatStreams(
    [
      makeWeChatFrame(t0, '合作者乙', [
        { text: '方案甲参数偏大', y: 0, h: 57 },
        { text: '目前延迟已经达标', y: 57, h: 57 },
        { text: '建议切换轻量模块重新跑两组对照实验', y: 114, h: 57 },
        { text: '轻量模块体积减半\n引用 UserSelf 的消息 : 方案甲参数偏大', y: 171, h: 88 },
        { text: '那这两组今天先启动吗\n引用 合作者乙 的消息 : 建议切换轻量模块重新跑两组对照实验', y: 259, h: 88 },
      ]),
    ],
    { applicationId: appId },
  );
  const s1 = oneOnOneRes.sessions[0]!;
  assert.equal(s1.chatKind, '1on1');
  assert.equal(s1.selfNickname, 'UserSelf');
  assert.equal(s1.items[0]!.speakerRole, 'self');
  assert.equal(s1.items[0]!.speakerName, 'UserSelf');
  assert.equal(s1.items[0]!.attributionBasis, 'quoted_author_anchor');
  assert.equal(s1.items[2]!.speakerRole, 'other');
  assert.equal(s1.items[2]!.speakerName, '合作者乙');
  assert.equal(s1.items[2]!.attributionBasis, 'quoted_author_anchor');

  // 2. Negative guard: >= 2 distinct non-peer quoted authors in a headerless chat must NOT infer selfNickname or 1on1.
  const ambiguousRes = projectChatStreams(
    [
      makeWeChatFrame(t0 + 1000, '未标注群聊', [
        { text: '第一条长消息测试内容', y: 0, h: 57 },
        { text: '第二条长消息测试内容', y: 57, h: 57 },
        { text: '回1\n引用 Alice 的消息 : 第一条长消息测试内容', y: 114, h: 80 },
        { text: '回2\n引用 Bob 的消息 : 第二条长消息测试内容', y: 194, h: 80 },
      ]),
    ],
    { applicationId: appId },
  );
  assert.equal(ambiguousRes.sessions[0]!.chatKind, 'unknown');
  assert.equal(ambiguousRes.sessions[0]!.selfNickname, undefined);

  // 3. Custom WeChat first-person pat notice (`我拍了拍 "Alice" ...`) + adversarial long input timing.
  const startedMs = performance.now();
  const patRes = projectChatStreams(
    [
      makeWeChatFrame(t0 + 2000, 'Alice', [
        { text: '测试自定义拍一拍系统提示', y: 0, h: 57 },
        { text: '我拍了拍 "Alice" 的肩膀，打了个招呼', y: 57, h: 36 },
        { text: `我拍了拍 ${' '.repeat(100_000)}"Alice"`, y: 93, h: 57 },
      ]),
    ],
    { applicationId: appId },
    { maxBytes: 500_000 },
  );
  const elapsedMs = performance.now() - startedMs;
  assert.ok(elapsedMs < 50, `Expected linear pat classification (< 50ms), took ${elapsedMs.toFixed(1)}ms`);
  const patNotice = patRes.sessions[0]!.items[1]!;
  assert.equal(patNotice.kind, 'system_notice');
  assert.equal(patNotice.speakerRole, 'self');
  assert.equal(patNotice.attributionBasis, 'system_first_person');

  // 4. Negative pat tests: question mark stays normal message, <=96-char whitespace still exercises FIRST_PERSON_PAT_QUOTE_RE.
  const patEdgeRes = projectChatStreams(
    [
      makeWeChatFrame(t0 + 2500, '拍一拍边界', [
        { text: '我拍了拍 "Alice" ？', y: 0, h: 57 },
        { text: `我拍了拍${' '.repeat(60)}"Alice" 的肩膀`, y: 57, h: 36 },
      ]),
    ],
    { applicationId: appId },
  );
  assert.equal(patEdgeRes.sessions[0]!.items[0]!.kind, 'message');
  assert.equal(patEdgeRes.sessions[0]!.items[1]!.kind, 'system_notice');
  assert.equal(patEdgeRes.sessions[0]!.items[1]!.speakerRole, 'self');

  // 5. P1-3 regression: headerless self-only group chat where Priority 4A learns selfNickname and
  //    anchors an earlier pre-existing short self message must NOT misclassify as 1on1.
  const selfOnlyGroupRes = projectChatStreams(
    [
      makeWeChatFrame(t0 + 3000, '项目讨论', [{ text: '旧消息一', y: 0, h: 57 }]),
      makeTextObs(appId, t0 + 3500, '新消息二'),
      makeTextObs(appId, t0 + 3700, ''),
      makeWeChatFrame(t0 + 4000, '项目讨论', [
        { text: '旧消息一', y: 0, h: 57 },
        { text: '新消息二', y: 57, h: 57 },
        { text: '同意\n引用 我的昵称 的消息 : 新消息二', y: 114, h: 88 },
        { text: '哈哈\n引用 我的昵称 的消息 : 旧消息一', y: 202, h: 88 },
      ]),
    ],
    { applicationId: appId },
  );
  const sog = selfOnlyGroupRes.sessions[0]!;
  assert.equal(sog.chatKind, 'unknown');
  assert.equal(sog.selfNickname, '我的昵称');
  assert.equal(sog.items[0]!.speakerRole, 'self');
  assert.equal(sog.items[2]!.speakerRole, 'uncertain');
  assert.equal(sog.items[3]!.speakerRole, 'uncertain');

  // 6. P2-4.3a negative guard: confirmed 1on1 with sawPeerQuotedAuthor === false (only 1 non-peer quoted author)
  //    must NOT infer selfNickname (protects against mismatched remark vs raw WeChat nickname).
  const noPeerQuoteRes = projectChatStreams(
    [
      makeWeChatFrame(t0 + 5000, '备注名好友', [
        { text: '第一句', y: 0, h: 57 },
        { text: '第二句', y: 57, h: 57 },
        { text: '回应\n引用 原始昵称 的消息 : 第一句', y: 114, h: 88 },
      ]),
    ],
    { applicationId: appId },
  );
  assert.equal(noPeerQuoteRes.sessions[0]!.chatKind, '1on1');
  assert.equal(noPeerQuoteRes.sessions[0]!.selfNickname, undefined);
});

test('Regression: QQ unwrapped right-aligned self quote, wide bubble, headerless clipped bubble, multi-header wrapper, nearest header, and DPI badges', () => {
  const appId = 'com.tencent.qq';
  const t0 = 1_700_009_000_000;

  // 1. P1-1 + P1-2 + P2-3 + P2-4.3b:
  //    - Unwrapped right-aligned self header with long badge+nickname spanning paneCenterX + right-aligned
  //      quoted bubble whose top quote leaf sits left of paneCenterX (x=482..525).
  //    - Wide left-aligned other bubble (x=348, w=370) paired with left header containing DPI-scaled h=13 badges.
  //    - Headerless bottom-clipped bubble (a2-outer h=21 -> a2-inner h=13 -> a2-txt h=10) retained (not dropped!).
  //    - Genuine numeric bubble "1" (normal bubble h=38, leaf h=16) preserved (not dropped as reaction pill).
  const frameA = makeSurfaceObs({
    appId,
    timeMs: t0,
    windowSize: { width: 970, height: 784 },
    truncated: true,
    nodes: [
      { id: 'comp', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0, bounds: { x: 278, y: 623, width: 508, height: 157 }, boundsObservedAtMs: t0 },
      { id: 'hdr', role: 'container', axRole: 'AXButton', text: '对齐回归群', observedAtMs: t0, bounds: { x: 294, y: 57, width: 120, height: 22 }, boundsObservedAtMs: t0 },
      { id: 'cnt', role: 'text', axRole: 'AXStaticText', text: '(50)', observedAtMs: t0, bounds: { x: 420, y: 58, width: 34, height: 19 }, boundsObservedAtMs: t0 },
      // Wide left-aligned other message with DPI-scaled h=13 badges vs h=15 nickname
      { id: 'w-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 120, width: 220, height: 18 }, boundsObservedAtMs: t0 },
      { id: 'w-bdg', parentId: 'w-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 121, width: 81, height: 16 }, boundsObservedAtMs: t0 },
      { id: 'w-lv', parentId: 'w-bdg', role: 'text', axRole: 'AXStaticText', text: 'LV', observedAtMs: t0, bounds: { x: 342, y: 122, width: 13, height: 13 }, boundsObservedAtMs: t0 },
      { id: 'w-num', parentId: 'w-bdg', role: 'text', axRole: 'AXStaticText', text: '100', observedAtMs: t0, bounds: { x: 354, y: 122, width: 19, height: 13 }, boundsObservedAtMs: t0 },
      { id: 'w-rk', parentId: 'w-bdg', role: 'text', axRole: 'AXStaticText', text: '资深', observedAtMs: t0, bounds: { x: 374, y: 122, width: 24, height: 13 }, boundsObservedAtMs: t0 },
      { id: 'w-nm', parentId: 'w-hdr', role: 'text', axRole: 'AXStaticText', text: '成员甲', observedAtMs: t0, bounds: { x: 422, y: 121, width: 32, height: 15 }, boundsObservedAtMs: t0 },
      { id: 'w-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 148, width: 370, height: 38 }, boundsObservedAtMs: t0 },
      { id: 'w-txt', parentId: 'w-bub', role: 'text', axRole: 'AXStaticText', text: '这是一条宽度横跨中线的他人长消息用来测试宽气泡头栏配对', observedAtMs: t0, bounds: { x: 358, y: 158, width: 350, height: 16 }, boundsObservedAtMs: t0 },
      // Right-aligned self header with badges left of center + nickname right of center, plus right-aligned quoted bubble
      { id: 's-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 449, y: 220, width: 277, height: 18 }, boundsObservedAtMs: t0 },
      { id: 's-bdg', parentId: 's-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 449, y: 221, width: 77, height: 16 }, boundsObservedAtMs: t0 },
      { id: 's-lv', parentId: 's-bdg', role: 'text', axRole: 'AXStaticText', text: 'LV', observedAtMs: t0, bounds: { x: 452, y: 223, width: 13, height: 12 }, boundsObservedAtMs: t0 },
      { id: 's-rk', parentId: 's-bdg', role: 'text', axRole: 'AXStaticText', text: '活跃达人', observedAtMs: t0, bounds: { x: 470, y: 223, width: 41, height: 12 }, boundsObservedAtMs: t0 },
      { id: 's-nm', parentId: 's-hdr', role: 'text', axRole: 'AXStaticText', text: 'UserSelf', observedAtMs: t0, bounds: { x: 640, y: 222, width: 86, height: 12 }, boundsObservedAtMs: t0 },
      { id: 's-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 460, y: 248, width: 260, height: 90 }, boundsObservedAtMs: t0 },
      { id: 's-qbox', parentId: 's-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 470, y: 254, width: 240, height: 48 }, boundsObservedAtMs: t0 },
      { id: 's-qa', parentId: 's-qbox', role: 'text', axRole: 'AXStaticText', text: 'Alice', observedAtMs: t0, bounds: { x: 482, y: 260, width: 43, height: 14 }, boundsObservedAtMs: t0 },
      { id: 's-qt', parentId: 's-qbox', role: 'text', axRole: 'AXStaticText', text: '稍后同步进度', observedAtMs: t0, bounds: { x: 482, y: 280, width: 52, height: 14 }, boundsObservedAtMs: t0 },
      { id: 's-body', parentId: 's-bub', role: 'text', axRole: 'AXStaticText', text: '收到马上', observedAtMs: t0, bounds: { x: 470, y: 312, width: 64, height: 16 }, boundsObservedAtMs: t0 },
      // Genuine numeric chat bubble "1" (must NOT be dropped as reaction pill)
      { id: 'n-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 390, width: 38, height: 38 }, boundsObservedAtMs: t0 },
      { id: 'n-txt', parentId: 'n-bub', role: 'text', axRole: 'AXStaticText', text: '1', observedAtMs: t0, bounds: { x: 352, y: 400, width: 10, height: 16 }, boundsObservedAtMs: t0 },
      // Headerless bottom-clipped bubble (h=10 inside h=13 inside h=21) must NOT be dropped as orphan header!
      { id: 'c-outer', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 562, width: 174, height: 21 }, boundsObservedAtMs: t0 },
      { id: 'c-inner', parentId: 'c-outer', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 570, width: 154, height: 13 }, boundsObservedAtMs: t0 },
      { id: 'c-txt', parentId: 'c-inner', role: 'text', axRole: 'AXStaticText', text: '无头底部裁切真实消息', observedAtMs: t0, bounds: { x: 348, y: 573, width: 154, height: 10 }, boundsObservedAtMs: t0 },
    ],
  });

  // 2. P2-1 + P2-2 + P2-4.1:
  //    - Container with top-edge '21:25' at ob.y + 1 must be rejected so divider precedes message.
  //    - Unsplit container spanning >= 2 headers with NO centered divider triggers maxHdrY - minHdrY >= 24.
  //    - Orphan header H1 followed by closer header H2 + bubble pairs with H2 (never H1).
  //    - Orphan header H3 separated from bubble by centered divider '21:30' must NOT pair across divider.
  const frameB = makeSurfaceObs({
    appId,
    timeMs: t0 + 2000,
    windowSize: { width: 970, height: 784 },
    truncated: true,
    nodes: [
      { id: 'comp2', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0 + 2000, bounds: { x: 278, y: 623, width: 508, height: 157 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'hdr2', role: 'container', axRole: 'AXButton', text: '配对顺序群', observedAtMs: t0 + 2000, bounds: { x: 294, y: 57, width: 120, height: 22 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'cnt2', role: 'text', axRole: 'AXStaticText', text: '(20)', observedAtMs: t0 + 2000, bounds: { x: 420, y: 58, width: 34, height: 19 }, boundsObservedAtMs: t0 + 2000 },
      // Container wrapping top-edge divider at y=101 (ob.y + 1) + message below
      { id: 'top-sec', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 278, y: 100, width: 508, height: 95 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'top-div', parentId: 'top-sec', role: 'text', axRole: 'AXStaticText', text: '21:25', observedAtMs: t0 + 2000, bounds: { x: 516, y: 101, width: 32, height: 14 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'm1-h', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 338, y: 130, width: 120, height: 18 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'm1-n', parentId: 'm1-h', role: 'text', axRole: 'AXStaticText', text: '甲', observedAtMs: t0 + 2000, bounds: { x: 338, y: 132, width: 20, height: 14 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'm1-b', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 348, y: 158, width: 80, height: 22 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'm1-t', parentId: 'm1-b', role: 'text', axRole: 'AXStaticText', text: '分割线后第一条', observedAtMs: t0 + 2000, bounds: { x: 348, y: 160, width: 80, height: 16 }, boundsObservedAtMs: t0 + 2000 },
      // Unsplit wrapper spanning TWO headers (no centered divider inside!) + orphan H1 above closer H2 + bubble.
      // Tightened so maxHdrY - minHdrY == 24 (>= 24) AND b2-g.y - h1-t.bottomY == 24 (<= 24),
      // proving H1 is genuinely within 24pt of B2 and is rejected specifically because H2 is closer.
      { id: 'multi-sec', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 278, y: 210, width: 508, height: 170 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'h1-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 338, y: 220, width: 120, height: 18 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'h1-t', parentId: 'h1-g', role: 'text', axRole: 'AXStaticText', text: '孤儿头甲', observedAtMs: t0 + 2000, bounds: { x: 338, y: 222, width: 48, height: 14 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'h2-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 338, y: 244, width: 120, height: 18 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'h2-t', parentId: 'h2-g', role: 'text', axRole: 'AXStaticText', text: '真实头乙', observedAtMs: t0 + 2000, bounds: { x: 338, y: 246, width: 48, height: 14 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'b2-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 348, y: 260, width: 90, height: 22 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'b2-t', parentId: 'b2-g', role: 'text', axRole: 'AXStaticText', text: '属于真实头乙', observedAtMs: t0 + 2000, bounds: { x: 348, y: 263, width: 90, height: 16 }, boundsObservedAtMs: t0 + 2000 },
      // Orphan header H3 separated from bubble B3 by centered divider '21:30' (within 24pt, must NOT pair across divider)
      { id: 'h3-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 338, y: 400, width: 120, height: 18 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'h3-t', parentId: 'h3-g', role: 'text', axRole: 'AXStaticText', text: '跨线孤儿头', observedAtMs: t0 + 2000, bounds: { x: 338, y: 402, width: 60, height: 14 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'mid-div', role: 'text', axRole: 'AXStaticText', text: '21:30', observedAtMs: t0 + 2000, bounds: { x: 516, y: 418, width: 32, height: 14 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'b3-g', role: 'container', axRole: 'AXGroup', observedAtMs: t0 + 2000, bounds: { x: 348, y: 435, width: 90, height: 22 }, boundsObservedAtMs: t0 + 2000 },
      { id: 'b3-t', parentId: 'b3-g', role: 'text', axRole: 'AXStaticText', text: '分割线后无头消息', observedAtMs: t0 + 2000, bounds: { x: 348, y: 438, width: 90, height: 16 }, boundsObservedAtMs: t0 + 2000 },
    ],
  });

  const res = projectChatStreams([frameA, frameB], { applicationId: appId });
  const byTitle = new Map(res.sessions.map((s) => [s.sessionTitle, s]));

  const sa = byTitle.get('对齐回归群')!;
  assert.equal(sa.selfNickname, 'UserSelf');
  assert.equal(sa.items.length, 4);
  assert.equal(sa.items[0]!.speakerRole, 'other');
  assert.equal(sa.items[0]!.speakerName, '成员甲');
  assert.equal(sa.items[1]!.speakerRole, 'self');
  assert.equal(sa.items[1]!.speakerName, 'UserSelf');
  assert.deepEqual(sa.items[1]!.quote, { author: 'Alice', text: '稍后同步进度' });
  assert.equal(sa.items[1]!.text, '收到马上');
  assert.equal(sa.items[2]!.text, '1');
  assert.equal(sa.items[2]!.speakerRole, 'other');
  assert.equal(sa.items[3]!.text, '无头底部裁切真实消息');
  assert.equal(sa.items[3]!.speakerRole, 'other');

  const sb = byTitle.get('配对顺序群')!;
  assert.deepEqual(
    sb.items.map((i) => ({ kind: i.kind, text: i.text, role: i.speakerRole, name: i.speakerName })),
    [
      { kind: 'divider', text: '21:25', role: 'system', name: null },
      { kind: 'message', text: '分割线后第一条', role: 'other', name: '甲' },
      { kind: 'message', text: '属于真实头乙', role: 'other', name: '真实头乙' },
      { kind: 'divider', text: '21:30', role: 'system', name: null },
      { kind: 'message', text: '分割线后无头消息', role: 'other', name: null },
    ],
  );
});

test('Regression: QQ flat header containers keep nicknames alongside role/LV badges without leaking truncated badges', () => {
  const appId = 'com.tencent.qq';
  const t0 = 1_700_010_000_000;

  const frame = makeSurfaceObs({
    appId,
    timeMs: t0,
    windowSize: { width: 970, height: 784 },
    truncated: true,
    nodes: [
      { id: 'comp', role: 'editable', axRole: 'AXTextArea', text: '\n', observedAtMs: t0, bounds: { x: 278, y: 623, width: 508, height: 157 }, boundsObservedAtMs: t0 },
      { id: 'hdr', role: 'container', axRole: 'AXButton', text: '扁平头栏群', observedAtMs: t0, bounds: { x: 294, y: 57, width: 120, height: 22 }, boundsObservedAtMs: t0 },
      { id: 'cnt', role: 'text', axRole: 'AXStaticText', text: '(30)', observedAtMs: t0, bounds: { x: 420, y: 58, width: 34, height: 19 }, boundsObservedAtMs: t0 },
      // 1. Flat role badge ('管理员') + nickname sharing one parent container (e.g. flat UIA/DOM)
      { id: 'f1-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 120, width: 120, height: 18 }, boundsObservedAtMs: t0 },
      { id: 'f1-role', parentId: 'f1-hdr', role: 'text', axRole: 'AXStaticText', text: '管理员', observedAtMs: t0, bounds: { x: 338, y: 122, width: 36, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'f1-nm', parentId: 'f1-hdr', role: 'text', axRole: 'AXStaticText', text: 'Diana', observedAtMs: t0, bounds: { x: 378, y: 121, width: 54, height: 14 }, boundsObservedAtMs: t0 },
      { id: 'f1-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 144, width: 120, height: 30 }, boundsObservedAtMs: t0 },
      { id: 'f1-txt', parentId: 'f1-bub', role: 'text', axRole: 'AXStaticText', text: '扁平角色徽章测试', observedAtMs: t0, bounds: { x: 358, y: 150, width: 100, height: 16 }, boundsObservedAtMs: t0 },
      // 2. Flat LV badge ('LV', '100', '资深' h=13) + taller nickname ('成员甲' h=15) sharing one parent container
      { id: 'f2-hdr', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 200, width: 160, height: 18 }, boundsObservedAtMs: t0 },
      { id: 'f2-lv', parentId: 'f2-hdr', role: 'text', axRole: 'AXStaticText', text: 'LV', observedAtMs: t0, bounds: { x: 340, y: 202, width: 13, height: 13 }, boundsObservedAtMs: t0 },
      { id: 'f2-num', parentId: 'f2-hdr', role: 'text', axRole: 'AXStaticText', text: '100', observedAtMs: t0, bounds: { x: 354, y: 202, width: 19, height: 13 }, boundsObservedAtMs: t0 },
      { id: 'f2-rk', parentId: 'f2-hdr', role: 'text', axRole: 'AXStaticText', text: '资深', observedAtMs: t0, bounds: { x: 374, y: 202, width: 24, height: 13 }, boundsObservedAtMs: t0 },
      { id: 'f2-nm', parentId: 'f2-hdr', role: 'text', axRole: 'AXStaticText', text: '成员甲', observedAtMs: t0, bounds: { x: 402, y: 201, width: 32, height: 15 }, boundsObservedAtMs: t0 },
      { id: 'f2-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 224, width: 120, height: 30 }, boundsObservedAtMs: t0 },
      { id: 'f2-txt', parentId: 'f2-bub', role: 'text', axRole: 'AXStaticText', text: '扁平等级徽章测试', observedAtMs: t0, bounds: { x: 358, y: 230, width: 100, height: 16 }, boundsObservedAtMs: t0 },
      // 3. Truncated badge-only header ('LV' + '活跃达人' at h=12, nickname omitted): must NOT leak badge title as speakerName
      { id: 'f3-bdg', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 338, y: 280, width: 77, height: 16 }, boundsObservedAtMs: t0 },
      { id: 'f3-lv', parentId: 'f3-bdg', role: 'text', axRole: 'AXStaticText', text: 'LV', observedAtMs: t0, bounds: { x: 341, y: 282, width: 13, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'f3-rk', parentId: 'f3-bdg', role: 'text', axRole: 'AXStaticText', text: '活跃达人', observedAtMs: t0, bounds: { x: 358, y: 282, width: 41, height: 12 }, boundsObservedAtMs: t0 },
      { id: 'f3-bub', role: 'container', axRole: 'AXGroup', observedAtMs: t0, bounds: { x: 348, y: 302, width: 120, height: 30 }, boundsObservedAtMs: t0 },
      { id: 'f3-txt', parentId: 'f3-bub', role: 'text', axRole: 'AXStaticText', text: '截断仅徽章头栏测试', observedAtMs: t0, bounds: { x: 358, y: 308, width: 100, height: 16 }, boundsObservedAtMs: t0 },
    ],
  });

  const res = projectChatStreams([frame], { applicationId: appId });
  assert.equal(res.sessions.length, 1);
  assert.deepEqual(
    res.sessions[0]!.items.map((i) => ({ text: i.text, role: i.speakerRole, name: i.speakerName })),
    [
      { text: '扁平角色徽章测试', role: 'other', name: 'Diana' },
      { text: '扁平等级徽章测试', role: 'other', name: '成员甲' },
      { text: '截断仅徽章头栏测试', role: 'other', name: null },
    ],
  );
});
