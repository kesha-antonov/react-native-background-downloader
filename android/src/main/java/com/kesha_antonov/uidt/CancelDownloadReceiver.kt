package com.kesha_antonov.uidt

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.annotation.RequiresApi
import com.kesha_antonov.RNBackgroundDownloaderModuleImpl
import com.kesha_antonov.utils.StorageManager
import java.io.File

/**
 * Receives the cancel action fired from the download progress notification.
 * The action carries the download's [EXTRA_CONFIG_ID] as a string extra; on
 * receive we stop the download and dispatch a downloadFailed event so JS can
 * clean up.
 *
 * Cancelling from the shade must leave exactly the same state behind as
 * `task.stop()` from JS, so the work is delegated to the module's stopTask
 * (progress tracking, resumable + DownloadManager cancellation, persisted
 * maps and paused records). Only when the module is not up - a cold start
 * triggered by this very broadcast - do we fall back to [cancelWithoutModule].
 */
@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
open class CancelDownloadReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_CANCEL_DOWNLOAD && intent.action != LEGACY_ACTION_CANCEL_DOWNLOAD) return
        val configId = intent.getStringExtra(EXTRA_CONFIG_ID) ?: return

        RNBackgroundDownloaderModuleImpl.logD(
            UIDTConstants.TAG,
            "CancelDownloadReceiver: cancelling $configId",
        )

        // Snapshot liveness first: stopTask tears the job down, so afterwards we
        // can no longer tell an active download from an already-finished one.
        // A job the system stopped (e.g. waiting for Wi-Fi) is no longer active but still
        // scheduled, and its notification with this action stays up - that counts too.
        val wasActive = UIDTJobRegistry.isActiveJob(configId) || UIDTJobManager.isScheduledJob(context, configId)

        if (!RNBackgroundDownloaderModuleImpl.stopTaskFromNative(configId)) {
            RNBackgroundDownloaderModuleImpl.logD(
                UIDTConstants.TAG,
                "CancelDownloadReceiver: module not initialized, cancelling job directly",
            )
            cancelWithoutModule(context, configId, wasActive)
        }

        // Only notify JS when a live job was actually cancelled. If the download
        // already finished there is nothing to clean up, and dispatching here
        // would emit a spurious downloadFailed for an already-completed task.
        if (wasActive) {
            // Notify JS so the in-memory task map can be cleaned and the
            // .error() handler runs (lib uses CANCELLED errorCode = -1).
            UIDTJobRegistry.downloadListener?.onError(
                configId,
                RNBackgroundDownloaderModuleImpl.CANCELLED_BY_USER_MESSAGE,
                RNBackgroundDownloaderModuleImpl.CANCELLED_BY_USER_ERROR_CODE
            )
        }
    }

    /**
     * Cancel a download while no module can stop it. Cancelling the job alone
     * isn't enough: the force-stop recovery snapshot (or a pause record) would
     * bring the download back as paused on the next launch, and no JS hears
     * this cancel. So the download is left as stopTask leaves it - no job,
     * notification, snapshot, pause record or partial file - and the cancel is
     * kept with its metadata, for getExistingDownloadTasks to report with
     * `cancelledByUser` until JS stops the task. A tap on a download the library no longer knows keeps
     * nothing, and one that finished without the app stays finished.
     */
    private fun cancelWithoutModule(context: Context, configId: String, wasActive: Boolean) {
        val storage = StorageManager(context, RNBackgroundDownloaderModuleImpl.NAME)
        val snapshot = storage.loadActiveDownloads()[configId]
        val paused = storage.loadPausedDownloads()[configId]
        // Read before the job goes: a job that isn't running names its file only
        // in its extras
        val scheduled = UIDTJobManager.getScheduledJobs(context).firstOrNull { it.id == configId }

        UIDTJobManager.cancelJob(context, configId)

        if (!wasActive && paused == null) {
            // Without a job only the snapshot knows the download. A snapshot as big
            // as its download is a transfer that finished without the app, which the
            // next launch reports as done
            if (snapshot == null) return
            if (snapshot.bytesTotal > 0 && File(snapshot.destination).length() >= snapshot.bytesTotal) return
        }

        // A job the system stopped keeps its detached notification, which
        // cancelJob only removes for a running job
        UIDTNotificationManager.cancelNotification(context, configId)
        storage.removeActiveDownload(configId)
        storage.removePausedDownload(configId)
        for (destination in setOfNotNull(snapshot?.destination, paused?.destination, scheduled?.destination)) {
            val file = File(destination)
            if (file.isFile) file.delete()
        }
        // The metadata lets the app tell which of its downloads this was
        storage.addCancelledDownload(
            configId,
            snapshot?.metadata ?: paused?.metadata ?: scheduled?.metadata ?: "{}"
        )
    }

    companion object {
        const val ACTION_CANCEL_DOWNLOAD = "com.kesha_antonov.uidt.ACTION_CANCEL_DOWNLOAD"
        // The action of notifications posted before v5.0.0
        const val LEGACY_ACTION_CANCEL_DOWNLOAD = "com.eko.uidt.ACTION_CANCEL_DOWNLOAD"
        const val EXTRA_CONFIG_ID = "config_id"
    }
}
