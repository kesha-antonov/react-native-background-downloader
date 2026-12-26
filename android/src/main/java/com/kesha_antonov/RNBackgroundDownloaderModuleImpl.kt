package com.kesha_antonov

import android.app.DownloadManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.util.Log
import com.kesha_antonov.handlers.OnBegin
import com.kesha_antonov.handlers.OnProgress
import com.kesha_antonov.handlers.OnProgressState
import com.kesha_antonov.interfaces.BeginCallback
import com.kesha_antonov.uidt.UIDTUploadJobs
import com.kesha_antonov.utils.HeaderUtils
import com.kesha_antonov.utils.ReadableConverters
import com.kesha_antonov.utils.RedirectResolver
import com.kesha_antonov.utils.StorageManager
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReadableArray
import com.facebook.react.bridge.ReadableMap
import com.facebook.react.bridge.ReadableType
import com.facebook.react.bridge.WritableMap
import com.facebook.react.modules.core.DeviceEventManagerModule
import org.json.JSONObject
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future

class RNBackgroundDownloaderModuleImpl(private val reactContext: ReactApplicationContext) {

  companion object {
    const val NAME = "RNBackgroundDownloader"

    // What the notification's Cancel reports to JS (CANCELLED in JS)
    const val CANCELLED_BY_USER_MESSAGE = "Download cancelled by user"
    const val CANCELLED_BY_USER_ERROR_CODE = -1

    private val stateMap = mapOf(
      DownloadManager.STATUS_FAILED to DownloadConstants.TASK_CANCELING,
      DownloadManager.STATUS_PAUSED to DownloadConstants.TASK_SUSPENDED,
      DownloadManager.STATUS_PENDING to DownloadConstants.TASK_RUNNING,
      DownloadManager.STATUS_RUNNING to DownloadConstants.TASK_RUNNING,
      DownloadManager.STATUS_SUCCESSFUL to DownloadConstants.TASK_COMPLETED
    )

    private val sharedLock = Any()

    // Signature permission held by DownloadProvider, the only legitimate sender
    // of DOWNLOAD_COMPLETE
    private const val DOWNLOAD_COMPLETE_PERMISSION = "android.permission.SEND_DOWNLOAD_COMPLETED_INTENTS"

    // Controls whether debug logs are enabled
    @Volatile
    private var isLogsEnabled = false

    // Helper functions for conditional logging
    fun logD(tag: String, message: String) {
      if (isLogsEnabled) Log.d(tag, message)
    }

    fun logW(tag: String, message: String) {
      if (isLogsEnabled) Log.w(tag, message)
    }

    fun logE(tag: String, message: String) {
      if (isLogsEnabled) Log.e(tag, message)
    }

    // The live module instance, set once initialize() has run and cleared on
    // invalidate(). Lets native-only entry points (the notification Cancel
    // action) reuse the exact same teardown as a call coming from JS.
    @Volatile
    private var activeInstance: RNBackgroundDownloaderModuleImpl? = null

    /**
     * Stop a download from native code, going through the same path as a
     * task.stop() call from JS (progress tracking, resumable/DownloadManager
     * cancellation, persisted state cleanup).
     *
     * @return `true` when the module was alive and handled the stop, `false`
     * when there is no instance yet (e.g. a broadcast cold-started the process)
     * and the caller has to fall back to a narrower cancellation.
     */
    fun stopTaskFromNative(configId: String): Boolean {
      val instance = activeInstance ?: return false
      instance.stopTask(configId)
      return true
    }
  }

  // Storage manager for persistent state
  private val storageManager = StorageManager(reactContext, NAME)

  private val cachedExecutorPool: ExecutorService = Executors.newCachedThreadPool()
  private val fixedExecutorPool: ExecutorService = Executors.newFixedThreadPool(1)
  private val downloader: Downloader
  private var downloadReceiver: BroadcastReceiver? = null
  private var downloadIdToConfig = mutableMapOf<Long, RNBGDTaskConfig>()
  private val configIdToDownloadId = mutableMapOf<String, Long>()
  private val configIdToProgressFuture = mutableMapOf<String, Future<OnProgressState?>>()
  private val configIdToHeaders = mutableMapOf<String, Map<String, String>>()
  private lateinit var ee: DeviceEventManagerModule.RCTDeviceEventEmitter

  // Centralized progress reporting with threshold filtering and batching
  private val progressReporter = ProgressReporter(
    onEmitProgress = { reportsArray ->
      getEventEmitter()?.emit("downloadProgress", reportsArray)
    }
  )

  // Centralized event emitter for download events
  private val eventEmitter by lazy {
    DownloadEventEmitter { getEventEmitter()!! }
  }

  // Uploader for handling file uploads
  private val uploader: Uploader by lazy { Uploader(reactContext) }

  // Centralized event emitter for upload events
  private val uploadEventEmitter by lazy {
    UploadEventEmitter { getEventEmitter()!! }
  }

  // Centralized progress reporting for uploads
  private val uploadProgressReporter = ProgressReporter(
    onEmitProgress = { reportsArray ->
      getEventEmitter()?.emit("uploadProgress", reportsArray)
    },
    bytesFieldName = "bytesUploaded"
  )

  // Upload task configs mapping configId -> config
  private val uploadConfigs = mutableMapOf<String, RNBGDUploadTaskConfig>()
  // How long each upload's job waits for completeHandler, so a resume keeps it
  private val uploadHoldMs = mutableMapOf<String, Long>()

  // Flag to track if module is fully initialized
  @Volatile
  private var isInitialized = false

  // Flag to track if download receiver is registered
  @Volatile
  private var isReceiverRegistered = false

  // Map to store metadata for paused downloads
  private val configIdToMetadata = mutableMapOf<String, String>()

  // Map to store the metered-network permission per download so pause/resume and
  // recovery snapshots keep the constraint that the download was started with
  private val configIdToIsAllowedOverMetered = mutableMapOf<String, Boolean>()

  /**
   * Resolve the metered-network permission for a download: the in-memory intent
   * recorded at start wins, then the caller-supplied persisted source (UIDT job
   * extras, download state or task config), then the permissive default. Keeps
   * the precedence policy in one place for every pause/snapshot path.
   */
  private fun resolveIsAllowedOverMetered(configId: String, persistedValue: Boolean?): Boolean {
    return configIdToIsAllowedOverMetered[configId] ?: persistedValue ?: true
  }

  // DownloadManager ids whose end was already reported. A failure is broadcast twice (by the
  // progress loop and by DownloadManager), and the task is only cleaned up after the media
  // scanner, so the second broadcast would report it again.
  private val endedDownloadIds = mutableSetOf<Long>()

  // Last time (ms) a recovery snapshot was persisted for a resumable download,
  // used to throttle snapshot writes from the frequent progress callbacks.
  private val configIdToLastSnapshotMs = mutableMapOf<String, Long>()

  /**
   * Get the event emitter, ensuring it's initialized.
   * Returns null if the module hasn't been initialized yet.
   */
  private fun getEventEmitter(): DeviceEventManagerModule.RCTDeviceEventEmitter? {
    if (!isInitialized) {
      // Attempt lazy initialization if not yet initialized
      // This handles the case where download() is called before initialize()
      try {
        if (!::ee.isInitialized) {
          ee = reactContext.getJSModule(DeviceEventManagerModule.RCTDeviceEventEmitter::class.java)
        }
      } catch (e: Exception) {
        logW(NAME, "Event emitter not ready yet: ${e.message}")
        return null
      }
    }
    return if (::ee.isInitialized) ee else null
  }

  /**
   * Ensure event emitter is initialized before starting downloads.
   * This is called before download() to fix issues on first app install
   * where download() might be called before initialize() completes.
   */
  private fun ensureEventEmitterInitialized() {
    if (!::ee.isInitialized) {
      try {
        ee = reactContext.getJSModule(DeviceEventManagerModule.RCTDeviceEventEmitter::class.java)
        logD(NAME, "Event emitter initialized eagerly before download")
      } catch (e: Exception) {
        logW(NAME, "Could not initialize event emitter: ${e.message}")
      }
    }
  }

  /**
   * Ensure download receiver is registered before starting downloads.
   * This fixes issues on first app install where download() might be called
   * before initialize() completes, causing download completion events to be missed.
   */
  private fun ensureReceiverRegistered() {
    synchronized(sharedLock) {
      if (!isReceiverRegistered) {
        registerDownloadReceiver()
        logD(NAME, "Download receiver registered eagerly before download")
      }
    }
  }

  // Listener for resumable downloads
  private val resumableDownloadListener = object : ResumableDownloader.DownloadListener {
    override fun onBegin(id: String, expectedBytes: Long, headers: Map<String, String>) {
      val headersMap = Arguments.createMap()
      for ((key, value) in headers) {
        headersMap.putString(key, value)
      }
      onBeginDownload(id, headersMap, expectedBytes)
      // Save the size now: the first progress snapshot comes only after the throttle
      // interval, and a download recovered after a force-stop before it had no total
      if (expectedBytes > 0) {
        maybeSnapshotActiveResumable(id, 0, expectedBytes, force = true)
      }
    }

    override fun onProgress(id: String, bytesDownloaded: Long, bytesTotal: Long) {
      onProgressDownload(id, bytesDownloaded, bytesTotal)
      // Persist a recovery snapshot so this download can be recovered if the app
      // is force-stopped (which kills the foreground service and its in-memory state).
      maybeSnapshotActiveResumable(id, bytesDownloaded, bytesTotal)
    }

    override fun onComplete(id: String, location: String, bytesDownloaded: Long, bytesTotal: Long) {
      // Drop any buffered progress for this task so it cannot arrive in JS after downloadComplete
      progressReporter.clearPendingReport(id)
      eventEmitter.emitComplete(id, location, bytesDownloaded, bytesTotal)

      // Clean up all download state
      synchronized(sharedLock) {
        cleanupDownloadState(id)
      }
    }

    override fun onError(id: String, error: String, errorCode: Int) {
      // Drop any buffered progress for this task so it cannot arrive in JS after downloadFailed
      progressReporter.clearPendingReport(id)

      // Clean up all download state, except for what a resume needs. Before the event, as
      // its handler may resume the task or start it again
      synchronized(sharedLock) {
        val isKept = downloader.keepFailedDownload(id, errorCode)
        cleanupDownloadState(id, removePausedState = !isKept)
      }
      eventEmitter.emitFailed(id, error, errorCode)
    }
  }

  init {
    loadDownloadIdToConfigMap()
    loadConfigMap()

    downloader = Downloader(reactContext, storageManager)
  }

  fun getConstants(): Map<String, Any>? {
    val constants = mutableMapOf<String, Any>()

    // Use internal storage (filesDir) for consistency with iOS and to avoid
    // issues with external storage paths on some devices
    constants["documents"] = reactContext.filesDir.absolutePath

    constants["TaskRunning"] = DownloadConstants.TASK_RUNNING
    constants["TaskSuspended"] = DownloadConstants.TASK_SUSPENDED
    constants["TaskCanceling"] = DownloadConstants.TASK_CANCELING
    constants["TaskCompleted"] = DownloadConstants.TASK_COMPLETED

    return constants
  }

  fun setLogsEnabled(enabled: Boolean) {
    isLogsEnabled = enabled
  }

  fun setMaxParallelDownloads(max: Int) {
    // Caps the transfers the library's own downloader runs at once - the path
    // with no scheduler in front of it. DownloadManager and the JobScheduler
    // queue their own work, so downloads running through them are unaffected.
    ResumableDownloader.setMaxConcurrentTransfers(max)
    logD(NAME, "setMaxParallelDownloads: $max")
  }

  fun setAllowsCellularAccess(allows: Boolean) {
    // Store the setting for future downloads
    // This will be used in the download() method to set isAllowedOverMetered
    storageManager.saveBooleanSync("allowsCellularAccess", allows)
    logD(NAME, "setAllowsCellularAccess: $allows")
  }

  fun setNotificationGroupingConfig(config: ReadableMap) {
    val enabled = if (config.hasKey("enabled")) config.getBoolean("enabled") else false
    val showNotificationsEnabled = if (config.hasKey("showNotificationsEnabled")) config.getBoolean("showNotificationsEnabled") else false
    val showCompletionNotification = if (config.hasKey("showCompletionNotification")) config.getBoolean("showCompletionNotification") else false
    val showCancelAction = if (config.hasKey("showCancelAction")) config.getBoolean("showCancelAction") else false
    val mode = if (config.hasKey("mode")) config.getString("mode") ?: "individual" else "individual"
    val texts = if (config.hasKey("texts")) config.getMap("texts") else null

    val textsMap = mutableMapOf<String, String>()
    texts?.let {
      val iterator = it.keySetIterator()
      while (iterator.hasNextKey()) {
        val key = iterator.nextKey()
        textsMap[key] = it.getString(key) ?: ""
      }
    }

    // Store the config for use by UIDTDownloadJobService
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      UIDTDownloadJobService.setNotificationGroupingConfig(
        enabled,
        showNotificationsEnabled,
        showCompletionNotification,
        showCancelAction,
        mode,
        textsMap
      )
    }

    logD(NAME, "setNotificationGroupingConfig: enabled=$enabled, showNotificationsEnabled=$showNotificationsEnabled, showCompletionNotification=$showCompletionNotification, showCancelAction=$showCancelAction, mode=$mode, texts=$textsMap")
  }

  fun initialize() {
    ee = reactContext.getJSModule(DeviceEventManagerModule.RCTDeviceEventEmitter::class.java)
    isInitialized = true
    activeInstance = this
    registerDownloadReceiver()

    // Set the listener for resumable downloads (used by the background service)
    downloader.setResumableDownloadListener(resumableDownloadListener)

    // Note: We don't clean up paused notifications here because they should remain visible
    // showing that downloads are paused. They will be cancelled when download is resumed or stopped.

    // Load persisted upload configs (for app restart recovery)
    synchronized(sharedLock) {
      val persistedUploads = storageManager.loadUploadConfigs()
      for ((id, config) in persistedUploads) {
        // Mark as suspended since they need to be restarted after app restart
        config.state = DownloadConstants.TASK_SUSPENDED
        uploadConfigs[id] = config
      }
      if (persistedUploads.isNotEmpty()) {
        logD(NAME, "Loaded ${persistedUploads.size} persisted upload configs")
      }
    }

    for ((downloadId, config) in downloadIdToConfig) {
      resumeTasks(downloadId, config)
    }
  }

  fun invalidate() {
    // Cancel all download notifications when app is closed
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      // Cancel notifications for all known downloads
      synchronized(sharedLock) {
        for ((_, config) in downloadIdToConfig) {
          UIDTDownloadJobService.cancelNotification(reactContext, config.id)
        }
      }
      // Also cancel notifications for paused downloads
      val pausedDownloads = downloader.getAllPausedDownloads()
      for ((configId, _) in pausedDownloads) {
        UIDTDownloadJobService.cancelNotification(reactContext, configId)
      }
      logD(NAME, "Cancelled all download notifications on invalidate")
      // Nothing would end the upload jobs once the module is gone
      UIDTUploadJobs.releaseAll(reactContext)
    }

    unregisterDownloadReceiver()
    downloader.unbindService()

    if (activeInstance === this) {
      activeInstance = null
    }
  }

  private fun registerDownloadReceiver() {
    // Prevent double registration
    if (isReceiverRegistered) {
      return
    }

    val filter = IntentFilter(DownloadManager.ACTION_DOWNLOAD_COMPLETE)

    downloadReceiver = object : BroadcastReceiver() {
      override fun onReceive(context: Context, intent: Intent) {
        handleDownloadEnded(context, intent.getLongExtra(DownloadManager.EXTRA_DOWNLOAD_ID, -1))
      }
    }
    downloader.downloadEndedHandler = { downloadId -> handleDownloadEnded(reactContext, downloadId) }

    // DOWNLOAD_COMPLETE isn't a protected broadcast on every Android version, and
    // the receiver has to be exported for DownloadManager to reach it. Requiring
    // DownloadProvider's signature permission keeps other apps from sending a fake
    // one, which would end (and remove) a download that is still running.
    compatRegisterReceiver(reactContext, downloadReceiver!!, filter, true, DOWNLOAD_COMPLETE_PERMISSION)
    isReceiverRegistered = true
  }

  private fun handleDownloadEnded(context: Context, downloadId: Long) {
    // Check if this download is being intentionally cancelled (paused or stopped)
    val cancelIntent = downloader.getCancelIntent(downloadId)
    if (cancelIntent != null) {
      downloader.clearCancelIntent(downloadId)
      logD(NAME, "Ignoring broadcast for ${cancelIntent.name.lowercase()} download: $downloadId")
      return
    }

    val config = downloadIdToConfig[downloadId]

    if (config != null) {
      if (!synchronized(sharedLock) { endedDownloadIds.add(downloadId) }) {
        logD(NAME, "Ignoring repeated broadcast for download: $downloadId")
        return
      }
      val downloadStatus = downloader.checkDownloadStatus(downloadId)
      val status = downloadStatus.getInt("status")
      val localUri = downloadStatus.getString("localUri")

      stopTaskProgress(config.id)

      synchronized(sharedLock) {
        // Drop any buffered progress that slipped past stopTaskProgress's clearPendingReport
        // (the polling thread may have re-added it between clearPendingReport and this lock)
        progressReporter.clearPendingReport(config.id)
        when (status) {
          DownloadManager.STATUS_SUCCESSFUL -> {
            onSuccessfulDownload(config, downloadStatus)
          }
          DownloadManager.STATUS_FAILED -> {
            onFailedDownload(config, downloadStatus)
          }
        }

        if (localUri != null) {
          // Prevent memory leaks from MediaScanner.
          // Download successful, clean task after media scanning.
          val paths = arrayOf(localUri)
          MediaScannerConnection.scanFile(context, paths, null) { _, _ ->
            if (status == DownloadManager.STATUS_SUCCESSFUL) {
              // Not stopTask: DownloadManager.remove() deletes the downloaded file too
              releaseCompletedTask(config.id)
            } else {
              stopTask(config.id)
            }
            // Cleaned up: a later broadcast finds no config
            synchronized(sharedLock) { endedDownloadIds.remove(downloadId) }
          }
        } else {
          // Download failed, clean task.
          stopTask(config.id)
          endedDownloadIds.remove(downloadId)
        }
      }
    }
  }

  // TAKEN FROM
  // https://github.com/facebook/react-native/pull/38256/files\#diff-d5e21477eeadeb0c536d5870f487a8528f9a16ae928c397fec7b255805cc8ad3
  private fun compatRegisterReceiver(
    context: Context,
    receiver: BroadcastReceiver,
    filter: IntentFilter,
    exported: Boolean,
    broadcastPermission: String? = null
  ) {
    if (Build.VERSION.SDK_INT >= 34 && context.applicationInfo.targetSdkVersion >= 34) {
      context.registerReceiver(
        receiver,
        filter,
        broadcastPermission,
        null,
        if (exported) Context.RECEIVER_EXPORTED else Context.RECEIVER_NOT_EXPORTED
      )
    } else {
      context.registerReceiver(receiver, filter, broadcastPermission, null)
    }
  }

  private fun unregisterDownloadReceiver() {
    downloader.downloadEndedHandler = null
    downloadReceiver?.let {
      try {
        reactContext.unregisterReceiver(it)
      } catch (e: Exception) {
        logW(NAME, "Could not unregister receiver: ${e.message}")
      }
      downloadReceiver = null
      isReceiverRegistered = false
    }
  }

  // False once the download was paused, stopped or finished: all of them remove it
  private fun isTracked(downloadId: Long, config: RNBGDTaskConfig): Boolean =
    synchronized(sharedLock) { downloadIdToConfig[downloadId] === config }

  private fun resumeTasks(downloadId: Long, config: RNBGDTaskConfig) {
    Thread {
      try {
        var bytesDownloaded: Long = 0
        var bytesTotal: Long = 0

        if (!config.reportedBegin) {
          val requestHeaders = synchronized(sharedLock) { configIdToHeaders[config.id] } ?: emptyMap()
          // The HEAD request can take a while; a download that ended meanwhile gets no begin
          val onBegin = BeginCallback { configId, headers, expectedBytes ->
            if (isTracked(downloadId, config)) onBeginDownload(configId, headers, expectedBytes)
          }
          val onBeginCallable = OnBegin(config, onBegin, requestHeaders)
          try {
            bytesTotal = cachedExecutorPool.submit(onBeginCallable).get().expectedBytes
          } catch (e: Exception) {
            // The HEAD request is only for the size; some servers reject it (e.g. presigned
            // GET URLs). Report begin with an unknown size and still track progress.
            logW(NAME, "resumeTasks: HEAD request failed for ${config.id}: ${e.message}")
            bytesTotal = -1
            onBegin.onBegin(config.id, Arguments.createMap(), -1)
          }

          synchronized(sharedLock) {
            // Writing it back would list a stopped or finished download again on every launch
            if (downloadIdToConfig[downloadId] !== config) return@Thread
            config.reportedBegin = true
            saveDownloadIdToConfigMap()
          }
        }

        val onProgressCallable = OnProgress(
          config,
          downloader,
          downloadId,
          bytesDownloaded,
          bytesTotal,
          this::onProgressDownload
        )
        synchronized(sharedLock) {
          if (downloadIdToConfig[downloadId] !== config) return@Thread
          configIdToProgressFuture[config.id] = cachedExecutorPool.submit(onProgressCallable)
        }
      } catch (e: Exception) {
        logE(NAME, "resumeTasks: ${Log.getStackTraceString(e)}")
      }
    }.start()
  }

  private fun removeTaskFromMap(downloadId: Long) {
    synchronized(sharedLock) {
      val config = downloadIdToConfig[downloadId]

      if (config != null) {
        configIdToDownloadId.remove(config.id)
        progressReporter.clearDownloadState(config.id)
        downloadIdToConfig.remove(downloadId)
        saveDownloadIdToConfigMap()
      }
    }
  }

  /**
   * Cleans up all state associated with a download.
   * This consolidates cleanup logic that was previously duplicated across
   * onComplete, onError, stopTask, and removeTaskFromMap.
   *
   * @param configId The config ID of the download to clean up
   * @param downloadId Optional download ID for DownloadManager cleanup
   * @param removePausedState Whether to remove paused state from downloader
   */
  private fun cleanupDownloadState(
    configId: String,
    downloadId: Long? = null,
    removePausedState: Boolean = true
  ) {
    configIdToDownloadId.remove(configId)
    configIdToHeaders.remove(configId)
    configIdToMetadata.remove(configId)
    configIdToIsAllowedOverMetered.remove(configId)
    configIdToLastSnapshotMs.remove(configId)
    progressReporter.clearDownloadState(configId)
    // Drop any force-stop recovery snapshot for this download.
    downloader.removeActiveDownloadSnapshot(configId)

    if (downloadId != null) {
      downloadIdToConfig.remove(downloadId)
      saveDownloadIdToConfigMap()
    }

    if (removePausedState) {
      downloader.removePausedState(configId)
    }
  }

  /**
   * Persist a recovery snapshot for an in-progress resumable download, throttled so
   * the frequent progress callbacks don't write to storage on every buffer read.
   * If the app is force-stopped, restoreRecoverableDownloads() uses this snapshot to
   * surface the download again via getExistingDownloadTasks.
   */
  private fun maybeSnapshotActiveResumable(configId: String, bytesDownloaded: Long, bytesTotal: Long, force: Boolean = false) {
    // Runs on download threads: the maps and the load-modify-save of the snapshot
    // store must not interleave with another download's save or a cleanup
    synchronized(sharedLock) {
      val now = System.currentTimeMillis()
      val last = configIdToLastSnapshotMs[configId] ?: 0L
      if (!force && now - last < DownloadConstants.RECOVERY_SNAPSHOT_INTERVAL_MS) {
        return
      }
      configIdToLastSnapshotMs[configId] = now

      // The active state lives in the foreground-service ResumableDownloader (Android < 14)
      // or, on Android 14+, in the UIDT job. Check both so force-stop recovery works on
      // every supported version.
      val state = downloader.getActiveResumableDownloads()[configId]
        ?: (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
          UIDTDownloadJobService.getJobDownloadState(configId)
        else null)
        ?: return
      val headers = configIdToHeaders[configId] ?: state.headers
      val metadata = configIdToMetadata[configId] ?: "{}"
      // Persisted fallback: the UIDT job extras survive process death for jobs the
      // JobScheduler restarted in a fresh process; the download state carries the
      // flag on the foreground-service path.
      val persistedIsAllowedOverMetered =
        (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
          UIDTDownloadJobService.getJobIsAllowedOverMetered(configId)
        else null)
          ?: state.isAllowedOverMetered

      downloader.saveActiveDownloadSnapshot(
        Downloader.PausedDownloadInfo(
          configId = configId,
          url = state.url,
          destination = state.destination,
          headers = headers,
          bytesDownloaded = bytesDownloaded,
          bytesTotal = bytesTotal,
          metadata = metadata,
          isAllowedOverMetered = resolveIsAllowedOverMetered(configId, persistedIsAllowedOverMetered)
        )
      )
    }
  }

  fun download(options: ReadableMap) {
    // Ensure event emitter is initialized before starting download
    // This fixes issues on first app install where download() might be called
    // before initialize() completes
    ensureEventEmitterInitialized()

    // Ensure download receiver is registered before starting download
    // This fixes issues on first app install where download completion events
    // might be missed if download() is called before initialize() completes
    ensureReceiverRegistered()

    val id = options.getString("id")
    var url = options.getString("url")
    val destination = options.getString("destination")
    val headers = options.getMap("headers")
    // Handle metadata - it should be a string, but handle object case defensively
    val metadata = if (options.hasKey("metadata")) {
      when (options.getType("metadata")) {
        ReadableType.String -> options.getString("metadata")
        ReadableType.Map -> {
          // If passed as object, convert to JSON string properly
          try {
            val map = options.getMap("metadata")
            ReadableConverters.toJsonObject(map)?.toString() ?: "{}"
          } catch (e: Exception) {
            logW(NAME, "Failed to convert metadata map to string: ${e.message}")
            "{}"
          }
        }
        else -> null
      }
    } else null

    val progressIntervalScope = options.getInt("progressInterval")
    // 0 is a valid value (percentage only), so it has to be applied too
    val progressMinBytesScope = if (options.hasKey("progressMinBytes")) options.getDouble("progressMinBytes").toLong() else -1L
    if (progressIntervalScope > 0 || progressMinBytesScope >= 0) {
      val newInterval = if (progressIntervalScope > 0) progressIntervalScope.toLong() else progressReporter.getProgressInterval()
      val newMinBytes = if (progressMinBytesScope >= 0) progressMinBytesScope else progressReporter.getProgressMinBytes()
      progressReporter.configure(newInterval, newMinBytes)
      // Sync notification update interval with progress interval for Android 14+
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        UIDTDownloadJobService.setNotificationUpdateInterval(newInterval)
      }
      saveConfigMap()
    }

    val isAllowedOverRoaming = options.getBoolean("isAllowedOverRoaming")
    // Use per-download setting if provided, otherwise fall back to global setting
    val isAllowedOverMetered = if (options.hasKey("isAllowedOverMetered")) {
      options.getBoolean("isAllowedOverMetered")
    } else {
      // Fall back to global allowsCellularAccess setting
      storageManager.getBooleanSync("allowsCellularAccess", true)
    }
    // Use global notification setting instead of per-task setting
    val isNotificationVisible = UIDTDownloadJobService.isNotificationsEnabled()

    // Get maxRedirects parameter
    var maxRedirects = 0
    if (options.hasKey("maxRedirects")) {
      maxRedirects = options.getInt("maxRedirects")
    }

    if (id == null || url == null || destination == null) {
      logE(NAME, "download: id, url and destination must be set.")
      return
    }

    // Resolve redirects if maxRedirects is specified
    if (maxRedirects > 0) {
      logD(NAME, "Resolving redirects for URL: $url (maxRedirects: $maxRedirects)")
      url = RedirectResolver.resolve(url, maxRedirects, headers)
      logD(NAME, "Final resolved URL: $url")
    }

    val request = DownloadManager.Request(Uri.parse(url))
    request.setAllowedOverRoaming(isAllowedOverRoaming)
    request.setAllowedOverMetered(isAllowedOverMetered)
    request.setNotificationVisibility(
      if (isNotificationVisible) DownloadManager.Request.VISIBILITY_VISIBLE
      else DownloadManager.Request.VISIBILITY_HIDDEN
    )
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
      request.setRequiresCharging(false)
    }

    // Note: On Android 16+, we use ResumableDownloader with UIDT jobs instead of DownloadManager
    // for better background execution support. See the Android 16+ check below in download path.

    // Add default headers to improve connection handling for slow-responding URLs
    HeaderUtils.applyDefaultHeaders(request, headers)

    headers?.let {
      val iterator = it.keySetIterator()
      while (iterator.hasNextKey()) {
        val headerKey = iterator.nextKey()
        request.addRequestHeader(headerKey, it.getString(headerKey))
      }
    }

    // DownloadManager requires external storage for downloads
    // Use app's private external files directory: /storage/emulated/0/Android/data/<package>/files/
    // This keeps files private to the app while being compatible with DownloadManager
    // Get external files directory and validate it's a proper external storage path
    val externalFilesDir = reactContext.getExternalFilesDir(null)
    val isValidExternalPath = externalFilesDir != null &&
        (externalFilesDir.absolutePath.startsWith("/storage/") ||
         externalFilesDir.absolutePath.startsWith("/sdcard/") ||
         externalFilesDir.absolutePath.startsWith("/mnt/"))

    // Save headers for potential pause/resume functionality
    val headersMap = HeaderUtils.toMap(headers)
    val metadataValue = metadata ?: "{}"

    // Helper function to start download with DownloadManager and track state
    fun startDownloadManagerDownload(downloadId: Long) {
      val config = RNBGDTaskConfig(id, url, destination, metadataValue, isAllowedOverMetered = isAllowedOverMetered)
      synchronized(sharedLock) {
        // Clean up any stale state from previous downloads with the same ID
        downloader.cleanupStaleState(id, destination)
        // Clear any stale progress data and initialize tracking for new download
        progressReporter.clearDownloadState(id)
        progressReporter.initializeDownload(id)
        configIdToDownloadId[id] = downloadId
        configIdToHeaders[id] = headersMap
        configIdToMetadata[id] = metadataValue
        configIdToIsAllowedOverMetered[id] = isAllowedOverMetered
        downloadIdToConfig[downloadId] = config
        saveDownloadIdToConfigMap()
        resumeTasks(downloadId, config)
      }
    }

    // Helper function to run the download through the library's own downloader:
    // a UIDT job on Android 14+, the foreground service below that.
    // Returns whether a mechanism took it; with allowServiceFallback = false a
    // download that can't get a UIDT job comes back unstarted so the caller can
    // try DownloadManager instead.
    fun startWithResumableDownloader(allowServiceFallback: Boolean = true): Boolean {
      val spec = Downloader.PausedDownloadInfo(
        configId = id,
        url = url,
        destination = destination,
        headers = headersMap,
        bytesDownloaded = 0L,
        bytesTotal = -1L,
        metadata = metadataValue,
        isAllowedOverMetered = isAllowedOverMetered
      )
      synchronized(sharedLock) {
        // Clean up any stale state from previous downloads with the same ID
        downloader.cleanupStaleState(id, destination)
        // Clear any stale progress data and initialize tracking for new download
        progressReporter.clearDownloadState(id)
        progressReporter.initializeDownload(id)
        configIdToHeaders[id] = headersMap
        configIdToMetadata[id] = metadataValue
        configIdToIsAllowedOverMetered[id] = isAllowedOverMetered
        // Persist an initial recovery snapshot right away: progress-driven
        // snapshots only start with the first received byte, so without this a
        // download parked at 0 bytes (e.g. waiting for an unmetered network)
        // would vanish without a trace if the app is force-stopped.
        downloader.saveActiveDownloadSnapshot(spec)
        configIdToLastSnapshotMs[id] = System.currentTimeMillis()
      }

      val started = downloader.startResumableDownload(spec, resumableDownloadListener, allowServiceFallback)
      if (!started) {
        // Nothing took the download - drop the bookkeeping so the mechanism the
        // caller tries next starts from a clean slate
        synchronized(sharedLock) {
          downloader.removeActiveDownloadSnapshot(id)
          configIdToLastSnapshotMs.remove(id)
        }
      }
      return started
    }

    // On Android 16+ (API 36), DownloadManager has strict path restrictions and throws
    // SecurityException for app-specific external storage paths. Use ResumableDownloader instead.
    if (Build.VERSION.SDK_INT >= 36) {
      logD(NAME, "Android 16+ detected: Using ResumableDownloader to avoid DownloadManager path restrictions")
      startWithResumableDownloader()
      return
    }

    // On Android 14/15, prefer a UIDT job: it isn't subject to App Standby
    // quotas, and it is the only path where the library manages the download's
    // notification, so grouping, the completion notification, the Cancel action
    // and per-download titles work for a fresh download instead of only after a
    // pause/resume. DownloadManager stays as the fallback for when the job can't
    // be scheduled - most importantly download() called from the background,
    // where user-initiated jobs are refused.
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      if (startWithResumableDownloader(allowServiceFallback = false)) {
        logD(NAME, "Android 14+: using a UIDT job for download: $id")
        return
      }
      logD(NAME, "Android 14+: no UIDT job for $id, using DownloadManager")
    }

    if (isValidExternalPath) {
      // Use DownloadManager with valid external storage path
      // Download directly to final destination to avoid file duplication
      val destFile = File(destination)
      val parentDir = destFile.parentFile
      if (parentDir != null && !parentDir.exists()) {
        parentDir.mkdirs()
      }
      request.setDestinationUri(Uri.fromFile(destFile))
      try {
        startDownloadManagerDownload(downloader.download(request))
      } catch (e: SecurityException) {
        // Handle "Unsupported path" SecurityException on Android 16+
        logW(NAME, "DownloadManager SecurityException (path not supported): ${e.message}")
        logD(NAME, "Falling back to ResumableDownloader for download: $id")
        startWithResumableDownloader()
      }
    } else {
      // External files directory path is invalid or null (e.g. OnePlus devices returning
      // /data/local/tmp/external/). DownloadManager could only save under its own name in
      // the external files dir, not at the destination, so the completed file wouldn't be
      // where the task expects it. ResumableDownloader writes to the destination directly.
      logW(NAME, "External files directory path may be invalid for DownloadManager: ${externalFilesDir?.absolutePath}")
      logD(NAME, "Using ResumableDownloader for download: $id")
      startWithResumableDownloader()
    }
  }

  // Pause a download. If it's a DownloadManager download, this cancels it and saves state.
  // If it's already using ResumableDownloader, it pauses the HTTP connection.
  fun pauseTask(configId: String) {
    synchronized(sharedLock) {
      // Progress buffered before the pause would otherwise go out with another task's batch
      progressReporter.clearPendingReport(configId)
      // First check if it's an active resumable download
      if (downloader.isResumableDownload(configId)) {
        // Get state before pausing - check both UIDT jobs and regular service
        var state: ResumableDownloader.DownloadState? = null
        var uidtIsAllowedOverMetered: Boolean? = null

        // Check UIDT jobs first (Android 14+)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
          state = UIDTDownloadJobService.getJobDownloadState(configId)
          // Read from the job extras before pausing - pausing removes the job
          // (and its extras) from the registry
          uidtIsAllowedOverMetered = UIDTDownloadJobService.getJobIsAllowedOverMetered(configId)
        }

        // Fall back to regular service if not found in UIDT jobs
        if (state == null) {
          state = downloader.resumableDownloader.getState(configId)
        }

        // Pause the download
        val paused = downloader.pauseResumable(configId)

        if (paused && state != null) {
          // Save to persistent storage so we can resume after app restart
          val headers = configIdToHeaders[configId] ?: state.headers
          val metadata = configIdToMetadata[configId] ?: "{}"

          downloader.savePausedDownloadState(
            Downloader.PausedDownloadInfo(
              configId = configId,
              url = state.url,
              destination = state.destination,
              headers = headers,
              bytesDownloaded = state.bytesDownloaded.get(),
              bytesTotal = state.bytesTotal,
              metadata = metadata,
              isAllowedOverMetered = resolveIsAllowedOverMetered(
                configId,
                uidtIsAllowedOverMetered ?: state.isAllowedOverMetered
              )
            )
          )

          // Now tracked as an explicit paused download - drop the recovery snapshot.
          downloader.removeActiveDownloadSnapshot(configId)
          configIdToLastSnapshotMs.remove(configId)

          logD(NAME, "Paused resumable download: $configId (saved state: ${state.bytesDownloaded.get()}/${state.bytesTotal} bytes)")
        }
        return
      }

      // Otherwise, it's a DownloadManager download - pause by canceling and saving state
      val downloadId = configIdToDownloadId[configId]
      if (downloadId != null) {
        val config = downloadIdToConfig[downloadId]
        if (config != null) {
          val headers = configIdToHeaders[configId] ?: emptyMap()
          val metadata = configIdToMetadata[configId] ?: config.metadata
          val isAllowedOverMetered = resolveIsAllowedOverMetered(configId, config.isAllowedOverMetered)

          // Stop progress tracking
          stopTaskProgress(configId)

          // Pause the download (this cancels DownloadManager and saves state)
          val paused = downloader.pause(downloadId, configId, config.url, config.destination, headers, metadata, isAllowedOverMetered)

          if (paused) {
            // Remove from DownloadManager tracking
            downloadIdToConfig.remove(downloadId)
            configIdToDownloadId.remove(configId)
            saveDownloadIdToConfigMap()
            logD(NAME, "Paused DownloadManager download: $configId")
          }
        }
        return
      }

      // Finally, check for a UIDT job that is scheduled but not yet running -
      // e.g. held pending by its unmetered-network constraint. Such a job is
      // invisible to the branches above (no registry entry until onStartJob),
      // and without this it would start downloading despite the user's pause
      // once its network constraint is satisfied.
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        val pending = UIDTDownloadJobService.cancelPendingJob(reactContext, configId)
        if (pending != null) {
          downloader.savePausedDownloadState(
            Downloader.PausedDownloadInfo(
              configId = configId,
              url = pending.url,
              destination = pending.destination,
              headers = configIdToHeaders[configId] ?: pending.headers,
              bytesDownloaded = pending.startByte,
              bytesTotal = pending.totalBytes,
              metadata = configIdToMetadata[configId] ?: pending.metadata,
              isAllowedOverMetered = pending.isAllowedOverMetered
            )
          )
          logD(NAME, "Paused pending UIDT job: $configId at byte ${pending.startByte}")
        }
      }
    }
  }

  // Resume a paused download using HTTP Range headers via ResumableDownloader.
  fun resumeTask(configId: String) {
    synchronized(sharedLock) {
      // A download cancelled from its notification while the module wasn't up has
      // nothing left to resume. End it the way the live Cancel does, so the task
      // isn't left DOWNLOADING in JS with no event to come
      if (storageManager.loadCancelledDownloads().containsKey(configId)) {
        stopTask(configId)
        eventEmitter.emitFailed(configId, CANCELLED_BY_USER_MESSAGE, CANCELLED_BY_USER_ERROR_CODE)
        logD(NAME, "resumeTask: $configId was cancelled from its notification")
        return
      }

      // First check if it's a paused UIDT job (Android 14+)
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        if (UIDTDownloadJobService.isPausedJob(configId)) {
          downloader.resumeResumable(configId, resumableDownloadListener)
          logD(NAME, "Resumed paused UIDT job: $configId")
          return
        }
      }

      // Check if it's a paused resumable download in the foreground service
      if (downloader.resumableDownloader.isPaused(configId)) {
        downloader.resumeResumable(configId, resumableDownloadListener)
        logD(NAME, "Resumed paused resumable download: $configId")
        return
      }

      // Check if we have saved paused state from a DownloadManager download
      if (downloader.isPaused(configId)) {
        // Not in memory after an app restart or an error, and the recovery snapshots of
        // the resumed download are made from these
        downloader.getPausedInfo(configId)?.let {
          configIdToHeaders[configId] = it.headers
          configIdToMetadata[configId] = it.metadata
          configIdToIsAllowedOverMetered[configId] = it.isAllowedOverMetered
        }
        val resumed = downloader.resume(configId, resumableDownloadListener)
        if (resumed) {
          logD(NAME, "Resumed download via ResumableDownloader: $configId")
        }
        return
      }
    }
  }

  fun stopTask(configId: String) {
    synchronized(sharedLock) {
      // Stop progress tracking
      stopTaskProgress(configId)

      // Cancel any detached paused notification (Android 14+)
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        UIDTDownloadJobService.cancelNotification(reactContext, configId)
      }

      // Cancel resumable download if active
      downloader.cancelResumable(configId)

      // Cancel DownloadManager download if active and clean up
      val downloadId = configIdToDownloadId[configId]
      if (downloadId != null) {
        downloader.cancel(downloadId)
      }

      // Clean up all download state
      cleanupDownloadState(configId, downloadId)
      // Forget the cancel CancelDownloadReceiver kept while the module wasn't up.
      // Here, not in cleanupDownloadState: the listener of an earlier, invalidated
      // module still runs that for the very cancel the receiver has just kept
      storageManager.removeCancelledDownload(configId)
    }
  }

  /**
   * Drop the bookkeeping for a download that finished, keeping its file.
   */
  private fun releaseCompletedTask(configId: String) {
    synchronized(sharedLock) {
      stopTaskProgress(configId)
      cleanupDownloadState(configId, configIdToDownloadId[configId], removePausedState = false)
    }
  }

  fun completeHandler(configId: String) {
    // Firebase Performance compatibility: Add defensive programming to prevent crashes
    // when Firebase Performance SDK is installed and uses bytecode instrumentation

    logD(NAME, "completeHandler called with configId: $configId")

    // Defensive programming: Validate parameters
    if (configId.isEmpty()) {
      logW(NAME, "completeHandler: Invalid configId provided")
      return
    }

    try {
      // Ends the job an upload holds after it finished (see UIDTUploadJobs);
      // there is nothing to end for anything else
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        UIDTUploadJobs.release(configId)
      }
      logD(NAME, "completeHandler executed successfully for configId: $configId")

    } catch (e: Exception) {
      // Catch any potential exceptions that might be thrown due to Firebase Performance
      // bytecode instrumentation interfering with method dispatch
      logE(NAME, "completeHandler: Exception occurred: ${Log.getStackTraceString(e)}")
    }
  }

  /**
   * Update headers for a paused download task.
   * This allows changing auth tokens before resuming a download.
   */
  fun updateTaskHeaders(configId: String, headers: ReadableMap, promise: Promise) {
    try {
      synchronized(sharedLock) {
        val headersMap = HeaderUtils.toMap(headers)

        // Update the in-memory headers map
        configIdToHeaders[configId] = headersMap

        // Update paused download state if it exists
        downloader.updatePausedDownloadHeaders(configId, headersMap)

        logD(NAME, "Updated headers for task: $configId")
        promise.resolve(true)
      }
    } catch (e: Exception) {
      logE(NAME, "Failed to update task headers: ${Log.getStackTraceString(e)}")
      promise.resolve(false)
    }
  }

  fun getExistingDownloadTasks(promise: Promise) {
    val foundTasks = Arguments.createArray()
    val processedIds = mutableSetOf<String>()

    synchronized(sharedLock) {
      // Phase 1: Query active downloads from DownloadManager
      val query = DownloadManager.Query()
      try {
        downloader.downloadManager.query(query)?.use { cursor ->
          if (cursor.moveToFirst()) {
            do {
              val downloadStatus = downloader.getDownloadStatus(cursor)
              val downloadId = downloadStatus.getString("downloadId")?.toLong()

              if (downloadId != null && downloadIdToConfig.containsKey(downloadId)) {
                val config = downloadIdToConfig[downloadId]

                if (config != null) {
                  val status = downloadStatus.getInt("status")
                  // Handle completed downloads - file is already at final destination
                  if (status == DownloadManager.STATUS_SUCCESSFUL) {
                    val localUri = downloadStatus.getString("localUri")
                    if (localUri != null) {
                      // Verify the file exists at the destination
                      val destFile = File(config.destination)
                      if (!destFile.exists()) {
                        logE(NAME, "Completed download file not found at destination: ${config.destination}")
                      }
                    }
                  }

                  val params = Arguments.createMap()

                  params.putString("id", config.id)
                  params.putString("metadata", config.metadata)
                  val state = stateMap[status] ?: 0
                  params.putInt("state", state)

                  val bytesDownloaded = downloadStatus.getDouble("bytesDownloaded")
                  params.putDouble("bytesDownloaded", bytesDownloaded)
                  val bytesTotal = downloadStatus.getDouble("bytesTotal")
                  params.putDouble("bytesTotal", bytesTotal)
                  val percent = if (bytesTotal > 0) bytesDownloaded / bytesTotal else 0.0

                  foundTasks.pushMap(params)
                  processedIds.add(config.id)
                  configIdToDownloadId[config.id] = downloadId
                  progressReporter.setPercent(config.id, percent)

                  if (status == DownloadManager.STATUS_SUCCESSFUL) {
                    // Finished while the app wasn't running, so no event was sent; it's
                    // reported here as done once, then forgotten so it isn't listed again
                    // on every launch (and a later stop can't remove its file)
                    releaseCompletedTask(config.id)
                  }
                }
              }
              // An unknown ID is left alone: DownloadManager also lists what other
              // libraries of the app download (ML Kit models, for example)
            } while (cursor.moveToNext())
          }
        }
      } catch (e: Exception) {
        logE(NAME, "getExistingDownloadTasks: ${Log.getStackTraceString(e)}")
      }

      // Phase 1b: Downloads cancelled from their notification while the module
      // wasn't up (CancelDownloadReceiver), so no JS heard the cancel. Reported
      // until JS stops them or downloads their ID again, and ahead of the phases
      // below, so nothing a race left behind (a job, or a pause record recovered
      // from a snapshot) reports them as still going
      for ((configId, metadata) in storageManager.loadCancelledDownloads()) {
        if (processedIds.contains(configId)) {
          continue
        }

        val params = Arguments.createMap()
        params.putString("id", configId)
        params.putString("metadata", metadata)
        params.putInt("state", DownloadConstants.TASK_SUSPENDED)
        params.putDouble("bytesDownloaded", 0.0)
        params.putDouble("bytesTotal", 0.0)
        params.putBoolean("cancelledByUser", true)

        foundTasks.pushMap(params)
        processedIds.add(configId)
      }

      // Phase 2: Query UIDT jobs (Android 14+)
      // On Android 14+, downloads may use UIDT instead of DownloadManager.
      // Scheduled-but-not-yet-started jobs are included: they have no registry
      // entry (that is filled in onStartJob), so without them a download waiting
      // on its network constraint - or every job at all after a process restart -
      // would be missing from the list while its transfer is still coming.
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        try {
          val uidtJobs = UIDTDownloadJobService.getAllActiveJobs() +
            UIDTDownloadJobService.getScheduledJobs(reactContext)

          for (job in uidtJobs) {
            // Skip if already processed from DownloadManager
            if (processedIds.contains(job.id)) {
              continue
            }

            val params = Arguments.createMap()
            params.putString("id", job.id)
            params.putString("metadata", job.metadata)

            val state = stateMap[job.status] ?: DownloadConstants.TASK_RUNNING
            params.putInt("state", state)

            params.putDouble("bytesDownloaded", job.bytesDownloaded.toDouble())
            params.putDouble("bytesTotal", job.bytesTotal.toDouble())
            params.putString("destination", job.destination)

            val percent = if (job.bytesTotal > 0) job.bytesDownloaded.toDouble() / job.bytesTotal else 0.0

            foundTasks.pushMap(params)
            processedIds.add(job.id)
            progressReporter.setPercent(job.id, percent)
          }
        } catch (e: Exception) {
          logE(NAME, "getExistingDownloadTasks UIDT: ${Log.getStackTraceString(e)}")
        }
      }

      // Phase 3: Add paused downloads (persisted across app restarts)
      val pausedDownloads = downloader.getAllPausedDownloads()
      for ((configId, pausedInfo) in pausedDownloads) {
        if (processedIds.contains(configId)) {
          continue
        }

        val params = Arguments.createMap()
        params.putString("id", configId)
        params.putString("metadata", pausedInfo.metadata)
        params.putInt("state", DownloadConstants.TASK_SUSPENDED) // PAUSED state
        params.putDouble("bytesDownloaded", pausedInfo.bytesDownloaded.toDouble())
        params.putDouble("bytesTotal", pausedInfo.bytesTotal.toDouble())
        params.putString("destination", pausedInfo.destination)

        foundTasks.pushMap(params)
        processedIds.add(configId)
      }

      // Phase 3b: Downloads that finished while the app wasn't running (Android 14+ jobs
      // restarted in a process without the app). Reported once, as completed
      for ((configId, info) in downloader.takeFinishedDownloads()) {
        if (processedIds.contains(configId)) {
          continue
        }

        val params = Arguments.createMap()
        params.putString("id", configId)
        params.putString("metadata", info.metadata)
        params.putInt("state", DownloadConstants.TASK_COMPLETED)
        params.putDouble("bytesDownloaded", info.bytesDownloaded.toDouble())
        params.putDouble("bytesTotal", info.bytesDownloaded.toDouble())
        params.putString("destination", info.destination)

        foundTasks.pushMap(params)
        processedIds.add(configId)
      }

      // Phase 4: Add active resumable downloads (in-progress via ResumableDownloader).
      // These run in the foreground service (Android < 14) and are invisible to
      // DownloadManager, so without this phase getExistingDownloadTasks misses them
      // while they are actively downloading (it only saw them once paused, via Phase 3).
      // On Android 14+ active downloads run as UIDT jobs and are surfaced in Phase 2.
      for ((configId, state) in downloader.getActiveResumableDownloads()) {
        if (processedIds.contains(configId) || state.isCancelled.get()) {
          continue
        }

        val params = Arguments.createMap()
        params.putString("id", configId)
        params.putString("metadata", configIdToMetadata[configId] ?: "{}")
        params.putInt(
          "state",
          if (state.isPaused.get()) DownloadConstants.TASK_SUSPENDED else DownloadConstants.TASK_RUNNING
        )

        val bytesDownloaded = state.bytesDownloaded.get()
        val bytesTotal = state.bytesTotal
        params.putDouble("bytesDownloaded", bytesDownloaded.toDouble())
        params.putDouble("bytesTotal", bytesTotal.toDouble())
        params.putString("destination", state.destination)

        val percent = if (bytesTotal > 0) bytesDownloaded.toDouble() / bytesTotal else 0.0
        foundTasks.pushMap(params)
        processedIds.add(configId)
        progressReporter.setPercent(configId, percent)
      }

      logD(NAME, "getExistingDownloadTasks: found ${foundTasks.size()} tasks")
    }

    promise.resolve(foundTasks)
  }

  @Suppress("UNUSED_PARAMETER")
  fun addListener(eventName: String) {
  }

  @Suppress("UNUSED_PARAMETER")
  fun removeListeners(count: Int) {
  }

  private fun onBeginDownload(configId: String, headers: WritableMap, expectedBytes: Long) {
    eventEmitter.emitBegin(configId, headers, expectedBytes)
  }

  private fun onProgressDownload(configId: String, bytesDownloaded: Long, bytesTotal: Long) {
    // Delegate all progress handling to ProgressReporter
    // It handles threshold filtering, batching, and emission
    progressReporter.reportProgress(configId, bytesDownloaded, bytesTotal)
  }

  private fun onSuccessfulDownload(config: RNBGDTaskConfig, downloadStatus: WritableMap) {
    @Suppress("UNUSED_VARIABLE")
    val localUri = downloadStatus.getString("localUri")

    // File is already at the final destination - no need to move it
    // Verify it exists at the expected location
    val destinationFile = File(config.destination)
    if (!destinationFile.exists()) {
      logE(NAME, "Downloaded file not found at destination: ${config.destination}")
      val newDownloadStatus = Arguments.createMap()
      newDownloadStatus.putString("downloadId", downloadStatus.getString("downloadId"))
      newDownloadStatus.putInt("status", DownloadManager.STATUS_FAILED)
      newDownloadStatus.putInt("reason", DownloadManager.ERROR_FILE_ERROR)
      newDownloadStatus.putString("reasonText", "Downloaded file not found at destination")
      onFailedDownload(config, newDownloadStatus)
      return
    }

    eventEmitter.emitComplete(
      config.id,
      config.destination,
      downloadStatus.getDouble("bytesDownloaded").toLong(),
      downloadStatus.getDouble("bytesTotal").toLong()
    )
  }

  private fun onFailedDownload(config: RNBGDTaskConfig, downloadStatus: WritableMap) {
    logE(
      NAME, "onFailedDownload: " +
          "${downloadStatus.getInt("status")}:" +
          "${downloadStatus.getInt("reason")}:" +
          downloadStatus.getString("reasonText")
    )

    val reason = downloadStatus.getInt("reason")
    var reasonText = downloadStatus.getString("reasonText")

    // Enhanced handling for ERROR_CANNOT_RESUME (1008)
    if (reason == DownloadManager.ERROR_CANNOT_RESUME) {
      logW(
        NAME, "ERROR_CANNOT_RESUME detected for download: ${config.id}" +
            ". This is a known Android DownloadManager issue with larger files. " +
            "Consider restarting the download or using smaller file segments."
      )

      // Clean up the failed download entry
      removeTaskFromMap(downloadStatus.getString("downloadId")?.toLong() ?: 0L)

      // Provide more helpful error message
      reasonText =
        "ERROR_CANNOT_RESUME - Unable to resume download. This may occur with large files due to Android DownloadManager limitations. Try restarting the download."
    }

    eventEmitter.emitFailed(config.id, reasonText ?: "Unknown error", reason)
  }

  private fun saveDownloadIdToConfigMap() {
    logD(NAME, "saveDownloadIdToConfigMap() called with ${downloadIdToConfig.size} entries")
    synchronized(sharedLock) {
      storageManager.saveDownloadIdToConfigMap(downloadIdToConfig)
    }
  }

  private fun loadDownloadIdToConfigMap() {
    logD(NAME, "loadDownloadIdToConfigMap() called")
    synchronized(sharedLock) {
      downloadIdToConfig = storageManager.loadDownloadIdToConfigMap()
      logD(NAME, "loadDownloadIdToConfigMap() loaded ${downloadIdToConfig.size} entries")
    }
  }

  private fun saveConfigMap() {
    synchronized(sharedLock) {
      storageManager.saveProgressConfig(
        progressReporter.getProgressInterval(),
        progressReporter.getProgressMinBytes()
      )
    }
  }

  private fun loadConfigMap() {
    synchronized(sharedLock) {
      val (interval, minBytes) = storageManager.loadProgressConfig()
      if (interval > 0 || minBytes > 0) {
        progressReporter.configure(interval, minBytes)
        // Sync notification update interval with progress interval for Android 14+
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
          UIDTDownloadJobService.setNotificationUpdateInterval(interval)
        }
      }
    }
  }

  private fun stopTaskProgress(configId: String) {
    val onProgressFuture = configIdToProgressFuture[configId]
    if (onProgressFuture != null) {
      onProgressFuture.cancel(true)
      configIdToProgressFuture.remove(configId)
    }
    // Clear any batched progress report to prevent stale data from being emitted
    // when a new download starts with the same configId
    progressReporter.clearPendingReport(configId)
  }

  // ============= Upload methods =============

  // Listener for upload events
  private val uploadListener = object : Uploader.UploadListener {
    override fun onBegin(id: String, expectedBytes: Long) {
      synchronized(sharedLock) {
        uploadConfigs[id]?.let { config ->
          config.reportedBegin = true
          config.bytesTotal = expectedBytes
        }
      }
      uploadEventEmitter.emitBegin(id, expectedBytes)
    }

    override fun onProgress(id: String, bytesUploaded: Long, bytesTotal: Long) {
      synchronized(sharedLock) {
        uploadConfigs[id]?.let { config ->
          config.bytesUploaded = bytesUploaded
          config.bytesTotal = bytesTotal
        }
      }
      // Use progress reporter for batching
      uploadProgressReporter.reportProgress(id, bytesUploaded, bytesTotal)
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        UIDTUploadJobs.reportProgress(reactContext, id, bytesUploaded, bytesTotal)
      }
    }

    override fun onPartComplete(id: String, part: UploadPartResult) {
      synchronized(sharedLock) {
        uploadConfigs[id]?.let { config ->
          // A new list: the persisted one may be serialized concurrently
          config.completedParts = config.completedParts.orEmpty() + part
          storageManager.saveUploadConfigs(uploadConfigs)
        }
      }
    }

    override fun onComplete(
      id: String,
      responseCode: Int,
      responseBody: String,
      responseHeaders: Map<String, String>,
      parts: List<UploadPartResult>?,
      bytesUploaded: Long,
      bytesTotal: Long
    ) {
      synchronized(sharedLock) {
        uploadConfigs[id]?.state = DownloadConstants.TASK_COMPLETED
        uploadConfigs.remove(id)
        // Progress still buffered must not arrive after uploadComplete
        uploadProgressReporter.clearDownloadState(id)
        // Remove from persistent storage on completion
        storageManager.saveUploadConfigs(uploadConfigs)
        uploadHoldMs.remove(id)
      }
      // Before the event: JS may call completeHandler as soon as it gets it
      endUploadTransfer(id)
      uploadEventEmitter.emitComplete(id, responseCode, responseBody, responseHeaders, parts, bytesUploaded, bytesTotal)
    }

    override fun onError(id: String, error: String, errorCode: Int) {
      synchronized(sharedLock) {
        uploadConfigs[id]?.state = DownloadConstants.TASK_CANCELING
        uploadConfigs.remove(id)
        uploadProgressReporter.clearDownloadState(id)
        // Remove from persistent storage on error
        storageManager.saveUploadConfigs(uploadConfigs)
        uploadHoldMs.remove(id)
      }
      endUploadTransfer(id)
      uploadEventEmitter.emitFailed(id, error, errorCode)
    }
  }

  private fun endUploadTransfer(id: String) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      UIDTUploadJobs.onTransferEnded(reactContext, id)
    }
  }

  private fun cancelUploadJob(id: String) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      UIDTUploadJobs.onTransferCancelled(reactContext, id)
    }
  }

  fun upload(options: ReadableMap) {
    // Ensure event emitter is initialized
    ensureEventEmitterInitialized()

    val id = options.getString("id")
    val url = options.getString("url")
    val source = options.getString("source")
    val method = if (options.hasKey("method")) options.getString("method") else "POST"
    val metadata = if (options.hasKey("metadata")) {
      when (options.getType("metadata")) {
        ReadableType.String -> options.getString("metadata")
        ReadableType.Map -> {
          try {
            val map = options.getMap("metadata")
            ReadableConverters.toJsonObject(map)?.toString() ?: "{}"
          } catch (e: Exception) {
            logW(NAME, "Failed to convert metadata map to string: ${e.message}")
            "{}"
          }
        }
        else -> null
      }
    } else null

    val fieldName = if (options.hasKey("fieldName")) options.getString("fieldName") else null
    val mimeType = if (options.hasKey("mimeType")) options.getString("mimeType") else null
    val headers = if (options.hasKey("headers")) {
      val headersMap = options.getMap("headers")
      val result = mutableMapOf<String, String>()
      if (headersMap != null) {
        val iterator = headersMap.keySetIterator()
        while (iterator.hasNextKey()) {
          val key = iterator.nextKey()
          result[key] = headersMap.getString(key) ?: ""
        }
      }
      result
    } else null
    val parameters = if (options.hasKey("parameters")) {
      val paramsMap = options.getMap("parameters")
      val result = mutableMapOf<String, String>()
      if (paramsMap != null) {
        val iterator = paramsMap.keySetIterator()
        while (iterator.hasNextKey()) {
          val key = iterator.nextKey()
          result[key] = paramsMap.getString(key) ?: ""
        }
      }
      result
    } else null

    val partUrls = if (options.hasKey("partUrls") && !options.isNull("partUrls")) {
      options.getArray("partUrls")?.let { array -> (0 until array.size()).mapNotNull { array.getString(it) } }
    } else null
    val partSize = if (options.hasKey("partSize") && !options.isNull("partSize")) options.getDouble("partSize").toLong() else 0L
    val completeHandlerTimeoutMs = if (options.hasKey("androidCompleteHandlerTimeout") && !options.isNull("androidCompleteHandlerTimeout")) {
      options.getDouble("androidCompleteHandlerTimeout").toLong().coerceAtLeast(0L)
    } else null

    // Progress settings
    val progressIntervalScope = options.getInt("progressInterval")
    // 0 is a valid value (percentage only), so it has to be applied too
    val progressMinBytesScope = if (options.hasKey("progressMinBytes")) options.getDouble("progressMinBytes").toLong() else -1L
    if (progressIntervalScope > 0 || progressMinBytesScope >= 0) {
      val newInterval = if (progressIntervalScope > 0) progressIntervalScope.toLong() else uploadProgressReporter.getProgressInterval()
      val newMinBytes = if (progressMinBytesScope >= 0) progressMinBytesScope else uploadProgressReporter.getProgressMinBytes()
      uploadProgressReporter.configure(newInterval, newMinBytes)
    }

    if (id == null || url == null || source == null) {
      logE(NAME, "upload: id, url and source must be set.")
      return
    }

    val config = RNBGDUploadTaskConfig(
      id = id,
      url = url,
      source = source,
      metadata = metadata ?: "{}",
      method = method ?: "POST",
      headers = headers,
      fieldName = fieldName,
      mimeType = mimeType,
      parameters = parameters,
      partUrls = partUrls,
      partSize = partSize
    )

    synchronized(sharedLock) {
      uploadConfigs[id] = config
      uploadProgressReporter.initializeDownload(id)
      // Persist upload config for app restart recovery
      storageManager.saveUploadConfigs(uploadConfigs)
    }

    startUploadJob(id, source, completeHandlerTimeoutMs)
    uploader.startUpload(config, uploadListener)
  }

  /**
   * Give the upload a user-initiated data transfer job, which keeps the app's network
   * up in the background on Android 14+. Without one the upload still runs, but only
   * while the app is in the foreground.
   */
  private fun startUploadJob(id: String, source: String, completeHandlerTimeoutMs: Long?) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return
    val holdMs = completeHandlerTimeoutMs ?: UIDTUploadJobs.DEFAULT_HOLD_MS
    synchronized(sharedLock) { uploadHoldMs[id] = holdMs }
    UIDTUploadJobs.start(reactContext, id, File(source.removePrefix("file://")).length(), holdMs)
  }

  fun pauseUploadTask(configId: String) {
    synchronized(sharedLock) {
      uploadConfigs[configId]?.state = DownloadConstants.TASK_SUSPENDED
      uploadProgressReporter.clearPendingReport(configId)
      // Persist state change
      storageManager.saveUploadConfigs(uploadConfigs)
    }
    uploader.pause(configId)
    cancelUploadJob(configId)
    logD(NAME, "Paused upload: $configId")
  }

  fun resumeUploadTask(configId: String) {
    val config = synchronized(sharedLock) {
      uploadConfigs[configId]?.state = DownloadConstants.TASK_RUNNING
      // Persist state change
      storageManager.saveUploadConfigs(uploadConfigs)
      // A resumed upload starts over, so progress thresholds start from 0 too
      uploadProgressReporter.clearDownloadState(configId)
      uploadProgressReporter.initializeDownload(configId)
      uploadConfigs[configId]
    }
    if (config != null) {
      startUploadJob(configId, config.source, synchronized(sharedLock) { uploadHoldMs[configId] })
    }
    if (!uploader.resume(configId, uploadListener) && config != null && uploader.getState(configId) == null) {
      // Restored after a restart: nothing is in memory to resume, so upload it again
      uploader.startUpload(config, uploadListener)
      logD(NAME, "Restarted restored upload: $configId")
      return
    }
    logD(NAME, "Resumed upload: $configId")
  }

  fun stopUploadTask(configId: String) {
    synchronized(sharedLock) {
      uploadConfigs.remove(configId)
      uploadProgressReporter.clearDownloadState(configId)
      // Remove from persistent storage
      storageManager.saveUploadConfigs(uploadConfigs)
    }
    uploader.cancel(configId)
    // JS stops every finished upload too, right before onDone: a job held for
    // completeHandler stays, only a transfer still running loses its job
    cancelUploadJob(configId)
    logD(NAME, "Stopped upload: $configId")
  }

  fun getExistingUploadTasks(promise: Promise) {
    val foundTasks = Arguments.createArray()

    synchronized(sharedLock) {
      for ((id, config) in uploadConfigs) {
        val uploadState = uploader.getState(id)
        val params = Arguments.createMap()
        params.putString("id", config.id)
        params.putString("metadata", config.metadata)

        val state = when {
          uploadState?.isPaused?.get() == true -> DownloadConstants.TASK_SUSPENDED
          uploadState?.isCancelled?.get() == true -> DownloadConstants.TASK_CANCELING
          uploadState != null -> DownloadConstants.TASK_RUNNING
          else -> config.state
        }
        params.putInt("state", state)

        val bytesUploaded = uploadState?.bytesUploaded?.get() ?: config.bytesUploaded
        val bytesTotal = uploadState?.bytesTotal ?: config.bytesTotal
        params.putDouble("bytesUploaded", bytesUploaded.toDouble())
        params.putDouble("bytesTotal", bytesTotal.toDouble())

        foundTasks.pushMap(params)
      }
    }

    promise.resolve(foundTasks)
  }
}
