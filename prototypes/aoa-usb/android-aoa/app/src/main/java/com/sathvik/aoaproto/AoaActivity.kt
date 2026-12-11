package com.sathvik.aoaproto

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbAccessory
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Bundle
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import java.io.FileOutputStream
import java.nio.ByteBuffer
import kotlin.concurrent.thread

class AoaActivity : Activity() {
    private lateinit var usbManager: UsbManager
    private lateinit var statusText: TextView
    private lateinit var sendBtn: Button

    private val permAction = "com.sathvik.aoaproto.USB_PERMISSION"
    private val permReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == permAction) {
                val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                val acc = getAccessoryFromIntent(intent) ?: usbManager.accessoryList?.firstOrNull()
                if (granted && acc != null) {
                    sendTestPayload(acc)
                } else {
                    statusText.text = "USB accessory permission denied."
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        usbManager = getSystemService(USB_SERVICE) as UsbManager

        statusText = TextView(this).apply {
            text = "Attach Mac AOA host (./mac-aoa-host) and tap Send 1 MiB."
            textSize = 16f
            setPadding(0, 0, 0, 24)
        }
        sendBtn = Button(this).apply {
            text = "Send 1 MiB AOA Test"
            setOnClickListener { triggerSend() }
        }

        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 64, 48, 48)
            addView(statusText)
            addView(sendBtn)
        }
        setContentView(layout)

        val filter = IntentFilter(permAction)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(permReceiver, filter, RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            registerReceiver(permReceiver, filter)
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        unregisterReceiver(permReceiver)
    }

    private fun triggerSend() {
        val acc = usbManager.accessoryList?.firstOrNull()
        if (acc == null) {
            statusText.text = "No USB accessory detected. Run ./mac-aoa-host on Mac first."
            return
        }
        if (usbManager.hasPermission(acc)) {
            sendTestPayload(acc)
        } else {
            val pi = PendingIntent.getBroadcast(
                this,
                0,
                Intent(permAction).setPackage(packageName),
                PendingIntent.FLAG_MUTABLE
            )
            usbManager.requestPermission(acc, pi)
        }
    }

    private fun sendTestPayload(accessory: UsbAccessory) {
        sendBtn.isEnabled = false
        statusText.text = "Opening accessory and sending 1 MiB..."
        thread {
            try {
                val pfd = usbManager.openAccessory(accessory)
                    ?: throw IllegalStateException("openAccessory returned null")
                pfd.use { fd ->
                    FileOutputStream(fd.fileDescriptor).use { out ->
                        val totalBytes = 1024L * 1024L
                        val header = ByteBuffer.allocate(8).putLong(totalBytes).array()
                        out.write(header)

                        val chunk = ByteArray(16 * 1024) { idx -> (idx and 0xFF).toByte() }
                        var sent = 0L
                        while (sent < totalBytes) {
                            val toWrite = minOf(chunk.size.toLong(), totalBytes - sent).toInt()
                            out.write(chunk, 0, toWrite)
                            sent += toWrite
                        }
                        out.flush()
                    }
                }
                runOnUiThread {
                    statusText.text = "SUCCESS: Sent 1 MiB (1,048,576 bytes) over AOA!"
                    sendBtn.isEnabled = true
                }
            } catch (e: Exception) {
                runOnUiThread {
                    statusText.text = "FAILED: ${e.javaClass.simpleName}: ${e.message}"
                    sendBtn.isEnabled = true
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun getAccessoryFromIntent(intent: Intent): UsbAccessory? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(UsbManager.EXTRA_ACCESSORY, UsbAccessory::class.java)
        } else {
            intent.getParcelableExtra(UsbManager.EXTRA_ACCESSORY)
        }
}
