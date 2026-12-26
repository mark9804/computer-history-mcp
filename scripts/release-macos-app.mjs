import { spawnSync } from 'node:child_process';
import { createHash, createPublicKey, verify as cryptoVerify } from 'node:crypto';
import { chmod, lstat, mkdir, mkdtemp, readdir, readFile, realpath, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  buildMacosApp,
  DEFAULT_SPARKLE_PUBLIC_ED_KEY,
  deriveCanaryFeedUrl,
  validateSparkleFeedUrl,
  validateSparklePublicEdKey,
  validateUpdateChannel,
} from './build-macos-app.mjs';

const ROOT = dirname(dirname(fileURLToPath(import.meta.url)));
const APP_NAME = 'ComputerHistoryHost.app';

export const DEFAULT_GITHUB_REPO = 'mark9804/computer-history-mcp';
export const DEFAULT_MAX_APPCAST_ITEMS = 3;
export const DEFAULT_MAX_CANARY_APPCAST_ITEMS = 5;
export const STABLE_BUILD_REVISION = 10000;
export const MAX_CANARY_NUMBER = 9999;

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

export function deriveReleaseVersionMetadata(
  rawTag,
  pkgVersion,
  { channel = null, allowVersionMismatch = false } = {},
) {
  const trimmedTag = String(rawTag || '').trim();
  if (!trimmedTag || /[\r\n]/.test(trimmedTag)) {
    throw new Error(`invalid-release-tag: expected vX.Y.Z or vX.Y.Z-canary.N (got ${JSON.stringify(rawTag || '')})`);
  }

  const cleanPkg = String(pkgVersion || '').trim();
  const pkgMatch = /^(\d+)\.(\d+)\.(\d+)$/.exec(cleanPkg);
  if (!pkgMatch) {
    throw new Error(`invalid-package-version: expected X.Y.Z semantic version (got ${cleanPkg || '<empty>'})`);
  }
  const nextPatchBase = `${pkgMatch[1]}.${pkgMatch[2]}.${Number(pkgMatch[3]) + 1}`;

  let inferredChannel;
  let baseVersion;
  let shortVersion;
  let buildVersion;
  let canaryNumber = null;

  const stableMatch = /^v(\d+)\.(\d+)\.(\d+)$/.exec(trimmedTag);
  const canaryMatch = /^v(\d+)\.(\d+)\.(\d+)-canary\.([1-9]\d*)$/.exec(trimmedTag);

  if (stableMatch) {
    inferredChannel = 'stable';
    baseVersion = `${stableMatch[1]}.${stableMatch[2]}.${stableMatch[3]}`;
    shortVersion = baseVersion;
    buildVersion = `${baseVersion}.${STABLE_BUILD_REVISION}`;
  } else if (canaryMatch) {
    const parsedN = Number(canaryMatch[4]);
    if (!Number.isInteger(parsedN) || parsedN < 1 || parsedN > MAX_CANARY_NUMBER) {
      throw new Error(
        `invalid-release-tag: canary sequence number must be between 1 and ${MAX_CANARY_NUMBER} (got ${trimmedTag})`,
      );
    }
    inferredChannel = 'canary';
    baseVersion = `${canaryMatch[1]}.${canaryMatch[2]}.${canaryMatch[3]}`;
    shortVersion = `${baseVersion}-canary.${parsedN}`;
    buildVersion = `${baseVersion}.${parsedN}`;
    canaryNumber = parsedN;
  } else {
    throw new Error(
      `invalid-release-tag: expected vX.Y.Z or vX.Y.Z-canary.N semantic tag (got ${trimmedTag})`,
    );
  }

  if (channel !== null && channel !== undefined && String(channel).trim() !== '') {
    const requestedChannel = validateUpdateChannel(channel);
    if (requestedChannel !== inferredChannel) {
      throw new Error(
        `release-channel-tag-mismatch: tag ${trimmedTag} implies channel '${inferredChannel}', but '${requestedChannel}' was requested`,
      );
    }
  }

  if (!allowVersionMismatch) {
    if (inferredChannel === 'stable') {
      if (baseVersion !== cleanPkg) {
        throw new Error(
          `release-tag-version-mismatch: stable tag ${trimmedTag} does not match package.json version ${cleanPkg} (expected v${cleanPkg})`,
        );
      }
    } else if (baseVersion !== cleanPkg && baseVersion !== nextPatchBase) {
      throw new Error(
        `release-tag-version-mismatch: canary tag ${trimmedTag} base ${baseVersion} must match package.json version ${cleanPkg} or next patch ${nextPatchBase}`,
      );
    }
  }

  return {
    tag: trimmedTag,
    tagVersion: shortVersion,
    baseVersion,
    shortVersion,
    buildVersion,
    channel: inferredChannel,
    canaryNumber,
  };
}

export function validateReleaseTag(rawTag, pkgVersion, { channel = null, allowVersionMismatch = false } = {}) {
  return deriveReleaseVersionMetadata(rawTag, pkgVersion, { channel, allowVersionMismatch });
}

export function parseReleaseCliArgs(argv, env = process.env) {
  let syncCanaryAppcast = false;
  let newAppcastPath = null;
  let outFilePath = null;
  let maxItems = null;

  let tag = null;
  let channel = null;
  let repo = env.GITHUB_REPOSITORY?.trim() || DEFAULT_GITHUB_REPO;
  let outDir = null;
  let sign = env.COMPUTER_HISTORY_CODESIGN_IDENTITY?.trim() || 'auto';
  let buildVersion = env.COMPUTER_HISTORY_BUILD_VERSION?.trim() || null;
  let explicitSparkleFeedUrl = env.COMPUTER_HISTORY_SPARKLE_FEED_URL?.trim() || null;
  let explicitSparkleCanaryFeedUrl = env.COMPUTER_HISTORY_SPARKLE_CANARY_FEED_URL?.trim() || null;
  let sparklePublicEdKey =
    env.COMPUTER_HISTORY_SPARKLE_PUBLIC_ED_KEY !== undefined
      ? env.COMPUTER_HISTORY_SPARKLE_PUBLIC_ED_KEY.trim()
      : DEFAULT_SPARKLE_PUBLIC_ED_KEY;
  const previousAppcastPaths = [];
  let notesFilePath = null;
  let skipNotarize = false;
  let allowVersionMismatch = false;
  let printResultJson = false;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--') {
      continue;
    } else if (arg === '--sync-canary-appcast') {
      syncCanaryAppcast = true;
    } else if (arg === '--new-appcast') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --new-appcast');
      newAppcastPath = resolve(val.trim());
    } else if (arg === '--out-file') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --out-file');
      outFilePath = resolve(val.trim());
    } else if (arg === '--max-items') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !/^[1-9]\d*$/.test(val.trim())) {
        throw new Error('invalid value for --max-items');
      }
      maxItems = Number(val.trim());
    } else if (arg === '--tag') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --tag');
      tag = val.trim();
    } else if (arg === '--channel') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --channel');
      channel = validateUpdateChannel(val.trim());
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
    } else if (arg === '--sparkle-canary-feed-url') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) {
        throw new Error('missing value for --sparkle-canary-feed-url');
      }
      explicitSparkleCanaryFeedUrl = val.trim();
    } else if (arg === '--sparkle-public-ed-key') {
      const val = argv[++i];
      if (val === undefined || val.startsWith('--')) throw new Error('missing value for --sparkle-public-ed-key');
      sparklePublicEdKey = val.trim();
    } else if (arg === '--previous-appcast') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --previous-appcast');
      previousAppcastPaths.push(resolve(val.trim()));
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
          'Usage: node scripts/release-macos-app.mjs --tag <vX.Y.Z|vX.Y.Z-canary.N> --out-dir <dir> [options]',
          '       node scripts/release-macos-app.mjs --sync-canary-appcast --new-appcast <path> --previous-appcast <path> --repo <owner/name> --out-file <path>',
          '  --tag <tag>                            Release git tag (vX.Y.Z or vX.Y.Z-canary.N)',
          '  --channel <stable|canary>              Expected release channel (optional; validated against --tag)',
          '  --repo <owner/name>                    GitHub repository (default: GITHUB_REPOSITORY or mark9804/computer-history-mcp)',
          '  --out-dir <dir>                        Output directory for .zip, appcast.xml, and SHA256SUMS.txt',
          '  --sign <auto|identity>                 Developer ID Application signing identity (default: auto)',
          '  --build-version <version>              Override derived CFBundleVersion (X.Y.Z.10000 or X.Y.Z.N)',
          '  --sparkle-feed-url <https-url>         Override stable SUFeedURL',
          '  --sparkle-canary-feed-url <https-url>  Override canary CHCanaryFeedURL',
          '  --sparkle-public-ed-key <base64>       Override SUPublicEDKey (default: baked release key)',
          '  --previous-appcast <path>              Optional prior appcast.xml (repeatable; deduplicated by sparkle:version)',
          '  --notes-file <path>                    Optional plain-text / Markdown release notes file',
          '  --skip-notarize                        Skip Apple notarization & stapling (local/CI dry-run tests only)',
          '  --allow-version-mismatch               Allow --tag to differ from package.json version (dry-run only)',
          '  --sync-canary-appcast                  Merge a newly published stable appcast item into a rolling canary feed',
          '  --new-appcast <path>                   Newly generated stable appcast.xml (for --sync-canary-appcast)',
          '  --out-file <path>                      Output path for synced canary appcast.xml',
          '  --print-result-json                    Print machine-readable summary JSON',
        ].join('\n'),
      );
      process.exit(0);
    } else {
      throw new Error(`unknown option: ${arg}`);
    }
  }

  const validatedRepo = validateReleaseRepo(repo);

  if (syncCanaryAppcast) {
    if (!newAppcastPath) {
      throw new Error('missing required option for --sync-canary-appcast: --new-appcast <path>');
    }
    if (previousAppcastPaths.length === 0) {
      throw new Error('missing required option for --sync-canary-appcast: --previous-appcast <path>');
    }
    if (!outFilePath) {
      throw new Error('missing required option for --sync-canary-appcast: --out-file <path>');
    }
    return {
      mode: 'sync-canary-appcast',
      syncCanaryAppcast: true,
      repo: validatedRepo,
      newAppcastPath,
      previousAppcastPaths,
      previousAppcastPath: previousAppcastPaths[0] ?? null,
      outFilePath,
      maxItems: maxItems ?? DEFAULT_MAX_CANARY_APPCAST_ITEMS,
      printResultJson,
    };
  }

  if (!tag) {
    throw new Error('missing required option: --tag <vX.Y.Z|vX.Y.Z-canary.N>');
  }
  if (!outDir) {
    throw new Error('missing required option: --out-dir <dir>');
  }

  const derivedFeedUrl = `https://github.com/${validatedRepo}/releases/latest/download/appcast.xml`;
  const validatedFeedUrl = validateSparkleFeedUrl(explicitSparkleFeedUrl || derivedFeedUrl);
  const validatedCanaryFeedUrl = explicitSparkleCanaryFeedUrl
    ? validateSparkleFeedUrl(explicitSparkleCanaryFeedUrl)
    : deriveCanaryFeedUrl(validatedFeedUrl);

  return {
    mode: 'release',
    syncCanaryAppcast: false,
    tag,
    channel,
    repo: validatedRepo,
    outDir,
    sign,
    buildVersion,
    sparkleFeedUrl: validatedFeedUrl,
    sparkleCanaryFeedUrl: validatedCanaryFeedUrl,
    sparklePublicEdKey: validateSparklePublicEdKey(sparklePublicEdKey),
    previousAppcastPaths,
    previousAppcastPath: previousAppcastPaths[0] ?? null,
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

function parseVerifiedAppcastItem(itemBlock, expectedPathPrefix) {
  const tagView = stripXmlCommentsAndCdata(itemBlock);

  const versionMatches = [...tagView.matchAll(/<sparkle:version>([^<]+)<\/sparkle:version>/g)];
  if (versionMatches.length !== 1) return null;
  const itemVersion = versionMatches[0][1].trim();
  if (!itemVersion) return null;

  // Inspect `<sparkle:channel>` strictly on stripped tag structure (comments/CDATA removed).
  const hasAnyChannelTag = /<sparkle:channel\b/i.test(tagView);
  let itemChannel = null;
  if (hasAnyChannelTag) {
    const channelMatches = [...tagView.matchAll(/<sparkle:channel\b[^>]*>([^<]*)<\/sparkle:channel\s*>/g)];
    if (channelMatches.length !== 1) return null;
    const rawChannel = channelMatches[0][1].trim();
    if (!rawChannel) return null;
    itemChannel = rawChannel;
  }

  // Require exactly one `<enclosure>` element in real tag structure with valid GitHub Releases
  // origin/path (parsed via URL to normalize dot-segments) and non-empty `sparkle:edSignature`.
  const enclosureTags = [...tagView.matchAll(/<enclosure\b[^>]*>/g)];
  if (enclosureTags.length !== 1) return null;
  const enclosureTag = enclosureTags[0][0];
  const urlMatch = /\burl=(?:"([^"]+)"|'([^']+)')/.exec(enclosureTag);
  const sigMatch = /\bsparkle:edSignature=(?:"([^"]+)"|'([^']+)')/.exec(enclosureTag);
  const enclosureUrl = (urlMatch?.[1] ?? urlMatch?.[2] ?? '').trim();
  const enclosureSig = (sigMatch?.[1] ?? sigMatch?.[2] ?? '').trim();
  if (!enclosureUrl || !enclosureSig) return null;

  let parsedEnclosureUrl;
  try {
    parsedEnclosureUrl = new URL(enclosureUrl);
  } catch {
    return null;
  }
  if (
    parsedEnclosureUrl.origin !== 'https://github.com' ||
    !parsedEnclosureUrl.pathname.startsWith(expectedPathPrefix)
  ) {
    return null;
  }

  return {
    version: itemVersion,
    channel: itemChannel,
    xml: normalizeOuterItemIndentation(itemBlock),
  };
}

export function extractPreviousAppcastItems(
  previousXmlOrList,
  {
    repo,
    currentBuildVersion = '',
    channel = 'stable',
    maxPreviousItems = DEFAULT_MAX_APPCAST_ITEMS - 1,
  },
) {
  const validatedChannel = validateUpdateChannel(channel);
  const xmlList = (Array.isArray(previousXmlOrList) ? previousXmlOrList : [previousXmlOrList])
    .map((entry) => String(entry || '').trim())
    .filter((entry) => entry.length > 0);
  if (xmlList.length === 0 || maxPreviousItems <= 0) return [];

  for (const raw of xmlList) {
    validateXmlWellFormed(raw);
  }

  const safeRepo = validateReleaseRepo(repo);
  const expectedPathPrefix = `/${safeRepo}/releases/download/`;
  const seenVersions = new Set();
  const trimmedCurrent = String(currentBuildVersion || '').trim();
  if (trimmedCurrent) {
    seenVersions.add(trimmedCurrent);
  }

  const candidates = [];
  for (const raw of xmlList) {
    for (const itemBlock of scanTopLevelItemBlocks(raw)) {
      const parsed = parseVerifiedAppcastItem(itemBlock, expectedPathPrefix);
      if (!parsed || seenVersions.has(parsed.version)) continue;

      if (validatedChannel === 'stable') {
        // Stable feeds MUST NEVER contain any `<sparkle:channel>` tagged items.
        if (parsed.channel !== null) continue;
      } else {
        // Canary feeds allow default-channel (stable) items and `canary` channel items only.
        if (parsed.channel !== null && parsed.channel !== 'canary') continue;
      }

      seenVersions.add(parsed.version);
      candidates.push(parsed);
    }
  }

  const selected = candidates.slice(0, maxPreviousItems);
  // Guarantee a canary feed never evicts the latest default-channel (stable) item even after
  // many consecutive canary releases.
  if (
    validatedChannel === 'canary' &&
    selected.length === maxPreviousItems &&
    maxPreviousItems > 0 &&
    !selected.some((item) => item.channel === null)
  ) {
    const newestStable = candidates.find((item) => item.channel === null);
    if (newestStable) {
      selected[selected.length - 1] = newestStable;
    }
  }

  return selected.map((item) => item.xml);
}

function wrapAppcastDocument(repo, itemBlocks) {
  const xml = [
    '<?xml version="1.0" encoding="utf-8"?>',
    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">',
    '  <channel>',
    '    <title>Computer History Updates</title>',
    `    <link>${xmlEscape(`https://github.com/${repo}/releases`)}</link>`,
    '    <description>Signed macOS updates for Computer History.</description>',
    '    <language>en</language>',
    ...itemBlocks,
    '  </channel>',
    '</rss>',
    '',
  ].join('\n');
  validateXmlWellFormed(xml);
  return xml;
}

export function buildAppcastXml({
  repo,
  tag,
  channel = 'stable',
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
  maxItems,
}) {
  const safeRepo = validateReleaseRepo(repo);
  const validatedChannel = validateUpdateChannel(channel);
  const effectiveMaxItems =
    maxItems ?? (validatedChannel === 'canary' ? DEFAULT_MAX_CANARY_APPCAST_ITEMS : DEFAULT_MAX_APPCAST_ITEMS);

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
  ];

  if (validatedChannel === 'canary') {
    itemLines.push('      <sparkle:channel>canary</sparkle:channel>');
  }

  itemLines.push(`      <sparkle:minimumSystemVersion>${xmlEscape(minimumSystemVersion)}</sparkle:minimumSystemVersion>`);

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
        channel: validatedChannel,
        maxPreviousItems: Math.max(0, effectiveMaxItems - 1),
      })
    : [];

  return wrapAppcastDocument(safeRepo, [itemLines.join('\n'), ...priorItems]);
}

export function syncCanaryAppcastXml({
  repo,
  newAppcastXml,
  previousAppcastXml,
  maxItems = DEFAULT_MAX_CANARY_APPCAST_ITEMS,
}) {
  const safeRepo = validateReleaseRepo(repo);
  const rawNew = String(newAppcastXml || '').trim();
  if (!rawNew) {
    throw new Error('sync-canary-missing-stable-item: new appcast XML is empty');
  }
  validateXmlWellFormed(rawNew);

  const expectedPathPrefix = `/${safeRepo}/releases/download/`;
  let newestStable = null;
  for (const itemBlock of scanTopLevelItemBlocks(rawNew)) {
    const parsed = parseVerifiedAppcastItem(itemBlock, expectedPathPrefix);
    if (parsed && parsed.channel === null) {
      newestStable = parsed;
      break;
    }
  }
  if (!newestStable) {
    throw new Error('sync-canary-missing-stable-item: new appcast contains no valid default-channel item');
  }

  const priorItems = extractPreviousAppcastItems(previousAppcastXml, {
    repo: safeRepo,
    currentBuildVersion: newestStable.version,
    channel: 'canary',
    maxPreviousItems: Math.max(0, maxItems - 1),
  });

  return wrapAppcastDocument(safeRepo, [newestStable.xml, ...priorItems]);
}

function readInfoPlistJson(appPath) {
  const plistPath = join(appPath, 'Contents', 'Info.plist');
  const stdout = runCommand('/usr/bin/plutil', ['-convert', 'json', '-o', '-', plistPath]);
  return JSON.parse(stdout);
}

async function assertOutsideProtectedWorkspaceDirs(targetPath) {
  const realRoot = await realpath(ROOT);
  const targetDir = dirname(targetPath);
  await mkdir(targetDir, { recursive: true, mode: 0o755 });
  const realDir = await realpath(targetDir);
  for (const protectedDir of [join(realRoot, 'dist'), join(realRoot, 'native-bin')]) {
    if (realDir === protectedDir || realDir.startsWith(`${protectedDir}/`)) {
      throw new Error(`refusing-to-write-inside-protected-workspace-dir: ${realDir}`);
    }
  }
}

export async function releaseMacosApp(rawArgs = process.argv.slice(2), env = process.env) {
  const args = parseReleaseCliArgs(rawArgs, env);

  if (args.mode === 'sync-canary-appcast') {
    await assertOutsideProtectedWorkspaceDirs(args.outFilePath);
    const newAppcastXml = await readFile(args.newAppcastPath, 'utf8');
    const previousXmlList = [];
    for (const prevPath of args.previousAppcastPaths) {
      try {
        previousXmlList.push(await readFile(prevPath, 'utf8'));
      } catch (error) {
        if (error.code !== 'ENOENT') throw error;
      }
    }
    const syncedXml = syncCanaryAppcastXml({
      repo: args.repo,
      newAppcastXml,
      previousAppcastXml: previousXmlList,
      maxItems: args.maxItems,
    });
    await writeFile(args.outFilePath, syncedXml, { encoding: 'utf8', mode: 0o644 });
    await chmod(args.outFilePath, 0o644);
    const summary = {
      ok: true,
      mode: 'sync-canary-appcast',
      repo: args.repo,
      outFilePath: args.outFilePath,
      sha256: sha256Hex(Buffer.from(syncedXml, 'utf8')),
    };
    if (args.printResultJson) {
      console.log(JSON.stringify(summary));
    } else {
      console.log(`Synced canary appcast -> ${args.outFilePath} (sha256=${summary.sha256})`);
    }
    return summary;
  }

  if (process.platform !== 'darwin') {
    throw new Error(`release-macos-app is only supported on macOS (got ${process.platform})`);
  }

  const pkgJson = JSON.parse(await readFile(join(ROOT, 'package.json'), 'utf8'));
  const versionMeta = deriveReleaseVersionMetadata(args.tag, pkgJson.version, {
    channel: args.channel,
    allowVersionMismatch: args.allowVersionMismatch,
  });
  const tag = versionMeta.tag;
  const effectiveChannel = versionMeta.channel;
  const effectiveShortVersion = versionMeta.shortVersion;
  const effectiveBuildVersion = args.buildVersion || versionMeta.buildVersion;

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

  const previousAppcastXmlList = [];
  for (const prevPath of args.previousAppcastPaths) {
    try {
      previousAppcastXmlList.push(await readFile(prevPath, 'utf8'));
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
      '--channel',
      effectiveChannel,
      '--short-version',
      effectiveShortVersion,
      '--build-version',
      effectiveBuildVersion,
      '--sparkle-feed-url',
      args.sparkleFeedUrl,
      '--sparkle-canary-feed-url',
      args.sparkleCanaryFeedUrl,
      '--sparkle-public-ed-key',
      args.sparklePublicEdKey,
    ];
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
    // can never drift out of sync with CFBundleVersion, SUFeedURL, CHCanaryFeedURL, or SUPublicEDKey.
    const infoPlist = readInfoPlistJson(stagedApp);
    const shortVersion = String(infoPlist.CFBundleShortVersionString || '').trim();
    const buildVersion = String(infoPlist.CFBundleVersion || '').trim();
    const minimumSystemVersion = String(infoPlist.LSMinimumSystemVersion || '15.0').trim();
    const publicEdKey = String(infoPlist.SUPublicEDKey || '').trim();
    const feedUrl = String(infoPlist.SUFeedURL || '').trim();
    const canaryFeedUrl = String(infoPlist.CHCanaryFeedURL || '').trim();
    const plistChannel = String(infoPlist.CHDefaultUpdateChannel || '').trim();
    if (shortVersion !== effectiveShortVersion || buildVersion !== effectiveBuildVersion) {
      throw new Error(
        `invalid-info-plist: version mismatch (got ${shortVersion}/${buildVersion}, expected ${effectiveShortVersion}/${effectiveBuildVersion})`,
      );
    }
    if (feedUrl !== args.sparkleFeedUrl) {
      throw new Error(`invalid-info-plist: SUFeedURL (${feedUrl}) does not match expected (${args.sparkleFeedUrl})`);
    }
    if (canaryFeedUrl !== args.sparkleCanaryFeedUrl) {
      throw new Error(
        `invalid-info-plist: CHCanaryFeedURL (${canaryFeedUrl}) does not match expected (${args.sparkleCanaryFeedUrl})`,
      );
    }
    if (plistChannel !== effectiveChannel) {
      throw new Error(
        `invalid-info-plist: CHDefaultUpdateChannel (${plistChannel}) does not match expected (${effectiveChannel})`,
      );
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
      channel: effectiveChannel,
      shortVersion,
      buildVersion,
      minimumSystemVersion,
      hardwareRequirements: buildSummary.arch === 'arm64' ? 'arm64' : '',
      archiveFilename,
      archiveLength,
      edSignature,
      notesText,
      previousAppcastXml: previousAppcastXmlList,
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
      channel: effectiveChannel,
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
          `Prepared macOS ${effectiveChannel} release ${tag} (${buildSummary.arch}, notarized=${!notarization.skipped}):`,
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
