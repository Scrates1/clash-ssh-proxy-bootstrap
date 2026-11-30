import { FormEvent, useEffect, useState } from 'react'
import { useI18n } from '../i18n'
import type { Target } from '../types'
import { Icon } from './Primitives'

export interface RemoveTargetDialogProps {
  target: Target
  busy: boolean
  onCancel: () => void
  onConfirm: (deleteIdentityFile: boolean, skipRemoteUninstall: boolean) => void
}

export function RemoveTargetDialog({
  target,
  busy,
  onCancel,
  onConfirm,
}: RemoveTargetDialogProps) {
  const { t } = useI18n()
  const [deleteIdentityFile, setDeleteIdentityFile] = useState(target.identityManaged)
  const [skipRemoteUninstall, setSkipRemoteUninstall] = useState(false)
  const effectiveDeleteIdentity = target.identityManaged && deleteIdentityFile

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !busy) onCancel()
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [busy, onCancel])

  const submit = (event: FormEvent) => {
    event.preventDefault()
    if (!busy) onConfirm(effectiveDeleteIdentity, skipRemoteUninstall)
  }

  const confirmLabel = busy
    ? t('Removing…')
    : skipRemoteUninstall
      ? effectiveDeleteIdentity
        ? t('Remove local target and private key')
        : t('Remove local target only')
      : effectiveDeleteIdentity
        ? t('Remove target and private key')
        : t('Remove target only')

  return (
    <div
      className="modal-backdrop"
      onMouseDown={(event) => {
        if (event.target === event.currentTarget && !busy) onCancel()
      }}
    >
      <form className="modal-card removal-card" role="dialog" aria-modal="true" aria-labelledby="remove-target-title" onSubmit={submit}>
        <div className="modal-header">
          <div>
            <span className="eyebrow">{t('REMOVE TARGET')}</span>
            <h2 id="remove-target-title">{t('Remove {name}?', { name: target.name })}</h2>
            <p>
              {skipRemoteUninstall
                ? t('This will stop the Windows tunnel and remove only the local scheduled task and configuration.')
                : target.identityManaged
                  ? t('This will stop the Windows tunnel and remove the Linux integration and public key.')
                  : t('This will stop the Windows tunnel and remove the Linux integration while keeping your external SSH key.')}
            </p>
          </div>
          <button type="button" className="icon-button" onClick={onCancel} disabled={busy} aria-label={t('Close')}>
            <span>×</span>
          </button>
        </div>

        <label className="removal-option">
          <input
            type="checkbox"
            checked={skipRemoteUninstall}
            onChange={(event) => {
              const checked = event.target.checked
              setSkipRemoteUninstall(checked)
              if (checked) setDeleteIdentityFile(false)
            }}
            disabled={busy}
          />
          <span>
            <strong>{t('Skip remote Linux cleanup (host is offline or unreachable)')}</strong>
            <small>
              {t('Removes only the Windows scheduled task and local config. Remote shell files and authorized_keys are not touched.')}
            </small>
          </span>
        </label>

        {target.identityManaged ? (
          <label className="removal-option">
            <input
              type="checkbox"
              checked={effectiveDeleteIdentity}
              onChange={(event) => setDeleteIdentityFile(event.target.checked)}
              disabled={busy}
            />
            <span>
              <strong>{t('Also delete this target’s private key')}</strong>
              <small>{t('The key is unique to this target and cannot be recovered after deletion.')}</small>
            </span>
          </label>
        ) : (
          <div className="notice">
            <Icon name="key" size={17} />
            <span>{t('This target uses an existing private key. The key file will be kept.')}</span>
          </div>
        )}

        <div className="removal-scope">
          <Icon name="warning" size={17} />
          <span>
            {skipRemoteUninstall
              ? target.identityManaged
                ? t('Only this target’s Windows task and local configuration will be removed (plus the dedicated local key if selected). Remote Linux files and authorized_keys are not modified.')
                : t('Only this target’s Windows task and local configuration will be removed. Your external SSH key and remote Linux files are not modified.')
              : target.identityManaged
                ? t('Only this target’s Windows task, remote integration, and public key will be removed; the dedicated key file is removed only if you select it. The Linux account itself will not be deleted.')
                : t('Only this target’s Windows task and remote shell integration will be removed; your external SSH key and remote authorized_keys are preserved. The Linux account itself will not be deleted.')}
          </span>
        </div>

        <div className="modal-actions">
          <button type="button" className="button ghost" onClick={onCancel} disabled={busy}>
            {t('Cancel')}
          </button>
          <button type="submit" className="button danger-button" disabled={busy}>
            {confirmLabel}
            <Icon name="trash" size={16} />
          </button>
        </div>
      </form>
    </div>
  )
}
