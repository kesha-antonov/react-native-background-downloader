package com.kesha_antonov.uidt

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * When the job covering an upload ends: not with the response, but when JS calls
 * completeHandler or the hold times out - and never twice. A job that would end
 * covers an upload that runs without one instead.
 */
class UploadJobControllerTest {

    private val finished = mutableListOf<String>()
    private val handedOver = mutableListOf<Triple<String, String, Long>>()
    private val timers = mutableListOf<Pair<Long, () -> Unit>>()
    private var cancelledTimers = 0

    private lateinit var controller: UploadJobController<String>

    @Before
    fun setUp() {
        finished.clear()
        handedOver.clear()
        timers.clear()
        cancelledTimers = 0
        controller = UploadJobController(
            finishJob = { finished += it },
            schedule = { delayMs, task ->
                timers += delayMs to task
                ({ cancelledTimers++ })
            },
            handOver = { job, id, bytesTotal -> handedOver += Triple(job, id, bytesTotal) },
        )
    }

    private fun startedUpload(id: String = "a", holdMs: Long = 25_000) {
        controller.track(id, holdMs)
        assertTrue(controller.onJobStarted(id, "job-$id"))
    }

    @Test
    fun `a finished upload keeps its job until completeHandler`() {
        startedUpload()

        assertEquals(UploadJobController.EndResult.HOLDING, controller.onTransferEnded("a"))
        assertTrue(finished.isEmpty())

        controller.release("a")
        assertEquals(listOf("job-a"), finished)
        assertEquals(1, cancelledTimers)
    }

    @Test
    fun `the hold ends the job when completeHandler never comes`() {
        startedUpload(holdMs = 25_000)
        controller.onTransferEnded("a")

        val (delay, fire) = timers.single()
        assertEquals(25_000L, delay)
        fire()

        assertEquals(listOf("job-a"), finished)
    }

    @Test
    fun `completeHandler before the response ends the job with it`() {
        startedUpload()
        controller.release("a")
        assertTrue(finished.isEmpty())

        assertEquals(UploadJobController.EndResult.FINISHED, controller.onTransferEnded("a"))
        assertEquals(listOf("job-a"), finished)
        assertTrue(timers.isEmpty())
    }

    @Test
    fun `a hold of 0 ends the job with the response`() {
        startedUpload(holdMs = 0)

        assertEquals(UploadJobController.EndResult.FINISHED, controller.onTransferEnded("a"))
        assertEquals(listOf("job-a"), finished)
    }

    @Test
    fun `stopping a finished upload leaves its held job alone`() {
        startedUpload()
        controller.onTransferEnded("a")

        // JS stops every finished upload right before onDone
        assertFalse(controller.cancelTransfer("a"))
        assertTrue(finished.isEmpty())

        controller.release("a")
        assertEquals(listOf("job-a"), finished)
    }

    @Test
    fun `stopping a running upload ends its job at once`() {
        startedUpload()

        assertFalse(controller.cancelTransfer("a"))
        assertEquals(listOf("job-a"), finished)
        assertNull(controller.jobOf("a"))
    }

    @Test
    fun `an upload that ends before its job starts asks for the pending job to be cancelled`() {
        controller.track("a", 25_000)

        assertEquals(UploadJobController.EndResult.CANCEL_PENDING, controller.onTransferEnded("a"))
        assertFalse(controller.onJobStarted("a", "job-a"))
        assertTrue(finished.isEmpty())
    }

    @Test
    fun `stopping an upload whose job has not started asks for it to be cancelled`() {
        controller.track("a", 25_000)

        assertTrue(controller.cancelTransfer("a"))
        assertFalse(controller.onJobStarted("a", "job-a"))
    }

    @Test
    fun `a job restarted for an upload nobody tracks has nothing to cover`() {
        assertFalse(controller.onJobStarted("unknown", "job-unknown"))
        assertEquals(UploadJobController.EndResult.UNKNOWN, controller.onTransferEnded("unknown"))
    }

    @Test
    fun `a job the system stopped is not finished again`() {
        startedUpload()
        controller.onTransferEnded("a")

        controller.onJobStopped { it == "job-a" }
        controller.release("a")
        timers.single().second()

        assertTrue(finished.isEmpty())
        assertEquals(1, cancelledTimers)
    }

    @Test
    fun `restarting an upload ends the job of its previous run`() {
        startedUpload()

        controller.track("a", 25_000)

        assertEquals(listOf("job-a"), finished)
        assertTrue(controller.onJobStarted("a", "job-a-2"))
        assertEquals("job-a-2", controller.jobOf("a"))
    }

    @Test
    fun `releasing everything finishes started jobs and names the pending ones`() {
        startedUpload("a")
        controller.track("b", 25_000)

        assertEquals(listOf("b"), controller.releaseAll())
        assertEquals(listOf("job-a"), finished)
        assertFalse(controller.onJobStarted("b", "job-b"))
    }

    @Test
    fun `uploads are held independently`() {
        startedUpload("a")
        startedUpload("b")
        controller.onTransferEnded("a")
        controller.onTransferEnded("b")

        controller.release("b")

        assertEquals(listOf("job-b"), finished)
        assertEquals("job-a", controller.jobOf("a"))
    }

    @Test
    fun `completeHandler hands the job to an upload that has none`() {
        startedUpload("a")
        controller.runUncovered("b", holdMs = 25_000, bytesTotal = 700)
        controller.onTransferEnded("a")

        controller.release("a")

        assertTrue(finished.isEmpty())
        assertEquals(listOf(Triple("job-a", "b", 700L)), handedOver)
        assertEquals("job-a", controller.jobOf("b"))
        assertNull(controller.jobOf("a"))
    }

    @Test
    fun `a handed-over job is held for the new upload, then finished once`() {
        startedUpload("a")
        controller.runUncovered("b", holdMs = 10_000, bytesTotal = 1)
        controller.onTransferEnded("a")
        controller.release("a")

        assertEquals(UploadJobController.EndResult.HOLDING, controller.onTransferEnded("b"))
        assertEquals(10_000L, timers.last().first)
        assertTrue(finished.isEmpty())

        controller.release("b")
        controller.release("b")
        assertEquals(listOf("job-a"), finished)
    }

    @Test
    fun `the hold timing out hands the job over too`() {
        startedUpload("a")
        controller.onTransferEnded("a")
        controller.runUncovered("b", holdMs = 25_000, bytesTotal = 1)

        timers.single().second()

        assertTrue(finished.isEmpty())
        assertEquals("job-a", controller.jobOf("b"))
    }

    @Test
    fun `a hold of 0 hands the job over with the response`() {
        startedUpload("a", holdMs = 0)
        controller.runUncovered("b", holdMs = 25_000, bytesTotal = 1)

        assertEquals(UploadJobController.EndResult.FINISHED, controller.onTransferEnded("a"))

        assertTrue(finished.isEmpty())
        assertEquals("job-a", controller.jobOf("b"))
    }

    @Test
    fun `stopping a running upload hands its job over`() {
        startedUpload("a")
        controller.runUncovered("b", holdMs = 25_000, bytesTotal = 1)

        controller.cancelTransfer("a")

        assertTrue(finished.isEmpty())
        assertEquals("job-a", controller.jobOf("b"))
    }

    @Test
    fun `uploads without a job are covered in the order they started`() {
        startedUpload("a")
        startedUpload("b")
        controller.runUncovered("c", holdMs = 25_000, bytesTotal = 1)
        controller.runUncovered("d", holdMs = 25_000, bytesTotal = 1)
        controller.onTransferEnded("a")
        controller.onTransferEnded("b")

        controller.release("b")
        controller.release("a")

        assertEquals("job-b", controller.jobOf("c"))
        assertEquals("job-a", controller.jobOf("d"))
        assertTrue(finished.isEmpty())
    }

    @Test
    fun `an upload that ended or was stopped before a job came free is not covered`() {
        startedUpload("a")
        controller.runUncovered("b", holdMs = 25_000, bytesTotal = 1)
        controller.runUncovered("c", holdMs = 25_000, bytesTotal = 1)
        assertEquals(UploadJobController.EndResult.UNKNOWN, controller.onTransferEnded("b"))
        assertFalse(controller.cancelTransfer("c"))
        controller.onTransferEnded("a")

        controller.release("a")

        assertEquals(listOf("job-a"), finished)
        assertTrue(handedOver.isEmpty())
    }

    @Test
    fun `an upload restarted with a job of its own is no longer waiting to be covered`() {
        startedUpload("a")
        controller.runUncovered("b", holdMs = 25_000, bytesTotal = 1)
        startedUpload("b")
        controller.onTransferEnded("a")

        controller.release("a")

        assertEquals(listOf("job-a"), finished)
        assertEquals("job-b", controller.jobOf("b"))
    }

    @Test
    fun `a job the system stopped after a hand-over is not finished again`() {
        startedUpload("a")
        controller.runUncovered("b", holdMs = 25_000, bytesTotal = 1)
        controller.onTransferEnded("a")
        controller.release("a")

        controller.onJobStopped { it == "job-a" }
        controller.onTransferEnded("b")
        controller.release("b")

        assertNull(controller.jobOf("b"))
        assertTrue(finished.isEmpty())
    }

    @Test
    fun `releasing everything forgets the uploads waiting to be covered`() {
        startedUpload("a")
        controller.runUncovered("b", holdMs = 25_000, bytesTotal = 1)

        controller.releaseAll()

        assertEquals(listOf("job-a"), finished)
        assertTrue(handedOver.isEmpty())
        assertNull(controller.jobOf("b"))
    }
}
