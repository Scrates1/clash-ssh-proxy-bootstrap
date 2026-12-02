import { describe, expect, it } from 'vitest'
import {
  demoState,
  getTargetToggleCommand,
  isTargetActivelyRunning,
  newTargetId,
  normalizeState,
  targetToForm,
} from './manager-state'
import type { ManagerState, Target } from './types'

describe('normalizeState', () => {
  it('normalizes PowerShell-style target properties', () => {
    const raw = {
      mode: 'live',
      configPath: 'config.json',
      localProxy: { host: '127.0.0.1', port: 7897, up: true },
      checkedAt: '2026-09-04T00:00:00Z',
      logs: [],
      targets: [{
        Id: 'tgt-test', Name: 'edge', Host: 'linux.example.com', User: 'deploy',
        TaskName: 'ClashProxyTo-edge', TaskState: 'Running', Enabled: true,
        SSH: 'OK', Proxy: 'OK', RemotePort: 17897, SshPort: 2222,
        IdentityFile: 'id_ed25519', IdentityManaged: true,
        NoProxyExtra: ['internal.example.com'], DurationMs: 42,
      }],
    } as unknown as ManagerState

    const state = normalizeState(raw)
    expect(state.targets[0]).toMatchObject({
      id: 'tgt-test',
      destination: 'deploy@linux.example.com',
      task: 'ClashProxyTo-edge',
      taskState: 'Running',
      enabled: true,
      remotePort: 17897,
      sshPort: 2222,
      identityManaged: true,
      noProxyExtra: ['internal.example.com'],
    })
  })

  it('rejects malformed target containers and applies safe defaults', () => {
    const state = normalizeState({ targets: [null, 'bad', []] } as unknown as ManagerState)
    expect(state.mode).toBe('live')
    expect(state.localProxy).toEqual({ host: '127.0.0.1', port: 7897, up: false })
    expect(state.settings).toEqual({ autoStart: true, autoStartDriftedCount: 0 })
    expect(state.targets).toEqual([])
    expect(state.configError).toBeUndefined()
  })

  it('normalizes settings.autoStart, drift count, and runtime.isElevated', () => {
    const state = normalizeState({
      mode: 'live',
      configPath: 'config.json',
      localProxy: { host: '127.0.0.1', port: 7897, up: true },
      settings: { autoStart: false, autoStartDriftedCount: 2 },
      runtime: { currentVersion: '1.4.0', diskVersion: '1.4.0', restartRequired: false, isElevated: false },
      checkedAt: '2026-09-04T00:00:00Z',
      logs: [],
      targets: [],
    } as unknown as ManagerState)
    expect(state.settings).toEqual({ autoStart: false, autoStartDriftedCount: 2 })
    expect(state.runtime).toEqual({
      currentVersion: '1.4.0',
      diskVersion: '1.4.0',
      restartRequired: false,
      isElevated: false,
    })

    const malformedSettings = normalizeState({
      mode: 'live',
      configPath: 'config.json',
      localProxy: { host: '127.0.0.1', port: 7897, up: true },
      settings: { autoStart: 'false', autoStartDriftedCount: -3 },
      runtime: { isElevated: false },
      checkedAt: '2026-09-04T00:00:00Z',
      logs: [],
      targets: [],
    } as unknown as ManagerState)
    expect(malformedSettings.settings).toEqual({ autoStart: true, autoStartDriftedCount: 0 })
    expect(malformedSettings.runtime).toEqual({
      currentVersion: '',
      diskVersion: '',
      restartRequired: false,
      isElevated: false,
    })
  })

  it('preserves structured configError when reported by the local host', () => {
    const state = normalizeState({
      mode: 'live',
      configPath: 'config.json',
      localProxy: { host: '127.0.0.1', port: 7897, up: true },
      checkedAt: '2026-09-04T00:00:00Z',
      logs: [],
      targets: [],
      configError: { code: 'DUPLICATE_IDENTITY', message: 'Duplicate SSH identity.' },
    } as unknown as ManagerState)
    expect(state.configError).toEqual({ code: 'DUPLICATE_IDENTITY', message: 'Duplicate SSH identity.' })
  })
})

describe('target forms and toggle state', () => {
  const baseTarget: Target = {
    id: 'tgt-existing', name: 'edge', host: 'host', user: 'user', destination: 'user@host',
    task: 'Task', taskState: 'Disabled', enabled: false, ssh: 'UNKNOWN', proxy: 'BLOCKED',
    remotePort: 18000, sshPort: 2200, identityFile: 'identity', identityManaged: false,
    noProxyExtra: ['one.example', 'two.example'],
  }

  it('maps a target without losing editable values', () => {
    expect(targetToForm(baseTarget)).toEqual({
      id: 'tgt-existing', name: 'edge', host: 'host', user: 'user', sshPort: 2200,
      identityFile: 'identity', remoteProxyPort: 18000, taskName: 'Task',
      noProxyExtra: 'one.example, two.example',
    })
  })

  it('routes enabled targets with stopped Ready/Disabled tasks to enable instead of disable', () => {
    expect(isTargetActivelyRunning(baseTarget)).toBe(false)
    expect(getTargetToggleCommand(baseTarget)).toBe('enable')

    const runningTarget: Target = { ...baseTarget, enabled: true, taskState: 'Running' }
    expect(isTargetActivelyRunning(runningTarget)).toBe(true)
    expect(getTargetToggleCommand(runningTarget)).toBe('disable')

    const stoppedReadyTarget: Target = { ...baseTarget, enabled: true, taskState: 'Ready' }
    expect(isTargetActivelyRunning(stoppedReadyTarget)).toBe(false)
    expect(getTargetToggleCommand(stoppedReadyTarget)).toBe('enable')

    const stoppedDisabledTarget: Target = { ...baseTarget, enabled: true, taskState: 'Disabled' }
    expect(isTargetActivelyRunning(stoppedDisabledTarget)).toBe(false)
    expect(getTargetToggleCommand(stoppedDisabledTarget)).toBe('enable')

    const unknownEnabledTarget: Target = { ...baseTarget, enabled: true, taskState: 'Unknown' }
    expect(isTargetActivelyRunning(unknownEnabledTarget)).toBe(true)
    expect(getTargetToggleCommand(unknownEnabledTarget)).toBe('disable')
  })

  it('creates a schema-compatible id for a new target', () => {
    expect(newTargetId()).toMatch(/^tgt-[A-Za-z0-9][A-Za-z0-9._-]*$/)
  })

  it('keeps demo NO_PROXY entries compatible with config.schema.json', () => {
    for (const entry of demoState.targets.flatMap((target) => target.noProxyExtra)) {
      expect(entry).toMatch(/^[A-Za-z0-9._:/-]+$/)
    }
  })
})
