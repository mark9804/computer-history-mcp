import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { generateKeyPairSync } from 'node:crypto';
import { mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

interface ReleaseVersionMetadata {
  tag: string;
  tagVersion: string;
  baseVersion: string;
  shortVersion: string;
  buildVersion: string;
  channel: 'stable' | 'canary';
  canaryNumber: number | null;
}

interface ReleaseMacosModule {
  DEFAULT_GITHUB_REPO: string;
  DEFAULT_MAX_APPCAST_ITEMS: number;
  DEFAULT_MAX_CANARY_APPCAST_ITEMS: number;
  validateReleaseRepo(repo: string): string;
  deriveReleaseVersionMetadata(
    tag: string,
    pkgVersion: string,
    opts?: { channel?: 'stable' | 'canary' | null; allowVersionMismatch?: boolean },
  ): ReleaseVersionMetadata;
  validateReleaseTag(
    tag: string,
    pkgVersion: string,
    opts?: { channel?: 'stable' | 'canary' | null; allowVersionMismatch?: boolean },
  ): ReleaseVersionMetadata;
  parseReleaseCliArgs(
    argv: string[],
    env?: NodeJS.ProcessEnv,
  ): {
    mode: 'release' | 'sync-canary-appcast';
    syncCanaryAppcast: boolean;
    tag?: string;
    channel?: 'stable' | 'canary' | null;
    repo: string;
    outDir?: string;
    outFilePath?: string;
    newAppcastPath?: string;
    sign?: string;
    buildVersion?: string | null;
    sparkleFeedUrl?: string;
    sparkleCanaryFeedUrl?: string;
    sparklePublicEdKey?: string;
    previousAppcastPath: string | null;
    previousAppcastPaths: string[];
    notesFilePath?: string | null;
    skipNotarize?: boolean;
    allowVersionMismatch?: boolean;
    printResultJson: boolean;
  };
  verifyDeveloperIdSignedApp(appPath: string): { teamIdentifier: string };
  notarizeAndStapleApp(opts: {
    appPath: string;
    keyId?: string;
    issuerId?: string;
    keyP8Base64?: string;
  }): Promise<{ submissionId: string; status: string }>;
  verifyEd25519SignatureWithPublicKey(
    archiveBytes: Buffer,
    publicEdKeyBase64: string,
    edSignatureBase64: string,
  ): boolean;
  resolveSparkleSignUpdateBinary(macosPackageDir?: string, swiftBinDir?: string | null): Promise<string>;
  signAndVerifyArchive(opts: {
    archivePath: string;
    publicEdKey: string;
    edPrivateKey: string;
    signUpdateBin?: string;
  }): Promise<{ edSignature: string; archiveLength: number; archiveSha256: string }>;
  extractPreviousAppcastItems(
    previousXml: string | string[],
    opts: {
      repo: string;
      currentBuildVersion?: string;
      channel?: 'stable' | 'canary';
      maxPreviousItems?: number;
    },
  ): string[];
  renderReleaseNotesHtml(notesText: string): string;
  buildAppcastXml(opts: {
    repo: string;
    tag: string;
    channel?: 'stable' | 'canary';
    shortVersion: string;
    buildVersion: string;
    minimumSystemVersion?: string;
    hardwareRequirements?: string;
    archiveFilename: string;
    archiveLength: number;
    edSignature: string;
    pubDate?: Date;
    notesText?: string;
    previousAppcastXml?: string | string[];
    maxItems?: number;
  }): string;
  syncCanaryAppcastXml(opts: {
    repo: string;
    newAppcastXml: string;
    previousAppcastXml: string | string[];
    maxItems?: number;
  }): string;
  validateXmlWellFormed(xmlContent: string): void;
  releaseMacosApp(
    argv: string[],
    env?: NodeJS.ProcessEnv,
  ): Promise<{
    ok: boolean;
    mode?: string;
    repo?: string;
    tag?: string;
    channel?: 'stable' | 'canary';
    shortVersion?: string;
    buildVersion?: string;
    archiveFilename?: string;
    archivePath?: string;
    appcastPath?: string;
    checksumsPath?: string;
    outFilePath?: string;
    notarization?: { skipped: boolean };
  }>;
}

const ROOT = dirname(dirname(dirname(fileURLToPath(import.meta.url))));
const onlyMac = { skip: process.platform !== 'darwin' };

async function loadReleaseModule(): Promise<ReleaseMacosModule> {
  return (await import(
    pathToFileURL(join(ROOT, 'scripts/release-macos-app.mjs')).href,
  )) as ReleaseMacosModule;
}

function makeEphemeralEd25519Pair(): { privateSeedBase64: string; publicKeyBase64: string } {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const privJwk = privateKey.export({ format: 'jwk' }) as { d: string };
  const pubJwk = publicKey.export({ format: 'jwk' }) as { x: string };
  return {
    privateSeedBase64: Buffer.from(privJwk.d, 'base64url').toString('base64'),
    publicKeyBase64: Buffer.from(pubJwk.x, 'base64url').toString('base64'),
  };
}

function parseEnclosureUrls(xml: string): URL[] {
  return [...xml.matchAll(/<enclosure\b[^>]*\burl=(?:"([^"]+)"|'([^']+)')/g)].map(
    (m) => new URL(m[1] ?? m[2] ?? ''),
  );
}

test('release CLI and version metadata validators enforce 4-part Sparkle versions, channels, repeatable previous appcasts, and sync mode', async () => {
  const mod = await loadReleaseModule();

  // Stable tag derives X.Y.Z.10000 monotonic build version.
  assert.deepEqual(mod.deriveReleaseVersionMetadata('v0.9.0', '0.9.0'), {
    tag: 'v0.9.0',
    tagVersion: '0.9.0',
    baseVersion: '0.9.0',
    shortVersion: '0.9.0',
    buildVersion: '0.9.0.10000',
    channel: 'stable',
    canaryNumber: null,
  });

  // Canary tag matching pkgVersion or pkgVersion patch + 1 derives X.Y.Z.N.
  assert.deepEqual(mod.deriveReleaseVersionMetadata('v0.9.0-canary.1', '0.9.0', { channel: 'canary' }), {
    tag: 'v0.9.0-canary.1',
    tagVersion: '0.9.0-canary.1',
    baseVersion: '0.9.0',
    shortVersion: '0.9.0-canary.1',
    buildVersion: '0.9.0.1',
    channel: 'canary',
    canaryNumber: 1,
  });
  assert.deepEqual(mod.deriveReleaseVersionMetadata('v0.9.1-canary.42', '0.9.0', { channel: 'canary' }), {
    tag: 'v0.9.1-canary.42',
    tagVersion: '0.9.1-canary.42',
    baseVersion: '0.9.1',
    shortVersion: '0.9.1-canary.42',
    buildVersion: '0.9.1.42',
    channel: 'canary',
    canaryNumber: 42,
  });
  assert.deepEqual(mod.deriveReleaseVersionMetadata('v0.9.1-canary.9999', '0.9.0'), {
    tag: 'v0.9.1-canary.9999',
    tagVersion: '0.9.1-canary.9999',
    baseVersion: '0.9.1',
    shortVersion: '0.9.1-canary.9999',
    buildVersion: '0.9.1.9999',
    channel: 'canary',
    canaryNumber: 9999,
  });

  // Invalid formats, out-of-range canary numbers, and mismatches fail closed.
  assert.throws(() => mod.deriveReleaseVersionMetadata('0.9.0', '0.9.0'), /invalid-release-tag/);
  assert.throws(() => mod.deriveReleaseVersionMetadata('v0.9.0-beta.1', '0.9.0'), /invalid-release-tag/);
  assert.throws(() => mod.deriveReleaseVersionMetadata('v0.9.0-canary.0', '0.9.0'), /invalid-release-tag/);
  assert.throws(() => mod.deriveReleaseVersionMetadata('v0.9.0-canary.01', '0.9.0'), /invalid-release-tag/);
  assert.throws(() => mod.deriveReleaseVersionMetadata('v0.9.0-canary.10000', '0.9.0'), /invalid-release-tag/);
  assert.throws(() => mod.deriveReleaseVersionMetadata('v0.10.0', '0.9.0'), /release-tag-version-mismatch/);
  assert.throws(() => mod.deriveReleaseVersionMetadata('v0.9.2-canary.1', '0.9.0'), /release-tag-version-mismatch/);
  assert.throws(
    () => mod.deriveReleaseVersionMetadata('v0.9.0', '0.9.0', { channel: 'canary' }),
    /release-channel-tag-mismatch/,
  );
  assert.throws(
    () => mod.deriveReleaseVersionMetadata('v0.9.1-canary.1', '0.9.0', { channel: 'stable' }),
    /release-channel-tag-mismatch/,
  );
  assert.equal(
    mod.validateReleaseTag('v0.10.0', '0.9.0', { allowVersionMismatch: true }).buildVersion,
    '0.10.0.10000',
  );

  assert.equal(mod.validateReleaseRepo('mark9804/computer-history-mcp'), 'mark9804/computer-history-mcp');
  assert.throws(() => mod.validateReleaseRepo('bad repo/name'), /invalid-release-repo/);
  assert.throws(() => mod.validateReleaseRepo('only-owner'), /invalid-release-repo/);

  // Custom `--repo` derives matching SUFeedURL and CHCanaryFeedURL and collects repeatable `--previous-appcast`.
  const parsedFork = mod.parseReleaseCliArgs(
    [
      '--',
      '--tag',
      'v0.9.1-canary.2',
      '--channel',
      'canary',
      '--repo',
      'acme-org/custom-fork',
      '--out-dir',
      '/tmp/ch-rel-out',
      '--previous-appcast',
      '/tmp/canary-prev.xml',
      '--previous-appcast',
      '/tmp/stable-prev.xml',
      '--skip-notarize',
    ],
    {},
  );
  assert.equal(parsedFork.mode, 'release');
  assert.equal(parsedFork.tag, 'v0.9.1-canary.2');
  assert.equal(parsedFork.channel, 'canary');
  assert.equal(parsedFork.repo, 'acme-org/custom-fork');
  assert.equal(
    parsedFork.sparkleFeedUrl,
    'https://github.com/acme-org/custom-fork/releases/latest/download/appcast.xml',
  );
  assert.equal(
    parsedFork.sparkleCanaryFeedUrl,
    'https://github.com/acme-org/custom-fork/releases/download/canary/appcast.xml',
  );
  assert.equal(parsedFork.previousAppcastPaths.length, 2);
  assert.equal(parsedFork.skipNotarize, true);
  assert.equal(parsedFork.allowVersionMismatch, false);

  // Sync mode argument parsing.
  const parsedSync = mod.parseReleaseCliArgs(
    [
      '--sync-canary-appcast',
      '--new-appcast',
      '/tmp/stable.xml',
      '--previous-appcast',
      '/tmp/canary.xml',
      '--repo',
      'acme-org/custom-fork',
      '--out-file',
      '/tmp/synced.xml',
    ],
    {},
  );
  assert.equal(parsedSync.mode, 'sync-canary-appcast');
  assert.equal(parsedSync.repo, 'acme-org/custom-fork');
  assert.equal(parsedSync.previousAppcastPaths.length, 1);

  assert.throws(() => mod.parseReleaseCliArgs(['--out-dir', '/tmp/x'], {}), /missing required option: --tag/);
  assert.throws(() => mod.parseReleaseCliArgs(['--tag', 'v0.9.0'], {}), /missing required option: --out-dir/);
  assert.throws(() => mod.parseReleaseCliArgs(['--tag', '   ', '--out-dir', '/tmp/x'], {}), /missing value for --tag/);
  assert.throws(() => mod.parseReleaseCliArgs(['--tag', 'v0.9.0', '--out-dir', '/tmp/x', '--bogus'], {}), /unknown option/);
  assert.throws(
    () => mod.parseReleaseCliArgs(['--sync-canary-appcast', '--new-appcast', '/tmp/a.xml'], {}),
    /missing required option for --sync-canary-appcast: --previous-appcast/,
  );
});

test(
  'buildAppcastXml, extractPreviousAppcastItems, and syncCanaryAppcastXml enforce strict channel isolation and resist XML spoofing',
  onlyMac,
  async () => {
    const mod = await loadReleaseModule();
    const repo = 'mark9804/computer-history-mcp';
    const fakeSig = Buffer.alloc(64, 0xaa).toString('base64');

    // Invalid pubDate and malformed XML fail closed.
    assert.throws(
      () =>
        mod.buildAppcastXml({
          repo,
          tag: 'v0.9.0',
          shortVersion: '0.9.0',
          buildVersion: '0.9.0.10000',
          archiveFilename: 'ComputerHistory-0.9.0-macos-arm64.zip',
          archiveLength: 100,
          edSignature: fakeSig,
          pubDate: new Date('not-a-date'),
        }),
      /invalid-pub-date/,
    );
    assert.throws(
      () => mod.extractPreviousAppcastItems('<rss><unclosed></rss>', { repo, currentBuildVersion: '0.9.0.10000' }),
      /invalid-appcast-xml/,
    );

    const adversarialPreviousXml = [
      '<?xml version="1.0" encoding="utf-8"?>',
      '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">',
      '  <channel>',
      '    <title>Computer History Updates</title>',
      '    <!--',
      '    <item>',
      '      <title>Commented Out Version Must Stay Dead</title>',
      '      <sparkle:version>0.8.9.10000</sparkle:version>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.8.9/ComputerHistory-0.8.9-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="99" type="application/octet-stream" />`,
      '    </item>',
      '    -->',
      '    <item>',
      '      <title>Canary Leak Attempt Into Stable Feed</title>',
      '      <sparkle:version>0.9.0.1</sparkle:version>',
      '      <sparkle:channel>canary</sparkle:channel>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.9.0-canary.1/ComputerHistory-0.9.0-canary.1-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="101" type="application/octet-stream" />`,
      '    </item>',
      '    <item>',
      '      <title>Unknown Beta Channel Item</title>',
      '      <sparkle:version>0.9.0.2</sparkle:version>',
      '      <sparkle:channel>beta</sparkle:channel>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.9.0-beta.2/ComputerHistory-0.9.0-beta.2-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="102" type="application/octet-stream" />`,
      '    </item>',
      '    <item>',
      '      <title>CDATA Spoofed Enclosure Attack</title>',
      '      <sparkle:version>0.8.8.10000</sparkle:version>',
      `      <description><![CDATA[<enclosure url="https://github.com/${repo}/releases/download/v0.8.8/fake.zip" sparkle:edSignature="${fakeSig}" /> </item>]]></description>`,
      `      <enclosure url="https://evil.example.com/malicious.zip" sparkle:edSignature="${fakeSig}" length="111" type="application/octet-stream" />`,
      '    </item>',
      '    <item>',
      '      <title>Version 0.8.1</title>',
      '      <sparkle:version>0.8.1.10000</sparkle:version>',
      '      <description><![CDATA[<p>Line 1</p>\n<p>Line 2 literal </item> and <sparkle:channel>canary</sparkle:channel> safely inside CDATA</p>]]></description>',
      `      <enclosure url='https://github.com/${repo}/releases/download/v0.8.1/ComputerHistory-0.8.1-macos-arm64.zip' sparkle:edSignature='${fakeSig}' length='100' type='application/octet-stream' />`,
      '    </item>',
      '    <item>',
      '      <title>Duplicate Current Version</title>',
      '      <sparkle:version>0.9.0.10000</sparkle:version>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.9.0/ComputerHistory-0.9.0-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="200" type="application/octet-stream" />`,
      '    </item>',
      '    <item>',
      '      <title>Version 0.8.0</title>',
      '      <sparkle:version>0.8.0.10000</sparkle:version>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.8.0/ComputerHistory-0.8.0-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="400" type="application/octet-stream" />`,
      '    </item>',
      '    <item>',
      '      <title>Version 0.7.0 (Should Be Pruned Past 3 Items)</title>',
      '      <sparkle:version>0.7.0.10000</sparkle:version>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.7.0/ComputerHistory-0.7.0-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="500" type="application/octet-stream" />`,
      '    </item>',
      '  </channel>',
      '</rss>',
    ].join('\n');

    // 1. Stable feed strictly excludes `<sparkle:channel>` tagged items, keeps max 3 items, and preserves CDATA mentions.
    const stableGen1 = mod.buildAppcastXml({
      repo,
      tag: 'v0.9.0',
      channel: 'stable',
      shortVersion: '0.9.0',
      buildVersion: '0.9.0.10000',
      minimumSystemVersion: '15.0',
      hardwareRequirements: 'arm64',
      archiveFilename: 'ComputerHistory-0.9.0-macos-arm64.zip',
      archiveLength: 987654,
      edSignature: fakeSig,
      pubDate: new Date('2026-12-26T07:00:00Z'),
      notesText: '## Highlights\n- Fixed <xml> & "quotes" with ]]> token\n- Added Sparkle 2 channels',
      previousAppcastXml: adversarialPreviousXml,
    });

    mod.validateXmlWellFormed(stableGen1);
    assert.match(stableGen1, /<sparkle:hardwareRequirements>arm64<\/sparkle:hardwareRequirements>/);
    const stableVersions = [...stableGen1.matchAll(/<sparkle:version>([^<]+)<\/sparkle:version>/g)].map((m) => m[1]);
    assert.deepEqual(stableVersions, ['0.9.0.10000', '0.8.1.10000', '0.8.0.10000']);
    assert.equal(stableGen1.includes('<sparkle:version>0.8.9.10000</sparkle:version>'), false, 'commented-out item must never be revived');
    assert.equal(stableGen1.includes('<sparkle:version>0.9.0.1</sparkle:version>'), false, 'canary item must never leak into stable feed');
    assert.equal(stableGen1.includes('<sparkle:version>0.9.0.2</sparkle:version>'), false, 'unknown channel item must never leak into stable feed');
    assert.equal(stableGen1.includes('<sparkle:version>0.8.8.10000</sparkle:version>'), false, 'spoofed item must be dropped');
    assert.equal(stableGen1.includes('<sparkle:version>0.7.0.10000</sparkle:version>'), false, '4th item must be pruned from stable feed');
    const stableUrls = parseEnclosureUrls(stableGen1);
    assert.equal(stableUrls.length, 3, 'stable feed must retain exactly 3 enclosure items');
    for (const parsedUrl of stableUrls) {
      assert.equal(parsedUrl.origin, 'https://github.com');
      assert.equal(parsedUrl.pathname.startsWith(`/${repo}/releases/download/`), true);
    }
    assert.match(stableGen1, /&lt;xml&gt; &amp; &quot;quotes&quot; with \]\]&gt; token/);

    // Verify consecutive generations preserve multi-line CDATA verbatim without indentation inflation.
    const stableGen2 = mod.buildAppcastXml({
      repo,
      tag: 'v0.9.1',
      channel: 'stable',
      shortVersion: '0.9.1',
      buildVersion: '0.9.1.10000',
      archiveFilename: 'ComputerHistory-0.9.1-macos-arm64.zip',
      archiveLength: 1000000,
      edSignature: fakeSig,
      pubDate: new Date('2026-12-27T07:00:00Z'),
      previousAppcastXml: stableGen1,
    });
    mod.validateXmlWellFormed(stableGen2);
    assert.equal(
      stableGen2.includes(
        '<p>Line 1</p>\n<p>Line 2 literal </item> and <sparkle:channel>canary</sparkle:channel> safely inside CDATA</p>',
      ),
      true,
      'multi-line CDATA body must stay verbatim without added indentation across merges',
    );

    // 2. Canary feed emits `<sparkle:channel>canary</sparkle:channel>`, defaults to 5 items, merges multiple feeds,
    // rejects unknown channels (beta), and preserves the latest default-channel (stable) item even after 6 canaries.
    let rollingCanaryXml = stableGen1;
    for (let n = 1; n <= 6; n += 1) {
      rollingCanaryXml = mod.buildAppcastXml({
        repo,
        tag: `v0.9.1-canary.${n}`,
        channel: 'canary',
        shortVersion: `0.9.1-canary.${n}`,
        buildVersion: `0.9.1.${n}`,
        archiveFilename: `ComputerHistory-0.9.1-canary.${n}-macos-arm64.zip`,
        archiveLength: 900000 + n,
        edSignature: fakeSig,
        pubDate: new Date(`2026-12-26T0${n}:00:00Z`),
        previousAppcastXml: [rollingCanaryXml, stableGen1, adversarialPreviousXml],
      });
    }
    mod.validateXmlWellFormed(rollingCanaryXml);
    const canaryUrls = parseEnclosureUrls(rollingCanaryXml);
    assert.equal(canaryUrls.length, 5, 'canary feed defaults to 5 items');
    assert.equal(rollingCanaryXml.includes('<sparkle:version>0.9.1.6</sparkle:version>'), true);
    assert.equal(rollingCanaryXml.includes('<sparkle:channel>canary</sparkle:channel>'), true);
    assert.equal(
      rollingCanaryXml.includes('<sparkle:version>0.9.0.10000</sparkle:version>'),
      true,
      'canary feed must retain latest stable item even after 6 consecutive canary builds',
    );
    assert.equal(rollingCanaryXml.includes('0.9.0.2'), false, 'beta channel item must be excluded from canary feed');

    // 3. syncCanaryAppcastXml prepends newly published stable v0.9.1 (0.9.1.10000) into existing rolling canary feed.
    const syncedCanaryXml = mod.syncCanaryAppcastXml({
      repo,
      newAppcastXml: stableGen2,
      previousAppcastXml: rollingCanaryXml,
    });
    mod.validateXmlWellFormed(syncedCanaryXml);
    const syncedVersions = [...syncedCanaryXml.matchAll(/<sparkle:version>([^<]+)<\/sparkle:version>/g)].map(
      (m) => m[1],
    );
    assert.equal(syncedVersions.length, 5);
    assert.equal(syncedVersions[0], '0.9.1.10000', 'newest stable release must be prepended first');
    assert.equal(syncedVersions[1], '0.9.1.6', 'newest prior canary item remains immediately below stable');
    assert.equal(new Set(syncedVersions).size, syncedVersions.length, 'versions must be deduplicated');
  },
);

test(
  'signAndVerifyArchive signs via real Sparkle sign_update (including wrapped keys) and negative crypto/notary checks fail closed',
  onlyMac,
  async (t) => {
    const mod = await loadReleaseModule();
    const baseTmp = await realpath(tmpdir());
    const workDir = await mkdtemp(join(baseTmp, 'ch-sign-update-test-'));
    t.after(() => rm(workDir, { recursive: true, force: true }));

    // Ensure Sparkle artifact is unpacked even when running this test standalone on a fresh clone.
    let signUpdateBin: string;
    try {
      signUpdateBin = await mod.resolveSparkleSignUpdateBinary();
    } catch {
      const resolveRes = spawnSync('swift', ['package', '--package-path', 'native/macos', 'resolve'], {
        cwd: ROOT,
        encoding: 'utf8',
      });
      assert.equal(resolveRes.status, 0, resolveRes.stderr || resolveRes.stdout);
      signUpdateBin = await mod.resolveSparkleSignUpdateBinary();
    }

    const sampleZip = join(workDir, 'sample-archive.zip');
    await writeFile(sampleZip, Buffer.from('synthetic-sparkle-release-archive-payload\n'));

    const pairA = makeEphemeralEd25519Pair();
    const pairB = makeEphemeralEd25519Pair();

    // Also test line-wrapped private key input (e.g. from 76-col wrapped secrets).
    const wrappedPrivateKey = `${pairA.privateSeedBase64.slice(0, 20)}\n${pairA.privateSeedBase64.slice(20)}`;
    const signed = await mod.signAndVerifyArchive({
      archivePath: sampleZip,
      publicEdKey: pairA.publicKeyBase64,
      edPrivateKey: wrappedPrivateKey,
      signUpdateBin,
    });
    assert.equal(Buffer.from(signed.edSignature, 'base64').length, 64);
    assert.equal(signed.archiveLength, (await readFile(sampleZip)).length);

    // Tampered payload and truncated signature fail verification.
    assert.equal(
      mod.verifyEd25519SignatureWithPublicKey(Buffer.from('tampered-bytes'), pairA.publicKeyBase64, signed.edSignature),
      false,
    );
    assert.throws(
      () => mod.verifyEd25519SignatureWithPublicKey(Buffer.from('x'), pairA.publicKeyBase64, 'AAAA'),
      /expected 64-byte Ed25519 signature/,
    );

    // Mismatched SUPublicEDKey MUST fail closed to prevent shipping an un-verifiable release!
    await assert.rejects(
      mod.signAndVerifyArchive({
        archivePath: sampleZip,
        publicEdKey: pairB.publicKeyBase64,
        edPrivateKey: pairA.privateSeedBase64,
        signUpdateBin,
      }),
      /sparkle-keypair-mismatch/,
    );

    // Negative notarization validation: missing secrets and non-PEM p8 fail closed before invoking xcrun.
    await assert.rejects(
      mod.notarizeAndStapleApp({ appPath: workDir, keyId: '', issuerId: 'iss', keyP8Base64: 'x' }),
      /missing-notary-secret/,
    );
    await assert.rejects(
      mod.notarizeAndStapleApp({
        appPath: workDir,
        keyId: 'KEYID123',
        issuerId: '00000000-0000-0000-0000-000000000000',
        keyP8Base64: Buffer.from('not-a-pem-key').toString('base64'),
      }),
      /invalid-notary-p8-key/,
    );
  },
);

test(
  'release-macos-app CLI dry-run emits single parseable JSON stdout, verifies 4-part stable/canary metadata, and supports --sync-canary-appcast',
  onlyMac,
  async (t) => {
    const mod = await loadReleaseModule();
    const baseTmp = await realpath(tmpdir());
    const workDir = await mkdtemp(join(baseTmp, 'ch-release-dryrun-'));
    t.after(() => rm(workDir, { recursive: true, force: true }));

    const pkgJson = JSON.parse(await readFile(join(ROOT, 'package.json'), 'utf8')) as { version: string };
    const outDir = join(workDir, 'out');
    const pair = makeEphemeralEd25519Pair();

    // Fast-fail guards before Swift build: missing private key, empty public key, ad-hoc without --skip-notarize.
    await assert.rejects(
      mod.releaseMacosApp(
        ['--tag', `v${pkgJson.version}`, '--out-dir', outDir, '--sign', 'ad-hoc', '--skip-notarize'],
        {},
      ),
      /missing-sparkle-ed-private-key/,
    );
    await assert.rejects(
      mod.releaseMacosApp(
        [
          '--tag',
          `v${pkgJson.version}`,
          '--out-dir',
          outDir,
          '--sign',
          'ad-hoc',
          '--skip-notarize',
          '--sparkle-public-ed-key',
          '',
        ],
        { SPARKLE_ED_PRIVATE_KEY: pair.privateSeedBase64 },
      ),
      /missing-public-ed-key/,
    );
    await assert.rejects(
      mod.releaseMacosApp(['--tag', `v${pkgJson.version}`, '--out-dir', outDir, '--sign', 'ad-hoc'], {
        SPARKLE_ED_PRIVATE_KEY: pair.privateSeedBase64,
        APPLE_NOTARY_API_KEY_ID: 'K',
        APPLE_NOTARY_API_ISSUER_ID: 'I',
        APPLE_NOTARY_API_KEY_P8_BASE64: 'P',
      }),
      /developer-id-certificate-required/,
    );

    // Invoke via actual subprocess with `--print-result-json` and custom `--repo` to verify
    // stdout contains strictly ONE parseable JSON object and Info.plist SUFeedURL/CHCanaryFeedURL/CHDefaultUpdateChannel match.
    const customRepo = 'acme-org/computer-history-fork';
    const cliRes = spawnSync(
      process.execPath,
      [
        join(ROOT, 'scripts/release-macos-app.mjs'),
        '--tag',
        `v${pkgJson.version}`,
        '--channel',
        'stable',
        '--repo',
        customRepo,
        '--out-dir',
        outDir,
        '--sign',
        'ad-hoc',
        '--skip-notarize',
        '--sparkle-public-ed-key',
        pair.publicKeyBase64,
        '--print-result-json',
      ],
      {
        cwd: ROOT,
        encoding: 'utf8',
        maxBuffer: 16 * 1024 * 1024,
        env: {
          ...process.env,
          SPARKLE_ED_PRIVATE_KEY: pair.privateSeedBase64,
        },
      },
    );
    assert.equal(cliRes.status, 0, cliRes.stderr || cliRes.stdout);

    const summary = JSON.parse(cliRes.stdout.trim()) as {
      ok: boolean;
      repo: string;
      channel: 'stable' | 'canary';
      shortVersion: string;
      buildVersion: string;
      archiveFilename: string;
      archivePath: string;
      appcastPath: string;
      checksumsPath: string;
      notarization: { skipped: boolean };
    };
    assert.equal(summary.ok, true);
    assert.equal(summary.repo, customRepo);
    assert.equal(summary.channel, 'stable');
    assert.equal(summary.notarization.skipped, true);
    assert.equal(summary.shortVersion, pkgJson.version);
    assert.equal(summary.buildVersion, `${pkgJson.version}.10000`);

    const appcastXml = await readFile(summary.appcastPath, 'utf8');
    mod.validateXmlWellFormed(appcastXml);
    assert.equal(appcastXml.includes('<sparkle:channel>'), false, 'stable appcast must omit <sparkle:channel>');
    const urls = parseEnclosureUrls(appcastXml);
    assert.equal(urls.length, 1);
    assert.equal(urls[0]!.origin, 'https://github.com');
    assert.equal(
      urls[0]!.pathname,
      `/${customRepo}/releases/download/v${pkgJson.version}/${summary.archiveFilename}`,
    );
    const sigMatch = /sparkle:edSignature="([^"]+)"/.exec(appcastXml);
    assert.ok(sigMatch?.[1], 'appcast.xml enclosure must carry sparkle:edSignature');
    assert.equal(
      mod.verifyEd25519SignatureWithPublicKey(await readFile(summary.archivePath), pair.publicKeyBase64, sigMatch[1]),
      true,
    );

    // Extract the produced zip to verify ad-hoc app is rejected by `verifyDeveloperIdSignedApp`
    // and that Info.plist carries SUFeedURL, CHCanaryFeedURL, CHDefaultUpdateChannel, and 4-part CFBundleVersion.
    const extractDir = join(workDir, 'extracted');
    const unzipRes = spawnSync('/usr/bin/ditto', ['-x', '-k', summary.archivePath, extractDir], {
      encoding: 'utf8',
    });
    assert.equal(unzipRes.status, 0, unzipRes.stderr);
    const extractedApp = join(extractDir, 'ComputerHistoryHost.app');
    assert.throws(() => mod.verifyDeveloperIdSignedApp(extractedApp), /developer-id-certificate-required/);
    const plistRes = spawnSync('/usr/bin/plutil', ['-convert', 'json', '-o', '-', join(extractedApp, 'Contents/Info.plist')], {
      encoding: 'utf8',
    });
    assert.equal(plistRes.status, 0, plistRes.stderr);
    const extractedPlist = JSON.parse(plistRes.stdout) as Record<string, unknown>;
    assert.equal(
      extractedPlist.SUFeedURL,
      `https://github.com/${customRepo}/releases/latest/download/appcast.xml`,
    );
    assert.equal(
      extractedPlist.CHCanaryFeedURL,
      `https://github.com/${customRepo}/releases/download/canary/appcast.xml`,
    );
    assert.equal(extractedPlist.CHDefaultUpdateChannel, 'stable');
    assert.equal(extractedPlist.CFBundleVersion, `${pkgJson.version}.10000`);

    const sums = await readFile(summary.checksumsPath, 'utf8');
    assert.equal(sums.includes(summary.archiveFilename), true);
    assert.equal(sums.includes('appcast.xml'), true);

    // Verify `--sync-canary-appcast` CLI end-to-end merges the newly generated stable appcast into a prior canary feed.
    const priorCanaryPath = join(workDir, 'prior-canary-appcast.xml');
    const syncedCanaryPath = join(workDir, 'synced-canary-appcast.xml');
    const priorCanaryXml = mod.buildAppcastXml({
      repo: customRepo,
      tag: `v${pkgJson.version}-canary.1`,
      channel: 'canary',
      shortVersion: `${pkgJson.version}-canary.1`,
      buildVersion: `${pkgJson.version}.1`,
      archiveFilename: `ComputerHistory-${pkgJson.version}-canary.1-macos-arm64.zip`,
      archiveLength: 12345,
      edSignature: Buffer.alloc(64, 0xbb).toString('base64'),
      pubDate: new Date('2026-12-25T00:00:00Z'),
    });
    await writeFile(priorCanaryPath, priorCanaryXml, 'utf8');

    const syncRes = spawnSync(
      process.execPath,
      [
        join(ROOT, 'scripts/release-macos-app.mjs'),
        '--sync-canary-appcast',
        '--new-appcast',
        summary.appcastPath,
        '--previous-appcast',
        priorCanaryPath,
        '--repo',
        customRepo,
        '--out-file',
        syncedCanaryPath,
        '--print-result-json',
      ],
      { cwd: ROOT, encoding: 'utf8' },
    );
    assert.equal(syncRes.status, 0, syncRes.stderr || syncRes.stdout);
    const syncSummary = JSON.parse(syncRes.stdout.trim()) as { ok: boolean; mode: string; outFilePath: string };
    assert.equal(syncSummary.ok, true);
    assert.equal(syncSummary.mode, 'sync-canary-appcast');
    const syncedXml = await readFile(syncedCanaryPath, 'utf8');
    mod.validateXmlWellFormed(syncedXml);
    const syncedVersions = [...syncedXml.matchAll(/<sparkle:version>([^<]+)<\/sparkle:version>/g)].map((m) => m[1]);
    assert.deepEqual(syncedVersions, [`${pkgJson.version}.10000`, `${pkgJson.version}.1`]);
  },
);
