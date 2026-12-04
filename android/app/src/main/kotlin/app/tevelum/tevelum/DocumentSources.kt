package app.tevelum.tevelum

import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.net.Uri
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.MediaController
import android.widget.VideoView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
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
    private var videoPreview: AlertDialog? = null
    private var exportPicker: Pair<MethodChannel.Result, List<String>>? = null

    init {
        channel.setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "cacheAvailableBytes") {
            dispatch(result) { StatFs(activity.cacheDir.path).availableBytes }
            return
        }
        if (call.method == "previewVideo") {
            previewVideo(call, result)
            return
        }
        if (call.method == "exportFiles") {
            pickExport(call, result)
            return
        }
        if (call.method == "pickSources") {
            if (picker != null || exportPicker != null || videoPreview != null) {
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

    private fun previewVideo(call: MethodCall, result: MethodChannel.Result) {
        if (videoPreview != null || picker != null || exportPicker != null) {
            result.error("busy", null, null)
            return
        }
        val file = runCatching { stagedFile(requireNotNull(call.argument<String>("path"))) }
            .getOrElse {
                result.error("ioFailure", null, null)
                return
            }
        val video = VideoView(activity)
        val controls = MediaController(activity)
        controls.setAnchorView(video)
        video.setMediaController(controls)
        val frame = FrameLayout(activity)
        val height = (activity.resources.displayMetrics.heightPixels * 0.45).toInt()
        frame.addView(video, FrameLayout.LayoutParams(-1, height))
        val dialog = AlertDialog.Builder(activity)
            .setView(frame)
            .setPositiveButton("Schließen", null)
            .create()
        videoPreview = dialog
        var playable = true
        video.setOnErrorListener { _, _, _ ->
            playable = false
            dialog.dismiss()
            true
        }
        dialog.setOnDismissListener {
            controls.hide()
            video.stopPlayback()
            videoPreview = null
            result.success(playable)
        }
        dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        dialog.show()
        video.setVideoURI(Uri.fromFile(file))
        video.start()
    }

    private fun stagedFile(path: String): File {
        val original = File(path)
        val file = original.canonicalFile
        val stage = requireNotNull(file.parentFile)
        require(file == original && file.isFile && stage.parentFile == activity.cacheDir.canonicalFile)
        require(stage.name.startsWith("tvl-stage-"))
        return file
    }

    private fun pickExport(call: MethodCall, result: MethodChannel.Result) {
        if (picker != null || exportPicker != null || videoPreview != null) {
            result.error("busy", null, null)
            return
        }
        val raw = call.argument<List<*>>("paths")
        if (raw.isNullOrEmpty() || raw.size > maxSources || raw.any { it !is String }) {
            result.error("ioFailure", null, null)
            return
        }
        val paths = raw.filterIsInstance<String>()
        exportPicker = result to paths
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                .addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, exportRequestCode)
        } catch (_: RuntimeException) {
            exportPicker = null
            result.error("ioFailure", null, null)
        }
    }

    private fun exportFiles(tree: Uri, paths: List<String>): Boolean {
        require(tree.scheme == "content" && DocumentsContract.isTreeUri(tree))
        val files = paths.map(::stagedFile)
        val stage = files.first().parentFile
        require(files.toSet().size == files.size && files.all { it.parentFile == stage })
        val target = DocumentsContract.buildDocumentUriUsingTree(
            tree, DocumentsContract.getTreeDocumentId(tree),
        )
        val resolver = activity.contentResolver
        val created = mutableListOf<Uri>()
        var finished = false
        try {
            val parent = if (files.size > 1) {
                val manifest = files.last().name
                require(Regex("^[0-9a-f]{32}[.]tvlm$").matches(manifest))
                require(files.dropLast(1).all { it.name.startsWith(manifest.substringBefore('.') + "_") })
                DocumentsContract.createDocument(
                    resolver, target, DocumentsContract.Document.MIME_TYPE_DIR,
                    "TVL-${manifest.substringBefore('.')}",
                )?.also(created::add) ?: error("Cannot create export directory")
            } else target
            for (file in files) {
                val document = DocumentsContract.createDocument(
                    resolver, parent, "application/octet-stream", file.name,
                )?.also(created::add) ?: error("Cannot create export document")
                resolver.openOutputStream(document, "w")?.use { output ->
                    file.inputStream().use { input -> input.copyTo(output, 64 * 1024) }
                    output.flush()
                } ?: error("Cannot write export document")
            }
            finished = true
            return true
        } finally {
            if (!finished) {
                for (document in created.asReversed()) {
                    runCatching { DocumentsContract.deleteDocument(resolver, document) }
                }
            }
        }
    }

    fun onResult(code: Int, outcome: Int, data: Intent?): Boolean {
        if (code == exportRequestCode) {
            val (result, paths) = exportPicker ?: return true
            exportPicker = null
            val tree = data?.data
            if (outcome != Activity.RESULT_OK || tree == null) {
                result.success(false)
            } else {
                dispatch(result) { exportFiles(tree, paths) }
            }
            return true
        }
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
        videoPreview?.dismiss()
        channel.setMethodCallHandler(null)
        picker?.error("unavailable", null, null)
        picker = null
        exportPicker?.first?.error("unavailable", null, null)
        exportPicker = null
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
        private const val exportRequestCode = 6208
        private const val maxChunk = 1024 * 1024
        private const val maxSources = 10000
    }
}
