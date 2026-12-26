package com.kesha_antonov

import android.net.Network
import com.kesha_antonov.utils.HeaderUtils
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * A resumable downloader that supports pause/resume functionality using HTTP Range headers.
 * This is used as a fallback when the standard DownloadManager doesn't support pause/resume.
 */
class ResumableDownloader {

  // How long a transfer may stall before it's retried, and the waits before each retry;
  // shorter in tests
  internal var readTimeoutMs = DownloadConstants.READ_TIMEOUT_MS
  internal var networkRetryDelaysMs = DownloadConstants.NETWORK_RETRY_DELAYS_MS

  companion object {
    private const val TAG = "ResumableDownloader"

    @Volatile
    private var maxConcurrentTransfers = DownloadConstants.DEFAULT_MAX_PARALLEL_DOWNLOADS

    /**
     * Cap on transfers running at once, from the JS `maxParallelDownloads`
     * config. Applies to every downloader instance: this path is the one with no
     * scheduler of its own in front of it, so without a cap a batch of downloads
     * takes a thread and a socket each.
     *
     * Raising it lets already waiting downloads start on the next slot release;
     * lowering it never interrupts a transfer that is already running.
     */
    fun setMaxConcurrentTransfers(max: Int) {
      maxConcurrentTransfers = max.coerceAtLeast(1)
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Max concurrent transfers set to $maxConcurrentTransfers")
    }
  }

  data class DownloadState(
    val id: String,
    val url: String,
    val destination: String,
    val headers: Map<String, String>,
    val isPaused: AtomicBoolean = AtomicBoolean(false),
    val isCancelled: AtomicBoolean = AtomicBoolean(false),
    val bytesDownloaded: AtomicLong = AtomicLong(0),
    var bytesTotal: Long = -1,
    @Volatile var thread: Thread? = null,
    @Volatile var connection: HttpURLConnection? = null,
    @Volatile var inputStream: InputStream? = null,
    var hasReportedBegin: Boolean = false,
    // Session counter to detect stale threads after pause/resume
    val sessionId: AtomicLong = AtomicLong(0),
    // Whether this download may transfer over metered networks
    val isAllowedOverMetered: Boolean = true,
    // When set, the HTTP connection is opened on this specific network so an
    // unmetered-only download can never leak onto a metered default network
    @Volatile var network: Network? = null,
    // Kept so a download that had to wait for a concurrency slot can be started
    // later without the caller having to hand the listener over again
    @Volatile var listener: DownloadListener? = null
  )

  private val activeDownloads = ConcurrentHashMap<String, DownloadState>()

  // Concurrency accounting. `transferring` maps a download to the session ID of
  // the transfer holding its slot, so a restarted download's old thread can't
  // release the slot its replacement took. `waitingForSlot` is FIFO.
  private val transferLock = Any()
  private val transferring = mutableMapOf<String, Long>()
  private val waitingForSlot = ArrayDeque<String>()

  interface DownloadListener {
    fun onBegin(id: String, expectedBytes: Long, headers: Map<String, String>)
    fun onProgress(id: String, bytesDownloaded: Long, bytesTotal: Long)
    fun onComplete(id: String, location: String, bytesDownloaded: Long, bytesTotal: Long)
    fun onError(id: String, error: String, errorCode: Int)
  }

  /**
   * Start a new download or resume from a specific byte position.
   * @param startByte The byte position to start from (for resuming paused DownloadManager downloads)
   * @param totalBytes The total bytes if known (for resuming)
   */
  // isAllowedOverMetered is deliberately not defaulted: a call site that forgets
  // it must not compile, or the metered restriction silently reverts to allowed
  fun startDownload(
    id: String,
    url: String,
    destination: String,
    headers: Map<String, String>,
    listener: DownloadListener,
    startByte: Long = 0,
    totalBytes: Long = -1,
    isAllowedOverMetered: Boolean,
    network: Network? = null
  ) {
    val state = registerNewDownload(id, url, destination, headers, startByte, totalBytes, isAllowedOverMetered)
    state.network = network
    state.listener = listener

    beginOrQueueTransfer(state)
  }

  /**
   * Start the download's transfer, or leave it waiting when the concurrency cap
   * is already reached. A waiting download starts as soon as a running transfer
   * ends - completed, failed, paused or cancelled, all of which end its thread.
   */
  private fun beginOrQueueTransfer(state: DownloadState) {
    val sessionId = state.sessionId.get()

    synchronized(transferLock) {
      if (transferring.size >= maxConcurrentTransfers) {
        if (!waitingForSlot.contains(state.id)) {
          waitingForSlot.addLast(state.id)
        }
        RNBackgroundDownloaderModuleImpl.logD(
          TAG,
          "Queued download ${state.id}: ${transferring.size} transfer(s) running, max $maxConcurrentTransfers"
        )
        return
      }
      transferring[state.id] = sessionId
    }

    startTransferThread(state, sessionId)
  }

  private fun startTransferThread(state: DownloadState, sessionId: Long) {
    val listener = state.listener
    if (listener == null) {
      RNBackgroundDownloaderModuleImpl.logW(TAG, "No listener for ${state.id}, cannot start transfer")
      releaseTransferSlot(state.id, sessionId)
      return
    }

    val thread = Thread {
      try {
        downloadWithResume(state, listener, sessionId)
      } finally {
        // The thread ends on every outcome - complete, error, pause, cancel and
        // stale-session exits - so this is the one place a slot is given back
        releaseTransferSlot(state.id, sessionId)
      }
    }
    state.thread = thread
    thread.start()
  }

  /**
   * Give back the slot held by this transfer and start the next download waiting
   * for one. Ignores a release from a superseded session: a restarted download
   * must not release the slot its replacement is holding.
   */
  private fun releaseTransferSlot(id: String, sessionId: Long) {
    var next: DownloadState? = null
    var nextSessionId = 0L

    synchronized(transferLock) {
      if (transferring[id] != sessionId) return
      transferring.remove(id)

      while (next == null && waitingForSlot.isNotEmpty()) {
        val candidateId = waitingForSlot.removeFirst()
        val candidate = activeDownloads[candidateId] ?: continue
        // Skip downloads that stopped waiting while they were in the queue
        if (candidate.isCancelled.get() || candidate.isPaused.get()) continue
        if (transferring.containsKey(candidateId)) continue

        nextSessionId = candidate.sessionId.get()
        transferring[candidateId] = nextSessionId
        next = candidate
      }
    }

    next?.let { startTransferThread(it, nextSessionId) }
  }

  /** Drop a download from the waiting queue (paused, cancelled or restarted). */
  private fun dropFromWaitingQueue(id: String) {
    synchronized(transferLock) { waitingForSlot.remove(id) }
  }

  /**
   * Register an unmetered-only download in a paused/waiting state WITHOUT
   * starting the transfer. Used by the unmetered-network gate on Android < 14:
   * the state is visible to pause/cancel/getState immediately, and the actual
   * transfer is started later via resume() once a suitable network is available.
   */
  fun prepareWaitingDownload(
    id: String,
    url: String,
    destination: String,
    headers: Map<String, String>,
    startByte: Long = 0,
    totalBytes: Long = -1
  ): DownloadState {
    val state = registerNewDownload(id, url, destination, headers, startByte, totalBytes, isAllowedOverMetered = false)
    // Paused-like state so resume() can start the first transfer
    state.isPaused.set(true)
    return state
  }

  /**
   * Cancel any existing download with the same ID, clean up a stale destination
   * file, then create and register a fresh DownloadState (no thread started).
   */
  private fun registerNewDownload(
    id: String,
    url: String,
    destination: String,
    headers: Map<String, String>,
    startByte: Long,
    totalBytes: Long,
    isAllowedOverMetered: Boolean
  ): DownloadState {
    // Cancel any existing download with the same ID first
    val existingState = activeDownloads[id]
    if (existingState != null) {
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Cancelling existing download before starting new one: $id")
      existingState.isCancelled.set(true)
      existingState.sessionId.incrementAndGet()
      try {
        existingState.inputStream?.close()
        existingState.connection?.disconnect()
      } catch (e: Exception) {
        RNBackgroundDownloaderModuleImpl.logW(TAG, "Error cleaning up existing download: ${e.message}")
      }
      existingState.thread?.interrupt()
      activeDownloads.remove(id)
      // The replacement re-queues itself; the old entry would point at a state
      // that is no longer registered
      dropFromWaitingQueue(id)
    }

    // Download directly to destination file
    val destFile = File(destination)

    // Clean up any existing destination file if starting fresh (startByte == 0)
    if (startByte == 0L && destFile.exists()) {
      if (!destFile.delete()) {
        RNBackgroundDownloaderModuleImpl.logW(TAG, "Failed to delete existing destination file: $destination")
      } else {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Deleted existing destination file: $destination")
      }
    }

    val state = DownloadState(
      id = id,
      url = url,
      destination = destination,
      headers = headers,
      bytesTotal = totalBytes,
      isAllowedOverMetered = isAllowedOverMetered
    )

    // Set initial bytes downloaded (only for explicit resume with startByte > 0)
    if (startByte > 0) {
      state.bytesDownloaded.set(startByte)
      state.hasReportedBegin = true // Don't report begin again for resumed downloads

      // Ensure parent directories exist
      val parentDir = destFile.parentFile
      if (parentDir != null && !parentDir.exists()) {
        if (!parentDir.mkdirs()) {
          RNBackgroundDownloaderModuleImpl.logW(TAG, "Failed to create parent directories: ${parentDir.absolutePath}")
        }
      }
      // We'll append to destination file at the start position
    }

    activeDownloads[id] = state
    return state
  }

  fun pause(id: String): Boolean {
    val state = activeDownloads[id] ?: return false

    // Increment session ID FIRST to invalidate current thread
    val newSessionId = state.sessionId.incrementAndGet()
    state.isPaused.set(true)

    // A download still waiting for a concurrency slot has no thread to stop, and
    // must not start once one frees up - the user paused it
    dropFromWaitingQueue(id)

    // Close input stream to force read to fail immediately
    try {
      state.inputStream?.close()
    } catch (e: Exception) {
      // Expected when closing during active read - SSL layer may report "Unbalanced enter/exit"
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Stream closed during pause: ${e.message}")
    }

    // Disconnect current connection to force read to fail
    try {
      state.connection?.disconnect()
    } catch (e: Exception) {
      // Expected when disconnecting during active download
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Connection disconnected during pause: ${e.message}")
    }

    // Interrupt current thread to speed up pause
    state.thread?.interrupt()
    RNBackgroundDownloaderModuleImpl.logD(TAG, "Pausing download: $id at ${state.bytesDownloaded.get()} bytes (invalidated session, new=$newSessionId)")
    return true
  }

  fun resume(id: String, listener: DownloadListener): Boolean {
    val state = activeDownloads[id] ?: return false

    if (!state.isPaused.get()) {
      RNBackgroundDownloaderModuleImpl.logW(TAG, "Download $id is not paused")
      return false
    }

    state.isPaused.set(false)
    state.listener = listener
    // Session ID was already incremented in pause(); beginOrQueueTransfer reads it
    beginOrQueueTransfer(state)

    RNBackgroundDownloaderModuleImpl.logD(TAG, "Resuming download: $id from ${state.bytesDownloaded.get()} bytes (session ${state.sessionId.get()})")
    return true
  }

  fun cancel(id: String): Boolean {
    val state = activeDownloads[id] ?: return false
    RNBackgroundDownloaderModuleImpl.logD(TAG, "Cancelling download: $id")

    // Increment session ID to invalidate any running threads immediately
    state.sessionId.incrementAndGet()

    // Set cancelled flag
    state.isCancelled.set(true)
    state.isPaused.set(false) // Unblock if paused

    // Nothing will start it now, but leaving it queued would make the next slot
    // release walk over a dead entry
    dropFromWaitingQueue(id)

    // Close input stream to force read to fail immediately
    try {
      state.inputStream?.close()
    } catch (e: Exception) {
      RNBackgroundDownloaderModuleImpl.logW(TAG, "Error closing input stream: ${e.message}")
    }

    // Disconnect the HTTP connection to force the read to fail immediately
    try {
      state.connection?.disconnect()
    } catch (e: Exception) {
      RNBackgroundDownloaderModuleImpl.logW(TAG, "Error disconnecting: ${e.message}")
    }

    // Interrupt the download thread to stop blocking I/O operations
    state.thread?.interrupt()

    // Clean up partially downloaded destination file
    val destFile = File(state.destination)
    if (destFile.exists()) {
      if (!destFile.delete()) {
        RNBackgroundDownloaderModuleImpl.logW(TAG, "Failed to delete partially downloaded file: ${state.destination}")
      } else {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Deleted partially downloaded file: ${state.destination}")
      }
    }

    // Remove from active downloads after setting cancelled flag
    activeDownloads.remove(id)
    RNBackgroundDownloaderModuleImpl.logD(TAG, "Download cancelled and removed: $id")
    return true
  }

  fun getState(id: String): DownloadState? = activeDownloads[id]

  /**
   * Returns a snapshot of all currently tracked download states.
   * Used by getExistingDownloadTasks to surface in-progress resumable downloads
   * (which are not visible to DownloadManager).
   */
  fun getActiveDownloads(): Map<String, DownloadState> = activeDownloads.toMap()

  fun isPaused(id: String): Boolean = activeDownloads[id]?.isPaused?.get() ?: false

  fun getBytesDownloaded(id: String): Long = activeDownloads[id]?.bytesDownloaded?.get() ?: 0

  fun getBytesTotal(id: String): Long = activeDownloads[id]?.bytesTotal ?: -1

  private fun downloadWithResume(state: DownloadState, listener: DownloadListener, expectedSessionId: Long) {
    var result = executeDownload(state, listener, expectedSessionId)

    // A transfer the network cut off continues from the partial file after a short wait,
    // as DownloadManager and iOS do, instead of failing the download
    var retries = 0
    while (result is DownloadResult.Error && result.isNetworkFailure) {
      // A redirect replaces the state
      val current = activeDownloads[state.id] ?: state
      val bytesBefore = current.bytesDownloaded.get()
      if (retries >= networkRetryDelaysMs.size) {
        RNBackgroundDownloaderModuleImpl.logE(TAG, "Download error after $retries retries: ${result.message}")
        listener.onError(result.id, result.message, result.errorCode)
        return
      }
      RNBackgroundDownloaderModuleImpl.logW(TAG, "Network failure for ${state.id} (${result.message}), retry ${retries + 1} at $bytesBefore bytes")
      if (!waitBeforeRetry(current, expectedSessionId, networkRetryDelaysMs[retries])) {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Retry abandoned, download paused or cancelled: ${state.id}")
        return
      }
      // The file holds exactly what was received; continue from there
      current.bytesDownloaded.set(File(current.destination).let { if (it.exists()) it.length() else 0L })
      result = executeDownload(current, listener, expectedSessionId)
      val progressed = (activeDownloads[state.id] ?: current).bytesDownloaded.get() > bytesBefore
      retries = if (progressed) 0 else retries + 1
    }

    // Handle the result by notifying the listener
    when (result) {
      is DownloadResult.Success -> {
        // Already notified in executeDownload
      }
      is DownloadResult.Paused -> {
        // Paused state - no listener callback needed, user can resume later
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Download paused: ${result.id} at ${result.bytesDownloaded} bytes")
      }
      is DownloadResult.Cancelled -> {
        // Cancelled - no callback, cleanup already done
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Download cancelled: ${result.id}")
      }
      is DownloadResult.SessionInvalidated -> {
        // Session invalidated - stale thread, no callback
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Download session invalidated: ${result.id}")
      }
      is DownloadResult.Error -> {
        // Error already reported to listener in executeDownload
      }
    }
  }

  // False if the download was paused, cancelled or restarted meanwhile
  private fun waitBeforeRetry(state: DownloadState, expectedSessionId: Long, delayMs: Long): Boolean {
    val deadline = System.currentTimeMillis() + delayMs
    while (true) {
      if (state.sessionId.get() != expectedSessionId || state.isCancelled.get() || state.isPaused.get()) {
        return false
      }
      val remaining = deadline - System.currentTimeMillis()
      if (remaining <= 0) return true
      try {
        Thread.sleep(minOf(remaining, 200L))
      } catch (e: InterruptedException) {
        return false
      }
    }
  }

  internal fun isNetworkFailure(e: Exception): Boolean =
    e is java.net.SocketException ||
      e is java.net.UnknownHostException ||
      e is java.io.EOFException ||
      // "unexpected end of stream" when the connection drops mid-body
      e is java.net.ProtocolException ||
      // "unexpected end of stream on ..." when it drops before the response headers: a
      // plain IOException caused by an EOFException
      e.cause is java.io.EOFException

  /**
   * Execute the download and return a DownloadResult.
   * This method handles all download logic and returns a type-safe result.
   */
  private fun executeDownload(
    state: DownloadState,
    listener: DownloadListener,
    expectedSessionId: Long,
    redirectsLeft: Int = DownloadConstants.MAX_SCHEME_REDIRECTS
  ): DownloadResult {
    var connection: HttpURLConnection? = null
    var inputStream: InputStream? = null
    var outputStream: FileOutputStream? = null

    try {
      // Check if session is still valid
      if (state.sessionId.get() != expectedSessionId) {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Session invalidated at start for ${state.id}, exiting")
        return DownloadResult.SessionInvalidated(state.id)
      }
      if (state.isCancelled.get()) {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Already cancelled at start for ${state.id}")
        return DownloadResult.Cancelled(state.id)
      }

      val url = URL(state.url)
      // When the download is bound to a specific network (unmetered-network gate),
      // open the connection on that network so bytes can't leak onto the metered
      // default network. Otherwise use the default network.
      connection = (state.network?.openConnection(url) ?: url.openConnection()) as HttpURLConnection
      // Store connection reference so it can be disconnected on cancel
      state.connection = connection
      connection.connectTimeout = DownloadConstants.CONNECT_TIMEOUT_MS
      connection.readTimeout = readTimeoutMs
      connection.requestMethod = "GET"

      // Check again after connection setup
      if (state.sessionId.get() != expectedSessionId) {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Session invalidated after connection setup for ${state.id}")
        connection.disconnect()
        return DownloadResult.SessionInvalidated(state.id)
      }
      if (state.isCancelled.get()) {
        connection.disconnect()
        return DownloadResult.Cancelled(state.id)
      }

      // Add custom headers
      for ((key, value) in state.headers) {
        connection.setRequestProperty(key, value)
      }

      // Add Range header for resuming
      val startByte = state.bytesDownloaded.get()
      if (startByte > 0) {
        connection.setRequestProperty("Range", "bytes=$startByte-")
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Resuming from byte: $startByte")
      }

      val responseCode = connection.responseCode

      // Handle response
      when (responseCode) {
        HttpURLConnection.HTTP_OK -> {
          // Full content - server doesn't support Range or this is a fresh download
          state.bytesTotal = connection.contentLengthLong

          // If we were trying to resume but server sent full content, reset
          if (startByte > 0) {
            RNBackgroundDownloaderModuleImpl.logW(TAG, "Server doesn't support Range headers, starting from beginning")
            state.bytesDownloaded.set(0)
          }

          // Collect headers
          val responseHeaders = HeaderUtils.extractResponseHeaders(connection)

          if (!state.hasReportedBegin) {
            state.hasReportedBegin = true
            listener.onBegin(state.id, state.bytesTotal, responseHeaders)
          }
        }
        HttpURLConnection.HTTP_PARTIAL -> {
          // Partial content - resuming supported
          val contentRange = connection.getHeaderField("Content-Range")
          if (contentRange != null) {
            // Format: bytes start-end/total
            val total = contentRange.substringAfter("/").toLongOrNull()
            if (total != null) {
              state.bytesTotal = total
            }
          }

          if (state.bytesTotal <= 0) {
            state.bytesTotal = startByte + connection.contentLengthLong
          }

          // Only call onBegin if this is a fresh start (not resume)
          if (!state.hasReportedBegin) {
            val responseHeaders = HeaderUtils.extractResponseHeaders(connection)
            state.hasReportedBegin = true
            listener.onBegin(state.id, state.bytesTotal, responseHeaders)
          }

          RNBackgroundDownloaderModuleImpl.logD(TAG, "Server supports Range, continuing from $startByte")
        }
        HttpURLConnection.HTTP_MOVED_PERM,
        HttpURLConnection.HTTP_MOVED_TEMP,
        HttpURLConnection.HTTP_SEE_OTHER,
        307, 308 -> {
          // HttpURLConnection follows same-scheme redirects itself, so this only
          // sees ones that switch between http and https - which the platform
          // refuses on purpose. Follow only http -> https upgrades, a bounded
          // number of times, and drop credentials when the host changes.
          val location = connection.getHeaderField("Location")
          val newUrl = location?.let { runCatching { URL(URL(state.url), it) }.getOrNull() }
          val currentUrl = URL(state.url)
          if (newUrl == null || redirectsLeft <= 0 ||
            !currentUrl.protocol.equals("http", ignoreCase = true) ||
            !newUrl.protocol.equals("https", ignoreCase = true)
          ) {
            val error = DownloadResult.httpError(state.id, responseCode, "Refusing to follow redirect to $location")
            listener.onError(state.id, error.message, error.errorCode)
            return error
          }
          connection.disconnect()
          val headers = if (newUrl.host.equals(currentUrl.host, ignoreCase = true)) {
            state.headers
          } else {
            HeaderUtils.withoutCredentials(state.headers)
          }
          // Create new state with updated URL
          // Note: We preserve bytesDownloaded since the redirect should point to the same resource.
          // If the new server doesn't support Range headers, the HTTP_OK case above will reset it.
          val newState = state.copyWithUrl(newUrl.toString(), headers)
          activeDownloads[state.id] = newState
          return executeDownload(newState, listener, expectedSessionId, redirectsLeft - 1)
        }
        416 -> {
          // Range Not Satisfiable - file might be complete or server doesn't support ranges
          RNBackgroundDownloaderModuleImpl.logW(TAG, "Range not satisfiable for ${state.id}, checking if complete")

          // The download might already be complete
          val destFile = File(state.destination)
          if (destFile.exists() && state.bytesTotal > 0 && destFile.length() >= state.bytesTotal) {
            // File is complete
            activeDownloads.remove(state.id)
            listener.onComplete(state.id, state.destination, state.bytesTotal, state.bytesTotal)
            return DownloadResult.Success(state.id, state.destination, state.bytesTotal, state.bytesTotal)
          }

          val error = DownloadResult.httpError(state.id, responseCode, "Range not satisfiable")
          listener.onError(state.id, error.message, error.errorCode)
          return error
        }
        else -> {
          val error = DownloadResult.httpError(state.id, responseCode)
          listener.onError(state.id, error.message, error.errorCode)
          return error
        }
      }

      inputStream = connection.inputStream
      // Store input stream reference so it can be closed on cancel/pause
      state.inputStream = inputStream

      // Check immediately after getting input stream
      if (state.sessionId.get() != expectedSessionId) {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Session invalidated after getting input stream for ${state.id}")
        return DownloadResult.SessionInvalidated(state.id)
      }
      if (state.isCancelled.get()) {
        return DownloadResult.Cancelled(state.id)
      }

      val destFile = File(state.destination)

      // Create parent directories if needed
      val parentDir = destFile.parentFile
      if (parentDir != null && !parentDir.exists()) {
        if (!parentDir.mkdirs()) {
          RNBackgroundDownloaderModuleImpl.logW(TAG, "Failed to create parent directories: ${parentDir.absolutePath}")
        }
      }

      // Open in append mode if resuming
      val shouldAppend = startByte > 0 && responseCode == HttpURLConnection.HTTP_PARTIAL
      outputStream = FileOutputStream(destFile, shouldAppend)

      val buffer = ByteArray(DownloadConstants.BUFFER_SIZE)
      var bytesRead: Int

      downloadLoop@ while (true) {
        // Check all termination conditions at the start of each iteration
        if (state.sessionId.get() != expectedSessionId) {
          RNBackgroundDownloaderModuleImpl.logD(TAG, "Session invalidated (loop start): ${state.id}")
          return DownloadResult.SessionInvalidated(state.id)
        }
        if (state.isCancelled.get()) {
          RNBackgroundDownloaderModuleImpl.logD(TAG, "Download cancelled (loop start): ${state.id}")
          return DownloadResult.Cancelled(state.id)
        }
        if (state.isPaused.get()) {
          RNBackgroundDownloaderModuleImpl.logD(TAG, "Download paused: ${state.id}")
          outputStream.flush()
          return DownloadResult.Paused(state.id, state.bytesDownloaded.get(), state.bytesTotal)
        }

        // Read data
        bytesRead = inputStream.read(buffer)
        if (bytesRead == -1) break

        // Check termination conditions again after read (read may block for a while)
        if (state.sessionId.get() != expectedSessionId) {
          RNBackgroundDownloaderModuleImpl.logD(TAG, "Session invalidated (after read): ${state.id}")
          return DownloadResult.SessionInvalidated(state.id)
        }
        if (state.isCancelled.get()) {
          RNBackgroundDownloaderModuleImpl.logD(TAG, "Download cancelled (after read): ${state.id}")
          return DownloadResult.Cancelled(state.id)
        }

        outputStream.write(buffer, 0, bytesRead)
        val newTotal = state.bytesDownloaded.addAndGet(bytesRead.toLong())

        // Only report progress if session is still valid
        if (state.sessionId.get() == expectedSessionId && !state.isCancelled.get()) {
          listener.onProgress(state.id, newTotal, state.bytesTotal)
        }
      }

      // Check if we exited due to cancellation/stale session
      if (state.sessionId.get() != expectedSessionId) {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Session invalidated after loop: ${state.id}")
        return DownloadResult.SessionInvalidated(state.id)
      }
      if (state.isCancelled.get()) {
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Cancelled after loop: ${state.id}")
        return DownloadResult.Cancelled(state.id)
      }

      outputStream.flush()

      // Download complete - file is already at destination
      val bytesDownloaded = state.bytesDownloaded.get()
      val bytesTotal = state.bytesTotal

      // The connection closed before the whole body arrived (some servers and proxies end
      // it without an error): not done, the rest has to be fetched
      if (bytesTotal > 0 && bytesDownloaded < bytesTotal) {
        return DownloadResult.Error(
          state.id,
          "Connection closed at $bytesDownloaded of $bytesTotal bytes",
          isNetworkFailure = true
        )
      }

      activeDownloads.remove(state.id)
      listener.onComplete(state.id, state.destination, bytesDownloaded, bytesTotal)
      return DownloadResult.Success(state.id, state.destination, bytesDownloaded, bytesTotal)

    } catch (e: InterruptedException) {
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Download interrupted: ${state.id}")
      // Determine result based on state
      return when {
        state.sessionId.get() != expectedSessionId -> DownloadResult.SessionInvalidated(state.id)
        state.isCancelled.get() -> DownloadResult.Cancelled(state.id)
        state.isPaused.get() -> DownloadResult.Paused(state.id, state.bytesDownloaded.get(), state.bytesTotal)
        else -> DownloadResult.SessionInvalidated(state.id) // Treat unexpected interrupt as session invalidation
      }
    } catch (e: java.io.InterruptedIOException) {
      RNBackgroundDownloaderModuleImpl.logD(TAG, "Download I/O interrupted: ${state.id}")
      // Determine result based on state
      return when {
        state.sessionId.get() != expectedSessionId -> DownloadResult.SessionInvalidated(state.id)
        state.isCancelled.get() -> DownloadResult.Cancelled(state.id)
        state.isPaused.get() -> DownloadResult.Paused(state.id, state.bytesDownloaded.get(), state.bytesTotal)
        else -> {
          // Not a pause or cancel, so a read or connect timeout (SocketTimeoutException is an
          // InterruptedIOException). downloadWithResume retries it, then reports it
          val errorCode = if (e is java.net.SocketTimeoutException) DownloadConstants.ERR_TIMED_OUT else -1
          DownloadResult.fromException(state.id, e, errorCode).copy(isNetworkFailure = true)
        }
      }
    } catch (e: Exception) {
      // Determine result based on state - expected exceptions vs real errors
      return when {
        state.sessionId.get() != expectedSessionId -> {
          RNBackgroundDownloaderModuleImpl.logD(TAG, "Download stopped (session invalidated): ${state.id} - ${e.message}")
          DownloadResult.SessionInvalidated(state.id)
        }
        state.isCancelled.get() -> {
          RNBackgroundDownloaderModuleImpl.logD(TAG, "Download stopped (cancelled): ${state.id} - ${e.message}")
          DownloadResult.Cancelled(state.id)
        }
        state.isPaused.get() -> {
          RNBackgroundDownloaderModuleImpl.logD(TAG, "Download stopped (paused): ${state.id} - ${e.message}")
          DownloadResult.Paused(state.id, state.bytesDownloaded.get(), state.bytesTotal)
        }
        isNetworkFailure(e) -> {
          // downloadWithResume retries it, then reports it
          DownloadResult.fromException(state.id, e).copy(isNetworkFailure = true)
        }
        else -> {
          // Unexpected error - log with stack trace and report to listener
          RNBackgroundDownloaderModuleImpl.logE(TAG, "Download error: ${e.message}")
          val error = DownloadResult.fromException(state.id, e)
          listener.onError(state.id, error.message, error.errorCode)
          error
        }
      }
    } finally {
      try {
        inputStream?.close()
        outputStream?.close()
        connection?.disconnect()
      } catch (e: Exception) {
        RNBackgroundDownloaderModuleImpl.logW(TAG, "Error closing streams: ${e.message}")
      }
    }
  }

  private fun DownloadState.copyWithUrl(url: String, headers: Map<String, String>): DownloadState {
    return DownloadState(
      id = this.id,
      url = url,
      destination = this.destination,
      headers = headers,
      isPaused = this.isPaused,
      isCancelled = this.isCancelled,
      bytesDownloaded = this.bytesDownloaded,
      bytesTotal = this.bytesTotal,
      thread = this.thread,
      connection = this.connection,
      inputStream = this.inputStream,
      hasReportedBegin = this.hasReportedBegin,
      sessionId = this.sessionId,
      isAllowedOverMetered = this.isAllowedOverMetered,
      network = this.network
    )
  }
}
