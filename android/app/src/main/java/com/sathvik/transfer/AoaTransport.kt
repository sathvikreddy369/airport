package com.sathvik.transfer

import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.hardware.usb.UsbAccessory
import android.hardware.usb.UsbManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedReader
import java.io.ByteArrayOutputStream
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.InputStreamReader
import java.nio.ByteBuffer

object AoaTransport {
    const val ACTION_USB_PERMISSION = "com.sathvik.transfer.USB_ACCESSORY_PERMISSION"
    private val MAGIC = byteArrayOf('T'.code.toByte(), 'R'.code.toByte(), 'N'.code.toByte(), '1'.code.toByte())
    private val usbMutex = Mutex()

    fun findAccessory(context: Context): UsbAccessory? {
        val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager ?: return null
        val list = manager.accessoryList ?: return null
        return list.firstOrNull {
            it.manufacturer == "Transfer" && it.model == "MacHost"
        } ?: list.firstOrNull()
    }

    fun hasPermission(context: Context, accessory: UsbAccessory): Boolean {
        val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager ?: return false
        return manager.hasPermission(accessory)
    }

    fun requestPermission(context: Context, accessory: UsbAccessory) {
        val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager ?: return
        val pi = PendingIntent.getBroadcast(
            context,
            0,
            Intent(ACTION_USB_PERMISSION).setPackage(context.packageName),
            PendingIntent.FLAG_MUTABLE
        )
        manager.requestPermission(accessory, pi)
    }

    suspend fun sendFile(
        context: Context,
        accessory: UsbAccessory,
        paired: PairedMac,
        file: PickedFile,
        transferId: String? = null,
        onProgress: (bytesSent: Long, totalBytes: Long?) -> Unit,
        onPfdOpened: (ParcelFileDescriptor) -> Unit = {},
    ): Result<UploadResult> = withContext(Dispatchers.IO) {
        val knownSize = file.sizeBytes
            ?: return@withContext Result.failure(IOException("USB AOA requires a known file size."))

        val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager
            ?: return@withContext Result.failure(IOException("UsbManager unavailable."))

        try {
            usbMutex.withLock {
            val pfd = manager.openAccessory(accessory)
                ?: return@withContext Result.failure(IOException("Could not open USB accessory."))
            onPfdOpened(pfd)

            pfd.use { fd ->
                val out = FileOutputStream(fd.fileDescriptor)
                val inputAck = BufferedReader(InputStreamReader(FileInputStream(fd.fileDescriptor), Charsets.UTF_8))

                val metaBytes = JSONObject().apply {
                    put("token", paired.deviceToken)
                    put("filename", file.name)
                    if (!transferId.isNullOrBlank()) put("transferId", transferId)
                    if (!file.relativePath.isNullOrBlank()) put("relativePath", file.relativePath)
                }.toString().toByteArray(Charsets.UTF_8)

                val header = ByteBuffer.allocate(9 + metaBytes.size + 8).apply {
                    put(MAGIC)
                    put(1.toByte()) // KIND_FILE
                    putInt(metaBytes.size)
                    put(metaBytes)
                    putLong(knownSize)
                }.array()
                out.write(header)

                val stream = context.contentResolver.openInputStream(file.uri)
                    ?: throw IOException("Android lost access to this shared file. Please select it again.")

                stream.use { inStream ->
                    val buf = ByteArray(32 * 1024)
                    var sent = 0L
                    var lastReport = 0L
                    onProgress(0L, knownSize)
                    while (true) {
                        val read = inStream.read(buf)
                        if (read == -1) break
                        out.write(buf, 0, read)
                        sent += read
                        if (sent - lastReport >= 64 * 1024) {
                            onProgress(sent, knownSize)
                            lastReport = sent
                        }
                    }
                    out.flush()
                    onProgress(sent, knownSize)
                }

                val ackLine = readAckWithTimeout(fd, inputAck, 20_000L)
                    ?: throw IOException("Timed out waiting for Mac acknowledgment. Tap Send Again.")
                val ack = JSONObject(ackLine)
                if (!ack.optBoolean("ok", false)) {
                    return@withContext Result.failure(IOException(ack.optString("error", "AOA upload failed")))
                }
                Result.success(
                    UploadResult(
                        filename = ack.optString("filename", file.name),
                        bytes = ack.optLong("bytes", knownSize),
                    )
                )
            }
            }
        } catch (e: Exception) {
            Result.failure(IOException("USB AOA error: ${e.message}", e))
        }
    }

    private suspend fun readAckWithTimeout(
        pfd: ParcelFileDescriptor,
        reader: BufferedReader,
        timeoutMs: Long,
    ): String? = coroutineScope {
        val watchdog = launch {
            delay(timeoutMs)
            runCatching { pfd.close() }
        }
        try {
            reader.readLine()
        } finally {
            watchdog.cancel()
        }
    }

    suspend fun sendText(
        context: Context,
        accessory: UsbAccessory,
        paired: PairedMac,
        text: String,
        title: String?,
        messageId: String? = null,
    ): Result<Int> = withContext(Dispatchers.IO) {
        val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager
            ?: return@withContext Result.failure(IOException("UsbManager unavailable."))

        try {
            usbMutex.withLock {
            val pfd = manager.openAccessory(accessory)
                ?: return@withContext Result.failure(IOException("Could not open USB accessory."))

            pfd.use { fd ->
                val out = FileOutputStream(fd.fileDescriptor)
                val inputAck = BufferedReader(InputStreamReader(FileInputStream(fd.fileDescriptor), Charsets.UTF_8))

                val metaBytes = JSONObject().apply {
                    put("token", paired.deviceToken)
                    if (!title.isNullOrBlank()) put("title", title)
                    if (!messageId.isNullOrBlank()) put("messageId", messageId)
                }.toString().toByteArray(Charsets.UTF_8)
                val bodyBytes = text.toByteArray(Charsets.UTF_8)

                val frame = ByteBuffer.allocate(9 + metaBytes.size + 8 + bodyBytes.size).apply {
                    put(MAGIC)
                    put(2.toByte()) // KIND_TEXT
                    putInt(metaBytes.size)
                    put(metaBytes)
                    putLong(bodyBytes.size.toLong())
                    put(bodyBytes)
                }.array()
                out.write(frame)
                out.flush()

                val ackLine = readAckWithTimeout(fd, inputAck, 5_000L)
                    ?: throw IOException("No ACK received from Mac AOA bridge.")
                val ack = JSONObject(ackLine)
                if (!ack.optBoolean("ok", false)) {
                    return@withContext Result.failure(IOException(ack.optString("error", "AOA send failed")))
                }
                Result.success(ack.optInt("bytes", bodyBytes.size))
            }
            }
        } catch (e: Exception) {
            Result.failure(IOException("USB AOA error: ${e.message}", e))
        }
    }

    private suspend fun readLineRawWithTimeout(
        pfd: ParcelFileDescriptor,
        input: InputStream,
        timeoutMs: Long,
        maxBytes: Int = 256 * 1024,
    ): String? = coroutineScope {
        val watchdog = launch {
            delay(timeoutMs)
            runCatching { pfd.close() }
        }
        try {
            readLineRaw(input, maxBytes)
        } finally {
            watchdog.cancel()
        }
    }

    private fun readLineRaw(input: InputStream, maxBytes: Int = 256 * 1024): String? {
        val out = ByteArrayOutputStream()
        while (out.size() < maxBytes) {
            val b = input.read()
            if (b == -1) return if (out.size() > 0) out.toString("UTF-8") else null
            if (b == '\n'.code) break
            if (b != '\r'.code) out.write(b)
        }
        return out.toString("UTF-8")
    }

    private fun buildControlFrame(kind: Byte, meta: JSONObject): ByteArray {
        val metaBytes = meta.toString().toByteArray(Charsets.UTF_8)
        return ByteBuffer.allocate(9 + metaBytes.size + 8).apply {
            put(MAGIC)
            put(kind)
            putInt(metaBytes.size)
            put(metaBytes)
            putLong(0L)
        }.array()
    }

    suspend fun fetchOutbox(
        context: Context,
        accessory: UsbAccessory,
        paired: PairedMac,
        nonBlocking: Boolean = false,
    ): Result<List<MacOutboxItem>> = withContext(Dispatchers.IO) {
        val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager
            ?: return@withContext Result.failure(IOException("UsbManager unavailable."))
        if (nonBlocking && !usbMutex.tryLock()) {
            return@withContext Result.failure(IOException("USB busy"))
        }
        if (!nonBlocking) usbMutex.lock()
        try {
            val pfd = manager.openAccessory(accessory)
                ?: return@withContext Result.failure(IOException("Could not open USB accessory."))
            pfd.use { fd ->
                val out = FileOutputStream(fd.fileDescriptor)
                val input = BufferedInputStream(FileInputStream(fd.fileDescriptor), 32 * 1024)
                out.write(buildControlFrame(3.toByte(), JSONObject().put("token", paired.deviceToken)))
                out.flush()

                val line = readLineRawWithTimeout(fd, input, 3_000L)
                    ?: return@withContext Result.failure(IOException("Timed out waiting for USB outbox"))
                val json = JSONObject(line)
                if (!json.optBoolean("ok", false)) {
                    return@withContext Result.failure(IOException(json.optString("error", "USB outbox failed")))
                }
                val arr = json.optJSONArray("items")
                val list = mutableListOf<MacOutboxItem>()
                if (arr != null) {
                    for (i in 0 until arr.length()) {
                        val obj = arr.getJSONObject(i)
                        list.add(
                            MacOutboxItem(
                                id = obj.getString("id"),
                                type = obj.getString("type"),
                                filename = obj.optString("filename").takeIf { it.isNotEmpty() && it != "null" },
                                text = obj.optString("text").takeIf { it.isNotEmpty() && it != "null" },
                                bytes = obj.optLong("bytes", 0L),
                                delivered = obj.optBoolean("delivered", false),
                                relativePath = obj.optString("relativePath").takeIf { it.isNotEmpty() && it != "null" },
                            )
                        )
                    }
                }
                Result.success(list)
            }
        } catch (e: Exception) {
            Result.failure(IOException("USB outbox error: ${e.message}", e))
        } finally {
            usbMutex.unlock()
        }
    }

    suspend fun downloadOutboxFile(
        context: Context,
        accessory: UsbAccessory,
        paired: PairedMac,
        item: MacOutboxItem,
        saveDestination: SaveDestination = SaveDestination.DownloadsTransfer,
        explicitTargetUri: Uri? = null,
        onProgress: (Long, Long) -> Unit,
    ): Result<DownloadedFileResult> = withContext(Dispatchers.IO) {
        val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager
            ?: return@withContext Result.failure(IOException("UsbManager unavailable."))
        usbMutex.withLock {
            try {
                val pfd = manager.openAccessory(accessory)
                    ?: return@withContext Result.failure(IOException("Could not open USB accessory."))
                var recordedUri: String? = null
                val name = item.filename ?: "mac-file-${System.currentTimeMillis()}"
                pfd.use { fd ->
                    val out = FileOutputStream(fd.fileDescriptor)
                    val rawIn = BufferedInputStream(FileInputStream(fd.fileDescriptor), 32 * 1024)
                    out.write(
                        buildControlFrame(
                            4.toByte(),
                            JSONObject().put("token", paired.deviceToken).put("id", item.id)
                        )
                    )
                    out.flush()

                    val line = readLineRawWithTimeout(fd, rawIn, 10_000L)
                        ?: return@withContext Result.failure(IOException("Timed out waiting for USB file header"))
                    val header = JSONObject(line)
                    if (!header.optBoolean("ok", false)) {
                        return@withContext Result.failure(IOException(header.optString("error", "USB download failed")))
                    }
                    val total = header.optLong("bytes", item.bytes).coerceAtLeast(0L)

                    val resolver = context.contentResolver
                    val isMediaStore = explicitTargetUri == null
                    val uri = explicitTargetUri ?: run {
                        val baseRelDir = if (saveDestination == SaveDestination.DownloadsRoot) {
                            Environment.DIRECTORY_DOWNLOADS
                        } else {
                            "${Environment.DIRECTORY_DOWNLOADS}/Transfer"
                        }
                        val subDir = item.relativePath
                            ?.split("/")
                            ?.dropLast(1)
                            ?.filter { it.isNotBlank() && it != "." && it != ".." }
                            ?.joinToString("/")
                        val relDir = if (!subDir.isNullOrEmpty()) "$baseRelDir/$subDir" else baseRelDir
                        val values = ContentValues().apply {
                            put(MediaStore.Downloads.DISPLAY_NAME, name)
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                put(MediaStore.Downloads.RELATIVE_PATH, relDir)
                                put(MediaStore.Downloads.IS_PENDING, 1)
                            }
                        }
                        resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                            ?: return@withContext Result.failure(IOException("Could not create file in Downloads"))
                    }
                    if (isMediaStore) recordedUri = uri.toString()

                    try {
                        resolver.openOutputStream(uri)?.use { destOut ->
                            val buf = ByteArray(32 * 1024)
                            var remaining = total
                            var received = 0L
                            var lastReport = 0L
                            onProgress(0L, total)
                            while (remaining > 0L) {
                                val toRead = minOf(buf.size.toLong(), remaining).toInt()
                                val r = rawIn.read(buf, 0, toRead)
                                if (r <= 0) throw IOException("USB stream interrupted")
                                destOut.write(buf, 0, r)
                                received += r
                                remaining -= r
                                if (received - lastReport >= 64 * 1024) {
                                    onProgress(received, total)
                                    lastReport = received
                                }
                            }
                            destOut.flush()
                            onProgress(received, total)
                        } ?: throw IOException("Failed to open output stream")

                        if (isMediaStore && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            resolver.update(
                                uri,
                                ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) },
                                null,
                                null
                            )
                        }
                    } catch (e: Exception) {
                        resolver.delete(uri, null, null)
                        throw e
                    }

                    // Send ACK over USB
                    out.write(
                        buildControlFrame(
                            5.toByte(),
                            JSONObject().put("token", paired.deviceToken).put("id", item.id)
                        )
                    )
                    out.flush()
                    readLineRawWithTimeout(fd, rawIn, 3_000L)
                }
                Result.success(DownloadedFileResult(filename = name, savedUri = recordedUri))
            } catch (e: Exception) {
                Result.failure(IOException("USB download error: ${e.message}", e))
            }
        }
    }

    suspend fun ackOutboxItem(
        context: Context,
        accessory: UsbAccessory,
        paired: PairedMac,
        id: String,
    ) = withContext(Dispatchers.IO) {
        runCatching {
            val manager = context.getSystemService(Context.USB_SERVICE) as? UsbManager ?: return@runCatching
            usbMutex.withLock {
                val pfd = manager.openAccessory(accessory) ?: return@withLock
                pfd.use { fd ->
                    val out = FileOutputStream(fd.fileDescriptor)
                    val input = BufferedInputStream(FileInputStream(fd.fileDescriptor), 4096)
                    out.write(buildControlFrame(5.toByte(), JSONObject().put("token", paired.deviceToken).put("id", id)))
                    out.flush()
                    readLineRawWithTimeout(fd, input, 3_000L)
                }
            }
        }
    }
}
