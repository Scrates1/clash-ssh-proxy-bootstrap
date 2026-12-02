import assert from 'node:assert/strict'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  CHANGELOG_PLACEHOLDER_MARKER,
  extractChangelogSection,
  formatGitHubReleaseNotes,
  parseReleaseTag,
  updateReleaseFiles,
  validateChangelogBody,
  verifyReleaseMetadata,
} from '../scripts/release-utils.mjs'

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..')

function createTempRepoFixture() {
  const tempRoot = mkdtempSync(join(tmpdir(), 'clash-proxy-release-test-'))
  const files = [
    'VERSION',
    'CHANGELOG.md',
    'README.md',
    'README.zh-CN.md',
    'docs/WINDOWS-UI.en-US.md',
    'docs/WINDOWS-UI.zh-CN.md',
    'web/package.json',
    'web/package-lock.json',
  ]
  for (const rel of files) {
    const dest = join(tempRoot, rel)
    mkdirSync(dirname(dest), { recursive: true })
    copyFileSync(join(repoRoot, rel), dest)
  }
  return tempRoot
}

test('parseReleaseTag accepts stable and rc tags and rejects invalid tags', () => {
  const stable = parseReleaseTag('v1.5.0')
  assert.equal(stable.baseVersion, '1.5.0')
  assert.equal(stable.releaseVersion, '1.5.0')
  assert.equal(stable.isPrerelease, false)
  assert.equal(stable.title, 'Clash SSH Proxy Manager 1.5.0')

  const rc = parseReleaseTag('v1.6.0-rc.2')
  assert.equal(rc.baseVersion, '1.6.0')
  assert.equal(rc.releaseVersion, '1.6.0-rc.2')
  assert.equal(rc.rcNumber, 2)
  assert.equal(rc.isPrerelease, true)
  assert.equal(rc.title, 'Clash SSH Proxy Manager 1.6.0-rc.2 (Pre-release)')

  for (const badTag of ['', '1.5.0', 'v1.5', 'v1.5.0-rc.0', 'v1.5.0-beta.1', 'v1.5.0-rc']) {
    assert.throws(() => parseReleaseTag(badTag), /Invalid release tag/)
  }
})

test('extractChangelogSection and validateChangelogBody enforce non-empty bullet entries without placeholders', () => {
  const sample = [
    '# Changelog',
    '',
    '## Unreleased',
    '',
    '## 2.0.0 - 2026-12-05',
    '',
    '- Add feature A.',
    '- Fix bug B.',
    '',
    '## 1.5.0 - 2026-12-02',
    '',
    '- Earlier entry.',
  ].join('\n')

  const section = extractChangelogSection(sample, '2.0.0')
  assert.ok(section)
  assert.equal(section.date, '2026-12-05')
  assert.match(section.body, /Add feature A/)
  assert.doesNotMatch(section.body, /Earlier entry/)
  assert.deepEqual(validateChangelogBody(section.body), [])

  assert.equal(extractChangelogSection(sample, '9.9.9'), null)
  assert.ok(validateChangelogBody('').length > 0)
  assert.ok(validateChangelogBody('Plain paragraph with no bullet').length > 0)
  assert.ok(validateChangelogBody(`- ${CHANGELOG_PLACEHOLDER_MARKER}`).length > 0)
})

test('formatGitHubReleaseNotes includes prerelease banner only for rc releases', () => {
  const stableNotes = formatGitHubReleaseNotes({
    baseVersion: '1.6.0',
    releaseVersion: '1.6.0',
    isPrerelease: false,
    changelogBody: '- Ship awesome feature.',
  })
  assert.doesNotMatch(stableNotes, /pre-release candidate/i)
  assert.match(stableNotes, /clash-ssh-proxy-bootstrap-1\.6\.0\.zip\.sha256/)
  assert.match(stableNotes, /Ship awesome feature/)

  const rcNotes = formatGitHubReleaseNotes({
    baseVersion: '1.6.0',
    releaseVersion: '1.6.0-rc.1',
    isPrerelease: true,
    changelogBody: '- Ship awesome feature.',
  })
  assert.match(rcNotes, /pre-release candidate/i)
  assert.match(rcNotes, /clash-ssh-proxy-bootstrap-1\.6\.0-rc\.1\.zip\.sha256/)
})

test('verifyReleaseMetadata passes on current repository state and enforces tag match', () => {
  const currentVersion = readFileSync(join(repoRoot, 'VERSION'), 'utf8').trim()
  const baseCheck = verifyReleaseMetadata(repoRoot)
  assert.equal(baseCheck.ok, true, `Unexpected errors: ${baseCheck.errors.join('; ')}`)
  assert.equal(baseCheck.version, currentVersion)

  const stableTagCheck = verifyReleaseMetadata(repoRoot, { tag: `v${currentVersion}` })
  assert.equal(stableTagCheck.ok, true, `Unexpected errors: ${stableTagCheck.errors.join('; ')}`)
  assert.equal(stableTagCheck.releaseInfo.isPrerelease, false)

  const rcTagCheck = verifyReleaseMetadata(repoRoot, { tag: `v${currentVersion}-rc.1` })
  assert.equal(rcTagCheck.ok, true, `Unexpected errors: ${rcTagCheck.errors.join('; ')}`)
  assert.equal(rcTagCheck.releaseInfo.isPrerelease, true)

  const mismatchCheck = verifyReleaseMetadata(repoRoot, { tag: 'v99.0.0' })
  assert.equal(mismatchCheck.ok, false)
  assert.ok(mismatchCheck.errors.some((e) => e.includes('targets base version')))
})

test('updateReleaseFiles bumps all version files, blocks placeholder changelog, and passes once notes are filled', () => {
  const tempRoot = createTempRepoFixture()
  try {
    const { updatedFiles, changelogCreated } = updateReleaseFiles(tempRoot, '2.0.0', {
      date: '2026-12-10',
    })
    assert.equal(changelogCreated, true)
    assert.equal(updatedFiles.length, 8)

    // Placeholder CHANGELOG must be rejected before release
    const withPlaceholder = verifyReleaseMetadata(tempRoot, { tag: 'v2.0.0' })
    assert.equal(withPlaceholder.ok, false)
    assert.ok(withPlaceholder.errors.some((e) => e.includes('placeholder')))

    // Replace placeholder with real release highlights
    const changelogPath = join(tempRoot, 'CHANGELOG.md')
    const filled = readFileSync(changelogPath, 'utf8').replace(
      CHANGELOG_PLACEHOLDER_MARKER,
      'Add hardened release workflow with RC pre-release and changelog extraction.',
    )
    writeFileSync(changelogPath, filled, 'utf8')

    const verifiedStable = verifyReleaseMetadata(tempRoot, { tag: 'v2.0.0' })
    assert.equal(verifiedStable.ok, true, `Unexpected errors: ${verifiedStable.errors.join('; ')}`)

    const verifiedRc = verifyReleaseMetadata(tempRoot, { tag: 'v2.0.0-rc.1' })
    assert.equal(verifiedRc.ok, true, `Unexpected errors: ${verifiedRc.errors.join('; ')}`)
    assert.equal(verifiedRc.releaseInfo.isPrerelease, true)
  } finally {
    rmSync(tempRoot, { recursive: true, force: true })
  }
})
