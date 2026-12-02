#!/usr/bin/env node
import { execFileSync } from 'node:child_process'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { SEMVER_RE, updateReleaseFiles, verifyReleaseMetadata } from './release-utils.mjs'

const scriptDir = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(scriptDir, '..')

function parseArgs(argv) {
  const parsed = {
    version: '',
    date: new Date().toISOString().slice(0, 10),
    skipBuild: false,
    allowDirty: false,
    allowMain: false,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--date') {
      parsed.date = argv[++i] ?? ''
    } else if (arg === '--skip-build') {
      parsed.skipBuild = true
    } else if (arg === '--allow-dirty') {
      parsed.allowDirty = true
    } else if (arg === '--allow-main') {
      parsed.allowMain = true
    } else if (arg === '--help' || arg === '-h') {
      console.log(
        [
          'Usage: node scripts/prepare-release.mjs <X.Y.Z> [--date YYYY-MM-DD] [--skip-build] [--allow-dirty] [--allow-main]',
          '',
          'Prepares a release branch by updating VERSION, web/package*.json, README*.md,',
          'docs/WINDOWS-UI*.md, CHANGELOG.md, and rebuilding web/dist via npm run check.',
        ].join('\n'),
      )
      process.exit(0)
    } else if (!arg.startsWith('-') && !parsed.version) {
      parsed.version = arg
    } else {
      throw new Error(`Unknown or duplicate argument: ${arg}`)
    }
  }
  return parsed
}

function runGit(args) {
  return execFileSync('git', args, { cwd: repoRoot, encoding: 'utf8' }).trim()
}

try {
  const args = parseArgs(process.argv.slice(2))
  if (!SEMVER_RE.test(args.version)) {
    throw new Error(
      `Invalid or missing version '${args.version}'. Usage: node scripts/prepare-release.mjs <X.Y.Z>`,
    )
  }

  const branch = runGit(['rev-parse', '--abbrev-ref', 'HEAD'])
  if (!args.allowMain && branch === 'main') {
    throw new Error(
      `Refusing to prepare a release directly on 'main'. Create a release branch first:\n  git checkout -b release/v${args.version}`,
    )
  }

  const status = runGit(['status', '--porcelain'])
  if (!args.allowDirty && status.length > 0) {
    throw new Error(
      'Working tree has uncommitted changes. Commit or stash them first (or pass --allow-dirty).',
    )
  }

  const { updatedFiles, changelogCreated } = updateReleaseFiles(repoRoot, args.version, {
    date: args.date,
  })
  console.log(`Updated ${updatedFiles.length} file(s) for v${args.version}:`)
  for (const file of updatedFiles) {
    console.log(`  - ${file}`)
  }

  if (!args.skipBuild) {
    console.log('\nRunning frontend lint, unit tests, and production build (cd web && npm run check)...')
    const npmCmd = process.platform === 'win32' ? 'npm.cmd' : 'npm'
    execFileSync(npmCmd, ['run', 'check'], {
      cwd: join(repoRoot, 'web'),
      stdio: 'inherit',
    })
  }

  const verification = verifyReleaseMetadata(repoRoot, { tag: `v${args.version}` })
  console.log('\nNext steps:')
  if (changelogCreated) {
    console.log(`  1. Fill in the release highlights under '## ${args.version} - ${args.date}' in CHANGELOG.md.`)
    console.log(`  2. Run: node scripts/verify-release.mjs --tag v${args.version}`)
  } else if (!verification.ok) {
    console.log('  1. Fix remaining release metadata warnings:')
    for (const err of verification.errors) {
      console.log(`     - ${err}`)
    }
  } else {
    console.log(`  1. Release metadata verified for v${args.version}.`)
  }
  console.log(`  - Commit and push branch '${branch}', then open a PR to 'main' and wait for 5/5 CI checks.`)
  console.log(
    `  - Optional Windows RC smoke test: tag 'v${args.version}-rc.1' on the green release branch to publish a GitHub Pre-release.`,
  )
  console.log(
    `  - After merging the PR to 'main', tag 'v${args.version}' on 'main' to publish the official GitHub Release.`,
  )
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error))
  process.exit(1)
}
