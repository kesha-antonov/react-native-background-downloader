package com.kesha_antonov

import android.app.DownloadManager
import android.database.Cursor
import android.database.MatrixCursor
import androidx.test.core.app.ApplicationProvider
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.BridgeReactContext
import com.facebook.react.bridge.JavaOnlyArray
import com.facebook.react.bridge.JavaOnlyMap
import com.facebook.react.bridge.PromiseImpl
import com.facebook.react.bridge.ReadableArray
import com.facebook.react.bridge.WritableArray
import com.facebook.react.bridge.WritableMap
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements

/** The real maps and arrays live in native code, which unit tests don't have */
@Implements(Arguments::class)
class ShadowArguments {
    companion object {
        @JvmStatic
        @Implementation
        fun createArray(): WritableArray = JavaOnlyArray()

        @JvmStatic
        @Implementation
        fun createMap(): WritableMap = JavaOnlyMap()
    }
}

/** Robolectric's own cursor lacks columns the library reads */
@Implements(DownloadManager::class)
class ShadowDownloads {
    @Implementation
    fun query(query: DownloadManager.Query): Cursor = MatrixCursor(COLUMNS).apply {
        running.forEach { addRow(arrayOf<Any?>(it, null, 10L, 100L, DownloadManager.STATUS_RUNNING, 0)) }
    }

    @Implementation
    fun remove(vararg ids: Long): Int = ids.count { running.remove(it) }

    companion object {
        val running = mutableSetOf<Long>()

        private val COLUMNS = arrayOf(
            DownloadManager.COLUMN_ID,
            DownloadManager.COLUMN_LOCAL_URI,
            DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR,
            DownloadManager.COLUMN_TOTAL_SIZE_BYTES,
            DownloadManager.COLUMN_STATUS,
            DownloadManager.COLUMN_REASON
        )
    }
}

/**
 * DownloadManager lists every download of the app, whoever started it. ML Kit, for
 * one, fetches its models through it. Listing our tasks must not stop theirs.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33], shadows = [ShadowArguments::class, ShadowDownloads::class])
class ForeignDownloadsTest {

    @Before
    fun setUp() {
        ShadowDownloads.running.clear()
    }

    @Test
    fun `listing our tasks leaves the downloads of other libraries running`() {
        ShadowDownloads.running.add(33L)
        val module = RNBackgroundDownloaderModuleImpl(BridgeReactContext(ApplicationProvider.getApplicationContext()))

        var tasks: ReadableArray? = null
        module.getExistingDownloadTasks(PromiseImpl({ tasks = it[0] as ReadableArray }, { }))

        assertEquals(0, tasks?.size())
        assertEquals(setOf(33L), ShadowDownloads.running)
    }
}
