#!/usr/bin/env node
import { appendFileSync, writeFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { formatGitHubReleaseNotes, verifyReleaseMetadata } from './release-utils.mjs'

const scriptDir = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(scriptDir, '..')

function parseArgs(argv) {
  const parsed = {
    tag: '',
    writeNotes: '',
    githubEnv: '',
    json: false,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--tag') {
      parsed.tag = argv[++i] ?? ''
    } else if (arg === '--write-notes') {
      parsed.writeNotes = argv[++i] ?? ''
    } else if (arg === '--github-env') {
      parsed.githubEnv = argv[++i] ?? ''
    } else if (arg === '--json') {
      parsed.json = true
    } else if (arg === '--help' || arg === '-h') {
      console.log(
        'Usage: node scripts/verify-release.mjs [--tag vX.Y.Z|vX.Y.Z-rc.N] [--write-notes FILE] [--github-env FILE] [--json]',
      )
      process.exit(0)
    } else {
      throw new Error(`Unknown argument: ${arg}`)
    }
  }
  return parsed
}

try {
  const args = parseArgs(process.argv.slice(2))
  const result = verifyReleaseMetadata(repoRoot, { tag: args.tag || undefined })

  if (!result.ok) {
    if (args.json) {
      console.error(JSON.stringify(result, null, 2))
    } else {
      console.error('Release metadata verification failed:')
      for (const err of result.errors) {
        console.error(`  - ${err}`)
      }
    }
    process.exit(1)
  }

  if (args.writeNotes) {
    const notes = formatGitHubReleaseNotes({
      baseVersion: result.releaseInfo.baseVersion,
      releaseVersion: result.releaseInfo.releaseVersion,
      isPrerelease: result.releaseInfo.isPrerelease,
      changelogBody: result.changelog.body,
    })
    writeFileSync(args.writeNotes, notes, 'utf8')
  }

  if (args.githubEnv) {
    const envLines = [
      `BASE_VERSION=${result.releaseInfo.baseVersion}`,
      `RELEASE_VERSION=${result.releaseInfo.releaseVersion}`,
      `IS_PRERELEASE=${result.releaseInfo.isPrerelease ? 'true' : 'false'}`,
      `RELEASE_TITLE=${result.releaseInfo.title}`,
      '',
    ]
    appendFileSync(args.githubEnv, envLines.join('\n'), 'utf8')
  }

  if (args.json) {
    console.log(JSON.stringify(result, null, 2))
  } else {
    const modeLabel = result.releaseInfo.isPrerelease ? 'pre-release' : 'stable'
    console.log(
      `Release metadata verified: ${result.releaseInfo.tag} (${modeLabel}, base VERSION ${result.version}).`,
    )
  }
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error))
  process.exit(1)
}
