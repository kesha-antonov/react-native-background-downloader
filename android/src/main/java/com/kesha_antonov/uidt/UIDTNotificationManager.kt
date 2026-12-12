package com.kesha_antonov.uidt

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobService
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import androidx.core.content.FileProvider
import com.kesha_antonov.RNBackgroundDownloaderModuleImpl
import com.kesha_antonov.UIDTDownloadJobService
import com.kesha_antonov.utils.NotificationUtils.applyOpenAppIntent
import com.kesha_antonov.utils.ProgressUtils
import java.io.File
import java.net.URLConnection

/**
 * Manages all notification-related operations for UIDT downloads.
 * Handles creation, updating, and removal of download notifications.
 */
@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
object UIDTNotificationManager {

    private val config: NotificationConfig
        get() = UIDTJobRegistry.notificationConfig

    /**
     * The notification ID for a download. Stable for as long as the download is
     * live, and never shared with another live download - see [UIDTNotificationIds].
     */
    fun getNotificationIdForConfig(configId: String): Int =
        UIDTNotificationIds.progressIdFor(configId)

    /**
     * Notification ID for the one-shot "download complete" notification.
     * Lives in a disjoint range from [getNotificationIdForConfig] so it can
     * never collide with another download's in-progress notification.
     */
    fun getFinishedNotificationIdForConfig(configId: String): Int =
        UIDTNotificationIds.finishedIdFor(configId)

    /**
     * Create notification channels for UIDT jobs.
     * Must be called before showing any notifications (typically in service onCreate).
     */
    fun createNotificationChannels(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

            // Create channel for visible notifications (IMPORTANCE_LOW)
            val visibleChannel = NotificationChannel(
                UIDTConstants.NOTIFICATION_CHANNEL_ID,
                "Background Downloads",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Shows progress for background downloads"
                setShowBadge(false)
            }
            notificationManager.createNotificationChannel(visibleChannel)

            // Create channel for silent/hidden notifications (IMPORTANCE_MIN)
            val silentChannel = NotificationChannel(
                UIDTConstants.NOTIFICATION_CHANNEL_SILENT_ID,
                "Background Downloads (Silent)",
                NotificationManager.IMPORTANCE_MIN
            ).apply {
                description = "Silent notifications for background downloads"
                setShowBadge(false)
            }
            notificationManager.createNotificationChannel(silentChannel)

            // Create ultra-silent channel for summaryOnly mode (IMPORTANCE_MIN, no alert)
            val ultraSilentChannel = NotificationChannel(
                UIDTConstants.NOTIFICATION_CHANNEL_ULTRA_SILENT_ID,
                "Background Downloads (Grouped)",
                NotificationManager.IMPORTANCE_MIN
            ).apply {
                description = "Ultra-silent notifications for grouped background downloads"
                setShowBadge(false)
                enableLights(false)
                enableVibration(false)
                setSound(null, null)
            }
            notificationManager.createNotificationChannel(ultraSilentChannel)

            // Channel for the one-shot "download complete" notification
            // (IMPORTANCE_DEFAULT so it actually alerts, unlike the progress channel)
            val finishedChannel = NotificationChannel(
                UIDTConstants.NOTIFICATION_CHANNEL_FINISHED_ID,
                "Download Complete",
                NotificationManager.IMPORTANCE_DEFAULT
            ).apply {
                description = "Notifies when a background download has finished"
            }
            notificationManager.createNotificationChannel(finishedChannel)
        }
    }

    /**
     * Build a PendingIntent that fires the in-notification "Cancel" action.
     * The receiver lives in [CancelDownloadReceiver] and calls
     * [UIDTJobManager.cancelJob] when triggered.
     */
    /**
     * Add the "Cancel" action to [builder] when the app opted into it via
     * `showCancelAction`. The label goes through the notification texts so it
     * stays localizable like every other string this library renders.
     */
    private fun applyCancelAction(builder: NotificationCompat.Builder, context: Context, configId: String) {
        if (!config.showCancelAction) return

        builder.addAction(
            android.R.drawable.ic_menu_close_clear_cancel,
            config.getText("downloadCancel"),
            buildCancelPendingIntent(context, configId),
        )
    }

    private fun buildCancelPendingIntent(context: Context, configId: String): PendingIntent {
        val intent = Intent(context, CancelDownloadReceiver::class.java).apply {
            action = CancelDownloadReceiver.ACTION_CANCEL_DOWNLOAD
            setPackage(context.packageName)
            putExtra(CancelDownloadReceiver.EXTRA_CONFIG_ID, configId)
        }
        // Use stable notification id as request code so subsequent updates
        // reuse the same PendingIntent slot.
        val requestCode = getNotificationIdForConfig(configId)
        return PendingIntent.getBroadcast(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    /**
     * Create the initial notification for a download.
     */
    fun createDownloadNotification(
        context: Context,
        configId: String,
        groupId: String = "",
        groupName: String = "",
        customTitle: String = ""
    ): Notification {
        val isSummaryOnlyMode = config.mode == NotificationGroupingMode.SUMMARY_ONLY

        // Determine channel based on mode and settings
        val channelId = when {
            !config.showNotificationsEnabled -> UIDTConstants.NOTIFICATION_CHANNEL_SILENT_ID
            isSummaryOnlyMode && config.groupingEnabled && groupId.isNotEmpty() -> UIDTConstants.NOTIFICATION_CHANNEL_ULTRA_SILENT_ID
            else -> UIDTConstants.NOTIFICATION_CHANNEL_ID
        }

        // When notifications are disabled, create minimal silent notification
        // (UIDT jobs require a notification, but we can minimize its visibility)
        if (!config.showNotificationsEnabled) {
            return NotificationCompat.Builder(context, channelId)
                .setContentTitle("")
                .setContentText("")
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setPriority(NotificationCompat.PRIORITY_MIN)
                .setOngoing(true)
                .setSilent(true)
                .build()
        }

        // In summaryOnly mode with grouping, create minimal individual notifications
        if (isSummaryOnlyMode && config.groupingEnabled && groupId.isNotEmpty()) {
            val groupKey = "${UIDTConstants.NOTIFICATION_GROUP_KEY}_$groupId"
            return NotificationCompat.Builder(context, channelId)
                .setContentTitle("")
                .setContentText("")
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setPriority(NotificationCompat.PRIORITY_MIN)
                .setOngoing(true)
                .setSilent(true)
                .setGroup(groupKey)
                .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_SUMMARY)
                .build()
        }

        val title = when {
            customTitle.isNotEmpty() -> customTitle
            config.groupingEnabled && groupName.isNotEmpty() -> groupName
            else -> config.getText("downloadTitle")
        }
        val startingText = config.getText("downloadStarting")

        val builder = NotificationCompat.Builder(context, channelId)
            .setContentTitle(title)
            .setContentText(startingText)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setProgress(0, 0, true)

        applyCancelAction(builder, context, configId)
        applyOpenAppIntent(builder, context)

        // Apply grouping when enabled and groupId is provided
        if (config.groupingEnabled && groupId.isNotEmpty()) {
            val groupKey = "${UIDTConstants.NOTIFICATION_GROUP_KEY}_$groupId"
            builder.setGroup(groupKey)
        }

        return builder.build()
    }

    /**
     * Update notification with download progress.
     */
    fun updateProgressNotification(
        context: Context,
        configId: String,
        jobState: JobState,
        bytesDownloaded: Long,
        bytesTotal: Long
    ) {
        if (!config.showNotificationsEnabled) return

        val isSummaryOnlyMode = config.mode == NotificationGroupingMode.SUMMARY_ONLY

        // In summaryOnly mode, skip updating individual notifications - only update summary
        if (isSummaryOnlyMode && config.groupingEnabled && jobState.groupId.isNotEmpty()) {
            // Update group progress tracking
            UIDTJobRegistry.updateGroupProgress(jobState.groupId, "", bytesDownloaded, bytesTotal)
            // Update the summary notification with aggregate progress
            updateSummaryNotificationWithProgress(context, jobState.groupId, jobState.groupName)
            return
        }

        val progress = ProgressUtils.calculateProgress(bytesDownloaded, bytesTotal)

        val title = when {
            jobState.customTitle.isNotEmpty() -> jobState.customTitle
            config.groupingEnabled && jobState.groupName.isNotEmpty() -> jobState.groupName
            else -> config.getText("downloadTitle")
        }

        val progressText = config.getText("downloadProgress", "progress" to progress)

        val builder = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(progressText)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setProgress(100, progress, bytesTotal <= 0)

        applyCancelAction(builder, context, configId)
        applyOpenAppIntent(builder, context)

        // Apply grouping when enabled
        if (config.groupingEnabled && jobState.groupId.isNotEmpty()) {
            val groupKey = "${UIDTConstants.NOTIFICATION_GROUP_KEY}_${jobState.groupId}"
            builder.setGroup(groupKey)
        }

        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.notify(jobState.notificationId, builder.build())
    }

    /**
     * The notification an upload's job has to carry. Like a download's, it is a
     * minimal silent one unless notifications are enabled.
     */
    fun createUploadNotification(context: Context): Notification {
        if (!config.showNotificationsEnabled) {
            return NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_SILENT_ID)
                .setContentTitle("")
                .setContentText("")
                .setSmallIcon(android.R.drawable.stat_sys_upload)
                .setPriority(NotificationCompat.PRIORITY_MIN)
                .setOngoing(true)
                .setSilent(true)
                .build()
        }

        val builder = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_ID)
            .setContentTitle(config.getText("uploadTitle"))
            .setContentText(config.getText("uploadProgress", "progress" to 0))
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setProgress(0, 0, true)
        applyOpenAppIntent(builder, context)
        return builder.build()
    }

    /**
     * Update an upload's notification with its progress.
     */
    fun updateUploadNotification(context: Context, notificationId: Int, bytesUploaded: Long, bytesTotal: Long) {
        if (!config.showNotificationsEnabled) return

        val progress = ProgressUtils.calculateProgress(bytesUploaded, bytesTotal)
        val builder = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_ID)
            .setContentTitle(config.getText("uploadTitle"))
            .setContentText(config.getText("uploadProgress", "progress" to progress))
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setProgress(100, progress, bytesTotal <= 0)
        applyOpenAppIntent(builder, context)

        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.notify(notificationId, builder.build())
    }

    /**
     * Show a detached notification for paused downloads.
     * This notification is not tied to a UIDT job and will persist until cancelled.
     */
    fun showPausedNotification(
        context: Context,
        configId: String,
        notificationId: Int,
        progress: Int,
        groupName: String
    ) {
        val title = if (config.groupingEnabled && groupName.isNotEmpty()) {
            groupName
        } else {
            config.getText("downloadTitle")
        }

        val pausedBuilder = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(config.getText("downloadPaused"))
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(false) // Not ongoing - user can swipe to dismiss
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setProgress(100, progress, false)
        applyOpenAppIntent(pausedBuilder, context)
        val notification = pausedBuilder.build()

        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.notify(notificationId, notification)
        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Showed paused notification $notificationId for $configId with progress $progress%")
    }

    /**
     * Update notification to show resumed/downloading state.
     */
    fun updateResumedNotification(context: Context, jobState: JobState) {
        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "updateResumedNotification called for notificationId=${jobState.notificationId}")

        val configId = jobState.params.extras.getString(UIDTConstants.KEY_DOWNLOAD_ID) ?: ""
        val downloadState = jobState.resumableDownloader.getState(configId)
        val bytesDownloaded = downloadState?.bytesDownloaded?.get() ?: 0L
        val bytesTotal = downloadState?.bytesTotal ?: -1L
        val progress = ProgressUtils.calculateProgress(bytesDownloaded, bytesTotal)

        // Update tracking state so next onProgress knows current state
        jobState.lastNotifiedProgress = progress

        val title = when {
            jobState.customTitle.isNotEmpty() -> jobState.customTitle
            config.groupingEnabled && jobState.groupName.isNotEmpty() -> jobState.groupName
            else -> config.getText("downloadTitle")
        }

        val builder = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(config.getText("downloadProgress", "progress" to progress))
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setProgress(100, progress, bytesTotal <= 0)

        applyCancelAction(builder, context, configId)
        applyOpenAppIntent(builder, context)
        val notification = builder.build()

        val service = UIDTJobRegistry.serviceInstance
        if (service != null) {
            service.setNotification(
                jobState.params,
                jobState.notificationId,
                notification,
                JobService.JOB_END_NOTIFICATION_POLICY_DETACH
            )
            RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Resumed notification updated via setNotification")
        } else {
            val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager.notify(jobState.notificationId, notification)
            RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Resumed notification updated via notificationManager (fallback)")
        }
    }

    /**
     * Update the summary notification for a download group.
     * Automatically chooses between regular and progress-based summary
     * depending on the notification mode.
     */
    fun updateSummaryNotificationForGroup(context: Context, groupId: String, groupName: String) {
        if (!config.groupingEnabled || groupId.isEmpty() || !config.showNotificationsEnabled) return
        // Skip if group is finalized (all downloads complete) to prevent race conditions
        if (UIDTJobRegistry.isGroupFinalized(groupId)) {
            RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Skipping summary update for finalized group: $groupId")
            return
        }

        if (config.mode == NotificationGroupingMode.SUMMARY_ONLY) {
            updateSummaryNotificationWithProgress(context, groupId, groupName)
        } else {
            updateSummaryNotification(context, groupId, groupName)
        }
    }

    /**
     * Update the summary notification for a download group.
     */
    fun updateSummaryNotification(context: Context, groupId: String, groupName: String) {
        if (!config.groupingEnabled || groupId.isEmpty() || !config.showNotificationsEnabled) return
        // Skip if group is finalized (all downloads complete) to prevent race conditions
        if (UIDTJobRegistry.isGroupFinalized(groupId)) {
            RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Skipping summary update for finalized group: $groupId")
            return
        }

        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // Count active downloads for this specific group
        val groupDownloads = UIDTJobRegistry.activeJobs.values.count { it.groupId == groupId }
        val summaryNotificationId = UIDTConstants.SUMMARY_NOTIFICATION_ID + groupId.hashCode()

        if (groupDownloads == 0) {
            // Remove summary for this group when no active downloads
            notificationManager.cancel(summaryNotificationId)
            UIDTJobRegistry.clearGroupProgress(groupId)
            return
        }

        val groupKey = "${UIDTConstants.NOTIFICATION_GROUP_KEY}_$groupId"
        val title = groupName.ifEmpty { config.getText("groupTitle") }
        val text = config.getText("groupText", "count" to groupDownloads)

        val summaryBuilder = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setGroup(groupKey)
            .setGroupSummary(true)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
        applyOpenAppIntent(summaryBuilder, context)
        val summaryNotification = summaryBuilder.build()

        notificationManager.notify(summaryNotificationId, summaryNotification)
    }

    /**
     * Update the summary notification with aggregate progress (for summaryOnly mode).
     */
    fun updateSummaryNotificationWithProgress(context: Context, groupId: String, groupName: String) {
        if (!config.groupingEnabled || groupId.isEmpty() || !config.showNotificationsEnabled) return
        if (config.mode != NotificationGroupingMode.SUMMARY_ONLY) return
        // Skip if group is finalized (all downloads complete) to prevent race conditions
        if (UIDTJobRegistry.isGroupFinalized(groupId)) {
            RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Skipping summary progress update for finalized group: $groupId")
            return
        }

        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // Get all active jobs for this group and calculate aggregate progress
        val groupJobs = UIDTJobRegistry.activeJobs.entries.filter { it.value.groupId == groupId }
        val groupDownloads = groupJobs.size
        val summaryNotificationId = UIDTConstants.SUMMARY_NOTIFICATION_ID + groupId.hashCode()

        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "updateSummaryNotificationWithProgress: groupId=$groupId, groupDownloads=$groupDownloads")

        if (groupDownloads == 0) {
            // Remove summary for this group when no active downloads
            RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Cancelling summary notification $summaryNotificationId for empty group $groupId")
            notificationManager.cancel(summaryNotificationId)
            UIDTJobRegistry.clearGroupProgress(groupId)
            return
        }

        // Calculate aggregate progress from all active jobs in the group
        var totalBytesDownloaded = 0L
        var totalBytesTotal = 0L
        var hasKnownTotal = false

        for ((_, jobState) in groupJobs) {
            // Use JobState's tracked progress (updated on every progress callback)
            totalBytesDownloaded += jobState.bytesDownloaded
            if (jobState.bytesTotal > 0) {
                totalBytesTotal += jobState.bytesTotal
                hasKnownTotal = true
            }
        }

        val groupKey = "${UIDTConstants.NOTIFICATION_GROUP_KEY}_$groupId"
        val title = groupName.ifEmpty { config.getText("groupTitle") }

        // Calculate progress percentage
        val progress = if (hasKnownTotal && totalBytesTotal > 0) {
            ((totalBytesDownloaded * 100) / totalBytesTotal).toInt().coerceIn(0, 100)
        } else {
            0
        }
        val indeterminate = !hasKnownTotal || totalBytesTotal <= 0

        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Summary progress: downloaded=$totalBytesDownloaded, total=$totalBytesTotal, progress=$progress%, indeterminate=$indeterminate")

        // Build progress text
        val text = if (hasKnownTotal && totalBytesTotal > 0) {
            "$progress% - $groupDownloads file${if (groupDownloads != 1) "s" else ""}"
        } else {
            config.getText("groupText", "count" to groupDownloads)
        }

        // Create a standalone progress notification (NOT part of the group)
        // This ensures progress bar is visible in collapsed view
        val progressBuilder = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            // Don't set group - this notification stands alone with full progress visibility
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setProgress(100, progress, indeterminate)
        applyOpenAppIntent(progressBuilder, context)
        val progressNotification = progressBuilder.build()

        notificationManager.notify(summaryNotificationId, progressNotification)

        // Create a hidden group summary to collapse all individual UIDT notifications
        // This prevents individual notifications from cluttering the notification shade
        val hiddenGroupSummaryId = summaryNotificationId + 1
        val hiddenGroupSummary = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_ULTRA_SILENT_ID)
            .setContentTitle("")
            .setContentText("")
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setGroup(groupKey)
            .setGroupSummary(true)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_SUMMARY)
            .setSilent(true)
            .setOngoing(true)
            .setVisibility(NotificationCompat.VISIBILITY_SECRET)
            .build()

        notificationManager.notify(hiddenGroupSummaryId, hiddenGroupSummary)
    }

    /**
     * Cancel notification for a specific download.
     */
    fun cancelNotification(context: Context, configId: String) {
        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val notificationId = getNotificationIdForConfig(configId)
        notificationManager.cancel(notificationId)
        UIDTNotificationIds.release(configId)
        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Cancelled notification $notificationId for $configId")
    }

    /**
     * Cancel notification by ID.
     */
    fun cancelNotification(context: Context, notificationId: Int) {
        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.cancel(notificationId)
        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Cancelled notification by ID: $notificationId")
    }

    /**
     * Cancel summary notification for a group.
     * Also cancels all notifications in the group to prevent Android from auto-recreating the summary.
     */
    fun cancelSummaryNotification(context: Context, groupId: String) {
        if (groupId.isEmpty()) return
        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val summaryNotificationId = UIDTConstants.SUMMARY_NOTIFICATION_ID + groupId.hashCode()

        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "cancelSummaryNotification called for group '$groupId', hashCode=${groupId.hashCode()}, summaryNotificationId=$summaryNotificationId")

        // Also cancel the hidden group summary
        val hiddenGroupSummaryId = summaryNotificationId + 1
        notificationManager.cancel(hiddenGroupSummaryId)

        // First, cancel all active status bar notifications to ensure the group is completely removed
        // This prevents Android from auto-recreating a group summary from orphaned child notifications
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val groupKey = "${UIDTConstants.NOTIFICATION_GROUP_KEY}_$groupId"
            try {
                val activeNotifications = notificationManager.activeNotifications
                RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Found ${activeNotifications.size} active notifications")
                for (notification in activeNotifications) {
                    val notifGroup = notification.notification?.group
                    RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Active notification id=${notification.id}, group=$notifGroup, target=$groupKey")
                    if (notifGroup == groupKey) {
                        notificationManager.cancel(notification.id)
                        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Cancelled orphaned group notification: ${notification.id}")
                    }
                }
            } catch (e: Exception) {
                RNBackgroundDownloaderModuleImpl.logW(UIDTConstants.TAG, "Failed to cancel orphaned notifications: ${e.message}")
            }
        }

        // Then cancel the summary notification
        notificationManager.cancel(summaryNotificationId)
        UIDTJobRegistry.clearGroupProgress(groupId)
        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Cancelled summary notification $summaryNotificationId for group $groupId")
    }

    /**
     * Create an empty notification for removal purposes.
     */
    fun createEmptyNotification(context: Context): Notification {
        return NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_SILENT_ID)
            .setContentTitle("")
            .setContentText("")
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .build()
    }

    /**
     * Show a one-shot "download complete" notification that persists after the
     * UIDT job is removed by the system. The title is [customTitle] when the
     * download carries one, otherwise the configured "downloadFinished" text;
     * the body is the supplied [fileName]. Posted via NotificationManager (not
     * tied to the JobService) so it survives the service shutdown.
     *
     * Requires the app to opt in with `showCompletionNotification`, since this
     * one alerts on its own IMPORTANCE_DEFAULT channel.
     *
     * Nothing is posted in summaryOnly mode - that mode exists so a batch of
     * downloads produces a single notification, and one completion notification
     * per finished file would defeat it.
     *
     * Tapping the notification fires ACTION_VIEW with a FileProvider content
     * URI for [destination] so the system file viewer / Files app can open it.
     */
    fun showFinishedNotification(
        context: Context,
        configId: String,
        destination: String,
        fileName: String,
        groupId: String = "",
        customTitle: String = "",
    ) {
        if (!config.showNotificationsEnabled || !config.showCompletionNotification) return

        val isSummaryOnlyMode = config.mode == NotificationGroupingMode.SUMMARY_ONLY
        if (isSummaryOnlyMode && config.groupingEnabled && groupId.isNotEmpty()) {
            RNBackgroundDownloaderModuleImpl.logD(
                UIDTConstants.TAG,
                "Skipping finished notification for $configId (summaryOnly mode)",
            )
            return
        }

        createNotificationChannels(context)

        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        // Use an id from a disjoint range so it is neither removed by the REMOVE
        // policy applied to the ongoing notification nor collides with another
        // download's in-progress notification.
        val notificationId = getFinishedNotificationIdForConfig(configId)

        // Same precedence as the progress notification: a per-download title
        // wins over the configured default text.
        val title = customTitle.ifEmpty { config.getText("downloadFinished") }

        // Build a PendingIntent that lets the user open the saved file with the
        // system viewer (Files app / Drive / Extract...). We resolve the file
        // through the library-owned FileProvider first (declared in this
        // library's manifest, so it works with no host-app configuration) and
        // only fall back to auto-detecting a host-app provider if that fails.
        // If neither produces a URI the tap action is simply omitted and the
        // notification is still posted.
        val pendingIntent: PendingIntent? = try {
            val file = File(destination)
            val uri = resolveContentUri(context, file)
            val mime = URLConnection.guessContentTypeFromName(fileName) ?: "*/*"
            val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            val chooser = Intent.createChooser(viewIntent, title).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            PendingIntent.getActivity(
                context,
                notificationId,
                chooser,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
        } catch (e: Exception) {
            RNBackgroundDownloaderModuleImpl.logW(UIDTConstants.TAG, "Failed to build pendingIntent for finished noti: ${e.message}")
            null
        }

        val builder = NotificationCompat.Builder(context, UIDTConstants.NOTIFICATION_CHANNEL_FINISHED_ID)
            .setContentTitle(title)
            .setContentText(fileName)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setAutoCancel(true)
        if (pendingIntent != null) builder.setContentIntent(pendingIntent)

        // Deliberately NOT part of the download's notification group: when the
        // last job of a group finishes, cancelSummaryNotification tears down
        // every notification carrying that group key, which would wipe these
        // completion notifications the moment they are posted. The shade still
        // bundles them on its own once there are enough of them.
        notificationManager.notify(notificationId, builder.build())
        RNBackgroundDownloaderModuleImpl.logD(UIDTConstants.TAG, "Posted finished notification $notificationId for $configId")
    }

    /**
     * Resolve a content:// URI for [file], preferring this library's own
     * FileProvider (authority "${packageName}.rnbackgrounddownloader.fileprovider",
     * declared in the library manifest with [RNBGDFileProvider] +
     * rnbgd_file_paths.xml) so tap-to-open works with no host-app setup.
     *
     * If the file falls outside the library provider's configured roots — e.g.
     * a consumer downloads to a directory not covered by rnbgd_file_paths.xml —
     * fall back to auto-detecting a host-app FileProvider authority. Throws if
     * neither can serve the file; the caller catches and omits the tap action.
     */
    private fun resolveContentUri(context: Context, file: File): Uri {
        val libraryAuthority = "${context.packageName}.rnbackgrounddownloader.fileprovider"
        return try {
            FileProvider.getUriForFile(context, libraryAuthority, file)
        } catch (e: IllegalArgumentException) {
            // File not under any root declared in rnbgd_file_paths.xml; try a
            // host-app provider as a secondary path.
            RNBackgroundDownloaderModuleImpl.logW(
                UIDTConstants.TAG,
                "Library FileProvider can't serve $file (${e.message}); trying host-app provider",
            )
            val fallbackAuthority = resolveFileProviderAuthority(context)
            FileProvider.getUriForFile(context, fallbackAuthority, file)
        }
    }

    /**
     * Resolve the host app's FileProvider authority at runtime by scanning the
     * providers registered in its manifest, rather than assuming a fixed
     * "${packageName}.provider". Used only as a secondary fallback when the
     * library-owned provider cannot serve a file (see [resolveContentUri]).
     *
     * Preference order: an authority equal to "${packageName}.provider", then
     * any authority owned by this package, then the conventional default as a
     * last resort (which may still throw in getUriForFile if unregistered —
     * that is caught by the caller).
     */
    private fun resolveFileProviderAuthority(context: Context): String {
        val packageName = context.packageName
        val default = "$packageName.provider"
        // Skip our own provider — resolveContentUri already tried it.
        val libraryAuthority = "$packageName.rnbackgrounddownloader.fileprovider"
        return try {
            val flags = PackageManager.GET_PROVIDERS
            val providers = context.packageManager
                .getPackageInfo(packageName, flags)
                .providers
                ?.filter { it.name == "androidx.core.content.FileProvider" || it.name.endsWith("FileProvider") }
                ?.mapNotNull { it.authority }
                ?.flatMap { it.split(';') }
                ?.filter { it != libraryAuthority }
                ?: emptyList()

            providers.firstOrNull { it == default }
                ?: providers.firstOrNull { it.startsWith(packageName) }
                ?: providers.firstOrNull()
                ?: default
        } catch (e: Exception) {
            RNBackgroundDownloaderModuleImpl.logW(UIDTConstants.TAG, "Failed to resolve FileProvider authority: ${e.message}")
            default
        }
    }
}
