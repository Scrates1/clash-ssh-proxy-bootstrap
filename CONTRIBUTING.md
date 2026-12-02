# Contributing

## Required checks

Use Node.js 22 or later for the React UI. From `web/`, install the locked
dependencies and run the complete frontend check:

```powershell
npm ci
npm run check
```

`npm run check` runs ESLint, unit tests, TypeScript, and the production Vite
build. The application ships the committed `web/dist` directory so users do
not need Node.js. Commit the regenerated bundle whenever frontend source
changes; CI rejects source and bundle drift.

On Windows, also run the real-browser manager regression with Microsoft Edge:

```powershell
npm run test:e2e
```

This launches an isolated local manager with an empty temporary configuration,
then verifies initial loading, manual refresh, URL-token redaction, and an
authorized page reload. It does not use a real Linux target.

Run the Windows suite in both supported PowerShell hosts:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Manager.ps1
pwsh.exe -NoProfile -File .\tests\Test-Manager.ps1
```

Smoke tests use an isolated instance and fallback port, so the normal manager
may remain open. Tests must not use a real target configuration, change a real
scheduled task, or require a Linux password.

On Linux, run:

```bash
bash tests/test-linux.sh
bash tests/test-privacy.sh
```

The protected `main` branch requires the React, Edge browser, Windows
PowerShell 5.1, PowerShell 7, and Linux/privacy CI jobs to pass against the
latest base branch. Feature and Dependabot branches run these jobs once through
their pull request; pushes to `main` provide the post-merge verification.

Before committing, verify `git diff --check` and inspect every generated-file
change. Never commit machine-specific configuration, credentials, private
keys, `authorized_keys`, or copied production logs.

## Releases

Never push release commits or `v*` tags directly to `main` before the required
CI checks pass. Follow this standard release workflow:

1. **Merge all feature PRs into `main` first** and confirm all 5 required CI
   checks (`React build and tests`, `Browser session E2E`, `Windows PowerShell 5.1`,
   `PowerShell 7`, and `Linux scripts and privacy`) are green.
2. **Create a release branch from `main`** and run the release preparation script:

   ```bash
   git checkout main && git pull
   git checkout -b release/v1.6.0
   node scripts/prepare-release.mjs 1.6.0
   ```

   This updates `VERSION`, `web/package.json`, `web/package-lock.json`,
   `README.md`, `README.zh-CN.md`, `docs/WINDOWS-UI.en-US.md`,
   `docs/WINDOWS-UI.zh-CN.md`, inserts a stub in `CHANGELOG.md`, and rebuilds
   `web/dist` via `npm run check`.
3. **Fill in `CHANGELOG.md`** under `## 1.6.0 - YYYY-MM-DD` (replacing the
   placeholder line) and validate all release metadata:

   ```bash
   node scripts/verify-release.mjs --tag v1.6.0
   ```

4. **Open a pull request** from `release/v1.6.0` to `main` and wait for all 5
   required CI checks to pass.
5. **Optional Windows RC smoke test (recommended for OS / task-scheduler /
   self-update changes)**: push a pre-release tag `v1.6.0-rc.1` on the green
   release branch commit. `.github/workflows/release.yml` automatically marks
   `-rc.N` tags as GitHub **Pre-releases** (ignored by stable in-app update
   checks) and attaches `clash-ssh-proxy-bootstrap-1.6.0-rc.1.zip` + `.sha256`
   for real Windows verification (including upgrading from the previous stable
   release and testing sign-out/sign-in behavior).
6. **Merge the release PR into `main`**, then create and push the stable tag on
   the merged `main` commit:

   ```bash
   git checkout main && git pull
   git tag -a v1.6.0 -m "Release v1.6.0"
   git push origin v1.6.0
   ```

7. **Verify the published release**: `.github/workflows/release.yml` re-runs
   Linux and Windows validation, verifies `web/dist` and `CHANGELOG.md`, builds
   a clean Git archive (excluding `tests/`, `scripts/`, `.github/`, and frontend
   sources), generates and checks `.sha256`, extracts release notes directly from
   `CHANGELOG.md`, publishes the GitHub Release, and verifies the uploaded assets.
   Code signing is intentionally outside this repository until a trusted signing
   identity is configured.
