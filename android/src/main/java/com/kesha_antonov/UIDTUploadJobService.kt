package com.kesha_antonov

import android.app.job.JobParameters
import android.app.job.JobService
import android.os.Build
import androidx.annotation.RequiresApi
import com.kesha_antonov.uidt.UIDTNotificationIds
import com.kesha_antonov.uidt.UIDTNotificationManager
import com.kesha_antonov.uidt.UIDTUploadJobs

/**
 * The user-initiated data transfer job of an upload (Android 14+).
 *
 * The transfer itself runs in [Uploader]; while this job runs, the system leaves the
 * app's network alone after it leaves the foreground. See [UIDTUploadJobs].
 */
@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
class UIDTUploadJobService : JobService() {

    override fun onStartJob(params: JobParameters): Boolean {
        val id = params.extras.getString(UIDTUploadJobs.KEY_UPLOAD_ID) ?: return false
        val notificationKey = UIDTUploadJobs.notificationKey(params.jobId)
        val notificationId = UIDTNotificationIds.progressIdFor(notificationKey)
        val job = UIDTUploadJobs.RunningJob(id, this, params, notificationId)
        // A job restarted in a new process, or one whose upload was stopped before
        // it started, has nothing to cover
        if (!UIDTUploadJobs.controller.onJobStarted(id, job)) {
            RNBackgroundDownloaderModuleImpl.logD(UIDTUploadJobs.TAG, "Upload job for $id has nothing to cover")
            UIDTNotificationIds.release(notificationKey)
            return false
        }
        UIDTNotificationManager.createNotificationChannels(this)
        setNotification(
            params,
            notificationId,
            UIDTNotificationManager.createUploadNotification(this),
            JOB_END_NOTIFICATION_POLICY_REMOVE
        )
        RNBackgroundDownloaderModuleImpl.logD(UIDTUploadJobs.TAG, "Upload job started for $id")
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        val id = params.extras.getString(UIDTUploadJobs.KEY_UPLOAD_ID) ?: return false
        RNBackgroundDownloaderModuleImpl.logW(UIDTUploadJobs.TAG, "Upload job for $id stopped by the system (reason ${params.stopReason})")
        // A job the user stopped stays stopped
        val byUser = params.stopReason == JobParameters.STOP_REASON_USER
        val transferring = UIDTUploadJobs.controller.onJobStopped(requeue = !byUser) { job ->
            (job.params.jobId == params.jobId).also { isIt ->
                if (isIt) synchronized(job) { job.over = true }
            }
        }
        UIDTNotificationIds.release(UIDTUploadJobs.notificationKey(params.jobId))
        // The upload goes on in the process, uncovered. The app could not schedule a
        // new job from the background, but the system can start this one again, e.g.
        // when the network is back: it then covers the upload, or its retry
        return transferring && !byUser
    }
}
