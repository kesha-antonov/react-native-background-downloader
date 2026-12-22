package com.kesha_antonov.uidt

import android.app.job.JobScheduler
import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.kesha_antonov.UIDTUploadJobService
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The job an upload gets on Android 14+: user-initiated, carrying the upload's ID,
 * never taking a download's job ID, and gone when the upload no longer needs it.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UIDTUploadJobsTest {

    private val context: Context get() = ApplicationProvider.getApplicationContext()
    private val jobScheduler: JobScheduler
        get() = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler

    @Before
    fun clearScheduler() {
        UIDTUploadJobs.releaseAll(context)
        jobScheduler.cancelAll()
        UIDTJobRegistry.activeJobs.clear()
    }

    private fun uploadJobIds(): List<String> =
        jobScheduler.allPendingJobs.mapNotNull { UIDTUploadJobs.uploadIdOf(it) }

    @Test
    fun `an upload gets a user-initiated job carrying its ID`() {
        assertTrue(UIDTUploadJobs.start(context, "up-1", bytesTotal = 5_000_000))

        val job = jobScheduler.allPendingJobs.single()
        assertEquals(UIDTUploadJobService::class.java.name, job.service.className)
        assertEquals("up-1", UIDTUploadJobs.uploadIdOf(job))
        assertTrue(job.isUserInitiated)
        assertEquals(5_000_000L, job.estimatedNetworkUploadBytes)
    }

    @Test
    fun `an upload job is not taken for a download, even with the same ID`() {
        assertTrue(UIDTJobManager.scheduleDownload(
            context = context,
            configId = "same",
            url = "https://example.com/file",
            destination = "/tmp/file",
            headers = emptyMap(),
            startByte = 0,
            totalBytes = -1,
            metadata = "{}",
            isAllowedOverMetered = true
        ))
        assertTrue(UIDTUploadJobs.start(context, "same", bytesTotal = 1))

        val jobs = jobScheduler.allPendingJobs
        assertEquals(2, jobs.size)
        assertNotEquals(jobs[0].id, jobs[1].id)
        assertEquals(listOf("same"), jobs.mapNotNull { UIDTJobIds.configIdOf(it) })
        assertEquals(listOf("same"), uploadJobIds())
    }

    @Test
    fun `restarting an upload replaces its job instead of adding one`() {
        UIDTUploadJobs.start(context, "up-1", bytesTotal = 1)
        UIDTUploadJobs.start(context, "up-1", bytesTotal = 1)

        assertEquals(listOf("up-1"), uploadJobIds())
    }

    @Test
    fun `an upload that ends before its job starts keeps the job until completeHandler`() {
        UIDTUploadJobs.start(context, "up-1", bytesTotal = 1)

        UIDTUploadJobs.onTransferEnded(context, "up-1")
        assertEquals(listOf("up-1"), uploadJobIds())

        UIDTUploadJobs.release("up-1")
        assertTrue(uploadJobIds().isEmpty())
    }

    @Test
    fun `an upload with no hold that ends before its job starts leaves no job behind`() {
        UIDTUploadJobs.start(context, "up-1", bytesTotal = 1, holdMs = 0)

        UIDTUploadJobs.onTransferEnded(context, "up-1")

        assertTrue(uploadJobIds().isEmpty())
    }

    @Test
    fun `uploads leave the rest of the app room in the job quota`() {
        val started = (1..150).count { UIDTUploadJobs.start(context, "up-$it", bytesTotal = 1) }

        assertTrue(started in 1 until 150)
        assertEquals(started, jobScheduler.allPendingJobs.size)
    }

    @Test
    fun `stopping an upload before its job starts leaves no job behind`() {
        UIDTUploadJobs.start(context, "up-1", bytesTotal = 1)
        UIDTUploadJobs.start(context, "up-2", bytesTotal = 1)

        UIDTUploadJobs.onTransferCancelled(context, "up-1")

        assertEquals(listOf("up-2"), uploadJobIds())
    }

    @Test
    fun `releasing everything cancels the jobs that have not started`() {
        UIDTUploadJobs.start(context, "up-1", bytesTotal = 1)
        UIDTUploadJobs.start(context, "up-2", bytesTotal = 1)

        UIDTUploadJobs.releaseAll(context)

        assertTrue(uploadJobIds().isEmpty())
    }
}
