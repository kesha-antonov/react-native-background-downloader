package com.kesha_antonov

import android.app.DownloadManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.database.Cursor
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.WritableMap
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Wrapper around Android's DownloadManager for managing file downloads.
 * Provides methods for downloading, canceling, and querying download status.
 *
 * For pause/resume functionality, this class integrates with:
 * - UIDTDownloadJobService (Android 14+): Uses User-Initiated Data Transfer jobs
 *   which are not affected by App Standby Buckets and work properly on Android 16+
 * - ResumableDownloadService (Android < 14): Uses foreground service with dataSync type
 *
 * Both use HTTP Range headers to support true pause/resume, even in the background.
 */
class Downloader(private val context: Context, private val storageManager: com.kesha_antonov.utils.StorageManager? = null) {

  companion object {
    private const val TAG = "RNBackgroundDownloader"
    private const val HTTP_RANGE_NOT_SATISFIABLE = 416
  }

  val downloadManager: DownloadManager = context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager

  // Service for background resumable downloads
  private var downloadService: ResumableDownloadService? = null
  private var serviceBound = false
  private val pendingServiceOperations = java.util.concurrent.ConcurrentLinkedQueue<() -> Unit>()

  // Track which config IDs are using resumable downloads (paused state)
  // This is loaded from persistent storage and synchronized with it
  private val pausedDownloads = ConcurrentHashMap<String, PausedDownloadInfo>()

  // Downloads that finished while the app wasn't running, found on recovery. Reported once
  // as completed by getExistingDownloadTasks (takeFinishedDownloads)
  private val finishedDownloads = ConcurrentHashMap<String, PausedDownloadInfo>()

  // Track download IDs that are being intentionally cancelled (to ignore broadcast events)
  // The value indicates the cancellation intent: PAUSING or STOPPING
  enum class CancelIntent { PAUSING, STOPPING }
  private val cancellingDownloads = ConcurrentHashMap<Long, CancelIntent>()

  // Service connection
  private val serviceConnection = object : ServiceConnection {
    override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
      val binder = service as ResumableDownloadService.LocalBinder
      downloadService = binder.getService()
      serviceBound = true
      RNBackgroundDownloaderModuleImpl.logD(TAG, "ResumableDownloadService connected")

      // Execute any pending operations
      var operation = pendingServiceOperations.poll()
      while (operation != null) {
        operation.invoke()
        operation = pendingServiceOperations.poll()
      }
    }

    override fun onServiceDisconnected(name: ComponentName?) {
      downloadService = null
      serviceBound = false
      RNBackgroundDownloaderModuleImpl.logD(TAG, "ResumableDownloadService disconnected")
    }
  }

  // Expose resumableDownloader for compatibility (delegates to service)
  // Cache a fallback instance to avoid creating new instances on every access when service is null
  private val fallbackResumableDownloader: ResumableDownloader by lazy { ResumableDownloader() }
  val resumableDownloader: ResumableDownloader
    get() = downloadService?.resumableDownloader ?: fallbackResumableDownloader

  /**
   * The canonical per-download record: everything needed to start, persist, or
   * resume one download. It travels through start, pause/resume and the
   * recovery-snapshot paths, so a new per-download option is added here once
   * instead of in every signature along the way.
   */
  data class PausedDownloadInfo(
    val configId: String,
    val url: String,
    val destination: String,
    val headers: Map<String, String>,
    val bytesDownloaded: Long,
    val bytesTotal: Long,
    val metadata: String = "{}",
    val isAllowedOverMetered: Boolean = true
  )

  init {
    bindToService()
    // Load persisted paused downloads
    storageManager?.let {
      val loadedPaused = it.loadPausedDownloads()
      if (loadedPaused.isNotEmpty()) {
        pausedDownloads.putAll(loadedPaused)
      }
    }
    // Recover any resumable downloads that were active when the app was last
    // force-stopped (their foreground service and in-memory state were lost).
    restoreRecoverableDownloads()
  }

  private fun bindToService() {
    val intent = Intent(context, ResumableDownloadService::class.java)
    context.bindService(intent, serviceConnection, Context.BIND_AUTO_CREATE)
  }

  fun unbindService() {
    if (serviceBound) {
      context.unbindService(serviceConnection)
      serviceBound = false
    }
  }

  /**
   * Set the download listener for resumable downloads.
   * Also sets the UIDT listener on Android 14+ so that ongoing UIDT jobs
   * (e.g. ones that survived app termination) can forward events to JS after
   * the app is reopened.
   */
  fun setResumableDownloadListener(listener: ResumableDownloader.DownloadListener) {
    // For UIDT jobs (Android 14+), set the listener directly on the registry.
    // This reconnects event forwarding after app restart when UIDT jobs are
    // already running but UIDTJobRegistry.downloadListener was null in the
    // fresh process.
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      UIDTDownloadJobService.downloadListener = listener
    }
    executeWhenServiceReady {
      downloadService?.setDownloadListener(listener)
    }
  }

  private fun executeWhenServiceReady(operation: () -> Unit) {
    if (serviceBound && downloadService != null) {
      operation()
    } else {
      pendingServiceOperations.offer(operation)
      // Ensure service is started
      bindToService()
    }
  }

  fun download(request: DownloadManager.Request): Long {
    return downloadManager.enqueue(request)
  }

  /**
   * Clean up any stale state for a download ID before starting.
   * This handles cases where a previous download was interrupted without proper cleanup.
   */
  fun cleanupStaleState(configId: String, destination: String) {
    // A cancel kept from the notification (CancelDownloadReceiver) belongs to the
    // download this one replaces, and would otherwise report the new one as cancelled
    storageManager?.removeCancelledDownload(configId)
    // Remove any stale paused state from a previous download with the same ID
    val pausedInfo = pausedDownloads.remove(configId)
    if (pausedInfo != null) {
      // Persist the removal
      savePausedDownloads()
      // Clean up partially downloaded destination file if it exists
      val destFile = File(pausedInfo.destination)
      if (destFile.exists()) {
        destFile.delete()
      }
    }
    // A failed or paused download with another ID but the same destination loses its
    // partial file to this one. Forget it, or stopping it would delete the new file
    val replaced = pausedDownloads.filterValues { it.destination == destination }.keys
    if (replaced.isNotEmpty()) {
      replaced.forEach { pausedDownloads.remove(it) }
      savePausedDownloads()
    }
  }

  /**
   * Cancel a download and mark it as being stopped to ignore broadcast events.
   */
  fun cancel(downloadId: Long): Int {
    cancellingDownloads[downloadId] = CancelIntent.STOPPING
    return downloadManager.remove(downloadId)
  }

  /**
   * Get the cancellation intent for a download ID, if any.
   * Returns null if the download is not being intentionally cancelled.
   */
  fun getCancelIntent(downloadId: Long): CancelIntent? {
    return cancellingDownloads[downloadId]
  }

  /**
   * Atomically get and clear the cancellation tracking for a download ID.
   * This is thread-safe and avoids race conditions between checking and clearing.
   * Returns the cancel intent if it was set, or null if not.
   */
  fun getAndClearCancelIntent(downloadId: Long): CancelIntent? {
    return cancellingDownloads.remove(downloadId)
  }

  /**
   * Clear the cancellation tracking for a download ID.
   */
  fun clearCancelIntent(downloadId: Long) {
    cancellingDownloads.remove(downloadId)
  }

  /**
   * Pause a download. This cancels the DownloadManager download and saves state
   * so it can be resumed later using HTTP Range headers.
   */
  fun pause(downloadId: Long, configId: String, url: String, destination: String, headers: Map<String, String>, metadata: String, isAllowedOverMetered: Boolean): Boolean {
    // Mark this download as being paused to ignore broadcast events
    cancellingDownloads[downloadId] = CancelIntent.PAUSING

    // Query current progress before cancelling
    val status = checkDownloadStatus(downloadId)
    val bytesDownloaded = status.getDouble("bytesDownloaded").toLong()
    val bytesTotal = status.getDouble("bytesTotal").toLong()

    // Cancel the DownloadManager download
    downloadManager.remove(downloadId)

    // Save paused state for later resume
    savePausedDownloadState(
      PausedDownloadInfo(
        configId = configId,
        url = url,
        destination = destination,
        headers = headers,
        bytesDownloaded = bytesDownloaded,
        bytesTotal = bytesTotal,
        metadata = metadata,
        isAllowedOverMetered = isAllowedOverMetered
      )
    )

    RNBackgroundDownloaderModuleImpl.logD(TAG, "Paused download $configId at $bytesDownloaded/$bytesTotal bytes")
    return true
  }

  /**
   * Save paused download state so the download can be resumed later.
   * This is called when pausing a download that was started via ResumableDownloader
   * (e.g., on Android 16+ or when DownloadManager path restrictions apply).
   */
  fun savePausedDownloadState(info: PausedDownloadInfo) {
    pausedDownloads[info.configId] = info

    // Persist to storage for app restart persistence
    savePausedDownloads()

    RNBackgroundDownloaderModuleImpl.logD(TAG, "Saved paused state for download ${info.configId} at ${info.bytesDownloaded}/${info.bytesTotal} bytes")
  }

  /**
   * Update headers for a paused download.
   * This allows changing auth tokens before resuming.
   */
  fun updatePausedDownloadHeaders(configId: String, headers: Map<String, String>) {
    val pausedInfo = pausedDownloads[configId] ?: return

    pausedDownloads[configId] = pausedInfo.copy(headers = headers)
    savePausedDownloads()

    RNBackgroundDownloaderModuleImpl.logD(TAG, "Updated headers for paused download $configId")
  }

  /**
   * Resume a paused download using the background service with HTTP Range headers.
   */
  fun resume(configId: String, listener: ResumableDownloader.DownloadListener): Boolean {
    val pausedInfo = pausedDownloads.remove(configId)
    if (pausedInfo == null) {
      RNBackgroundDownloaderModuleImpl.logW(TAG, "No paused download found for configId: $configId")
      return false
    }

    // Persist the removal from paused state (it's now actively downloading)
    savePausedDownloads()

    // The record's byte count can lag the partial file (e.g. the download was
    // resumed in-service and transferred further before a force-stop froze the
    // record). The file grows by sequential appends, so its on-disk length is
    // the authoritative resume offset - resuming below it would append
    // mid-stream data at the end of the file and corrupt it. A missing file
    // (pausing a DownloadManager download removes it, and its partial file
    // with it) means starting from 0, or only the tail would be saved.
    val destFile = File(pausedInfo.destination)
    val onDiskBytes = if (destFile.exists()) destFile.length() else 0L
    val resumeInfo = if (onDiskBytes != pausedInfo.bytesDownloaded) {
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Adjusting resume offset for $configId from ${pausedInfo.bytesDownloaded} to on-disk $onDiskBytes bytes")
      pausedInfo.copy(bytesDownloaded = onDiskBytes)
    } else {
      pausedInfo
    }

    // Progress saves the next snapshot, but the resume can fail before any
    saveActiveDownloadSnapshot(resumeInfo)

    // Start the foreground service for background download
    startDownloadService(resumeInfo, listener)

    RNBackgroundDownloaderModuleImpl.logD(TAG, "Resuming download $configId from ${resumeInfo.bytesDownloaded} bytes via service")
    return true
  }

  /**
   * Start a download via the appropriate background mechanism.
   *
   * On Android 14+ (API 34+), uses User-Initiated Data Transfer (UIDT) jobs which:
   * - Are not affected by App Standby Buckets quotas
   * - Can run for extended periods as system conditions allow
   * - Work properly on Android 16+ where foreground services are restricted
   *
   * On Android < 14, uses the foreground service with dataSync type.
   *
   * @param allowServiceFallback when false, a download that can't get a UIDT job
   *        is reported back to the caller (`false`) instead of being handed to
   *        the foreground service, so the caller can pick another mechanism.
   * @return whether a mechanism took the download.
   */
  private fun startDownloadService(
    info: PausedDownloadInfo,
    listener: ResumableDownloader.DownloadListener,
    allowServiceFallback: Boolean = true
  ): Boolean {
    // On Android 14+, use UIDT jobs for better background execution
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      // Set the listener for UIDT job callbacks
      UIDTDownloadJobService.downloadListener = listener

      // Schedule UIDT job
      val scheduled = UIDTDownloadJobService.scheduleDownload(
        context = context,
        configId = info.configId,
        url = info.url,
        destination = info.destination,
        headers = info.headers,
        startByte = info.bytesDownloaded,
        totalBytes = info.bytesTotal,
        metadata = info.metadata,
        isAllowedOverMetered = info.isAllowedOverMetered
      )

      if (scheduled) {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Using UIDT job for download: ${info.configId}")
        return true
      }

      if (!allowServiceFallback) {
        RNBackgroundDownloaderModuleImpl.logW(TAG, "UIDT scheduling failed for ${info.configId}, leaving the mechanism to the caller")
        return false
      }

      // Fall through to foreground service if UIDT scheduling fails
      RNBackgroundDownloaderModuleImpl.logW(TAG, "UIDT scheduling failed, falling back to foreground service")
    } else if (!allowServiceFallback) {
      return false
    }

    // On Android < 14 or if UIDT fails, use foreground service.
    // When isAllowedOverMetered=false the service gates the transfer on an
    // unmetered network via a ConnectivityManager callback (waits like
    // DownloadManager's "queued for WiFi" instead of failing).
    // First, ensure the service is started as a foreground service
    // Use a no-op action to just wake up the service
    val startIntent = Intent(context, ResumableDownloadService::class.java)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      try {
        context.startForegroundService(startIntent)
      } catch (e: Exception) {
        RNBackgroundDownloaderModuleImpl.logW(TAG, "Could not start foreground service: ${e.message}")
      }
    } else {
      context.startService(startIntent)
    }

    // Now use the direct service call path
    val settled = AtomicBoolean(false)
    executeWhenServiceReady {
      // Lost the race to the watchdog below - the download was already failed
      if (!settled.compareAndSet(false, true)) return@executeWhenServiceReady

      downloadService?.setDownloadListener(listener)
      downloadService?.startDownload(
        info.configId,
        info.url,
        info.destination,
        info.headers,
        info.bytesDownloaded,
        info.bytesTotal,
        info.isAllowedOverMetered
      )
    }

    if (settled.get()) return true

    // The service wasn't connected, so the download is parked until it is. That
    // normally takes milliseconds, but when the system refuses to start the
    // service - a background start on Android 12+, say - nothing ever runs the
    // parked operation, and the task would stay pending in JS with no event
    // either way. Fail it instead of letting it hang.
    Handler(Looper.getMainLooper()).postDelayed({
      if (settled.compareAndSet(false, true)) {
        RNBackgroundDownloaderModuleImpl.logE(TAG, "Download service never started for ${info.configId}")
        listener.onError(info.configId, "Could not start the download service", -1)
      }
    }, DownloadConstants.SERVICE_START_TIMEOUT_MS)

    return true
  }

  /**
   * Start a new download using ResumableDownloader (HTTP-based download): a UIDT
   * job on Android 14+, the foreground service below that.
   *
   * @param allowServiceFallback when false, a download that can't get a UIDT job
   *        is reported back as `false` instead of falling back to the foreground
   *        service - used where DownloadManager is still a viable next choice.
   * @return whether a mechanism took the download.
   */
  fun startResumableDownload(
    info: PausedDownloadInfo,
    listener: ResumableDownloader.DownloadListener,
    allowServiceFallback: Boolean = true
  ): Boolean {
    val started = startDownloadService(info, listener, allowServiceFallback)
    if (started) {
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Started ResumableDownloader for ${info.configId}")
    }
    return started
  }

  /**
   * Pause a resumable download that's currently in progress.
   */
  fun pauseResumable(configId: String): Boolean {
    // Check UIDT jobs on Android 14+
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      if (UIDTDownloadJobService.isActiveJob(configId)) {
        return UIDTDownloadJobService.pauseJob(context, configId)
      }
    }
    return downloadService?.pauseDownload(configId) ?: false
  }

  /**
   * Resume a paused resumable download.
   */
  fun resumeResumable(configId: String, listener: ResumableDownloader.DownloadListener): Boolean {
    // Check UIDT jobs on Android 14+
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      if (UIDTDownloadJobService.isActiveJob(configId)) {
        return UIDTDownloadJobService.resumeJob(context, configId, listener)
      }
    }
    executeWhenServiceReady {
      downloadService?.setDownloadListener(listener)
    }
    val resumed = downloadService?.resumeDownload(configId) ?: false
    if (resumed) {
      // The download is transferring again - drop the paused record so it can't
      // resurface after a restart with a byte count that lags the partial file
      val removed = pausedDownloads.remove(configId)
      if (removed != null) {
        savePausedDownloads()
        // Progress saves the next snapshot, but the resume can fail before any
        saveActiveDownloadSnapshot(removed)
      }
    }
    return resumed
  }

  /**
   * Cancel a resumable download and clean up partially downloaded files.
   */
  fun cancelResumable(configId: String): Boolean {
    // Cancel UIDT job if on Android 14+
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      UIDTDownloadJobService.cancelJob(context, configId)
    }

    // Clean up paused download state and partially downloaded file
    val pausedInfo = pausedDownloads.remove(configId)
    if (pausedInfo != null) {
      // Persist the removal
      savePausedDownloads()

      val destFile = File(pausedInfo.destination)
      if (destFile.exists()) {
        destFile.delete()
      }
    }

    return downloadService?.cancelDownload(configId) ?: false
  }

  /**
   * Check if a download is paused.
   */
  fun isPaused(configId: String): Boolean {
    // Check UIDT jobs on Android 14+
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      if (UIDTDownloadJobService.isPausedJob(configId)) {
        return true
      }
    }
    return pausedDownloads.containsKey(configId) || (downloadService?.isPaused(configId) ?: false)
  }

  /**
   * Get paused download info if available.
   */
  fun getPausedInfo(configId: String): PausedDownloadInfo? = pausedDownloads[configId]

  /**
   * Get all paused downloads.
   */
  fun getAllPausedDownloads(): Map<String, PausedDownloadInfo> {
    return pausedDownloads.toMap()
  }

  fun takeFinishedDownloads(): Map<String, PausedDownloadInfo> {
    val finished = finishedDownloads.toMap()
    finished.keys.forEach { finishedDownloads.remove(it) }
    return finished
  }

  /**
   * Get all in-progress resumable downloads tracked by the foreground service.
   * On Android 14+ active downloads run as UIDT jobs instead and are not included here.
   */
  fun getActiveResumableDownloads(): Map<String, ResumableDownloader.DownloadState> {
    return resumableDownloader.getActiveDownloads()
  }

  /**
   * Persist a recovery snapshot for an in-progress resumable download so it can be
   * recovered after a force-stop. Called throttled from progress callbacks.
   * The byte counter stored here is advisory only - on recovery the resume offset
   * is recomputed from the actual on-disk file length to avoid corruption.
   */
  fun saveActiveDownloadSnapshot(info: PausedDownloadInfo) {
    storageManager?.saveActiveDownload(info)
  }

  /**
   * Remove the recovery snapshot for a download (on complete, error, pause or stop).
   */
  fun removeActiveDownloadSnapshot(configId: String) {
    storageManager?.removeActiveDownload(configId)
  }

  /**
   * Keep a failed download as a paused one, so it can continue from its partial file once
   * the cause is gone (a full disk, an HTTP 503). Stopping it discards the file.
   *
   * @return whether there was anything to keep.
   */
  fun keepFailedDownload(configId: String, errorCode: Int): Boolean {
    // The server refused to continue from these bytes, and would again
    if (errorCode == HTTP_RANGE_NOT_SATISFIABLE) return false

    val snapshot = storageManager?.loadActiveDownloads()?.get(configId) ?: return false
    // It never got a response, so a file at the destination is from before this download
    if (snapshot.bytesDownloaded <= 0 && snapshot.bytesTotal <= 0) return false

    // The snapshot's byte count lags the file
    val fileLength = File(snapshot.destination).length()
    if (fileLength <= 0) return false

    savePausedDownloadState(snapshot.copy(bytesDownloaded = fileLength))
    return true
  }

  /**
   * Recover resumable downloads that were active when the app was force-stopped.
   * Moves their snapshots into the paused-downloads map (so getExistingDownloadTasks
   * surfaces them and resumeTask works), recomputing the resume offset from the
   * partial file's actual length. Snapshots without a partial file on disk are dropped.
   */
  private fun restoreRecoverableDownloads() {
    val sm = storageManager ?: return
    val recoverable = sm.loadActiveDownloads()
    if (recoverable.isEmpty()) {
      return
    }

    var recoveredCount = 0
    val stillLive = mutableSetOf<String>()
    for ((configId, info) in recoverable) {
      // Skip if it is already tracked as paused, or still live as a UIDT job.
      if (pausedDownloads.containsKey(configId)) {
        stillLive.add(configId)
        continue
      }
      // isActiveJob only knows jobs that already started in this process, and
      // this runs at startup - ask the JobScheduler, which still holds the job
      // whether it is running or waiting on a constraint. Recovering one of
      // those as paused would double-track a download that is about to start.
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
        (UIDTDownloadJobService.isActiveJob(configId) ||
          UIDTDownloadJobService.isScheduledJob(context, configId))
      ) {
        stillLive.add(configId)
        continue
      }

      val destFile = File(info.destination)
      val fileLength = if (destFile.exists()) destFile.length() else 0L

      // Finished with no app to report to: a job that completes in a process without the
      // app records its final size. Report it as done once, not as paused (resuming a
      // complete file fails with 416)
      if (info.bytesTotal > 0 && fileLength >= info.bytesTotal) {
        finishedDownloads[configId] = info.copy(bytesDownloaded = fileLength)
        continue
      }

      // Use the on-disk length as the authoritative resume offset. A length of 0
      // is still recoverable (restart from the beginning) - e.g. a download that
      // was parked waiting for an unmetered network when the app was killed.
      pausedDownloads[configId] = info.copy(bytesDownloaded = fileLength)
      recoveredCount++
    }

    if (recoveredCount > 0) {
      savePausedDownloads()
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Recovered $recoveredCount interrupted resumable download(s) after force-stop")
    }

    // Drop the snapshots recovery consumed, but keep the ones belonging to
    // downloads that are still live: a scheduled job that hasn't transferred a
    // byte yet has no progress callback to re-save its snapshot, so clearing the
    // whole store would lose it if the app is force-stopped again.
    for (configId in recoverable.keys) {
      if (configId !in stillLive) {
        sm.removeActiveDownload(configId)
      }
    }
  }

  /**
   * Persist paused downloads to storage.
   */
  private fun savePausedDownloads() {
    if (storageManager == null) {
      return
    }
    storageManager.savePausedDownloads(pausedDownloads.toMap())
  }

  /**
   * Check if download is using resumable downloader (either UIDT job or foreground service).
   */
  fun isResumableDownload(configId: String): Boolean {
    // Check UIDT jobs on Android 14+
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      if (UIDTDownloadJobService.isActiveJob(configId)) {
        return true
      }
    }
    return downloadService?.getState(configId) != null
  }

  /**
   * Remove paused state for a config ID and clean up partially downloaded files.
   */
  fun removePausedState(configId: String) {
    val pausedInfo = pausedDownloads.remove(configId)
    if (pausedInfo != null) {
      // Persist the removal
      savePausedDownloads()

      val destFile = File(pausedInfo.destination)
      if (destFile.exists()) {
        destFile.delete()
      }
    }
  }

  /**
   * Runs the module's download-complete handling for [downloadId], like a
   * DOWNLOAD_COMPLETE broadcast would. Not a real broadcast: the receiver only
   * accepts broadcasts from DownloadManager, so other apps can't fake one.
   */
  @Volatile
  var downloadEndedHandler: ((Long) -> Unit)? = null

  fun reportDownloadEnded(downloadId: Long) {
    val handler = downloadEndedHandler ?: return
    // On the main thread, where the receiver runs too
    android.os.Handler(android.os.Looper.getMainLooper()).post { handler(downloadId) }
  }

  fun checkDownloadStatus(downloadId: Long): WritableMap {
    val query = DownloadManager.Query()
    query.setFilterById(downloadId)

    var result = Arguments.createMap()

    try {
      downloadManager.query(query)?.use { cursor ->
        if (cursor.moveToFirst()) {
          result = getDownloadStatus(cursor)
        } else {
          result.putString("downloadId", downloadId.toString())
          result.putInt("status", DownloadManager.STATUS_FAILED)
          result.putInt("reason", -1)
          result.putString("reasonText", "COULD_NOT_FIND")
        }
      }
    } catch (e: Exception) {
      RNBackgroundDownloaderModuleImpl.logE(TAG, "Downloader: ${Log.getStackTraceString(e)}")
    }

    return result
  }

  fun getDownloadStatus(cursor: Cursor): WritableMap {
    val downloadId = cursor.getString(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_ID))
    var localUri = cursor.getString(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI))
    val bytesDownloadedSoFar = cursor.getString(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR))
    val totalSizeBytes = cursor.getString(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES))
    val status = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
    val reason = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON))

    localUri = localUri?.replace("file://", "")

    val reasonText = if (status == DownloadManager.STATUS_PAUSED || status == DownloadManager.STATUS_FAILED) {
      getReasonText(status, reason)
    } else {
      ""
    }

    val result = Arguments.createMap()
    result.putString("downloadId", downloadId)
    result.putInt("status", status)
    result.putInt("reason", reason)
    result.putString("reasonText", reasonText)
    result.putDouble("bytesDownloaded", bytesDownloadedSoFar.toDouble())
    result.putDouble("bytesTotal", totalSizeBytes.toDouble())
    result.putString("localUri", localUri)

    return result
  }

  fun getReasonText(status: Int, reason: Int): String {
    return when (status) {
      DownloadManager.STATUS_FAILED -> when (reason) {
        DownloadManager.ERROR_CANNOT_RESUME -> "ERROR_CANNOT_RESUME"
        DownloadManager.ERROR_DEVICE_NOT_FOUND -> "ERROR_DEVICE_NOT_FOUND"
        DownloadManager.ERROR_FILE_ALREADY_EXISTS -> "ERROR_FILE_ALREADY_EXISTS"
        DownloadManager.ERROR_FILE_ERROR -> "ERROR_FILE_ERROR"
        DownloadManager.ERROR_HTTP_DATA_ERROR -> "ERROR_HTTP_DATA_ERROR"
        DownloadManager.ERROR_INSUFFICIENT_SPACE -> "ERROR_INSUFFICIENT_SPACE"
        DownloadManager.ERROR_TOO_MANY_REDIRECTS -> "ERROR_TOO_MANY_REDIRECTS"
        DownloadManager.ERROR_UNHANDLED_HTTP_CODE -> "ERROR_UNHANDLED_HTTP_CODE"
        else -> "ERROR_UNKNOWN"
      }
      DownloadManager.STATUS_PAUSED -> when (reason) {
        DownloadManager.PAUSED_QUEUED_FOR_WIFI -> "PAUSED_QUEUED_FOR_WIFI"
        DownloadManager.PAUSED_UNKNOWN -> "PAUSED_UNKNOWN"
        DownloadManager.PAUSED_WAITING_FOR_NETWORK -> "PAUSED_WAITING_FOR_NETWORK"
        DownloadManager.PAUSED_WAITING_TO_RETRY -> "PAUSED_WAITING_TO_RETRY"
        else -> "UNKNOWN"
      }
      else -> "UNKNOWN"
    }
  }
}
