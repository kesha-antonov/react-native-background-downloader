package com.kesha_antonov

import android.app.job.JobScheduler
import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.facebook.react.bridge.BridgeReactContext
import com.facebook.react.bridge.JavaOnlyMap
import com.facebook.react.bridge.PromiseImpl
import com.facebook.react.bridge.ReadableArray
import com.facebook.react.bridge.ReadableMap
import com.kesha_antonov.uidt.UIDTConstants
import com.kesha_antonov.uidt.UIDTJobRegistry
import com.kesha_antonov.utils.StorageManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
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
 * A download that fails (a full disk, an HTTP 503) keeps the bytes it got: it stays
 * resumable, as after a pause, until it's stopped or started again.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [ShadowArguments::class, ShadowDownloads::class])
class FailedDownloadTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val context: Context get() = ApplicationProvider.getApplicationContext()
    private val jobScheduler: JobScheduler
        get() = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
    private val storage by lazy { StorageManager(context, RNBackgroundDownloaderModuleImpl.NAME) }
    private val module by lazy { RNBackgroundDownloaderModuleImpl(BridgeReactContext(context)) }
    private val file by lazy { File(tempFolder.root, "file.bin") }

    @Before
    fun setUp() {
        ShadowDownloads.running.clear()
        UIDTJobRegistry.activeJobs.clear()
        jobScheduler.cancelAll()
    }

    private fun start(id: String) = module.download(
        JavaOnlyMap.of(
            "id", id,
            "url", "https://example.com/file",
            "destination", file.absolutePath,
            "metadata", METADATA,
            "progressInterval", 0,
            "isAllowedOverRoaming", true,
            "isAllowedOverMetered", true
        )
    )

    /** What the running job does: some bytes land in the file, and progress is recorded */
    private fun receive(id: String, bytes: Int) {
        file.writeBytes(ByteArray(bytes))
        val snapshot = storage.loadActiveDownloads().getValue(id)
        storage.saveActiveDownload(snapshot.copy(bytesDownloaded = bytes / 2L, bytesTotal = 1000))
    }

    private fun fail(id: String, errorCode: Int) {
        // The job ends before the module hears about the error
        jobScheduler.cancelAll()
        UIDTJobRegistry.downloadListener!!.onError(id, "failed", errorCode)
    }

    private fun existingTasks(): Map<String, ReadableMap> {
        var tasks: ReadableArray? = null
        module.getExistingDownloadTasks(PromiseImpl({ tasks = it[0] as ReadableArray }, { }))
        return (0 until tasks!!.size()).map { tasks!!.getMap(it)!! }.associateBy { it.getString("id")!! }
    }

    @Test
    fun `a failed download can be resumed from its partial file`() {
        start("a")
        receive("a", 400)
        fail("a", 503)

        val task = existingTasks().getValue("a")
        assertEquals(DownloadConstants.TASK_SUSPENDED, task.getInt("state"))
        assertEquals(400.0, task.getDouble("bytesDownloaded"), 0.0)

        module.resumeTask("a")

        val job = jobScheduler.allPendingJobs.single()
        assertEquals(400L, job.extras.getLong(UIDTConstants.KEY_START_BYTE))
    }

    @Test
    fun `it can still be resumed when the resume fails before any data`() {
        start("a")
        receive("a", 400)
        fail("a", 503)
        module.resumeTask("a")
        fail("a", 503)

        val task = existingTasks().getValue("a")
        assertEquals(400.0, task.getDouble("bytesDownloaded"), 0.0)
        assertEquals(METADATA, task.getString("metadata"))
    }

    @Test
    fun `stop discards the partial file of a failed download`() {
        start("a")
        receive("a", 400)
        fail("a", 503)

        module.stopTask("a")

        assertFalse(file.exists())
        assertTrue(existingTasks().isEmpty())
    }

    @Test
    fun `a download that failed before any data is not kept`() {
        start("a")
        fail("a", 404)

        assertTrue(existingTasks().isEmpty())
    }

    @Test
    fun `a file from before the download is not taken for its partial file`() {
        file.writeBytes(ByteArray(300))
        start("a")
        // For example the download service never started, so the file wasn't touched
        fail("a", -1)

        assertTrue(existingTasks().isEmpty())
        assertTrue(file.exists())
    }

    @Test
    fun `a range the server refuses is not kept, resuming would ask for it again`() {
        start("a")
        receive("a", 400)
        fail("a", 416)

        assertTrue(existingTasks().isEmpty())
    }

    @Test
    fun `a retry under a new ID takes over the destination of the failed download`() {
        start("a")
        receive("a", 400)
        fail("a", 503)
        start("b")
        file.writeBytes(ByteArray(1000))

        assertNull(existingTasks()["a"])
        module.stopTask("a")

        assertTrue("stopping the failed download removed the new one's file", file.exists())
    }

    companion object {
        private const val METADATA = "{\"name\":\"value\"}"
    }
}
