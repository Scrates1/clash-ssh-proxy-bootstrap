import packageJson from '../../package.json'
import { useI18n } from '../i18n'
import type { UpdateStatus } from '../types'
import type { UpdatePreferences } from '../update-preferences'
import { Icon, LanguageSwitch } from './Primitives'
import type { SelfUpdatePhase } from './Primitives'

export interface SettingsPanelProps {
  update?: UpdateStatus
  prefs: UpdatePreferences
  checkingUpdate: boolean
  selfUpdatePhase: SelfUpdatePhase
  actionBusy: boolean
  targetCount: number
  autoStart: boolean
  autoStartDriftedCount: number
  autoStartSaving: boolean
  autoStartDisabled: boolean
  isElevated: boolean
  onSetAutoStart: (enabled: boolean) => void
  onToggleAutoCheck: () => void
  onCheckNow: () => void
  onApplyUpdate: () => void
  onRestartHost: () => void
  onSyncAllTargets: () => void
}

export function SettingsPanel({
  update,
  prefs,
  checkingUpdate,
  selfUpdatePhase,
  actionBusy,
  targetCount,
  autoStart,
  autoStartDriftedCount,
  autoStartSaving,
  autoStartDisabled,
  isElevated,
  onSetAutoStart,
  onToggleAutoCheck,
  onCheckNow,
  onApplyUpdate,
  onRestartHost,
  onSyncAllTargets,
}: SettingsPanelProps) {
  const { t } = useI18n()
  const currentVersion = update?.currentVersion || packageJson.version
  const updateBusy = actionBusy || checkingUpdate || selfUpdatePhase !== 'idle'

  return (
    <section className="settings-grid">
      <article className="settings-card">
        <div className="settings-card-copy">
          <div className="settings-icon">
            <Icon name="settings" size={19} />
          </div>
          <div>
            <span className="eyebrow">{t('SYSTEM SETTINGS')}</span>
            <h2>{t('Interface language')}</h2>
            <p>{t('Choose between English and Chinese. Your choice is saved on this PC.')}</p>
          </div>
        </div>
        <LanguageSwitch />
      </article>

      <article className="settings-card">
        <div className="settings-card-copy">
          <div className="settings-icon secure">
            <Icon name="lock" size={19} />
          </div>
          <div>
            <span className="eyebrow">{t('LOCAL PROXY')}</span>
            <h2>{t('Local configuration')}</h2>
            <p>{t('Configuration and credentials remain on this PC.')}</p>
          </div>
        </div>
      </article>

      <article className="settings-card settings-card-wide">
        <div className="settings-card-copy">
          <div className="settings-icon">
            <Icon name="power" size={19} />
          </div>
          <div>
            <span className="eyebrow">{t('STARTUP')}</span>
            <h2>{t('Start tunnels on Windows sign-in')}</h2>
            <p>
              {t('Automatically start enabled background tunnels after you sign in to Windows. Turning this off does not stop tunnels that are already running.')}
            </p>
            {autoStartSaving ? (
              <div className="settings-update-note" role="status">
                {t('Updating Windows scheduled task triggers…')}
              </div>
            ) : !isElevated ? (
              <div className="settings-update-note warn" role="status">
                {t('Administrator privileges are required to change startup settings. Reopen the manager with Open-ProxyManager.vbs and approve UAC.')}
              </div>
            ) : autoStartDriftedCount > 0 ? (
              <div className="settings-update-note warn" role="status">
                <span>
                  {t('{count} scheduled task(s) have logon triggers out of sync with this setting.', {
                    count: autoStartDriftedCount,
                  })}
                </span>
              </div>
            ) : (
              <div className="settings-update-note" role="status">
                {autoStart
                  ? t('Enabled tunnels start silently 15s after Windows sign-in without opening the manager window.')
                  : t('Tunnels will not start automatically at Windows sign-in. Currently running tunnels stay active.')}
              </div>
            )}
          </div>
        </div>

        <div className="settings-card-controls">
          <div className="settings-toggle-group">
            <button
              type="button"
              className={`toggle ${autoStart ? 'is-on' : ''}`}
              aria-label={t('Start on Windows sign-in')}
              aria-pressed={autoStart}
              disabled={autoStartDisabled || !isElevated}
              onClick={() => onSetAutoStart(!autoStart)}
            >
              <span />
            </button>
            <span>
              {t('Start on Windows sign-in')}: {autoStart ? t('On') : t('Off')}
            </span>
          </div>
          {isElevated && autoStartDriftedCount > 0 && (
            <button
              type="button"
              className="button ghost small"
              disabled={autoStartDisabled}
              onClick={() => onSetAutoStart(autoStart)}
            >
              <Icon name="refresh" size={14} />
              {t('Sync triggers')}
            </button>
          )}
        </div>
      </article>

      <article className="settings-card settings-card-wide">
        <div className="settings-card-copy">
          <div className="settings-icon">
            <Icon name="refresh" size={19} />
          </div>
          <div>
            <span className="eyebrow">{t('SOFTWARE UPDATES')}</span>
            <h2>{t('Version & updates')}</h2>
            <p>{t('Checks GitHub Releases periodically and notifies you when a newer stable version is published.')}</p>
            {update?.restartRequired && update.diskVersion ? (
              <div className="settings-update-note" role="status">
                <span>
                  {update.diskIsDowngrade
                    ? t('Local files changed to older v{disk} (running v{current})', {
                        disk: update.diskVersion,
                        current: currentVersion,
                      })
                    : t('Local files updated to v{disk} (running v{current})', {
                        disk: update.diskVersion,
                        current: currentVersion,
                      })}
                </span>
              </div>
            ) : update?.checkFailed ? (
              <div className="settings-update-note warn" role="status">
                {t('Unable to reach GitHub Releases right now. Check your network or local Clash proxy.')}
              </div>
            ) : update?.updateAvailable ? (
              <div className="settings-update-note" role="status">
                <span>
                  {t('New version v{latest} is available (current v{current}).', {
                    latest: update.latestVersion,
                    current: currentVersion,
                  })}
                </span>
                {prefs.skippedVersion === update.latestVersion && (
                  <span>{t('Reminder skipped for v{version}.', { version: update.latestVersion })}</span>
                )}
                <a href={update.releaseUrl} target="_blank" rel="noopener noreferrer">
                  {t('View release')}
                  <Icon name="external" size={13} />
                </a>
              </div>
            ) : (
              <div className="settings-update-note" role="status">
                {update?.checkedAt
                  ? t('You are on the latest version (v{version}).', { version: currentVersion })
                  : t('Current version: v{version}.', { version: currentVersion })}
              </div>
            )}
          </div>
        </div>

        <div className="settings-card-controls">
          <div className="settings-toggle-group">
            <button
              type="button"
              className={`toggle ${prefs.autoCheck ? 'is-on' : ''}`}
              aria-label={t('Automatic update reminders')}
              aria-pressed={prefs.autoCheck}
              disabled={selfUpdatePhase !== 'idle'}
              onClick={onToggleAutoCheck}
            >
              <span />
            </button>
            <span>
              {t('Automatic update reminders')}: {prefs.autoCheck ? t('On') : t('Off')}
            </span>
          </div>
          {update?.restartRequired && update.diskVersion && (
            <button type="button" className="button primary small" onClick={onRestartHost} disabled={updateBusy}>
              <Icon name="refresh" size={14} />
              {selfUpdatePhase === 'restarting' ? t('Restarting manager…') : t('Restart manager')}
            </button>
          )}
          {!update?.restartRequired && update?.updateAvailable && update.canSelfUpdate !== false && (
            <button type="button" className="button primary small" onClick={onApplyUpdate} disabled={updateBusy}>
              <Icon name="refresh" size={14} />
              {selfUpdatePhase === 'downloading'
                ? t('Downloading v{version}…', { version: update.latestVersion })
                : selfUpdatePhase === 'restarting'
                  ? t('Restarting manager…')
                  : t('Update to v{version}', { version: update.latestVersion })}
            </button>
          )}
          <button type="button" className="button ghost small" onClick={onCheckNow} disabled={updateBusy}>
            <Icon name="refresh" size={14} />
            {checkingUpdate ? t('Checking…') : t('Check for updates')}
          </button>
        </div>
      </article>

      {targetCount > 0 && (
        <article className="settings-card settings-card-wide">
          <div className="settings-card-copy">
            <div className="settings-icon">
              <Icon name="servers" size={19} />
            </div>
            <div>
              <span className="eyebrow">{t('TARGET MAINTENANCE')}</span>
              <h2>{t('Target runtime scripts')}</h2>
              <p>
                {t('Reinstalls Windows tunnel launchers and Linux proxy scripts across all configured targets (including disabled targets; active tunnels reconnect briefly).')}
              </p>
            </div>
          </div>
          <div className="settings-card-controls">
            <button type="button" className="button ghost small" onClick={onSyncAllTargets} disabled={updateBusy}>
              <Icon name="refresh" size={14} />
              {actionBusy ? t('Syncing targets…') : t('Sync all target scripts')}
            </button>
          </div>
        </article>
      )}
    </section>
  )
}
