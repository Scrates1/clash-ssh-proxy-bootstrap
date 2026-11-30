import { useCallback, useEffect, useRef, useState } from 'react'
import { fetchState, hasActiveManagerRequest, isHostTransitionActive, notifyWindowClosed, sendHeartbeat, setHostTransitionActive } from './api'
import { demoState, emptyState, normalizeState } from './manager-state'
import type { UiError } from './manager-errors'
import type { ManagerState } from './types'

export type BridgeStatus = 'checking' | 'connected' | 'offline'

export function useManagerSession(demoPreview: boolean) {
  const [manager, setManager] = useState<ManagerState>(() => demoPreview ? demoState : emptyState)
  const [selectedId, setSelectedId] = useState(() => demoPreview ? 'tgt-demo-tokyo' : '')
  const [loading, setLoading] = useState(!demoPreview)
  const [bridgeError, setBridgeError] = useState<UiError | null>(null)
  const [bridgeStatus, setBridgeStatus] = useState<BridgeStatus>(demoPreview ? 'connected' : 'checking')
  const loadRequestRef = useRef(0)
  const disconnectedRef = useRef(false)
  const refreshRequestedRef = useRef(false)

  const load = useCallback(async () => {
    if (demoPreview || isHostTransitionActive()) return
    refreshRequestedRef.current = false
    const requestId = ++loadRequestRef.current
    setLoading(true)
    setBridgeError(null)
    try {
      const next = normalizeState(await fetchState())
      if (requestId !== loadRequestRef.current || isHostTransitionActive()) return
      setManager(next)
      disconnectedRef.current = false
      setBridgeStatus('connected')
      setSelectedId((current) => {
        if (!next.targets.length) return ''
        return next.targets.some((target) => target.id === current) ? current : next.targets[0].id
      })
    } catch (cause) {
      if (requestId !== loadRequestRef.current || isHostTransitionActive()) return
      setBridgeStatus('offline')
      disconnectedRef.current = true
      setBridgeError({ cause, fallbackKey: 'Unable to reach the manager bridge.' })
    } finally {
      if (requestId === loadRequestRef.current) setLoading(false)
    }
  }, [demoPreview])

  useEffect(() => {
    if (demoPreview) return
    const timer = window.setTimeout(() => void load(), 0)
    return () => window.clearTimeout(timer)
  }, [demoPreview, load])

  useEffect(() => {
    if (demoPreview) return
    let disposed = false
    let inFlight = false
    const heartbeat = async (refresh = false) => {
      refreshRequestedRef.current ||= refresh
      if (inFlight || disposed) return
      if (hasActiveManagerRequest()) return
      inFlight = true
      try {
        await sendHeartbeat()
        if (disposed) return
        setBridgeStatus('connected')
        if (refreshRequestedRef.current || disconnectedRef.current) {
          refreshRequestedRef.current = false
          disconnectedRef.current = false
          void load()
        }
      } catch (cause) {
        if (disposed || isHostTransitionActive()) return
        disconnectedRef.current = true
        setBridgeStatus('offline')
        setBridgeError({ cause, fallbackKey: 'Unable to reach the manager bridge.' })
      } finally {
        inFlight = false
      }
    }
    const resume = () => { if (!document.hidden) void heartbeat(true) }
    const reconnect = () => { void heartbeat(true) }
    const handlePageHide = () => { notifyWindowClosed() }
    const timer = window.setInterval(() => void heartbeat(), 10000)
    window.addEventListener('focus', resume)
    document.addEventListener('visibilitychange', resume)
    window.addEventListener('online', reconnect)
    window.addEventListener('pagehide', handlePageHide)
    void heartbeat()
    return () => {
      disposed = true
      window.clearInterval(timer)
      window.removeEventListener('focus', resume)
      document.removeEventListener('visibilitychange', resume)
      window.removeEventListener('online', reconnect)
      window.removeEventListener('pagehide', handlePageHide)
    }
  }, [demoPreview, load])

  const markBridgeConnected = useCallback(() => {
    disconnectedRef.current = false
    setBridgeStatus('connected')
    setBridgeError(null)
  }, [])

  const beginHostTransition = useCallback(() => {
    loadRequestRef.current++
    setHostTransitionActive(true)
    setLoading(false)
    setBridgeError(null)
    setBridgeStatus('checking')
  }, [])

  const endHostTransition = useCallback(() => {
    setHostTransitionActive(false)
  }, [])

  return {
    manager,
    setManager,
    selectedId,
    setSelectedId,
    loading,
    bridgeError,
    setBridgeError,
    bridgeStatus,
    markBridgeConnected,
    beginHostTransition,
    endHostTransition,
    load,
  }
}
