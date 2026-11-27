package app.tevelum.tevelum

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.InputStream
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/** Keeps Android SAF access in the native process and reads at most one TVL block. */
internal class DocumentSources(
    private val activity: Activity,
    messenger: BinaryMessenger,
) {
    private data class Source(
        val uri: Uri,
        val name: String,
        val length: Long,
        var input: InputStream? = null,
    )

    private val channel = MethodChannel(
        messenger,
        "app.tevelum/document_sources",
        StandardMethodCodec.INSTANCE,
    )
    private val worker = Executors.newSingleThreadExecutor()
    private val sources = mutableMapOf<String, Source>()
    private var picker: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "pickSources") {
            if (picker != null) {
                result.error("busy", null, null)
                return
            }
            picker = result
            try {
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    .setType("*/*")
                    .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, call.argument<Boolean>("multiple") == true)
                @Suppress("DEPRECATION")
                activity.startActivityForResult(intent, requestCode)
            } catch (_: RuntimeException) {
                picker = null
                result.error("ioFailure", null, null)
            }
            return
        }
        dispatch(result) {
            val token = call.argument<String>("token") ?: error("Invalid source handle")
            val source = sources[token] ?: error("Closed source")
            when (call.method) {
                "read" -> {
                    val limit = call.argument<Int>("maxBytes") ?: error("Missing bound")
                    require(limit in 1..maxChunk)
                    val input =
                        source.input ?: activity.contentResolver.openInputStream(source.uri)
                            ?.also { source.input = it }
                            ?: error("Unreadable source")
                    val bytes = ByteArray(limit)
                    val count = input.read(bytes)
                    when {
                        count < 0 -> ByteArray(0)
                        count == 0 -> error("Incomplete read")
                        count == bytes.size -> bytes
                        else -> bytes.copyOf(count)
                    }
                }
                "rewind" -> {
                    val input = source.input
                    source.input = null
                    input?.close()
                    null
                }
                "close" -> {
                    sources.remove(token)
                    source.input?.close()
                    null
                }
                else -> error("Unknown document source operation")
            }
        }
    }

    fun onResult(code: Int, outcome: Int, data: Intent?): Boolean {
        if (code != requestCode) return false
        val result = picker ?: return true
        picker = null
        if (outcome != Activity.RESULT_OK || data == null) {
            result.success(emptyList<Any>())
            return true
        }
        val uris = LinkedHashSet<Uri>()
        data.data?.let(uris::add)
        data.clipData?.let { clip ->
            if (clip.itemCount > maxSources) {
                result.error("limitExceeded", null, null)
                return true
            }
            repeat(clip.itemCount) { index ->
                clip.getItemAt(index).uri?.let(uris::add)
            }
        }
        dispatch(result) {
            if (sources.size > maxSources - uris.size) error("Too many open sources")
            val selected = uris.map { uri -> UUID.randomUUID().toString() to describe(uri) }
            for ((key, source) in selected) sources[key] = source
            selected.map { (key, source) ->
                mapOf("token" to key, "name" to source.name, "size" to source.length)
            }
        }
        return true
    }

    private fun describe(uri: Uri): Source {
        require(uri.scheme == "content")
        val resolver = activity.contentResolver
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return resolver.query(uri, columns, null, null, null)?.use { cursor ->
            check(cursor.moveToFirst())
            val name = cursor.getString(cursor.getColumnIndexOrThrow(OpenableColumns.DISPLAY_NAME))
            val index = cursor.getColumnIndexOrThrow(OpenableColumns.SIZE)
            require(!cursor.isNull(index))
            val length = cursor.getLong(index)
            require(!name.isNullOrEmpty() && length >= 0)
            Source(uri, name, length)
        } ?: error("Provider did not report source metadata")
    }

    private fun dispatch(result: MethodChannel.Result, work: () -> Any?) {
        try {
            worker.execute {
                try {
                    result.success(work())
                } catch (_: Exception) {
                    result.error("ioFailure", null, null)
                }
            }
        } catch (_: RejectedExecutionException) {
            result.error("ioFailure", null, null)
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
        picker?.error("unavailable", null, null)
        picker = null
        worker.execute {
            for (source in sources.values) {
                runCatching { source.input?.close() }
            }
            sources.clear()
        }
        worker.shutdown()
    }

    companion object {
        private const val requestCode = 6207
        private const val maxChunk = 1024 * 1024
        private const val maxSources = 10000
    }
}
