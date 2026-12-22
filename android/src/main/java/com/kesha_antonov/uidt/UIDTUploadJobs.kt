package com.kesha_antonov.uidt

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.os.SystemClock
import androidx.annotation.RequiresApi
import com.kesha_antonov.RNBackgroundDownloaderModuleImpl
import com.kesha_antonov.UIDTUploadJobService
import com.kesha_antonov.utils.NetworkRequestUtils

/**
 * The user-initiated data transfer jobs that keep uploads alive in the background
 * on Android 14+. Timing lives in [UploadJobController]; this object talks to the
 * JobScheduler.
 *
 * An upload that can't get a job (scheduled from the background, job quota, the
 * host app removed RUN_USER_INITIATED_JOBS) still runs. It is covered while another
 * upload's job runs, takes that job over when it would end, and with no job left
 * stops once the app leaves the foreground, just as before.
 */
@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
internal object UIDTUploadJobs {

    /** How long a finished upload's job waits for `completeHandler`, as iOS does. */
    const val DEFAULT_HOLD_MS = 25_000L

    const val KEY_UPLOAD_ID = "upload_id"

    const val TAG = "UIDTUploadJobs"

    private const val PROGRESS_REPORT_INTERVAL_MS = 1_000L

    /**
     * A started job, and what reporting progress against it takes. [id] is the upload
     * it was scheduled for; [covering] the one it covers now, after a hand-over.
     */
    class RunningJob(
        val id: String,
        val service: JobService,
        val params: JobParameters,
        val notificationId: Int,
    ) {
        @Volatile var covering = id
        @Volatile var lastReportAt = 0L
        /** Set under the job's own lock: nothing is reported against a job that is over. */
        var over = false
    }

    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }

    /** For the pending job of an upload whose hold times out. */
    @Volatile private var appContext: Context? = null

    internal val controller = UploadJobController<RunningJob>(
        finishJob = { job ->
            RNBackgroundDownloaderModuleImpl.logD(TAG, "Upload job for ${job.covering} finished")
            synchronized(job) {
                job.over = true
                job.service.jobFinished(job.params, false)
            }
            UIDTNotificationIds.release(notificationKey(job.params.jobId))
        },
        schedule = { delayMs, task ->
            val runnable = Runnable { task() }
            mainHandler.postDelayed(runnable, delayMs)
            ({ mainHandler.removeCallbacks(runnable) })
        },
        handOver = { job, id, bytesTotal ->
            RNBackgroundDownloaderModuleImpl.logD(TAG, "Upload job for ${job.covering} now covers $id, which has no job of its own")
            job.covering = id
            updateEstimatedBytes(job, id, bytesTotal)
        },
        cancelPending = { id -> appContext?.let { cancelPending(it, id) } },
    )

    private fun updateEstimatedBytes(job: RunningJob, id: String, bytesTotal: Long) {
        job.lastReportAt = 0L
        try {
            job.service.updateEstimatedNetworkBytes(job.params, 0, bytesTotal.coerceAtLeast(0))
        } catch (e: Exception) {
            RNBackgroundDownloaderModuleImpl.logW(TAG, "Could not update the estimated bytes for $id: ${e.message}")
        }
    }

    private fun jobScheduler(context: Context): JobScheduler =
        context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler

    private fun pendingJobs(jobScheduler: JobScheduler): List<JobInfo>? =
        try {
            jobScheduler.allPendingJobs
        } catch (e: Exception) {
            RNBackgroundDownloaderModuleImpl.logW(TAG, "Could not read pending JobScheduler jobs: ${e.message}")
            null
        }

    /** The upload a scheduled job belongs to, or null if it isn't an upload job. */
    fun uploadIdOf(job: JobInfo): String? {
        if (job.service.className != UIDTUploadJobService::class.java.name) return null
        return job.extras.getString(KEY_UPLOAD_ID)
    }

    /** The key the job-ID allocator knows an upload by, apart from a download with the same ID. */
    private fun reservationKey(id: String) = "upload:$id"

    /**
     * The key the notification-ID allocator knows an upload job by. It is the job's,
     * not the upload's: a job handed over to another upload keeps its notification
     * while the upload it was scheduled for may start again with a new job.
     */
    fun notificationKey(jobId: Int) = "upload-job:$jobId"

    /**
     * The scheduled jobs of an upload that have not started. A started one is ended
     * through the controller, and may be covering another upload by now.
     */
    private fun notStartedJobs(pending: List<JobInfo>?, id: String): List<JobInfo> {
        val started = controller.startedJobs().mapTo(mutableSetOf()) { it.params.jobId }
        return pending.orEmpty().filter { uploadIdOf(it) == id && it.id !in started }
    }

    /**
     * Schedule the job that covers an upload which is about to start.
     *
     * @return whether the upload got a job.
     */
    fun start(context: Context, id: String, bytesTotal: Long, holdMs: Long = DEFAULT_HOLD_MS): Boolean {
        appContext = context.applicationContext
        val jobScheduler = jobScheduler(context)
        val pending = pendingJobs(jobScheduler)
        // A restarted upload keeps the job of its previous run: from the background
        // it could not get another one
        val keepsJob = controller.track(id, holdMs, bytesTotal)
        controller.jobOf(id)?.let { job ->
            updateEstimatedBytes(job, id, bytesTotal)
            return true
        }
        val stale = notStartedJobs(pending, id)
        if (keepsJob && stale.isNotEmpty()) return true
        stale.forEach { jobScheduler.cancel(it.id) }
        val live = pending?.filter { it !in stale }

        // Leave the rest of the app room in its job quota, as downloads do
        if (!UIDTJobManager.hasFreeJobSlot(live)) {
            runUncovered(id, holdMs, bytesTotal)
            return false
        }

        val key = reservationKey(id)
        val jobId = UIDTJobIds.reserveJobId(key, live)
        if (jobId == null) {
            RNBackgroundDownloaderModuleImpl.logW(TAG, "No free job ID for upload $id")
            runUncovered(id, holdMs, bytesTotal)
            return false
        }

        val jobInfo = JobInfo.Builder(jobId, ComponentName(context, UIDTUploadJobService::class.java))
            .setUserInitiated(true)
            // Any network: the job doesn't decide where the upload goes, it only has
            // to be running while it does
            .setRequiredNetwork(NetworkRequestUtils.internetRequest(requireUnmetered = false))
            .setEstimatedNetworkBytes(0, bytesTotal.coerceAtLeast(0))
            .setExtras(PersistableBundle().apply { putString(KEY_UPLOAD_ID, id) })
            .build()

        // schedule() throws on a full job quota (IllegalStateException) and when the
        // app can't run user-initiated jobs (SecurityException); it refuses with
        // RESULT_FAILURE when the app isn't visible
        val scheduled = try {
            jobScheduler.schedule(jobInfo) == JobScheduler.RESULT_SUCCESS
        } catch (e: RuntimeException) {
            RNBackgroundDownloaderModuleImpl.logW(TAG, "JobScheduler rejected the upload job for $id: ${e.message}")
            false
        } finally {
            UIDTJobIds.endReservation(key)
        }

        if (!scheduled) {
            runUncovered(id, holdMs, bytesTotal)
            return false
        }
        RNBackgroundDownloaderModuleImpl.logD(TAG, "Scheduled upload job for $id (jobId=$jobId)")
        return true
    }

    private fun runUncovered(id: String, holdMs: Long, bytesTotal: Long) {
        controller.runUncovered(id, holdMs, bytesTotal)
        RNBackgroundDownloaderModuleImpl.logW(TAG, "Upload $id runs without a job of its own: the next upload job that would end covers it")
    }

    /** Tell the system how far the transfer got, at most once a second. */
    fun reportProgress(context: Context, id: String, bytesUploaded: Long, bytesTotal: Long) {
        val job = controller.jobOf(id) ?: return
        val now = SystemClock.elapsedRealtime()
        if (now - job.lastReportAt < PROGRESS_REPORT_INTERVAL_MS) return
        job.lastReportAt = now
        // Not against a job that pause or stop ended meanwhile on another thread: its
        // notification is gone, and posting it again would leave it there for good
        synchronized(job) {
            if (job.over || job.covering != id) return
            try {
                job.service.updateTransferredNetworkBytes(job.params, 0, bytesUploaded)
            } catch (e: Exception) {
                RNBackgroundDownloaderModuleImpl.logW(TAG, "Could not report upload progress for $id: ${e.message}")
            }
            UIDTNotificationManager.updateUploadNotification(context, job.notificationId, bytesUploaded, bytesTotal)
        }
    }

    fun onTransferEnded(context: Context, id: String) {
        if (controller.onTransferEnded(id) == UploadJobController.EndResult.CANCEL_PENDING) {
            cancelPending(context, id)
        }
    }

    fun onTransferCancelled(context: Context, id: String) {
        if (controller.cancelTransfer(id)) {
            cancelPending(context, id)
        }
    }

    fun release(id: String) = controller.release(id)

    fun releaseAll(context: Context) {
        controller.releaseAll().forEach { cancelPending(context, it) }
    }

    private fun cancelPending(context: Context, id: String) {
        val jobScheduler = jobScheduler(context)
        notStartedJobs(pendingJobs(jobScheduler), id).forEach { jobScheduler.cancel(it.id) }
    }
}
