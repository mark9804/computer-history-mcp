import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { lstat, mkdtemp, open, readFile, realpath, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

interface MacosAppBuildModule {
  DEFAULT_SPARKLE_FEED_URL: string;
  DEFAULT_SPARKLE_CANARY_FEED_URL: string;
  DEFAULT_SPARKLE_PUBLIC_ED_KEY: string;
  SPARKLE_WEEKLY_CHECK_INTERVAL: number;
  validateSparkleFeedUrl(rawUrl: string): string;
  validateSparklePublicEdKey(rawKey: string): string;
  validateUpdateChannel(rawChannel: string): 'stable' | 'canary';
  deriveDefaultBuildVersion(shortVersion: string): string;
  deriveCanaryFeedUrl(stableFeedUrl: string): string;
  parseCliArgs(
    argv: string[],
    env?: NodeJS.ProcessEnv,
  ): {
    outPath: string | null;
    install: boolean;
    sign: string;
    noTimestamp: boolean;
    printResultJson: boolean;
    channel: 'stable' | 'canary';
    shortVersion: string | null;
    sparkleFeedUrl: string;
    sparkleCanaryFeedUrl: string;
    sparklePublicEdKey: string;
    buildVersion: string | null;
  };
  parseCodeSigningIdentities(stdout: string): Array<{ sha1: string; name: string }>;
  selectAutoSigningIdentity(stdout: string): {
    mode: string;
    kind: string;
    identity: string;
    multipleCandidates: boolean;
    candidateCount: number;
  };
  findDisallowedNodeDylibs(otoolOutput: string): string[];
}

const ROOT = dirname(dirname(dirname(fileURLToPath(import.meta.url))));
const onlyMac = { skip: process.platform !== 'darwin' };

test('parseCliArgs tolerates pnpm-forwarded -- separator while still validating Sparkle, channel, and option values', async () => {
  const {
    DEFAULT_SPARKLE_FEED_URL,
    DEFAULT_SPARKLE_CANARY_FEED_URL,
    DEFAULT_SPARKLE_PUBLIC_ED_KEY,
    parseCliArgs,
    validateSparkleFeedUrl,
    validateSparklePublicEdKey,
    validateUpdateChannel,
    deriveDefaultBuildVersion,
    deriveCanaryFeedUrl,
  } = (await import(
    pathToFileURL(join(ROOT, 'scripts/build-macos-app.mjs')).href,
  )) as MacosAppBuildModule;

  const syntheticEdKey = Buffer.alloc(32, 0x11).toString('base64');
  const withSeparator = parseCliArgs(
    [
      '--',
      '--install',
      '--no-timestamp',
      '--sign',
      'ad-hoc',
      '--channel',
      'canary',
      '--short-version',
      '0.9.1-canary.2',
      '--sparkle-feed-url',
      'https://updates.example.com/appcast.xml',
      '--sparkle-canary-feed-url',
      'https://updates.example.com/canary/appcast.xml',
      '--sparkle-public-ed-key',
      syntheticEdKey,
      '--build-version',
      '0.9.1.2',
    ],
    {},
  );
  assert.equal(withSeparator.install, true);
  assert.equal(withSeparator.noTimestamp, true);
  assert.equal(withSeparator.sign, 'ad-hoc');
  assert.equal(withSeparator.outPath, null);
  assert.equal(withSeparator.channel, 'canary');
  assert.equal(withSeparator.shortVersion, '0.9.1-canary.2');
  assert.equal(withSeparator.sparkleFeedUrl, 'https://updates.example.com/appcast.xml');
  assert.equal(withSeparator.sparkleCanaryFeedUrl, 'https://updates.example.com/canary/appcast.xml');
  assert.equal(withSeparator.sparklePublicEdKey, syntheticEdKey);
  assert.equal(withSeparator.buildVersion, '0.9.1.2');

  const direct = parseCliArgs(['--install'], {});
  assert.equal(direct.install, true);
  assert.equal(direct.noTimestamp, false);
  assert.equal(direct.channel, 'stable');
  assert.equal(direct.shortVersion, null);
  assert.equal(direct.sparkleFeedUrl, DEFAULT_SPARKLE_FEED_URL);
  assert.equal(direct.sparkleCanaryFeedUrl, DEFAULT_SPARKLE_CANARY_FEED_URL);
  assert.equal(direct.sparklePublicEdKey, DEFAULT_SPARKLE_PUBLIC_ED_KEY);
  assert.equal(validateSparklePublicEdKey(DEFAULT_SPARKLE_PUBLIC_ED_KEY), DEFAULT_SPARKLE_PUBLIC_ED_KEY);
  assert.equal(direct.buildVersion, null);

  // Fork GitHub stable URL derives matching fork canary URL automatically.
  const forkArgs = parseCliArgs(
    ['--sparkle-feed-url', 'https://github.com/acme-org/fork/releases/latest/download/appcast.xml'],
    { COMPUTER_HISTORY_UPDATE_CHANNEL: 'canary' },
  );
  assert.equal(forkArgs.channel, 'canary');
  assert.equal(
    forkArgs.sparkleCanaryFeedUrl,
    'https://github.com/acme-org/fork/releases/download/canary/appcast.xml',
  );
  assert.equal(
    deriveCanaryFeedUrl('https://updates.example.com/custom.xml'),
    DEFAULT_SPARKLE_CANARY_FEED_URL,
  );

  // Explicit empty `--sparkle-public-ed-key ""` clears the baked default for unsigned/local experiments.
  const clearedKey = parseCliArgs(['--sparkle-public-ed-key', ''], {});
  assert.equal(clearedKey.sparklePublicEdKey, '');

  assert.equal(validateUpdateChannel('stable'), 'stable');
  assert.equal(validateUpdateChannel('canary'), 'canary');
  assert.throws(() => validateUpdateChannel('beta'), /invalid-update-channel/);
  assert.equal(deriveDefaultBuildVersion('0.9.0'), '0.9.0.10000');
  assert.equal(deriveDefaultBuildVersion(' 0.9.0 '), '0.9.0.10000');
  assert.equal(deriveDefaultBuildVersion('0.9.1-canary.3'), '0.9.1.3');
  assert.equal(deriveDefaultBuildVersion('0.9.1-canary.9999'), '0.9.1.9999');
  assert.equal(deriveDefaultBuildVersion('0.9.1-canary.10000'), '0.9.1-canary.10000');
  assert.equal(deriveDefaultBuildVersion('0.9.0+meta'), '0.9.0+meta');
  assert.equal(deriveDefaultBuildVersion('1.2.3-custom'), '1.2.3-custom');
  assert.equal(deriveDefaultBuildVersion('0.9.1-canary.0'), '0.9.1-canary.0');
  assert.equal(validateSparkleFeedUrl(DEFAULT_SPARKLE_FEED_URL), DEFAULT_SPARKLE_FEED_URL);
  assert.equal(validateSparklePublicEdKey(''), '');
  assert.equal(validateSparklePublicEdKey(syntheticEdKey), syntheticEdKey);
  assert.throws(() => validateSparkleFeedUrl('http://insecure.example.com/appcast.xml'), /https/);
  assert.throws(() => validateSparklePublicEdKey('not-valid-key'), /32-byte Ed25519/);
  assert.throws(() => validateSparklePublicEdKey(Buffer.alloc(16, 1).toString('base64')), /32-byte Ed25519/);

  assert.throws(() => parseCliArgs(['--out', '--']), /missing value for --out/);
  assert.throws(() => parseCliArgs(['--sign', '--']), /missing value for --sign/);
  assert.throws(() => parseCliArgs(['--channel', 'nightly']), /invalid-update-channel/);
  assert.throws(() => parseCliArgs(['--channel', '--']), /missing value for --channel/);
  assert.throws(() => parseCliArgs(['--short-version', '--']), /missing value for --short-version/);
  assert.throws(() => parseCliArgs(['--sparkle-feed-url', '--']), /missing value for --sparkle-feed-url/);
  assert.throws(() => parseCliArgs(['--sparkle-canary-feed-url', '--']), /missing value for --sparkle-canary-feed-url/);
  assert.throws(() => parseCliArgs(['--sparkle-public-ed-key', '--']), /missing value for --sparkle-public-ed-key/);
  assert.throws(() => parseCliArgs(['--build-version', '--']), /missing value for --build-version/);
  assert.throws(() => parseCliArgs(['--build-version', '   ']), /missing value for --build-version/);
  assert.throws(() => parseCliArgs(['--', '--bogus-flag']), /unknown option: --bogus-flag/);
});

test('code signing identity parser prefers Developer ID, ignores revoked entries, and falls back to ad-hoc', async () => {
  const { parseCodeSigningIdentities, selectAutoSigningIdentity } = (await import(
    pathToFileURL(join(ROOT, 'scripts/build-macos-app.mjs')).href,
  )) as MacosAppBuildModule;
  const sampleWithDevId = [
    '  1) 1111111111111111111111111111111111111111 "Apple Development: Synthetic Dev (TEAM000001)"',
    '  2) 2222222222222222222222222222222222222222 "Developer ID Application: Revoked Org (TEAM000002)" (CSSMERR_TP_CERT_REVOKED)',
    '  3) 3333333333333333333333333333333333333333 "Developer ID Application: Example Org (TEAM000003)"',
    '  4) 3333333333333333333333333333333333333333 "Developer ID Application: Example Org (TEAM000003)"',
    '     3 valid identities found',
  ].join('\n');

  const parsed = parseCodeSigningIdentities(sampleWithDevId);
  assert.equal(parsed.length, 2);
  assert.deepEqual(selectAutoSigningIdentity(sampleWithDevId), {
    mode: 'certificate',
    kind: 'developer-id',
    identity: '3333333333333333333333333333333333333333',
    multipleCandidates: false,
    candidateCount: 1,
  });

  const sampleAppleDevOnly = [
    '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Apple Development: Synthetic Dev (TEAM000001)"',
    '     1 valid identities found',
  ].join('\n');
  assert.deepEqual(selectAutoSigningIdentity(sampleAppleDevOnly), {
    mode: 'certificate',
    kind: 'apple-development',
    identity: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    multipleCandidates: false,
    candidateCount: 1,
  });

  const sampleEmpty = '     0 valid identities found\n';
  assert.deepEqual(selectAutoSigningIdentity(sampleEmpty), {
    mode: 'ad-hoc',
    kind: 'ad-hoc',
    identity: '-',
    multipleCandidates: false,
    candidateCount: 0,
  });
});

test('otool dylib validator accepts official system-linked Node and rejects Homebrew dylibs', async () => {
  const { findDisallowedNodeDylibs } = (await import(
    pathToFileURL(join(ROOT, 'scripts/build-macos-app.mjs')).href,
  )) as MacosAppBuildModule;

  const officialNodeOtool = [
    '/tmp/node:',
    '\t/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation (compatibility version 150.0.0, current version 3038.1.255)',
    '\t/System/Library/Frameworks/Security.framework/Versions/A/Security (compatibility version 1.0.0, current version 61439.1.1)',
    '\t/usr/lib/libc++.1.dylib (compatibility version 1.0.0, current version 1800.101.0)',
    '\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1351.0.0)',
  ].join('\n');
  assert.deepEqual(findDisallowedNodeDylibs(officialNodeOtool), []);

  const homebrewNodeOtool = [
    '/opt/homebrew/bin/node:',
    '\t/opt/homebrew/opt/icu4c/lib/libicui18n.76.dylib (compatibility version 76.0.0, current version 76.1.0)',
    '\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1351.0.0)',
  ].join('\n');
  assert.deepEqual(findDisallowedNodeDylibs(homebrewNodeOtool), [
    '/opt/homebrew/opt/icu4c/lib/libicui18n.76.dylib',
  ]);
});

test(
  'build-macos-app creates a self-contained verified .app without touching workspace native-bin and boots packaged worker',
  onlyMac,
  async (t) => {
    const baseTmp = await realpath(tmpdir());
    const workDir = await mkdtemp(join(baseTmp, 'ch-app-bundle-test-'));
    t.after(() => rm(workDir, { recursive: true, force: true }));

    // Record workspace native-bin baseline (if present) to prove build-macos-app never mutates live binaries.
    const workspaceCollector = join(ROOT, 'native-bin', 'computer-history-collector');
    let baselineCollectorStat: { ino: number; mtimeMs: number } | null = null;
    try {
      const st = await lstat(workspaceCollector);
      baselineCollectorStat = { ino: st.ino, mtimeMs: st.mtimeMs };
    } catch {
      baselineCollectorStat = null;
    }

    const appOut = join(workDir, 'ComputerHistoryHost.app');
    const syntheticEdKey = Buffer.alloc(32, 0x33).toString('base64');
    const customFeedUrl = 'https://github.com/mark9804/computer-history-mcp/releases/latest/download/appcast.xml';
    const buildRes = spawnSync(
      process.execPath,
      [
        join(ROOT, 'scripts/build-macos-app.mjs'),
        '--out',
        appOut,
        '--sign',
        'ad-hoc',
        '--no-timestamp',
        '--channel',
        'canary',
        '--short-version',
        '0.9.1-canary.2',
        '--sparkle-feed-url',
        customFeedUrl,
        '--sparkle-public-ed-key',
        syntheticEdKey,
        '--build-version',
        '0.9.1.2',
        '--print-result-json',
      ],
      { cwd: ROOT, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );
    assert.equal(buildRes.status, 0, buildRes.stderr || buildRes.stdout);

    const summary = JSON.parse(buildRes.stdout.trim()) as {
      ok: boolean;
      bundleId: string;
      signingMode: string;
      outputs: string[];
    };
    assert.equal(summary.ok, true);
    assert.equal(summary.bundleId, 'com.computer-history.mcp.host');
    assert.equal(summary.signingMode, 'ad-hoc');
    assert.deepEqual(summary.outputs, [appOut]);

    if (baselineCollectorStat) {
      const after = await lstat(workspaceCollector);
      assert.equal(after.ino, baselineCollectorStat.ino, 'workspace native-bin collector inode must remain untouched');
      assert.equal(after.mtimeMs, baselineCollectorStat.mtimeMs, 'workspace native-bin collector mtime must remain untouched');
    }

    // Verify strict deep code signature.
    const verifySig = spawnSync('/usr/bin/codesign', ['--verify', '--deep', '--strict', '--verbose=2', appOut], {
      encoding: 'utf8',
    });
    assert.equal(verifySig.status, 0, verifySig.stderr || verifySig.stdout);

    // Verify Info.plist keys via plutil (including Sparkle 2 feed & policy keys).
    const plistJsonRes = spawnSync(
      '/usr/bin/plutil',
      ['-convert', 'json', '-o', '-', join(appOut, 'Contents', 'Info.plist')],
      { encoding: 'utf8' },
    );
    assert.equal(plistJsonRes.status, 0, plistJsonRes.stderr);
    const infoPlist = JSON.parse(plistJsonRes.stdout) as Record<string, unknown>;
    assert.equal(infoPlist.CFBundleIdentifier, 'com.computer-history.mcp.host');
    assert.equal(infoPlist.LSUIElement, true);
    assert.equal(infoPlist.LSMinimumSystemVersion, '15.0');
    assert.equal(infoPlist.CFBundleExecutable, 'ComputerHistoryHost');
    assert.equal(infoPlist.CFBundleShortVersionString, '0.9.1-canary.2');
    assert.equal(infoPlist.CFBundleVersion, '0.9.1.2');
    assert.equal(infoPlist.CHDefaultUpdateChannel, 'canary');
    assert.equal(
      infoPlist.CHCanaryFeedURL,
      'https://github.com/mark9804/computer-history-mcp/releases/download/canary/appcast.xml',
    );
    assert.equal(infoPlist.SUFeedURL, customFeedUrl);
    assert.equal(infoPlist.SUPublicEDKey, syntheticEdKey);
    assert.equal(infoPlist.SUScheduledCheckInterval, 604800);
    assert.equal(infoPlist.SUAutomaticallyUpdate, false);
    assert.equal(infoPlist.SUAllowsAutomaticUpdates, false);
    assert.equal(infoPlist.SUEnableAutomaticChecks, false, 'ad-hoc dev build must keep SUEnableAutomaticChecks=false even when SUPublicEDKey is supplied');

    // Verify embedded Sparkle.framework, all 5 nested components, stripped Autoupdate entitlement,
    // deep signature, rpath linkage, and third-party license notice.
    const sparkleFrameworkDir = join(appOut, 'Contents', 'Frameworks', 'Sparkle.framework');
    const sparkleVersionsB = join(sparkleFrameworkDir, 'Versions', 'B');
    assert.equal((await lstat(sparkleFrameworkDir)).isDirectory(), true);
    for (const signedTarget of [
      sparkleFrameworkDir,
      join(sparkleVersionsB, 'Autoupdate'),
      join(sparkleVersionsB, 'Updater.app'),
      join(sparkleVersionsB, 'XPCServices', 'Downloader.xpc'),
      join(sparkleVersionsB, 'XPCServices', 'Installer.xpc'),
    ]) {
      const verifyTarget = spawnSync('/usr/bin/codesign', ['--verify', '--deep', '--strict', '--verbose=2', signedTarget], {
        encoding: 'utf8',
      });
      assert.equal(verifyTarget.status, 0, `${signedTarget}: ${verifyTarget.stderr || verifyTarget.stdout}`);
    }
    const autoupdateEnt = spawnSync(
      '/usr/bin/codesign',
      ['-d', '--entitlements', '-', '--xml', join(sparkleVersionsB, 'Autoupdate')],
      { encoding: 'utf8' },
    );
    assert.equal(
      autoupdateEnt.stdout.includes('com.apple.application-identifier'),
      false,
      'Autoupdate must strip upstream ad-hoc com.apple.application-identifier entitlement',
    );
    const otoolHost = spawnSync(
      '/usr/bin/otool',
      ['-L', join(appOut, 'Contents', 'MacOS', 'ComputerHistoryHost')],
      { encoding: 'utf8' },
    );
    assert.equal(otoolHost.status, 0, otoolHost.stderr);
    assert.match(otoolHost.stdout, /@rpath\/Sparkle\.framework\/Versions\/B\/Sparkle/);
    const notices = await readFile(join(appOut, 'Contents', 'Resources', 'runtime', 'THIRD_PARTY_NOTICES.txt'), 'utf8');
    assert.match(notices, /Sparkle/);

    // Verify AppIcon.icns starts with the Apple ICNS magic bytes ('icns' = 0x69636e73).
    const icnsPath = join(appOut, 'Contents', 'Resources', 'AppIcon.icns');
    const icnsHandle = await open(icnsPath, 'r');
    try {
      const magic = Buffer.alloc(4);
      const { bytesRead } = await icnsHandle.read(magic, 0, 4, 0);
      assert.equal(bytesRead, 4);
      assert.equal(magic.toString('ascii'), 'icns');
    } finally {
      await icnsHandle.close();
    }

    // Resolve packaged layout directly via ComputerHistoryHost --print-layout.
    const layoutRes = spawnSync(
      join(appOut, 'Contents', 'MacOS', 'ComputerHistoryHost'),
      ['--print-layout'],
      { encoding: 'utf8' },
    );
    assert.equal(layoutRes.status, 0, layoutRes.stderr);
    const layout = JSON.parse(layoutRes.stdout) as {
      nodeExecutablePath: string;
      nativeBinDir: string;
      nativeManifestDir: string;
      storageLockPath: string;
      storageLockManifestPath: string;
      cliScriptPath: string;
    };

    // Boot packaged Contents/Helpers/node running Contents/Resources/runtime/dist/server/cli.js serve --worker.
    const dataDir = join(workDir, 'worker-data');
    const worker = spawn(
      layout.nodeExecutablePath,
      [layout.cliScriptPath, 'serve', '--worker', '--port', '0', '--data-dir', dataDir],
      {
        cwd: workDir,
        stdio: ['ignore', 'pipe', 'pipe'],
        env: {
          PATH: '/usr/bin:/bin:/usr/sbin:/sbin',
          HOME: process.env.HOME ?? workDir,
          TMPDIR: workDir,
          COMPUTER_HISTORY_NATIVE_BIN_DIR: layout.nativeBinDir,
          COMPUTER_HISTORY_NATIVE_MANIFEST_DIR: layout.nativeManifestDir,
          COMPUTER_HISTORY_STORAGE_LOCK_PATH: layout.storageLockPath,
          COMPUTER_HISTORY_STORAGE_LOCK_MANIFEST_PATH: layout.storageLockManifestPath,
          COMPUTER_HISTORY_DEFAULT_UPDATE_CHANNEL: 'canary',
          COMPUTER_HISTORY_APP_SHORT_VERSION: '0.9.1-canary.2',
          COMPUTER_HISTORY_APP_BUILD_VERSION: '0.9.1.2',
        },
      },
    );

    let stderrBuf = '';
    worker.stderr.on('data', (chunk: Buffer) => {
      stderrBuf += chunk.toString('utf8');
    });

    try {
      const ready = await new Promise<{ baseUrl: string; adminToken: string }>((resolveReady, rejectReady) => {
        let stdoutBuf = '';
        const timer = setTimeout(() => {
          rejectReady(new Error(`packaged worker startup timed out. stdout=${stdoutBuf} stderr=${stderrBuf}`));
        }, 15_000);
        worker.once('exit', (code, signal) => {
          clearTimeout(timer);
          rejectReady(new Error(`packaged worker exited early code=${code} signal=${signal} stderr=${stderrBuf}`));
        });
        worker.stdout.on('data', (chunk: Buffer) => {
          stdoutBuf += chunk.toString('utf8');
          const match = /Web UI:\s*(http:\/\/127\.0\.0\.1:\d+)\/#token=([A-Za-z0-9_-]+)/.exec(stdoutBuf);
          if (match) {
            clearTimeout(timer);
            resolveReady({ baseUrl: match[1]!, adminToken: match[2]! });
          }
        });
      });

      const statusRes = await fetch(`${ready.baseUrl}/api/status?permissions=0`, {
        headers: { Authorization: `Bearer ${ready.adminToken}` },
      });
      assert.equal(statusRes.status, 200);
      const body = (await statusRes.json()) as {
        status: { state: string };
        stdioLauncher: { command: string; args: string[] };
        appInfo?: { version: string; buildVersion?: string; updateChannel?: string };
      };
      assert.equal(body.status.state, 'not-initialized');
      assert.deepEqual(body.appInfo, {
        version: '0.9.1-canary.2',
        buildVersion: '0.9.1.2',
        updateChannel: 'canary',
      });
      assert.equal(await realpath(body.stdioLauncher.command), await realpath(layout.nodeExecutablePath));
      assert.equal(await realpath(body.stdioLauncher.args[0]!), await realpath(layout.cliScriptPath));
      assert.equal(body.stdioLauncher.args[1], 'stdio');

      const exited = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>((resolveExit) => {
        worker.once('close', (code, signal) => resolveExit({ code, signal }));
      });
      worker.kill('SIGTERM');
      const exitInfo = await exited;
      assert.equal(exitInfo.code, 0, `expected clean exit 0 on SIGTERM, got ${JSON.stringify(exitInfo)} stderr=${stderrBuf}`);
      assert.equal(
        stderrBuf.includes('MODULE_TYPELESS_PACKAGE_JSON'),
        false,
        `bundled runtime/package.json must suppress MODULE_TYPELESS_PACKAGE_JSON warning; stderr=${stderrBuf}`,
      );
    } finally {
      if (worker.exitCode === null && worker.signalCode === null) {
        worker.kill('SIGKILL');
      }
    }
  },
);
