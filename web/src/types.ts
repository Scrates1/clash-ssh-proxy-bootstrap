export type HealthState =
  | 'OK'
  | 'FAIL'
  | 'CHECKING'
  | 'RECOVERING'
  | 'BLOCKED'
  | 'LEAK'
  | 'UNKNOWN'
  | 'DISABLED'

export type TaskState = 'Running' | 'Ready' | 'Disabled' | 'Queued' | 'Missing' | 'Unknown'

export type ManagerCommand =
  | 'status'
  | 'add'
  | 'update'
  | 'update-all'
  | 'enable'
  | 'disable'
  | 'remove'
  | 'prepare-ssh'
  | 'bootstrap-key'
  | 'set-autostart'

export interface Target {
  id: string
  name: string
  host: string
  user: string
  destination: string
  task: string
  taskState: TaskState
  enabled: boolean
  ssh: HealthState
  proxy: HealthState
  remotePort: number
  sshPort: number
  identityFile: string
  identityManaged: boolean
  noProxyExtra: string[]
  checkedAt?: string
  durationMs?: number
}

export interface LogEntry {
  id: string
  time: string
  message: string
  messageKey?: string
  messageValues?: Record<string, string | number>
  tone?: 'default' | 'success' | 'warning' | 'error'
}

export interface ConfigError {
  code: string
  message: string
}

export interface ManagerState {
  mode: 'live' | 'demo'
  configPath: string
  localProxy: {
    host: string
    port: number
    up: boolean
  }
  settings?: {
    autoStart: boolean
    autoStartDriftedCount: number
  }
  targets: Target[]
  logs: LogEntry[]
  checkedAt: string
  configError?: ConfigError
  runtime?: {
    currentVersion: string
    diskVersion: string
    restartRequired: boolean
    isElevated?: boolean
  }
}

export interface TargetForm {
  id: string
  name: string
  host: string
  user: string
  sshPort: number
  identityFile: string
  remoteProxyPort: number
  taskName: string
  noProxyExtra: string
}

export interface SelfUpdateJobStatus {
  jobId: string
  state: 'running' | 'ready-to-restart' | 'failed'
  stage: string
  targetVersion: string
  error?: string
  code?: string
}

export interface UpdateStatus {
  currentVersion: string
  diskVersion?: string
  restartRequired?: boolean
  diskIsDowngrade?: boolean
  latestVersion: string
  updateAvailable: boolean
  releaseUrl: string
  publishedAt?: string
  checkedAt?: string
  checkFailed?: boolean
  installKind?: 'archive' | 'git'
  canSelfUpdate?: boolean
  selfUpdateDisabledReason?: string
  selfUpdate?: SelfUpdateJobStatus
}
