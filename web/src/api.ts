import type { ManagerCommand, ManagerState, SelfUpdateJobStatus, TargetForm, UpdateStatus } from './types'
import { consumeBrowserManagerSession } from './session'
import { ManagerActionError } from './manager-errors'

const sessionToken = consumeBrowserManagerSession()

export const hasManagerSession = Boolean(sessionToken)

const requestTimeout = (path: string) =>
  path === '/api/action'
    ? 300000
    : path === '/api/state'
      ? 60000
      : path === '/api/update/apply'
        ? 30000
        : 15000

export interface ManagerActionResponse {
  ok: boolean
  message?: string
  ready?: boolean
  interactionRequired?: boolean
  identityCreated?: boolean
  publicKeyUpdated?: boolean
  alreadyRunning?: boolean
  autoStart?: boolean
}

export interface ManagerActionOptions {
  deleteIdentityFile?: boolean
  skipRemoteUninstall?: boolean
  bootstrapIdentityFile?: string
  autoStart?: boolean
}

let activeManagerRequests = 0
let hostTransitionActive = false

export function setHostTransitionActive(active: boolean): void {
  hostTransitionActive = active
}

export function isHostTransitionActive(): boolean {
  return hostTransitionActive
}

export function hasActiveManagerRequest(): boolean {
  return activeManagerRequests > 0 || hostTransitionActive
}

async function request<T>(path: string, init?: RequestInit, timeoutOverrideMs?: number): Promise<T> {
  const headers = new Headers(init?.headers)
  headers.set('Accept', 'application/json')
  if (sessionToken) {
    headers.set('X-Proxy-Manager-Token', sessionToken)
  }
  if (init?.body) {
    headers.set('Content-Type', 'application/json; charset=utf-8')
  }

  const tracksBusyHost = !path.startsWith('/api/heartbeat') && !path.startsWith('/api/update')
  if (tracksBusyHost) activeManagerRequests++
  const controller = new AbortController()
  const timeoutMs = timeoutOverrideMs ?? requestTimeout(path)
  const timeoutId = window.setTimeout(() => controller.abort(), timeoutMs)
  try {
    const response = await fetch(path, { ...init, headers, signal: controller.signal })
    if (!response.ok) {
      let message = 'Request failed (' + response.status + ')'
      let code: string | undefined
      let details: Record<string, string | number> | undefined
      try {
        const body = await response.json() as { error?: string; code?: string; details?: Record<string, string | number> }
        if (body.error) message = body.error
        code = body.code
        details = body.details
      } catch {
        // Keep the HTTP status as the useful fallback.
      }
      throw new ManagerActionError(message, code, details)
    }
    return await response.json() as T
  } catch (cause) {
    if (cause instanceof Error && cause.name === 'AbortError') {
      throw new ManagerActionError('The local manager did not respond in time.', 'MANAGER_TIMEOUT', { seconds: Math.round(timeoutMs / 1000) })
    }
    if (cause instanceof TypeError) {
      throw new ManagerActionError('Unable to connect to the local manager.', 'MANAGER_UNREACHABLE')
    }
    throw cause
  } finally {
    if (tracksBusyHost) activeManagerRequests = Math.max(0, activeManagerRequests - 1)
    window.clearTimeout(timeoutId)
  }
}

export function fetchState(): Promise<ManagerState> {
  return request<ManagerState>('/api/state')
}

export function sendHeartbeat(): Promise<{ ok: boolean }> {
  return request<{ ok: boolean }>('/api/heartbeat', { method: 'POST' })
}

export function fetchUpdateStatus(force = false, cachedOnly = false, timeoutOverrideMs?: number): Promise<UpdateStatus> {
  const path = !force && cachedOnly ? '/api/update?cached=1' : '/api/update'
  return request<UpdateStatus>(path, force ? { method: 'POST' } : undefined, timeoutOverrideMs)
}

export function startSelfUpdate(targetVersion?: string): Promise<SelfUpdateJobStatus> {
  return request<SelfUpdateJobStatus>('/api/update/apply', {
    method: 'POST',
    body: JSON.stringify({ targetVersion: targetVersion ?? '' }),
  })
}

export function restartManagerHost(): Promise<{ ok: boolean; restarting: boolean; targetVersion: string }> {
  return request<{ ok: boolean; restarting: boolean; targetVersion: string }>('/api/update/restart', {
    method: 'POST',
  }, 8000)
}

export function notifyWindowClosed(): void {
  if (!sessionToken || typeof fetch !== 'function') return
  try {
    void fetch('/api/window-closed', {
      method: 'POST',
      headers: {
        Accept: 'application/json',
        'X-Proxy-Manager-Token': sessionToken,
      },
      keepalive: true,
    })
  } catch {
    // Best-effort close notification when the browser window is shutting down.
  }
}

export function runAction(command: ManagerCommand, target?: TargetForm & { name: string }, options: ManagerActionOptions = {}): Promise<ManagerActionResponse> {
  return request<ManagerActionResponse>('/api/action', {
    method: 'POST',
    body: JSON.stringify({ command, target, ...options }),
  })
}
