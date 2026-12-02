import { expect, test } from '@playwright/test'
import { spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const sessionStorageKey = 'clash-ssh-proxy-manager.session-token'
let expectedVersion = ''
let hostProcess
let hostOutput = ''
let managerUrl = ''
let temporaryDirectory = ''
let testConfigPath = ''

function waitForManagerUrl(process) {
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error(`Manager did not start in time.\n${hostOutput}`)), 15_000)
    const onData = (chunk) => {
      hostOutput += chunk.toString()
      const match = hostOutput.match(/React UI listening at (http:\/\/127\.0\.0\.1:\d+\/#token=[a-f0-9]+)/)
      if (!match) return
      clearTimeout(timeout)
      process.removeListener('exit', onExit)
      resolve(match[1])
    }
    const onExit = (code) => {
      clearTimeout(timeout)
      reject(new Error(`Manager exited before becoming ready (code ${code}).\n${hostOutput}`))
    }
    process.stdout.on('data', onData)
    process.stderr.on('data', onData)
    process.once('exit', onExit)
  })
}

test.beforeAll(async () => {
  expectedVersion = (await readFile(join(repoRoot, 'VERSION'), 'utf8')).trim()
  temporaryDirectory = await mkdtemp(join(tmpdir(), 'clash-ssh-browser-test-'))
  const configPath = join(temporaryDirectory, 'config.json')
  testConfigPath = configPath
  await writeFile(configPath, JSON.stringify({
    version: 1,
    proxy: { localHost: '127.0.0.1', localPort: 7897 },
    defaults: { sshPort: 22, identityFile: '~/.ssh/id_ed25519', remoteProxyPort: 17897, noProxyExtra: [] },
    targets: [],
  }), 'utf8')
  hostProcess = spawn('powershell.exe', [
    '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass',
    '-File', join(repoRoot, 'proxy-manager-react-host.ps1'),
    '-BrowserTest', '-Port', '18040', '-Config', configPath,
  ], { cwd: repoRoot, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] })
  managerUrl = await waitForManagerUrl(hostProcess)
})

test.afterAll(async () => {
  if (hostProcess?.exitCode === null) {
    const exited = once(hostProcess, 'exit')
    hostProcess.kill()
    await exited
  }
  if (temporaryDirectory) await rm(temporaryDirectory, { recursive: true, force: true })
})

test('loads live state and preserves manager authorization across refresh', async ({ page }) => {
  const token = new URLSearchParams(new URL(managerUrl).hash.slice(1)).get('token')
  expect(token).toMatch(/^[a-f0-9]{32}$/)

  const initialState = page.waitForResponse((response) => response.url().endsWith('/api/state'))
  await page.goto(managerUrl)
  expect((await initialState).status()).toBe(200)
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
  await expect(page.locator('.sidebar-footer .version')).toHaveText(`v${expectedVersion}`)
  await expect.poll(() => page.url()).not.toContain('token=')
  expect(await page.evaluate((key) => sessionStorage.getItem(key), sessionStorageKey)).toBe(token)

  const reloadedState = page.waitForResponse((response) => response.url().endsWith('/api/state'))
  await page.reload()
  expect((await reloadedState).status()).toBe(200)
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
  await expect(page.locator('.error-banner')).toHaveCount(0)

  const refreshedState = page.waitForResponse((response) => response.url().endsWith('/api/state'))
  await page.getByRole('button', { name: 'Run check', exact: true }).click()
  expect((await refreshedState).status()).toBe(200)
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
})

for (const language of ['en', 'zh-CN']) {
  test(`explains a disconnected bridge and refreshes stale state when heartbeats recover in ${language}`, async ({ page }) => {
    const chinese = language === 'zh-CN'
    let available = true
    let recovered = false
    await page.clock.install()
    await page.route('**/api/state', (route) => available ? route.fulfill({ json: {
      mode: 'live', configPath: 'isolated-test-config',
      localProxy: { host: '127.0.0.1', port: 7897, up: true },
      checkedAt: new Date().toISOString(), logs: [],
      targets: [{ ...primaryTarget, name: recovered ? 'recovered-account' : primaryTarget.name }],
    } }) : route.abort('connectionrefused'))
    await page.route('**/api/heartbeat', (route) => available
      ? route.fulfill({ json: { ok: true } }) : route.abort('connectionrefused'))
    const url = new URL(managerUrl)
    url.searchParams.set('lang', language)
    await page.goto(url.toString())
    await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
    await page.locator('.sidebar').getByRole('button', { name: chinese ? /^目标主机/ : /^Targets/ }).click()
    await expect(page.locator('.target-row').getByText('primary-account', { exact: true })).toBeVisible()
    available = false
    await page.getByRole('button', { name: chinese ? '刷新状态' : 'Refresh status', exact: true }).click()
    await expect(page.locator('.mode-pill.live.offline')).toBeVisible()
    await expect(page.locator('.error-banner')).toContainText(chinese ? '无法连接本地管理器后台' : 'Unable to connect to the local manager')
    await expect(page.locator('.error-banner')).toContainText('Open-ProxyManager.vbs')
    await expect(page.locator('.error-banner')).toContainText(chinese ? '当前显示上一次成功获取的数据。' : 'Showing the last successful snapshot.')
    await expect(page.locator('.target-row').getByText('primary-account', { exact: true })).toBeVisible()
    available = true
    recovered = true
    await page.clock.fastForward(10000)
    await expect(page.locator('.target-row').getByText('recovered-account', { exact: true })).toBeVisible()
    await expect(page.locator('.error-banner')).toHaveCount(0)
    await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
  })
}

test('refreshes on focus, visibility resume and network recovery', async ({ page }) => {
  let stateRequests = 0
  await page.route('**/api/state', (route) => {
    stateRequests++
    return route.fulfill({ json: {
      mode: 'live', configPath: 'isolated-test-config', targets: [], logs: [],
      checkedAt: new Date().toISOString(), localProxy: { host: '127.0.0.1', port: 7897, up: true },
    } })
  })
  const heartbeat = page.waitForResponse((response) => response.url().endsWith('/api/heartbeat'))
  await page.goto(managerUrl)
  await (await heartbeat).finished()
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
  for (const event of ['focus', 'visibilitychange', 'online']) {
    const previousRequests = stateRequests
    await page.evaluate((type) => {
      const target = type === 'visibilitychange' ? document : window
      target.dispatchEvent(new Event(type))
    }, event)
    await expect.poll(() => stateRequests).toBeGreaterThan(previousRequests)
    await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
  }
})

test('keeps one heartbeat in flight and retains a resume refresh while it is pending', async ({ page }) => {
  let stateRequests = 0
  let heartbeatRequests = 0
  let pendingHeartbeat
  await page.clock.install()
  await page.route('**/api/state', (route) => {
    stateRequests++
    return route.fulfill({ json: {
      mode: 'live', configPath: 'isolated-test-config', targets: [], logs: [],
      checkedAt: new Date().toISOString(), localProxy: { host: '127.0.0.1', port: 7897, up: true },
    } })
  })
  await page.route('**/api/heartbeat', (route) => {
    heartbeatRequests++
    if (heartbeatRequests === 1) { pendingHeartbeat = route; return }
    return route.fulfill({ json: { ok: true } })
  })
  await page.goto(managerUrl)
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
  await expect.poll(() => heartbeatRequests).toBe(1)
  await page.clock.fastForward(10000)
  await page.evaluate(() => window.dispatchEvent(new Event('focus')))
  expect(heartbeatRequests).toBe(1)
  const response = page.waitForResponse((item) => item.url().endsWith('/api/heartbeat'))
  await pendingHeartbeat.fulfill({ json: { ok: true } })
  await (await response).finished()
  await expect.poll(() => stateRequests).toBe(2)
  await page.clock.fastForward(10000)
  await expect.poll(() => heartbeatRequests).toBe(2)
  await expect(page.locator('.error-banner')).toHaveCount(0)
})

const primaryTarget = {
  id: 'tgt-primary', name: 'primary-account', host: 'linux.example.com', user: 'first',
  destination: 'first@linux.example.com', task: 'PrimaryTask', taskState: 'Disabled',
  enabled: false, ssh: 'UNKNOWN', proxy: 'BLOCKED', remotePort: 17897,
  sshPort: 22, identityFile: 'primary-key', identityManaged: true, noProxyExtra: [],
}

async function showFixtureState(page, targets, language = 'en') {
  await page.route('**/api/state', (route) => route.fulfill({ json: {
    mode: 'live', configPath: 'isolated-test-config',
    localProxy: { host: '127.0.0.1', port: 7897, up: true },
    checkedAt: new Date().toISOString(), logs: [], targets,
  } }))
  const url = new URL(managerUrl)
  url.searchParams.set('lang', language)
  await page.goto(url.toString())
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
}

for (const language of ['en', 'zh-CN']) {
  test(`warns about a conflicting port and offers a usable configuration in ${language}`, async ({ page }) => {
    const chinese = language === 'zh-CN'
    const actions = []
    await page.route('**/api/action', async (route) => {
      actions.push(route.request().postDataJSON())
      await route.fulfill({ json: { ok: true, ready: false } })
    })
    await showFixtureState(page, [primaryTarget, { ...primaryTarget, id: 'tgt-next', name: 'next-account', user: 'next', remotePort: 17898 }], language)
    await page.getByRole('button', { name: chinese ? '添加目标' : 'Add target', exact: true }).click()
    await page.getByLabel(chinese ? '目标名称' : 'Target name', { exact: true }).fill('another-account')
    await page.getByLabel(chinese ? 'Linux 主机 / IP' : 'Linux host / IP', { exact: true }).fill('LINUX.example.com')
    await page.getByLabel(chinese ? 'Linux 用户' : 'Linux user', { exact: true }).fill('second')
    await page.getByLabel(chinese ? 'SSH 端口' : 'SSH port', { exact: true }).fill('2222')
    const port = page.getByLabel(chinese ? '远程代理端口' : 'Remote proxy port', { exact: true })
    const next = page.getByRole('button', { name: chinese ? '继续检查 SSH' : 'Continue to SSH check', exact: true })
    await expect(port).toHaveAttribute('aria-invalid', 'true')
    await expect(page.getByRole('alert')).toContainText('primary-account')
    await expect(page.getByRole('alert')).toContainText('17897')
    await expect(next).toBeDisabled()
    await port.press('Enter')
    expect(actions).toEqual([])
    await page.screenshot({ path: test.info().outputPath('port-conflict.png') })
    await page.getByRole('button', { name: chinese ? '使用端口 17899' : 'Use port 17899', exact: true }).click()
    await expect(port).toHaveValue('17899')
    await expect(page.getByRole('alert')).toHaveCount(0)
    await expect(next).toBeEnabled()
    await next.click()
    await expect.poll(() => actions.length).toBe(1)
    expect(actions[0]).toMatchObject({ command: 'prepare-ssh', target: { remoteProxyPort: 17899 } })
  })
}

test('shows a remote listener conflict in the wizard and lets the user edit without losing the form', async ({ page }) => {
  await page.route('**/api/action', async (route) => {
    const action = route.request().postDataJSON()
    if (action.command === 'prepare-ssh') {
      await route.fulfill({ json: { ok: true, ready: true } })
    } else {
      await route.fulfill({ status: 500, json: {
        code: 'REMOTE_PROXY_PORT_IN_USE', error: 'Raw remote listener error',
        details: { host: 'linux.example.com', port: 17897 },
      } })
    }
  })
  await showFixtureState(page, [], 'zh-CN')
  await page.getByRole('button', { name: '添加目标', exact: true }).click()
  await page.getByLabel('目标名称', { exact: true }).fill('new-account')
  await page.getByLabel('Linux 主机 / IP', { exact: true }).fill('linux.example.com')
  await page.getByLabel('Linux 用户', { exact: true }).fill('second')
  await page.getByRole('button', { name: '继续检查 SSH', exact: true }).click()
  await expect(page.getByRole('alert')).toContainText('端口 17897 已被占用')
  await expect(page.getByRole('alert')).toContainText('linux.example.com')
  await page.getByRole('button', { name: '编辑连接信息', exact: true }).click()
  await expect(page.getByLabel('目标名称', { exact: true })).toHaveValue('new-account')
  await expect(page.getByLabel('Linux 用户', { exact: true })).toHaveValue('second')
  await page.getByLabel('远程代理端口', { exact: true }).fill('17898')
  await expect(page.getByRole('button', { name: '继续检查 SSH', exact: true })).toBeEnabled()
})

test('allows editing the current port and preserves update failures inside the modal across focus refreshes', async ({ page }) => {
  await page.route('**/api/action', (route) => route.fulfill({ status: 500, json: {
    code: 'PROXY_VERIFICATION_FAILED', error: 'Raw verification error',
    details: { host: 'linux.example.com', port: 17897, localProxy: '127.0.0.1:7897' },
  } }))
  await showFixtureState(page, [primaryTarget])
  await page.getByRole('button', { name: /Targets/ }).first().click()
  await page.locator('.target-row').filter({ hasText: 'primary-account' }).click()
  await page.getByRole('button', { name: 'Edit details', exact: true }).click()
  await expect(page.getByLabel('Remote proxy port', { exact: true })).toHaveAttribute('aria-invalid', 'false')
  await page.getByRole('button', { name: 'Save changes', exact: true }).click()
  await expect(page.locator('.modal-card').getByRole('alert')).toContainText('SSH login succeeded')
  await expect(page.locator('.modal-card').getByRole('alert')).toContainText('127.0.0.1:7897')
  await page.evaluate(() => window.dispatchEvent(new Event('focus')))
  await expect(page.locator('.modal-card').getByRole('alert')).toContainText('SSH login succeeded')
})

test('routes stopped Ready enabled targets to enable and switches languages without redundant state fetches', async ({ page }) => {
  let stateRequests = 0
  const actions = []
  const stoppedEnabledTarget = {
    ...primaryTarget,
    enabled: true,
    taskState: 'Ready',
    ssh: 'OK',
    proxy: 'FAIL',
  }
  await page.route('**/api/state', (route) => {
    stateRequests++
    return route.fulfill({ json: {
      mode: 'live', configPath: 'isolated-test-config',
      localProxy: { host: '127.0.0.1', port: 7897, up: true },
      checkedAt: new Date().toISOString(), logs: [], targets: [stoppedEnabledTarget],
    } })
  })
  await page.route('**/api/action', (route) => {
    actions.push(route.request().postDataJSON())
    return route.fulfill({ json: { ok: true } })
  })
  await page.goto(managerUrl)
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
  const initialRequests = stateRequests

  await page.locator('.locale-switch').getByRole('button', { name: 'Chinese', exact: true }).click()
  expect(stateRequests).toBe(initialRequests)
  await page.locator('.locale-switch').getByRole('button', { name: 'English', exact: true }).click()
  expect(stateRequests).toBe(initialRequests)

  await page.locator('.nav-item').filter({ hasText: 'Targets' }).click()
  const enableBtn = page.locator('.target-row').getByRole('button', { name: 'Enable proxy', exact: true })
  await expect(enableBtn).toBeVisible()
  await enableBtn.click()
  await expect.poll(() => actions.length).toBe(1)
  expect(actions[0]).toMatchObject({ command: 'enable', target: { id: primaryTarget.id } })
})

test('preserves structured port errors through the real manager API before SSH setup', async ({ request }) => {
  const config = {
    version: 1,
    proxy: { localHost: '127.0.0.1', localPort: 7897 },
    defaults: { sshPort: 22, identityFile: '~/.ssh/id_ed25519', remoteProxyPort: 17897, noProxyExtra: [] },
    targets: [{
      id: 'tgt-primary', name: 'primary-account', host: 'linux.example.com', user: 'first',
      taskName: 'BrowserPortFixture', enabled: false, remoteProxyPort: 17897,
      identityFile: join(temporaryDirectory, 'unused-fixture-identity'),
    }],
  }
  await writeFile(testConfigPath, JSON.stringify(config), 'utf8')
  try {
    const url = new URL(managerUrl)
    const token = new URLSearchParams(url.hash.slice(1)).get('token')
    const response = await request.post(new URL('/api/action', url).toString(), {
      headers: { 'X-Proxy-Manager-Token': token },
      data: { command: 'prepare-ssh', target: {
        id: 'tgt-new', name: 'second-account', host: 'linux.example.com', user: 'second',
        sshPort: 22, remoteProxyPort: 17897, identityFile: '', taskName: '', noProxyExtra: '',
      } },
    })
    expect(response.status()).toBe(500)
    expect(await response.json()).toMatchObject({
      code: 'REMOTE_PROXY_PORT_ASSIGNED',
      details: { host: 'linux.example.com', port: 17897, owner: 'primary-account', user: 'first' },
    })
  } finally {
    await writeFile(testConfigPath, JSON.stringify({ ...config, targets: [] }), 'utf8')
  }
})

test('rejects invalid static paths and keeps serving requests without a session token', async ({ request }) => {
  const url = new URL(managerUrl)
  for (const path of ['/file%7Cname', '/file%22name', '/file%3Aname', '/file%3Fname']) {
    const invalid = await request.get(new URL(path, url).toString())
    expect(invalid.status(), path).toBe(400)
    const page = await request.get(new URL('/', url).toString())
    expect(page.status()).toBe(200)
    expect(await page.text()).toContain('<div id="root"></div>')
  }
  const token = new URLSearchParams(url.hash.slice(1)).get('token')
  const heartbeat = await request.post(new URL('/api/heartbeat', url).toString(), {
    headers: { 'X-Proxy-Manager-Token': token },
  })
  expect(heartbeat.status()).toBe(200)
})

for (const language of ['en', 'zh-CN']) {
  test(`repairs SSH for an existing disabled target without reinstalling in ${language}`, async ({ page }) => {
    const chinese = language === 'zh-CN'
    const actions = []
    let ready = false
    await page.route('**/api/action', (route) => {
      const action = route.request().postDataJSON()
      actions.push(action)
      return route.fulfill({ json: action.command === 'prepare-ssh'
        ? { ok: true, ready, interactionRequired: !ready }
        : { ok: true, alreadyRunning: false } })
    })
    await showFixtureState(page, [{ ...primaryTarget, ssh: 'FAIL' }], language)
    await page.locator('.nav-item').filter({ hasText: chinese ? '目标主机' : 'Targets' }).click()
    await page.locator('.target-row').click()
    await page.getByRole('button', { name: chinese ? '配置 SSH 登录' : 'Configure SSH login', exact: true }).click()
    const modal = page.locator('.modal-card')
    await expect(modal).toContainText(chinese ? '完成 SSH 配置窗口' : 'Finish the SSH setup window')
    const verify = modal.getByRole('button', { name: chinese ? '验证 SSH' : 'Verify SSH', exact: true })
    await expect(verify).toBeEnabled()
    await verify.click()
    await expect(modal).toContainText(chinese ? 'SSH 密钥仍未就绪' : 'SSH key is still not ready')
    ready = true
    await verify.click()
    await expect(modal).toContainText(chinese ? 'SSH 登录已就绪' : 'SSH login is ready')
    expect(actions.map((action) => action.command)).toEqual(['prepare-ssh', 'bootstrap-key', 'prepare-ssh', 'prepare-ssh'])
    expect(actions.every((action) => action.target.id === primaryTarget.id)).toBe(true)
    await modal.locator('.modal-actions').getByRole('button', { name: chinese ? '关闭' : 'Close', exact: true }).click()
    await expect(page.locator('.target-row')).toContainText(chinese ? '已禁用' : 'Disabled')
  })
}

test('repairs SSH for an existing target using an existing local key without calling add', async ({ page }) => {
  const actions = []
  await page.route('**/api/action', (route) => {
    const action = route.request().postDataJSON()
    actions.push(action)
    if (action.command === 'prepare-ssh') {
      return route.fulfill({ json: { ok: true, ready: false, interactionRequired: true } })
    }
    return route.fulfill({ json: { ok: true, ready: Boolean(action.bootstrapIdentityFile), alreadyRunning: false } })
  })
  await showFixtureState(page, [{ ...primaryTarget, ssh: 'FAIL' }])
  await page.locator('.nav-item').filter({ hasText: 'Targets' }).click()
  await page.locator('.target-row').click()
  await page.getByRole('button', { name: 'Configure SSH login', exact: true }).click()
  const modal = page.locator('.modal-card')
  await modal.getByRole('button', { name: /Use an existing SSH key instead/ }).click()
  await modal.getByLabel('Existing SSH private key path', { exact: true }).fill('~/.ssh/id_ed25519')
  await modal.getByRole('button', { name: 'Deploy with existing key', exact: true }).click()
  await expect(modal).toContainText('SSH login is ready')
  expect(actions.map((action) => action.command)).toEqual(['prepare-ssh', 'bootstrap-key', 'bootstrap-key'])
  expect(actions[2]).toMatchObject({ command: 'bootstrap-key', bootstrapIdentityFile: '~/.ssh/id_ed25519' })
})

test('shows SSH readiness for an existing target without opening an unnecessary console', async ({ page }) => {
  const actions = []
  await page.route('**/api/action', route => {
    actions.push(route.request().postDataJSON().command)
    return route.fulfill({ json: { ok: true, ready: true } })
  })
  await showFixtureState(page, [primaryTarget])
  await page.locator('.nav-item').filter({ hasText: 'Targets' }).click()
  await page.locator('.target-row').click()
  await page.getByRole('button', { name: 'Configure SSH login', exact: true }).click()
  await expect(page.locator('.modal-card')).toContainText('SSH login is ready')
  expect(actions).toEqual(['prepare-ssh'])
})

test('keeps connection identity fixed while allowing ports and NO_PROXY to be edited', async ({ page }) => {
  const actions = []
  await page.route('**/api/action', route => {
    actions.push(route.request().postDataJSON())
    return route.fulfill({ json: { ok: true } })
  })
  await showFixtureState(page, [{ ...primaryTarget, noProxyExtra: ['intranet.example.com'] }])
  await page.locator('.nav-item').filter({ hasText: 'Targets' }).click()
  await page.locator('.target-row').click()
  await page.getByRole('button', { name: 'Edit details', exact: true }).click()
  await expect(page.getByLabel('Linux host / IP', { exact: true })).toHaveAttribute('readonly')
  await expect(page.getByLabel('Linux user', { exact: true })).toHaveAttribute('readonly')
  await expect(page.locator('.modal-card')).toContainText('remove this target and add a new one')
  await page.getByLabel('SSH port', { exact: true }).fill('2222')
  await page.getByLabel('Extra NO_PROXY').fill('')
  await page.getByRole('button', { name: 'Save changes', exact: true }).click()
  await expect(page.locator('.modal-card')).toHaveCount(0)
  expect(actions).toMatchObject([{ command: 'update', target: {
    id: primaryTarget.id, host: primaryTarget.host, user: primaryTarget.user,
    sshPort: 2222, noProxyExtra: '',
  } }])
})

test('skips periodic and focus heartbeats while a slow action is running', async ({ page }) => {
  let heartbeatRequests = 0
  let pendingAction
  await page.clock.install()
  await page.route('**/api/state', (route) => route.fulfill({ json: {
    mode: 'live', configPath: 'isolated-test-config',
    localProxy: { host: '127.0.0.1', port: 7897, up: true },
    checkedAt: new Date().toISOString(), logs: [], targets: [primaryTarget],
  } }))
  await page.route('**/api/heartbeat', (route) => {
    heartbeatRequests++
    return route.fulfill({ json: { ok: true } })
  })
  await page.route('**/api/action', (route) => { pendingAction = route })

  await page.goto(managerUrl)
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()
  await expect.poll(() => heartbeatRequests).toBe(1)

  await page.locator('.nav-item').filter({ hasText: 'Targets' }).click()
  await page.getByRole('button', { name: 'Enable proxy', exact: true }).click()
  await expect.poll(() => Boolean(pendingAction)).toBe(true)

  await page.clock.fastForward(25000)
  await page.evaluate(() => window.dispatchEvent(new Event('focus')))
  expect(heartbeatRequests).toBe(1)
  await expect(page.locator('.error-banner')).toHaveCount(0)
  await expect(page.locator('.mode-pill.live.connected')).toBeVisible()

  const postActionState = page.waitForResponse((item) => item.url().endsWith('/api/state'))
  await pendingAction.fulfill({ json: { ok: true } })
  await (await postActionState).finished()
  await page.clock.fastForward(10000)
  await expect.poll(() => heartbeatRequests).toBeGreaterThan(1)
})

for (const language of ['en', 'zh-CN']) {
  test(`allows skipping remote Linux cleanup when removing an offline target in ${language}`, async ({ page }) => {
    const chinese = language === 'zh-CN'
    const actions = []
    await page.route('**/api/action', (route) => {
      actions.push(route.request().postDataJSON())
      return route.fulfill({ json: { ok: true } })
    })
    await showFixtureState(page, [primaryTarget], language)
    await page.locator('.nav-item').filter({ hasText: chinese ? '目标主机' : 'Targets' }).click()
    await page.locator('.target-row').click()
    await page.getByRole('button', { name: chinese ? '移除目标' : 'Remove target', exact: true }).click()

    const dialog = page.locator('.removal-card')
    const skipCheckbox = dialog.getByRole('checkbox', { name: chinese ? /跳过远端 Linux 清理/ : /Skip remote Linux cleanup/ })
    const deleteKeyCheckbox = dialog.getByRole('checkbox', { name: chinese ? /同时删除此目标的专属私钥/ : /Also delete this target’s private key/ })
    await expect(deleteKeyCheckbox).toBeChecked()
    await skipCheckbox.check()
    await expect(deleteKeyCheckbox).not.toBeChecked()
    await expect(deleteKeyCheckbox).toBeEnabled()

    await dialog.getByRole('button', { name: chinese ? '仅清理本机目标' : 'Remove local target only', exact: true }).click()
    await expect.poll(() => actions.length).toBe(1)
    expect(actions[0]).toMatchObject({
      command: 'remove',
      deleteIdentityFile: false,
      skipRemoteUninstall: true,
      target: { id: primaryTarget.id, name: primaryTarget.name },
    })

    // Re-open dialog and verify opting into private-key deletion while skipping remote cleanup
    await page.locator('.target-row').click()
    await page.getByRole('button', { name: chinese ? '移除目标' : 'Remove target', exact: true }).click()
    await skipCheckbox.check()
    await deleteKeyCheckbox.check()
    await dialog.getByRole('button', { name: chinese ? '仅清理本机目标并删除私钥' : 'Remove local target and private key', exact: true }).click()
    await expect.poll(() => actions.length).toBe(2)
    expect(actions[1]).toMatchObject({
      command: 'remove',
      deleteIdentityFile: true,
      skipRemoteUninstall: true,
      target: { id: primaryTarget.id, name: primaryTarget.name },
    })
  })
}

for (const language of ['en', 'zh-CN']) {
  test(`supports remind later, skip version, and disabling update reminders in ${language}`, async ({ page }) => {
    const chinese = language === 'zh-CN'
    let manualChecks = 0
    await page.route(/\/api\/update(?:\?|$)/, (route) => {
      if (route.request().method() === 'POST') manualChecks++
      return route.fulfill({
        json: {
          currentVersion: expectedVersion,
          latestVersion: '99.0.0',
          updateAvailable: true,
          canSelfUpdate: true,
          releaseUrl: 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v99.0.0',
          publishedAt: '2026-12-01T00:00:00Z',
          checkedAt: '2026-12-01T00:05:00Z',
          checkFailed: false,
        },
      })
    })
    await showFixtureState(page, [], language)
    const banner = page.locator('.update-banner')
    await expect(banner).toContainText('v99.0.0')
    await expect(banner.getByRole('button', { name: chinese ? '一键升级至 v99.0.0' : 'Update to v99.0.0', exact: true })).toBeVisible()

    await banner.getByRole('button', { name: chinese ? '稍后提醒' : 'Remind later', exact: true }).click()
    await expect(banner).toHaveCount(0)
    await expect(page.locator('.sidebar-footer .update-pill')).toContainText('v99.0.0')

    await page.locator('.sidebar-footer .update-pill').click()
    await page.getByRole('button', { name: chinese ? '检查更新' : 'Check for updates', exact: true }).click()
    await expect.poll(() => manualChecks).toBe(1)

    await page.locator('.nav-item').filter({ hasText: chinese ? '总览' : 'Overview' }).click()
    await expect(banner).toBeVisible()
    await banner.getByRole('button', { name: chinese ? '跳过 v99.0.0' : 'Skip v99.0.0', exact: true }).click()
    await expect(banner).toHaveCount(0)
    await expect(page.locator('.sidebar-footer .update-pill')).toHaveCount(0)

    await page.locator('.nav-item').filter({ hasText: chinese ? '设置' : 'Settings' }).click()
    await expect(page.locator('.settings-update-note').filter({ hasText: 'v99.0.0' })).toBeVisible()
    await page.getByRole('button', { name: chinese ? '检查更新' : 'Check for updates', exact: true }).click()
    await expect.poll(() => manualChecks).toBe(2)

    await page.locator('.nav-item').filter({ hasText: chinese ? '总览' : 'Overview' }).click()
    await expect(banner).toBeVisible()
    await banner.getByRole('button', { name: chinese ? '不再提示' : 'Don’t remind again', exact: true }).click()
    await expect(banner).toHaveCount(0)
    await expect(page.locator('.sidebar-footer .update-pill')).toHaveCount(0)
  })
}

for (const language of ['en', 'zh-CN']) {
  test(`drives in-app self-update download, restart handoff, and sync-all-targets in ${language}`, async ({ page }) => {
    const chinese = language === 'zh-CN'
    let phase = 'available'
    let applyCalls = 0
    let restartCalls = 0
    const dispatchedActions = []

    await page.route('**/api/action', async (route) => {
      const body = JSON.parse(route.request().postData() || '{}')
      dispatchedActions.push(body)
      await route.fulfill({ json: { ok: true, message: 'All targets were updated.' } })
    })

    await page.route('**/api/update/apply', async (route) => {
      applyCalls++
      phase = 'downloading'
      setTimeout(() => { phase = 'ready' }, 250)
      await route.fulfill({
        status: 202,
        json: { jobId: 'job-test-1', state: 'running', stage: 'downloading', targetVersion: '99.1.0', error: '', code: '' },
      })
    })

    await page.route('**/api/update/restart', async (route) => {
      restartCalls++
      phase = 'restarted'
      await route.fulfill({ json: { ok: true, restarting: true, targetVersion: '99.1.0' } })
    })

    await page.route(/\/api\/update(?:\?|$)/, async (route) => {
      if (phase === 'available') {
        return route.fulfill({
          json: {
            currentVersion: expectedVersion,
            diskVersion: expectedVersion,
            restartRequired: false,
            latestVersion: '99.1.0',
            updateAvailable: true,
            canSelfUpdate: true,
            releaseUrl: 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v99.1.0',
          },
        })
      }
      if (phase === 'downloading') {
        return route.fulfill({
          json: {
            currentVersion: expectedVersion,
            diskVersion: expectedVersion,
            restartRequired: false,
            latestVersion: '99.1.0',
            updateAvailable: true,
            canSelfUpdate: true,
            releaseUrl: 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v99.1.0',
            selfUpdate: { jobId: 'job-test-1', state: 'running', stage: 'downloading', targetVersion: '99.1.0' },
          },
        })
      }
      if (phase === 'ready') {
        return route.fulfill({
          json: {
            currentVersion: expectedVersion,
            diskVersion: '99.1.0',
            restartRequired: true,
            latestVersion: '99.1.0',
            updateAvailable: false,
            canSelfUpdate: true,
            releaseUrl: 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v99.1.0',
            selfUpdate: { jobId: 'job-test-1', state: 'ready-to-restart', stage: 'ready', targetVersion: '99.1.0' },
          },
        })
      }
      return route.fulfill({
        json: {
          currentVersion: '99.1.0',
          diskVersion: '99.1.0',
          restartRequired: false,
          latestVersion: '99.1.0',
          updateAvailable: false,
          canSelfUpdate: true,
          releaseUrl: 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v99.1.0',
          checkedAt: '2026-12-01T00:10:00Z',
        },
      })
    })

    await showFixtureState(page, [primaryTarget], language)
    const banner = page.locator('.update-banner')
    await banner.getByRole('button', { name: chinese ? '一键升级至 v99.1.0' : 'Update to v99.1.0', exact: true }).click()

    await expect.poll(() => applyCalls).toBe(1)
    await expect.poll(() => restartCalls).toBe(1)
    await expect(page.locator('.error-banner')).toHaveCount(0)
    await expect(page.locator('.sidebar-footer .version')).toHaveText('v99.1.0')

    await page.locator('.nav-item').filter({ hasText: chinese ? '设置' : 'Settings' }).click()
    await page.getByRole('button', { name: chinese ? '同步更新所有目标脚本' : 'Sync all target scripts', exact: true }).click()
    await expect.poll(() => dispatchedActions.length).toBe(1)
    expect(dispatchedActions[0]).toMatchObject({ command: 'update-all' })
  })
}

for (const language of ['en', 'zh-CN']) {
  test(`manages Windows sign-in auto-start toggle, drift sync, and UAC guard in ${language}`, async ({ page }) => {
    const chinese = language === 'zh-CN'
    let autoStart = true
    let autoStartDriftedCount = 0
    let isElevated = true
    let failNextAction = false
    const actions = []
    let resolvePendingAction

    await page.route('**/api/state', (route) => route.fulfill({
      json: {
        mode: 'live',
        configPath: 'isolated-test-config',
        localProxy: { host: '127.0.0.1', port: 7897, up: true },
        settings: { autoStart, autoStartDriftedCount },
        runtime: { currentVersion: expectedVersion, diskVersion: expectedVersion, restartRequired: false, isElevated },
        checkedAt: new Date().toISOString(),
        logs: [],
        targets: [],
      },
    }))
    await page.route('**/api/action', async (route) => {
      const body = route.request().postDataJSON()
      actions.push(body)
      await new Promise((resolve) => { resolvePendingAction = resolve })
      if (failNextAction) {
        failNextAction = false
        await route.fulfill({ status: 500, json: { error: 'Injected task scheduler failure' } })
        return
      }
      autoStart = Boolean(body.autoStart)
      autoStartDriftedCount = 0
      await route.fulfill({ json: { ok: true, autoStart } })
    })

    const url = new URL(managerUrl)
    url.searchParams.set('lang', language)
    await page.goto(url.toString())
    await expect(page.locator('.mode-pill.live.connected')).toBeVisible()

    await page.locator('.nav-item').filter({ hasText: chinese ? '设置' : 'Settings' }).click()
    const toggle = page.getByRole('button', { name: chinese ? '开机自启动' : 'Start on Windows sign-in', exact: true })
    await expect(toggle).toBeVisible()
    await expect(toggle).toHaveAttribute('aria-pressed', 'true')
    await expect(toggle).toBeEnabled()

    // Click should NOT optimistically flip before backend responds
    await toggle.click()
    await expect.poll(() => Boolean(resolvePendingAction)).toBe(true)
    await expect(toggle).toHaveAttribute('aria-pressed', 'true')
    await expect(toggle).toBeDisabled()
    await expect(page.locator('.settings-update-note').filter({
      hasText: chinese ? '正在更新计划任务触发器…' : 'Updating Windows scheduled task triggers…',
    })).toBeVisible()

    resolvePendingAction()
    resolvePendingAction = undefined
    await expect(toggle).toHaveAttribute('aria-pressed', 'false')
    await expect(toggle).toBeEnabled()
    expect(actions[0]).toEqual({ command: 'set-autostart', autoStart: false })

    // Failed backend toggle keeps previous state and surfaces an error banner
    failNextAction = true
    await toggle.click()
    await expect.poll(() => Boolean(resolvePendingAction)).toBe(true)
    resolvePendingAction()
    resolvePendingAction = undefined
    await expect(toggle).toHaveAttribute('aria-pressed', 'false')
    await expect(toggle).toBeEnabled()
    await expect(page.locator('.error-banner')).toContainText('Injected task scheduler failure')
    expect(actions[1]).toEqual({ command: 'set-autostart', autoStart: true })

    // Simulate trigger drift and click Sync triggers
    autoStartDriftedCount = 2
    await page.getByRole('button', { name: chinese ? '总览' : 'Overview' }).click()
    await page.getByRole('button', { name: chinese ? '刷新状态' : 'Refresh status', exact: true }).click()
    await page.locator('.nav-item').filter({ hasText: chinese ? '设置' : 'Settings' }).click()
    const syncBtn = page.getByRole('button', { name: chinese ? '立即同步' : 'Sync triggers', exact: true })
    await expect(syncBtn).toBeVisible()
    await syncBtn.click()
    await expect.poll(() => Boolean(resolvePendingAction)).toBe(true)
    resolvePendingAction()
    resolvePendingAction = undefined
    await expect(syncBtn).toHaveCount(0)
    expect(actions[2]).toEqual({ command: 'set-autostart', autoStart: false })

    // Simulate non-elevated host
    isElevated = false
    await page.getByRole('button', { name: chinese ? '总览' : 'Overview' }).click()
    await page.getByRole('button', { name: chinese ? '刷新状态' : 'Refresh status', exact: true }).click()
    await page.locator('.nav-item').filter({ hasText: chinese ? '设置' : 'Settings' }).click()
    await expect(toggle).toBeDisabled()
    await expect(page.locator('.settings-update-note.warn').filter({
      hasText: chinese ? '修改开机自启动需要管理员权限' : 'Administrator privileges are required to change startup settings',
    })).toBeVisible()
  })
}
