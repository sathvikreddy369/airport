package com.sathvik.transfer

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Log
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okio.BufferedSink
import org.json.JSONObject
import java.io.FileNotFoundException
import java.io.IOException
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.URLEncoder
import java.net.UnknownHostException
import javax.net.ssl.SSLHandshakeException

data class PairingPayload(
    val host: String,
    val port: Int,
    val fingerprint256: String,
    val secret: String,
)

data class HealthResult(
    val mode: String,
    val https: Boolean,
    val maxBytes: Long,
)

data class PickedFile(
    val uri: Uri,
    val name: String,
    val sizeBytes: Long?,
    val relativePath: String? = null,
)

data class UploadResult(
    val filename: String,
    val bytes: Long,
)

data class MacOutboxItem(
    val id: String,
    val type: String,
    val filename: String?,
    val text: String?,
    val bytes: Long,
    val delivered: Boolean,
    val relativePath: String? = null,
)

data class DownloadedFileResult(
    val filename: String,
    val savedUri: String?,
)

object TransferClient {
    private val octetStream = "application/octet-stream".toMediaType()
    private val jsonMediaType = "application/json; charset=utf-8".toMediaType()

    fun parsePairingUri(raw: String): PairingPayload? {
        val trimmed = raw.trim()
        val uri = runCatching { Uri.parse(trimmed) }.getOrNull() ?: return null
        if (uri.scheme != "transfer" || uri.host != "pair") return null

        val host = uri.getQueryParameter("host")?.trim().orEmpty()
        val port = uri.getQueryParameter("port")?.toIntOrNull() ?: 8765
        val fp = uri.getQueryParameter("fp")?.replace(":", "")?.trim()?.uppercase().orEmpty()
        val secret = uri.getQueryParameter("secret")?.trim().orEmpty()

        if (host.isEmpty() || port !in 1..65535 || fp.length != 64 || secret.isEmpty()) {
            return null
        }
        return PairingPayload(host = host, port = port, fingerprint256 = fp, secret = secret)
    }

    suspend fun pair(payload: PairingPayload): Result<PairedMac> = withContext(Dispatchers.IO) {
        val baseUrl = "https://${payload.host}:${payload.port}"
        val client = try {
            PinnedTls.clientFor(payload.fingerprint256)
        } catch (e: Exception) {
            return@withContext Result.failure(IllegalArgumentException(e.message ?: "Invalid fingerprint"))
        }

        val deviceName = "${Build.MANUFACTURER} ${Build.MODEL}".trim()
        val bodyJson = JSONObject().apply {
            put("secret", payload.secret)
            put("deviceName", deviceName)
        }.toString()

        val request = Request.Builder()
            .url("$baseUrl/v1/pair")
            .post(bodyJson.toRequestBody(jsonMediaType))
            .build()

        try {
            client.newCall(request).execute().use { response ->
                val respStr = response.body?.string().orEmpty()
                if (!response.isSuccessful) {
                    return@withContext Result.failure(
                        IOException("Pairing failed (HTTP ${response.code}): ${extractError(respStr)}")
                    )
                }
                val json = JSONObject(respStr)
                Result.success(
                    PairedMac(
                        host = payload.host,
                        port = payload.port,
                        fingerprint256 = payload.fingerprint256,
                        deviceId = json.getString("deviceId"),
                        deviceToken = json.getString("deviceToken"),
                        deviceName = json.optString("deviceName", deviceName),
                    )
                )
            }
        } catch (e: Exception) {
            Result.failure(IOException(formatNetworkError(baseUrl, e), e))
        }
    }

    suspend fun unpair(paired: PairedMac) = withContext(Dispatchers.IO) {
        runCatching {
            val client = PinnedTls.clientFor(paired.fingerprint256)
            val req = Request.Builder()
                .url("${paired.baseUrl()}/v1/unpair")
                .header("Authorization", "Bearer ${paired.deviceToken}")
                .post("{}".toRequestBody(jsonMediaType))
                .build()
            client.newCall(req).execute().close()
        }
    }

    suspend fun queryFileMeta(context: Context, uri: Uri): PickedFile = withContext(Dispatchers.IO) {
        var name: String? = null
        var size: Long? = null

        context.contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
            null,
            null,
            null
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (nameIdx >= 0 && !cursor.isNull(nameIdx)) {
                    name = cursor.getString(nameIdx)
                }
                val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                    val rawSize = cursor.getLong(sizeIdx)
                    if (rawSize >= 0L) size = rawSize
                }
            }
        }

        PickedFile(
            uri = uri,
            name = name?.takeIf { it.isNotBlank() } ?: "file-${System.currentTimeMillis()}",
            sizeBytes = size,
        )
    }

    suspend fun testHealth(paired: PairedMac): Result<HealthResult> = withContext(Dispatchers.IO) {
        val baseUrl = paired.baseUrl()
        val client = PinnedTls.clientFor(paired.fingerprint256)
        val request = Request.Builder().url("$baseUrl/health").get().build()

        try {
            client.newCall(request).execute().use { response ->
                val bodyStr = response.body?.string().orEmpty()
                if (!response.isSuccessful) {
                    return@withContext Result.failure(
                        IOException("Mac returned HTTP ${response.code}: ${extractError(bodyStr)}")
                    )
                }
                val json = JSONObject(bodyStr)
                Result.success(
                    HealthResult(
                        mode = json.optString("mode", "unknown"),
                        https = json.optBoolean("https", false),
                        maxBytes = json.optLong("maxBytes", -1L),
                    )
                )
            }
        } catch (e: Exception) {
            Result.failure(IOException(formatNetworkError(baseUrl, e), e))
        }
    }

    suspend fun sendFile(
        context: Context,
        paired: PairedMac,
        file: PickedFile,
        transferId: String? = null,
        onProgress: (bytesSent: Long, totalBytes: Long?) -> Unit,
        onCallCreated: (Call) -> Unit,
    ): Result<UploadResult> = withContext(Dispatchers.IO) {
        val baseUrl = paired.baseUrl()
        val client = PinnedTls.clientFor(paired.fingerprint256)
        val encodedFilename = URLEncoder.encode(file.name, "UTF-8").replace("+", "%20")

        val body = ContentUriRequestBody(
            context = context,
            uri = file.uri,
            knownLength = file.sizeBytes,
            onProgress = onProgress,
        )

        val requestBuilder = Request.Builder()
            .url("$baseUrl/v1/files")
            .header("Authorization", "Bearer ${paired.deviceToken}")
            .header("X-Filename", encodedFilename)
        if (!transferId.isNullOrBlank()) {
            requestBuilder.header("X-Transfer-Id", transferId)
        }
        if (!file.relativePath.isNullOrBlank()) {
            val encodedRel = URLEncoder.encode(file.relativePath, "UTF-8").replace("+", "%20")
            requestBuilder.header("X-Relative-Path", encodedRel)
        }
        val request = requestBuilder.post(body).build()

        val call = client.newCall(request)
        onCallCreated(call)

        try {
            call.execute().use { response ->
                val respText = response.body?.string().orEmpty()
                if (!response.isSuccessful) {
                    val detail = extractError(respText)
                    val message = when (response.code) {
                        401 -> "Device not authorized (HTTP 401). Re-pair with your Mac."
                        413 -> "File too large (HTTP 413): $detail"
                        else -> "Upload failed (HTTP ${response.code}): $detail"
                    }
                    return@withContext Result.failure(IOException(message))
                }
                val json = JSONObject(respText)
                Result.success(
                    UploadResult(
                        filename = json.optString("filename", file.name),
                        bytes = json.optLong("bytes", file.sizeBytes ?: 0L),
                    )
                )
            }
        } catch (e: Exception) {
            if (call.isCanceled()) {
                Result.failure(IOException("Transfer cancelled."))
            } else {
                Result.failure(IOException(formatNetworkError(baseUrl, e), e))
            }
        }
    }

    suspend fun fetchOutbox(paired: PairedMac): Result<List<MacOutboxItem>> = withContext(Dispatchers.IO) {
        val baseUrl = paired.baseUrl()
        val client = PinnedTls.clientFor(paired.fingerprint256)
        val request = Request.Builder()
            .url("$baseUrl/v1/outbox")
            .header("Authorization", "Bearer ${paired.deviceToken}")
            .get()
            .build()
        try {
            client.newCall(request).execute().use { response ->
                val bodyStr = response.body?.string().orEmpty()
                if (!response.isSuccessful) {
                    return@withContext Result.failure(
                        IOException("HTTP ${response.code}: ${extractError(bodyStr)}")
                    )
                }
                val arr = JSONObject(bodyStr).optJSONArray("items")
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
            Result.failure(IOException(formatNetworkError(baseUrl, e), e))
        }
    }

    suspend fun downloadOutboxFile(
        context: Context,
        paired: PairedMac,
        item: MacOutboxItem,
        saveDestination: SaveDestination = SaveDestination.DownloadsTransfer,
        explicitTargetUri: Uri? = null,
        onProgress: (Long, Long) -> Unit,
    ): Result<DownloadedFileResult> = withContext(Dispatchers.IO) {
        val baseUrl = paired.baseUrl()
        val client = PinnedTls.clientFor(paired.fingerprint256)
        val request = Request.Builder()
            .url("$baseUrl/v1/outbox/${item.id}/download")
            .header("Authorization", "Bearer ${paired.deviceToken}")
            .get()
            .build()

        val name = item.filename ?: "mac-file-${System.currentTimeMillis()}"
        try {
            var recordedUri: String? = null
            client.newCall(request).execute().use { response ->
                if (!response.isSuccessful) {
                    return@withContext Result.failure(IOException("Download failed (HTTP ${response.code})"))
                }
                val body = response.body ?: return@withContext Result.failure(IOException("Empty response body"))
                val total = body.contentLength().takeIf { it > 0 } ?: item.bytes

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
                    resolver.openOutputStream(uri)?.use { out ->
                        body.byteStream().use { input ->
                            val buf = ByteArray(32 * 1024)
                            var received = 0L
                            var lastReport = 0L
                            onProgress(0L, total)
                            while (true) {
                                val r = input.read(buf)
                                if (r == -1) break
                                out.write(buf, 0, r)
                                received += r
                                if (received - lastReport >= 64 * 1024) {
                                    onProgress(received, total)
                                    lastReport = received
                                }
                            }
                            out.flush()
                            onProgress(received, total)
                        }
                    } ?: throw IOException("Failed to open output stream")

                    if (isMediaStore && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        val publish = ContentValues().apply {
                            put(MediaStore.Downloads.IS_PENDING, 0)
                        }
                        resolver.update(uri, publish, null, null)
                    }
                } catch (e: Exception) {
                    resolver.delete(uri, null, null)
                    throw e
                }
            }
            ackOutboxItem(paired, item.id)
            Result.success(DownloadedFileResult(filename = name, savedUri = recordedUri))
        } catch (e: Exception) {
            Result.failure(IOException(formatNetworkError(baseUrl, e), e))
        }
    }

    suspend fun ackOutboxItem(paired: PairedMac, id: String) = withContext(Dispatchers.IO) {
        runCatching {
            val client = PinnedTls.clientFor(paired.fingerprint256)
            val req = Request.Builder()
                .url("${paired.baseUrl()}/v1/outbox/$id/ack")
                .header("Authorization", "Bearer ${paired.deviceToken}")
                .post("{}".toRequestBody(jsonMediaType))
                .build()
            client.newCall(req).execute().close()
        }
    }

    suspend fun sendText(
        paired: PairedMac,
        text: String,
        title: String?,
        messageId: String? = null,
        onCallCreated: (Call) -> Unit,
    ): Result<Int> = withContext(Dispatchers.IO) {
        val baseUrl = paired.baseUrl()
        val client = PinnedTls.clientFor(paired.fingerprint256)
        val jsonBody = JSONObject().apply {
            put("text", text)
            if (!title.isNullOrBlank()) put("title", title)
            if (!messageId.isNullOrBlank()) put("messageId", messageId)
        }.toString()

        val request = Request.Builder()
            .url("$baseUrl/v1/text")
            .header("Authorization", "Bearer ${paired.deviceToken}")
            .post(jsonBody.toRequestBody(jsonMediaType))
            .build()

        val call = client.newCall(request)
        onCallCreated(call)

        try {
            call.execute().use { response ->
                val respText = response.body?.string().orEmpty()
                if (!response.isSuccessful) {
                    val detail = extractError(respText)
                    val message = if (response.code == 401) {
                        "Device not authorized (HTTP 401). Re-pair with your Mac."
                    } else {
                        "Send failed (HTTP ${response.code}): $detail"
                    }
                    return@withContext Result.failure(IOException(message))
                }
                val json = JSONObject(respText)
                Result.success(json.optInt("bytes", text.toByteArray(Charsets.UTF_8).size))
            }
        } catch (e: Exception) {
            if (call.isCanceled()) {
                Result.failure(IOException("Transfer cancelled."))
            } else {
                Result.failure(IOException(formatNetworkError(baseUrl, e), e))
            }
        }
    }

    private fun extractError(body: String): String {
        if (body.isBlank()) return "no details"
        return try {
            JSONObject(body).optString("error", body)
        } catch (_: Exception) {
            body.take(200)
        }
    }

    private fun formatNetworkError(baseUrl: String, e: Exception): String {
        Log.e("TransferClient", "Request to $baseUrl failed", e)
        return when (e) {
            is UnknownHostException, is ConnectException, is SocketTimeoutException ->
                "Can’t reach your Mac. Open or wake the Mac app, then tap Retry."
            is SSLHandshakeException ->
                "TLS verification failed for $baseUrl. Check if the Mac identity changed."
            else ->
                e.message ?: "Network error"
        }
    }

    private class ContentUriRequestBody(
        private val context: Context,
        private val uri: Uri,
        private val knownLength: Long?,
        private val onProgress: (bytesSent: Long, totalBytes: Long?) -> Unit,
    ) : RequestBody() {

        override fun contentType() = octetStream

        override fun contentLength(): Long = knownLength ?: -1L

        override fun writeTo(sink: BufferedSink) {
            val input = try {
                context.contentResolver.openInputStream(uri)
            } catch (e: SecurityException) {
                throw IOException("Android lost access to this shared file. Please select it again.", e)
            } catch (e: FileNotFoundException) {
                throw IOException("Android lost access to this shared file. Please select it again.", e)
            } ?: throw IOException("Android lost access to this shared file. Please select it again.")

            input.use { stream ->
                val buffer = ByteArray(32 * 1024)
                var totalSent = 0L
                var lastReportBytes = 0L
                onProgress(0L, knownLength)

                while (true) {
                    val read = stream.read(buffer)
                    if (read == -1) break
                    sink.write(buffer, 0, read)
                    totalSent += read
                    if (totalSent - lastReportBytes >= 64 * 1024) {
                        onProgress(totalSent, knownLength)
                        lastReportBytes = totalSent
                    }
                }
                sink.flush()
                onProgress(totalSent, knownLength)
            }
        }
    }
}
