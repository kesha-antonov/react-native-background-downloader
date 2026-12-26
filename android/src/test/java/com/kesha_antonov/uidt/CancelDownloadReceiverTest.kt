package com.kesha_antonov.uidt

import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.PersistableBundle
import androidx.test.core.app.ApplicationProvider
import com.kesha_antonov.Downloader
import com.kesha_antonov.RNBackgroundDownloaderModuleImpl
import com.kesha_antonov.ResumableDownloader
import com.kesha_antonov.utils.StorageManager
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * Cancel on the notification has to tell JS about any download it stops. A job the
 * system stopped (e.g. waiting for Wi-Fi) isn't running, but is still scheduled and
 * still shows the notification.
 *
 * No module is up in these tests, as in a process this broadcast started without the
 * app's JS. There the cancel also has to leave nothing that would bring the download
 * back on the next launch, and has to be kept for getExistingDownloadTasks.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CancelDownloadReceiverTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val context: Context get() = ApplicationProvider.getApplicationContext()
    private val jobScheduler: JobScheduler
        get() = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler

    // The library's own store, which the receiver reads when the module isn't up
    private val storage by lazy { StorageManager(context, RNBackgroundDownloaderModuleImpl.NAME) }

    private val errors = mutableListOf<Pair<String, Int>>()

    @Before
    fun setUp() {
        jobScheduler.cancelAll()
        UIDTJobRegistry.activeJobs.clear()
        storage.clearActiveDownloads()
        storage.savePausedDownloads(emptyMap())
        UIDTJobRegistry.downloadListener = object : ResumableDownloader.DownloadListener {
            override fun onBegin(id: String, expectedBytes: Long, headers: Map<String, String>) = Unit
            override fun onProgress(id: String, bytesDownloaded: Long, bytesTotal: Long) = Unit
            override fun onComplete(id: String, location: String, bytesDownloaded: Long, bytesTotal: Long) = Unit
            override fun onError(id: String, error: String, errorCode: Int) {
                errors.add(id to errorCode)
            }
        }
    }

    @After
    fun tearDown() {
        UIDTJobRegistry.downloadListener = null
    }

    private fun cancel(configId: String) {
        CancelDownloadReceiver().onReceive(
            context,
            Intent(CancelDownloadReceiver.ACTION_CANCEL_DOWNLOAD)
                .putExtra(CancelDownloadReceiver.EXTRA_CONFIG_ID, configId)
        )
    }

    private fun schedule(configId: String, destination: File): Boolean =
        UIDTJobManager.scheduleDownload(
            context = context,
            configId = configId,
            url = "https://example.com/$configId",
            destination = destination.absolutePath,
            headers = emptyMap(),
            isAllowedOverMetered = false
        )

    private fun fileOf(configId: String, bytes: Int): File =
        tempFolder.newFile(configId).apply { writeBytes(ByteArray(bytes)) }

    private fun info(configId: String, file: File, bytesTotal: Long) = Downloader.PausedDownloadInfo(
        configId = configId,
        url = "https://example.com/$configId",
        destination = file.absolutePath,
        headers = emptyMap(),
        bytesDownloaded = file.length(),
        bytesTotal = bytesTotal,
        metadata = """{"title":"$configId"}"""
    )

    @Test
    fun `cancelling a scheduled job that isn't running reports the cancel and removes the job`() {
        // Inside the test's folder: without a module the cancel deletes the job's file
        assertTrue(schedule("waiting", File(tempFolder.root, "waiting")))

        cancel("waiting")

        assertEquals(listOf("waiting" to -1), errors)
        assertTrue(jobScheduler.allPendingJobs.isEmpty())
    }

    @Test
    fun `the Cancel button of a notification from before the package rename still cancels`() {
        // A job v4.x scheduled names the old service class
        jobScheduler.schedule(
            JobInfo.Builder(34567, ComponentName(context, "com.eko.UIDTDownloadJobService"))
                .setExtras(PersistableBundle().apply { putString(UIDTConstants.KEY_DOWNLOAD_ID, "old") })
                .setMinimumLatency(1000)
                .build()
        )

        com.eko.uidt.CancelDownloadReceiver().onReceive(
            context,
            Intent(CancelDownloadReceiver.LEGACY_ACTION_CANCEL_DOWNLOAD)
                .putExtra(CancelDownloadReceiver.EXTRA_CONFIG_ID, "old")
        )

        assertEquals(listOf("old" to -1), errors)
        assertTrue(jobScheduler.allPendingJobs.isEmpty())
    }

    @Test
    fun `cancelling a download that already ended reports nothing`() {
        cancel("finished")

        assertTrue(errors.isEmpty())
        assertFalse(storage.loadCancelledDownloads().containsKey("finished"))
    }

    @Test
    fun `without the module, a cancelled download leaves nothing that would bring it back`() {
        // A job waiting for its network, and the recovery snapshot saved while the app ran
        val file = fileOf("stopped", bytes = 40)
        storage.saveActiveDownload(info("stopped", file, bytesTotal = 100))
        assertTrue(schedule("stopped", file))

        cancel("stopped")

        assertEquals(listOf("stopped" to -1), errors)
        assertTrue(jobScheduler.allPendingJobs.isEmpty())
        assertFalse(file.exists())
        // Kept with its metadata, so the app can tell which download it was
        assertEquals("""{"title":"stopped"}""", storage.loadCancelledDownloads()["stopped"])
        // The next launch doesn't recover it as paused
        assertTrue(Downloader(context, storage).getAllPausedDownloads().isEmpty())
    }

    @Test
    fun `without the module, a paused download's record and file go too`() {
        val file = fileOf("paused", bytes = 40)
        storage.savePausedDownloads(mapOf("paused" to info("paused", file, bytesTotal = 100)))

        cancel("paused")

        // No job was live, so there is no error to report, as with the module up
        assertTrue(errors.isEmpty())
        assertTrue(storage.loadPausedDownloads().isEmpty())
        assertFalse(file.exists())
        assertTrue(storage.loadCancelledDownloads().containsKey("paused"))
    }

    @Test
    fun `without the module, a download that finished without the app stays finished`() {
        // The job is gone and its snapshot has the final size: the transfer ended just
        // before the tap
        val file = fileOf("complete", bytes = 100)
        storage.saveActiveDownload(info("complete", file, bytesTotal = 100))

        cancel("complete")

        assertTrue(errors.isEmpty())
        assertTrue(file.exists())
        assertFalse(storage.loadCancelledDownloads().containsKey("complete"))
        assertTrue(Downloader(context, storage).takeFinishedDownloads().containsKey("complete"))
    }

    @Test
    fun `a new download under the same ID drops the kept cancel`() {
        assertTrue(schedule("restarted", File(tempFolder.root, "restarted")))
        cancel("restarted")
        assertTrue(storage.loadCancelledDownloads().containsKey("restarted"))

        // What download() does before it starts a download
        Downloader(context, storage).cleanupStaleState("restarted", "/unused")

        assertFalse(storage.loadCancelledDownloads().containsKey("restarted"))
    }
}
