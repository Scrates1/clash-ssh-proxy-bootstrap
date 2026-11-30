import { expect, it } from 'vitest'
import { formatManagerError, ManagerActionError } from './manager-errors'

const translate = (key: string, values?: Record<string, string | number>) =>
  key.replace(/\{(\w+)\}/g, (_, name: string) => String(values?.[name] ?? `{${name}}`))

it('turns a structured port error into a concrete recovery action', () => {
  const error = new ManagerActionError('raw error', 'REMOTE_PROXY_PORT_IN_USE', { host: 'linux.example.com', port: 18000 })
  expect(formatManagerError(error, 'fallback', translate)).toContain('Port 18000 on linux.example.com is already listening')
  expect(formatManagerError(error, 'fallback', translate)).toContain('Edit the connection details')
})

it('preserves unknown backend errors instead of hiding them behind a generic message', () => {
  expect(formatManagerError(new ManagerActionError('Host key verification failed', 'NEW_CODE'), 'fallback', translate)).toBe('Host key verification failed')
  expect(formatManagerError(null, 'fallback', translate)).toBe('fallback')
})

it('explains how to replace a target when its Linux connection is changed', () => {
  const error = new ManagerActionError('raw error', 'TARGET_CONNECTION_CHANGE_NOT_SUPPORTED', { name: 'edge' })
  expect(formatManagerError(error, 'fallback', translate)).toContain('account for edge cannot be changed in place')
  expect(formatManagerError(error, 'fallback', translate)).toContain('Remove this target')
})

it('explains how to recover from a local bridge connection or session failure', () => {
  const connection = new ManagerActionError('Failed to fetch', 'MANAGER_UNREACHABLE')
  expect(formatManagerError(connection, 'fallback', translate)).toContain('reopen the manager with Open-ProxyManager.vbs')
  const session = new ManagerActionError('Invalid manager session token.', 'INVALID_SESSION')
  expect(formatManagerError(session, 'fallback', translate)).toContain('current session')
  const timeout = new ManagerActionError('Request timed out', 'MANAGER_TIMEOUT', { seconds: 15 })
  expect(formatManagerError(timeout, 'fallback', translate)).toContain('within 15 seconds')
  expect(formatManagerError(timeout, 'fallback', translate)).toContain('An operation may still be running')
})

it('formats config, elevation, proxy, and bootstrap identity errors clearly', () => {
  expect(formatManagerError(new ManagerActionError('raw', 'DUPLICATE_IDENTITY'), 'fallback', translate)).toContain('share the same SSH private key')
  expect(formatManagerError(new ManagerActionError('raw', 'ELEVATION_REQUIRED'), 'fallback', translate)).toContain('Administrator privileges')
  expect(formatManagerError(new ManagerActionError('raw', 'HOST_KEY_NOT_TRUSTED', { destination: 'ubuntu@203.0.113.10' }), 'fallback', translate)).toContain('ubuntu@203.0.113.10')
  expect(formatManagerError(new ManagerActionError('raw', 'BOOTSTRAP_AUTH_FAILED', { destination: 'ubuntu@203.0.113.10' }), 'fallback', translate)).toContain('ssh-agent')
  expect(formatManagerError(new ManagerActionError('raw', 'LOCAL_PROXY_OFFLINE', { localProxy: '127.0.0.1:7897' }), 'fallback', translate)).toContain('127.0.0.1:7897')
  expect(formatManagerError(new ManagerActionError('raw', 'TARGET_ALREADY_EXISTS', { name: 'edge' }), 'fallback', translate)).toContain('edge already exists')
  expect(formatManagerError(new ManagerActionError('raw', 'SSH_AUTH_REQUIRED'), 'fallback', translate)).toContain('SSH key authentication')
  expect(formatManagerError(new ManagerActionError('Command does not support -WhatIf', 'WHATIF_NOT_SUPPORTED'), 'fallback', translate)).toContain('-WhatIf')
})
