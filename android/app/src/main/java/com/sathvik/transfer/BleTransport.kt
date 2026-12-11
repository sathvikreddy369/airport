package com.sathvik.transfer

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.ParcelUuid
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.UUID

object BleTransport {
    const val MAX_IMAGE_BYTES = 1_500_000
    private val SERVICE_UUID = UUID.fromString("7A100001-3B6E-4A2C-9E1D-000000000001")
    private val WRITE_CHAR_UUID = UUID.fromString("7A100002-3B6E-4A2C-9E1D-000000000001")
    private val NOTIFY_CHAR_UUID = UUID.fromString("7A100003-3B6E-4A2C-9E1D-000000000001")
    private val CCCD_UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

    @SuppressLint("MissingPermission")
    suspend fun sendText(
        context: Context,
        paired: PairedMac,
        text: String,
        messageId: String? = null,
    ): Result<Int> = withContext(Dispatchers.IO) {
        val jsonBytes = JSONObject().apply {
            put("token", paired.deviceToken)
            put("text", text)
            if (!messageId.isNullOrBlank()) put("messageId", messageId)
        }.toString().toByteArray(Charsets.UTF_8)

        val frame = ByteBuffer.allocate(4 + jsonBytes.size)
            .putInt(jsonBytes.size)
            .put(jsonBytes)
            .array()

        return@withContext sendRawFrame(context, frame, onProgress = null) { ackJson ->
            ackJson.optInt("bytes", text.toByteArray(Charsets.UTF_8).size)
        }
    }

    @SuppressLint("MissingPermission")
    suspend fun sendImageExperimental(
        context: Context,
        paired: PairedMac,
        file: PickedFile,
        onProgress: (Int, Int) -> Unit,
    ): Result<UploadResult> = withContext(Dispatchers.IO) {
        val known = file.sizeBytes
        if (known != null && known > MAX_IMAGE_BYTES) {
            return@withContext Result.failure(
                IOException("Image exceeds BLE limit (${MAX_IMAGE_BYTES / 1024} KB). Use USB or Wi-Fi.")
            )
        }

        val imageBytes = try {
            val input = context.contentResolver.openInputStream(file.uri)
                ?: return@withContext Result.failure(IOException("Android lost access to this image. Please select it again."))
            input.use { stream ->
                val baos = ByteArrayOutputStream()
                val buf = ByteArray(16 * 1024)
                var total = 0
                while (true) {
                    val r = stream.read(buf)
                    if (r == -1) break
                    total += r
                    if (total > MAX_IMAGE_BYTES) {
                        return@withContext Result.failure(
                            IOException("Image exceeds BLE limit (${MAX_IMAGE_BYTES / 1024} KB). Use USB or Wi-Fi.")
                        )
                    }
                    baos.write(buf, 0, r)
                }
                baos.toByteArray()
            }
        } catch (e: Exception) {
            return@withContext Result.failure(IOException("Could not read image: ${e.message}", e))
        }

        val sha256 = MessageDigest.getInstance("SHA-256")
            .digest(imageBytes)
            .joinToString("") { "%02x".format(it) }

        val metaBytes = JSONObject().apply {
            put("token", paired.deviceToken)
            put("filename", file.name)
            put("size", imageBytes.size)
            put("sha256", sha256)
        }.toString().toByteArray(Charsets.UTF_8)

        val payloadLen = 8 + metaBytes.size + imageBytes.size
        val frame = ByteBuffer.allocate(4 + payloadLen).apply {
            putInt(payloadLen)
            put("BLI1".toByteArray(Charsets.US_ASCII))
            putInt(metaBytes.size)
            put(metaBytes)
            put(imageBytes)
        }.array()

        return@withContext sendRawFrame(context, frame, onProgress = onProgress) { ackJson ->
            UploadResult(
                filename = ackJson.optString("filename", file.name),
                bytes = ackJson.optLong("bytes", imageBytes.size.toLong()),
            )
        }
    }

    @SuppressLint("MissingPermission")
    private suspend fun <T> sendRawFrame(
        context: Context,
        frame: ByteArray,
        onProgress: ((Int, Int) -> Unit)?,
        parseSuccess: (JSONObject) -> T,
    ): Result<T> = withContext(Dispatchers.IO) {
        val btManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
            ?: return@withContext Result.failure(IOException("Bluetooth not available"))
        val adapter: BluetoothAdapter = btManager.adapter
            ?: return@withContext Result.failure(IOException("Bluetooth adapter unavailable"))
        if (!adapter.isEnabled) {
            return@withContext Result.failure(IOException("Turn on Bluetooth on your phone first."))
        }
        val scanner = adapter.bluetoothLeScanner
            ?: return@withContext Result.failure(IOException("BLE scanner unavailable"))

        val foundDevice = CompletableDeferred<BluetoothDevice>()
        val scanCallback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                if (!foundDevice.isCompleted) {
                    foundDevice.complete(result.device)
                }
            }

            override fun onScanFailed(errorCode: Int) {
                if (!foundDevice.isCompleted) {
                    foundDevice.completeExceptionally(IOException("BLE scan failed (code $errorCode)"))
                }
            }
        }

        val filter = ScanFilter.Builder()
            .setServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build()

        scanner.startScan(listOf(filter), settings, scanCallback)
        val device = try {
            withTimeout(10_000) { foundDevice.await() }
        } catch (_: Exception) {
            scanner.stopScan(scanCallback)
            return@withContext Result.failure(
                IOException("Can’t reach your Mac over Bluetooth. Open or wake the Mac app, then tap Retry.")
            )
        } finally {
            runCatching { scanner.stopScan(scanCallback) }
        }

        val servicesReady = CompletableDeferred<BluetoothGatt>()
        val descriptorAck = CompletableDeferred<Int>()
        var nextWriteAck: CompletableDeferred<Int>? = null
        val ackResult = CompletableDeferred<String>()
        var chunkSize = 20

        val gattCallback = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                if (newState == BluetoothProfile.STATE_CONNECTED) {
                    gatt.requestMtu(247)
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    if (!servicesReady.isCompleted) {
                        servicesReady.completeExceptionally(IOException("BLE disconnected (status $status)"))
                    }
                    if (!ackResult.isCompleted) {
                        ackResult.completeExceptionally(IOException("BLE disconnected before ACK"))
                    }
                }
            }

            override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
                if (status == BluetoothGatt.GATT_SUCCESS && mtu > 23) {
                    chunkSize = (mtu - 3).coerceAtMost(240)
                }
                gatt.discoverServices()
            }

            override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    servicesReady.complete(gatt)
                } else {
                    servicesReady.completeExceptionally(IOException("BLE service discovery failed ($status)"))
                }
            }

            override fun onDescriptorWrite(
                gatt: BluetoothGatt,
                descriptor: BluetoothGattDescriptor,
                status: Int,
            ) {
                if (!descriptorAck.isCompleted) {
                    descriptorAck.complete(status)
                }
            }

            override fun onCharacteristicWrite(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int,
            ) {
                nextWriteAck?.complete(status)
            }

            @Deprecated("Deprecated in Java")
            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
            ) {
                @Suppress("DEPRECATION")
                val raw = characteristic.value ?: return
                if (!ackResult.isCompleted) {
                    ackResult.complete(String(raw, Charsets.UTF_8))
                }
            }

            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
            ) {
                if (!ackResult.isCompleted) {
                    ackResult.complete(String(value, Charsets.UTF_8))
                }
            }
        }

        val gatt = device.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
            ?: return@withContext Result.failure(IOException("connectGatt returned null"))

        try {
            withTimeout(10_000) { servicesReady.await() }
            val service = gatt.getService(SERVICE_UUID)
                ?: throw IOException("Transfer BLE service not found on Mac")
            val writeChar = service.getCharacteristic(WRITE_CHAR_UUID)
                ?: throw IOException("BLE write characteristic not found")
            val notifyChar = service.getCharacteristic(NOTIFY_CHAR_UUID)
                ?: throw IOException("BLE notify characteristic not found")

            gatt.setCharacteristicNotification(notifyChar, true)
            val cccd = notifyChar.getDescriptor(CCCD_UUID)
            if (cccd != null) {
                val started = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    gatt.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == BluetoothGatt.GATT_SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                    @Suppress("DEPRECATION")
                    gatt.writeDescriptor(cccd)
                }
                if (started) {
                    withTimeout(5_000) { descriptorAck.await() }
                }
            }

            var offset = 0
            while (offset < frame.size) {
                val end = (offset + chunkSize).coerceAtMost(frame.size)
                val slice = frame.copyOfRange(offset, end)
                val writeWait = CompletableDeferred<Int>()
                nextWriteAck = writeWait

                val initiated = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    gatt.writeCharacteristic(
                        writeChar,
                        slice,
                        BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                    ) == BluetoothGatt.GATT_SUCCESS || true
                } else {
                    @Suppress("DEPRECATION")
                    writeChar.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                    @Suppress("DEPRECATION")
                    writeChar.value = slice
                    @Suppress("DEPRECATION")
                    gatt.writeCharacteristic(writeChar)
                }
                if (!initiated) throw IOException("Failed to write BLE chunk")

                val writeStatus = withTimeout(5_000) { writeWait.await() }
                if (writeStatus != BluetoothGatt.GATT_SUCCESS) {
                    throw IOException("BLE write failed (status $writeStatus)")
                }
                offset = end
                onProgress?.invoke(offset, frame.size)
            }

            val ackJson = JSONObject(withTimeout(10_000) { ackResult.await() }.trim())
            if (!ackJson.optBoolean("ok", false)) {
                return@withContext Result.failure(
                    IOException(ackJson.optString("error", "BLE peer rejected message"))
                )
            }
            Result.success(parseSuccess(ackJson))
        } catch (e: Exception) {
            Result.failure(IOException("BLE error: ${e.message}", e))
        } finally {
            runCatching { gatt.disconnect() }
            runCatching { gatt.close() }
        }
    }
}
