package app.tevelum.tevelum

import android.content.Context
import android.content.Intent
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.util.AtomicFile
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.channels.FileLock
import java.nio.channels.OverlappingFileLockException
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    private var documents: DocumentSources? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val storage = PrivateStorage(applicationContext)
        documents = DocumentSources(this, messenger)
        MethodChannel(
            messenger,
            "app.tevelum/private_storage",
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        ).setMethodCallHandler(storage::handle)
    }
    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        documents?.close()
        documents = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    @Deprecated("Delegates to the Android SAF picker on FlutterActivity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (documents?.onResult(requestCode, resultCode, data) != true) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

}

private class StorageFailure(val code: String) : Exception()

private class PrivateStorage(private val context: Context) {
    private val leases = mutableMapOf<String, SessionLease>()

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            val response: Any? = when (call.method) {
                "secretRead" -> readSecret(recordId(call))
                "secretWrite" -> {
                    val value = call.argument<ByteArray>("value") ?: denied()
                    try {
                        if (call.argument<String>("access") != "deviceBound") unavailable()
                        writeSecret(recordId(call), value)
                    } finally {
                        value.fill(0)
                    }
                }
                "secretDelete" -> deleteSecret(recordId(call))
                "backupDirectory" -> directory(File(storageRoot(), "backups")).path
                "sessionAcquire" -> acquireSession(profileId(call))
                "sessionHasData" -> lease(call).hasData()
                "sessionPrepare" -> lease(call).prepare()
                "sessionRemove" -> lease(call).remove()
                "sessionRelease" -> {
                    val token = call.argument<String>("token") ?: denied()
                    val leased = leases.remove(token) ?: denied()
                    leased.release()
                }
                else -> {
                    result.notImplemented()
                    return
                }
            }
            result.success(if (response is Unit) null else response)
            if (response is ByteArray) response.fill(0)
        } catch (error: StorageFailure) {
            result.error(error.code, null, null)
        } catch (_: UserNotAuthenticatedException) {
            result.error("accessDenied", null, null)
        } catch (_: GeneralSecurityException) {
            result.error("accessDenied", null, null)
        } catch (_: SecurityException) {
            result.error("accessDenied", null, null)
        } catch (_: Exception) {
            result.error("unavailable", null, null)
        }
    }

    private fun recordId(call: MethodCall): String =
        call.argument<String>("id")?.takeIf(recordPattern::matches) ?: denied()

    private fun profileId(call: MethodCall): String =
        call.argument<String>("profileId")?.takeIf(profilePattern::matches) ?: denied()

    private fun storageRoot() = directory(File(context.noBackupFilesDir, "private-storage-v1"))

    private fun secrets() = directory(File(storageRoot(), "secrets"))

    private fun secretFile(root: File, id: String): AtomicFile {
        val file = File(root, id)
        for (candidate in listOf(file, File(root, "$id.new"), File(root, "$id.bak"))) {
            val mode = fileMode(candidate)
            if (mode != null && !OsConstants.S_ISREG(mode)) denied()
        }
        return AtomicFile(file)
    }

    private fun readSecret(id: String): ByteArray? = synchronized(secretMonitor) {
        val root = secrets()
        val file = secretFile(root, id)
        val envelope = try {
            file.openRead().use { input ->
                val size = input.channel.size()
                if (size < envelopeOverhead || size > envelopeOverhead + maxRecordBytes) denied()
                val bytes = ByteArray(size.toInt())
                java.io.DataInputStream(input).readFully(bytes)
                if (input.read() != -1) denied()
                bytes
            }
        } catch (error: FileNotFoundException) {
            val base = file.baseFile
            if (fileMode(base) != null || fileMode(File(root, "$id.bak")) != null) throw error
            return@synchronized null
        }
        try {
            if (envelope[0] != 1.toByte()) denied()
            val cipher = Cipher.getInstance(transformation)
            cipher.init(
                Cipher.DECRYPT_MODE,
                wrappingKey(root, allowCreation = false),
                GCMParameterSpec(128, envelope, 1, nonceBytes),
            )
            cipher.updateAAD(id.toByteArray(Charsets.US_ASCII))
            cipher.doFinal(envelope, 1 + nonceBytes, envelope.size - 1 - nonceBytes)
        } finally {
            envelope.fill(0)
        }
    }

    private fun writeSecret(id: String, value: ByteArray) = synchronized(secretMonitor) {
        if (value.isEmpty() || value.size > maxRecordBytes) denied()
        val root = secrets()
        val file = secretFile(root, id)
        val cipher = Cipher.getInstance(transformation)
        cipher.init(Cipher.ENCRYPT_MODE, wrappingKey(root, allowCreation = true))
        val nonce = cipher.iv
        if (nonce.size != nonceBytes) denied()
        cipher.updateAAD(id.toByteArray(Charsets.US_ASCII))
        val ciphertext = cipher.doFinal(value)
        try {
            val stream = file.startWrite()
            try {
                stream.write(1)
                stream.write(nonce)
                stream.write(ciphertext)
                stream.fd.sync()
                file.finishWrite(stream)
                // AtomicFile can log rename errors without throwing.
                if (fileMode(File(root, "$id.new")) != null ||
                    fileMode(file.baseFile) == null
                ) unavailable()
                fsyncDirectory(root)
            } catch (error: Exception) {
                file.failWrite(stream)
                throw error
            }
        } finally {
            ciphertext.fill(0)
        }
    }

    private fun deleteSecret(id: String) = synchronized(secretMonitor) {
        val root = secrets()
        val file = secretFile(root, id)
        file.delete()
        for (name in listOf(id, "$id.new", "$id.bak")) {
            if (fileMode(File(root, name)) != null) unavailable()
        }
        fsyncDirectory(root)
    }

    private fun wrappingKey(root: File, allowCreation: Boolean): SecretKey {
        val keystore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = keystore.getKey(keyAlias, null)
        if (existing != null) return existing as? SecretKey ?: denied()
        if (!allowCreation || (root.list()?.isNotEmpty() ?: unavailable())) denied()
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(
                keyAlias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .setUserAuthenticationRequired(false)
                .build(),
        )
        return generator.generateKey()
    }

    private fun acquireSession(id: String): Map<String, String> {
        val root = storageRoot()
        val lockRoot = directory(File(root, "leases"))
        val lockFile = File(lockRoot, id)
        val mode = fileMode(lockFile)
        if (mode != null && !OsConstants.S_ISREG(mode)) denied()
        val handle = RandomAccessFile(lockFile, "rw")
        val lock = try {
            handle.channel.tryLock() ?: throw StorageFailure("sessionInUse")
        } catch (_: OverlappingFileLockException) {
            handle.close()
            throw StorageFailure("sessionInUse")
        } catch (error: Exception) {
            handle.close()
            throw error
        }
        try {
            val sessionRoot = directory(File(root, "sessions"))
            val leased = SessionLease(File(sessionRoot, id), handle, lock)
            val token = UUID.randomUUID().toString()
            leases[token] = leased
            return mapOf(
                "token" to token,
                "databaseDirectory" to leased.database.path,
                "filesDirectory" to leased.files.path,
            )
        } catch (error: Exception) {
            handle.close()
            throw error
        }
    }

    private fun lease(call: MethodCall): SessionLease =
        leases[call.argument<String>("token")] ?: denied()

    private companion object {
        val secretMonitor = Any()
        val recordPattern = Regex("(telegramProfile|telegramDatabase|vaultQuickAccess)\\.[0-9a-f]{32}")
        val profilePattern = Regex("[0-9a-f]{32}")
        const val keyAlias = "app.tevelum.private-storage.v1"
        const val transformation = "AES/GCM/NoPadding"
        const val nonceBytes = 12
        const val envelopeOverhead = 1 + nonceBytes + 16
        const val maxRecordBytes = 4096
    }
}

private class SessionLease(
    private val root: File,
    private val handle: RandomAccessFile,
    private val lock: FileLock,
) {
    val database = File(root, "database")
    val files = File(root, "files")

    fun hasData(): Boolean {
        if (fileMode(root) == null) return false
        requireDirectory(root)
        return (root.list() ?: unavailable()).isNotEmpty()
    }

    fun prepare() {
        directory(root)
        directory(database)
        directory(files)
        fsyncDirectory(root)
    }

    fun remove() {
        removeTree(root)
        fsyncDirectory(root.parentFile ?: unavailable())
    }

    fun release() {
        try {
            lock.release()
        } finally {
            handle.close()
        }
    }
}

private fun fileMode(file: File): Int? =
    try {
        Os.lstat(file.path).st_mode
    } catch (error: ErrnoException) {
        if (error.errno == OsConstants.ENOENT) null else throw error
    }

private fun directory(path: File): File {
    if (fileMode(path) == null) {
        if (!path.mkdir() && fileMode(path) == null) unavailable()
        fsyncDirectory(path.parentFile ?: unavailable())
    }
    requireDirectory(path)
    return path
}

private fun requireDirectory(path: File) {
    val mode = fileMode(path) ?: unavailable()
    if (!OsConstants.S_ISDIR(mode)) denied()
}

private fun fsyncDirectory(path: File) {
    val flags = OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or OsConstants.O_NONBLOCK
    val fd = Os.open(path.path, flags, 0)
    try {
        if (!OsConstants.S_ISDIR(Os.fstat(fd).st_mode)) denied()
        Os.fsync(fd)
    } finally {
        Os.close(fd)
    }
}

private fun removeTree(path: File) {
    val mode = fileMode(path) ?: return
    if (OsConstants.S_ISDIR(mode)) {
        for (child in path.listFiles() ?: unavailable()) removeTree(child)
    }
    if (!path.delete()) throw IOException()
}

private fun denied(): Nothing = throw StorageFailure("accessDenied")
private fun unavailable(): Nothing = throw StorageFailure("unavailable")
