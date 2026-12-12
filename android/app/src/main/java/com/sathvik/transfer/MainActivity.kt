package com.sathvik.transfer

import android.Manifest
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.hardware.usb.UsbManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.DocumentsContract
import android.text.format.Formatter
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.fragment.app.FragmentActivity
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class MainActivity : FragmentActivity() {
    private lateinit var queue: TransferQueue
    private var pairedMacState = mutableStateOf<PairedMac?>(null)
    private var themeState = mutableStateOf(ThemeSettings())
    private var appSettingsState = mutableStateOf(AppSettings())
    private var isShareModeState = mutableStateOf(false)
    private var usbRefreshTick = mutableIntStateOf(0)
    private var isLockedState = mutableStateOf(false)
    private var wasBackgrounded = false
    private var suppressNextRelock = false

    private val allowedAuthenticators =
        BiometricManager.Authenticators.BIOMETRIC_STRONG or
            BiometricManager.Authenticators.BIOMETRIC_WEAK or
            BiometricManager.Authenticators.DEVICE_CREDENTIAL

    private fun canAuthenticateDevice(): Boolean {
        val mgr = BiometricManager.from(this)
        return mgr.canAuthenticate(allowedAuthenticators) == BiometricManager.BIOMETRIC_SUCCESS
    }

    private fun promptBiometricUnlock(
        title: String = "Unlock Transfer",
        subtitle: String = "Authenticate to access your paired Mac and transfers",
        onSuccess: () -> Unit = { isLockedState.value = false },
    ) {
        if (!canAuthenticateDevice()) {
            Toast.makeText(
                this,
                "Set a screen lock (PIN, pattern, or fingerprint) in Android Settings first.",
                Toast.LENGTH_LONG
            ).show()
            return
        }
        suppressNextRelock = true
        val executor = ContextCompat.getMainExecutor(this)
        val prompt = BiometricPrompt(
            this,
            executor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                    super.onAuthenticationSucceeded(result)
                    onSuccess()
                }
            }
        )
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title)
            .setSubtitle(subtitle)
            .setAllowedAuthenticators(allowedAuthenticators)
            .build()
        prompt.authenticate(info)
    }

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            usbRefreshTick.intValue++
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        pairedMacState.value = PairingStore.load(applicationContext)
        themeState.value = ThemeStore.load(applicationContext)
        appSettingsState.value = AppSettingsStore.load(applicationContext)
        ReceivedFromMacStore.reconcileExpired(applicationContext, appSettingsState.value.receivedRetentionDays)
        if (appSettingsState.value.appLockEnabled) {
            isLockedState.value = true
        }
        queue = TransferQueue(
            appContext = applicationContext,
            getPairedMac = { pairedMacState.value },
            getSettings = { appSettingsState.value },
        )

        val usbFilter = IntentFilter().apply {
            addAction(AoaTransport.ACTION_USB_PERMISSION)
            addAction(UsbManager.ACTION_USB_ACCESSORY_ATTACHED)
            addAction(UsbManager.ACTION_USB_ACCESSORY_DETACHED)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(usbReceiver, usbFilter, RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            registerReceiver(usbReceiver, usbFilter)
        }

        handleIncomingIntent(intent)

        setContent {
            TransferTheme(settings = themeState.value) {
                if (appSettingsState.value.appLockEnabled && isLockedState.value) {
                    AppLockScreen(
                        onUnlockClick = { promptBiometricUnlock() }
                    )
                } else {
                    TransferScreen(
                        pairedMac = pairedMacState.value,
                        themeSettings = themeState.value,
                        appSettings = appSettingsState.value,
                        isShareMode = isShareModeState.value,
                        usbRefreshTick = usbRefreshTick.intValue,
                        onExitShareMode = { isShareModeState.value = false },
                        onFinishActivity = { finish() },
                        onSuppressRelock = { suppressNextRelock = true },
                        onRequestEnableAppLock = { enabled ->
                            if (!enabled) {
                                val updated = appSettingsState.value.copy(appLockEnabled = false)
                                AppSettingsStore.save(applicationContext, updated)
                                appSettingsState.value = updated
                                isLockedState.value = false
                            } else {
                                promptBiometricUnlock(
                                    title = "Enable App Lock",
                                    subtitle = "Confirm your fingerprint, face, or screen lock",
                                    onSuccess = {
                                        val updated = appSettingsState.value.copy(appLockEnabled = true)
                                        AppSettingsStore.save(applicationContext, updated)
                                        appSettingsState.value = updated
                                        isLockedState.value = false
                                        Toast.makeText(applicationContext, "App Lock enabled", Toast.LENGTH_SHORT).show()
                                    }
                                )
                            }
                        },
                        onThemeChanged = { updated ->
                            ThemeStore.save(applicationContext, updated)
                            themeState.value = updated
                        },
                        onAppSettingsChanged = { updated ->
                            AppSettingsStore.save(applicationContext, updated)
                            appSettingsState.value = updated
                        },
                        onPaired = { paired ->
                            PairingStore.save(applicationContext, paired)
                            pairedMacState.value = paired
                        },
                        onUpdateAddress = { host, port ->
                            val current = pairedMacState.value ?: return@TransferScreen
                            val updated = current.copy(host = host, port = port)
                            PairingStore.save(applicationContext, updated)
                            pairedMacState.value = updated
                        },
                        onUnpaired = {
                            PairingStore.clear(applicationContext)
                            pairedMacState.value = null
                        },
                        queue = queue,
                    )
                }
            }
        }
    }

    override fun onStart() {
        super.onStart()
        if (appSettingsState.value.appLockEnabled && wasBackgrounded && !suppressNextRelock) {
            isLockedState.value = true
        }
        wasBackgrounded = false
        suppressNextRelock = false
    }

    override fun onStop() {
        super.onStop()
        wasBackgrounded = true
    }

    override fun onDestroy() {
        super.onDestroy()
        unregisterReceiver(usbReceiver)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        usbRefreshTick.intValue++
        handleIncomingIntent(intent)
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        when (intent.action) {
            Intent.ACTION_SEND -> {
                isShareModeState.value = true
                val streamUri = getParcelableUri(intent, Intent.EXTRA_STREAM)
                if (streamUri != null) {
                    queue.enqueueFiles(listOf(streamUri))
                    return
                }
                val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (!sharedText.isNullOrBlank()) {
                    val subject = intent.getStringExtra(Intent.EXTRA_SUBJECT)
                    queue.enqueueText(sharedText, subject)
                }
            }

            Intent.ACTION_SEND_MULTIPLE -> {
                isShareModeState.value = true
                val uris = getParcelableUriList(intent)
                if (uris.isNotEmpty()) {
                    queue.enqueueFiles(uris)
                }
            }

            else -> {
                isShareModeState.value = false
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun getParcelableUri(intent: Intent, key: String): Uri? {
        val direct = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(key, Uri::class.java)
        } else {
            intent.getParcelableExtra(key)
        }
        if (direct != null) return direct
        val clip = intent.clipData
        if (clip != null && clip.itemCount > 0) {
            return clip.getItemAt(0).uri
        }
        return null
    }

    @Suppress("DEPRECATION")
    private fun getParcelableUriList(intent: Intent): List<Uri> {
        val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
        }
        if (!list.isNullOrEmpty()) return list

        val clip = intent.clipData ?: return emptyList()
        return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    }
}

@Composable
private fun AppLockScreen(onUnlockClick: () -> Unit) {
    LaunchedEffect(Unit) {
        onUnlockClick()
    }
    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
    ) { padding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(24.dp),
            contentAlignment = Alignment.Center,
        ) {
            Card(
                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
                border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(
                    modifier = Modifier.padding(24.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    Text(
                        "Airport is Locked",
                        style = MaterialTheme.typography.titleLarge,
                        fontWeight = FontWeight.SemiBold,
                    )
                    Text(
                        "Unlock with your fingerprint, face, or screen lock to access your paired Mac and transfers.",
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Button(
                        onClick = onUnlockClick,
                        modifier = Modifier.fillMaxWidth().height(48.dp),
                    ) {
                        Text("Unlock Airport")
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TransferScreen(
    pairedMac: PairedMac?,
    themeSettings: ThemeSettings,
    appSettings: AppSettings,
    isShareMode: Boolean,
    usbRefreshTick: Int,
    onExitShareMode: () -> Unit,
    onFinishActivity: () -> Unit,
    onSuppressRelock: () -> Unit,
    onRequestEnableAppLock: (Boolean) -> Unit,
    onThemeChanged: (ThemeSettings) -> Unit,
    onAppSettingsChanged: (AppSettings) -> Unit,
    onPaired: (PairedMac) -> Unit,
    onUpdateAddress: (host: String, port: Int) -> Unit,
    onUnpaired: () -> Unit,
    queue: TransferQueue,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val queueItems by queue.items.collectAsState()

    var pairUriInput by remember { mutableStateOf("") }
    var isPairing by remember { mutableStateOf(false) }
    var pairError by remember { mutableStateOf<String?>(null) }

    var isTestingHealth by remember { mutableStateOf(false) }
    var healthStatus by remember { mutableStateOf<String?>(null) }
    var healthIsError by remember { mutableStateOf(false) }

    var outboxItems by remember { mutableStateOf(ReceivedFromMacStore.load(context)) }
    var archivedOutboxIds by remember { mutableStateOf(outboxItems.map { it.id }.toSet()) }
    var dismissedOutboxIds by remember { mutableStateOf<Set<String>>(emptySet()) }
    var isLoadingOutbox by remember { mutableStateOf(false) }

    fun applyRemoteOutbox(remote: List<MacOutboxItem>) {
        val localHistory = ReceivedFromMacStore.load(context)
        val visibleRemote = remote.filterNot { dismissedOutboxIds.contains(it.id) }
        val remoteIds = visibleRemote.map { it.id }.toSet()
        val archivedOnly = localHistory.filterNot { remoteIds.contains(it.id) || dismissedOutboxIds.contains(it.id) }
        archivedOutboxIds = archivedOnly.map { it.id }.toSet()
        outboxItems = visibleRemote + archivedOnly
    }
    var outboxError by remember { mutableStateOf<String?>(null) }
    var failedDownloadIds by remember { mutableStateOf<Set<String>>(emptySet()) }
    var downloadingId by remember { mutableStateOf<String?>(null) }
    var downloadProgress by remember { mutableStateOf<Pair<Long, Long>?>(null) }
    var downloadSpeedBps by remember { mutableStateOf<Long?>(null) }
    var downloadEtaSec by remember { mutableStateOf<Long?>(null) }
    var downloadFallbackReason by remember { mutableStateOf<String?>(null) }

    var showAddressDialog by remember { mutableStateOf(false) }
    var showTextDialog by remember { mutableStateOf(false) }
    var showSettingsDialog by remember { mutableStateOf(false) }
    var showClearOutboxDialog by remember { mutableStateOf(false) }
    var reselectTargetId by remember { mutableStateOf<String?>(null) }
    var pendingSaveItem by remember { mutableStateOf<MacOutboxItem?>(null) }

    suspend fun fetchOutboxPreferred(currentPaired: PairedMac, silent: Boolean = false): Result<List<MacOutboxItem>> {
        val acc = if (appSettings.preferUsbAoa) {
            AoaTransport.findAccessory(context)?.takeIf { AoaTransport.hasPermission(context, it) }
        } else {
            null
        }
        if (acc != null) {
            val usbRes = AoaTransport.fetchOutbox(context, acc, currentPaired, nonBlocking = silent)
            if (usbRes.isSuccess) return usbRes
        }
        return TransferClient.fetchOutbox(currentPaired)
    }

    LaunchedEffect(pairedMac, isShareMode, appSettings.preferUsbAoa, usbRefreshTick) {
        val currentPaired = pairedMac ?: return@LaunchedEffect
        if (isShareMode) return@LaunchedEffect
        while (true) {
            if (!isLoadingOutbox && downloadingId == null) {
                fetchOutboxPreferred(currentPaired, silent = true).onSuccess { applyRemoteOutbox(it) }
            }
            delay(4_000L)
        }
    }

    suspend fun downloadSingleOutboxItem(currentPaired: PairedMac, item: MacOutboxItem, explicitUri: Uri?): Result<DownloadedFileResult> {
        var lastMs = System.currentTimeMillis()
        var lastBytes = 0L
        var smoothed = 0.0
        val onProg: (Long, Long) -> Unit = { rec, tot ->
            downloadProgress = rec to tot
            val now = System.currentTimeMillis()
            val dt = now - lastMs
            if (dt >= 350L && rec >= lastBytes) {
                val inst = ((rec - lastBytes) * 1000.0) / dt.toDouble()
                smoothed = if (smoothed <= 0.0) inst else (0.35 * inst + 0.65 * smoothed)
                lastMs = now
                lastBytes = rec
            }
            if (smoothed > 1024.0) {
                downloadSpeedBps = smoothed.toLong()
                if (tot > rec) {
                    downloadEtaSec = ((tot - rec) / smoothed).toLong().coerceAtLeast(1L)
                }
            }
        }

        val rawAcc = AoaTransport.findAccessory(context)
        val usbAcc = if (appSettings.preferUsbAoa) {
            rawAcc?.takeIf { AoaTransport.hasPermission(context, it) }
        } else {
            null
        }
        if (!appSettings.preferUsbAoa) {
            downloadFallbackReason = "Using Wi-Fi HTTPS (USB AOA turned off in Settings)"
        } else if (rawAcc == null) {
            downloadFallbackReason = "Using Wi-Fi HTTPS (no USB cable connected)"
        } else if (usbAcc == null) {
            downloadFallbackReason = "Using Wi-Fi HTTPS (grant USB permission for wired speed)"
        } else {
            downloadFallbackReason = null
            val usbRes = AoaTransport.downloadOutboxFile(
                context = context,
                accessory = usbAcc,
                paired = currentPaired,
                item = item,
                saveDestination = appSettings.saveDestination,
                explicitTargetUri = explicitUri,
                onProgress = onProg
            )
            if (usbRes.isSuccess) return usbRes
            val reason = usbRes.exceptionOrNull()?.message?.take(60) ?: "USB unavailable"
            downloadFallbackReason = "Switched to Wi-Fi HTTPS ($reason)"
            lastMs = System.currentTimeMillis()
            lastBytes = 0L
            smoothed = 0.0
        }

        return TransferClient.downloadOutboxFile(
            context = context,
            paired = currentPaired,
            item = item,
            saveDestination = appSettings.saveDestination,
            explicitTargetUri = explicitUri,
            onProgress = onProg
        )
    }

    fun startOutboxDownload(item: MacOutboxItem, explicitUri: Uri?) {
        val currentPaired = pairedMac ?: return
        downloadingId = item.id
        downloadProgress = 0L to item.bytes
        downloadSpeedBps = null
        downloadEtaSec = null
        outboxError = null
        scope.launch {
            downloadSingleOutboxItem(currentPaired, item, explicitUri)
                .onSuccess { result ->
                    failedDownloadIds = failedDownloadIds - item.id
                    ReceivedFromMacStore.recordReceived(context, item.copy(delivered = true), savedUri = result.savedUri)
                    Toast.makeText(
                        context,
                        if (explicitUri != null) "Saved ${result.filename}" else "Saved ${result.filename} to ${appSettings.saveDestination.label}",
                        Toast.LENGTH_SHORT
                    ).show()
                    fetchOutboxPreferred(currentPaired, silent = true).onSuccess { applyRemoteOutbox(it) }
                }
                .onFailure { err ->
                    failedDownloadIds = failedDownloadIds + item.id
                    outboxError = "Transfer failed: ${err.message ?: "Download failed"}"
                }
            downloadingId = null
            downloadProgress = null
            downloadSpeedBps = null
            downloadEtaSec = null
        }
    }

    fun startDownloadAll(itemsToGet: List<MacOutboxItem>) {
        val currentPaired = pairedMac ?: return
        if (itemsToGet.isEmpty()) return
        scope.launch {
            var savedCount = 0
            for (item in itemsToGet) {
                downloadingId = item.id
                downloadProgress = 0L to item.bytes
                downloadSpeedBps = null
                downloadEtaSec = null
                outboxError = null
                val res = downloadSingleOutboxItem(currentPaired, item, null)
                res.onSuccess { result ->
                    savedCount++
                    failedDownloadIds = failedDownloadIds - item.id
                    ReceivedFromMacStore.recordReceived(context, item.copy(delivered = true), savedUri = result.savedUri)
                }.onFailure { err ->
                    failedDownloadIds = failedDownloadIds + item.id
                    outboxError = "Transfer failed: ${err.message ?: "Download failed"}"
                }
            }
            downloadingId = null
            downloadProgress = null
            downloadSpeedBps = null
            downloadEtaSec = null
            fetchOutboxPreferred(currentPaired, silent = true).onSuccess { applyRemoteOutbox(it) }
            if (savedCount > 0) {
                Toast.makeText(context, "Saved $savedCount file(s)", Toast.LENGTH_SHORT).show()
            }
        }
    }

    val createDocLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("*/*")
    ) { uri ->
        val item = pendingSaveItem
        pendingSaveItem = null
        if (uri != null && item != null) {
            startOutboxDownload(item, uri)
        }
    }

    fun performPair(rawUri: String) {
        val payload = TransferClient.parsePairingUri(rawUri)
        if (payload == null) {
            pairError = "Invalid pairing QR/URI. Expected transfer://pair?host=...&port=...&fp=...&secret=..."
            return
        }
        isPairing = true
        pairError = null
        scope.launch {
            TransferClient.pair(payload)
                .onSuccess { paired ->
                    onPaired(paired)
                    pairUriInput = ""
                }
                .onFailure { err ->
                    pairError = err.message ?: "Pairing failed"
                }
            isPairing = false
        }
    }

    val qrLauncher = rememberLauncherForActivityResult(ScanContract()) { result ->
        val contents = result.contents
        if (!contents.isNullOrBlank()) performPair(contents)
    }

    val filePicker = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenMultipleDocuments()
    ) { uris ->
        if (uris.isNotEmpty()) queue.enqueueFiles(uris)
    }

    val folderPicker = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenDocumentTree()
    ) { treeUri ->
        if (treeUri != null) {
            scope.launch {
                val files = collectTreeFiles(context, treeUri)
                if (files.isEmpty()) {
                    Toast.makeText(context, "Selected folder has no files", Toast.LENGTH_SHORT).show()
                } else {
                    queue.enqueueFolderFiles(files)
                }
            }
        }
    }

    val reselectPicker = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenDocument()
    ) { uri ->
        val target = reselectTargetId
        reselectTargetId = null
        if (uri != null && target != null) {
            queue.replaceFileAndRetry(target, uri)
        }
    }

    var pendingBleText by remember { mutableStateOf<String?>(null) }
    var bleStatus by remember { mutableStateOf<String?>(null) }
    var bleIsError by remember { mutableStateOf(false) }

    fun sendViaBleNow(text: String) {
        val currentPaired = pairedMac ?: return
        bleStatus = "Scanning & sending via BLE…"
        bleIsError = false
        scope.launch {
            BleTransport.sendText(context, currentPaired, text)
                .onSuccess { bytes ->
                    bleIsError = false
                    bleStatus = "Received via BLE ($bytes bytes)"
                }
                .onFailure { err ->
                    bleIsError = true
                    bleStatus = "Transfer failed: ${err.message ?: "BLE send failed"}"
                }
        }
    }

    val blePermLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) { grants ->
        val ok = grants.values.all { it }
        val text = pendingBleText
        pendingBleText = null
        if (ok && text != null) {
            sendViaBleNow(text)
        } else if (!ok) {
            bleIsError = true
            bleStatus = "Bluetooth permissions are required for BLE transfer."
        }
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        text = if (isShareMode) "Send to Mac" else "Airport",
                        fontWeight = FontWeight.SemiBold,
                    )
                },
                actions = {
                    FilledTonalButton(
                        onClick = { showSettingsDialog = true },
                        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                        modifier = Modifier.padding(end = 8.dp).height(36.dp),
                    ) {
                        Text("Settings", maxLines = 1)
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.background,
                    titleContentColor = MaterialTheme.colorScheme.onBackground,
                )
            )
        }
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            if (pairedMac == null) {
                item {
                    SurfaceCard {
                        Column(
                            modifier = Modifier.padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            Text("Pair with your Mac", style = MaterialTheme.typography.titleMedium)
                            Text(
                                text = "Open Transfer.app on your Mac, open Settings… → New Pairing QR, then scan below.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                            Button(
                                onClick = {
                                    val opts = ScanOptions().apply {
                                        setDesiredBarcodeFormats(ScanOptions.QR_CODE)
                                        setPrompt("Scan Mac Pairing QR")
                                        setBeepEnabled(false)
                                        setOrientationLocked(false)
                                    }
                                    onSuppressRelock()
                                    qrLauncher.launch(opts)
                                },
                                enabled = !isPairing,
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Text(if (isPairing) "Pairing…" else "Scan Pairing QR")
                            }
                            OutlinedTextField(
                                value = pairUriInput,
                                onValueChange = { pairUriInput = it },
                                label = { Text("Or paste pairing URI") },
                                placeholder = { Text("transfer://pair?...") },
                                singleLine = true,
                                enabled = !isPairing,
                                modifier = Modifier.fillMaxWidth()
                            )
                            OutlinedButton(
                                onClick = { performPair(pairUriInput) },
                                enabled = !isPairing && pairUriInput.isNotBlank(),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Text("Pair with URI")
                            }
                            if (pairError != null) {
                                StatusBanner(text = pairError!!, isError = true)
                            }
                        }
                    }
                }
            } else if (isShareMode) {
                // Compact Share-Sheet Progress Screen
                item {
                    val usbAcc = remember(usbRefreshTick) { AoaTransport.findAccessory(context) }
                    val usbReady = remember(usbRefreshTick, usbAcc) {
                        usbAcc != null && AoaTransport.hasPermission(context, usbAcc)
                    }
                    SurfaceCard {
                        Column(
                            modifier = Modifier.padding(14.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(10.dp)
                                        .clip(CircleShape)
                                        .background(Color(0xFF22C55E))
                                )
                                Text(
                                    text = "Destination: ${pairedMac.host}:${pairedMac.port}",
                                    style = MaterialTheme.typography.titleSmall
                                )
                            }
                            Text(
                                text = if (usbReady) "Connection: USB AOA (ready)" else "Connection: Wi-Fi HTTPS",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                OutlinedButton(
                                    onClick = onExitShareMode,
                                    modifier = Modifier.weight(1f)
                                ) {
                                    Text("Open App")
                                }
                                Button(
                                    onClick = onFinishActivity,
                                    modifier = Modifier.weight(1f)
                                ) {
                                    Text("Done")
                                }
                            }
                        }
                    }
                }
            } else {
                // Full Main Screen
                item {
                    val usbAcc = remember(usbRefreshTick) { AoaTransport.findAccessory(context) }
                    val usbPermitted = remember(usbRefreshTick, usbAcc) {
                        usbAcc != null && AoaTransport.hasPermission(context, usbAcc)
                    }
                    SurfaceCard {
                        Column(
                            modifier = Modifier.padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(12.dp)
                        ) {
                            Row(
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                    modifier = Modifier.weight(1f)
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .size(10.dp)
                                            .clip(CircleShape)
                                            .background(Color(0xFF22C55E))
                                    )
                                    Text(
                                        text = "Mac Paired",
                                        style = MaterialTheme.typography.titleMedium,
                                        fontWeight = FontWeight.SemiBold,
                                    )
                                }
                                Text(
                                    text = if (usbPermitted) "USB Ready" else "Wi-Fi / Hotspot",
                                    style = MaterialTheme.typography.labelMedium,
                                    color = if (usbPermitted) Color(0xFF22C55E) else MaterialTheme.colorScheme.primary,
                                )
                            }
                            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(
                                    text = "${pairedMac.host}:${pairedMac.port}",
                                    style = MaterialTheme.typography.bodyMedium,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Text(
                                    text = "TLS · ${pairedMac.fingerprint256.take(16)}…",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    maxLines = 1,
                                )
                            }
                            if (usbAcc != null && !usbPermitted) {
                                StatusBanner(
                                    text = "USB cable detected — grant permission for wired speed",
                                    isError = true
                                )
                                OutlinedButton(
                                    onClick = { AoaTransport.requestPermission(context, usbAcc) },
                                    modifier = Modifier.fillMaxWidth().height(42.dp)
                                ) {
                                    Text("Grant USB Permission", maxLines = 1)
                                }
                            }
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                OutlinedButton(
                                    onClick = {
                                        isTestingHealth = true
                                        healthStatus = null
                                        scope.launch {
                                            TransferClient.testHealth(pairedMac)
                                                .onSuccess { info ->
                                                    healthIsError = false
                                                    healthStatus = "Connected (${info.mode})"
                                                }
                                                .onFailure { err ->
                                                    healthIsError = true
                                                    healthStatus = err.message ?: "Connection failed"
                                                }
                                            isTestingHealth = false
                                        }
                                    },
                                    enabled = !isTestingHealth,
                                    contentPadding = PaddingValues(horizontal = 8.dp),
                                    modifier = Modifier.weight(1f).height(40.dp)
                                ) {
                                    Text(if (isTestingHealth) "Testing…" else "Test", maxLines = 1)
                                }
                                OutlinedButton(
                                    onClick = { showAddressDialog = true },
                                    contentPadding = PaddingValues(horizontal = 8.dp),
                                    modifier = Modifier.weight(1f).height(40.dp)
                                ) {
                                    Text("Address", maxLines = 1)
                                }
                                OutlinedButton(
                                    onClick = {
                                        scope.launch {
                                            TransferClient.unpair(pairedMac)
                                            healthStatus = null
                                            onUnpaired()
                                        }
                                    },
                                    contentPadding = PaddingValues(horizontal = 8.dp),
                                    modifier = Modifier.weight(1f).height(40.dp)
                                ) {
                                    Text("Unpair", maxLines = 1)
                                }
                            }
                            if (healthStatus != null) {
                                StatusBanner(text = healthStatus!!, isError = healthIsError)
                            }
                        }
                    }
                }

                item {
                    SurfaceCard {
                        Column(
                            modifier = Modifier.padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            Text(
                                "Send to Mac",
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.SemiBold,
                            )
                            Text(
                                "Uses USB when wired, pinned HTTPS over hotspot, or Bluetooth for text.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Button(
                                    onClick = {
                                        onSuppressRelock()
                                        filePicker.launch(arrayOf("*/*"))
                                    },
                                    modifier = Modifier.weight(1f).height(46.dp)
                                ) {
                                    Text("Send files", maxLines = 1)
                                }
                                FilledTonalButton(
                                    onClick = {
                                        onSuppressRelock()
                                        folderPicker.launch(null)
                                    },
                                    modifier = Modifier.weight(1f).height(46.dp)
                                ) {
                                    Text("Send folder", maxLines = 1)
                                }
                            }
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                FilledTonalButton(
                                    onClick = {
                                        val cb = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                        val clipText = cb.primaryClip?.getItemAt(0)?.coerceToText(context)?.toString()
                                        if (clipText.isNullOrBlank()) {
                                            Toast.makeText(context, "Clipboard is empty", Toast.LENGTH_SHORT).show()
                                        } else {
                                            queue.enqueueText(clipText)
                                        }
                                    },
                                    modifier = Modifier.weight(1f).height(42.dp)
                                ) {
                                    Text("Paste & send", maxLines = 1)
                                }
                                OutlinedButton(
                                    onClick = { showTextDialog = true },
                                    modifier = Modifier.weight(1f).height(42.dp)
                                ) {
                                    Text("Compose text", maxLines = 1)
                                }
                            }
                            if (bleStatus != null) {
                                StatusBanner(text = bleStatus!!, isError = bleIsError)
                            }
                        }
                    }
                }

                item {
                    SurfaceCard {
                        Column(
                            modifier = Modifier.padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Row(
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Text("From Mac", style = MaterialTheme.typography.titleSmall)
                                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                                    val downloadableFiles = outboxItems.filter {
                                        it.type == "file" && !archivedOutboxIds.contains(it.id)
                                    }
                                    if (downloadableFiles.size > 1 && appSettings.saveDestination != SaveDestination.AskEveryTime) {
                                        TextButton(
                                            onClick = { startDownloadAll(downloadableFiles) },
                                            enabled = downloadingId == null
                                        ) {
                                            Text("Download All")
                                        }
                                    }
                                    if (outboxItems.isNotEmpty()) {
                                        TextButton(
                                            onClick = { showClearOutboxDialog = true }
                                        ) {
                                            Text("Clear")
                                        }
                                    }
                                    TextButton(
                                        onClick = {
                                            dismissedOutboxIds = emptySet()
                                            isLoadingOutbox = true
                                            outboxError = null
                                            scope.launch {
                                                fetchOutboxPreferred(pairedMac, silent = false)
                                                    .onSuccess { applyRemoteOutbox(it) }
                                                    .onFailure { outboxError = it.message ?: "Failed to fetch" }
                                                isLoadingOutbox = false
                                            }
                                        },
                                        enabled = !isLoadingOutbox
                                    ) {
                                        Text(if (isLoadingOutbox) "Checking…" else "Check Mac")
                                    }
                                }
                            }
                            if (outboxError != null) {
                                StatusBanner(text = outboxError!!, isError = true)
                            }
                            if (outboxItems.isEmpty()) {
                                Text(
                                    text = "Tap Check Mac to pull files or text queued on your Mac.",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            } else {
                                outboxItems.forEach { item ->
                                    Row(
                                        horizontalArrangement = Arrangement.SpaceBetween,
                                        verticalAlignment = Alignment.CenterVertically,
                                        modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp)
                                    ) {
                                        Column(modifier = Modifier.weight(1f).padding(end = 8.dp)) {
                                            Text(
                                                text = item.relativePath ?: item.filename ?: item.text.orEmpty(),
                                                style = MaterialTheme.typography.bodyMedium,
                                                maxLines = 2,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                            Text(
                                                text = if (item.type == "file") {
                                                    Formatter.formatFileSize(context, item.bytes)
                                                } else {
                                                    "Text / Link"
                                                },
                                                style = MaterialTheme.typography.bodySmall,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant
                                            )
                                            if (downloadingId == item.id && downloadProgress != null) {
                                                val (rec, tot) = downloadProgress!!
                                                val frac = if (tot > 0) (rec.toFloat() / tot).coerceIn(0f, 1f) else 0f
                                                LinearProgressIndicator(
                                                    progress = { frac },
                                                    modifier = Modifier.fillMaxWidth().padding(top = 4.dp)
                                                )
                                                Text(
                                                    text = formatProgressMetrics(context, rec, tot, downloadSpeedBps, downloadEtaSec),
                                                    style = MaterialTheme.typography.bodySmall,
                                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                                )
                                                if (downloadFallbackReason != null) {
                                                    Text(
                                                        text = downloadFallbackReason!!,
                                                        style = MaterialTheme.typography.bodySmall,
                                                        color = MaterialTheme.colorScheme.onSurfaceVariant
                                                    )
                                                }
                                            }
                                        }
                                        if (item.type == "file") {
                                            val isArchivedOnly = archivedOutboxIds.contains(item.id)
                                            if (isArchivedOnly) {
                                                Text(
                                                    text = "Saved",
                                                    style = MaterialTheme.typography.labelMedium,
                                                    color = Color(0xFF22C55E),
                                                )
                                            } else {
                                                val failedBefore = failedDownloadIds.contains(item.id)
                                                OutlinedButton(
                                                    onClick = {
                                                        if (appSettings.saveDestination == SaveDestination.AskEveryTime) {
                                                            pendingSaveItem = item
                                                            onSuppressRelock()
                                                            createDocLauncher.launch(item.filename ?: "mac-file")
                                                        } else {
                                                            startOutboxDownload(item, null)
                                                        }
                                                    },
                                                    enabled = downloadingId == null
                                                ) {
                                                    Text(
                                                        when {
                                                            downloadingId == item.id -> "Saving…"
                                                            failedBefore -> "Download Again"
                                                            else -> "Download"
                                                        }
                                                    )
                                                }
                                            }
                                        } else {
                                            OutlinedButton(
                                                onClick = {
                                                    val cb = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                                    cb.setPrimaryClip(ClipData.newPlainText("Transfer", item.text.orEmpty()))
                                                    ReceivedFromMacStore.recordReceived(context, item.copy(delivered = true))
                                                    Toast.makeText(context, "Copied to clipboard", Toast.LENGTH_SHORT).show()
                                                    scope.launch {
                                                        val acc = if (appSettings.preferUsbAoa) {
                                                            AoaTransport.findAccessory(context)?.takeIf { AoaTransport.hasPermission(context, it) }
                                                        } else null
                                                        if (acc != null) {
                                                            AoaTransport.ackOutboxItem(context, acc, pairedMac, item.id)
                                                        } else {
                                                            TransferClient.ackOutboxItem(pairedMac, item.id)
                                                        }
                                                        fetchOutboxPreferred(pairedMac, silent = true).onSuccess { applyRemoteOutbox(it) }
                                                    }
                                                }
                                            ) {
                                                Text("Copy")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if (queueItems.isNotEmpty()) {
                val hasFailed = queueItems.any { it.status == QueueStatus.Failed && !it.accessLost }
                item {
                    Row(
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Text("Transfers (${queueItems.size})", style = MaterialTheme.typography.titleMedium)
                        Row {
                            if (hasFailed) {
                                TextButton(onClick = { queue.retryAllFailed() }) {
                                    Text("Retry Failed")
                                }
                            }
                            TextButton(onClick = { queue.clearFinished() }) {
                                Text("Clear done")
                            }
                        }
                    }
                }

                items(queueItems, key = { it.id }) { item ->
                    QueueItemCard(
                        item = item,
                        onCancel = { queue.cancel(item.id) },
                        onRetry = { queue.retry(item.id) },
                        onReselect = {
                            reselectTargetId = item.id
                            onSuppressRelock()
                            reselectPicker.launch(arrayOf("*/*"))
                        }
                    )
                }
            }
        }
    }

    if (showClearOutboxDialog) {
        AlertDialog(
            containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
            onDismissRequest = { showClearOutboxDialog = false },
            title = { Text("Clear From Mac?") },
            text = {
                Text(
                    "Clear items from your phone's From Mac list, or also delete files downloaded by Airport from Downloads.",
                    style = MaterialTheme.typography.bodyMedium
                )
            },
            confirmButton = {
                Button(
                    onClick = {
                        dismissedOutboxIds = dismissedOutboxIds + outboxItems.map { it.id }
                        val deleted = ReceivedFromMacStore.clearAndDeleteFiles(context)
                        outboxItems = emptyList()
                        archivedOutboxIds = emptySet()
                        showClearOutboxDialog = false
                        Toast.makeText(
                            context,
                            if (deleted > 0) "Cleared list & deleted $deleted file(s)" else "Cleared From Mac list",
                            Toast.LENGTH_SHORT
                        ).show()
                    }
                ) { Text("Clear & Delete") }
            },
            dismissButton = {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TextButton(onClick = { showClearOutboxDialog = false }) { Text("Cancel") }
                    OutlinedButton(
                        onClick = {
                            dismissedOutboxIds = dismissedOutboxIds + outboxItems.map { it.id }
                            ReceivedFromMacStore.clear(context)
                            outboxItems = emptyList()
                            archivedOutboxIds = emptySet()
                            showClearOutboxDialog = false
                        }
                    ) { Text("Clear List Only") }
                }
            }
        )
    }

    if (showAddressDialog && pairedMac != null) {
        AddressEditDialog(
            initialHost = pairedMac.host,
            initialPort = pairedMac.port,
            onDismiss = { showAddressDialog = false },
            onSave = { host, port ->
                onUpdateAddress(host, port)
                healthStatus = null
                showAddressDialog = false
            }
        )
    }

    if (showTextDialog) {
        SendTextDialog(
            onDismiss = { showTextDialog = false },
            onSend = { text ->
                queue.enqueueText(text)
                showTextDialog = false
            },
            onSendBle = { text ->
                showTextDialog = false
                val perms = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
                } else {
                    arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
                }
                val allGranted = perms.all {
                    ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED
                }
                if (allGranted) {
                    sendViaBleNow(text)
                } else {
                    pendingBleText = text
                    blePermLauncher.launch(perms)
                }
            }
        )
    }

    if (showSettingsDialog) {
        SettingsDialog(
            themeSettings = themeSettings,
            appSettings = appSettings,
            pairedMac = pairedMac,
            onThemeChanged = onThemeChanged,
            onAppSettingsChanged = onAppSettingsChanged,
            onRequestEnableAppLock = onRequestEnableAppLock,
            onEditAddress = {
                showSettingsDialog = false
                showAddressDialog = true
            },
            onUnpair = {
                val current = pairedMac
                showSettingsDialog = false
                if (current != null) {
                    scope.launch {
                        TransferClient.unpair(current)
                        onUnpaired()
                    }
                }
            },
            onDismiss = { showSettingsDialog = false }
        )
    }
}

@Composable
private fun SurfaceCard(content: @Composable () -> Unit) {
    Card(
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outline.copy(alpha = 0.45f)),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
        modifier = Modifier.fillMaxWidth(),
        content = { content() }
    )
}

@Composable
private fun QueueItemCard(
    item: QueueItem,
    onCancel: () -> Unit,
    onRetry: () -> Unit,
    onReselect: () -> Unit,
) {
    val context = LocalContext.current
    SurfaceCard {
        Column(
            modifier = Modifier.padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Text(text = item.displayTitle, style = MaterialTheme.typography.titleSmall)
            val statusLabel = when (item.status) {
                QueueStatus.Queued -> "Queued"
                QueueStatus.Sending -> "Sending…"
                QueueStatus.Sent -> "Completed"
                QueueStatus.Failed -> "Failed"
                QueueStatus.Cancelled -> "Cancelled"
            }
            Text(
                text = statusLabel,
                style = MaterialTheme.typography.labelMedium,
                color = when (item.status) {
                    QueueStatus.Failed -> MaterialTheme.colorScheme.error
                    QueueStatus.Sent -> Color(0xFF22C55E)
                    else -> MaterialTheme.colorScheme.onSurfaceVariant
                }
            )

            if (item.status == QueueStatus.Sending) {
                val total = item.totalBytes
                if (total != null && total > 0L) {
                    val progress = (item.bytesSent.toFloat() / total.toFloat()).coerceIn(0f, 1f)
                    LinearProgressIndicator(progress = { progress }, modifier = Modifier.fillMaxWidth())
                    Text(
                        text = formatProgressMetrics(context, item.bytesSent, total, item.speedBytesPerSec, item.etaSeconds),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                } else {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                }
                if (item.fallbackReason != null) {
                    Text(
                        text = item.fallbackReason,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }

            if (item.detail != null) {
                Text(
                    text = item.detail,
                    style = MaterialTheme.typography.bodySmall,
                    color = if (item.status == QueueStatus.Failed) {
                        MaterialTheme.colorScheme.error
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    }
                )
            }

            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (item.status == QueueStatus.Queued || item.status == QueueStatus.Sending) {
                    OutlinedButton(onClick = onCancel) { Text("Cancel") }
                }
                if (item.status == QueueStatus.Failed || item.status == QueueStatus.Cancelled) {
                    if (item.accessLost) {
                        OutlinedButton(onClick = onReselect) { Text("Select File Again") }
                    } else {
                        OutlinedButton(onClick = onRetry) { Text("Send Again") }
                    }
                }
            }
        }
    }
}

@Composable
private fun SettingsDialog(
    themeSettings: ThemeSettings,
    appSettings: AppSettings,
    pairedMac: PairedMac?,
    onThemeChanged: (ThemeSettings) -> Unit,
    onAppSettingsChanged: (AppSettings) -> Unit,
    onRequestEnableAppLock: (Boolean) -> Unit,
    onEditAddress: () -> Unit,
    onUnpair: () -> Unit,
    onDismiss: () -> Unit,
) {
    AlertDialog(
        containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
        onDismissRequest = onDismiss,
        title = { Text("Settings") },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                Text("Appearance", style = MaterialTheme.typography.titleSmall)
                ThemeMode.entries.forEach { mode ->
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        RadioButton(
                            selected = themeSettings.mode == mode,
                            onClick = { onThemeChanged(themeSettings.copy(mode = mode)) }
                        )
                        Text(mode.name, style = MaterialTheme.typography.bodyMedium)
                    }
                }
                Row(
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("AMOLED black", style = MaterialTheme.typography.bodyMedium)
                        Text(
                            "True black background in dark mode",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Switch(
                        checked = themeSettings.amoledBlack,
                        onCheckedChange = { onThemeChanged(themeSettings.copy(amoledBlack = it)) }
                    )
                }

                Text("Where to save Mac files", style = MaterialTheme.typography.titleSmall)
                SaveDestination.entries.forEach { dest ->
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        RadioButton(
                            selected = appSettings.saveDestination == dest,
                            onClick = { onAppSettingsChanged(appSettings.copy(saveDestination = dest)) }
                        )
                        Text(dest.label, style = MaterialTheme.typography.bodyMedium)
                    }
                }

                Text("Auto-delete downloaded Mac files", style = MaterialTheme.typography.titleSmall)
                listOf(
                    0 to "Never",
                    1 to "After 1 day",
                    7 to "After 7 days",
                    30 to "After 30 days",
                ).forEach { (days, label) ->
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        RadioButton(
                            selected = appSettings.receivedRetentionDays == days,
                            onClick = { onAppSettingsChanged(appSettings.copy(receivedRetentionDays = days)) }
                        )
                        Text(label, style = MaterialTheme.typography.bodyMedium)
                    }
                }

                Text("Transfers", style = MaterialTheme.typography.titleSmall)
                Row(
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Prefer USB (AOA)", style = MaterialTheme.typography.bodyMedium)
                        Text(
                            "Use wired USB when connected",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Switch(
                        checked = appSettings.preferUsbAoa,
                        onCheckedChange = { onAppSettingsChanged(appSettings.copy(preferUsbAoa = it)) }
                    )
                }
                Row(
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Auto-clear completed", style = MaterialTheme.typography.bodyMedium)
                        Text(
                            "Remove sent files from queue automatically",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Switch(
                        checked = appSettings.autoClearCompleted,
                        onCheckedChange = { onAppSettingsChanged(appSettings.copy(autoClearCompleted = it)) }
                    )
                }

                Text("Security", style = MaterialTheme.typography.titleSmall)
                Row(
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("App Lock", style = MaterialTheme.typography.bodyMedium)
                        Text(
                            "Require fingerprint, face, or screen lock to open Airport",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Switch(
                        checked = appSettings.appLockEnabled,
                        onCheckedChange = onRequestEnableAppLock
                    )
                }

                if (pairedMac != null) {
                    Text("Paired Mac", style = MaterialTheme.typography.titleSmall)
                    Text(
                        "${pairedMac.host}:${pairedMac.port}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = onEditAddress) { Text("Edit Address") }
                        OutlinedButton(onClick = onUnpair) { Text("Unpair") }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text("Done") }
        }
    )
}

@Composable
private fun AddressEditDialog(
    initialHost: String,
    initialPort: Int,
    onDismiss: () -> Unit,
    onSave: (String, Int) -> Unit,
) {
    var host by remember { mutableStateOf(initialHost) }
    var portStr by remember { mutableStateOf(initialPort.toString()) }

    AlertDialog(
        containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
        onDismissRequest = onDismiss,
        title = { Text("Mac Address") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = host,
                    onValueChange = { host = it },
                    label = { Text("Host / IP") },
                    singleLine = true
                )
                OutlinedTextField(
                    value = portStr,
                    onValueChange = { portStr = it },
                    label = { Text("Port") },
                    singleLine = true
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val port = portStr.toIntOrNull()?.takeIf { it in 1..65535 } ?: initialPort
                    if (host.isNotBlank()) onSave(host.trim(), port)
                }
            ) { Text("Save") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        }
    )
}

@Composable
private fun SendTextDialog(
    onDismiss: () -> Unit,
    onSend: (String) -> Unit,
    onSendBle: (String) -> Unit,
) {
    var text by remember { mutableStateOf("") }
    AlertDialog(
        containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
        onDismissRequest = onDismiss,
        title = { Text("Send Text or Link") },
        text = {
            OutlinedTextField(
                value = text,
                onValueChange = { text = it },
                label = { Text("Text or URL") },
                minLines = 3,
                maxLines = 6,
                modifier = Modifier.fillMaxWidth()
            )
        },
        confirmButton = {
            Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                TextButton(
                    onClick = { if (text.isNotBlank()) onSendBle(text) }
                ) { Text("Send BLE") }
                TextButton(
                    onClick = { if (text.isNotBlank()) onSend(text) }
                ) { Text("Send") }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        }
    )
}

@Composable
private fun StatusBanner(text: String, isError: Boolean) {
    Card(
        shape = RoundedCornerShape(12.dp),
        colors = CardDefaults.cardColors(
            containerColor = if (isError) {
                MaterialTheme.colorScheme.errorContainer
            } else {
                MaterialTheme.colorScheme.primaryContainer
            }
        ),
        modifier = Modifier.fillMaxWidth()
    ) {
        Text(
            text = text,
            color = if (isError) {
                MaterialTheme.colorScheme.onErrorContainer
            } else {
                MaterialTheme.colorScheme.onPrimaryContainer
            },
            style = MaterialTheme.typography.bodySmall,
            modifier = Modifier.padding(10.dp)
        )
    }
}

private fun formatProgressMetrics(
    context: Context,
    sent: Long,
    total: Long,
    speedBps: Long?,
    etaSeconds: Long?,
): String {
    val base = "${Formatter.formatFileSize(context, sent)} / ${Formatter.formatFileSize(context, total)}"
    val speedStr = speedBps?.let { "${Formatter.formatFileSize(context, it)}/s" }
    val etaStr = etaSeconds?.let { sec ->
        when {
            sec < 60L -> "${sec}s left"
            sec < 3600L -> "${sec / 60}m ${sec % 60}s left"
            else -> "${sec / 3600}h ${(sec % 3600) / 60}m left"
        }
    }
    return listOfNotNull(base, speedStr, etaStr).joinToString(" · ")
}

private suspend fun collectTreeFiles(context: Context, treeUri: Uri): List<PickedFile> = withContext(Dispatchers.IO) {
    val result = mutableListOf<PickedFile>()
    val resolver = context.contentResolver
    val rootDocId = DocumentsContract.getTreeDocumentId(treeUri)
    val rootName = rootDocId.substringAfterLast('/').substringAfterLast(':').ifBlank { "Folder" }

    fun walk(parentDocId: String, prefix: String) {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        resolver.query(
            childrenUri,
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_SIZE,
            ),
            null,
            null,
            null
        )?.use { cursor ->
            val idIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
            val sizeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
            while (cursor.moveToNext()) {
                val docId = if (idIdx >= 0) cursor.getString(idIdx) else continue
                val name = (if (nameIdx >= 0) cursor.getString(nameIdx) else null) ?: "item"
                val mime = if (mimeIdx >= 0) cursor.getString(mimeIdx) else ""
                val rel = if (prefix.isEmpty()) name else "$prefix/$name"
                if (mime == DocumentsContract.Document.MIME_TYPE_DIR) {
                    walk(docId, rel)
                } else {
                    val size = if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) cursor.getLong(sizeIdx).takeIf { it >= 0L } else null
                    val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                    result.add(PickedFile(uri = docUri, name = name, sizeBytes = size, relativePath = rel))
                }
            }
        }
    }

    walk(rootDocId, rootName)
    result
}
