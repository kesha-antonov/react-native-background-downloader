// UnsafeObject is used for dynamic key-value objects that codegen doesn't support
export type UnsafeObject = { [key: string]: string }

export type Headers = Record<string, string | null>

// External log callback for capturing logs in parent app
export type LogCallback = (tag: string, message: string, ...args: unknown[]) => void

/**
 * Configuration for notification text with pluralization support.
 * Use {count} placeholder for the number of downloads.
 */
export interface NotificationTexts {
  /** Title for individual download notification (default: "Download") */
  downloadTitle?: string
  /** Text shown when download is starting (default: "Starting download...") */
  downloadStarting?: string
  /** Text pattern for download progress. Use {progress} for percentage (default: "Downloading... {progress}%") */
  downloadProgress?: string
  /** Text shown when download is paused (default: "Paused") */
  downloadPaused?: string
  /** Text shown when download is finished (default: "Download complete") */
  downloadFinished?: string
  /** Label of the Cancel action on the progress notification (default: "Cancel").
   * Android 14+ only, and only when `showCancelAction` is enabled */
  downloadCancel?: string
  /** Title for group summary notification (default: "Downloads") */
  groupTitle?: string
  /** Text pattern for group summary. Use {count} for number of downloads.
   * Can be a string or function for pluralization (default: "{count} download(s) in progress") */
  groupText?: string | ((count: number) => string)
  /** Title of an upload's notification, Android 14+ (default: "Upload") */
  uploadTitle?: string
  /** Text pattern for upload progress, Android 14+. Use {progress} for percentage (default: "Uploading... {progress}%") */
  uploadProgress?: string
}

/**
 * Mode for notification display when grouping is enabled.
 * - 'individual': Show all notifications (default, current behavior)
 * - 'summaryOnly': Show only summary notification, minimize individual ones
 */
export type NotificationGroupingMode = 'individual' | 'summaryOnly'

/**
 * Configuration for notifications grouping.
 */
export interface NotificationsGroupingConfig {
  /** Enable notification grouping (default: false) */
  enabled: boolean
  /** Mode for notification display (default: 'individual') */
  mode?: NotificationGroupingMode
  /** Custom notification texts with optional pluralization */
  texts?: NotificationTexts
}

/**
 * iOS Data Protection level applied to the downloaded file (iOS only, ignored on Android).
 *
 * On iOS, files protected with `complete` become unreadable/unwritable while the device
 * is locked, which can make a background download fail to save when it finishes on a
 * locked device. The default `completeUntilFirstUserAuthentication` lets the file be
 * written while locked (after the first unlock since boot), which is what you almost
 * always want for background downloads.
 *
 * Maps to the NSFileProtection* constants.
 */
export type IosDataProtection =
  | 'complete'
  | 'completeUnlessOpen'
  | 'completeUntilFirstUserAuthentication'
  | 'none'

export interface Config {
  headers?: Headers
  progressInterval?: number
  progressMinBytes?: number
  isLogsEnabled?: boolean
  logCallback?: LogCallback
  maxParallelDownloads?: number
  allowsCellularAccess?: boolean
  /** Show download notifications (Android only, default: false). When false, creates minimal silent notifications (UIDT requires a notification) */
  showNotificationsEnabled?: boolean
  /**
   * Post a "download complete" notification when a download finishes
   * (Android 14+ only, default: false). Tapping it opens the saved file.
   * Requires `showNotificationsEnabled`; ignored in `summaryOnly` grouping mode.
   */
  showCompletionNotification?: boolean
  /**
   * Add a Cancel button to the download notification (Android 14+ only, default: false).
   * Tapping it stops the download and fires the task's `.error()` handler with
   * `errorCode = -1`, so only enable it if your app handles that.
   * Requires `showNotificationsEnabled`.
   */
  showCancelAction?: boolean
  /** Configuration for notifications grouping on Android */
  notificationsGrouping?: NotificationsGroupingConfig
  /**
   * Default iOS Data Protection level for downloaded files (iOS only).
   * Default: 'completeUntilFirstUserAuthentication'. Can be overridden per task.
   */
  iosDataProtection?: IosDataProtection
}

export type SetConfig = (config: Partial<Config>) => void

export type BeginHandlerParams = {
  expectedBytes: number
  headers: Headers
}

export type BeginHandler = (params: BeginHandlerParams) => void

export type ProgressHandlerParams = {
  bytesDownloaded: number
  bytesTotal: number
}

export type ProgressHandler = (params: ProgressHandlerParams) => void

export type DoneHandlerParams = {
  location: string
  bytesDownloaded: number
  bytesTotal: number
}

export type DoneHandler = (params: DoneHandlerParams) => void

export interface ErrorHandlerParams {
  error: string
  errorCode: number
}

export type ErrorHandler = (params: ErrorHandlerParams) => void

export type Metadata = Record<string, unknown>

export interface TaskInfoNative {
  id: string
  metadata: Metadata

  bytesDownloaded: number
  bytesTotal: number
  errorCode: number
  state: number
  destination?: string | null
  /** Android 14+: the notification's Cancel ended this download while the app wasn't running */
  cancelledByUser?: boolean | null
}

export interface TaskInfo {
  id: string
  metadata?: object
}

export type DownloadTaskState =
  | 'PENDING'
  | 'DOWNLOADING'
  | 'PAUSED'
  | 'DONE'
  | 'FAILED'
  | 'STOPPED'

export type DownloadParams = {
  url: string
  destination: string
  headers?: Headers
  isAllowedOverRoaming?: boolean
  isAllowedOverMetered?: boolean
  maxRedirects?: number
  /** Group ID for notification grouping (only used when grouping is enabled) */
  groupId?: string
  /** Group name displayed in notification (only used when grouping is enabled) */
  groupName?: string
  /** Notification title for this download, overriding `groupName` and the
   * configured `downloadTitle` text (Android 14+ only) */
  notificationTitle?: string
  /**
   * iOS Data Protection level for this download's file (iOS only).
   * Overrides the global `iosDataProtection` from setConfig.
   */
  iosDataProtection?: IosDataProtection
}

export interface DownloadTask {
  id: string
  state: DownloadTaskState
  metadata: Metadata
  errorCode: number
  bytesDownloaded: number
  bytesTotal: number
  /** Android 14+: the notification's Cancel ended this download while the app wasn't running,
   * so no error handler ran. getExistingDownloadTasks returns such a task, PAUSED, until it is stopped */
  cancelledByUser: boolean
  downloadParams?: DownloadParams

  begin: (handler: BeginHandler) => DownloadTask
  progress: (handler: ProgressHandler) => DownloadTask
  done: (handler: DoneHandler) => DownloadTask
  error: (handler: ErrorHandler) => DownloadTask

  beginHandler?: BeginHandler
  progressHandler?: ProgressHandler
  doneHandler?: DoneHandler
  errorHandler?: ErrorHandler

  setDownloadParams: (params: DownloadParams) => void
  start: () => void
  pause: () => Promise<void>
  resume: () => Promise<void>
  stop: () => Promise<void>

  tryParseJson: (metadata?: string | Metadata) => Metadata | null
}

export type getExistingDownloadTasks = () => Promise<DownloadTask[]>

export interface DownloadOption {
  id: string
  url: string
  destination: string
  headers?: Headers | undefined
  metadata?: object
  isAllowedOverRoaming?: boolean
  isAllowedOverMetered?: boolean
}

export type Download = (options: DownloadOption) => DownloadTask
export type CompleteHandler = (id: string) => void

export interface Directories {
  documents: string
}

// Upload-specific types
export type UploadBeginHandlerParams = {
  expectedBytes: number
}

export type UploadBeginHandler = (params: UploadBeginHandlerParams) => void

export type UploadProgressHandlerParams = {
  bytesUploaded: number
  bytesTotal: number
}

export type UploadProgressHandler = (params: UploadProgressHandlerParams) => void

export type UploadPartResult = {
  // 1-based, matching the position in partUrls and S3's part numbers
  partNumber: number
  responseCode: number
  responseBody: string
  // Lowercased header names, e.g. responseHeaders.etag
  responseHeaders: Record<string, string>
  bytes: number
}

export type UploadDoneHandlerParams = {
  // For an upload with partUrls: the last part's response
  responseCode: number
  responseBody: string
  // Lowercased header names, e.g. responseHeaders.etag
  responseHeaders: Record<string, string>
  // Set for an upload with partUrls, in part order
  parts?: UploadPartResult[]
  bytesUploaded: number
  bytesTotal: number
}

export type UploadDoneHandler = (params: UploadDoneHandlerParams) => void

export interface UploadErrorHandlerParams {
  error: string
  errorCode: number
}

export type UploadErrorHandler = (params: UploadErrorHandlerParams) => void

export type UploadTaskState =
  | 'PENDING'
  | 'UPLOADING'
  | 'PAUSED'
  | 'DONE'
  | 'FAILED'
  | 'STOPPED'

export interface UploadTaskInfoNative {
  id: string
  metadata: Metadata

  bytesUploaded: number
  bytesTotal: number
  errorCode: number
  state: number
  responseCode?: number | null
  responseBody?: string | null
  responseHeaders?: Record<string, string> | null
  parts?: UploadPartResult[] | null
}

export interface UploadTaskInfo {
  id: string
  metadata?: object
}

export type UploadParams = {
  // Not needed with partUrls
  url?: string
  source: string
  // Defaults to POST, or PUT with partUrls
  method?: 'POST' | 'PUT' | 'PATCH'
  headers?: Headers
  fieldName?: string
  mimeType?: string
  parameters?: Record<string, string>
  /**
   * Upload `source` in parts, one URL per part (e.g. S3 multipart upload with a
   * presigned UploadPart URL each). Part `i` is sent as the raw body to `partUrls[i]`;
   * can't be combined with `fieldName` or `parameters`.
   */
  partUrls?: string[]
  /**
   * Bytes per part, the last part taking what's left. Defaults to
   * `Math.ceil(fileSize / partUrls.length)`. The upload fails if the parts don't
   * cover the file exactly.
   */
  partSize?: number
  /**
   * Android 14+: milliseconds the upload keeps its background job after it finishes,
   * waiting for `completeHandler(id)` - so whatever the app does with the result,
   * such as telling its server, still has network in the background. iOS waits up
   * to 25 s. 0 ends the job with the response (default: 25000).
   */
  androidCompleteHandlerTimeout?: number
  isAllowedOverRoaming?: boolean
  isAllowedOverMetered?: boolean
}

export interface UploadTask {
  id: string
  state: UploadTaskState
  metadata: Metadata
  errorCode: number
  bytesUploaded: number
  bytesTotal: number
  uploadParams?: UploadParams
  // Set once the upload is done (also on a finished task from getExistingUploadTasks)
  responseCode?: number
  responseBody?: string
  responseHeaders?: Record<string, string>
  parts?: UploadPartResult[]

  begin: (handler: UploadBeginHandler) => UploadTask
  progress: (handler: UploadProgressHandler) => UploadTask
  done: (handler: UploadDoneHandler) => UploadTask
  error: (handler: UploadErrorHandler) => UploadTask

  beginHandler?: UploadBeginHandler
  progressHandler?: UploadProgressHandler
  doneHandler?: UploadDoneHandler
  errorHandler?: UploadErrorHandler

  setUploadParams: (params: UploadParams) => void
  start: () => void
  pause: () => Promise<void>
  resume: () => Promise<void>
  stop: () => Promise<void>

  tryParseJson: (metadata?: string | Metadata) => Metadata | null
}

export type getExistingUploadTasks = () => Promise<UploadTask[]>

export interface UploadOption {
  id: string
  url?: string
  source: string
  method?: 'POST' | 'PUT' | 'PATCH'
  headers?: Headers | undefined
  metadata?: object
  fieldName?: string
  mimeType?: string
  parameters?: Record<string, string>
  partUrls?: string[]
  partSize?: number
  androidCompleteHandlerTimeout?: number
  isAllowedOverRoaming?: boolean
  isAllowedOverMetered?: boolean
}

export type Upload = (options: UploadOption) => UploadTask
export type CompleteUploadHandler = (id: string) => void
