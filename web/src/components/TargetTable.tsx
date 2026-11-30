import { useI18n } from '../i18n'
import { isTargetActivelyRunning } from '../manager-state'
import type { Target } from '../types'
import { EmptyState, Icon, LoadingState, StatusBadge, statusLabel, TaskBadge, Toggle } from './Primitives'
import type { IconName } from './Primitives'

export interface TargetTableProps {
  targets: Target[]
  selected?: Target
  search: string
  loading: boolean
  busy: boolean
  onSearch: (value: string) => void
  onHealthCheck: () => void
  onAdd: () => void
  onSelect: (target: Target) => void
  onToggle: (target: Target) => void
}

export function TargetTable({
  targets,
  selected,
  search,
  loading,
  busy,
  onSearch,
  onHealthCheck,
  onAdd,
  onSelect,
  onToggle,
}: TargetTableProps) {
  const { t } = useI18n()
  return (
    <section className="targets-section">
      <div className="section-heading">
        <div>
          <span className="eyebrow">{t('MANAGED TARGETS')}</span>
          <h2>{t('Your Linux destinations')}</h2>
        </div>
        <div className="section-tools">
          <div className="search-box">
            <span>⌕</span>
            <input
              value={search}
              onChange={(event) => onSearch(event.target.value)}
              placeholder={t('Search targets')}
            />
          </div>
          <button type="button" className="button ghost small" onClick={onHealthCheck} disabled={loading || busy}>
            <Icon name="pulse" size={15} />
            {t('Health check')}
          </button>
        </div>
      </div>

      <div className="table-shell">
        {targets.length === 0 ? (
          loading ? <LoadingState /> : <EmptyState onAdd={onAdd} />
        ) : (
          <div className="target-table">
            <div className="table-head">
              <span>{t('Target')}</span>
              <span>{t('Connection')}</span>
              <span>{t('Task')}</span>
              <span>{t('Proxy health')}</span>
              <span>{t('Access')}</span>
              <span />
            </div>
            {targets.map((target) => {
              const avatarTone = target.proxy === 'OK'
                ? 'healthy'
                : target.proxy === 'FAIL' || target.proxy === 'LEAK'
                  ? 'attention'
                  : 'muted'
              return (
                <div
                  key={target.id}
                  className={`target-row ${target.id === selected?.id ? 'is-selected ' : ''}${target.proxy === 'LEAK' ? 'has-leak' : ''}`}
                  role="button"
                  tabIndex={0}
                  onClick={() => onSelect(target)}
                  onKeyDown={(event) => {
                    if (event.target !== event.currentTarget) return
                    if (event.key === 'Enter' || event.key === ' ') {
                      event.preventDefault()
                      onSelect(target)
                    }
                  }}
                >
                  <div className="target-cell target-name">
                    <div className={`target-avatar ${avatarTone}`}>{target.name.slice(0, 2).toUpperCase()}</div>
                    <div>
                      <strong>{target.name}</strong>
                      <span>{target.destination}</span>
                    </div>
                  </div>
                  <div className="target-cell connection-cell">
                    <div>
                      <span className="cell-label">{t('SSH')}</span>
                      <StatusBadge status={target.ssh} compact />
                    </div>
                    <span className="port-label">:{target.sshPort}</span>
                  </div>
                  <div className="target-cell task-cell">
                    <TaskBadge state={target.taskState} />
                    <span>{target.task}</span>
                  </div>
                  <div className="target-cell">
                    <StatusBadge status={target.proxy} />
                  </div>
                  <div className="target-cell access-cell">
                    <Toggle enabled={isTargetActivelyRunning(target)} disabled={loading || busy} onChange={() => onToggle(target)} />
                    <span>{target.enabled ? t('Enabled') : t('Disabled')}</span>
                  </div>
                  <div className="row-more">
                    <button
                      type="button"
                      className="icon-button"
                      onClick={(event) => {
                        event.stopPropagation()
                        onSelect(target)
                      }}
                      aria-label={t('Open {name}', { name: target.name })}
                    >
                      <Icon name="more" size={18} />
                    </button>
                  </div>
                </div>
              )
            })}
          </div>
        )}
      </div>
    </section>
  )
}

export interface TargetDetailsProps {
  selected?: Target
  actionBusy: boolean
  primaryIcon: IconName
  primaryAction: string
  onPrimary: () => void
  onEdit: () => void
  onPrepareSsh: () => void
  onRemove: () => void
  onAdd: () => void
  loading: boolean
  onClose: () => void
}

export function TargetDetails({
  selected,
  actionBusy,
  primaryIcon,
  primaryAction,
  onPrimary,
  onEdit,
  onPrepareSsh,
  onRemove,
  onAdd,
  loading,
  onClose,
}: TargetDetailsProps) {
  const { t } = useI18n()
  const controlsDisabled = actionBusy || loading
  return (
    <aside className="details-card">
      {selected ? (
        <>
          <div className="details-header">
            <div>
              <span className="eyebrow">{t('SELECTED TARGET')}</span>
              <h2>{selected.name}</h2>
            </div>
            <button type="button" className="icon-button" onClick={onClose} aria-label={t('Close target details')}>
              <span>×</span>
            </button>
          </div>
          <div className="details-status">
            <div className={`large-status ${selected.proxy === 'OK' ? 'good' : selected.proxy === 'FAIL' || selected.proxy === 'LEAK' ? 'bad' : 'muted'}`}>
              <span className="status-dot" />
              <strong>{t(statusLabel(selected.proxy))}</strong>
            </div>
            <span>
              {t('Checked {duration}', {
                duration: selected.durationMs ? `${selected.durationMs} ms` : t('recently'),
              })}
            </span>
          </div>
          <dl className="details-list">
            <div><dt>{t('Destination')}</dt><dd>{selected.destination}</dd></div>
            <div><dt>{t('Remote proxy')}</dt><dd>127.0.0.1:{selected.remotePort}</dd></div>
            <div><dt>{t('Scheduled task')}</dt><dd>{selected.task}</dd></div>
            <div><dt>{t('SSH identity')}</dt><dd>{selected.identityFile}</dd></div>
          </dl>
          <div className="details-actions">
            <button type="button" className="button primary full" onClick={onPrimary} disabled={controlsDisabled}>
              <Icon name={primaryIcon} size={16} />
              {actionBusy ? t('Working…') : t(primaryAction)}
            </button>
            <button type="button" className="button ghost full" onClick={onEdit} disabled={controlsDisabled}>
              <Icon name="edit" size={16} />
              {t('Edit details')}
            </button>
          </div>
          <div className="details-secondary">
            <button type="button" onClick={onPrepareSsh} disabled={controlsDisabled}>
              <Icon name="key" size={15} />
              {t('Configure SSH login')}
            </button>
            <button type="button" className="danger-link" onClick={onRemove} disabled={controlsDisabled}>
              <Icon name="trash" size={15} />
              {t('Remove target')}
            </button>
          </div>
        </>
      ) : loading ? (
        <LoadingState />
      ) : (
        <EmptyState onAdd={onAdd} />
      )}
    </aside>
  )
}
