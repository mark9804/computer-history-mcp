import { spawnSync } from 'node:child_process';
import { createHash, createPublicKey, verify as cryptoVerify } from 'node:crypto';
import { chmod, lstat, mkdir, mkdtemp, readdir, readFile, realpath, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  buildMacosApp,
  DEFAULT_SPARKLE_PUBLIC_ED_KEY,
  validateSparkleFeedUrl,
  validateSparklePublicEdKey,
} from './build-macos-app.mjs';

const ROOT = dirname(dirname(fileURLToPath(import.meta.url)));
const APP_NAME = 'ComputerHistoryHost.app';

export const DEFAULT_GITHUB_REPO = 'mark9804/computer-history-mcp';
export const DEFAULT_MAX_APPCAST_ITEMS = 3;

// RFC 8410 DER SubjectPublicKeyInfo prefix for a 32-byte raw Ed25519 public key.
const ED25519_SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');

function xmlEscape(value) {
  return String(value)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
}

function escapeCdata(value) {
  return String(value).replaceAll(']]>', ']]]]><![CDATA[>');
}

function sleepMs(ms) {
  return new Promise((resolveDone) => setTimeout(resolveDone, ms));
}

export function validateReleaseRepo(rawRepo) {
  const trimmed = String(rawRepo || '').trim();
  if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(trimmed)) {
    throw new Error(`invalid-release-repo: expected owner/name (got ${trimmed || '<empty>'})`);
  }
  return trimmed;
}

export function validateReleaseTag(rawTag, pkgVersion, { allowVersionMismatch = false } = {}) {
  const trimmed = String(rawTag || '').trim();
  const match = /^v(\d+\.\d+\.\d+)$/.exec(trimmed);
  if (!match) {
    throw new Error(`invalid-release-tag: expected vX.Y.Z semantic tag (got ${trimmed || '<empty>'})`);
  }
  const tagVersion = match[1];
  const expectedTag = `v${String(pkgVersion || '').trim()}`;
  if (!allowVersionMismatch && trimmed !== expectedTag) {
    throw new Error(
      `release-tag-version-mismatch: tag ${trimmed} does not match package.json version ${pkgVersion} (expected ${expectedTag})`,
    );
  }
  return { tag: trimmed, tagVersion };
}

export function parseReleaseCliArgs(argv, env = process.env) {
  let tag = null;
  let repo = env.GITHUB_REPOSITORY?.trim() || DEFAULT_GITHUB_REPO;
  let outDir = null;
  let sign = env.COMPUTER_HISTORY_CODESIGN_IDENTITY?.trim() || 'auto';
  let buildVersion = env.COMPUTER_HISTORY_BUILD_VERSION?.trim() || null;
  let explicitSparkleFeedUrl = env.COMPUTER_HISTORY_SPARKLE_FEED_URL?.trim() || null;
  let sparklePublicEdKey =
    env.COMPUTER_HISTORY_SPARKLE_PUBLIC_ED_KEY !== undefined
      ? env.COMPUTER_HISTORY_SPARKLE_PUBLIC_ED_KEY.trim()
      : DEFAULT_SPARKLE_PUBLIC_ED_KEY;
  let previousAppcastPath = null;
  let notesFilePath = null;
  let skipNotarize = false;
  let allowVersionMismatch = false;
  let printResultJson = false;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--') {
      continue;
    } else if (arg === '--tag') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --tag');
      tag = val.trim();
    } else if (arg === '--repo') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --repo');
      repo = val.trim();
    } else if (arg === '--out-dir') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --out-dir');
      outDir = resolve(val.trim());
    } else if (arg === '--sign') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --sign');
      sign = val.trim();
    } else if (arg === '--build-version') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --build-version');
      buildVersion = val.trim();
    } else if (arg === '--sparkle-feed-url') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --sparkle-feed-url');
      explicitSparkleFeedUrl = val.trim();
    } else if (arg === '--sparkle-public-ed-key') {
      const val = argv[++i];
      if (val === undefined || val.startsWith('--')) throw new Error('missing value for --sparkle-public-ed-key');
      sparklePublicEdKey = val.trim();
    } else if (arg === '--previous-appcast') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --previous-appcast');
      previousAppcastPath = resolve(val.trim());
    } else if (arg === '--notes-file') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --notes-file');
      notesFilePath = resolve(val.trim());
    } else if (arg === '--skip-notarize') {
      skipNotarize = true;
    } else if (arg === '--allow-version-mismatch') {
      allowVersionMismatch = true;
    } else if (arg === '--print-result-json') {
      printResultJson = true;
    } else if (arg === '--help' || arg === '-h') {
      console.log(
        [
          'Usage: node scripts/release-macos-app.mjs --tag vX.Y.Z --out-dir <dir> [options]',
          '  --tag <vX.Y.Z>                    Release git tag (must match package.json version by default)',
          '  --repo <owner/name>               GitHub repository (default: GITHUB_REPOSITORY or mark9804/computer-history-mcp)',
          '  --out-dir <dir>                   Output directory for .zip, appcast.xml, and SHA256SUMS.txt',
          '  --sign <auto|identity>            Developer ID Application signing identity (default: auto)',
          '  --build-version <version>         Override CFBundleVersion (default: package.json version)',
          '  --sparkle-feed-url <https-url>    Override SUFeedURL (defaults to https://github.com/<repo>/releases/latest/download/appcast.xml)',
          '  --sparkle-public-ed-key <base64>  Override SUPublicEDKey (default: baked release key)',
          '  --previous-appcast <path>         Optional prior appcast.xml to preserve up to 2 previous items',
          '  --notes-file <path>               Optional plain-text / Markdown release notes file',
          '  --skip-notarize                   Skip Apple notarization & stapling (local/CI dry-run tests only)',
          '  --allow-version-mismatch          Allow --tag to differ from package.json version (dry-run only)',
          '  --print-result-json               Print machine-readable release summary JSON',
        ].join('\n'),
      );
      process.exit(0);
    } else {
      throw new Error(`unknown option: ${arg}`);
    }
  }

  if (!tag) {
    throw new Error('missing required option: --tag <vX.Y.Z>');
  }
  if (!outDir) {
    throw new Error('missing required option: --out-dir <dir>');
  }

  const validatedRepo = validateReleaseRepo(repo);
  const derivedFeedUrl = `https://github.com/${validatedRepo}/releases/latest/download/appcast.xml`;

  return {
    tag,
    repo: validatedRepo,
    outDir,
    sign,
    buildVersion,
    sparkleFeedUrl: validateSparkleFeedUrl(explicitSparkleFeedUrl || derivedFeedUrl),
    sparklePublicEdKey: validateSparklePublicEdKey(sparklePublicEdKey),
    previousAppcastPath,
    notesFilePath,
    skipNotarize,
    allowVersionMismatch,
    printResultJson,
  };
}

function runCommand(file, args, options = {}) {
  const res = spawnSync(file, args, {
    cwd: options.cwd ?? ROOT,
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
    ...(options.input !== undefined ? { input: options.input } : {}),
    ...(options.env ? { env: options.env } : {}),
  });
  if (res.error) {
    throw new Error(`command-failed: ${file} (${res.error.message})`);
  }
  if (res.status !== 0) {
    const detail = (res.stderr || res.stdout || '').trim();
    throw new Error(`command-failed: ${file} ${args.join(' ')} (exit ${res.status})${detail ? `: ${detail}` : ''}`);
  }
  return res.stdout ?? '';
}

function sha256Hex(buffer) {
  return createHash('sha256').update(buffer).digest('hex');
}

export function verifyEd25519SignatureWithPublicKey(archiveBytes, publicEdKeyBase64, edSignatureBase64) {
  const cleanPub = validateSparklePublicEdKey(publicEdKeyBase64);
  if (!cleanPub) {
    throw new Error('sparkle-missing-public-ed-key: Info.plist SUPublicEDKey is empty');
  }
  const cleanSig = String(edSignatureBase64 || '').trim();
  if (!/^[A-Za-z0-9+/]+=*$/.test(cleanSig)) {
    throw new Error('invalid-sparkle-ed-signature: signature is not valid Base64');
  }
  const sigBytes = Buffer.from(cleanSig, 'base64');
  if (sigBytes.length !== 64 || sigBytes.toString('base64') !== cleanSig) {
    throw new Error(`invalid-sparkle-ed-signature: expected 64-byte Ed25519 signature (got ${sigBytes.length} bytes)`);
  }
  const rawPubKey = Buffer.from(cleanPub, 'base64');
  const spkiDer = Buffer.concat([ED25519_SPKI_PREFIX, rawPubKey]);
  const keyObject = createPublicKey({ key: spkiDer, format: 'der', type: 'spki' });
  return cryptoVerify(null, archiveBytes, keyObject, sigBytes);
}

async function resolveSwiftBuildRoot(macosPackageDir, swiftBinDir) {
  if (swiftBinDir) {
    let cursor = resolve(swiftBinDir);
    for (let depth = 0; depth < 6; depth++) {
      const st = await lstat(join(cursor, 'workspace-state.json')).catch(() => null);
      if (st && st.isFile() && !st.isSymbolicLink()) {
        return cursor;
      }
      const parent = dirname(cursor);
      if (parent === cursor) break;
      cursor = parent;
    }
  }
  const envBuildPath = process.env.SWIFT_BUILD_PATH?.trim();
  if (envBuildPath) {
    return resolve(envBuildPath);
  }
  return join(macosPackageDir, '.build');
}

export async function resolveSparkleSignUpdateBinary(
  macosPackageDir = join(ROOT, 'native', 'macos'),
  swiftBinDir = null,
) {
  const buildRoot = await resolveSwiftBuildRoot(macosPackageDir, swiftBinDir);

  try {
    const stateRaw = await readFile(join(buildRoot, 'workspace-state.json'), 'utf8');
    const state = JSON.parse(stateRaw);
    const artifacts = state?.object?.artifacts;
    if (Array.isArray(artifacts)) {
      const sparkleArtifact = artifacts.find(
        (entry) => entry && entry.targetName === 'Sparkle' && typeof entry.path === 'string',
      );
      if (sparkleArtifact) {
        const candidate = join(dirname(sparkleArtifact.path), 'bin', 'sign_update');
        const st = await lstat(candidate).catch(() => null);
        if (st && st.isFile() && !st.isSymbolicLink() && (st.mode & 0o111) !== 0) {
          return candidate;
        }
      }
    }
  } catch (error) {
    if (error.code !== 'ENOENT') {
      throw error;
    }
  }

  const artifactsRoot = join(buildRoot, 'artifacts');
  const matches = [];
  let entries = [];
  try {
    entries = await readdir(artifactsRoot, { withFileTypes: true });
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }
  for (const entry of entries) {
    if (!entry.isDirectory() || entry.isSymbolicLink() || entry.name === 'extract') continue;
    const candidate = join(artifactsRoot, entry.name, 'Sparkle', 'bin', 'sign_update');
    const st = await lstat(candidate).catch(() => null);
    if (st && st.isFile() && !st.isSymbolicLink() && (st.mode & 0o111) !== 0) {
      matches.push(candidate);
    }
  }
  if (matches.length !== 1) {
    throw new Error(`expected exactly 1 Sparkle sign_update tool under ${artifactsRoot}, found ${matches.length}`);
  }
  return matches[0];
}

export async function signAndVerifyArchive({
  archivePath,
  publicEdKey,
  edPrivateKey,
  signUpdateBin,
  swiftBinDir,
}) {
  // Strip embedded whitespace/newlines so 76-column wrapped legacy 96-byte or 32-byte keys both work.
  const cleanPrivateKey = String(edPrivateKey || '').replace(/\s+/g, '');
  if (!cleanPrivateKey) {
    throw new Error('missing-sparkle-ed-private-key: SPARKLE_ED_PRIVATE_KEY environment variable is required');
  }
  const toolPath = signUpdateBin || (await resolveSparkleSignUpdateBinary(join(ROOT, 'native', 'macos'), swiftBinDir));

  // Pass private Ed25519 key strictly over stdin (`--ed-key-file -`) so it never touches disk or argv.
  const signedStdout = runCommand(toolPath, ['-p', '--ed-key-file', '-', archivePath], {
    input: `${cleanPrivateKey}\n`,
  });
  const edSignature = signedStdout.trim();
  if (!edSignature) {
    throw new Error('sparkle-sign-update-empty-signature');
  }

  // Verification 1: Sparkle's own sign_update --verify against the private key.
  runCommand(toolPath, ['--verify', '--ed-key-file', '-', archivePath, edSignature], {
    input: `${cleanPrivateKey}\n`,
  });

  // Verification 2: Node crypto Ed25519 verification against the exact SUPublicEDKey baked into Info.plist.
  const archiveBytes = await readFile(archivePath);
  const matched = verifyEd25519SignatureWithPublicKey(archiveBytes, publicEdKey, edSignature);
  if (!matched) {
    throw new Error(
      'sparkle-keypair-mismatch: SPARKLE_ED_PRIVATE_KEY does not match Info.plist SUPublicEDKey',
    );
  }

  return {
    edSignature,
    archiveLength: archiveBytes.length,
    archiveSha256: sha256Hex(archiveBytes),
  };
}

export function verifyDeveloperIdSignedApp(appPath) {
  runCommand('/usr/bin/codesign', ['--verify', '--deep', '--strict', '--verbose=2', appPath]);
  const inspectRes = spawnSync('/usr/bin/codesign', ['-dvv', appPath], {
    cwd: ROOT,
    encoding: 'utf8',
    maxBuffer: 4 * 1024 * 1024,
  });
  if (inspectRes.error) {
    throw new Error(`codesign-inspect-failed: ${inspectRes.error.message}`);
  }
  if (inspectRes.status !== 0) {
    throw new Error(`codesign-inspect-failed: ${inspectRes.stderr || inspectRes.stdout}`);
  }
  const details = `${inspectRes.stdout || ''}\n${inspectRes.stderr || ''}`;
  if (!/^Authority=Developer ID Application:/m.test(details)) {
    throw new Error(
      `developer-id-certificate-required: ${appPath} must be signed with a Developer ID Application certificate before notarization`,
    );
  }
  const teamMatch = /^TeamIdentifier=([^\r\n]+)$/m.exec(details);
  if (!teamMatch || !teamMatch[1].trim() || teamMatch[1].trim() === 'not set') {
    throw new Error(`developer-id-missing-team-id: ${appPath}`);
  }
  if (!/^CodeDirectory\b.*\bflags=.*\(runtime\)/m.test(details)) {
    throw new Error(`developer-id-missing-hardened-runtime: ${appPath}`);
  }
  if (!/^Timestamp=/m.test(details)) {
    throw new Error(`developer-id-missing-timestamp: ${appPath}`);
  }
  return { teamIdentifier: teamMatch[1].trim() };
}

async function runWithBoundedRetry(label, fn, { maxAttempts = 5, delayMs = 15_000, sleep = sleepMs } = {}) {
  let lastError = null;
  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    try {
      return await fn(attempt);
    } catch (error) {
      lastError = error;
      if (attempt < maxAttempts) {
        process.stderr.write(
          `${label} attempt ${attempt}/${maxAttempts} failed (${error instanceof Error ? error.message : String(error)}); retrying in ${Math.round(delayMs / 1000)}s...\n`,
        );
        await sleep(delayMs);
      }
    }
  }
  throw lastError;
}

export async function notarizeAndStapleApp({ appPath, keyId, issuerId, keyP8Base64 }) {
  const cleanKeyId = String(keyId || '').trim();
  const cleanIssuerId = String(issuerId || '').trim();
  const cleanP8Base64 = String(keyP8Base64 || '').replace(/\s+/g, '');
  if (!cleanKeyId) throw new Error('missing-notary-secret: APPLE_NOTARY_API_KEY_ID is required');
  if (!cleanIssuerId) throw new Error('missing-notary-secret: APPLE_NOTARY_API_ISSUER_ID is required');
  if (!cleanP8Base64) throw new Error('missing-notary-secret: APPLE_NOTARY_API_KEY_P8_BASE64 is required');

  const p8Bytes = Buffer.from(cleanP8Base64, 'base64');
  if (p8Bytes.length === 0 || !p8Bytes.toString('utf8').includes('BEGIN PRIVATE KEY')) {
    throw new Error('invalid-notary-p8-key: APPLE_NOTARY_API_KEY_P8_BASE64 does not decode to a PEM private key');
  }

  const realTmp = await realpath(tmpdir());
  const scratchDir = await mkdtemp(join(realTmp, 'ch-notary-'));
  await chmod(scratchDir, 0o700);
  // Fixed filename avoids interpolating keyId into filesystem paths.
  const p8Path = join(scratchDir, 'AuthKey.p8');
  const uploadZip = join(scratchDir, 'notary-upload.zip');

  try {
    await writeFile(p8Path, p8Bytes, { mode: 0o600 });
    await chmod(p8Path, 0o600);

    runCommand('/usr/bin/ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', appPath, uploadZip]);

    const submitRes = spawnSync(
      '/usr/bin/xcrun',
      [
        'notarytool',
        'submit',
        uploadZip,
        '--key',
        p8Path,
        '--key-id',
        cleanKeyId,
        '--issuer',
        cleanIssuerId,
        '--wait',
        '--timeout',
        '30m',
        '--output-format',
        'json',
      ],
      { cwd: ROOT, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
    );

    if (submitRes.error) {
      throw new Error(`notarytool-spawn-failed: ${submitRes.error.message}`);
    }

    let parsed = null;
    try {
      parsed = JSON.parse((submitRes.stdout || '').trim());
    } catch {
      parsed = null;
    }

    if (submitRes.status !== 0 || !parsed || parsed.status !== 'Accepted') {
      if (parsed?.id) {
        const logRes = spawnSync(
          '/usr/bin/xcrun',
          [
            'notarytool',
            'log',
            String(parsed.id),
            '--key',
            p8Path,
            '--key-id',
            cleanKeyId,
            '--issuer',
            cleanIssuerId,
          ],
          { cwd: ROOT, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 },
        );
        if (logRes.stdout) {
          process.stderr.write(`Notarization log (${parsed.id}):\n${logRes.stdout}\n`);
        }
      }
      throw new Error(
        `notarization-rejected: status=${parsed?.status ?? 'unknown'} id=${parsed?.id ?? 'none'} detail=${(submitRes.stderr || submitRes.stdout || '').trim()}`,
      );
    }

    // Staple the notarization ticket into ComputerHistoryHost.app BEFORE zipping for distribution
    // so offline Gatekeeper assessment succeeds immediately after extraction. Retry on transient
    // Apple CloudKit propagation lag (typically exit 65 immediately after Acceptance).
    await runWithBoundedRetry(
      'xcrun stapler staple',
      () => {
        runCommand('/usr/bin/xcrun', ['stapler', 'staple', appPath]);
      },
      { maxAttempts: 5, delayMs: 15_000 },
    );
    runCommand('/usr/bin/xcrun', ['stapler', 'validate', appPath]);
    runCommand('/usr/bin/codesign', ['--verify', '--deep', '--strict', '--verbose=2', appPath]);
    await runWithBoundedRetry(
      'spctl assess',
      () => {
        runCommand('/usr/sbin/spctl', ['--assess', '--type', 'execute', '--ignore-cache', '--verbose=4', appPath]);
      },
      { maxAttempts: 3, delayMs: 5_000 },
    );

    return { submissionId: String(parsed.id), status: String(parsed.status) };
  } finally {
    await rm(scratchDir, { recursive: true, force: true });
  }
}

export function validateXmlWellFormed(xmlContent) {
  const res = spawnSync('/usr/bin/xmllint', ['--noout', '-'], {
    cwd: ROOT,
    input: String(xmlContent),
    encoding: 'utf8',
    maxBuffer: 4 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`xmllint-failed: ${res.error.message}`);
  }
  if (res.status !== 0) {
    throw new Error(`invalid-appcast-xml: ${(res.stderr || res.stdout || '').trim()}`);
  }
}

export function renderReleaseNotesHtml(notesText) {
  const raw = String(notesText || '').trim();
  if (!raw) return '';

  const lines = raw.split(/\r?\n/);
  const blocks = [];
  let listItems = [];

  const flushList = () => {
    if (listItems.length > 0) {
      blocks.push(`<ul>${listItems.map((item) => `<li>${xmlEscape(item)}</li>`).join('')}</ul>`);
      listItems = [];
    }
  };

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line) {
      flushList();
      continue;
    }
    const bulletMatch = /^[-*]\s+(.+)$/.exec(line);
    if (bulletMatch) {
      listItems.push(bulletMatch[1].trim());
    } else {
      flushList();
      const headingMatch = /^#{1,3}\s+(.+)$/.exec(line);
      if (headingMatch) {
        blocks.push(`<h3>${xmlEscape(headingMatch[1].trim())}</h3>`);
      } else {
        blocks.push(`<p>${xmlEscape(line)}</p>`);
      }
    }
  }
  flushList();
  return blocks.join('\n');
}

/**
 * Strips XML comments and CDATA sections while scanning tag structure so regexes cannot be fooled
 * by commented-out `<item>` blocks or spoofed `<enclosure>` / `</item>` strings inside CDATA.
 */
function stripXmlCommentsAndCdata(xml) {
  let out = '';
  let i = 0;
  while (i < xml.length) {
    if (xml.startsWith('<!--', i)) {
      const end = xml.indexOf('-->', i + 4);
      if (end === -1) break;
      i = end + 3;
    } else if (xml.startsWith('<![CDATA[', i)) {
      const end = xml.indexOf(']]>', i + 9);
      if (end === -1) break;
      i = end + 3;
    } else {
      out += xml[i];
      i += 1;
    }
  }
  return out;
}

/**
 * Lexically extracts top-level `<item>...</item>` elements verbatim from well-formed XML,
 * skipping over XML comments (`<!-- ... -->`) and CDATA sections (`<![CDATA[ ... ]]>`).
 */
function scanTopLevelItemBlocks(xml) {
  const blocks = [];
  let i = 0;
  let itemStart = -1;
  let itemDepth = 0;

  while (i < xml.length) {
    if (xml.startsWith('<!--', i)) {
      const end = xml.indexOf('-->', i + 4);
      if (end === -1) break;
      i = end + 3;
      continue;
    }
    if (xml.startsWith('<![CDATA[', i)) {
      const end = xml.indexOf(']]>', i + 9);
      if (end === -1) break;
      i = end + 3;
      continue;
    }
    if (xml[i] === '<') {
      const openMatch = /^<item(?:\s[^>]*)?>/.exec(xml.slice(i));
      if (openMatch && !openMatch[0].endsWith('/>')) {
        if (itemDepth === 0) {
          itemStart = i;
        }
        itemDepth += 1;
        i += openMatch[0].length;
        continue;
      }
      const closeMatch = /^<\/item\s*>/.exec(xml.slice(i));
      if (closeMatch && itemDepth > 0) {
        itemDepth -= 1;
        i += closeMatch[0].length;
        if (itemDepth === 0 && itemStart >= 0) {
          blocks.push(xml.slice(itemStart, i));
          itemStart = -1;
        }
        continue;
      }
    }
    i += 1;
  }
  return blocks;
}

function normalizeOuterItemIndentation(itemBlock) {
  // Only normalize the opening `<item>` line indentation (4 spaces) without touching inner lines,
  // preserving multi-line `<![CDATA[...]]>` payloads verbatim across arbitrary merge generations.
  return `    ${itemBlock.replace(/^[ \t]+/, '').trimEnd()}`;
}

export function extractPreviousAppcastItems(
  previousXml,
  { repo, currentBuildVersion, maxPreviousItems = DEFAULT_MAX_APPCAST_ITEMS - 1 },
) {
  const raw = String(previousXml || '').trim();
  if (!raw || maxPreviousItems <= 0) return [];

  validateXmlWellFormed(raw);

  const safeRepo = validateReleaseRepo(repo);
  const expectedPathPrefix = `/${safeRepo}/releases/download/`;
  const seenVersions = new Set([String(currentBuildVersion).trim()]);
  const kept = [];

  for (const itemBlock of scanTopLevelItemBlocks(raw)) {
    if (kept.length >= maxPreviousItems) break;
    const tagView = stripXmlCommentsAndCdata(itemBlock);

    const versionMatches = [...tagView.matchAll(/<sparkle:version>([^<]+)<\/sparkle:version>/g)];
    if (versionMatches.length !== 1) continue;
    const itemVersion = versionMatches[0][1].trim();
    if (!itemVersion || seenVersions.has(itemVersion)) continue;

    // Require exactly one `<enclosure>` element in real tag structure with valid GitHub Releases
    // origin/path (parsed via URL to normalize dot-segments) and non-empty `sparkle:edSignature`.
    const enclosureTags = [...tagView.matchAll(/<enclosure\b[^>]*>/g)];
    if (enclosureTags.length !== 1) continue;
    const enclosureTag = enclosureTags[0][0];
    const urlMatch = /\burl=(?:"([^"]+)"|'([^']+)')/.exec(enclosureTag);
    const sigMatch = /\bsparkle:edSignature=(?:"([^"]+)"|'([^']+)')/.exec(enclosureTag);
    const enclosureUrl = (urlMatch?.[1] ?? urlMatch?.[2] ?? '').trim();
    const enclosureSig = (sigMatch?.[1] ?? sigMatch?.[2] ?? '').trim();
    if (!enclosureUrl || !enclosureSig) continue;

    let parsedEnclosureUrl;
    try {
      parsedEnclosureUrl = new URL(enclosureUrl);
    } catch {
      continue;
    }
    if (
      parsedEnclosureUrl.origin !== 'https://github.com' ||
      !parsedEnclosureUrl.pathname.startsWith(expectedPathPrefix)
    ) {
      continue;
    }

    seenVersions.add(itemVersion);
    kept.push(normalizeOuterItemIndentation(itemBlock));
  }
  return kept;
}

export function buildAppcastXml({
  repo,
  tag,
  shortVersion,
  buildVersion,
  minimumSystemVersion = '15.0',
  hardwareRequirements = 'arm64',
  archiveFilename,
  archiveLength,
  edSignature,
  pubDate = new Date(),
  notesText = '',
  previousAppcastXml = '',
  maxItems = DEFAULT_MAX_APPCAST_ITEMS,
}) {
  const safeRepo = validateReleaseRepo(repo);
  if (!/^[A-Za-z0-9._-]+\.zip$/.test(archiveFilename)) {
    throw new Error(`invalid-archive-filename: ${archiveFilename}`);
  }
  if (!Number.isInteger(archiveLength) || archiveLength <= 0) {
    throw new Error(`invalid-archive-length: ${archiveLength}`);
  }
  const dateObj = pubDate instanceof Date ? pubDate : new Date(pubDate);
  if (Number.isNaN(dateObj.getTime())) {
    throw new Error(`invalid-pub-date: ${String(pubDate)}`);
  }

  const releaseTagUrl = `https://github.com/${safeRepo}/releases/tag/${encodeURIComponent(tag)}`;
  const downloadUrl = `https://github.com/${safeRepo}/releases/download/${encodeURIComponent(tag)}/${encodeURIComponent(archiveFilename)}`;
  const rfc2822Date = dateObj.toUTCString().replace(/GMT$/, '+0000');

  const itemLines = [
    '    <item>',
    `      <title>Version ${xmlEscape(shortVersion)}</title>`,
    `      <link>${xmlEscape(releaseTagUrl)}</link>`,
    `      <sparkle:version>${xmlEscape(buildVersion)}</sparkle:version>`,
    `      <sparkle:shortVersionString>${xmlEscape(shortVersion)}</sparkle:shortVersionString>`,
    `      <sparkle:minimumSystemVersion>${xmlEscape(minimumSystemVersion)}</sparkle:minimumSystemVersion>`,
  ];

  const cleanHw = String(hardwareRequirements || '').trim();
  if (cleanHw) {
    itemLines.push(`      <sparkle:hardwareRequirements>${xmlEscape(cleanHw)}</sparkle:hardwareRequirements>`);
  }

  itemLines.push(`      <sparkle:fullReleaseNotesLink>${xmlEscape(releaseTagUrl)}</sparkle:fullReleaseNotesLink>`);

  const htmlNotes = renderReleaseNotesHtml(notesText);
  if (htmlNotes) {
    itemLines.push(`      <description><![CDATA[${escapeCdata(htmlNotes)}]]></description>`);
  }

  itemLines.push(
    `      <pubDate>${xmlEscape(rfc2822Date)}</pubDate>`,
    `      <enclosure url="${xmlEscape(downloadUrl)}" sparkle:edSignature="${xmlEscape(edSignature)}" length="${archiveLength}" type="application/octet-stream" />`,
    '    </item>',
  );

  const priorItems = previousAppcastXml
    ? extractPreviousAppcastItems(previousAppcastXml, {
        repo: safeRepo,
        currentBuildVersion: buildVersion,
        maxPreviousItems: Math.max(0, maxItems - 1),
      })
    : [];

  const allItems = [itemLines.join('\n'), ...priorItems];

  const xml = [
    '<?xml version="1.0" encoding="utf-8"?>',
    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">',
    '  <channel>',
    '    <title>Computer History Updates</title>',
    `    <link>${xmlEscape(`https://github.com/${safeRepo}/releases`)}</link>`,
    '    <description>Signed macOS updates for Computer History.</description>',
    '    <language>en</language>',
    ...allItems,
    '  </channel>',
    '</rss>',
    '',
  ].join('\n');

  validateXmlWellFormed(xml);
  return xml;
}

function readInfoPlistJson(appPath) {
  const plistPath = join(appPath, 'Contents', 'Info.plist');
  const stdout = runCommand('/usr/bin/plutil', ['-convert', 'json', '-o', '-', plistPath]);
  return JSON.parse(stdout);
}

export async function releaseMacosApp(rawArgs = process.argv.slice(2), env = process.env) {
  if (process.platform !== 'darwin') {
    throw new Error(`release-macos-app is only supported on macOS (got ${process.platform})`);
  }

  const args = parseReleaseCliArgs(rawArgs, env);
  const pkgJson = JSON.parse(await readFile(join(ROOT, 'package.json'), 'utf8'));
  const { tag } = validateReleaseTag(args.tag, pkgJson.version, {
    allowVersionMismatch: args.allowVersionMismatch,
  });

  // Fail fast on missing secrets or incompatible flags BEFORE running Swift builds.
  if (!args.sparklePublicEdKey) {
    throw new Error('missing-public-ed-key: SUPublicEDKey must be non-empty for release builds');
  }
  const edPrivateKey = String(env.SPARKLE_ED_PRIVATE_KEY || '').replace(/\s+/g, '');
  if (!edPrivateKey) {
    throw new Error('missing-sparkle-ed-private-key: SPARKLE_ED_PRIVATE_KEY environment variable is required');
  }
  if (!args.skipNotarize) {
    if (args.sign === 'ad-hoc' || args.sign === '-') {
      throw new Error('developer-id-certificate-required: --sign ad-hoc cannot be notarized (pass --skip-notarize for dry runs)');
    }
    for (const keyName of [
      'APPLE_NOTARY_API_KEY_ID',
      'APPLE_NOTARY_API_ISSUER_ID',
      'APPLE_NOTARY_API_KEY_P8_BASE64',
    ]) {
      if (!env[keyName]?.trim()) {
        throw new Error(`missing-notary-secret: ${keyName} environment variable is required`);
      }
    }
  }

  // Ensure outDir is safe and never targets workspace dist/ or native-bin/.
  await mkdir(args.outDir, { recursive: true, mode: 0o755 });
  const realOutDir = await realpath(args.outDir);
  const realRoot = await realpath(ROOT);
  for (const protectedDir of [join(realRoot, 'dist'), join(realRoot, 'native-bin')]) {
    if (realOutDir === protectedDir || realOutDir.startsWith(`${protectedDir}/`)) {
      throw new Error(`refusing-to-write-inside-protected-workspace-dir: ${realOutDir}`);
    }
  }

  let previousAppcastXml = '';
  if (args.previousAppcastPath) {
    try {
      previousAppcastXml = await readFile(args.previousAppcastPath, 'utf8');
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
  }
  let notesText = '';
  if (args.notesFilePath) {
    notesText = await readFile(args.notesFilePath, 'utf8');
  }

  const realTmp = await realpath(tmpdir());
  const stageRoot = await mkdtemp(join(realTmp, 'ch-macos-release-stage-'));
  await chmod(stageRoot, 0o700);

  try {
    const stagedApp = join(stageRoot, APP_NAME);
    const buildArgs = [
      '--out',
      stagedApp,
      '--sign',
      args.sign,
      '--sparkle-feed-url',
      args.sparkleFeedUrl,
      '--sparkle-public-ed-key',
      args.sparklePublicEdKey,
    ];
    if (args.buildVersion) {
      buildArgs.push('--build-version', args.buildVersion);
    }
    if (args.skipNotarize && (args.sign === 'ad-hoc' || args.sign === '-')) {
      buildArgs.push('--no-timestamp');
    }

    // Invoke buildMacosApp silently so `--print-result-json` produces a single valid JSON object.
    const buildSummary = await buildMacosApp(buildArgs, { silent: true, env });

    let notarization = { skipped: true };
    if (!args.skipNotarize) {
      const { teamIdentifier } = verifyDeveloperIdSignedApp(stagedApp);
      const notaryResult = await notarizeAndStapleApp({
        appPath: stagedApp,
        keyId: env.APPLE_NOTARY_API_KEY_ID,
        issuerId: env.APPLE_NOTARY_API_ISSUER_ID,
        keyP8Base64: env.APPLE_NOTARY_API_KEY_P8_BASE64,
      });
      notarization = { skipped: false, teamIdentifier, ...notaryResult };
    }

    // Read canonical metadata directly from the built & stapled Info.plist so appcast.xml
    // can never drift out of sync with CFBundleVersion, SUFeedURL, or SUPublicEDKey.
    const infoPlist = readInfoPlistJson(stagedApp);
    const shortVersion = String(infoPlist.CFBundleShortVersionString || '').trim();
    const buildVersion = String(infoPlist.CFBundleVersion || '').trim();
    const minimumSystemVersion = String(infoPlist.LSMinimumSystemVersion || '15.0').trim();
    const publicEdKey = String(infoPlist.SUPublicEDKey || '').trim();
    const feedUrl = String(infoPlist.SUFeedURL || '').trim();
    if (!shortVersion || !buildVersion) {
      throw new Error('invalid-info-plist: missing CFBundleShortVersionString or CFBundleVersion');
    }
    if (feedUrl !== args.sparkleFeedUrl) {
      throw new Error(`invalid-info-plist: SUFeedURL (${feedUrl}) does not match expected (${args.sparkleFeedUrl})`);
    }
    if (!publicEdKey) {
      throw new Error('missing-public-ed-key: built Info.plist does not contain SUPublicEDKey');
    }
    if (!args.skipNotarize && infoPlist.SUEnableAutomaticChecks !== true) {
      throw new Error('invalid-info-plist: release build must have SUEnableAutomaticChecks=true');
    }

    const archiveFilename = `ComputerHistory-${shortVersion}-macos-${buildSummary.arch}.zip`;
    const archivePath = join(realOutDir, archiveFilename);
    await rm(archivePath, { force: true });
    runCommand('/usr/bin/ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', stagedApp, archivePath]);
    await chmod(archivePath, 0o644);
    const archiveStat = await stat(archivePath);
    if (archiveStat.size <= 0) {
      throw new Error(`empty-release-archive: ${archivePath}`);
    }

    const { edSignature, archiveLength, archiveSha256 } = await signAndVerifyArchive({
      archivePath,
      publicEdKey,
      edPrivateKey,
      swiftBinDir: buildSummary.swiftBinDir,
    });

    const appcastXml = buildAppcastXml({
      repo: args.repo,
      tag,
      shortVersion,
      buildVersion,
      minimumSystemVersion,
      hardwareRequirements: buildSummary.arch === 'arm64' ? 'arm64' : '',
      archiveFilename,
      archiveLength,
      edSignature,
      notesText,
      previousAppcastXml,
    });
    const appcastPath = join(realOutDir, 'appcast.xml');
    await writeFile(appcastPath, appcastXml, { encoding: 'utf8', mode: 0o644 });
    await chmod(appcastPath, 0o644);
    const appcastSha256 = sha256Hex(Buffer.from(appcastXml, 'utf8'));

    const checksumsContent = [
      `${archiveSha256}  ${archiveFilename}`,
      `${appcastSha256}  appcast.xml`,
      '',
    ].join('\n');
    const checksumsPath = join(realOutDir, 'SHA256SUMS.txt');
    await writeFile(checksumsPath, checksumsContent, { encoding: 'utf8', mode: 0o644 });
    await chmod(checksumsPath, 0o644);

    const summary = {
      ok: true,
      repo: args.repo,
      tag,
      shortVersion,
      buildVersion,
      arch: buildSummary.arch,
      signingMode: buildSummary.signingMode,
      notarization,
      archiveFilename,
      archivePath,
      archiveLength,
      archiveSha256,
      appcastPath,
      appcastSha256,
      checksumsPath,
    };

    if (args.printResultJson) {
      console.log(JSON.stringify(summary));
    } else {
      console.log(
        [
          `Prepared macOS release ${tag} (${buildSummary.arch}, notarized=${!notarization.skipped}):`,
          `  Archive: ${archivePath} (${archiveLength} bytes, sha256=${archiveSha256})`,
          `  Appcast: ${appcastPath}`,
          `  Checksums: ${checksumsPath}`,
        ].join('\n'),
      );
    }
    return summary;
  } finally {
    await rm(stageRoot, { recursive: true, force: true });
  }
}

const isEntrypoint = process.argv[1] && resolve(fileURLToPath(import.meta.url)) === resolve(process.argv[1]);
if (isEntrypoint) {
  await releaseMacosApp(process.argv.slice(2));
}
