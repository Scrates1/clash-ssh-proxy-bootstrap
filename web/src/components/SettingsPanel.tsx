import packageJson from '../../package.json'
import { useI18n } from '../i18n'
import type { UpdateStatus } from '../types'
import type { UpdatePreferences } from '../update-preferences'
import { Icon, LanguageSwitch } from './Primitives'

export interface SettingsPanelProps {
  update?: UpdateStatus
  prefs: UpdatePreferences
  checkingUpdate: boolean
  onToggleAutoCheck: () => void
  onCheckNow: () => void
}

export function SettingsPanel({
  update,
  prefs,
  checkingUpdate,
  onToggleAutoCheck,
  onCheckNow,
}: SettingsPanelProps) {
  const { t } = useI18n()
  const currentVersion = update?.currentVersion || packageJson.version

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
            <Icon name="refresh" size={19} />
          </div>
          <div>
            <span className="eyebrow">{t('SOFTWARE UPDATES')}</span>
            <h2>{t('Version & updates')}</h2>
            <p>{t('Checks GitHub Releases periodically and notifies you when a newer stable version is published.')}</p>
            {update?.checkFailed ? (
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
              onClick={onToggleAutoCheck}
            >
              <span />
            </button>
            <span>
              {t('Automatic update reminders')}: {prefs.autoCheck ? t('On') : t('Off')}
            </span>
          </div>
          <button type="button" className="button ghost small" onClick={onCheckNow} disabled={checkingUpdate}>
            <Icon name="refresh" size={14} />
            {checkingUpdate ? t('Checking…') : t('Check for updates')}
          </button>
        </div>
      </article>
    </section>
  )
}
