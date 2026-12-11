package com.sathvik.transfer

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.hardware.usb.UsbAccessory
import android.hardware.usb.UsbManager
import android.os.ParcelFileDescriptor
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.BufferedReader
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStreamReader
import java.nio.ByteBuffer

object AoaTransport {
    const val ACTION_USB_PERMISSION = "com.sathvik.transfer.USB_ACCESSORY_PERMISSION"
    private val MAGIC = byteArrayOf('T'.code.toByte(), 'R'.code.toByte(), 'N'.code.toByte(), '1'.code.toByte())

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

                val ackLine = inputAck.readLine()
                    ?: throw IOException("No ACK received from Mac AOA bridge.")
                val ack = JSONObject(ackLine)
                if (!ack.optBoolean("ok", false)) {
                    return@withContext Result.failure(IOException(ack.optString("error", "AOA send failed")))
                }
                Result.success(ack.optInt("bytes", bodyBytes.size))
            }
        } catch (e: Exception) {
            Result.failure(IOException("USB AOA error: ${e.message}", e))
        }
    }
}
