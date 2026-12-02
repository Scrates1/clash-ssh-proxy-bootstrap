import { readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

export const REPO_SLUG = 'Scrates1/clash-ssh-proxy-bootstrap'
export const SEMVER_RE = /^\d+\.\d+\.\d+$/
export const RELEASE_TAG_RE = /^v(\d+\.\d+\.\d+)(?:-rc\.([1-9]\d*))?$/
export const CHANGELOG_PLACEHOLDER_MARKER = 'TODO: Summarize user-facing changes before merging this release PR.'

const VERSION_PLACEHOLDER_PATTERNS = [
  /\bTODO\b/i,
  /\bTBD\b/i,
  /Fill in release notes/i,
]

function normalizeNewlines(text) {
  return String(text).replace(/\r\n/g, '\n')
}

export function parseReleaseTag(tag) {
  const trimmed = String(tag ?? '').trim()
  const match = RELEASE_TAG_RE.exec(trimmed)
  if (!match) {
    throw new Error(
      `Invalid release tag '${trimmed}'. Expected 'vX.Y.Z' (stable) or 'vX.Y.Z-rc.N' (pre-release, N >= 1).`,
    )
  }
  const baseVersion = match[1]
  const rcNumber = match[2] ? Number.parseInt(match[2], 10) : null
  const isPrerelease = rcNumber !== null
  const releaseVersion = isPrerelease ? `${baseVersion}-rc.${rcNumber}` : baseVersion
  const title = isPrerelease
    ? `Clash SSH Proxy Manager ${releaseVersion} (Pre-release)`
    : `Clash SSH Proxy Manager ${releaseVersion}`

  return {
    tag: trimmed,
    baseVersion,
    rcNumber,
    isPrerelease,
    releaseVersion,
    title,
  }
}

export function extractChangelogSection(changelogText, baseVersion) {
  const normalized = normalizeNewlines(changelogText)
  const lines = normalized.split('\n')
  const headingRe = new RegExp(
    `^##\\s+${baseVersion.replace(/\./g, '\\.')}\\s+-\\s+(\\d{4}-\\d{2}-\\d{2})\\s*$`,
  )

  let startIndex = -1
  let heading = ''
  let date = ''
  for (let i = 0; i < lines.length; i += 1) {
    const match = headingRe.exec(lines[i])
    if (match) {
      startIndex = i
      heading = lines[i].trim()
      date = match[1]
      break
    }
  }

  if (startIndex === -1) {
    return null
  }

  let endIndex = lines.length
  for (let i = startIndex + 1; i < lines.length; i += 1) {
    if (/^##\s+/.test(lines[i])) {
      endIndex = i
      break
    }
  }

  const body = lines
    .slice(startIndex + 1, endIndex)
    .join('\n')
    .trim()

  return { heading, date, body }
}

export function validateChangelogBody(body) {
  const errors = []
  const trimmed = String(body ?? '').trim()
  if (!trimmed) {
    errors.push('CHANGELOG.md section for this version is empty.')
    return errors
  }
  if (!/^\s*[-*]\s+\S+/m.test(trimmed)) {
    errors.push('CHANGELOG.md section must contain at least one bullet point describing changes.')
  }
  for (const pattern of VERSION_PLACEHOLDER_PATTERNS) {
    if (pattern.test(trimmed)) {
      errors.push(`CHANGELOG.md section still contains placeholder text matching ${pattern}.`)
      break
    }
  }
  return errors
}

export function formatGitHubReleaseNotes({
  baseVersion,
  releaseVersion,
  isPrerelease,
  changelogBody,
  repoSlug = REPO_SLUG,
}) {
  const parts = []
  if (isPrerelease) {
    parts.push(
      `> [!WARNING]`,
      `> This is a **pre-release candidate** (\`v${releaseVersion}\`) for validation and Windows smoke testing before \`v${baseVersion}\`. Stable in-app auto-update checks ignore pre-releases.`,
      '',
    )
  }

  parts.push(`## What's Changed in ${releaseVersion}`, '', changelogBody.trim(), '')
  parts.push(
    '## Verification',
    '',
    `- Verify the downloaded archive against \`clash-ssh-proxy-bootstrap-${releaseVersion}.zip.sha256\`.`,
    `- Full release history: [CHANGELOG.md](https://github.com/${repoSlug}/blob/v${releaseVersion}/CHANGELOG.md).`,
    '',
  )

  return parts.join('\n')
}

function readUtf8(repoRoot, relativePath) {
  return readFileSync(join(repoRoot, relativePath), 'utf8')
}

export function verifyReleaseMetadata(repoRoot, options = {}) {
  const errors = []
  const expectedTag = options.tag ? String(options.tag).trim() : ''

  let releaseInfo = null
  if (expectedTag) {
    try {
      releaseInfo = parseReleaseTag(expectedTag)
    } catch (error) {
      errors.push(error instanceof Error ? error.message : String(error))
    }
  }

  const version = readUtf8(repoRoot, 'VERSION').trim()
  if (!SEMVER_RE.test(version)) {
    errors.push(`VERSION must match X.Y.Z, found '${version}'.`)
  }

  if (releaseInfo && releaseInfo.baseVersion !== version) {
    errors.push(
      `Tag '${releaseInfo.tag}' targets base version '${releaseInfo.baseVersion}', but VERSION is '${version}'.`,
    )
  }

  const pkg = JSON.parse(readUtf8(repoRoot, 'web/package.json'))
  if (pkg.version !== version) {
    errors.push(`web/package.json version '${pkg.version}' does not match VERSION '${version}'.`)
  }

  const lock = JSON.parse(readUtf8(repoRoot, 'web/package-lock.json'))
  if (lock.version !== version) {
    errors.push(`web/package-lock.json version '${lock.version}' does not match VERSION '${version}'.`)
  }
  const rootPkgVersion = lock.packages && lock.packages[''] ? lock.packages[''].version : undefined
  if (rootPkgVersion !== version) {
    errors.push(
      `web/package-lock.json packages[""].version '${rootPkgVersion}' does not match VERSION '${version}'.`,
    )
  }

  const expectedZipUrl = `https://github.com/${REPO_SLUG}/releases/download/v${version}/clash-ssh-proxy-bootstrap-${version}.zip`
  for (const readmePath of ['README.md', 'README.zh-CN.md']) {
    const content = readUtf8(repoRoot, readmePath)
    const downloadUrls = content.match(
      /https:\/\/github\.com\/Scrates1\/clash-ssh-proxy-bootstrap\/releases\/download\/v[^\s")]+/g,
    ) ?? []
    if (downloadUrls.length < 2) {
      errors.push(`${readmePath} must contain at least 2 release ZIP download links (found ${downloadUrls.length}).`)
    }
    for (const url of downloadUrls) {
      if (url !== expectedZipUrl) {
        errors.push(`${readmePath} contains out-of-sync download URL '${url}' (expected '${expectedZipUrl}').`)
      }
    }
  }

  const enGuide = readUtf8(repoRoot, 'docs/WINDOWS-UI.en-US.md')
  if (!enGuide.includes(`Current stable version: ${version}.`)) {
    errors.push(`docs/WINDOWS-UI.en-US.md does not declare 'Current stable version: ${version}.'`)
  }

  const zhGuide = readUtf8(repoRoot, 'docs/WINDOWS-UI.zh-CN.md')
  if (!zhGuide.includes(`当前稳定版本：${version}。`)) {
    errors.push(`docs/WINDOWS-UI.zh-CN.md does not declare '当前稳定版本：${version}。'`)
  }

  const changelogText = readUtf8(repoRoot, 'CHANGELOG.md')
  const changelog = SEMVER_RE.test(version) ? extractChangelogSection(changelogText, version) : null
  if (!changelog) {
    errors.push(`CHANGELOG.md is missing a '## ${version} - YYYY-MM-DD' section.`)
  } else {
    for (const err of validateChangelogBody(changelog.body)) {
      errors.push(err)
    }
  }

  const effectiveReleaseInfo =
    releaseInfo ??
    (SEMVER_RE.test(version)
      ? parseReleaseTag(`v${version}`)
      : null)

  return {
    ok: errors.length === 0,
    errors,
    version,
    releaseInfo: effectiveReleaseInfo,
    changelog,
  }
}

function replaceExactly(text, regex, replacement, label, expectedCount) {
  const globalFlags = regex.flags.includes('g') ? regex.flags : `${regex.flags}g`
  const countRegex = new RegExp(regex.source, globalFlags)
  const matches = Array.from(text.matchAll(countRegex))
  if (matches.length !== expectedCount) {
    throw new Error(`Expected ${expectedCount} match(es) for ${label}, found ${matches.length}.`)
  }
  return text.replace(regex, replacement)
}

export function updateReleaseFiles(repoRoot, targetVersion, options = {}) {
  if (!SEMVER_RE.test(targetVersion)) {
    throw new Error(`Target version '${targetVersion}' must match X.Y.Z.`)
  }

  const date = options.date ?? new Date().toISOString().slice(0, 10)
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date)) {
    throw new Error(`Release date '${date}' must match YYYY-MM-DD.`)
  }

  const updatedFiles = []

  // 1. VERSION
  writeFileSync(join(repoRoot, 'VERSION'), `${targetVersion}\n`, 'utf8')
  updatedFiles.push('VERSION')

  // 2. web/package.json
  const pkgPath = join(repoRoot, 'web/package.json')
  const pkgRaw = readFileSync(pkgPath, 'utf8')
  const pkgUpdated = replaceExactly(
    pkgRaw,
    /("name":\s*"clash-ssh-proxy-manager-ui",\s*\r?\n\s*"private":\s*true,\s*\r?\n\s*"version":\s*")\d+\.\d+\.\d+(")/,
    `$1${targetVersion}$2`,
    'web/package.json version',
    1,
  )
  writeFileSync(pkgPath, pkgUpdated, 'utf8')
  updatedFiles.push('web/package.json')

  // 3. web/package-lock.json (top-level + packages[""])
  const lockPath = join(repoRoot, 'web/package-lock.json')
  const lockRaw = readFileSync(lockPath, 'utf8')
  const lockUpdated = replaceExactly(
    lockRaw,
    /("name":\s*"clash-ssh-proxy-manager-ui",\s*\r?\n\s*"version":\s*")\d+\.\d+\.\d+(")/g,
    `$1${targetVersion}$2`,
    'web/package-lock.json root versions',
    2,
  )
  writeFileSync(lockPath, lockUpdated, 'utf8')
  updatedFiles.push('web/package-lock.json')

  // 4. README.md
  const readmeEnPath = join(repoRoot, 'README.md')
  let readmeEn = readFileSync(readmeEnPath, 'utf8')
  readmeEn = replaceExactly(
    readmeEn,
    /https:\/\/github\.com\/Scrates1\/clash-ssh-proxy-bootstrap\/releases\/download\/v\d+\.\d+\.\d+\/clash-ssh-proxy-bootstrap-\d+\.\d+\.\d+\.zip/g,
    `https://github.com/${REPO_SLUG}/releases/download/v${targetVersion}/clash-ssh-proxy-bootstrap-${targetVersion}.zip`,
    'README.md download URLs',
    2,
  )
  readmeEn = replaceExactly(
    readmeEn,
    /Download v\d+\.\d+\.\d+ ZIP/,
    `Download v${targetVersion} ZIP`,
    'README.md button label',
    1,
  )
  readmeEn = replaceExactly(
    readmeEn,
    /\[clash-ssh-proxy-bootstrap-\d+\.\d+\.\d+\.zip\]/,
    `[clash-ssh-proxy-bootstrap-${targetVersion}.zip]`,
    'README.md link text',
    1,
  )
  writeFileSync(readmeEnPath, readmeEn, 'utf8')
  updatedFiles.push('README.md')

  // 5. README.zh-CN.md
  const readmeZhPath = join(repoRoot, 'README.zh-CN.md')
  let readmeZh = readFileSync(readmeZhPath, 'utf8')
  readmeZh = replaceExactly(
    readmeZh,
    /https:\/\/github\.com\/Scrates1\/clash-ssh-proxy-bootstrap\/releases\/download\/v\d+\.\d+\.\d+\/clash-ssh-proxy-bootstrap-\d+\.\d+\.\d+\.zip/g,
    `https://github.com/${REPO_SLUG}/releases/download/v${targetVersion}/clash-ssh-proxy-bootstrap-${targetVersion}.zip`,
    'README.zh-CN.md download URLs',
    2,
  )
  readmeZh = replaceExactly(
    readmeZh,
    /下载 v\d+\.\d+\.\d+ ZIP/,
    `下载 v${targetVersion} ZIP`,
    'README.zh-CN.md button label',
    1,
  )
  readmeZh = replaceExactly(
    readmeZh,
    /\[clash-ssh-proxy-bootstrap-\d+\.\d+\.\d+\.zip\]/,
    `[clash-ssh-proxy-bootstrap-${targetVersion}.zip]`,
    'README.zh-CN.md link text',
    1,
  )
  writeFileSync(readmeZhPath, readmeZh, 'utf8')
  updatedFiles.push('README.zh-CN.md')

  // 6. docs/WINDOWS-UI.en-US.md
  const uiEnPath = join(repoRoot, 'docs/WINDOWS-UI.en-US.md')
  const uiEn = replaceExactly(
    readFileSync(uiEnPath, 'utf8'),
    /Current stable version: \d+\.\d+\.\d+\./,
    `Current stable version: ${targetVersion}.`,
    'docs/WINDOWS-UI.en-US.md version',
    1,
  )
  writeFileSync(uiEnPath, uiEn, 'utf8')
  updatedFiles.push('docs/WINDOWS-UI.en-US.md')

  // 7. docs/WINDOWS-UI.zh-CN.md
  const uiZhPath = join(repoRoot, 'docs/WINDOWS-UI.zh-CN.md')
  const uiZh = replaceExactly(
    readFileSync(uiZhPath, 'utf8'),
    /当前稳定版本：\d+\.\d+\.\d+。/,
    `当前稳定版本：${targetVersion}。`,
    'docs/WINDOWS-UI.zh-CN.md version',
    1,
  )
  writeFileSync(uiZhPath, uiZh, 'utf8')
  updatedFiles.push('docs/WINDOWS-UI.zh-CN.md')

  // 8. CHANGELOG.md (insert stub if section for targetVersion does not yet exist)
  const changelogPath = join(repoRoot, 'CHANGELOG.md')
  const changelogRaw = readFileSync(changelogPath, 'utf8')
  let changelogCreated = false
  if (!extractChangelogSection(changelogRaw, targetVersion)) {
    const eol = changelogRaw.includes('\r\n') ? '\r\n' : '\n'
    const stub = `## Unreleased${eol}${eol}## ${targetVersion} - ${date}${eol}${eol}- ${CHANGELOG_PLACEHOLDER_MARKER}`
    const updatedChangelog = replaceExactly(
      changelogRaw,
      /^## Unreleased$/m,
      stub,
      'CHANGELOG.md Unreleased heading',
      1,
    )
    writeFileSync(changelogPath, updatedChangelog, 'utf8')
    updatedFiles.push('CHANGELOG.md')
    changelogCreated = true
  }

  return { updatedFiles, changelogCreated }
}
