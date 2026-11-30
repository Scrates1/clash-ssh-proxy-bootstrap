import { FormEvent, useEffect, useRef, useState } from 'react'
import { runAction } from '../api'
import { useI18n } from '../i18n'
import { formatManagerError } from '../manager-errors'
import type { UiError } from '../manager-errors'
import { targetToForm } from '../manager-state'
import { findRemotePortConflict, suggestRemoteProxyPort, TARGET_NAME_HTML_PATTERN } from '../target-validation'
import type { Target, TargetForm } from '../types'
import { Icon } from './Primitives'
import type { IconName } from './Primitives'

export type TargetWizardStage =
  | 'details'
  | 'checking-ssh'
  | 'ssh-auth'
  | 'verifying-ssh'
  | 'ssh-ready'
  | 'installing'

function WizardSteps({ stage }: { stage: TargetWizardStage }) {
  const { t } = useI18n()
  const current = stage === 'details' ? 1 : stage === 'installing' ? 3 : 2
  const steps: Array<[number, string]> = [
    [1, 'Connection details'],
    [2, 'SSH key setup'],
    [3, 'Install & verify'],
  ]
  return (
    <div className="wizard-steps" aria-label={t('Add server steps')}>
      {steps.map(([number, label]) => (
        <div className={`wizard-step ${number === current ? 'active' : number < current ? 'complete' : ''}`} key={number}>
          <span>{number < current ? '✓' : number}</span>
          <strong>{t(label)}</strong>
        </div>
      ))}
    </div>
  )
}

function WizardStatus({ stage, message, error }: { stage: TargetWizardStage; message: string; error: boolean }) {
  const { t } = useI18n()
  const content = error
    ? {
        icon: 'warning' as IconName,
        title: stage === 'installing'
          ? 'Installation failed'
          : stage === 'checking-ssh'
            ? 'Unable to prepare SSH access.'
            : 'Unable to open SSH setup.',
        description: 'Check the message below and try again.',
      }
    : stage === 'ssh-ready'
      ? {
          icon: 'check' as IconName,
          title: 'SSH login is ready.',
          description: 'Key login was verified. You can close this window; the target’s access setting is unchanged.',
        }
      : stage === 'checking-ssh'
        ? {
            icon: 'refresh' as IconName,
            title: 'Checking SSH access…',
            description: 'The manager is checking key login before touching the Linux host.',
          }
        : stage === 'ssh-auth'
          ? {
              icon: 'key' as IconName,
              title: 'SSH key login needs one-time setup.',
              description: 'A separate PowerShell window will open. If SSH asks to trust the host first (yes/no), type yes and press Enter, then enter the Linux password at the password prompt. Password characters stay hidden (use right-click or Shift+Insert if Ctrl+V does not paste) and are never stored.',
            }
          : stage === 'verifying-ssh'
            ? {
                icon: 'check' as IconName,
                title: 'Verify SSH access',
                description: 'Finish the SSH setup window, then verify the connection here.',
              }
            : {
                icon: 'pulse' as IconName,
                title: 'Installing Linux integration and starting the tunnel…',
                description: 'The tunnel will be checked before this window closes.',
              }

  return (
    <div className="wizard-status">
      <div className={`wizard-status-icon ${error ? 'error' : ''}`}>
        <Icon name={content.icon} size={26} />
      </div>
      <h3>{t(content.title)}</h3>
      <p>{t(content.description)}</p>
      {message && (
        <div role={error ? 'alert' : 'status'} className={`wizard-message ${error ? 'error' : ''}`}>
          {message}
        </div>
      )}
    </div>
  )
}

export interface TargetModalProps {
  target?: Target
  sshOnly: boolean
  targets: Target[]
  demoMode: boolean
  onClose: () => void
  onRefresh: () => Promise<void>
  onDemoSubmit: (command: 'add' | 'update', form: TargetForm & { name: string }) => void
}

export function TargetModal({
  target,
  sshOnly,
  targets,
  demoMode,
  onClose,
  onRefresh,
  onDemoSubmit,
}: TargetModalProps) {
  const { t } = useI18n()
  const edit = Boolean(target) && !sshOnly
  const [form, setForm] = useState<TargetForm>(() => targetToForm(target))
  const [sshPortInput, setSshPortInput] = useState(() => String(target?.sshPort ?? 22))
  const [remotePortInput, setRemotePortInput] = useState(() => String(target?.remotePort ?? 17897))
  const [advancedOpen, setAdvancedOpen] = useState(false)
  const [bootstrapKeyOpen, setBootstrapKeyOpen] = useState(false)
  const [bootstrapIdentityFile, setBootstrapIdentityFile] = useState('')
  const [wizardStage, setWizardStage] = useState<TargetWizardStage>(() =>
    sshOnly ? (demoMode ? 'ssh-ready' : 'checking-ssh') : 'details'
  )
  const [wizardNoticeKey, setWizardNoticeKey] = useState('')
  const [modalError, setModalError] = useState<UiError | null>(null)
  const [busy, setBusy] = useState(false)
  const busyRef = useRef(false)
  const initialSshProbeRef = useRef(false)

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !busyRef.current) onClose()
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [onClose])

  const setModalBusy = (next: boolean) => {
    busyRef.current = next
    setBusy(next)
  }

  const normalizedTargetPayload = (candidate: TargetForm): TargetForm & { name: string } => ({
    ...candidate,
    name: target ? target.name : candidate.name,
  })

  const startSshBootstrap = async (candidate: TargetForm) => {
    if (busyRef.current) return
    setModalBusy(true)
    setWizardNoticeKey('')
    setModalError(null)
    try {
      const result = await runAction('bootstrap-key', normalizedTargetPayload(candidate))
      if (!result.ok) throw new Error(result.message ?? 'Unable to open SSH setup.')
      setWizardStage('verifying-ssh')
      setWizardNoticeKey(
        result.alreadyRunning
          ? 'SSH setup window is already open. Complete it, then verify the connection here.'
          : 'Finish the SSH setup window, then verify the connection here.'
      )
    } catch (cause) {
      setModalError({ cause, fallbackKey: 'Unable to open SSH setup.' })
    } finally {
      setModalBusy(false)
    }
  }

  const installNewTarget = async (candidate: TargetForm) => {
    setWizardStage('installing')
    setWizardNoticeKey('')
    setModalError(null)
    setModalBusy(true)
    try {
      const result = await runAction('add', normalizedTargetPayload(candidate))
      if (!result.ok) throw new Error(result.message ?? 'The operation failed.')
      await onRefresh()
      onClose()
    } catch (cause) {
      setModalError({ cause, fallbackKey: 'The operation failed.' })
    } finally {
      setModalBusy(false)
    }
  }

  const checkTargetSsh = async (candidate: TargetForm, verifying = false, installOnReady = true) => {
    if (busyRef.current) return
    setWizardStage(verifying ? 'verifying-ssh' : 'checking-ssh')
    setWizardNoticeKey('')
    setModalError(null)
    setModalBusy(true)
    let delegated = false
    try {
      const result = await runAction('prepare-ssh', normalizedTargetPayload(candidate))
      if (!result.ok) throw new Error(result.message ?? 'Unable to prepare SSH access.')
      if (result.ready) {
        if (installOnReady) {
          delegated = true
          busyRef.current = false
          await installNewTarget(candidate)
        } else {
          setWizardStage('ssh-ready')
          await onRefresh()
        }
        return
      }
      if (!installOnReady && !verifying) {
        delegated = true
        busyRef.current = false
        await startSshBootstrap(candidate)
        return
      }
      setWizardStage(verifying ? 'verifying-ssh' : 'ssh-auth')
      setWizardNoticeKey(
        verifying
          ? 'SSH key is still not ready. Finish the setup window and try again.'
          : 'SSH key login needs one-time setup.'
      )
    } catch (cause) {
      setModalError({ cause, fallbackKey: 'Unable to prepare SSH access.' })
    } finally {
      if (!delegated) setModalBusy(false)
    }
  }

  const startSshBootstrapWithKey = async (candidate: TargetForm, keyPath: string) => {
    if (busyRef.current) return
    setModalBusy(true)
    setWizardNoticeKey('')
    setModalError(null)
    let delegated = false
    try {
      const result = await runAction('bootstrap-key', normalizedTargetPayload(candidate), {
        bootstrapIdentityFile: keyPath,
      })
      if (!result.ok) throw new Error(result.message ?? 'Unable to open SSH setup.')
      if (sshOnly) {
        setWizardStage('ssh-ready')
        await onRefresh()
      } else {
        delegated = true
        busyRef.current = false
        await installNewTarget(candidate)
      }
    } catch (cause) {
      setModalError({ cause, fallbackKey: 'Unable to open SSH setup.' })
    } finally {
      if (!delegated) setModalBusy(false)
    }
  }

  useEffect(() => {
    if (!sshOnly || demoMode || initialSshProbeRef.current) return
    initialSshProbeRef.current = true
    void checkTargetSsh(form, false, false)
    // Run once when the SSH repair dialog mounts.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [sshOnly, demoMode])

  const showDetails = !sshOnly && (edit || wizardStage === 'details')
  const portsValid = Number.isInteger(form.sshPort) && form.sshPort >= 1 && form.sshPort <= 65535 &&
    Number.isInteger(form.remoteProxyPort) && form.remoteProxyPort >= 1 && form.remoteProxyPort <= 65535 &&
    sshPortInput.trim() !== '' && remotePortInput.trim() !== ''
  const portConflict = findRemotePortConflict(form, targets)
  const suggestedPort = portConflict ? suggestRemoteProxyPort(form, targets) : undefined

  const updateField = (key: keyof TargetForm, value: string) => {
    if (key === 'sshPort') {
      setSshPortInput(value)
      const parsed = Number.parseInt(value, 10)
      if (!Number.isNaN(parsed)) setForm((current) => ({ ...current, sshPort: parsed }))
      return
    }
    if (key === 'remoteProxyPort') {
      setRemotePortInput(value)
      const parsed = Number.parseInt(value, 10)
      if (!Number.isNaN(parsed)) setForm((current) => ({ ...current, remoteProxyPort: parsed }))
      return
    }
    setForm((current) => ({ ...current, [key]: value }))
  }

  const submitForm = async (event: FormEvent) => {
    event.preventDefault()
    if (!showDetails || busyRef.current || Boolean(portConflict) || !portsValid) return
    const payload = normalizedTargetPayload(form)
    if (!edit) {
      if (demoMode) {
        onDemoSubmit('add', payload)
        onClose()
      } else {
        await checkTargetSsh(payload, false, true)
      }
      return
    }
    if (demoMode) {
      onDemoSubmit('update', payload)
      onClose()
      return
    }
    setModalBusy(true)
    setModalError(null)
    try {
      const result = await runAction('update', payload)
      if (!result.ok) throw new Error(result.message ?? 'The operation failed.')
      await onRefresh()
      onClose()
    } catch (cause) {
      setModalError({ cause, fallbackKey: 'The operation failed.' })
    } finally {
      setModalBusy(false)
    }
  }

  const backToDetails = () => {
    setWizardStage('details')
    setWizardNoticeKey('')
    setModalError(null)
  }

  const renderedError = modalError ? formatManagerError(modalError.cause, t(modalError.fallbackKey), t) : ''
  const wizardMessage = renderedError || (wizardNoticeKey ? t(wizardNoticeKey) : '')
  const showBootstrapKeyOption = !edit && (wizardStage === 'ssh-auth' || wizardStage === 'verifying-ssh')

  return (
    <div
      className="modal-backdrop"
      onMouseDown={(event) => {
        if (event.target === event.currentTarget && !busy) onClose()
      }}
    >
      <form className="modal-card" role="dialog" aria-modal="true" aria-labelledby="target-modal-title" onSubmit={(event) => void submitForm(event)}>
        <div className="modal-header">
          <div>
            <span className="eyebrow">
              {sshOnly ? t('SSH key setup') : edit ? t('TARGET SETTINGS') : t('NEW TARGET')}
            </span>
            <h2 id="target-modal-title">
              {sshOnly
                ? t('Configure SSH for {name}', { name: target?.name ?? '' })
                : edit
                  ? t('Edit {name}', { name: target?.name ?? '' })
                  : t('Add Linux target')}
            </h2>
            <p>
              {sshOnly
                ? target?.destination
                : edit
                  ? t('Connection details are kept in your private local configuration.')
                  : t('Add a Linux server and route its account traffic through this PC’s Clash proxy.')}
            </p>
          </div>
          <button type="button" className="icon-button" onClick={onClose} disabled={busy} aria-label={t('Close')}>
            <span>×</span>
          </button>
        </div>

        {!edit && !sshOnly && <WizardSteps stage={wizardStage} />}

        {showDetails ? (
          <>
            <div className="form-grid">
              <label>
                <span>{t('Target name')}</span>
                <input
                  required
                  pattern={TARGET_NAME_HTML_PATTERN}
                  readOnly={edit}
                  disabled={busy}
                  value={form.name}
                  onChange={(event) => updateField('name', event.target.value)}
                  placeholder="edge-prod"
                />
              </label>
              <label>
                <span>{t('Linux host / IP')}</span>
                <input
                  required
                  readOnly={edit}
                  disabled={busy}
                  value={form.host}
                  onChange={(event) => updateField('host', event.target.value)}
                  placeholder="203.0.113.10"
                />
              </label>
              <label>
                <span>{t('Linux user')}</span>
                <input
                  required
                  readOnly={edit}
                  disabled={busy}
                  value={form.user}
                  onChange={(event) => updateField('user', event.target.value)}
                  placeholder="ubuntu"
                />
              </label>
              <label>
                <span>{t('SSH port')}</span>
                <input
                  required
                  type="number"
                  min="1"
                  max="65535"
                  disabled={busy}
                  value={sshPortInput}
                  onChange={(event) => updateField('sshPort', event.target.value)}
                />
              </label>
              <div className="remote-port-field">
                <label htmlFor="remote-proxy-port">
                  <span>{t('Remote proxy port')}</span>
                  <input
                    id="remote-proxy-port"
                    required
                    type="number"
                    min="1"
                    max="65535"
                    disabled={busy}
                    aria-invalid={Boolean(portConflict)}
                    aria-describedby={portConflict ? 'remote-proxy-port-help remote-proxy-port-error' : 'remote-proxy-port-help'}
                    value={remotePortInput}
                    onChange={(event) => updateField('remoteProxyPort', event.target.value)}
                  />
                </label>
                <p id="remote-proxy-port-help" className="field-help">
                  {t('Each target on the same host needs a different port, even when the Linux accounts differ.')}
                </p>
                {portConflict && (
                  <div id="remote-proxy-port-error" className="field-error" role="alert">
                    <p>
                      {t('Port {port} is already assigned to {name} ({user}) on this host.', {
                        port: form.remoteProxyPort,
                        name: portConflict.name,
                        user: portConflict.user,
                      })}
                    </p>
                    {suggestedPort !== undefined && (
                      <button
                        type="button"
                        className="button ghost"
                        disabled={busy}
                        onClick={() => updateField('remoteProxyPort', String(suggestedPort))}
                      >
                        {t('Use port {port}', { port: suggestedPort })}
                      </button>
                    )}
                    <p>{t('Suggestions exclude configured targets. The host is checked for other listeners before installation.')}</p>
                  </div>
                )}
              </div>
              <label>
                <span>{t('Scheduled task')}</span>
                <input
                  disabled={busy}
                  value={form.taskName}
                  onChange={(event) => updateField('taskName', event.target.value)}
                  placeholder="ClashProxyTo-edge-prod"
                />
              </label>
              <label className="wide">
                <span>{t('Extra NO_PROXY')} <em>{t('optional')}</em></span>
                <input
                  disabled={busy}
                  value={form.noProxyExtra}
                  onChange={(event) => updateField('noProxyExtra', event.target.value)}
                  placeholder="intranet.example.com, .internal"
                />
              </label>
            </div>

            {edit && (
              <p className="field-help">
                {t('To change the Linux host or account, remove this target and add a new one. SSH and proxy ports remain editable.')}
              </p>
            )}

            <button
              type="button"
              className="advanced-toggle"
              aria-expanded={advancedOpen}
              onClick={() => setAdvancedOpen((open) => !open)}
              disabled={busy}
            >
              <span>{t('Advanced SSH settings')}</span>
              <Icon name="chevron" size={16} />
            </button>
            {advancedOpen && (
              <div className="advanced-panel">
                <label className="wide">
                  <span>{t('SSH private key path')} <em>{t('optional')}</em></span>
                  <input
                    disabled={busy}
                    value={form.identityFile}
                    onChange={(event) => updateField('identityFile', event.target.value)}
                    placeholder="%LOCALAPPDATA%\\ClashSshProxy\\keys\\<target-id>.ed25519"
                  />
                </label>
                <p className="field-help">{t('Leave empty to generate a dedicated Ed25519 key for this target.')}</p>
              </div>
            )}
            {!edit && (
              <div className="notice">
                <Icon name="key" size={17} />
                <span>
                  {t('A dedicated Ed25519 key will be generated automatically. The manager will ask for a Linux password only once if needed, and never store it.')}
                </span>
              </div>
            )}
            {edit && renderedError && (
              <div className="wizard-message error" role="alert">
                {renderedError}
              </div>
            )}
          </>
        ) : (
          <>
            <WizardStatus stage={wizardStage} message={wizardMessage} error={Boolean(modalError)} />
            {showBootstrapKeyOption && (
              <div className="bootstrap-key-box">
                <button
                  type="button"
                  className="advanced-toggle"
                  aria-expanded={bootstrapKeyOpen}
                  onClick={() => setBootstrapKeyOpen((open) => !open)}
                  disabled={busy}
                >
                  <span>{t('Use an existing SSH key instead (for passwordless/cloud servers)')}</span>
                  <Icon name="chevron" size={16} />
                </button>
                {bootstrapKeyOpen && (
                  <div className="advanced-panel">
                    <label htmlFor="bootstrap-identity-file">
                      <span>{t('Existing SSH private key path')}</span>
                    </label>
                    <div className="bootstrap-key-row">
                      <input
                        id="bootstrap-identity-file"
                        disabled={busy}
                        value={bootstrapIdentityFile}
                        onChange={(event) => setBootstrapIdentityFile(event.target.value)}
                        placeholder="~/.ssh/id_ed25519"
                      />
                      <button
                        type="button"
                        className="button ghost"
                        disabled={busy || !bootstrapIdentityFile.trim()}
                        onClick={() => void startSshBootstrapWithKey(form, bootstrapIdentityFile.trim())}
                      >
                        {busy ? t('Deploying dedicated SSH key…') : t('Deploy with existing key')}
                      </button>
                    </div>
                    <p className="field-help">
                      {t('Used once to upload this target’s new dedicated public key. Your existing key is never saved or modified.')}
                    </p>
                  </div>
                )}
              </div>
            )}
          </>
        )}

        <div className="modal-actions">
          <button type="button" className="button ghost" onClick={onClose} disabled={busy}>
            {t(sshOnly ? 'Close' : 'Cancel')}
          </button>
          {!edit && !sshOnly && wizardStage !== 'details' && wizardStage !== 'installing' && (
            <button type="button" className="button ghost" onClick={backToDetails} disabled={busy}>
              {t('Back')}
            </button>
          )}
          {!edit && wizardStage === 'checking-ssh' && !busy && (
            <button
              type="button"
              className="button primary"
              onClick={() => void checkTargetSsh(form, sshOnly, !sshOnly)}
            >
              {t('Retry SSH check')}
              <Icon name="arrow" size={16} />
            </button>
          )}
          {!edit && wizardStage === 'ssh-auth' && (
            <button
              type="button"
              className="button primary"
              onClick={() => void startSshBootstrap(form)}
              disabled={busy}
            >
              {t('Open SSH setup')}
              <Icon name="external" size={16} />
            </button>
          )}
          {!edit && wizardStage === 'verifying-ssh' && (
            <>
              <button
                type="button"
                className="button ghost"
                onClick={() => void startSshBootstrap(form)}
                disabled={busy}
              >
                {t('Open SSH setup')}
              </button>
              <button
                type="button"
                className="button primary"
                onClick={() => void checkTargetSsh(form, true, !sshOnly)}
                disabled={busy}
              >
                {t('Verify SSH')}
                <Icon name="check" size={16} />
              </button>
            </>
          )}
          {!edit && wizardStage === 'installing' && !busy && Boolean(modalError) && (
            <>
              <button type="button" className="button ghost" onClick={backToDetails}>
                {t('Edit connection details')}
              </button>
              <button
                type="button"
                className="button primary"
                onClick={() => void installNewTarget(form)}
              >
                {t('Retry installation')}
                <Icon name="refresh" size={16} />
              </button>
            </>
          )}
          {showDetails && (
            <button
              type="submit"
              className="button primary"
              disabled={busy || Boolean(portConflict) || !portsValid}
            >
              {busy
                ? edit
                  ? t('Saving…')
                  : t('Checking SSH access…')
                : edit
                  ? t('Save changes')
                  : t('Continue to SSH check')}
              <Icon name="arrow" size={16} />
            </button>
          )}
        </div>
      </form>
    </div>
  )
}
