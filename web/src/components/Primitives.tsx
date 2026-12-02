import type { ReactNode } from 'react'
import { useI18n } from '../i18n'
import type { HealthState, LogEntry, TaskState, UpdateStatus } from '../types'

export type IconName =
  | 'overview' | 'servers' | 'activity' | 'settings' | 'refresh' | 'plus'
  | 'arrow' | 'chevron' | 'more' | 'edit' | 'trash' | 'key' | 'external'
  | 'check' | 'warning' | 'terminal' | 'pulse' | 'lock' | 'power'

export function Icon({ name, size = 18 }: { name: IconName; size?: number }) {
  const paths: Record<IconName, ReactNode> = {
    overview: <><rect x="3" y="3" width="7" height="7" rx="1" /><rect x="14" y="3" width="7" height="7" rx="1" /><rect x="3" y="14" width="7" height="7" rx="1" /><rect x="14" y="14" width="7" height="7" rx="1" /></>,
    servers: <><rect x="3" y="4" width="18" height="6" rx="2" /><rect x="3" y="14" width="18" height="6" rx="2" /><path d="M7 7h.01M7 17h.01M11 7h6M11 17h6" /></>,
    activity: <><path d="M3 12h4l2.2-6 4.1 12 2.2-6H21" /><path d="M3 4v16M21 4v16" opacity=".25" /></>,
    settings: <><path d="M12 3v3M12 18v3M3 12h3M18 12h3M5.6 5.6l2.1 2.1M16.3 16.3l2.1 2.1M18.4 5.6l-2.1 2.1M7.7 16.3l-2.1 2.1" /><circle cx="12" cy="12" r="4" /></>,
    refresh: <><path d="M20 11a8 8 0 0 0-14.7-4L3 10" /><path d="M3 5v5h5M4 13a8 8 0 0 0 14.7 4L21 14" /><path d="M21 19v-5h-5" /></>,
    plus: <path d="M12 5v14M5 12h14" />,
    arrow: <path d="M5 12h13M13 6l6 6-6 6" />,
    chevron: <path d="m8 10 4 4 4-4" />,
    more: <><circle cx="5" cy="12" r="1" fill="currentColor" stroke="none" /><circle cx="12" cy="12" r="1" fill="currentColor" stroke="none" /><circle cx="19" cy="12" r="1" fill="currentColor" stroke="none" /></>,
    edit: <><path d="m4 16-.8 4.8L8 20l10.7-10.7a2.5 2.5 0 0 0-3.5-3.5L4.5 16.5Z" /><path d="m13.5 7.5 3 3" /></>,
    trash: <path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3" />,
    key: <><circle cx="8" cy="15" r="4" /><path d="m11 12 7-7 3 3-2 2 2 2-2 2-2-2-2 2" /></>,
    external: <><path d="M14 5h5v5M19 5l-8 8" /><path d="M19 14v4a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h4" /></>,
    check: <path d="m5 12 4.5 4.5L19 7" />,
    warning: <><path d="m12 4 9 16H3L12 4Z" /><path d="M12 9v5M12 17h.01" /></>,
    terminal: <><rect x="3" y="4" width="18" height="16" rx="2" /><path d="m7 9 3 3-3 3M13 15h4" /></>,
    pulse: <path d="M3 12h4l2-5 4 10 2-5h6" />,
    lock: <><rect x="5" y="10" width="14" height="10" rx="2" /><path d="M8 10V7a4 4 0 0 1 8 0v3" /></>,
    power: <><path d="M12 3v9" /><path d="M18.36 6.64a9 9 0 1 1-12.73 0" /></>,
  }

  return (
    <svg
      className="icon"
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      {paths[name]}
    </svg>
  )
}

export function statusLabel(status: HealthState) {
  return status === 'OK'
    ? 'Healthy'
    : status === 'FAIL'
      ? 'Failed'
      : status === 'BLOCKED'
        ? 'Blocked'
        : status === 'LEAK'
          ? 'Leak detected'
          : status === 'CHECKING'
            ? 'Checking'
            : status === 'RECOVERING'
              ? 'Recovering'
              : status === 'DISABLED'
                ? 'Disabled'
                : 'Unknown'
}

export function StatusBadge({ status, compact = false }: { status: HealthState; compact?: boolean }) {
  const { t } = useI18n()
  const tone = status === 'OK'
    ? 'good'
    : status === 'FAIL' || status === 'LEAK'
      ? 'bad'
      : status === 'BLOCKED' || status === 'DISABLED'
        ? 'muted'
        : 'pending'
  return (
    <span className={`status-badge ${tone} ${compact ? 'compact' : ''}`}>
      <span className="status-dot" />
      {t(statusLabel(status))}
    </span>
  )
}

export function TaskBadge({ state }: { state: TaskState }) {
  const { t } = useI18n()
  const tone = state === 'Running'
    ? 'good'
    : state === 'Missing'
      ? 'bad'
      : state === 'Disabled'
        ? 'muted'
        : 'pending'
  return (
    <span className={`task-badge ${tone}`}>
      <span className="status-dot" />
      {t(state)}
    </span>
  )
}

export function StatCard({
  label,
  value,
  hint,
  icon,
  tone,
}: {
  label: string
  value: string | number
  hint: string
  icon: IconName
  tone: 'blue' | 'green' | 'amber' | 'violet'
}) {
  return (
    <article className="stat-card">
      <div className={`stat-icon ${tone}`}>
        <Icon name={icon} size={19} />
      </div>
      <div className="stat-copy">
        <span>{label}</span>
        <strong>{value}</strong>
        <small>{hint}</small>
      </div>
    </article>
  )
}

export function Toggle({
  enabled,
  onChange,
  disabled = false,
}: {
  enabled: boolean
  onChange: () => void
  disabled?: boolean
}) {
  const { t } = useI18n()
  return (
    <button
      type="button"
      className={`toggle ${enabled ? 'is-on' : ''}`}
      aria-label={enabled ? t('Disable proxy') : t('Enable proxy')}
      aria-pressed={enabled}
      disabled={disabled}
      onClick={(event) => {
        event.stopPropagation()
        onChange()
      }}
    >
      <span />
    </button>
  )
}

export function EmptyState({ onAdd }: { onAdd: () => void }) {
  const { t } = useI18n()
  return (
    <div className="empty-state">
      <div className="empty-icon">
        <Icon name="servers" size={24} />
      </div>
      <h3>{t('No Linux targets yet')}</h3>
      <p>{t('Add your first target to start managing a secure SSH proxy tunnel.')}</p>
      <button type="button" className="button primary" onClick={onAdd}>
        <Icon name="plus" size={16} />
        {t('Add target')}
      </button>
    </div>
  )
}

export function LoadingState() {
  const { t } = useI18n()
  return (
    <div className="empty-state loading-state" role="status" aria-live="polite">
      <div className="empty-icon">
        <Icon name="refresh" size={24} />
      </div>
      <h3>{t('Loading live manager data…')}</h3>
      <p>{t('Waiting for the manager bridge to return current status.')}</p>
    </div>
  )
}

export function LanguageSwitch() {
  const { t, locale, setLocale } = useI18n()
  return (
    <div className="locale-switch" aria-label={t('Language')}>
      <button
        type="button"
        className={locale === 'en' ? 'active' : ''}
        aria-label={t('English')}
        aria-pressed={locale === 'en'}
        onClick={() => setLocale('en')}
      >
        EN
      </button>
      <span>/</span>
      <button
        type="button"
        className={locale === 'zh-CN' ? 'active' : ''}
        aria-label={t('Chinese')}
        aria-pressed={locale === 'zh-CN'}
        onClick={() => setLocale('zh-CN')}
      >
        中
      </button>
    </div>
  )
}

export function ErrorBanner({
  message,
  note,
  onDismiss,
  onRetry,
}: {
  message: string
  note?: string
  onDismiss: () => void
  onRetry?: () => void
}) {
  const { t } = useI18n()
  return (
    <div className="error-banner">
      <Icon name="warning" size={18} />
      <div className="error-copy">
        <span>{message}</span>
        {note && <small>{note}</small>}
      </div>
      <div className="error-actions">
        {onRetry && <button type="button" onClick={onRetry}>{t('Retry')}</button>}
        <button type="button" onClick={onDismiss}>{t('Dismiss')}</button>
      </div>
    </div>
  )
}

export type SelfUpdatePhase = 'idle' | 'downloading' | 'restarting'

export interface UpdateBannerProps {
  update: UpdateStatus
  phase: SelfUpdatePhase
  busy: boolean
  onApplyUpdate: () => void
  onRestartHost: () => void
  onRemindLater: () => void
  onSkipVersion: () => void
  onDisableReminders: () => void
}

export function UpdateBanner({
  update,
  phase,
  busy,
  onApplyUpdate,
  onRestartHost,
  onRemindLater,
  onSkipVersion,
  onDisableReminders,
}: UpdateBannerProps) {
  const { t } = useI18n()
  const targetVer = update.selfUpdate?.targetVersion || update.diskVersion || update.latestVersion

  if (phase !== 'idle') {
    return (
      <div className="update-banner" role="region" aria-label={t('Version & updates')}>
        <div className="update-banner-main">
          <div className="update-banner-icon">
            <Icon name="refresh" size={16} />
          </div>
          <div className="update-banner-copy">
            <strong>
              {phase === 'downloading'
                ? t('Downloading and verifying release v{version}…', { version: targetVer })
                : t('Restarting local manager and reconnecting…')}
            </strong>
            <small>{t('Active SSH proxy tunnels stay connected while the manager reloads.')}</small>
          </div>
        </div>
      </div>
    )
  }

  if (update.restartRequired && update.diskVersion) {
    return (
      <div className="update-banner" role="region" aria-label={t('Version & updates')}>
        <div className="update-banner-main">
          <div className="update-banner-icon">
            <Icon name="refresh" size={16} />
          </div>
          <div className="update-banner-copy">
            <strong>
              {update.diskIsDowngrade
                ? t('Local files changed to older v{disk} (running v{current})', {
                    disk: update.diskVersion,
                    current: update.currentVersion,
                  })
                : t('Local files updated to v{disk} (running v{current})', {
                    disk: update.diskVersion,
                    current: update.currentVersion,
                  })}
            </strong>
            <small>
              {update.diskIsDowngrade
                ? t('Restarting will load the older version currently on disk without stopping active tunnels.')
                : t('Restart the local manager to load the updated version without stopping active tunnels.')}
            </small>
          </div>
        </div>
        <div className="update-banner-actions">
          <button type="button" className="button primary small" onClick={onRestartHost} disabled={busy}>
            <Icon name="refresh" size={14} />
            {t('Restart manager')}
          </button>
        </div>
      </div>
    )
  }

  const canDirectUpdate = update.canSelfUpdate !== false
  return (
    <div className="update-banner" role="region" aria-label={t('Version & updates')}>
      <div className="update-banner-main">
        <div className="update-banner-icon">
          <Icon name="external" size={16} />
        </div>
        <div className="update-banner-copy">
          <strong>{t('Update available: v{latest}', { latest: update.latestVersion })}</strong>
          <small>
            {t('Current v{current}. Updating keeps your targets, SSH keys, and running tunnels intact.', {
              current: update.currentVersion,
            })}
          </small>
        </div>
      </div>
      <div className="update-banner-actions">
        {canDirectUpdate ? (
          <>
            <button type="button" className="button primary small" onClick={onApplyUpdate} disabled={busy}>
              <Icon name="refresh" size={14} />
              {t('Update to v{version}', { version: update.latestVersion })}
            </button>
            <a className="banner-link" href={update.releaseUrl} target="_blank" rel="noopener noreferrer">
              {t('View release')}
            </a>
          </>
        ) : (
          <a className="button primary small" href={update.releaseUrl} target="_blank" rel="noopener noreferrer">
            {t('View release')}
            <Icon name="external" size={14} />
          </a>
        )}
        <button type="button" className="banner-link" onClick={onRemindLater} disabled={busy}>
          {t('Remind later')}
        </button>
        <button type="button" className="banner-link" onClick={onSkipVersion} disabled={busy}>
          {t('Skip v{version}', { version: update.latestVersion })}
        </button>
        <button type="button" className="banner-link muted" onClick={onDisableReminders} disabled={busy}>
          {t('Don’t remind again')}
        </button>
      </div>
    </div>
  )
}

export function ActivityPanel({ logs, loading }: { logs: LogEntry[]; loading: boolean }) {
  const { t } = useI18n()
  return (
    <article className="activity-card activity-card-full">
      <div className="section-heading compact-heading">
        <div>
          <span className="eyebrow">{t('RECENT ACTIVITY')}</span>
          <h2>{t('All activity')}</h2>
        </div>
      </div>
      {logs.length === 0 ? (
        loading ? <LoadingState /> : <div className="activity-empty">{t('No activity yet')}</div>
      ) : (
        <div className="activity-list">
          {logs.map((entry) => (
            <div className="activity-item" key={entry.id}>
              <div className={`activity-marker ${entry.tone ?? 'default'}`}>
                <Icon
                  name={entry.tone === 'warning' ? 'warning' : entry.tone === 'success' ? 'check' : 'terminal'}
                  size={14}
                />
              </div>
              <div>
                <p>{t(entry.messageKey ?? entry.message, entry.messageValues)}</p>
                <span>{entry.time}</span>
              </div>
            </div>
          ))}
        </div>
      )}
    </article>
  )
}
