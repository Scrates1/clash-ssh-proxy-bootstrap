import { useEffect, useMemo, useRef, useState } from 'react'
import packageJson from '../package.json'
import { fetchUpdateStatus, hasManagerSession, restartManagerHost, runAction, startSelfUpdate } from './api'
import type { ManagerActionOptions } from './api'
import {
  ActivityPanel,
  ErrorBanner,
  Icon,
  LanguageSwitch,
  StatCard,
  UpdateBanner,
} from './components/Primitives'
import type { IconName, SelfUpdatePhase } from './components/Primitives'
import { RemoveTargetDialog } from './components/RemoveTargetDialog'
import { SettingsPanel } from './components/SettingsPanel'
import { TargetModal } from './components/TargetModal'
import { TargetDetails, TargetTable } from './components/TargetTable'
import { useI18n } from './i18n'
import { formatManagerError, ManagerActionError } from './manager-errors'
import type { UiError } from './manager-errors'
import {
  formatTime,
  getTargetToggleCommand,
  isTargetActivelyRunning,
  now,
  targetToForm,
} from './manager-state'
import type { LogEntry, ManagerCommand, Target, TargetForm, UpdateStatus } from './types'
import {
  DEFAULT_REMIND_LATER_MS,
  readUpdatePreferences,
  saveUpdatePreferences,
  shouldShowSidebarUpdateBadge,
  shouldShowUpdateBanner,
} from './update-preferences'
import type { UpdatePreferences } from './update-preferences'
import { useManagerSession } from './use-manager-session'

const demoPreview = !hasManagerSession && new URLSearchParams(window.location.search).get('demo') === '1'

type ModalState =
  | { kind: 'new' }
  | { kind: 'edit'; target: Target }
  | { kind: 'ssh'; target: Target }

function App() {
  const { t } = useI18n()
  const {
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
  } = useManagerSession(demoPreview)

  const [search, setSearch] = useState('')
  const [actionBusy, setActionBusy] = useState(false)
  const [autoStartSaving, setAutoStartSaving] = useState(false)
  const [actionError, setActionError] = useState<UiError | null>(null)
  const [modalState, setModalState] = useState<ModalState>()
  const [activeNav, setActiveNav] = useState('Overview')
  const [detailsOpen, setDetailsOpen] = useState(false)
  const [removeTarget, setRemoveTarget] = useState<Target>()
  const [dismissedConfigError, setDismissedConfigError] = useState('')
  const [updateStatus, setUpdateStatus] = useState<UpdateStatus>()
  const [updatePrefs, setUpdatePrefs] = useState<UpdatePreferences>(readUpdatePreferences)
  const [checkingUpdate, setCheckingUpdate] = useState(false)
  const [selfUpdatePhase, setSelfUpdatePhase] = useState<SelfUpdatePhase>('idle')
  const autoCheckedUpdateRef = useRef(false)
  const updateRequestIdRef = useRef(0)

  const updatePreferences = (patch: Partial<UpdatePreferences>) => {
    setUpdatePrefs((current) => {
      const next = { ...current, ...patch }
      saveUpdatePreferences(next)
      return next
    })
  }

  const effectiveUpdateStatus = useMemo<UpdateStatus | undefined>(() => {
    if (updateStatus) {
      if (manager.runtime?.restartRequired && !updateStatus.restartRequired) {
        return {
          ...updateStatus,
          currentVersion: manager.runtime.currentVersion,
          diskVersion: manager.runtime.diskVersion,
          restartRequired: true,
          updateAvailable: false,
        }
      }
      return updateStatus
    }
    if (manager.runtime?.currentVersion) {
      return {
        currentVersion: manager.runtime.currentVersion,
        diskVersion: manager.runtime.diskVersion,
        restartRequired: manager.runtime.restartRequired,
        latestVersion: manager.runtime.diskVersion || manager.runtime.currentVersion,
        updateAvailable: false,
        releaseUrl: 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/latest',
      }
    }
    return undefined
  }, [updateStatus, manager.runtime])

  useEffect(() => {
    if (demoPreview || !updatePrefs.autoCheck || autoCheckedUpdateRef.current || !manager.checkedAt) return
    autoCheckedUpdateRef.current = true
    const reqId = ++updateRequestIdRef.current
    void fetchUpdateStatus(false)
      .then((status) => {
        if (reqId === updateRequestIdRef.current) setUpdateStatus(status)
      })
      .catch(() => {})
  }, [manager.checkedAt, updatePrefs.autoCheck])

  const checkUpdatesNow = async () => {
    if (checkingUpdate || selfUpdatePhase !== 'idle') return
    setCheckingUpdate(true)
    updatePreferences({ skippedVersion: '', snoozedUntil: 0 })
    const reqId = ++updateRequestIdRef.current
    try {
      if (manager.mode === 'demo') {
        setUpdateStatus({
          currentVersion: packageJson.version,
          latestVersion: packageJson.version,
          updateAvailable: false,
          releaseUrl: 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/latest',
          checkedAt: new Date().toISOString(),
        })
      } else {
        const latest = await fetchUpdateStatus(true)
        if (reqId === updateRequestIdRef.current) setUpdateStatus(latest)
      }
    } catch {
      if (reqId === updateRequestIdRef.current) {
        setUpdateStatus((current) => ({
          ...current,
          currentVersion: current?.currentVersion ?? packageJson.version,
          latestVersion: current?.latestVersion ?? packageJson.version,
          updateAvailable: current?.updateAvailable ?? false,
          releaseUrl: current?.releaseUrl ?? 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/latest',
          checkFailed: true,
        }))
      }
    } finally {
      setCheckingUpdate(false)
    }
  }

  const sleep = (ms: number) => new Promise<void>((resolve) => window.setTimeout(resolve, ms))

  const handleRestartHost = async (expectedVersion?: string) => {
    if (actionBusy) return
    const targetVer = expectedVersion || effectiveUpdateStatus?.diskVersion || ''
    setActionError(null)
    beginHostTransition()
    setSelfUpdatePhase('restarting')
    try {
      try {
        await restartManagerHost()
      } catch (cause) {
        if (cause instanceof ManagerActionError && cause.code && !['MANAGER_UNREACHABLE', 'MANAGER_TIMEOUT'].includes(cause.code)) {
          throw cause
        }
      }
      const deadline = Date.now() + 22000
      while (Date.now() < deadline) {
        await sleep(550)
        try {
          const status = await fetchUpdateStatus(false, true, 2500)
          if ((!targetVer || status.currentVersion === targetVer) && !status.restartRequired) {
            window.location.reload()
            return
          }
        } catch (pollErr) {
          if (pollErr instanceof ManagerActionError && pollErr.code === 'INVALID_SESSION') {
            endHostTransition()
            setSelfUpdatePhase('idle')
            setBridgeError({ cause: pollErr, fallbackKey: 'Unable to reach the manager bridge.' })
            return
          }
        }
      }
      throw new ManagerActionError('Unable to connect to the local manager.', 'MANAGER_UNREACHABLE')
    } catch (cause) {
      endHostTransition()
      setSelfUpdatePhase('idle')
      setActionError({ cause, fallbackKey: 'The operation failed.' })
    }
  }

  const handleApplySelfUpdate = async () => {
    if (actionBusy || selfUpdatePhase !== 'idle') return
    if (effectiveUpdateStatus?.restartRequired && effectiveUpdateStatus.diskVersion) {
      await handleRestartHost(effectiveUpdateStatus.diskVersion)
      return
    }
    setActionError(null)
    setSelfUpdatePhase('downloading')
    try {
      const accepted = await startSelfUpdate(effectiveUpdateStatus?.latestVersion)
      if (accepted.state === 'ready-to-restart') {
        await handleRestartHost(accepted.targetVersion || effectiveUpdateStatus?.latestVersion)
        return
      }
      const deadline = Date.now() + 160000
      while (Date.now() < deadline) {
        await sleep(650)
        const polled = await fetchUpdateStatus(false, true, 4000)
        setUpdateStatus(polled)
        const job = polled.selfUpdate
        if (job?.state === 'failed') {
          throw new ManagerActionError(job.error || 'The operation failed.', job.code || 'UPDATE_FAILED')
        }
        if (job?.state === 'ready-to-restart' || polled.restartRequired) {
          await handleRestartHost(job?.targetVersion || polled.diskVersion || effectiveUpdateStatus?.latestVersion)
          return
        }
      }
      throw new ManagerActionError('Timed out downloading release package.', 'UPDATE_DOWNLOAD_TIMEOUT')
    } catch (cause) {
      endHostTransition()
      setSelfUpdatePhase('idle')
      setActionError({ cause, fallbackKey: 'The operation failed.' })
    }
  }

  const snoozeUpdate = () => updatePreferences({ snoozedUntil: Date.now() + DEFAULT_REMIND_LATER_MS })
  const skipUpdateVersion = () => {
    if (effectiveUpdateStatus?.latestVersion) {
      updatePreferences({ skippedVersion: effectiveUpdateStatus.latestVersion, snoozedUntil: 0 })
    }
  }
  const disableAutoUpdate = () => updatePreferences({ autoCheck: false })
  const toggleAutoUpdate = () => {
    const nextAutoCheck = !updatePrefs.autoCheck
    if (nextAutoCheck) autoCheckedUpdateRef.current = false
    updatePreferences({ autoCheck: nextAutoCheck, snoozedUntil: 0 })
  }

  useEffect(() => {
    if (!detailsOpen || modalState || removeTarget) return
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !actionBusy) setDetailsOpen(false)
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [detailsOpen, modalState, removeTarget, actionBusy])

  const showUpdateBanner = (shouldShowUpdateBanner(effectiveUpdateStatus, updatePrefs) || selfUpdatePhase !== 'idle') && Boolean(effectiveUpdateStatus)
  const showSidebarUpdate = shouldShowSidebarUpdateBadge(effectiveUpdateStatus, updatePrefs)
  const uiBusy = actionBusy || selfUpdatePhase !== 'idle'

  const formattedBridgeError = bridgeError
    ? formatManagerError(bridgeError.cause, t(bridgeError.fallbackKey), t)
    : ''
  const formattedActionError = actionError
    ? formatManagerError(actionError.cause, t(actionError.fallbackKey), t)
    : ''
  const configErrorMessage = manager.configError && manager.configError.message !== dismissedConfigError
    ? formatManagerError(
        new ManagerActionError(manager.configError.message, manager.configError.code),
        manager.configError.message,
        t
      )
    : ''

  const bannerMessage = formattedBridgeError || formattedActionError || configErrorMessage
  const bannerNote = formattedBridgeError
    ? manager.checkedAt
      ? t('Showing the last successful snapshot.')
      : t('No live data loaded yet.')
    : configErrorMessage && !formattedActionError
      ? t('Status checks are paused until the configuration error is fixed.')
      : undefined
  const canRetryBanner = Boolean(formattedBridgeError || (!formattedActionError && configErrorMessage))
  const dismissBanner = () => {
    if (bridgeError) setBridgeError(null)
    else if (actionError) setActionError(null)
    else if (manager.configError) setDismissedConfigError(manager.configError.message)
  }

  const selected = manager.targets.find((target) => target.id === selectedId) ?? manager.targets[0]
  const filteredTargets = useMemo(
    () =>
      manager.targets.filter((target) =>
        `${target.name} ${target.host} ${target.user}`.toLowerCase().includes(search.toLowerCase())
      ),
    [manager.targets, search]
  )
  const checkedLabel = manager.checkedAt ? formatTime(manager.checkedAt) : t('Not checked yet')
  const stats = useMemo(
    () => ({
      total: manager.targets.length,
      active: manager.targets.filter((target) => target.enabled && target.taskState === 'Running').length,
      healthy: manager.targets.filter((target) => target.proxy === 'OK').length,
      attention: manager.targets.filter((target) => !['OK', 'BLOCKED', 'DISABLED'].includes(target.proxy)).length,
    }),
    [manager.targets]
  )

  const navigate = (view: string) => {
    setActiveNav(view)
    if (view !== 'Targets') setDetailsOpen(false)
  }

  const addLog = (message: string, tone: LogEntry['tone'] = 'default', values?: Record<string, string | number>) =>
    setManager((current) => ({
      ...current,
      logs: [{ id: String(Date.now()), time: now(), message, messageKey: message, messageValues: values, tone }, ...current.logs].slice(0, 12),
    }))

  const applyDemoMutation = (command: 'add' | 'update', target: TargetForm & { name: string }) => {
    if (command === 'add') {
      const next: Target = {
        ...target,
        id: target.id,
        destination: `${target.user}@${target.host}`,
        task: target.taskName || `ClashProxyTo-${target.name}`,
        taskState: 'Running',
        enabled: true,
        ssh: 'OK',
        proxy: 'OK',
        remotePort: target.remoteProxyPort,
        identityManaged: !target.identityFile,
        identityFile: target.identityFile || `%LOCALAPPDATA%\\ClashSshProxy\\keys\\${target.id}.ed25519`,
        noProxyExtra: target.noProxyExtra.split(',').map((item) => item.trim()).filter(Boolean),
        durationMs: 64,
      }
      setManager((current) => ({ ...current, targets: [...current.targets, next] }))
      setSelectedId(next.id)
      addLog('Added {name} and started its proxy tunnel.', 'success', { name: next.name })
      return
    }
    setManager((current) => ({
      ...current,
      targets: current.targets.map((item) =>
        item.id === target.id
          ? {
              ...item,
              host: target.host,
              user: target.user,
              destination: `${target.user}@${target.host}`,
              sshPort: target.sshPort,
              remotePort: target.remoteProxyPort,
              task: target.taskName || item.task,
              identityFile: target.identityFile,
              noProxyExtra: target.noProxyExtra.split(',').map((item) => item.trim()).filter(Boolean),
            }
          : item
      ),
    }))
    addLog('Updated {name}.', 'success', { name: target.name })
  }

  const mutate = async (
    command: ManagerCommand,
    target?: TargetForm & { name: string },
    options: ManagerActionOptions = {}
  ) => {
    if (actionBusy) return
    setActionBusy(true)
    setActionError(null)
    try {
      if (manager.mode === 'demo') {
        if ((command === 'enable' || command === 'disable') && target) {
          setManager((current) => ({
            ...current,
            targets: current.targets.map((item) =>
              item.id === target.id
                ? {
                    ...item,
                    enabled: command === 'enable',
                    taskState: command === 'enable' ? 'Running' : 'Disabled',
                    proxy: command === 'enable' ? 'OK' : 'BLOCKED',
                  }
                : item
            ),
          }))
          addLog(
            command === 'enable' ? 'Enabled proxy access for {name}.' : 'Disabled proxy access for {name}.',
            'success',
            { name: target.name }
          )
        } else if (command === 'remove' && target) {
          setManager((current) => ({
            ...current,
            targets: current.targets.filter((item) => item.id !== target.id),
          }))
          addLog('Removed {name}.', 'warning', { name: target.name })
        } else if (command === 'status') {
          addLog('Health check completed.', 'default')
        } else if (command === 'update-all') {
          addLog('Synced all target scripts.', 'success')
        } else if (command === 'set-autostart' && typeof options.autoStart === 'boolean') {
          const nextAutoStart = options.autoStart
          setManager((current) => ({
            ...current,
            settings: {
              autoStart: nextAutoStart,
              autoStartDriftedCount: 0,
            },
          }))
          addLog(
            nextAutoStart
              ? 'Enabled start on Windows sign-in for background tunnels.'
              : 'Disabled start on Windows sign-in for background tunnels.',
            'success'
          )
        }
      } else {
        const result = await runAction(command, target, options)
        markBridgeConnected()
        if (!result.ok) throw new Error(result.message ?? 'The operation failed.')
        await load()
      }
    } catch (cause) {
      setActionError({ cause, fallbackKey: 'The operation failed.' })
    } finally {
      setActionBusy(false)
    }
  }

  const handleSetAutoStart = async (nextAutoStart: boolean) => {
    if (actionBusy || selfUpdatePhase !== 'idle') return
    setAutoStartSaving(true)
    try {
      await mutate('set-autostart', undefined, { autoStart: nextAutoStart })
    } finally {
      setAutoStartSaving(false)
    }
  }

  const toggleTargetRow = (target: Target) => {
    if (target.taskState === 'Missing') {
      setDetailsOpen(false)
      setModalState({ kind: 'edit', target })
      return
    }
    void mutate(getTargetToggleCommand(target), { ...targetToForm(target), name: target.name })
  }

  const primaryAction = selected
    ? selected.taskState === 'Missing'
      ? 'Edit / update'
      : isTargetActivelyRunning(selected)
        ? 'Disable proxy'
        : 'Enable proxy'
    : 'Select a target'
  const primaryIcon: IconName =
    primaryAction === 'Disable proxy' ? 'lock' : primaryAction === 'Edit / update' ? 'edit' : 'arrow'

  const handlePrimary = () => {
    if (!selected) return
    if (selected.taskState === 'Missing') {
      setDetailsOpen(false)
      setModalState({ kind: 'edit', target: selected })
      return
    }
    void mutate(getTargetToggleCommand(selected), { ...targetToForm(selected), name: selected.name })
  }

  const handleInsight = () => {
    if (stats.attention) {
      setSelectedId(
        manager.targets.find((target) => !['OK', 'BLOCKED', 'DISABLED'].includes(target.proxy))?.id ?? selectedId
      )
      setDetailsOpen(true)
      navigate('Targets')
    } else {
      navigate('Activity')
    }
  }

  const sessionLabel = manager.mode === 'demo'
    ? t('Preview mode')
    : bridgeStatus === 'connected'
      ? t('Live session')
      : bridgeStatus === 'checking'
        ? t('Connecting…')
        : t('Manager unavailable')
  const connectionLabel = manager.mode === 'demo'
    ? t('Design preview')
    : bridgeStatus === 'connected'
      ? t('Connected to manager')
      : bridgeStatus === 'checking'
        ? t('Connecting to manager')
        : t('Manager unavailable')

  return (
    <div className="app-shell">
      <aside className="sidebar">
        <div className="brand">
          <div className="brand-mark"><Icon name="pulse" size={21} /></div>
          <div><strong>{t('Proxy Manager')}</strong><span>{t('SSH access control')}</span></div>
        </div>
        <div className="sidebar-section">
          <span className="sidebar-label">{t('Workspace')}</span>
          <nav>
            {([['Overview', 'overview'], ['Targets', 'servers'], ['Activity', 'activity']] as [string, IconName][]).map(
              ([label, icon]) => (
                <button
                  key={label}
                  type="button"
                  className={`nav-item ${activeNav === label ? 'active' : ''}`}
                  onClick={() => navigate(label)}
                >
                  <Icon name={icon} size={18} />
                  <span>{t(label)}</span>
                  {label === 'Targets' && <span className="nav-count">{stats.total}</span>}
                </button>
              )
            )}
          </nav>
        </div>
        <div className="sidebar-section sidebar-bottom">
          <span className="sidebar-label">{t('System')}</span>
          <button
            type="button"
            className={`nav-item ${activeNav === 'Settings' ? 'active' : ''}`}
            onClick={() => navigate('Settings')}
          >
            <Icon name="settings" size={18} />
            <span>{t('Settings')}</span>
          </button>
          <div className="secure-card">
            <div className="secure-icon"><Icon name="lock" size={16} /></div>
            <div><strong>{t('Local only')}</strong><span>{t('Credentials stay on this PC.')}</span></div>
          </div>
        </div>
        <div className="sidebar-footer">
          <span className={`connection-dot ${manager.mode === 'demo' ? 'demo' : bridgeStatus}`} />
          {connectionLabel}
          <span className="version">v{effectiveUpdateStatus?.currentVersion || packageJson.version}</span>
          {showSidebarUpdate && effectiveUpdateStatus && (
            <button type="button" className="update-pill" onClick={() => navigate('Settings')}>
              ↑ v{effectiveUpdateStatus.restartRequired && effectiveUpdateStatus.diskVersion ? effectiveUpdateStatus.diskVersion : effectiveUpdateStatus.latestVersion}
            </button>
          )}
        </div>
      </aside>

      <main className="main-shell">
        <header className="topbar">
          <div className="breadcrumbs">
            <span>{t('Workspace')}</span>
            <Icon name="chevron" size={14} />
            <strong>{t(activeNav)}</strong>
          </div>
          <div className="topbar-actions">
            <LanguageSwitch />
            <span className={`mode-pill ${manager.mode === 'demo' ? 'demo' : `live ${bridgeStatus}`}`}>
              <span className="status-dot" />
              {sessionLabel}
            </span>
            <button type="button" className="avatar" aria-label={t('Account')} onClick={() => navigate('Settings')}>
              PM
            </button>
          </div>
        </header>

        <div className="content">
          {activeNav === 'Overview' && (
            <>
              <section className="page-heading">
                <div>
                  <span className="eyebrow">{t('CONTROL CENTER')}</span>
                  <h1>{t('Proxy control center')}</h1>
                  <p>{t('See every Linux tunnel at a glance and keep your proxy access under control.')}</p>
                </div>
                <div className="heading-actions">
                  {loading && !manager.checkedAt && (
                    <span className="loading-indicator" role="status">
                      <Icon name="refresh" size={14} />
                      {t('Loading live manager data…')}
                    </span>
                  )}
                  <button type="button" className="button ghost" onClick={() => void load()} disabled={loading || actionBusy}>
                    <Icon name="refresh" size={16} />
                    {loading ? t('Refreshing…') : t('Refresh status')}
                  </button>
                  <button
                    type="button"
                    className="button primary"
                    onClick={() => setModalState({ kind: 'new' })}
                    disabled={loading || actionBusy}
                  >
                    <Icon name="plus" size={16} />
                    {t('Add target')}
                  </button>
                </div>
              </section>
              {bannerMessage && (
                <ErrorBanner
                  message={bannerMessage}
                  note={bannerNote}
                  onRetry={canRetryBanner ? () => void load() : undefined}
                  onDismiss={dismissBanner}
                />
              )}
              {showUpdateBanner && effectiveUpdateStatus && (
                <UpdateBanner
                  update={effectiveUpdateStatus}
                  phase={selfUpdatePhase}
                  busy={uiBusy}
                  onApplyUpdate={() => void handleApplySelfUpdate()}
                  onRestartHost={() => void handleRestartHost()}
                  onRemindLater={snoozeUpdate}
                  onSkipVersion={skipUpdateVersion}
                  onDisableReminders={disableAutoUpdate}
                />
              )}
              <section className="stats-grid">
                <StatCard label={t('Managed targets')} value={stats.total} hint={t('Across this workspace')} icon="servers" tone="blue" />
                <StatCard
                  label={t('Active tunnels')}
                  value={stats.active}
                  hint={stats.total ? t('{percent}% of targets', { percent: Math.round((stats.active / stats.total) * 100) }) : t('Nothing running')}
                  icon="activity"
                  tone="green"
                />
                <StatCard
                  label={t('Healthy now')}
                  value={stats.healthy}
                  hint={stats.healthy ? t('Proxy probes passing') : t('Run a health check')}
                  icon="check"
                  tone="violet"
                />
                <StatCard
                  label={t('Needs attention')}
                  value={stats.attention}
                  hint={stats.attention ? t('Review before relying on it') : t('Everything looks good')}
                  icon="warning"
                  tone="amber"
                />
              </section>
              <section className="overview-grid">
                <article className={`local-card ${manager.localProxy.up ? 'up' : 'down'}`}>
                  <div className="card-topline">
                    <div className="local-title">
                      <div className="local-icon"><Icon name="pulse" size={20} /></div>
                      <div><span className="eyebrow">{t('LOCAL PROXY')}</span><h2>{t('Clash endpoint')}</h2></div>
                    </div>
                    <span className={`availability ${manager.localProxy.up ? 'up' : 'down'}`}>
                      <span className="status-dot" />
                      {manager.localProxy.up ? t('Operational') : t('Offline')}
                    </span>
                  </div>
                  <div className="endpoint">
                    <strong>{manager.localProxy.host}:{manager.localProxy.port}</strong>
                    <span>{t('Requests from enabled tunnels are routed through this local listener.')}</span>
                  </div>
                  <div className="local-footer">
                    <div><span className="metric-label">{t('Last checked')}</span><strong>{checkedLabel}</strong></div>
                    <div><span className="metric-label">{t('Transport')}</span><strong>HTTP / SOCKS5</strong></div>
                    <button type="button" className="text-button" onClick={() => void load()} disabled={loading || actionBusy}>
                      {loading ? t('Refreshing…') : t('Run check')} <Icon name="arrow" size={15} />
                    </button>
                  </div>
                </article>
                <article className="insight-card">
                  <div className="card-topline">
                    <div>
                      <span className="eyebrow">{t('QUICK INSIGHT')}</span>
                      <h2>{stats.attention ? t('One tunnel needs a look') : t('All systems look good')}</h2>
                    </div>
                    <div className={`insight-icon ${stats.attention ? 'warning' : 'good'}`}>
                      <Icon name={stats.attention ? 'warning' : 'check'} size={19} />
                    </div>
                  </div>
                  <p>
                    {stats.attention
                      ? t('A failed proxy probe is isolated from the healthy targets. Open the target details to inspect or restart it.')
                      : t('Your enabled targets are running and proxy probes are passing.')}
                  </p>
                  <button type="button" className="insight-link" onClick={handleInsight}>
                    {stats.attention ? t('Review attention items') : t('View activity')} <Icon name="arrow" size={15} />
                  </button>
                </article>
              </section>
            </>
          )}

          {activeNav === 'Targets' && (
            <>
              <section className="page-heading">
                <div>
                  <span className="eyebrow">{t('MANAGED TARGETS')}</span>
                  <h1>{t('Your Linux destinations')}</h1>
                  <p>{t('Add, inspect, and control every SSH proxy tunnel from one place.')}</p>
                </div>
                <div className="heading-actions">
                  <button type="button" className="button ghost" onClick={() => void load()} disabled={loading || actionBusy}>
                    <Icon name="refresh" size={16} />
                    {loading ? t('Refreshing…') : t('Refresh status')}
                  </button>
                  <button
                    type="button"
                    className="button primary"
                    onClick={() => setModalState({ kind: 'new' })}
                    disabled={loading || actionBusy}
                  >
                    <Icon name="plus" size={16} />
                    {t('Add target')}
                  </button>
                </div>
              </section>
              {bannerMessage && (
                <ErrorBanner
                  message={bannerMessage}
                  note={bannerNote}
                  onRetry={canRetryBanner ? () => void load() : undefined}
                  onDismiss={dismissBanner}
                />
              )}
              {showUpdateBanner && effectiveUpdateStatus && (
                <UpdateBanner
                  update={effectiveUpdateStatus}
                  phase={selfUpdatePhase}
                  busy={uiBusy}
                  onApplyUpdate={() => void handleApplySelfUpdate()}
                  onRestartHost={() => void handleRestartHost()}
                  onRemindLater={snoozeUpdate}
                  onSkipVersion={skipUpdateVersion}
                  onDisableReminders={disableAutoUpdate}
                />
              )}
              <TargetTable
                targets={filteredTargets}
                selected={selected}
                search={search}
                loading={loading}
                busy={actionBusy}
                onSearch={setSearch}
                onHealthCheck={() => void mutate('status')}
                onAdd={() => setModalState({ kind: 'new' })}
                onSelect={(target) => {
                  setSelectedId(target.id)
                  setDetailsOpen(true)
                }}
                onToggle={toggleTargetRow}
              />
              {detailsOpen && selected && (
                <div className="details-drawer-layer">
                  <button
                    type="button"
                    className="details-drawer-scrim"
                    onClick={() => setDetailsOpen(false)}
                    aria-label={t('Close target details')}
                  />
                  <aside className="details-drawer">
                    <TargetDetails
                      selected={selected}
                      actionBusy={actionBusy}
                      primaryIcon={primaryIcon}
                      primaryAction={primaryAction}
                      onPrimary={handlePrimary}
                      onEdit={() => {
                        setDetailsOpen(false)
                        setModalState({ kind: 'edit', target: selected })
                      }}
                      onPrepareSsh={() => setModalState({ kind: 'ssh', target: selected })}
                      onRemove={() => setRemoveTarget(selected)}
                      onAdd={() => setModalState({ kind: 'new' })}
                      loading={loading}
                      onClose={() => setDetailsOpen(false)}
                    />
                  </aside>
                </div>
              )}
            </>
          )}

          {activeNav === 'Activity' && (
            <>
              <section className="page-heading">
                <div>
                  <span className="eyebrow">{t('RECENT ACTIVITY')}</span>
                  <h1>{t('Activity log')}</h1>
                  <p>{t('Review manager events, health checks, and tunnel changes.')}</p>
                </div>
                <div className="heading-actions">
                  <button type="button" className="button ghost" onClick={() => void load()} disabled={loading || actionBusy}>
                    <Icon name="refresh" size={16} />
                    {loading ? t('Refreshing…') : t('Refresh status')}
                  </button>
                </div>
              </section>
              {bannerMessage && (
                <ErrorBanner
                  message={bannerMessage}
                  note={bannerNote}
                  onRetry={canRetryBanner ? () => void load() : undefined}
                  onDismiss={dismissBanner}
                />
              )}
              <ActivityPanel logs={manager.logs} loading={loading} />
            </>
          )}

          {activeNav === 'Settings' && (
            <>
              <section className="page-heading">
                <div>
                  <span className="eyebrow">{t('SYSTEM SETTINGS')}</span>
                  <h1>{t('Settings')}</h1>
                  <p>{t('Local manager preferences and connection details.')}</p>
                </div>
              </section>
              {bannerMessage && (
                <ErrorBanner
                  message={bannerMessage}
                  note={bannerNote}
                  onRetry={canRetryBanner ? () => void load() : undefined}
                  onDismiss={dismissBanner}
                />
              )}
              <SettingsPanel
                update={effectiveUpdateStatus}
                prefs={updatePrefs}
                checkingUpdate={checkingUpdate}
                selfUpdatePhase={selfUpdatePhase}
                actionBusy={actionBusy}
                targetCount={manager.targets.length}
                autoStart={manager.settings?.autoStart ?? true}
                autoStartDriftedCount={manager.settings?.autoStartDriftedCount ?? 0}
                autoStartSaving={autoStartSaving}
                autoStartDisabled={
                  uiBusy ||
                  Boolean(manager.configError) ||
                  (manager.mode === 'live' && (bridgeStatus !== 'connected' || !manager.checkedAt))
                }
                isElevated={manager.mode === 'demo' || manager.runtime?.isElevated !== false}
                onSetAutoStart={(next) => void handleSetAutoStart(next)}
                onToggleAutoCheck={toggleAutoUpdate}
                onCheckNow={() => void checkUpdatesNow()}
                onApplyUpdate={() => void handleApplySelfUpdate()}
                onRestartHost={() => void handleRestartHost()}
                onSyncAllTargets={() => void mutate('update-all')}
              />
            </>
          )}
        </div>

        <footer className="app-footer">
          <span>
            <span className={`connection-dot ${manager.mode === 'demo' ? 'demo' : bridgeStatus}`} />
            {connectionLabel}
          </span>
          <span>{t('Config: {path}', { path: manager.configPath })}</span>
          <span>{t('Updated {time}', { time: checkedLabel })}</span>
        </footer>
      </main>

      {modalState && (
        <TargetModal
          key={modalState.kind === 'new' ? 'new' : `${modalState.kind}-${modalState.target.id}`}
          target={modalState.kind === 'new' ? undefined : modalState.target}
          sshOnly={modalState.kind === 'ssh'}
          targets={manager.targets}
          demoMode={manager.mode === 'demo'}
          onClose={() => setModalState(undefined)}
          onRefresh={async () => {
            markBridgeConnected()
            await load()
          }}
          onDemoSubmit={applyDemoMutation}
        />
      )}

      {removeTarget && (
        <RemoveTargetDialog
          target={removeTarget}
          busy={actionBusy}
          onCancel={() => setRemoveTarget(undefined)}
          onConfirm={(deleteIdentityFile, skipRemoteUninstall) => {
            const target = removeTarget
            setRemoveTarget(undefined)
            setDetailsOpen(false)
            void mutate('remove', { ...targetToForm(target), name: target.name }, { deleteIdentityFile, skipRemoteUninstall })
          }}
        />
      )}
    </div>
  )
}

export default App
