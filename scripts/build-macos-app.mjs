import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmod, cp, lstat, mkdir, mkdtemp, open, readdir, readFile, realpath, rename, rm, writeFile } from 'node:fs/promises';
import { homedir, tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const ROOT = dirname(dirname(fileURLToPath(import.meta.url)));
const BUNDLE_ID = 'com.computer-history.mcp.host';
const APP_NAME = 'ComputerHistoryHost.app';

export const DEFAULT_SPARKLE_FEED_URL =
  'https://github.com/mark9804/computer-history-mcp/releases/latest/download/appcast.xml';
export const DEFAULT_SPARKLE_CANARY_FEED_URL =
  'https://github.com/mark9804/computer-history-mcp/releases/download/canary/appcast.xml';
export const DEFAULT_SPARKLE_PUBLIC_ED_KEY = 'LvXG+1XJ49hulYo95xiF/ek7Te9uwPb9AxsoM17KlbE=';
export const SPARKLE_WEEKLY_CHECK_INTERVAL = 604800;

const STABLE_APPCAST_PATH_SUFFIX = '/releases/latest/download/appcast.xml';
const CANARY_APPCAST_PATH_SUFFIX = '/releases/download/canary/appcast.xml';

export function validateUpdateChannel(rawChannel) {
  const trimmed = String(rawChannel || '').trim();
  if (trimmed === 'stable' || trimmed === 'canary') {
    return trimmed;
  }
  throw new Error(`invalid-update-channel: expected 'stable' or 'canary' (got ${trimmed || '<empty>'})`);
}

export function deriveDefaultBuildVersion(shortVersion) {
  const trimmed = String(shortVersion || '').trim();
  const canaryMatch = /^(\d+\.\d+\.\d+)-canary\.([1-9]\d{0,3})$/.exec(trimmed);
  if (canaryMatch) {
    return `${canaryMatch[1]}.${canaryMatch[2]}`;
  }
  const stableMatch = /^(\d+\.\d+\.\d+)$/.exec(trimmed);
  if (stableMatch) {
    return `${stableMatch[1]}.10000`;
  }
  return trimmed;
}

export function deriveCanaryFeedUrl(stableFeedUrl) {
  const validStable = validateSparkleFeedUrl(stableFeedUrl);
  const parsed = new URL(validStable);
  if (parsed.pathname.endsWith(STABLE_APPCAST_PATH_SUFFIX)) {
    parsed.pathname =
      parsed.pathname.slice(0, -STABLE_APPCAST_PATH_SUFFIX.length) + CANARY_APPCAST_PATH_SUFFIX;
    return parsed.href;
  }
  return DEFAULT_SPARKLE_CANARY_FEED_URL;
}

export function validateSparkleFeedUrl(rawUrl) {
  const trimmed = String(rawUrl || '').trim();
  if (!trimmed) {
    throw new Error('invalid-sparkle-feed-url: must be a non-empty https:// URL');
  }
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error(`invalid-sparkle-feed-url: ${trimmed}`);
  }
  if (parsed.protocol !== 'https:' || !parsed.host) {
    throw new Error(`invalid-sparkle-feed-url: must use https:// with host (${trimmed})`);
  }
  return parsed.href;
}

export function validateSparklePublicEdKey(rawKey) {
  const trimmed = String(rawKey || '').trim();
  if (!trimmed) return '';
  if (!/^[A-Za-z0-9+/]+=*$/.test(trimmed)) {
    throw new Error('invalid-sparkle-public-ed-key: expected Base64-encoded 32-byte Ed25519 public key');
  }
  const decoded = Buffer.from(trimmed, 'base64');
  if (decoded.length !== 32 || decoded.toString('base64') !== trimmed) {
    throw new Error('invalid-sparkle-public-ed-key: expected canonical Base64-encoded 32-byte Ed25519 public key');
  }
  return trimmed;
}

const MACHO_MAGICS = new Set([
  0xfeedface,
  0xcefaedfe,
  0xfeedfacf,
  0xcffaedfe,
  0xcafebabe,
  0xbebafeca,
]);

/**
 * Parses `security find-identity -v -p codesigning` output into valid, deduplicated entries.
 * Ignores revoked/invalid CSSMERR lines and never embeds any hardcoded identity data.
 */
export function parseCodeSigningIdentities(stdout) {
  const seen = new Set();
  const results = [];
  for (const rawLine of String(stdout || '').split(/\r?\n/)) {
    const match = /^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"([^"]+)"(.*)$/.exec(rawLine);
    if (!match) continue;
    const sha1 = match[1].toUpperCase();
    const name = match[2];
    const trailing = match[3] || '';
    if (/(?:CSSMERR_|REVOKED|EXPIRED|UNTRUSTED)/i.test(trailing)) continue;
    if (seen.has(sha1)) continue;
    seen.add(sha1);
    results.push({ sha1, name });
  }
  return results;
}

/**
 * Selects a signing identity from `security find-identity` output:
 * 1. Prefer `Developer ID Application: ...` (stable Hardened Runtime + TCC/Keychain DR)
 * 2. Fall back to `Apple Development: ...`
 * 3. Fall back cleanly to ad-hoc (`-`) when no certificate is installed (CI / local dev)
 */
export function selectAutoSigningIdentity(stdout) {
  const identities = parseCodeSigningIdentities(stdout);
  const devIds = identities.filter((item) => item.name.startsWith('Developer ID Application:'));
  if (devIds.length >= 1) {
    return {
      mode: 'certificate',
      kind: 'developer-id',
      identity: devIds[0].sha1,
      multipleCandidates: devIds.length > 1,
      candidateCount: devIds.length,
    };
  }
  const appleDevs = identities.filter((item) => item.name.startsWith('Apple Development:'));
  if (appleDevs.length >= 1) {
    return {
      mode: 'certificate',
      kind: 'apple-development',
      identity: appleDevs[0].sha1,
      multipleCandidates: appleDevs.length > 1,
      candidateCount: appleDevs.length,
    };
  }
  return {
    mode: 'ad-hoc',
    kind: 'ad-hoc',
    identity: '-',
    multipleCandidates: false,
    candidateCount: 0,
  };
}

/**
 * Inspects `otool -L <node>` output and returns any non-system dylib dependencies
 * (such as Homebrew `/opt/homebrew/...` or `/usr/local/opt/...`) that would break
 * portability or Hardened Runtime library validation.
 */
export function findDisallowedNodeDylibs(otoolOutput) {
  const disallowed = [];
  const lines = String(otoolOutput || '').split(/\r?\n/);
  // Skip first line (`<binary>:`).
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i].trim();
    if (!line) continue;
    const match = /^(.+?)\s+\(compatibility version\b/.exec(line);
    const depPath = match ? match[1].trim() : line.split(/\s+/)[0];
    if (!depPath) continue;
    if (!depPath.startsWith('/System/Library/') && !depPath.startsWith('/usr/lib/')) {
      disallowed.push(depPath);
    }
  }
  return disallowed;
}

function resolveSigningPlan(requested, noTimestamp) {
  const normalized = (requested || 'auto').trim();
  if (normalized === 'ad-hoc' || normalized === '-') {
    return {
      mode: 'ad-hoc',
      kind: 'ad-hoc',
      identity: '-',
      useTimestamp: false,
      multipleCandidates: false,
      candidateCount: 0,
    };
  }
  if (normalized !== 'auto') {
    return {
      mode: 'certificate',
      kind: 'explicit',
      identity: normalized,
      useTimestamp: !noTimestamp,
      multipleCandidates: false,
      candidateCount: 1,
    };
  }
  const probe = spawnSync('/usr/bin/security', ['find-identity', '-v', '-p', 'codesigning'], {
    encoding: 'utf8',
    maxBuffer: 1024 * 1024,
  });
  if (probe.status !== 0) {
    return {
      mode: 'ad-hoc',
      kind: 'ad-hoc',
      identity: '-',
      useTimestamp: false,
      multipleCandidates: false,
      candidateCount: 0,
    };
  }
  const selected = selectAutoSigningIdentity(probe.stdout);
  return {
    ...selected,
    useTimestamp: selected.mode === 'certificate' && selected.kind === 'developer-id' && !noTimestamp,
  };
}

export function parseCliArgs(argv, env = process.env) {
  let outPath = null;
  let install = false;
  let sign = env.COMPUTER_HISTORY_CODESIGN_IDENTITY?.trim() || 'auto';
  let noTimestamp = false;
  let printResultJson = false;
  let channel = env.COMPUTER_HISTORY_UPDATE_CHANNEL?.trim() || 'stable';
  let shortVersion = env.COMPUTER_HISTORY_SHORT_VERSION?.trim() || null;
  let sparkleFeedUrl = env.COMPUTER_HISTORY_SPARKLE_FEED_URL?.trim() || DEFAULT_SPARKLE_FEED_URL;
  let explicitSparkleCanaryFeedUrl = env.COMPUTER_HISTORY_SPARKLE_CANARY_FEED_URL?.trim() || null;
  let sparklePublicEdKey =
    env.COMPUTER_HISTORY_SPARKLE_PUBLIC_ED_KEY !== undefined
      ? env.COMPUTER_HISTORY_SPARKLE_PUBLIC_ED_KEY.trim()
      : DEFAULT_SPARKLE_PUBLIC_ED_KEY;
  let buildVersion = env.COMPUTER_HISTORY_BUILD_VERSION?.trim() || null;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--') {
      // pnpm forwards `--` verbatim into package scripts (e.g. `pnpm build:macos-app -- --install`).
      continue;
    } else if (arg === '--out') {
      const val = argv[++i];
      if (!val || val.startsWith('--')) throw new Error('missing value for --out');
      outPath = resolve(val);
    } else if (arg === '--install') {
      install = true;
    } else if (arg === '--sign') {
      const val = argv[++i];
      if (!val || val.startsWith('--')) throw new Error('missing value for --sign');
      sign = val;
    } else if (arg === '--no-timestamp') {
      noTimestamp = true;
    } else if (arg === '--print-result-json') {
      printResultJson = true;
    } else if (arg === '--channel') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --channel');
      channel = val.trim();
    } else if (arg === '--short-version') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --short-version');
      shortVersion = val.trim();
    } else if (arg === '--sparkle-feed-url') {
      const val = argv[++i];
      if (!val || val.startsWith('--')) throw new Error('missing value for --sparkle-feed-url');
      sparkleFeedUrl = val;
    } else if (arg === '--sparkle-canary-feed-url') {
      const val = argv[++i];
      if (!val || val.startsWith('--')) throw new Error('missing value for --sparkle-canary-feed-url');
      explicitSparkleCanaryFeedUrl = val;
    } else if (arg === '--sparkle-public-ed-key') {
      const val = argv[++i];
      if (val === undefined || val.startsWith('--')) throw new Error('missing value for --sparkle-public-ed-key');
      sparklePublicEdKey = val;
    } else if (arg === '--build-version') {
      const val = argv[++i];
      if (!val || val.startsWith('--') || !val.trim()) throw new Error('missing value for --build-version');
      buildVersion = val.trim();
    } else if (arg === '--help' || arg === '-h') {
      console.log(
        [
          'Usage: node scripts/build-macos-app.mjs [options]',
          '  --out <path/to/ComputerHistoryHost.app>  Output bundle path',
          '  --install                                Atomically install to ~/Applications/ComputerHistoryHost.app',
          '  --sign <auto|ad-hoc|identity>            Code signing mode (default: auto)',
          '  --no-timestamp                           Disable Apple secure timestamping',
          '  --channel <stable|canary>                Default update channel baked into Info.plist (default: stable)',
          '  --short-version <version>                Override CFBundleShortVersionString (defaults to package.json version)',
          '  --sparkle-feed-url <https-url>           Override Sparkle stable appcast SUFeedURL',
          '  --sparkle-canary-feed-url <https-url>    Override Sparkle canary appcast CHCanaryFeedURL',
          '  --sparkle-public-ed-key <base64>         Set Sparkle SUPublicEDKey (32-byte Ed25519 Base64)',
          '  --build-version <version>                Override CFBundleVersion (defaults to X.Y.Z.10000 or X.Y.Z.N for canary)',
          '  --print-result-json                      Print machine-readable build summary JSON',
        ].join('\n'),
      );
      process.exit(0);
    } else {
      throw new Error(`unknown option: ${arg}`);
    }
  }
  const validatedChannel = validateUpdateChannel(channel);
  const validatedFeedUrl = validateSparkleFeedUrl(sparkleFeedUrl);
  const validatedCanaryFeedUrl = explicitSparkleCanaryFeedUrl
    ? validateSparkleFeedUrl(explicitSparkleCanaryFeedUrl)
    : deriveCanaryFeedUrl(validatedFeedUrl);

  return {
    outPath,
    install,
    sign,
    noTimestamp,
    printResultJson,
    channel: validatedChannel,
    shortVersion,
    sparkleFeedUrl: validatedFeedUrl,
    sparkleCanaryFeedUrl: validatedCanaryFeedUrl,
    sparklePublicEdKey: validateSparklePublicEdKey(sparklePublicEdKey),
    buildVersion,
  };
}

function runTool(file, args, options = {}) {
  const result = spawnSync(file, args, {
    cwd: options.cwd ?? ROOT,
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
    ...(options.env ? { env: options.env } : {}),
  });
  if (result.error) {
    throw new Error(`command-failed: ${file} ${args.join(' ')} (${result.error.message})`);
  }
  if (result.status !== 0) {
    process.stderr.write(result.stderr || result.stdout || '');
    throw new Error(`command-failed: ${file} ${args.join(' ')} (exit ${result.status})`);
  }
  return result.stdout.trim();
}

function sha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function checkMinNodeVersion() {
  const parts = process.versions.node.split('.').map((n) => Number(n));
  const [major = 0, minor = 0] = parts;
  if (major < 24 || (major === 24 && minor < 12)) {
    throw new Error(`node >= 24.12.0 is required to package ComputerHistoryHost.app (got ${process.versions.node})`);
  }
}

async function isMachOFile(filePath) {
  const handle = await open(filePath, 'r');
  try {
    const header = Buffer.alloc(4);
    const { bytesRead } = await handle.read(header, 0, 4, 0);
    if (bytesRead < 4) return false;
    return MACHO_MAGICS.has(header.readUInt32BE(0));
  } finally {
    await handle.close();
  }
}

async function walkRegularFiles(dir) {
  const files = [];
  async function visit(current) {
    for (const entry of await readdir(current, { withFileTypes: true })) {
      const fullPath = join(current, entry.name);
      if (entry.isSymbolicLink()) {
        throw new Error(`unexpected-symlink-in-bundle: ${fullPath}`);
      }
      if (entry.isDirectory()) {
        await visit(fullPath);
      } else if (entry.isFile()) {
        files.push(fullPath);
      }
    }
  }
  await visit(dir);
  return files;
}

function xmlEscape(value) {
  return String(value)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
}

function buildInfoPlist({
  shortVersion,
  buildVersion,
  updateChannel,
  sparkleFeedUrl,
  sparkleCanaryFeedUrl,
  sparklePublicEdKey,
  enableAutomaticChecks,
}) {
  const safeShortVersion = xmlEscape(shortVersion);
  const safeBuildVersion = xmlEscape(buildVersion);
  const safeUpdateChannel = xmlEscape(updateChannel);
  const safeFeedUrl = xmlEscape(sparkleFeedUrl);
  const safeCanaryFeedUrl = xmlEscape(sparkleCanaryFeedUrl);
  const lines = [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0">',
    '<dict>',
    '  <key>CFBundleDevelopmentRegion</key>',
    '  <string>en</string>',
    '  <key>CFBundleDisplayName</key>',
    '  <string>Computer History</string>',
    '  <key>CFBundleExecutable</key>',
    '  <string>ComputerHistoryHost</string>',
    '  <key>CFBundleIconFile</key>',
    '  <string>AppIcon</string>',
    '  <key>CFBundleIdentifier</key>',
    `  <string>${BUNDLE_ID}</string>`,
    '  <key>CFBundleInfoDictionaryVersion</key>',
    '  <string>6.0</string>',
    '  <key>CFBundleName</key>',
    '  <string>Computer History</string>',
    '  <key>CFBundlePackageType</key>',
    '  <string>APPL</string>',
    '  <key>CFBundleShortVersionString</key>',
    `  <string>${safeShortVersion}</string>`,
    '  <key>CFBundleVersion</key>',
    `  <string>${safeBuildVersion}</string>`,
    '  <key>LSMinimumSystemVersion</key>',
    '  <string>15.0</string>',
    '  <key>LSUIElement</key>',
    '  <true/>',
    '  <key>NSHighResolutionCapable</key>',
    '  <true/>',
    '  <key>NSAppleEventsUsageDescription</key>',
    '  <string>Computer History inspects browser tabs only when browser capture is explicitly enabled to avoid private browsing windows.</string>',
    '  <key>CHDefaultUpdateChannel</key>',
    `  <string>${safeUpdateChannel}</string>`,
    '  <key>CHCanaryFeedURL</key>',
    `  <string>${safeCanaryFeedUrl}</string>`,
    '  <key>SUFeedURL</key>',
    `  <string>${safeFeedUrl}</string>`,
  ];
  if (sparklePublicEdKey) {
    lines.push('  <key>SUPublicEDKey</key>', `  <string>${xmlEscape(sparklePublicEdKey)}</string>`);
  }
  lines.push(
    '  <key>SUEnableAutomaticChecks</key>',
    enableAutomaticChecks ? '  <true/>' : '  <false/>',
    '  <key>SUScheduledCheckInterval</key>',
    `  <integer>${SPARKLE_WEEKLY_CHECK_INTERVAL}</integer>`,
    '  <key>SUAutomaticallyUpdate</key>',
    '  <false/>',
    '  <key>SUAllowsAutomaticUpdates</key>',
    '  <false/>',
    '</dict>',
    '</plist>',
    '',
  );
  return lines.join('\n');
}

async function findBuildRootFromBinDir(macosPackageDir, swiftBinDir) {
  if (swiftBinDir) {
    let cursor = resolve(swiftBinDir);
    for (let depth = 0; depth < 6; depth++) {
      try {
        const st = await lstat(join(cursor, 'workspace-state.json'));
        if (st.isFile() && !st.isSymbolicLink()) {
          return cursor;
        }
      } catch {
        // Keep climbing toward SwiftPM build root.
      }
      const parent = dirname(cursor);
      if (parent === cursor) break;
      cursor = parent;
    }
  }
  return join(macosPackageDir, '.build');
}

async function resolveSparkleSliceFromXcframework(xcframeworkDir) {
  const sparkleRoot = dirname(xcframeworkDir);
  const slices = await readdir(xcframeworkDir, { withFileTypes: true });
  const macSlices = [];
  for (const slice of slices) {
    if (!slice.isDirectory() || slice.isSymbolicLink() || !slice.name.startsWith('macos')) {
      continue;
    }
    const frameworkDir = join(xcframeworkDir, slice.name, 'Sparkle.framework');
    try {
      const st = await lstat(frameworkDir);
      if (st.isDirectory() && !st.isSymbolicLink()) {
        macSlices.push(frameworkDir);
      }
    } catch {
      continue;
    }
  }
  if (macSlices.length !== 1) {
    throw new Error(`expected exactly 1 macOS Sparkle.framework slice in ${xcframeworkDir}, found ${macSlices.length}`);
  }
  const licensePath = join(sparkleRoot, 'LICENSE');
  const licStat = await lstat(licensePath).catch(() => null);
  if (!licStat || !licStat.isFile() || licStat.isSymbolicLink()) {
    throw new Error(`missing-sparkle-license: expected regular LICENSE file at ${licensePath}`);
  }
  return { frameworkSource: macSlices[0], licensePath };
}

async function resolveSparkleArtifacts(macosPackageDir, swiftBinDir) {
  const buildRoot = await findBuildRootFromBinDir(macosPackageDir, swiftBinDir);

  // Prefer SwiftPM's authoritative workspace-state.json artifact table (immune to stale CI cache dirs
  // and custom SWIFT_BUILD_PATH locations), falling back to artifacts directory scan only if absent.
  try {
    const stateRaw = await readFile(join(buildRoot, 'workspace-state.json'), 'utf8');
    const state = JSON.parse(stateRaw);
    const artifacts = state?.object?.artifacts;
    if (Array.isArray(artifacts)) {
      const sparkleArtifact = artifacts.find(
        (entry) => entry && entry.targetName === 'Sparkle' && typeof entry.path === 'string',
      );
      if (sparkleArtifact) {
        return await resolveSparkleSliceFromXcframework(sparkleArtifact.path);
      }
    }
  } catch (error) {
    if (error.code !== 'ENOENT') {
      throw error;
    }
  }

  const artifactsRoot = join(buildRoot, 'artifacts');
  const matches = [];
  for (const pkgEntry of await readdir(artifactsRoot, { withFileTypes: true })) {
    if (!pkgEntry.isDirectory() || pkgEntry.isSymbolicLink() || pkgEntry.name === 'extract') {
      continue;
    }
    const xcframeworkDir = join(artifactsRoot, pkgEntry.name, 'Sparkle', 'Sparkle.xcframework');
    try {
      const st = await lstat(xcframeworkDir);
      if (st.isDirectory() && !st.isSymbolicLink()) {
        matches.push(await resolveSparkleSliceFromXcframework(xcframeworkDir));
      }
    } catch {
      continue;
    }
  }
  if (matches.length !== 1) {
    throw new Error(`expected exactly 1 Sparkle.framework slice under ${artifactsRoot}, found ${matches.length}`);
  }
  return matches[0];
}

async function stripGroupWorldWriteBitsRecursively(rootDir) {
  async function visit(current) {
    const st = await lstat(current);
    if (st.isSymbolicLink()) return;
    const sanitizedMode = st.mode & ~0o022 & 0o7777;
    if (sanitizedMode !== (st.mode & 0o7777)) {
      await chmod(current, sanitizedMode);
    }
    if (st.isDirectory()) {
      for (const entry of await readdir(current, { withFileTypes: true })) {
        await visit(join(current, entry.name));
      }
    }
  }
  await visit(rootDir);
}

async function signSparkleFrameworkInsideOut(sparkleFrameworkDir, plan) {
  const versionsB = join(sparkleFrameworkDir, 'Versions', 'B');
  const mainFrameworkBinary = join(versionsB, 'Sparkle');

  // 1. Sign standalone Mach-O helpers inside Versions/B (such as Autoupdate) without --identifier
  // or --entitlements so Autoupdate's upstream ad-hoc application-identifier entitlement is stripped
  // cleanly while XPC/app bundles below derive identifiers from their own Info.plist files.
  for (const searchDir of [versionsB, join(versionsB, 'Resources')]) {
    let entries = [];
    try {
      entries = await readdir(searchDir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
      if (entry.isSymbolicLink() || !entry.isFile()) continue;
      const fullPath = join(searchDir, entry.name);
      if (fullPath === mainFrameworkBinary) continue;
      if (await isMachOFile(fullPath)) {
        codesignBinary(fullPath, plan, { identifier: undefined, entitlementsPath: undefined });
      }
    }
  }

  // 2. Sign nested XPC services (Downloader.xpc, Installer.xpc).
  const xpcDir = join(versionsB, 'XPCServices');
  try {
    const xpcEntries = await readdir(xpcDir, { withFileTypes: true });
    for (const entry of xpcEntries.sort((a, b) => a.name.localeCompare(b.name))) {
      if (entry.isSymbolicLink() || !entry.isDirectory() || !entry.name.endsWith('.xpc')) continue;
      codesignBinary(join(xpcDir, entry.name), plan, { identifier: undefined, entitlementsPath: undefined });
    }
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }

  // 3. Sign nested helper apps (Updater.app).
  for (const searchDir of [versionsB, join(versionsB, 'Resources')]) {
    let entries = [];
    try {
      entries = await readdir(searchDir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
      if (entry.isSymbolicLink() || !entry.isDirectory() || !entry.name.endsWith('.app')) continue;
      codesignBinary(join(searchDir, entry.name), plan, { identifier: undefined, entitlementsPath: undefined });
    }
  }

  // 4. Sign the framework bundle itself.
  codesignBinary(sparkleFrameworkDir, plan, { identifier: undefined, entitlementsPath: undefined });
}

function inspectCodesignDetails(targetPath) {
  const res = spawnSync('/usr/bin/codesign', ['-dvv', targetPath], {
    cwd: ROOT,
    encoding: 'utf8',
    maxBuffer: 4 * 1024 * 1024,
  });
  if (res.status !== 0) {
    throw new Error(`codesign-inspect-failed: ${targetPath} (${res.stderr || res.stdout})`);
  }
  return `${res.stdout || ''}\n${res.stderr || ''}`;
}

async function verifySparkleFramework(appPath, sparkleFrameworkDir, plan) {
  const frameworksDir = dirname(sparkleFrameworkDir);
  for (const dir of [frameworksDir, sparkleFrameworkDir]) {
    const st = await lstat(dir);
    if (st.isSymbolicLink() || !st.isDirectory() || (st.mode & 0o022) !== 0) {
      throw new Error(`unsafe-framework-dir: ${dir}`);
    }
  }

  const realFrameworkRoot = await realpath(sparkleFrameworkDir);
  async function visit(current) {
    for (const entry of await readdir(current, { withFileTypes: true })) {
      const fullPath = join(current, entry.name);
      if (entry.isSymbolicLink()) {
        const resolvedTarget = await realpath(fullPath);
        if (resolvedTarget !== realFrameworkRoot && !resolvedTarget.startsWith(`${realFrameworkRoot}/`)) {
          throw new Error(`symlink-escapes-framework: ${fullPath} -> ${resolvedTarget}`);
        }
        continue;
      }
      const st = await lstat(fullPath);
      if ((st.mode & 0o022) !== 0) {
        throw new Error(`unsafe-framework-permissions: ${fullPath}`);
      }
      if (entry.isDirectory()) {
        await visit(fullPath);
      }
    }
  }
  await visit(sparkleFrameworkDir);

  const versionsB = join(sparkleFrameworkDir, 'Versions', 'B');
  const autoupdateBin = join(versionsB, 'Autoupdate');
  const updaterApp = join(versionsB, 'Updater.app');
  const downloaderXpc = join(versionsB, 'XPCServices', 'Downloader.xpc');
  const installerXpc = join(versionsB, 'XPCServices', 'Installer.xpc');

  for (const requiredBin of [
    join(versionsB, 'Sparkle'),
    autoupdateBin,
    join(updaterApp, 'Contents', 'MacOS', 'Updater'),
    join(downloaderXpc, 'Contents', 'MacOS', 'Downloader'),
    join(installerXpc, 'Contents', 'MacOS', 'Installer'),
  ]) {
    if (!(await isMachOFile(requiredBin))) {
      throw new Error(`missing-or-invalid-sparkle-binary: ${requiredBin}`);
    }
  }

  runTool('/usr/bin/codesign', ['--verify', '--deep', '--strict', '--verbose=2', sparkleFrameworkDir]);

  // Confirm Autoupdate does not retain Sparkle's upstream ad-hoc application-identifier entitlement.
  const autoupdateEntitlements = spawnSync('/usr/bin/codesign', ['-d', '--entitlements', '-', '--xml', autoupdateBin], {
    cwd: ROOT,
    encoding: 'utf8',
    maxBuffer: 4 * 1024 * 1024,
  });
  if (autoupdateEntitlements.status === 0 && autoupdateEntitlements.stdout.includes('com.apple.application-identifier')) {
    throw new Error(`sparkle-autoupdate-unexpected-application-identifier: ${autoupdateBin}`);
  }

  if (plan.mode === 'certificate') {
    const outerDetails = inspectCodesignDetails(appPath);
    const outerTeamMatch = /^TeamIdentifier=([^\r\n]+)$/m.exec(outerDetails);
    const expectedTeam = outerTeamMatch ? outerTeamMatch[1].trim() : null;
    if (!expectedTeam || expectedTeam === 'not set') {
      throw new Error(`outer-app-missing-team-identifier: ${appPath}`);
    }
    for (const target of [autoupdateBin, downloaderXpc, installerXpc, updaterApp, sparkleFrameworkDir]) {
      const details = inspectCodesignDetails(target);
      if (!/^CodeDirectory\b.*\bflags=.*\(runtime\)/m.test(details)) {
        throw new Error(`sparkle-component-missing-hardened-runtime: ${target}`);
      }
      const teamMatch = /^TeamIdentifier=([^\r\n]+)$/m.exec(details);
      if (!teamMatch || teamMatch[1].trim() !== expectedTeam) {
        throw new Error(`sparkle-component-team-mismatch: ${target}`);
      }
      if (plan.useTimestamp && !/^Timestamp=/m.test(details)) {
        throw new Error(`sparkle-component-missing-timestamp: ${target}`);
      }
    }
  }

  const hostExe = join(appPath, 'Contents', 'MacOS', 'ComputerHistoryHost');
  const linkedLibs = runTool('/usr/bin/otool', ['-L', hostExe]);
  if (!linkedLibs.includes('@rpath/Sparkle.framework/Versions/B/Sparkle')) {
    throw new Error('host-missing-sparkle-link: expected @rpath/Sparkle.framework/Versions/B/Sparkle');
  }
  const loadCommands = runTool('/usr/bin/otool', ['-l', hostExe]);
  if (!loadCommands.includes('@executable_path/../Frameworks')) {
    throw new Error('host-missing-frameworks-rpath: expected @executable_path/../Frameworks');
  }
}

function buildNodeEntitlementsPlist() {
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0">',
    '<dict>',
    '  <key>com.apple.security.cs.allow-jit</key>',
    '  <true/>',
    '  <key>com.apple.security.cs.allow-unsigned-executable-memory</key>',
    '  <true/>',
    '</dict>',
    '</plist>',
    '',
  ].join('\n');
}

function buildEmptyEntitlementsPlist() {
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0">',
    '<dict/>',
    '</plist>',
    '',
  ].join('\n');
}

function codesignBinary(targetPath, plan, { identifier, entitlementsPath }) {
  const args = ['--force'];
  if (plan.mode === 'certificate') {
    args.push('--options', 'runtime');
    if (plan.useTimestamp) {
      args.push('--timestamp');
    }
    if (entitlementsPath) {
      args.push('--entitlements', entitlementsPath);
    }
  }
  if (identifier) {
    args.push('--identifier', identifier);
  }
  args.push('--sign', plan.identity, targetPath);
  runTool('/usr/bin/codesign', args);
}

async function verifyBundleContents(appPath, stageRoot, signingPlan) {
  runTool('/usr/bin/codesign', ['--verify', '--deep', '--strict', '--verbose=2', appPath]);

  const contentsDir = join(appPath, 'Contents');
  const resourcesFiles = await walkRegularFiles(join(contentsDir, 'Resources'));
  for (const file of resourcesFiles) {
    if (await isMachOFile(file)) {
      throw new Error(`macho-forbidden-in-resources: ${file}`);
    }
  }

  for (const codeDir of ['MacOS', 'Helpers', 'PlugIns']) {
    const files = await walkRegularFiles(join(contentsDir, codeDir));
    assert.ok(files.length > 0, `expected Mach-O files in Contents/${codeDir}`);
    for (const file of files) {
      const st = await lstat(file);
      if ((st.mode & 0o022) !== 0) {
        throw new Error(`unsafe-code-permissions: ${file}`);
      }
      if (!(await isMachOFile(file))) {
        throw new Error(`non-macho-forbidden-in-${codeDir}: ${file}`);
      }
    }
  }

  await verifySparkleFramework(appPath, join(contentsDir, 'Frameworks', 'Sparkle.framework'), signingPlan);

  const hostExe = join(contentsDir, 'MacOS', 'ComputerHistoryHost');
  const layoutOut = runTool(hostExe, ['--print-layout']);
  const layout = JSON.parse(layoutOut);
  assert.equal(layout.bundleRoot, appPath);
  assert.equal(layout.frameworksDir, join(contentsDir, 'Frameworks'));
  assert.equal(layout.sparkleFrameworkPath, join(contentsDir, 'Frameworks', 'Sparkle.framework'));
  assert.equal(layout.nodeExecutablePath, join(contentsDir, 'Helpers', 'node'));
  assert.equal(layout.nativeBinDir, join(contentsDir, 'Helpers'));
  assert.equal(layout.nativeManifestDir, join(contentsDir, 'Resources', 'manifests'));
  assert.equal(layout.storageLockPath, join(contentsDir, 'PlugIns', 'computer-history-storage-lock.node'));
  assert.equal(layout.storageLockManifestPath, join(contentsDir, 'Resources', 'manifests', 'storage-lock.manifest.json'));
  assert.equal(layout.cliScriptPath, join(contentsDir, 'Resources', 'runtime', 'dist', 'server', 'cli.js'));

  const smokeLockFile = join(stageRoot, 'smoke.lock');
  const storageLockUrl = pathToFileURL(join(contentsDir, 'Resources', 'runtime', 'dist', 'storage', 'storage-lock.js')).href;
  const binariesUrl = pathToFileURL(join(contentsDir, 'Resources', 'runtime', 'dist', 'host', 'service', 'binaries.js')).href;
  const smokeScript = `
    import assert from 'node:assert/strict';
    import { acquireStorageLock, loadNativeStorageLock } from ${JSON.stringify(storageLockUrl)};
    import { verifyNativeBinary } from ${JSON.stringify(binariesUrl)};
    const nativeLock = await loadNativeStorageLock();
    assert.equal(typeof nativeLock.tryLock, 'function');
    const lock = await acquireStorageLock(${JSON.stringify(smokeLockFile)});
    await lock.release();
    const collector = await verifyNativeBinary(${JSON.stringify(layout.collectorExecutablePath)}, 'computer-history-collector');
    const keyStore = await verifyNativeBinary(${JSON.stringify(layout.keyStoreExecutablePath)}, 'computer-history-key-store');
    console.log(JSON.stringify({ ok: true, collectorSha256: collector.sha256, keyStoreSha256: keyStore.sha256 }));
  `;
  const smokeOut = runTool(layout.nodeExecutablePath, ['--input-type=module', '-e', smokeScript], {
    cwd: stageRoot,
    env: {
      PATH: '/usr/bin:/bin:/usr/sbin:/sbin',
      HOME: homedir(),
      TMPDIR: stageRoot,
      COMPUTER_HISTORY_NATIVE_BIN_DIR: layout.nativeBinDir,
      COMPUTER_HISTORY_NATIVE_MANIFEST_DIR: layout.nativeManifestDir,
      COMPUTER_HISTORY_STORAGE_LOCK_PATH: layout.storageLockPath,
      COMPUTER_HISTORY_STORAGE_LOCK_MANIFEST_PATH: layout.storageLockManifestPath,
    },
  });
  const smokeParsed = JSON.parse(smokeOut);
  assert.equal(smokeParsed.ok, true);
  return { layout, smokeParsed };
}

async function copyAppAtomically(sourceApp, destApp) {
  if (!destApp.endsWith('.app')) {
    throw new Error(`destination must end with .app: ${destApp}`);
  }
  const destParent = dirname(destApp);
  await mkdir(destParent, { recursive: true, mode: 0o755 });
  const realParent = await realpath(destParent);
  const resolvedDest = join(realParent, basename(destApp));

  // Protect live workspace dist/ and native-bin/ from accidental target misuse.
  const realRoot = await realpath(ROOT);
  for (const protectedDir of [join(realRoot, 'dist'), join(realRoot, 'native-bin')]) {
    if (resolvedDest === protectedDir || resolvedDest.startsWith(`${protectedDir}/`)) {
      throw new Error(`refusing-to-write-inside-protected-workspace-dir: ${resolvedDest}`);
    }
  }

  const stagingDest = join(realParent, `.${basename(destApp)}.staging.${process.pid}.${Date.now()}`);
  const backupDest = join(realParent, `.${basename(destApp)}.backup.${process.pid}.${Date.now()}`);
  let movedExisting = false;

  try {
    runTool('/usr/bin/ditto', [sourceApp, stagingDest]);
    try {
      await lstat(resolvedDest);
      await rename(resolvedDest, backupDest);
      movedExisting = true;
    } catch (err) {
      if (err.code !== 'ENOENT') throw err;
    }
    await rename(stagingDest, resolvedDest);
    if (movedExisting) {
      await rm(backupDest, { recursive: true, force: true });
    }
    runTool('/usr/bin/codesign', ['--verify', '--deep', '--strict', '--verbose=2', resolvedDest]);
    return resolvedDest;
  } catch (err) {
    if (movedExisting) {
      await rm(resolvedDest, { recursive: true, force: true }).catch(() => {});
      await rename(backupDest, resolvedDest).catch(() => {});
    }
    await rm(stagingDest, { recursive: true, force: true }).catch(() => {});
    throw err;
  }
}

async function withSwiftBuildLock(macosPackageDir, fn) {
  const realTmp = await realpath(tmpdir());
  const realPkgDir = await realpath(macosPackageDir);
  const lockDir = join(realTmp, `ch-swiftpm-build-${sha256(Buffer.from(realPkgDir)).slice(0, 16)}.lock`);
  const pidFile = join(lockDir, 'pid');
  const deadline = Date.now() + 180_000;

  while (true) {
    try {
      await mkdir(lockDir, { mode: 0o700 });
      await writeFile(pidFile, `${process.pid}\n`, { encoding: 'utf8', mode: 0o600 });
      break;
    } catch (error) {
      if (error.code !== 'EEXIST') throw error;
      // Reap stale lock directory only if the recorded owner PID no longer exists.
      try {
        const ownerRaw = (await readFile(pidFile, 'utf8')).trim();
        const ownerPid = Number(ownerRaw);
        if (Number.isInteger(ownerPid) && ownerPid > 1) {
          let alive = true;
          try {
            process.kill(ownerPid, 0);
          } catch (killErr) {
            if (killErr.code === 'ESRCH') alive = false;
          }
          if (!alive) {
            await rm(lockDir, { recursive: true, force: true }).catch(() => {});
            continue;
          }
        }
      } catch {
        // Owner may still be writing pid file; wait briefly.
      }
      if (Date.now() >= deadline) {
        throw new Error(`swift-build-lock-timeout: timed out waiting for ${lockDir}`);
      }
      await new Promise((r) => setTimeout(r, 150));
    }
  }

  try {
    return await fn();
  } finally {
    await rm(lockDir, { recursive: true, force: true }).catch(() => {});
  }
}

export async function buildMacosApp(rawArgs = process.argv.slice(2), options = {}) {
  const { silent = false, env = process.env } = options;
  if (process.platform !== 'darwin') {
    throw new Error(`build-macos-app is only supported on macOS (got ${process.platform})`);
  }
  checkMinNodeVersion();
  const args = parseCliArgs(rawArgs, env);
  const pkgJson = JSON.parse(await readFile(join(ROOT, 'package.json'), 'utf8'));
  const signingPlan = resolveSigningPlan(args.sign, args.noTimestamp);

  // Preflight schema & locale invariants without mutating workspace artifacts.
  runTool(process.execPath, ['scripts/generate-protocol.mjs', '--check']);
  runTool(process.execPath, ['scripts/generate-policy.mjs', '--check']);
  runTool(process.execPath, ['scripts/sync-client-locales.mjs', '--check']);

  const realTmp = await realpath(tmpdir());
  const stageRoot = await mkdtemp(join(realTmp, 'ch-macos-app-stage-'));
  try {
    const stagedApp = join(stageRoot, APP_NAME);
    const contentsDir = join(stagedApp, 'Contents');
    const macOSDir = join(contentsDir, 'MacOS');
    const frameworksDir = join(contentsDir, 'Frameworks');
    const helpersDir = join(contentsDir, 'Helpers');
    const plugInsDir = join(contentsDir, 'PlugIns');
    const resourcesDir = join(contentsDir, 'Resources');
    const manifestsDir = join(resourcesDir, 'manifests');
    const runtimeRoot = join(resourcesDir, 'runtime');
    const runtimeDist = join(runtimeRoot, 'dist');

    for (const dir of [stagedApp, contentsDir, macOSDir, frameworksDir, helpersDir, plugInsDir, resourcesDir, manifestsDir, runtimeRoot, runtimeDist]) {
      await mkdir(dir, { recursive: true, mode: 0o755 });
      await chmod(dir, 0o755);
    }

    // 1. Compile TypeScript server/host/storage runtime directly into staging (never touching workspace dist/).
    runTool(process.execPath, [
      'node_modules/typescript/bin/tsc',
      '-p',
      'tsconfig.build.json',
      '--declaration',
      'false',
      '--outDir',
      runtimeDist,
    ]);
    await cp(
      join(ROOT, 'src/shared/protocol/wire.schema.json'),
      join(runtimeDist, 'shared/protocol/wire.schema.json'),
    );
    await cp(
      join(ROOT, 'src/shared/protocol/schema-source.mjs'),
      join(runtimeDist, 'shared/protocol/schema-source.mjs'),
    );
    await chmod(runtimeDist, 0o755);
    await chmod(join(runtimeDist, 'server'), 0o755);
    await chmod(join(runtimeDist, 'server/cli.js'), 0o755);
    await writeFile(
      join(runtimeRoot, 'package.json'),
      JSON.stringify({ name: 'computer-history-mcp-runtime', private: true, type: 'module' }, null, 2) + '\n',
      { encoding: 'utf8', mode: 0o644 },
    );
    await chmod(join(runtimeRoot, 'package.json'), 0o644);
    runTool(process.execPath, ['--check', join(runtimeDist, 'server/cli.js')]);

    // 2. Build Web Control Panel directly into staging runtime/dist/web.
    runTool(process.execPath, ['scripts/build-client.mjs', '--out-dir', join(runtimeDist, 'web')]);

    // 3. Copy static runtime assets and notices.
    await cp(join(ROOT, 'layout-guides'), join(runtimeRoot, 'layout-guides'), { recursive: true });
    await cp(join(ROOT, 'icon.svg'), join(runtimeRoot, 'icon.svg'));
    await cp(join(runtimeDist, 'web/THIRD_PARTY_NOTICES.txt'), join(runtimeRoot, 'THIRD_PARTY_NOTICES.txt'));
    await cp(join(ROOT, 'native/storage-lock/LICENSE.node'), join(runtimeRoot, 'LICENSE.node'));

    // 4. Build N-API storage-lock addon into isolated stage dir (never touching workspace native-bin/).
    const lockBuildDir = join(stageRoot, 'storage-lock-out');
    await mkdir(lockBuildDir, { recursive: true, mode: 0o700 });
    runTool(process.execPath, ['scripts/build-storage-lock.mjs', '--out-dir', lockBuildDir]);
    const rawLockManifest = JSON.parse(await readFile(join(lockBuildDir, 'storage-lock.manifest.json'), 'utf8'));
    const stagedLockAddon = join(plugInsDir, 'computer-history-storage-lock.node');
    await cp(join(lockBuildDir, 'computer-history-storage-lock.node'), stagedLockAddon);
    await chmod(stagedLockAddon, 0o644);

    // 5. Build Swift release binaries in SwiftPM .build/release and copy into staging bundle
    // under a cross-process lock so parallel test workers cannot race on native/macos/.build.
    const stagedHostExe = join(macOSDir, 'ComputerHistoryHost');
    const stagedCollector = join(helpersDir, 'computer-history-collector');
    const stagedKeyStore = join(helpersDir, 'computer-history-key-store');
    const stagedSparkleFramework = join(frameworksDir, 'Sparkle.framework');
    const swiftBinDir = await withSwiftBuildLock(join(ROOT, 'native', 'macos'), async () => {
      const swiftProducts = ['ComputerHistoryHost', 'computer-history-collector', 'computer-history-key-store'];
      for (const product of swiftProducts) {
        runTool('swift', ['build', '--package-path', 'native/macos', '-c', 'release', '--product', product]);
      }
      const binDir = runTool('swift', ['build', '--package-path', 'native/macos', '-c', 'release', '--show-bin-path']);

      await cp(join(binDir, 'ComputerHistoryHost'), stagedHostExe);
      await cp(join(binDir, 'computer-history-collector'), stagedCollector);
      await cp(join(binDir, 'computer-history-key-store'), stagedKeyStore);
      await chmod(stagedHostExe, 0o755);
      await chmod(stagedCollector, 0o755);
      await chmod(stagedKeyStore, 0o755);

      // 5b. Embed Sparkle.framework via ditto BEFORE executing stagedHostExe (--render-iconset)
      // so @executable_path/../Frameworks/Sparkle.framework resolves at build time.
      const sparkleArtifacts = await resolveSparkleArtifacts(join(ROOT, 'native', 'macos'), binDir);
      runTool('/usr/bin/ditto', [sparkleArtifacts.frameworkSource, stagedSparkleFramework]);
      await stripGroupWorldWriteBitsRecursively(stagedSparkleFramework);
      const existingNotices = await readFile(join(runtimeRoot, 'THIRD_PARTY_NOTICES.txt'), 'utf8');
      const sparkleLicense = (await readFile(sparkleArtifacts.licensePath, 'utf8')).trim();
      await writeFile(
        join(runtimeRoot, 'THIRD_PARTY_NOTICES.txt'),
        `${existingNotices.trimEnd()}\n\n================================================================================\nSparkle (https://sparkle-project.org)\n================================================================================\n\n${sparkleLicense}\n`,
        { encoding: 'utf8', mode: 0o644 },
      );
      return binDir;
    });

    // 6. Bundle self-contained Node runtime and verify it links only Apple system libraries.
    const realNodePath = await realpath(process.execPath);
    const stagedNode = join(helpersDir, 'node');
    await cp(realNodePath, stagedNode);
    await chmod(stagedNode, 0o755);
    const otoolOut = runTool('/usr/bin/otool', ['-L', stagedNode]);
    const disallowedDylibs = findDisallowedNodeDylibs(otoolOut);
    if (disallowedDylibs.length > 0) {
      throw new Error(
        `node-runtime-not-self-contained: ${realNodePath} links non-system dylibs (${disallowedDylibs.join(', ')}). Use an official standalone Node.js binary instead of Homebrew dynamically linked Node.`,
      );
    }

    // 7. Render AppIcon.icns from icon.svg via headless ComputerHistoryHost --render-iconset + iconutil.
    const iconsetDir = join(stageRoot, 'AppIcon.iconset');
    runTool(stagedHostExe, ['--render-iconset', join(ROOT, 'icon.svg'), iconsetDir]);
    const stagedIcns = join(resourcesDir, 'AppIcon.icns');
    runTool('/usr/bin/iconutil', ['-c', 'icns', iconsetDir, '-o', stagedIcns]);
    await chmod(stagedIcns, 0o644);

    // 8. Write and lint Info.plist.
    const infoPlistPath = join(contentsDir, 'Info.plist');
    const shortVersion = args.shortVersion || pkgJson.version;
    const buildVersion = args.buildVersion || deriveDefaultBuildVersion(shortVersion);
    // Enable automatic update checks only for Developer ID / explicit release certificate builds
    // (never for ad-hoc or local Apple Development builds).
    const enableAutomaticChecks =
      signingPlan.mode === 'certificate' &&
      signingPlan.kind !== 'apple-development' &&
      Boolean(args.sparklePublicEdKey);
    await writeFile(
      infoPlistPath,
      buildInfoPlist({
        shortVersion,
        buildVersion,
        updateChannel: args.channel,
        sparkleFeedUrl: args.sparkleFeedUrl,
        sparkleCanaryFeedUrl: args.sparkleCanaryFeedUrl,
        sparklePublicEdKey: args.sparklePublicEdKey,
        enableAutomaticChecks,
      }),
      { encoding: 'utf8', mode: 0o644 },
    );
    await chmod(infoPlistPath, 0o644);
    runTool('/usr/bin/plutil', ['-lint', infoPlistPath]);

    // 9. Strip inherited xattrs before code signing.
    runTool('/usr/bin/xattr', ['-cr', stagedApp]);

    // 10. Strict inner-to-outer code signing order.
    const nodeEntitlementsPath = join(stageRoot, 'node-entitlements.plist');
    const emptyEntitlementsPath = join(stageRoot, 'empty-entitlements.plist');
    await writeFile(nodeEntitlementsPath, buildNodeEntitlementsPlist(), { encoding: 'utf8', mode: 0o600 });
    await writeFile(emptyEntitlementsPath, buildEmptyEntitlementsPlist(), { encoding: 'utf8', mode: 0o600 });

    await signSparkleFrameworkInsideOut(stagedSparkleFramework, signingPlan);

    codesignBinary(stagedLockAddon, signingPlan, {
      identifier: 'com.computer-history.mcp.storage-lock',
      entitlementsPath: emptyEntitlementsPath,
    });
    codesignBinary(stagedCollector, signingPlan, {
      identifier: 'com.computer-history.mcp.collector',
      entitlementsPath: emptyEntitlementsPath,
    });
    codesignBinary(stagedKeyStore, signingPlan, {
      identifier: 'com.computer-history.mcp.key-store',
      entitlementsPath: emptyEntitlementsPath,
    });
    codesignBinary(stagedNode, signingPlan, {
      identifier: 'com.computer-history.mcp.node',
      entitlementsPath: nodeEntitlementsPath,
    });

    // 11. Compute post-sign SHA-256 manifests from the ALREADY-SIGNED Mach-O binaries.
    const nativeManifest = {
      version: 1,
      platform: 'darwin',
      arch: process.arch,
      protocolVersion: 1,
      signing: signingPlan.mode === 'certificate' ? 'developer-signed' : 'ad-hoc-signed',
      files: {
        'computer-history-collector': { sha256: sha256(await readFile(stagedCollector)) },
        'computer-history-key-store': { sha256: sha256(await readFile(stagedKeyStore)) },
      },
    };
    const lockManifest = {
      ...rawLockManifest,
      sha256: sha256(await readFile(stagedLockAddon)),
    };

    const stagedNativeManifest = join(manifestsDir, 'manifest.json');
    const stagedLockManifest = join(manifestsDir, 'storage-lock.manifest.json');
    await writeFile(stagedNativeManifest, JSON.stringify(nativeManifest, null, 2) + '\n', { mode: 0o644 });
    await writeFile(stagedLockManifest, JSON.stringify(lockManifest, null, 2) + '\n', { mode: 0o644 });
    await chmod(stagedNativeManifest, 0o644);
    await chmod(stagedLockManifest, 0o644);

    // 12. Sign outer ComputerHistoryHost.app sealing Info.plist, Resources/manifests/**, and runtime/**.
    codesignBinary(stagedApp, signingPlan, {
      identifier: undefined,
      entitlementsPath: emptyEntitlementsPath,
    });

    // 13. Run full built-in bundle verification before moving out of staging.
    const verification = await verifyBundleContents(stagedApp, stageRoot, signingPlan);

    const targets = [];
    if (args.outPath) {
      targets.push(await copyAppAtomically(stagedApp, args.outPath));
    }
    if (args.install) {
      const installTarget = join(homedir(), 'Applications', APP_NAME);
      targets.push(await copyAppAtomically(stagedApp, installTarget));
    }
    if (targets.length === 0) {
      const defaultOut = join(realTmp, 'computer-history-macos-app-dist', APP_NAME);
      targets.push(await copyAppAtomically(stagedApp, defaultOut));
    }

    const summary = {
      ok: true,
      bundleId: BUNDLE_ID,
      version: shortVersion,
      shortVersion,
      buildVersion,
      channel: args.channel,
      sparkleFeedUrl: args.sparkleFeedUrl,
      sparkleCanaryFeedUrl: args.sparkleCanaryFeedUrl,
      arch: process.arch,
      nodeVersion: process.versions.node,
      signingMode: signingPlan.mode,
      signingKind: signingPlan.kind,
      timestamped: signingPlan.useTimestamp,
      swiftBinDir,
      outputs: targets,
      collectorSha256: verification.smokeParsed.collectorSha256,
      keyStoreSha256: verification.smokeParsed.keyStoreSha256,
    };

    if (!silent) {
      if (args.printResultJson) {
        console.log(JSON.stringify(summary));
      } else {
        console.log(
          `Built and verified ${APP_NAME} (${summary.signingMode}/${summary.signingKind}, node v${summary.nodeVersion}) -> ${targets.join(', ')}`,
        );
        if (signingPlan.multipleCandidates) {
          console.log(
            `Note: ${signingPlan.candidateCount} matching signing identities found; selected the first. Set COMPUTER_HISTORY_CODESIGN_IDENTITY or --sign to override.`,
          );
        }
      }
    }
    return summary;
  } finally {
    await rm(stageRoot, { recursive: true, force: true });
  }
}

const isEntrypoint = process.argv[1] && resolve(fileURLToPath(import.meta.url)) === resolve(process.argv[1]);
if (isEntrypoint) {
  await buildMacosApp(process.argv.slice(2));
}
