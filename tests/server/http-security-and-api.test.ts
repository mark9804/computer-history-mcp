import assert from 'node:assert/strict';
import { mkdir, mkdtemp, rm, symlink, writeFile } from 'node:fs/promises';
import { request as httpRequest } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import esbuild from 'esbuild';
import { JSDOM } from 'jsdom';
import type React from 'react';
import type { createRoot as CreateRootFn } from 'react-dom/client';
import { HistoryOperationError } from '../../src/host/service/history-service.ts';
import { startHttpServer } from '../../src/server/http-server.ts';
import { MCP_SERVER_INFO } from '../../src/server/mcp-handler.ts';
import {
  hasUpdateChannelConfig,
  MAX_UPDATE_CHANNEL_BYTES,
  readSavedUpdateChannel,
  readUpdateChannel,
  UPDATE_CHANNEL_FILENAME,
} from '../../src/server/update-channel.ts';
import type { StatusApiResponse } from '../../src/shared/api-types.ts';
import {
  createMockHistoryService,
  makeSampleSurfaceSnapshot,
  makeSampleTextSnapshot,
} from './mock-service.ts';

function rawHttpGet(
  port: number,
  path: string,
  headers: Record<string, string>,
): Promise<{ status: number; body: string }> {
  return new Promise((resolveReq, rejectReq) => {
    const req = httpRequest(
      {
        host: '127.0.0.1',
        port,
        path,
        method: 'GET',
        headers,
      },
      (res) => {
        const chunks: Buffer[] = [];
        res.on('data', (c: Buffer) => chunks.push(c));
        res.on('end', () => {
          resolveReq({
            status: res.statusCode ?? 0,
            body: Buffer.concat(chunks).toString('utf8'),
          });
        });
      },
    );
    req.on('error', rejectReq);
    req.end();
  });
}

test('HTTP server blocks DNS rebinding Host headers and cross-origin /api/* requests', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-http-sec-'));
  const mockService = createMockHistoryService(dir);
  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    service: mockService,
    webDistDir: join(dir, 'nonexistent-web'),
  });

  try {
    // Host header validation (DNS rebinding defense).
    for (const maliciousHost of [
      'evil.example',
      `evil.example:${srv.port}`,
      '127.0.0.1.evil.example',
      '192.168.1.10:43180',
    ]) {
      const res = await rawHttpGet(srv.port, '/api/auth/check', { Host: maliciousHost });
      assert.equal(res.status, 403, `Expected 403 for Host: ${maliciousHost}`);
    }

    for (const validHost of [`127.0.0.1:${srv.port}`, `localhost:${srv.port}`, `[::1]:${srv.port}`]) {
      const res = await rawHttpGet(srv.port, '/api/auth/check', { Host: validHost });
      assert.equal(res.status, 200, `Expected 200 for Host: ${validHost}`);
    }

    // Cross-origin Origin header defense on /api/*.
    for (const badOrigin of [
      'https://evil.example',
      'http://evil.example',
      'null',
      `http://127.0.0.1:${srv.port === 3000 ? 3001 : 3000}`,
    ]) {
      const res = await fetch(`${srv.baseUrl}/api/status`, {
        headers: {
          Authorization: `Bearer ${srv.adminToken}`,
          Origin: badOrigin,
        },
      });
      assert.equal(res.status, 403, `Expected 403 for Origin: ${badOrigin}`);
    }

    // Matching local origin succeeds.
    const sameOriginRes = await fetch(`${srv.baseUrl}/api/status`, {
      headers: {
        Authorization: `Bearer ${srv.adminToken}`,
        Origin: `http://127.0.0.1:${srv.port}`,
      },
    });
    assert.equal(sameOriginRes.status, 200);
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('Admin REST API enforces admin token separation, validates inputs, and serves static assets', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-http-api-'));
  const webDir = join(dir, 'web-dist');
  await mkdir(webDir, { recursive: true });
  await writeFile(join(webDir, 'index.html'), '<!doctype html><title>Panel</title>', 'utf8');
  await writeFile(join(webDir, 'app.js'), 'console.log("app");', 'utf8');
  await writeFile(join(webDir, 'styles.css'), 'body { margin: 0; }', 'utf8');
  await writeFile(join(webDir, 'icon.svg'), '<svg xmlns="http://www.w3.org/2000/svg"></svg>', 'utf8');

  const mockService = createMockHistoryService(dir);
  mockService.seedObservation(makeSampleTextSnapshot('evt_1', 'hello world from editor'));
  mockService.seedObservation(makeSampleSurfaceSnapshot('evt_surf_1', 'snap_1', 'Editor window content'));

  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    service: mockService,
    webDistDir: webDir,
  });

  try {
    // Static assets served cleanly without requiring Authorization header.
    const htmlRes = await fetch(`${srv.baseUrl}/`);
    assert.equal(htmlRes.status, 200);
    assert.match(await htmlRes.text(), /<title>Panel<\/title>/);

    const jsRes = await fetch(`${srv.baseUrl}/app.js`);
    assert.equal(jsRes.status, 200);
    assert.match(jsRes.headers.get('content-type') ?? '', /javascript/);

    const cssRes = await fetch(`${srv.baseUrl}/styles.css`);
    assert.equal(cssRes.status, 200);
    assert.match(cssRes.headers.get('content-type') ?? '', /text\/css/);

    const iconRes = await fetch(`${srv.baseUrl}/icon.svg`);
    assert.equal(iconRes.status, 200);
    assert.match(iconRes.headers.get('content-type') ?? '', /image\/svg\+xml/);

    // /api/auth/check reflects admin auth accurately.
    const unauthCheck = (await (await fetch(`${srv.baseUrl}/api/auth/check`)).json()) as {
      authenticated: boolean;
    };
    assert.equal(unauthCheck.authenticated, false);

    const authHeaders = {
      Authorization: `Bearer ${srv.adminToken}`,
      'Content-Type': 'application/json',
    };
    const okCheck = (await (
      await fetch(`${srv.baseUrl}/api/auth/check`, { headers: authHeaders })
    ).json()) as { authenticated: boolean };
    assert.equal(okCheck.authenticated, true);

    // Unauthenticated /api/status returns 401.
    assert.equal((await fetch(`${srv.baseUrl}/api/status`)).status, 401);

    // Create a client lease and verify a client token CANNOT access admin /api/* endpoints.
    const createLeaseRes = await fetch(`${srv.baseUrl}/api/leases`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ label: 'agent-1', scopes: ['read', 'pause'], ttlMs: null }),
    });
    assert.equal(createLeaseRes.status, 201);
    const createdLease = (await createLeaseRes.json()) as { token: string; lease: { id: string } };
    assert.match(createdLease.token, /^chmcp_/);

    const clientAttemptAdmin = await fetch(`${srv.baseUrl}/api/status`, {
      headers: { Authorization: `Bearer ${createdLease.token}` },
    });
    assert.equal(clientAttemptAdmin.status, 401);

    // Key init & lifecycle controls.
    const initRes = await fetch(`${srv.baseUrl}/api/key/init`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${srv.adminToken}` },
    });
    assert.equal(initRes.status, 200);
    assert.equal(((await initRes.json()) as { state: string }).state, 'stopped');

    // Invalid capture start options rejected via validateCaptureStartOptions.
    const badStartRes = await fetch(`${srv.baseUrl}/api/capture/start`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ applicationScope: 'allowlist', allowedApplicationIds: [] }),
    });
    assert.equal(badStartRes.status, 400);

    const goodStartRes = await fetch(`${srv.baseUrl}/api/capture/start`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ captureScope: 'window' }),
    });
    assert.equal(goodStartRes.status, 200);
    assert.equal(((await goodStartRes.json()) as { state: string }).state, 'running');

    // Permissions routes.
    for (const action of [
      'request-accessibility',
      'open-accessibility',
      'request-input-monitoring',
      'open-input-monitoring',
      'request-screen-recording',
      'open-screen-recording',
    ]) {
      const pRes = await fetch(`${srv.baseUrl}/api/permissions/${action}`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${srv.adminToken}` },
      });
      assert.equal(pRes.status, 200);
    }
    const unknownPermRes = await fetch(`${srv.baseUrl}/api/permissions/unknown-action`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${srv.adminToken}` },
    });
    assert.equal(unknownPermRes.status, 404);

    // Pause / resume / stop.
    assert.equal(
      (
        (await (
          await fetch(`${srv.baseUrl}/api/capture/pause`, {
            method: 'POST',
            headers: { Authorization: `Bearer ${srv.adminToken}` },
          })
        ).json()) as { state: string }
      ).state,
      'paused',
    );
    assert.equal(
      (
        (await (
          await fetch(`${srv.baseUrl}/api/capture/resume`, {
            method: 'POST',
            headers: { Authorization: `Bearer ${srv.adminToken}` },
          })
        ).json()) as { state: string }
      ).state,
      'running',
    );

    // History search / read / layout / source / forget.
    const searchRes = (await (
      await fetch(`${srv.baseUrl}/api/history/search`, {
        method: 'POST',
        headers: authHeaders,
        body: JSON.stringify({ text: 'hello' }),
      })
    ).json()) as { records: Array<{ eventId: string }> };
    assert.equal(searchRes.records.length, 1);
    assert.equal(searchRes.records[0]?.eventId, 'evt_1');

    const readRes = (await (
      await fetch(`${srv.baseUrl}/api/history/read`, {
        method: 'POST',
        headers: authHeaders,
        body: JSON.stringify({ id: 'evt_1' }),
      })
    ).json()) as { found: boolean };
    assert.equal(readRes.found, true);

    const layoutRes = (await (
      await fetch(`${srv.baseUrl}/api/history/layout`, {
        method: 'POST',
        headers: authHeaders,
        body: JSON.stringify({ snapshotId: 'snap_1' }),
      })
    ).json()) as { found: boolean; nodes: unknown[] };
    assert.equal(layoutRes.found, true);
    assert.equal(layoutRes.nodes.length, 2);

    const sourceRes = (await (
      await fetch(`${srv.baseUrl}/api/source/open`, {
        method: 'POST',
        headers: authHeaders,
        body: JSON.stringify({ applicationId: 'com.google.antigravity-ide' }),
      })
    ).json()) as { outcome: string };
    assert.equal(sourceRes.outcome, 'activated');

    const forgetRes = (await (
      await fetch(`${srv.baseUrl}/api/history/forget`, {
        method: 'POST',
        headers: authHeaders,
        body: JSON.stringify({ all: true }),
      })
    ).json()) as { remainingRecords: number };
    assert.equal(forgetRes.remainingRecords, 0);

    // Lease list + delete + rotate admin token.
    const leasesList = (await (
      await fetch(`${srv.baseUrl}/api/leases`, { headers: authHeaders })
    ).json()) as { leases: Array<{ id: string }> };
    assert.equal(leasesList.leases.length, 1);

    const delRes = await fetch(`${srv.baseUrl}/api/leases/${createdLease.lease.id}`, {
      method: 'DELETE',
      headers: authHeaders,
    });
    assert.equal(delRes.status, 200);

    const rotateRes = (await (
      await fetch(`${srv.baseUrl}/api/admin/rotate-token`, {
        method: 'POST',
        headers: authHeaders,
      })
    ).json()) as { token: string };
    assert.match(rotateRes.token, /^[0-9a-f]{64}$/);
    assert.notEqual(rotateRes.token, authHeaders.Authorization.replace('Bearer ', ''));

    // Old admin token immediately rejected after rotation.
    const oldTokenCheck = await fetch(`${srv.baseUrl}/api/status`, { headers: authHeaders });
    assert.equal(oldTokenCheck.status, 401);
  } finally {
    await srv.close();
    assert.equal(mockService.closed, true);
    await rm(dir, { recursive: true, force: true });
  }
});

test('POST /api/service/reload supports collector and server modes with strict admin auth and no auto-start', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-http-reload-'));
  const mockService = createMockHistoryService(dir);
  let serverRestartCalls = 0;
  let resolveRestart!: () => void;
  const restartTriggered = new Promise<void>((resolve) => {
    resolveRestart = resolve;
  });

  const srvWithoutRestart = await startHttpServer({
    dataDir: dir,
    port: 0,
    service: mockService,
    closeServiceOnStop: false,
  });

  try {
    const authHeaders = {
      Authorization: `Bearer ${srvWithoutRestart.adminToken}`,
      'Content-Type': 'application/json',
    };

    // Unauthenticated or client-token calls to /api/service/reload are rejected with 401.
    assert.equal(
      (await fetch(`${srvWithoutRestart.baseUrl}/api/service/reload`, { method: 'POST', body: '{}' })).status,
      401,
    );
    const reloadLease = await srvWithoutRestart.authStore.createLease({
      label: 'agent-reload',
      scopes: ['read', 'reload'],
      ttlMs: null,
    });
    assert.equal(
      (
        await fetch(`${srvWithoutRestart.baseUrl}/api/service/reload`, {
          method: 'POST',
          headers: { Authorization: `Bearer ${reloadLease.token}`, 'Content-Type': 'application/json' },
          body: '{}',
        })
      ).status,
      401,
    );

    // Invalid mode returns 400.
    const invalidModeRes = await fetch(`${srvWithoutRestart.baseUrl}/api/service/reload`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ mode: 'bogus' }),
    });
    assert.equal(invalidModeRes.status, 400);

    // Collector reload while not-initialized NEVER starts capture.
    const reloadUninit = (await (
      await fetch(`${srvWithoutRestart.baseUrl}/api/service/reload`, {
        method: 'POST',
        headers: authHeaders,
        body: JSON.stringify({}),
      })
    ).json()) as { ok: boolean; mode: string; restarted: boolean; resumed: boolean; status: { state: string } };
    assert.equal(reloadUninit.ok, true);
    assert.equal(reloadUninit.mode, 'collector');
    assert.equal(reloadUninit.restarted, true);
    assert.equal(reloadUninit.resumed, false);
    assert.equal(reloadUninit.status.state, 'not-initialized');

    // Mode 'server' without restart hook returns 501.
    const unavailRes = await fetch(`${srvWithoutRestart.baseUrl}/api/service/reload`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ mode: 'server' }),
    });
    assert.equal(unavailRes.status, 501);
    assert.deepEqual(await unavailRes.json(), { error: 'server-restart-unavailable' });
  } finally {
    await srvWithoutRestart.close();
  }

  // Start server with restart callback and running capture.
  await mockService.initializeKey();
  await mockService.start({ captureScope: 'window' });

  const srvWithRestart = await startHttpServer({
    dataDir: dir,
    port: 0,
    service: mockService,
    onRequestServerRestart: async () => {
      serverRestartCalls += 1;
      resolveRestart();
    },
  });

  try {
    const authHeaders = {
      Authorization: `Bearer ${srvWithRestart.adminToken}`,
      'Content-Type': 'application/json',
    };

    // Collector reload while running preserves running state.
    const reloadRunningRes = await fetch(`${srvWithRestart.baseUrl}/api/service/reload`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ mode: 'collector' }),
    });
    assert.equal(reloadRunningRes.status, 200);
    const reloadRunning = (await reloadRunningRes.json()) as {
      ok: boolean;
      mode: string;
      restarted: boolean;
      resumed: boolean;
      status: { state: string };
    };
    assert.equal(reloadRunning.ok, true);
    assert.equal(reloadRunning.mode, 'collector');
    assert.equal(reloadRunning.restarted, true);
    assert.equal(reloadRunning.resumed, true);
    assert.equal(reloadRunning.status.state, 'running');

    // Server reload returns 202 immediately and invokes callback after response flushes.
    const serverReloadRes = await fetch(`${srvWithRestart.baseUrl}/api/service/reload`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ mode: 'server' }),
    });
    assert.equal(serverReloadRes.status, 202);
    const serverReloadBody = (await serverReloadRes.json()) as {
      ok: boolean;
      mode: string;
      restarted: boolean;
      resumed: boolean;
    };
    assert.deepEqual(serverReloadBody, {
      ok: true,
      mode: 'server',
      restarted: true,
      resumed: true,
    });

    await restartTriggered;
    assert.equal(serverRestartCalls, 1);
  } finally {
    await srvWithRestart.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('GET /api/status supports lightweight polling with permissions=0 without invoking checkPermissions', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-http-status-poll-'));
  const mockService = createMockHistoryService(dir);
  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    service: mockService,
    webDistDir: join(dir, 'nonexistent-web'),
  });

  try {
    const authHeaders = { Authorization: `Bearer ${srv.adminToken}` };

    // Default request includes permissions.
    const fullRes = await fetch(`${srv.baseUrl}/api/status`, { headers: authHeaders });
    assert.equal(fullRes.status, 200);
    const fullBody = (await fullRes.json()) as { status: { state: string }; permissions?: { accessibility: string } };
    assert.equal(fullBody.status.state, 'not-initialized');
    assert.equal(fullBody.permissions?.accessibility, 'granted');
    assert.equal(
      mockService.calls.filter((c) => c === 'checkPermissions').length,
      1,
    );

    // Lightweight polling skips checkPermissions completely.
    for (const query of ['permissions=0', 'permissions=false']) {
      const pollRes = await fetch(`${srv.baseUrl}/api/status?${query}`, { headers: authHeaders });
      assert.equal(pollRes.status, 200);
      const pollBody = (await pollRes.json()) as Record<string, unknown>;
      assert.equal('permissions' in pollBody, false);
      assert.equal(typeof pollBody.status, 'object');
      assert.equal(typeof pollBody.dataRoot, 'string');
    }
    assert.equal(
      mockService.calls.filter((c) => c === 'checkPermissions').length,
      1,
      'lightweight status polls must not invoke checkPermissions',
    );

    // Explicit permissions=1 / true still runs checkPermissions.
    const explicitRes = await fetch(`${srv.baseUrl}/api/status?permissions=1`, { headers: authHeaders });
    assert.equal(explicitRes.status, 200);
    const explicitBody = (await explicitRes.json()) as { permissions?: { accessibility: string } };
    assert.equal(explicitBody.permissions?.accessibility, 'granted');
    assert.equal(
      mockService.calls.filter((c) => c === 'checkPermissions').length,
      2,
    );

    // Invalid permissions parameter is rejected with 400.
    const invalidRes = await fetch(`${srv.baseUrl}/api/status?permissions=maybe`, { headers: authHeaders });
    assert.equal(invalidRes.status, 400);
    assert.deepEqual(await invalidRes.json(), { error: 'invalid-permissions-param' });
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('GET /api/status degrades permission-helper-unavailable to honest unknown PermissionStatus while propagating other errors', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-http-status-perm-fallback-'));
  const baseService = createMockHistoryService(dir);
  let platform: 'win32' | 'darwin' = 'win32';
  let checkPermissionsError: Error = new HistoryOperationError('permission-helper-unavailable');

  const service = {
    ...baseService,
    async status() {
      const current = await baseService.status();
      return { ...current, platform };
    },
    async checkPermissions(): Promise<never> {
      throw checkPermissionsError;
    },
  };

  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    service,
    webDistDir: join(dir, 'nonexistent-web'),
  });

  try {
    const authHeaders = { Authorization: `Bearer ${srv.adminToken}` };

    // Windows: permission-helper-unavailable returns 200 with honest unknown desktop + not-applicable TCC fields.
    platform = 'win32';
    checkPermissionsError = new HistoryOperationError('permission-helper-unavailable');
    const winRes = await fetch(`${srv.baseUrl}/api/status`, { headers: authHeaders });
    assert.equal(winRes.status, 200);
    const winBody = (await winRes.json()) as {
      status: { platform: string };
      permissions?: {
        platform: string;
        accessibility: string;
        inputMonitoring: string;
        screenRecording: string;
        desktopStatus: string;
        desktopReason: string;
        promptRequested?: boolean;
        settingsOpened?: boolean;
        checkedAtMs: number;
      };
    };
    assert.equal(winBody.status.platform, 'win32');
    assert.ok(winBody.permissions);
    assert.equal(winBody.permissions.platform, 'win32');
    assert.equal(winBody.permissions.accessibility, 'not-applicable');
    assert.equal(winBody.permissions.inputMonitoring, 'not-applicable');
    assert.equal(winBody.permissions.screenRecording, 'not-applicable');
    assert.equal(winBody.permissions.desktopStatus, 'unknown');
    assert.equal(winBody.permissions.desktopReason, 'permission-helper-unavailable');
    assert.equal(winBody.permissions.promptRequested, false);
    assert.equal(winBody.permissions.settingsOpened, false);
    assert.equal(typeof winBody.permissions.checkedAtMs, 'number');

    // Direct /api/permissions remains strictly fail-closed.
    const directPermRes = await fetch(`${srv.baseUrl}/api/permissions`, { headers: authHeaders });
    assert.equal(directPermRes.status, 400);
    assert.deepEqual(await directPermRes.json(), { error: 'permission-helper-unavailable' });

    // macOS: permission-helper-unavailable returns 200 with unknown accessibility/inputMonitoring/desktop.
    platform = 'darwin';
    const macRes = await fetch(`${srv.baseUrl}/api/status`, { headers: authHeaders });
    assert.equal(macRes.status, 200);
    const macBody = (await macRes.json()) as typeof winBody;
    assert.equal(macBody.status.platform, 'darwin');
    assert.ok(macBody.permissions);
    assert.equal(macBody.permissions.platform, 'darwin');
    assert.equal(macBody.permissions.accessibility, 'unknown');
    assert.equal(macBody.permissions.inputMonitoring, 'unknown');
    assert.equal(macBody.permissions.screenRecording, 'unknown');
    assert.equal(macBody.permissions.desktopStatus, 'unknown');
    assert.equal(macBody.permissions.desktopReason, 'permission-helper-unavailable');
    assert.equal(macBody.permissions.promptRequested, false);
    assert.equal(macBody.permissions.settingsOpened, false);
    assert.equal(typeof macBody.permissions.checkedAtMs, 'number');

    // Other HistoryOperationError codes must still fail and propagate.
    for (const code of ['permission-action-busy', 'permission-response-invalid', 'permission-helper-exit-failed']) {
      checkPermissionsError = new HistoryOperationError(code);
      const errRes = await fetch(`${srv.baseUrl}/api/status`, { headers: authHeaders });
      assert.equal(errRes.status, 400, `Expected 400 for ${code}`);
      assert.deepEqual(await errRes.json(), { error: code });
    }

    // Non-HistoryOperationError errors must also fail and propagate.
    checkPermissionsError = new Error('permission-helper-unavailable');
    const nonOpErrRes = await fetch(`${srv.baseUrl}/api/status`, { headers: authHeaders });
    assert.equal(nonOpErrRes.status, 400);
    assert.deepEqual(await nonOpErrRes.json(), { error: 'permission-helper-unavailable' });
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('POST /api/key/authorize requires Admin bearer token, rejects client lease tokens, and delegates to service.authorizeKey()', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-http-key-auth-'));
  const mockService = createMockHistoryService(dir);
  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    service: mockService,
  });

  try {
    const adminHeaders = {
      Authorization: `Bearer ${srv.adminToken}`,
      'Content-Type': 'application/json',
    };

    // Unauthenticated rejected.
    const unauth = await fetch(`${srv.baseUrl}/api/key/authorize`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: '{}',
    });
    assert.equal(unauth.status, 401);

    // Client lease token rejected (Invariant 4).
    const leaseRes = await fetch(`${srv.baseUrl}/api/leases`, {
      method: 'POST',
      headers: adminHeaders,
      body: JSON.stringify({ label: 'agent-client', scopes: ['read', 'pause', 'reload'], ttlMs: 60_000 }),
    });
    assert.equal(leaseRes.status, 201);
    const { token: clientToken } = (await leaseRes.json()) as { token: string };

    const clientAttempt = await fetch(`${srv.baseUrl}/api/key/authorize`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${clientToken}`, 'Content-Type': 'application/json' },
      body: '{}',
    });
    assert.equal(clientAttempt.status, 401);

    // Admin token succeeds and invokes authorizeKey().
    const okRes = await fetch(`${srv.baseUrl}/api/key/authorize`, {
      method: 'POST',
      headers: adminHeaders,
      body: '{}',
    });
    assert.equal(okRes.status, 200);
    const body = (await okRes.json()) as { state: string; reason: string };
    assert.equal(body.state, 'stopped');
    assert.equal(body.reason, 'ready');
    assert.ok(mockService.calls.includes('authorizeKey'));
  } finally {
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('readUpdateChannel enforces file > env > stable precedence and rejects symlinks, directories, oversized, and corrupt files', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-update-channel-'));
  const outsideDir = await mkdtemp(join(tmpdir(), 'chmcp-update-channel-outside-'));
  const channelPath = join(dir, UPDATE_CHANNEL_FILENAME);

  try {
    assert.equal(await hasUpdateChannelConfig(dir, {}), false);
    assert.equal(await readSavedUpdateChannel(dir), null);
    assert.equal(await readUpdateChannel(dir, {}), 'stable');
    assert.equal(
      await readUpdateChannel(dir, { COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL: 'canary' }),
      'canary',
    );
    assert.equal(
      await hasUpdateChannelConfig(dir, { COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL: 'canary' }),
      true,
    );
    assert.equal(
      await readUpdateChannel(dir, { COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL: 'beta' }),
      'stable',
    );

    // Valid persisted file overrides environment default.
    await writeFile(
      channelPath,
      JSON.stringify({ version: 1, channel: 'canary', updatedAtMs: 1_735_200_000_000 }),
      { mode: 0o600 },
    );
    assert.equal(await hasUpdateChannelConfig(dir, {}), true);
    assert.equal(await readSavedUpdateChannel(dir), 'canary');
    assert.equal(
      await readUpdateChannel(dir, { COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL: 'stable' }),
      'canary',
    );

    // Corrupt, invalid version, invalid channel, and oversized files fall through safely.
    for (const badPayload of [
      '{not-json',
      JSON.stringify({ version: 2, channel: 'canary' }),
      JSON.stringify({ version: true, channel: 'canary' }),
      JSON.stringify({ version: '1', channel: 'canary' }),
      JSON.stringify({ version: 1, channel: 'beta' }),
      JSON.stringify({ version: 1, channel: 'CANARY' }),
      ' '.repeat(MAX_UPDATE_CHANNEL_BYTES + 16),
    ]) {
      await writeFile(channelPath, badPayload, 'utf8');
      assert.equal(await readSavedUpdateChannel(dir), null);
      assert.equal(
        await readUpdateChannel(dir, { COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL: 'canary' }),
        'canary',
      );
      assert.equal(await readUpdateChannel(dir, {}), 'stable');
    }

    // Symlink must be rejected and fall through safely.
    await rm(channelPath, { force: true });
    const outsideFile = join(outsideDir, 'target.json');
    await writeFile(outsideFile, JSON.stringify({ version: 1, channel: 'canary', updatedAtMs: 1 }), 'utf8');
    await symlink(outsideFile, channelPath);
    assert.equal(await readSavedUpdateChannel(dir), null);
    assert.equal(await readUpdateChannel(dir, {}), 'stable');

    // Directory at update-channel.json must be rejected safely.
    await rm(channelPath, { force: true });
    await mkdir(channelPath);
    assert.equal(await readSavedUpdateChannel(dir), null);
    assert.equal(await readUpdateChannel(dir, {}), 'stable');
  } finally {
    await rm(dir, { recursive: true, force: true });
    await rm(outsideDir, { recursive: true, force: true });
  }
});

test('GET /api/status populates appInfo with version, buildVersion, and platform/config-aware updateChannel', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'chmcp-status-appinfo-'));
  const baseService = createMockHistoryService(dir);
  let platform = 'darwin';
  const mockService = {
    ...baseService,
    async status() {
      const s = await baseService.status();
      return { ...s, platform };
    },
  };

  const savedEnv = {
    short: process.env.COMPUTER_HISTORY_APP_SHORT_VERSION,
    build: process.env.COMPUTER_HISTORY_APP_BUILD_VERSION,
    channel: process.env.COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL,
  };
  delete process.env.COMPUTER_HISTORY_APP_SHORT_VERSION;
  delete process.env.COMPUTER_HISTORY_APP_BUILD_VERSION;
  delete process.env.COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL;

  const srv = await startHttpServer({
    dataDir: dir,
    port: 0,
    service: mockService,
  });

  try {
    const authHeaders = { Authorization: `Bearer ${srv.adminToken}` };

    // 1. macOS defaults to MCP_SERVER_INFO.version and stable channel without env/file.
    const macDefaultRes = await fetch(`${srv.baseUrl}/api/status?permissions=0`, { headers: authHeaders });
    assert.equal(macDefaultRes.status, 200);
    const macDefaultBody = (await macDefaultRes.json()) as StatusApiResponse;
    assert.deepEqual(macDefaultBody.appInfo, {
      version: MCP_SERVER_INFO.version,
      updateChannel: 'stable',
    });

    // 2. Host-injected env vars supply short version, build version, and default channel.
    process.env.COMPUTER_HISTORY_APP_SHORT_VERSION = '0.9.1-canary.3';
    process.env.COMPUTER_HISTORY_APP_BUILD_VERSION = '0.9.1.3';
    process.env.COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL = 'canary';
    const envRes = await fetch(`${srv.baseUrl}/api/status?permissions=0`, { headers: authHeaders });
    assert.equal(envRes.status, 200);
    const envBody = (await envRes.json()) as StatusApiResponse;
    assert.deepEqual(envBody.appInfo, {
      version: '0.9.1-canary.3',
      buildVersion: '0.9.1.3',
      updateChannel: 'canary',
    });

    // 3. Persisted update-channel.json overrides env default cleanly.
    await writeFile(
      join(dir, UPDATE_CHANNEL_FILENAME),
      JSON.stringify({ version: 1, channel: 'stable', updatedAtMs: Date.now() }),
      { mode: 0o600 },
    );
    const fileOverrideRes = await fetch(`${srv.baseUrl}/api/status?permissions=0`, { headers: authHeaders });
    assert.equal(fileOverrideRes.status, 200);
    const fileOverrideBody = (await fileOverrideRes.json()) as StatusApiResponse;
    assert.equal(fileOverrideBody.appInfo?.updateChannel, 'stable');

    // 4. Non-darwin omits updateChannel when neither file nor env exists, and includes it when present.
    platform = 'win32';
    delete process.env.COMPUTER_HISTORY_APP_SHORT_VERSION;
    delete process.env.COMPUTER_HISTORY_APP_BUILD_VERSION;
    delete process.env.COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL;
    await rm(join(dir, UPDATE_CHANNEL_FILENAME), { force: true });

    const winPlainRes = await fetch(`${srv.baseUrl}/api/status?permissions=0`, { headers: authHeaders });
    assert.equal(winPlainRes.status, 200);
    const winPlainBody = (await winPlainRes.json()) as StatusApiResponse;
    assert.deepEqual(winPlainBody.appInfo, { version: MCP_SERVER_INFO.version });

    await writeFile(
      join(dir, UPDATE_CHANNEL_FILENAME),
      JSON.stringify({ version: 1, channel: 'canary', updatedAtMs: Date.now() }),
      { mode: 0o600 },
    );
    const winConfigRes = await fetch(`${srv.baseUrl}/api/status?permissions=0`, { headers: authHeaders });
    assert.equal(winConfigRes.status, 200);
    const winConfigBody = (await winConfigRes.json()) as StatusApiResponse;
    assert.deepEqual(winConfigBody.appInfo, {
      version: MCP_SERVER_INFO.version,
      updateChannel: 'canary',
    });
  } finally {
    if (savedEnv.short === undefined) delete process.env.COMPUTER_HISTORY_APP_SHORT_VERSION;
    else process.env.COMPUTER_HISTORY_APP_SHORT_VERSION = savedEnv.short;
    if (savedEnv.build === undefined) delete process.env.COMPUTER_HISTORY_APP_BUILD_VERSION;
    else process.env.COMPUTER_HISTORY_APP_BUILD_VERSION = savedEnv.build;
    if (savedEnv.channel === undefined) delete process.env.COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL;
    else process.env.COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL = savedEnv.channel;
    await srv.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('Web Control Panel header renders version and update-channel pills from /api/status and clears them on sign-out', async (t) => {
  const repoRoot = process.cwd();
  const tmpDir = await mkdtemp(join(tmpdir(), 'chmcp-panel-header-ui-'));
  const entryPath = join(tmpDir, 'entry.ts');
  const outPath = join(tmpDir, 'panel.mjs');
  const savedGlobals = new Map<string, PropertyDescriptor | undefined>();
  const openedChannels: MessageChannel[] = [];
  const setGlobal = (name: string, value: unknown) => {
    if (!savedGlobals.has(name)) {
      savedGlobals.set(name, Object.getOwnPropertyDescriptor(globalThis, name));
    }
    Object.defineProperty(globalThis, name, {
      value,
      configurable: true,
      writable: true,
    });
  };

  let dom: JSDOM | null = null;
  let root: ReturnType<typeof CreateRootFn> | null = null;
  let actFn: ((cb: () => void | Promise<void>) => Promise<void>) | null = null;

  t.after(async () => {
    if (root && actFn) {
      await actFn(async () => {
        root!.unmount();
      });
    }
    for (const ch of openedChannels) {
      ch.port1.close();
      ch.port2.close();
    }
    dom?.window.close();
    for (const [name, desc] of savedGlobals) {
      if (desc) {
        Object.defineProperty(globalThis, name, desc);
      } else {
        delete (globalThis as Record<string, unknown>)[name];
      }
    }
    await rm(tmpDir, { recursive: true, force: true });
  });

  await writeFile(
    entryPath,
    [
      `export * as React from 'react';`,
      `export { act } from 'react';`,
      `export { createRoot } from 'react-dom/client';`,
      `export { App } from ${JSON.stringify(join(repoRoot, 'src/web/panel.tsx'))};`,
    ].join('\n'),
  );

  await esbuild.build({
    entryPoints: [entryPath],
    outfile: outPath,
    bundle: true,
    format: 'esm',
    platform: 'browser',
    nodePaths: [join(repoRoot, 'node_modules')],
    jsx: 'automatic',
  });

  dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: 'http://127.0.0.1/',
  });
  dom.window.localStorage.setItem('chmcp_lang', 'en');
  dom.window.localStorage.setItem('chmcp_auto_refresh_ms', '0');
  dom.window.sessionStorage.setItem('chmcp_admin_token', 'test-admin-token');

  const OriginalMessageChannel = globalThis.MessageChannel;
  if (typeof OriginalMessageChannel === 'function') {
    setGlobal(
      'MessageChannel',
      class TrackedMessageChannel extends OriginalMessageChannel {
        constructor() {
          super();
          openedChannels.push(this);
        }
      },
    );
  }
  setGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  setGlobal('window', dom.window);
  setGlobal('document', dom.window.document);
  setGlobal('navigator', dom.window.navigator);
  setGlobal('localStorage', dom.window.localStorage);
  setGlobal('sessionStorage', dom.window.sessionStorage);
  setGlobal('HTMLElement', dom.window.HTMLElement);
  setGlobal('Node', dom.window.Node);
  setGlobal('Element', dom.window.Element);
  setGlobal('Event', dom.window.Event);
  setGlobal('MouseEvent', dom.window.MouseEvent);
  setGlobal('KeyboardEvent', dom.window.KeyboardEvent);
  setGlobal('getComputedStyle', dom.window.getComputedStyle);
  setGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0));
  setGlobal('cancelAnimationFrame', (id: number) => clearTimeout(id));
  setGlobal('fetch', async (input: string | URL) => {
    const url = String(input);
    if (url.startsWith('/api/status')) {
      const payload: StatusApiResponse = {
        status: {
          state: 'stopped',
          reason: 'ready',
          platform: 'darwin',
          deviceId: 'dev-ui',
          dataRoot: '/tmp/chmcp-ui',
          activeScope: null,
          mandatoryExcludedApplicationIds: [],
          storage: null,
          collector: null,
          adapters: [],
        },
        permissions: {
          platform: 'darwin',
          accessibility: 'granted',
          inputMonitoring: 'granted',
          screenRecording: 'granted',
          desktopStatus: 'unlocked',
          desktopReason: 'ready',
          checkedAtMs: 1_735_200_000_000,
        },
        dataRoot: '/tmp/chmcp-ui',
        appInfo: {
          version: '0.9.1-canary.3',
          buildVersion: '0.9.1.3',
          updateChannel: 'canary',
        },
      };
      return new Response(JSON.stringify(payload), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      });
    }
    if (url === '/api/leases') {
      return new Response(JSON.stringify({ leases: [] }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      });
    }
    return new Response(JSON.stringify({ error: 'unexpected-url' }), { status: 404 });
  });

  const mod = (await import(pathToFileURL(outPath).href)) as {
    React: typeof React;
    act: (cb: () => void | Promise<void>) => Promise<void>;
    createRoot: typeof CreateRootFn;
    App: React.ComponentType;
  };
  actFn = mod.act;

  const container = dom.window.document.getElementById('root')!;
  root = mod.createRoot(container);

  await mod.act(async () => {
    root!.render(mod.React.createElement(mod.App));
  });
  await mod.act(async () => {
    await Promise.resolve();
  });

  const versionPill = container.querySelector('.chmcp-header .chmcp-brand .chmcp-version-pill');
  const channelPill = container.querySelector('.chmcp-header .chmcp-brand .chmcp-channel-pill');
  assert.ok(versionPill, 'version pill must render in header brand');
  assert.equal(versionPill.textContent, 'v0.9.1-canary.3');
  assert.equal(versionPill.getAttribute('title'), 'Build: 0.9.1.3');
  assert.ok(channelPill, 'update channel pill must render in header brand');
  assert.equal(channelPill.textContent, 'Canary');
  assert.equal(channelPill.getAttribute('data-channel'), 'canary');

  // Sign out clears appInfo and hides header pills immediately.
  const signOutBtn = [...container.querySelectorAll('button')].find((b) => b.textContent === 'Sign out');
  assert.ok(signOutBtn);
  await mod.act(async () => {
    signOutBtn.dispatchEvent(new dom!.window.MouseEvent('click', { bubbles: true }));
  });
  assert.equal(container.querySelector('.chmcp-version-pill'), null);
  assert.equal(container.querySelector('.chmcp-channel-pill'), null);
});
