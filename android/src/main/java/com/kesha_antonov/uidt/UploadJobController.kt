package com.kesha_antonov.uidt

/**
 * Decides when the job that covers an upload ends.
 *
 * On Android 14+ a process that leaves the foreground has its network blocked a few
 * seconds later (`APP_BACKGROUND`), and its open sockets are destroyed. A running
 * user-initiated data transfer job lifts that block for the whole uid, so an upload
 * keeps a job for as long as it transfers. The bytes still go through `Uploader`
 * on its own thread; the job only has to stay alive.
 *
 * It stays alive past the HTTP response too, until JS calls `completeHandler` or
 * the hold times out: an app usually reports the upload to its own server when it
 * finishes, and that request needs the network as much as the upload did. This is
 * the same contract iOS has.
 *
 * An upload that starts while the app is in the background can't get a job of its
 * own: the system only schedules user-initiated jobs for a visible app. It still
 * transfers while another upload's job runs, and when that job would end it takes
 * the job over instead, so a queue that starts its next upload when one finishes
 * keeps going after the app has left the screen.
 *
 * Kept free of Android types so the timing can be tested on the JVM: [H] is
 * whatever ends a job (a JobService plus its JobParameters in production).
 */
internal class UploadJobController<H>(
    private val finishJob: (H) -> Unit,
    private val schedule: (delayMs: Long, task: () -> Unit) -> () -> Unit,
    private val handOver: (job: H, id: String, bytesTotal: Long) -> Unit = { _, _, _ -> },
) {

    private class Entry<H>(val holdMs: Long) {
        var job: H? = null
        var ended = false
        var released = false
        var cancelTimer: (() -> Unit)? = null
    }

    private class Uncovered(val holdMs: Long, val bytesTotal: Long)

    enum class EndResult {
        /** The job is held until `completeHandler` or the timeout. */
        HOLDING,
        /** The job has been finished, or handed over to an upload that had none. */
        FINISHED,
        /** The job never started: cancel it with the JobScheduler. */
        CANCEL_PENDING,
        /** Nothing was tracked under this ID. */
        UNKNOWN,
    }

    private val lock = Any()
    private val entries = mutableMapOf<String, Entry<H>>()
    private val uncovered = linkedMapOf<String, Uncovered>()

    /** An upload is about to start; its job is scheduled next. */
    fun track(id: String, holdMs: Long) {
        val previous = synchronized(lock) {
            uncovered.remove(id)
            entries.put(id, Entry(holdMs))
        }
        previous?.let { finish(it) }
    }

    /**
     * Scheduling the job failed. The upload runs without one, and the next job that
     * would end takes it over.
     */
    fun runUncovered(id: String, holdMs: Long, bytesTotal: Long) {
        synchronized(lock) {
            entries.remove(id)
            uncovered[id] = Uncovered(holdMs, bytesTotal)
        }
    }

    /**
     * The job started. Returns false when there is nothing left to cover - the
     * upload is unknown (a job restarted in a new process) or over - so the
     * service ends the job straight away.
     */
    fun onJobStarted(id: String, job: H): Boolean {
        synchronized(lock) {
            val entry = entries[id] ?: return false
            if (entry.ended) {
                entries.remove(id)
                return false
            }
            entry.job = job
            return true
        }
    }

    /** The job of a running upload, for progress reports. */
    fun jobOf(id: String): H? = synchronized(lock) { entries[id]?.job }

    /**
     * The upload got its response or failed. The job is held for `completeHandler`,
     * unless it was already called or the hold is 0.
     */
    fun onTransferEnded(id: String): EndResult {
        val toFinish: Entry<H>
        synchronized(lock) {
            uncovered.remove(id)
            val entry = entries[id] ?: return EndResult.UNKNOWN
            if (entry.job == null) {
                entries.remove(id)
                return EndResult.CANCEL_PENDING
            }
            entry.ended = true
            if (!entry.released && entry.holdMs > 0) {
                entry.cancelTimer = schedule(entry.holdMs) { release(id) }
                return EndResult.HOLDING
            }
            entries.remove(id)
            toFinish = entry
        }
        finishOrHandOver(toFinish)
        return EndResult.FINISHED
    }

    /**
     * `completeHandler` for this upload. Called before the transfer ended, it
     * means the job ends as soon as it does.
     */
    fun release(id: String) {
        val toFinish: Entry<H>
        synchronized(lock) {
            val entry = entries[id] ?: return
            entry.released = true
            if (!entry.ended) return
            entries.remove(id)
            toFinish = entry
        }
        finishOrHandOver(toFinish)
    }

    /**
     * The transfer was stopped or paused. A held job is left alone: JS stops
     * every finished upload itself, right before it hands the result to the app.
     *
     * @return true when the job had not started yet and has to be cancelled.
     */
    fun cancelTransfer(id: String): Boolean {
        val toFinish: Entry<H>
        synchronized(lock) {
            uncovered.remove(id)
            val entry = entries[id] ?: return false
            if (entry.ended) return false
            entries.remove(id)
            if (entry.job == null) return true
            toFinish = entry
        }
        finishOrHandOver(toFinish)
        return false
    }

    /**
     * The system stopped a job; it must not be finished again. Found by the job, not
     * the ID it was scheduled for: it may be covering another upload by now.
     */
    fun onJobStopped(isTheJob: (H) -> Boolean) {
        synchronized(lock) {
            val stopped = entries.filterValues { entry -> entry.job?.let(isTheJob) == true }
            stopped.forEach { (id, entry) ->
                entries.remove(id)
                entry.cancelTimer?.invoke()
            }
        }
    }

    /** Finish every job, e.g. when the module goes away and nothing will end them. */
    fun releaseAll(): List<String> {
        val all = synchronized(lock) {
            val snapshot = entries.toMap()
            entries.clear()
            uncovered.clear()
            snapshot
        }
        all.values.forEach { finish(it) }
        return all.filterValues { it.job == null }.keys.toList()
    }

    private fun finishOrHandOver(entry: Entry<H>) {
        entry.cancelTimer?.invoke()
        val job = entry.job ?: return
        val next = synchronized(lock) {
            val id = uncovered.keys.firstOrNull() ?: return@synchronized null
            val upload = uncovered.remove(id)!!
            entries[id] = Entry<H>(upload.holdMs).also { it.job = job }
            id to upload
        }
        if (next == null) {
            finishJob(job)
        } else {
            handOver(job, next.first, next.second.bytesTotal)
        }
    }

    private fun finish(entry: Entry<H>) {
        entry.cancelTimer?.invoke()
        entry.job?.let(finishJob)
    }
}
