import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { generateKeyPairSync } from 'node:crypto';
import { mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

interface ReleaseMacosModule {
  DEFAULT_GITHUB_REPO: string;
  validateReleaseRepo(repo: string): string;
  validateReleaseTag(
    tag: string,
    pkgVersion: string,
    opts?: { allowVersionMismatch?: boolean },
  ): { tag: string; tagVersion: string };
  parseReleaseCliArgs(
    argv: string[],
    env?: NodeJS.ProcessEnv,
  ): {
    tag: string;
    repo: string;
    outDir: string;
    sign: string;
    buildVersion: string | null;
    sparkleFeedUrl: string;
    sparklePublicEdKey: string;
    previousAppcastPath: string | null;
    notesFilePath: string | null;
    skipNotarize: boolean;
    allowVersionMismatch: boolean;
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
    previousXml: string,
    opts: { repo: string; currentBuildVersion: string; maxPreviousItems?: number },
  ): string[];
  renderReleaseNotesHtml(notesText: string): string;
  buildAppcastXml(opts: {
    repo: string;
    tag: string;
    shortVersion: string;
    buildVersion: string;
    minimumSystemVersion?: string;
    hardwareRequirements?: string;
    archiveFilename: string;
    archiveLength: number;
    edSignature: string;
    pubDate?: Date;
    notesText?: string;
    previousAppcastXml?: string;
    maxItems?: number;
  }): string;
  validateXmlWellFormed(xmlContent: string): void;
  releaseMacosApp(
    argv: string[],
    env?: NodeJS.ProcessEnv,
  ): Promise<{
    ok: boolean;
    tag: string;
    shortVersion: string;
    buildVersion: string;
    archiveFilename: string;
    archivePath: string;
    appcastPath: string;
    checksumsPath: string;
    notarization: { skipped: boolean };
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

test('release CLI and tag validators enforce SemVer parity, derive SUFeedURL from --repo, and validate inputs', async () => {
  const mod = await loadReleaseModule();

  assert.deepEqual(mod.validateReleaseTag('v0.2.0', '0.2.0'), { tag: 'v0.2.0', tagVersion: '0.2.0' });
  assert.throws(() => mod.validateReleaseTag('0.2.0', '0.2.0'), /invalid-release-tag/);
  assert.throws(() => mod.validateReleaseTag('v0.2.0-beta.1', '0.2.0'), /invalid-release-tag/);
  assert.throws(() => mod.validateReleaseTag('v0.3.0', '0.2.0'), /release-tag-version-mismatch/);
  assert.deepEqual(
    mod.validateReleaseTag('v0.3.0', '0.2.0', { allowVersionMismatch: true }),
    { tag: 'v0.3.0', tagVersion: '0.3.0' },
  );

  assert.equal(mod.validateReleaseRepo('mark9804/computer-history-mcp'), 'mark9804/computer-history-mcp');
  assert.throws(() => mod.validateReleaseRepo('bad repo/name'), /invalid-release-repo/);
  assert.throws(() => mod.validateReleaseRepo('only-owner'), /invalid-release-repo/);

  // Custom `--repo` derives matching SUFeedURL automatically unless overridden.
  const parsedFork = mod.parseReleaseCliArgs(
    ['--', '--tag', 'v0.2.0', '--repo', 'acme-org/custom-fork', '--out-dir', '/tmp/ch-rel-out', '--skip-notarize'],
    {},
  );
  assert.equal(parsedFork.tag, 'v0.2.0');
  assert.equal(parsedFork.repo, 'acme-org/custom-fork');
  assert.equal(
    parsedFork.sparkleFeedUrl,
    'https://github.com/acme-org/custom-fork/releases/latest/download/appcast.xml',
  );
  assert.equal(parsedFork.skipNotarize, true);
  assert.equal(parsedFork.allowVersionMismatch, false);

  assert.throws(() => mod.parseReleaseCliArgs(['--out-dir', '/tmp/x'], {}), /missing required option: --tag/);
  assert.throws(() => mod.parseReleaseCliArgs(['--tag', 'v0.2.0'], {}), /missing required option: --out-dir/);
  assert.throws(() => mod.parseReleaseCliArgs(['--tag', '   ', '--out-dir', '/tmp/x'], {}), /missing value for --tag/);
  assert.throws(() => mod.parseReleaseCliArgs(['--tag', 'v0.2.0', '--out-dir', '/tmp/x', '--bogus'], {}), /unknown option/);
});

test(
  'buildAppcastXml and extractPreviousAppcastItems resist XML comments, CDATA spoofing, indentation drift, and malformed inputs',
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
          tag: 'v0.3.0',
          shortVersion: '0.3.0',
          buildVersion: '0.3.0',
          archiveFilename: 'ComputerHistory-0.3.0-macos-arm64.zip',
          archiveLength: 100,
          edSignature: fakeSig,
          pubDate: new Date('not-a-date'),
        }),
      /invalid-pub-date/,
    );
    assert.throws(
      () => mod.extractPreviousAppcastItems('<rss><unclosed></rss>', { repo, currentBuildVersion: '0.3.0' }),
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
      '      <sparkle:version>0.2.9</sparkle:version>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.2.9/ComputerHistory-0.2.9-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="99" type="application/octet-stream" />`,
      '    </item>',
      '    -->',
      '    <item>',
      '      <title>CDATA Spoofed Enclosure Attack</title>',
      '      <sparkle:version>0.2.8</sparkle:version>',
      `      <description><![CDATA[<enclosure url="https://github.com/${repo}/releases/download/v0.2.8/fake.zip" sparkle:edSignature="${fakeSig}" /> </item>]]></description>`,
      `      <enclosure url="https://evil.example.com/malicious.zip" sparkle:edSignature="${fakeSig}" length="111" type="application/octet-stream" />`,
      '    </item>',
      '    <item>',
      '      <title>Version 0.2.1</title>',
      '      <sparkle:version>0.2.1</sparkle:version>',
      '      <description><![CDATA[<p>Line 1</p>\n<p>Line 2 literal </item> safely inside CDATA</p>]]></description>',
      `      <enclosure url='https://github.com/${repo}/releases/download/v0.2.1/ComputerHistory-0.2.1-macos-arm64.zip' sparkle:edSignature='${fakeSig}' length='100' type='application/octet-stream' />`,
      '    </item>',
      '    <item>',
      '      <title>Duplicate Current Version</title>',
      '      <sparkle:version>0.3.0</sparkle:version>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.3.0/ComputerHistory-0.3.0-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="200" type="application/octet-stream" />`,
      '    </item>',
      '    <item>',
      '      <title>Version 0.2.0</title>',
      '      <sparkle:version>0.2.0</sparkle:version>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.2.0/ComputerHistory-0.2.0-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="400" type="application/octet-stream" />`,
      '    </item>',
      '    <item>',
      '      <title>Version 0.1.0 (Should Be Pruned Past 3 Items)</title>',
      '      <sparkle:version>0.1.0</sparkle:version>',
      `      <enclosure url="https://github.com/${repo}/releases/download/v0.1.0/ComputerHistory-0.1.0-macos-arm64.zip" sparkle:edSignature="${fakeSig}" length="500" type="application/octet-stream" />`,
      '    </item>',
      '  </channel>',
      '</rss>',
    ].join('\n');

    const gen1Xml = mod.buildAppcastXml({
      repo,
      tag: 'v0.3.0',
      shortVersion: '0.3.0',
      buildVersion: '0.3.0',
      minimumSystemVersion: '15.0',
      hardwareRequirements: 'arm64',
      archiveFilename: 'ComputerHistory-0.3.0-macos-arm64.zip',
      archiveLength: 987654,
      edSignature: fakeSig,
      pubDate: new Date('2026-12-26T07:00:00Z'),
      notesText: '## Highlights\n- Fixed <xml> & "quotes" with ]]> token\n- Added Sparkle 2',
      previousAppcastXml: adversarialPreviousXml,
      maxItems: 3,
    });

    mod.validateXmlWellFormed(gen1Xml);
    assert.match(gen1Xml, /<sparkle:hardwareRequirements>arm64<\/sparkle:hardwareRequirements>/);
    assert.equal(gen1Xml.includes('0.2.9'), false, 'commented-out item must never be revived');
    assert.equal(gen1Xml.includes('0.2.8'), false, 'spoofed item must be dropped');
    assert.equal(gen1Xml.includes('malicious.zip'), false, 'CDATA-spoofed malicious enclosure must be rejected');
    const enclosureUrls = [...gen1Xml.matchAll(/<enclosure\b[^>]*\burl=(?:"([^"]+)"|'([^']+)')/g)].map(
      (m) => m[1] ?? m[2] ?? '',
    );
    assert.equal(enclosureUrls.length, 3, 'must retain exactly 3 enclosure items');
    for (const rawUrl of enclosureUrls) {
      const parsedUrl = new URL(rawUrl);
      assert.equal(parsedUrl.origin, 'https://github.com');
      assert.equal(parsedUrl.pathname.startsWith(`/${repo}/releases/download/`), true);
    }
    assert.equal(gen1Xml.includes('<sparkle:version>0.1.0</sparkle:version>'), false, '4th item must be pruned');
    assert.match(gen1Xml, /&lt;xml&gt; &amp; &quot;quotes&quot; with \]\]&gt; token/);

    // Verify 3 consecutive generations preserve multi-line CDATA verbatim without indentation inflation!
    const gen2Xml = mod.buildAppcastXml({
      repo,
      tag: 'v0.3.1',
      shortVersion: '0.3.1',
      buildVersion: '0.3.1',
      archiveFilename: 'ComputerHistory-0.3.1-macos-arm64.zip',
      archiveLength: 1000000,
      edSignature: fakeSig,
      pubDate: new Date('2026-12-27T07:00:00Z'),
      previousAppcastXml: gen1Xml,
      maxItems: 3,
    });
    mod.validateXmlWellFormed(gen2Xml);
    assert.equal(
      gen2Xml.includes('<p>Line 1</p>\n<p>Line 2 literal </item> safely inside CDATA</p>'),
      true,
      'multi-line CDATA body must stay verbatim without added indentation across merges',
    );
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
  'release-macos-app CLI dry-run emits single parseable JSON stdout, enforces fast-fail guards, and verifies archive + appcast',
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
    // stdout contains strictly ONE parseable JSON object and Info.plist SUFeedURL matches `--repo`.
    const customRepo = 'acme-org/computer-history-fork';
    const cliRes = spawnSync(
      process.execPath,
      [
        join(ROOT, 'scripts/release-macos-app.mjs'),
        '--tag',
        `v${pkgJson.version}`,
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
    assert.equal(summary.notarization.skipped, true);
    assert.equal(summary.shortVersion, pkgJson.version);
    assert.equal(summary.buildVersion, pkgJson.version);

    const appcastXml = await readFile(summary.appcastPath, 'utf8');
    mod.validateXmlWellFormed(appcastXml);
    assert.match(
      appcastXml,
      new RegExp(
        `https://github\\.com/${customRepo.replaceAll('/', '\\/')}/releases/download/v${pkgJson.version.replaceAll('.', '\\.')}/${summary.archiveFilename.replaceAll('.', '\\.')}`,
      ),
    );
    const sigMatch = /sparkle:edSignature="([^"]+)"/.exec(appcastXml);
    assert.ok(sigMatch?.[1], 'appcast.xml enclosure must carry sparkle:edSignature');
    assert.equal(
      mod.verifyEd25519SignatureWithPublicKey(await readFile(summary.archivePath), pair.publicKeyBase64, sigMatch[1]),
      true,
    );

    // Extract the produced zip to verify ad-hoc app is rejected by `verifyDeveloperIdSignedApp`
    // and that Info.plist SUFeedURL matches `customRepo`.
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

    const sums = await readFile(summary.checksumsPath, 'utf8');
    assert.equal(sums.includes(summary.archiveFilename), true);
    assert.equal(sums.includes('appcast.xml'), true);
  },
);
