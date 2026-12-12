package com.sathvik.transfer

import android.content.Context
import android.net.Uri
import android.os.ParcelFileDescriptor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import okhttp3.Call
import java.util.UUID

enum class QueueStatus {
    Queued,
    Sending,
    Sent,
    Failed,
    Cancelled,
}

sealed class QueuePayload {
    data class File(val file: PickedFile) : QueuePayload()
    data class Text(val text: String, val title: String?) : QueuePayload()
}

data class QueueItem(
    val id: String = UUID.randomUUID().toString(),
    val displayTitle: String,
    val payload: QueuePayload,
    val status: QueueStatus = QueueStatus.Queued,
    val bytesSent: Long = 0L,
    val totalBytes: Long? = null,
    val speedBytesPerSec: Long? = null,
    val etaSeconds: Long? = null,
    val fallbackReason: String? = null,
    val detail: String? = null,
    val accessLost: Boolean = false,
)

class TransferQueue(
    private val appContext: Context,
    private val getPairedMac: () -> PairedMac?,
    private val getSettings: () -> AppSettings = { AppSettings() },
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val _items = MutableStateFlow<List<QueueItem>>(emptyList())
    val items: StateFlow<List<QueueItem>> = _items.asStateFlow()

    private var activeCall: Call? = null
    private var activePfd: ParcelFileDescriptor? = null
    private var workerRunning = false

    fun enqueueFolderFiles(files: List<PickedFile>) {
        if (files.isEmpty()) return
        val newItems = files.map { meta ->
            QueueItem(
                displayTitle = meta.relativePath ?: meta.name,
                payload = QueuePayload.File(meta),
                totalBytes = meta.sizeBytes,
            )
        }
        _items.update { it + newItems }
        kickWorker()
    }

    fun enqueueFiles(uris: List<Uri>) {
        if (uris.isEmpty()) return
        scope.launch {
            val newItems = uris.map { uri ->
                val meta = TransferClient.queryFileMeta(appContext, uri)
                QueueItem(
                    displayTitle = meta.name,
                    payload = QueuePayload.File(meta),
                    totalBytes = meta.sizeBytes,
                )
            }
            _items.update { it + newItems }
            kickWorker()
        }
    }

    fun enqueueText(text: String, title: String? = null) {
        val clean = text.trim()
        if (clean.isEmpty()) return
        val item = QueueItem(
            displayTitle = title?.takeIf { it.isNotBlank() } ?: clean.take(60),
            payload = QueuePayload.Text(clean, title),
            totalBytes = clean.toByteArray(Charsets.UTF_8).size.toLong(),
        )
        _items.update { it + item }
        kickWorker()
    }

    fun cancel(id: String) {
        val target = _items.value.find { it.id == id } ?: return
        if (target.status == QueueStatus.Sending) {
            activeCall?.cancel()
            runCatching { activePfd?.close() }
            activePfd = null
            updateItem(id) {
                it.copy(status = QueueStatus.Cancelled, bytesSent = 0L, detail = "Cancelled")
            }
        } else if (target.status == QueueStatus.Queued) {
            updateItem(id) {
                it.copy(status = QueueStatus.Cancelled, bytesSent = 0L, detail = "Cancelled")
            }
        }
    }

    fun retry(id: String) {
        updateItem(id) {
            if (it.status == QueueStatus.Failed || it.status == QueueStatus.Cancelled) {
                it.copy(status = QueueStatus.Queued, bytesSent = 0L, detail = null, accessLost = false)
            } else {
                it
            }
        }
        kickWorker()
    }

    fun retryAllFailed() {
        _items.update { list ->
            list.map {
                if (it.status == QueueStatus.Failed && !it.accessLost) {
                    it.copy(status = QueueStatus.Queued, bytesSent = 0L, detail = null)
                } else {
                    it
                }
            }
        }
        kickWorker()
    }

    fun replaceFileAndRetry(id: String, newUri: Uri) {
        scope.launch {
            val meta = TransferClient.queryFileMeta(appContext, newUri)
            updateItem(id) {
                it.copy(
                    displayTitle = meta.name,
                    payload = QueuePayload.File(meta),
                    status = QueueStatus.Queued,
                    bytesSent = 0L,
                    totalBytes = meta.sizeBytes,
                    detail = null,
                    accessLost = false,
                )
            }
            kickWorker()
        }
    }

    fun clearFinished() {
        _items.update { list ->
            list.filter { it.status == QueueStatus.Queued || it.status == QueueStatus.Sending }
        }
    }

    @Synchronized
    private fun kickWorker() {
        if (workerRunning) return
        workerRunning = true
        scope.launch {
            try {
                while (true) {
                    val next = _items.value.firstOrNull { it.status == QueueStatus.Queued } ?: break
                    val paired = getPairedMac()
                    if (paired == null) {
                        updateItem(next.id) {
                            it.copy(
                                status = QueueStatus.Failed,
                                bytesSent = 0L,
                                detail = "Transfer failed: Pair with your Mac first."
                            )
                        }
                        continue
                    }

                    updateItem(next.id) {
                        it.copy(
                            status = QueueStatus.Sending,
                            bytesSent = 0L,
                            speedBytesPerSec = null,
                            etaSeconds = null,
                            fallbackReason = null,
                            detail = null,
                            accessLost = false,
                        )
                    }

                    val settings = getSettings()
                    val rawAccessory = AoaTransport.findAccessory(appContext)
                    val usbAccessory = if (settings.preferUsbAoa) {
                        rawAccessory?.takeIf { AoaTransport.hasPermission(appContext, it) }
                    } else {
                        null
                    }

                    var lastSampleMs = System.currentTimeMillis()
                    var lastSampleBytes = 0L
                    var smoothedBps = 0.0
                    fun reportProgress(sent: Long, total: Long?) {
                        val now = System.currentTimeMillis()
                        val dtMs = now - lastSampleMs
                        var speedOut: Long? = null
                        var etaOut: Long? = null
                        if (dtMs >= 350L && sent >= lastSampleBytes) {
                            val instantBps = ((sent - lastSampleBytes) * 1000.0) / dtMs.toDouble()
                            smoothedBps = if (smoothedBps <= 0.0) instantBps else (0.35 * instantBps + 0.65 * smoothedBps)
                            lastSampleMs = now
                            lastSampleBytes = sent
                        }
                        if (smoothedBps > 1024.0) {
                            speedOut = smoothedBps.toLong()
                            if (total != null && total > sent) {
                                etaOut = ((total - sent) / smoothedBps).toLong().coerceAtLeast(1L)
                            }
                        }
                        updateItem(next.id) {
                            if (it.status == QueueStatus.Sending) {
                                it.copy(
                                    bytesSent = sent,
                                    totalBytes = total ?: it.totalBytes,
                                    speedBytesPerSec = speedOut ?: it.speedBytesPerSec,
                                    etaSeconds = etaOut ?: it.etaSeconds,
                                )
                            } else {
                                it
                            }
                        }
                    }

                    when (val payload = next.payload) {
                        is QueuePayload.File -> {
                            var usedUsb = false
                            var res: Result<UploadResult>? = null
                            var fallbackMsg: String? = null
                            if (!settings.preferUsbAoa) {
                                fallbackMsg = "Using Wi-Fi HTTPS (USB AOA turned off in Settings)"
                            } else if (rawAccessory == null) {
                                fallbackMsg = "Using Wi-Fi HTTPS (no USB cable connected)"
                            } else if (usbAccessory == null) {
                                fallbackMsg = "Using Wi-Fi HTTPS (grant USB permission for wired speed)"
                            } else if (payload.file.sizeBytes == null) {
                                fallbackMsg = "Using Wi-Fi HTTPS (unknown file size for USB)"
                            }

                            if (usbAccessory != null && payload.file.sizeBytes != null) {
                                val usbRes = AoaTransport.sendFile(
                                    context = appContext,
                                    accessory = usbAccessory,
                                    paired = paired,
                                    file = payload.file,
                                    transferId = next.id,
                                    onProgress = { sent, total -> reportProgress(sent, total) },
                                    onPfdOpened = { pfd -> activePfd = pfd }
                                )
                                activePfd = null
                                if (usbRes.isSuccess) {
                                    usedUsb = true
                                    res = usbRes
                                    fallbackMsg = null
                                } else {
                                    val reason = usbRes.exceptionOrNull()?.message?.take(60) ?: "USB unavailable"
                                    fallbackMsg = "Switched to Wi-Fi HTTPS ($reason)"
                                    lastSampleMs = System.currentTimeMillis()
                                    lastSampleBytes = 0L
                                    smoothedBps = 0.0
                                }
                            }
                            if (res == null) {
                                updateItem(next.id) { it.copy(fallbackReason = fallbackMsg) }
                                res = TransferClient.sendFile(
                                    context = appContext,
                                    paired = paired,
                                    file = payload.file,
                                    transferId = next.id,
                                    onProgress = { sent, total -> reportProgress(sent, total) },
                                    onCallCreated = { call -> activeCall = call }
                                )
                            }
                            activeCall = null
                            res.onSuccess { uploaded ->
                                val via = if (usedUsb) "USB" else "HTTPS"
                                updateItem(next.id) {
                                    it.copy(
                                        status = QueueStatus.Sent,
                                        bytesSent = uploaded.bytes,
                                        totalBytes = uploaded.bytes,
                                        speedBytesPerSec = null,
                                        etaSeconds = null,
                                        detail = "Delivered via $via as \"${uploaded.filename}\""
                                    )
                                }
                                if (settings.autoClearCompleted) {
                                    _items.update { list -> list.filterNot { it.id == next.id } }
                                }
                            }.onFailure { err ->
                                val currentStatus = _items.value.find { it.id == next.id }?.status
                                if (currentStatus != QueueStatus.Cancelled) {
                                    val msg = err.message ?: "Upload failed"
                                    val lost = msg.contains("lost access", ignoreCase = true)
                                    updateItem(next.id) {
                                        it.copy(
                                            status = QueueStatus.Failed,
                                            bytesSent = 0L,
                                            detail = "Transfer failed: $msg",
                                            accessLost = lost,
                                        )
                                    }
                                }
                            }
                        }

                        is QueuePayload.Text -> {
                            var usedUsb = false
                            var res: Result<Int>? = null
                            if (usbAccessory != null) {
                                val usbRes = AoaTransport.sendText(
                                    context = appContext,
                                    accessory = usbAccessory,
                                    paired = paired,
                                    text = payload.text,
                                    title = payload.title,
                                    messageId = next.id
                                )
                                if (usbRes.isSuccess) {
                                    usedUsb = true
                                    res = usbRes
                                }
                            }
                            if (res == null) {
                                res = TransferClient.sendText(
                                    paired = paired,
                                    text = payload.text,
                                    title = payload.title,
                                    messageId = next.id,
                                    onCallCreated = { call -> activeCall = call }
                                )
                            }
                            activeCall = null
                            res.onSuccess { bytes ->
                                val via = if (usedUsb) "USB" else "HTTPS"
                                updateItem(next.id) {
                                    it.copy(
                                        status = QueueStatus.Sent,
                                        bytesSent = bytes.toLong(),
                                        totalBytes = bytes.toLong(),
                                        detail = "Received via $via"
                                    )
                                }
                            }.onFailure { err ->
                                val currentStatus = _items.value.find { it.id == next.id }?.status
                                if (currentStatus != QueueStatus.Cancelled) {
                                    val msg = err.message ?: "Send failed"
                                    updateItem(next.id) {
                                        it.copy(
                                            status = QueueStatus.Failed,
                                            bytesSent = 0L,
                                            detail = "Transfer failed: $msg"
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            } finally {
                synchronized(this@TransferQueue) {
                    workerRunning = false
                }
            }
        }
    }

    private fun updateItem(id: String, transform: (QueueItem) -> QueueItem) {
        _items.update { list -> list.map { if (it.id == id) transform(it) else it } }
    }
}
