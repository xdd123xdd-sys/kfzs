package dshkfzs.dsh_app

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.Rect
import android.graphics.Color
import android.graphics.drawable.Drawable
import android.media.AudioManager
import android.media.ExifInterface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Display
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.Text
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import dshkfzs.dsh_app.answer.AnswerOverlayService
import dshkfzs.dsh_app.answer.AnswerProjectionActivity
import dshkfzs.dsh_app.autoclicker.AutoClickerAccessibilityService
import dshkfzs.dsh_app.autoclicker.ClickPoint
import dshkfzs.dsh_app.companion.CompanionAssistant
import dshkfzs.dsh_app.mlkit.MlKitRuntime
import dshkfzs.dsh_app.launch.LaunchScreen
import dshkfzs.dsh_app.launch.LaunchThemeSync
import dshkfzs.dsh_app.phone.PhoneControl
import dshkfzs.dsh_app.remote.RemoteBackgroundService
import dshkfzs.dsh_app.runtime.AndroidBackgroundProtection
import dshkfzs.dsh_app.runtime.LaunchStart
import dshkfzs.dsh_app.text.CachedTextActions
import java.io.ByteArrayOutputStream
import java.lang.ref.WeakReference
import java.util.TimeZone

class MainActivity : FlutterActivity() {
    private var appChannel: MethodChannel? = null
    private var autoClickerPickResult: MethodChannel.Result? = null
    private val assistantMain = Handler(Looper.getMainLooper())
    private var assistantYield: MethodChannel.Result? = null
    private val assistantYieldTimeout = Runnable { finishAssistantYield(false) }

    /** The selection toolbar's text actions, asked of the engine once (see [CachedTextActions]). */
    private var textActions: CachedTextActions? = null

    /**
     * One engine per process, outliving this activity: swiping the app away from recents keeps
     * Dart running, and with it the event subscriptions behind turn-finished / needs-you
     * notifications. Plugins are registered once, with the engine.
     */
    override fun provideFlutterEngine(context: Context): FlutterEngine = DshFlutterEngine.getOrCreate(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    /**
     * This activity's own <meta-data> (normal theme, Flutter deep linking off), whichever launcher
     * alias opened it: Flutter reads it for getComponentName(), which is the alias — that has
     * none of it, and is disabled once the user picks another 桌面图标 (icons/).
     */
    override fun getMetaData(): Bundle? =
        packageManager.getActivityInfo(ComponentName(this, MainActivity::class.java), PackageManager.GET_META_DATA).metaData

    override fun onCreate(savedInstanceState: Bundle?) {
        // 「打开 App 时自动启动」: 空分助手 boots while Flutter starts, not after its first frame.
        LaunchStart.onActivityCreate(this)
        // 启动画面: the first activity of a cold start hands the system's launch window to Dart's.
        val launchVariant = LaunchScreen.onActivityCreate(this, coldDart = FlutterEngineCache.getInstance().get(ENGINE_ID) == null)
        // Recreated, or reopened from recents: the launch intent is an old notification tap or
        // link that was handled back then. Don't let the plugins route it again.
        if (savedInstanceState != null || intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) {
            intent.action = Intent.ACTION_MAIN
            intent.replaceExtras(Bundle())
        }
        super.onCreate(savedInstanceState)
        // Fully transparent system bars, no OEM scrim behind the gesture handle.
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
            window.isStatusBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) window.setDecorFitsSystemWindows(false)
        // The app's sounds follow the media volume (feel/FeelPlugin.kt): Android 8 points idle volume
        // keys at the ringer, 9 and later already at media.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) volumeControlStream = AudioManager.STREAM_MUSIC
        current = WeakReference(this)
        // After LaunchScreen read what this launch's splash showed: the next ones show the icon
        // (and launch screen) chosen now (Android 13+), off the UI thread.
        LaunchThemeSync.syncAsync(this, preReadVariant = launchVariant)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        cachedMaxMode = null
        // Light / dark: a custom launch screen's plain splash colour (the page's) may change with it.
        LaunchThemeSync.syncAsync(this)
        // The language: other apps' text actions are named in it.
        textActions?.forget()
    }

    override fun onStart() {
        startedCount++
        super.onStart()
        RemoteBackgroundService.onHostStarted(applicationContext)
        AndroidBackgroundProtection.get(this).setAppVisible(true)
    }

    override fun onStop() {
        startedCount = (startedCount - 1).coerceAtLeast(0)
        RemoteBackgroundService.onHostStopped()
        AndroidBackgroundProtection.get(this).setAppVisible(false)
        super.onStop()
        PhoneControl.peek()?.onAppVisibilityChanged(resumed = false)
        finishAssistantYield(true)
    }

    override fun onResume() {
        super.onResume()
        dshkfzs.dsh_app.companion.CompanionNoticesPlugin.refreshBindingIfEnabled(this)
        dshkfzs.dsh_app.phone.background.BackgroundControl.peek()?.let { bg ->
            (PhoneControl.peek()?.background ?: bg).restoreKeptChannel()
        }
        PhoneControl.peek()?.onAppVisibilityChanged(resumed = true)
        inForeground = true
        // Another app may have been changed meanwhile.
        textActions?.forget()
        applyRefreshRate()
    }

    /**
     * The window's preferred display mode, from the in-app refresh-rate setting.
     *
     * `preferredDisplayModeId = 0` means "no preference": the system picks, and its own
     * refresh-rate setting and power saving still decide. Apps that never ask stay at 60 or
     * 90 Hz on some 120 Hz phones (OriginOS, HyperOS, ColorOS); once an app does ask, those
     * systems show their per-app switch as an in-app setting – hence the setting in 设置 › 性能.
     *
     * auto: fastest mode while Flutter is producing frames, released after the last one.
     * max: pinned. system: never declared.
     */
    private fun applyRefreshRate() {
        val want = if (inForeground && (refreshMode == "max" || (refreshMode != "system" && framesActive))) {
            maxDisplayMode()
        } else null
        val target = want?.modeId ?: 0
        if (window.attributes.preferredDisplayModeId != target) {
            window.attributes = window.attributes.apply { preferredDisplayModeId = target }
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val cached = votedView?.get()
        val view = if (cached != null && cached.isAttachedToWindow) {
            cached
        } else {
            flutterSurfaceView(findViewById<View>(FlutterActivity.FLUTTER_VIEW_ID)) ?: return
        }
        if (view !== cached) {
            votedView = WeakReference(view)
            // Coming back from the background, onResume runs before the surface is made again.
            view.holder.addCallback(object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) = applyRefreshRate()
                override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
                override fun surfaceDestroyed(holder: SurfaceHolder) {}
            })
        }
        val surface = view.holder.surface
        if (surface.isValid) surface.setFrameRate(want?.refreshRate ?: 0f, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
    }

    private fun maxDisplayMode(): Display.Mode? {
        @Suppress("DEPRECATION")
        val display = windowManager.defaultDisplay
        val now = display.mode
        val cached = cachedMaxMode
        if (cached != null && display.displayId == cachedDisplayId &&
            now.physicalWidth == cachedWidth && now.physicalHeight == cachedHeight) {
            return cached
        }
        val best = display.supportedModes
            .filter { it.physicalWidth == now.physicalWidth && it.physicalHeight == now.physicalHeight }
            .maxByOrNull { it.refreshRate }
        cachedDisplayId = display.displayId
        cachedWidth = now.physicalWidth
        cachedHeight = now.physicalHeight
        cachedMaxMode = best
        return best
    }

    private var cachedMaxMode: Display.Mode? = null
    private var cachedDisplayId: Int = Display.INVALID_DISPLAY
    private var cachedWidth: Int = 0
    private var cachedHeight: Int = 0

    /** Flutter's SurfaceView, which [applyRefreshRate] also votes on. */
    private var votedView: WeakReference<SurfaceView>? = null

    private fun flutterSurfaceView(view: View?): SurfaceView? {
        if (view is SurfaceView) return view
        if (view is ViewGroup) {
            for (index in 0 until view.childCount) {
                flutterSurfaceView(view.getChildAt(index))?.let { return it }
            }
        }
        return null
    }

    override fun onPause() {
        inForeground = false
        applyRefreshRate()
        super.onPause()
        PhoneControl.peek()?.onAppVisibilityChanged(resumed = false)
    }

    private fun finishAssistantYield(stopped: Boolean) {
        assistantMain.removeCallbacks(assistantYieldTimeout)
        assistantYield?.success(stopped)
        assistantYield = null
    }

    /** Per activity: the handler acts on this activity, so it goes with it (see [cleanUpFlutterEngine]). */
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        textActions = CachedTextActions.install(flutterEngine)
        appChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dsh/app")
        appChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "getTimeZoneId" -> result.success(TimeZone.getDefault().id)
                "companionAssistantStatus" -> result.success(mapOf(
                    "selected" to CompanionAssistant.selected(this),
                    "sharePage" to CompanionAssistant.sharePage(this),
                    "calendarAllowed" to (checkSelfPermission(Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED),
                ))
                "requestCompanionCalendar" -> {
                    requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR), CALENDAR_PERMISSION_REQUEST)
                    result.success(null)
                }
                "openCompanionPermissions" -> {
                    startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
                    result.success(null)
                }
                "configureCompanionAssistantPage" -> {
                    CompanionAssistant.setSharePage(this, call.arguments as Boolean)
                    result.success(null)
                }
                "openCompanionAssistantSettings" -> result.success(CompanionAssistant.openSettings(this))
                "yieldCompanionAssistant" -> {
                    if (!inForeground) {
                        result.success(true)
                    } else {
                        assistantYield = result
                        if (moveTaskToBack(true)) assistantMain.postDelayed(assistantYieldTimeout, 2_000)
                        else finishAssistantYield(false)
                    }
                }
                "initializePairingScanner" -> {
                    try {
                        dshkfzs.dsh_app.mlkit.MlKitRuntime.initialize(applicationContext)
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("scanner_initialization_failed", "The barcode scanner could not be initialized", null)
                    }
                }
                // A browser sign-in finished (a Custom Tab on top of this task): clearing down
                // to this activity closes the tab and shows the app again.
                // 设置 → 性能 → 刷新率: auto | max | system, and whether Flutter is drawing.
                "setRefreshRateMode" -> {
                    when (call.argument<String>("mode")) {
                        "auto", "max", "system" -> refreshMode = call.argument<String>("mode")!!
                    }
                    applyRefreshRate()
                    result.success(null)
                }
                "setFrameActive" -> {
                    framesActive = call.argument<Boolean>("active") ?: framesActive
                    applyRefreshRate()
                    result.success(null)
                }
                "bringToFront" -> {
                    startActivity(
                        Intent(this, MainActivity::class.java)
                            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                    )
                    result.success(null)
                }
                "openApp" -> {
                    val pkg = call.argument<String>("package")
                    val launched = if (pkg.isNullOrEmpty()) false else runCatching {
                        val intent = packageManager.getLaunchIntentForPackage(pkg) ?: return@runCatching false
                        startActivity(intent)
                        true
                    }.getOrDefault(false)
                    result.success(launched)
                }
                "appIcon" -> {
                    val pkg = call.argument<String>("package")
                    if (pkg.isNullOrEmpty()) {
                        result.success(null)
                    } else {
                        val bytes = runCatching {
                            renderAppIcon(packageManager.getApplicationIcon(pkg))
                        }.getOrNull()
                        result.success(bytes)
                    }
                }
                "installedApps" -> {
                    val apps = runCatching {
                        val launchIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
                        packageManager.queryIntentActivities(launchIntent, 0)
                            .mapNotNull { info ->
                                val pkg = info.activityInfo?.packageName ?: return@mapNotNull null
                                if (pkg == packageName) return@mapNotNull null
                                val label = runCatching { info.loadLabel(packageManager).toString() }
                                    .getOrNull().orEmpty().ifBlank { pkg }
                                mapOf("package" to pkg, "label" to label)
                            }
                            .distinctBy { it["package"] }
                            .sortedBy { it["label"].orEmpty().lowercase() }
                    }.getOrDefault(emptyList())
                    result.success(apps)
                }
                "answerOverlayStart" -> {
                    AnswerOverlayService.pendingBankPath = call.argument<String>("bankPath")
                    AnswerOverlayService.pendingApiKey = call.argument<String>("apiKey") ?: ""
                    AnswerOverlayService.pendingModel = call.argument<String>("model") ?: "deepseek-flash"
                    if (!Settings.canDrawOverlays(this)) {
                        runCatching {
                            startActivity(
                                Intent(
                                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                    Uri.parse("package:$packageName"),
                                ),
                            )
                        }
                        result.success("overlay_permission")
                    } else if (AnswerOverlayService.running) {
                        result.success("running")
                    } else {
                        runCatching { startActivity(Intent(this, AnswerProjectionActivity::class.java)) }
                        result.success("requesting_projection")
                    }
                }
                "answerOverlayStop" -> {
                    AnswerOverlayService.stop(this)
                    result.success(true)
                }
                "answerOverlayRunning" -> result.success(AnswerOverlayService.running)
                "openNotificationSettings" -> {
                    val opened = runCatching {
                        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        } else {
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
                        }
                        startActivity(intent)
                        true
                    }.getOrDefault(false)
                    result.success(opened)
                }
                "autoClickerStatus" -> {
                    val service = AutoClickerAccessibilityService.instance
                    result.success(
                        mapOf(
                            "connected" to (service != null),
                            "enabled" to AutoClickerAccessibilityService.isEnabled(this),
                            "running" to AutoClickerAccessibilityService.running,
                            "controller" to (service?.isControllerVisible() == true),
                            "hasConfig" to (service?.hasConfig() == true),
                            "points" to (service?.currentPoints()?.map { mapOf("x" to it.x.toDouble(), "y" to it.y.toDouble()) } ?: emptyList()),
                        ),
                    )
                }
                "autoClickerShowController" -> {
                    val service = AutoClickerAccessibilityService.instance
                    if (service == null) {
                        result.error("auto_clicker_off", "请先开启连点器无障碍服务", null)
                    } else {
                        service.updateConfig(
                            parseClickPoints(call.argument<Any>("points")),
                            (call.argument<Number>("intervalMs")?.toLong() ?: 500L),
                            (call.argument<Number>("loops")?.toInt() ?: 1),
                            (call.argument<Number>("loopDelayMs")?.toLong() ?: 1000L),
                            (call.argument<Number>("pressDurationMs")?.toLong() ?: 50L),
                        )
                        result.success(service.showController(true))
                    }
                }
                "autoClickerHideController" -> {
                    val service = AutoClickerAccessibilityService.instance
                    result.success(service?.hideController() ?: true)
                }
                "autoClickerUpdateConfig" -> {
                    val service = AutoClickerAccessibilityService.instance
                    if (service == null) {
                        result.success(false)
                    } else {
                        service.updateConfig(
                            parseClickPoints(call.argument<Any>("points")),
                            (call.argument<Number>("intervalMs")?.toLong() ?: 500L),
                            (call.argument<Number>("loops")?.toInt() ?: 1),
                            (call.argument<Number>("loopDelayMs")?.toLong() ?: 1000L),
                            (call.argument<Number>("pressDurationMs")?.toLong() ?: 50L),
                        )
                        result.success(true)
                    }
                }
                "autoClickerOpenSettings" -> {
                    val opened = runCatching {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                        true
                    }.getOrDefault(false)
                    result.success(opened)
                }
                "autoClickerPickPoints" -> {
                    val service = AutoClickerAccessibilityService.instance
                    if (service == null) {
                        result.error("auto_clicker_off", "请先开启连点器无障碍服务", null)
                    } else if (autoClickerPickResult != null) {
                        result.error("busy", "取点界面已经打开", null)
                    } else {
                        val points = parseClickPoints(call.argument<Any>("points"))
                        service.updateConfig(
                            points,
                            (call.argument<Number>("intervalMs")?.toLong() ?: 500L),
                            (call.argument<Number>("loops")?.toInt() ?: 1),
                            (call.argument<Number>("loopDelayMs")?.toLong() ?: 1000L),
                            (call.argument<Number>("pressDurationMs")?.toLong() ?: 50L),
                        )
                        autoClickerPickResult = result
                        val started = service.startPointPicker(points) { picked ->
                            val pending = autoClickerPickResult
                            autoClickerPickResult = null
                            runOnUiThread {
                                pending?.success(
                                    picked?.map { mapOf("x" to it.x.toDouble(), "y" to it.y.toDouble()) },
                                )
                            }
                        }
                        if (!started) {
                            autoClickerPickResult = null
                            result.error("busy", "取点界面已打开", null)
                        }
                    }
                }
                "autoClickerStart" -> {
                    val service = AutoClickerAccessibilityService.instance
                    if (service == null) {
                        result.error("auto_clicker_off", "请先开启连点器无障碍服务", null)
                    } else {
                        val points = parseClickPoints(call.argument<Any>("points"))
                        if (points.isEmpty()) {
                            result.error("no_points", "请先选择点击点位", null)
                        } else {
                            val interval = (call.argument<Number>("intervalMs")?.toLong() ?: 500L)
                            val loops = (call.argument<Number>("loops")?.toInt() ?: 1)
                            val loopDelay = (call.argument<Number>("loopDelayMs")?.toLong() ?: 1000L)
                            val press = (call.argument<Number>("pressDurationMs")?.toLong() ?: 50L)
                            val started = service.startSequence(points, interval, loops, loopDelay, press)
                            if (started) {
                                result.success(true)
                            } else {
                                result.error("start_failed", "启动连点失败", null)
                            }
                        }
                    }
                }
                "autoClickerStop" -> {
                    AutoClickerAccessibilityService.instance?.stopSequence()
                    result.success(true)
                }
                "answerDetectQuestionBox" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.error("bad_args", "缺少图片路径", null)
                    } else {
                        val bitmap = runCatching { decodeAnswerBitmapOriented(path) }.getOrNull()
                        if (bitmap == null) {
                            result.error("decode_failed", "无法读取图片", null)
                        } else {
                            runCatching { MlKitRuntime.initialize(applicationContext) }
                            val recognizer = TextRecognition.getClient(ChineseTextRecognizerOptions.Builder().build())
                            recognizer.process(InputImage.fromBitmap(bitmap, 0))
                                .addOnSuccessListener { text ->
                                    try {
                                        val fullText = text.text.trim()
                                        val cropRect = detectAnswerQuestionRect(text, bitmap.width, bitmap.height)
                                        val rectMap = cropRect?.let {
                                            mapOf(
                                                "left" to it.left.toDouble() / bitmap.width,
                                                "top" to it.top.toDouble() / bitmap.height,
                                                "right" to it.right.toDouble() / bitmap.width,
                                                "bottom" to it.bottom.toDouble() / bitmap.height,
                                            )
                                        }
                                        val width = bitmap.width
                                        val height = bitmap.height
                                        val out = ByteArrayOutputStream()
                                        bitmap.compress(Bitmap.CompressFormat.JPEG, 88, out)
                                        bitmap.recycle()
                                        recognizer.close()
                                        result.success(mapOf(
                                            "text" to fullText,
                                            "bytes" to out.toByteArray(),
                                            "rect" to rectMap,
                                            "width" to width,
                                            "height" to height,
                                        ))
                                    } catch (error: Exception) {
                                        bitmap.recycle()
                                        recognizer.close()
                                        result.error("detect_failed", error.message, null)
                                    }
                                }
                                .addOnFailureListener { error ->
                                    bitmap.recycle()
                                    recognizer.close()
                                    result.error("ocr_failed", error.message, null)
                                }
                        }
                    }
                }
                "answerOcrImage" -> {
                    val path = call.argument<String>("path")
                    val bytes = call.argument<ByteArray>("bytes")
                    if (bytes == null && path.isNullOrEmpty()) {
                        result.error("bad_args", "缺少图片数据", null)
                    } else {
                        val bitmap = if (bytes != null) {
                            runCatching { BitmapFactory.decodeByteArray(bytes, 0, bytes.size) }.getOrNull()
                        } else {
                            runCatching { decodeAnswerBitmap(path!!) }.getOrNull()
                        }
                        if (bitmap == null) {
                            result.error("decode_failed", "无法读取图片", null)
                        } else {
                            runCatching { MlKitRuntime.initialize(applicationContext) }
                            val recognizer = TextRecognition.getClient(ChineseTextRecognizerOptions.Builder().build())
                            recognizer.process(InputImage.fromBitmap(bitmap, 0))
                                .addOnSuccessListener { text ->
                                    bitmap.recycle()
                                    recognizer.close()
                                    result.success(text.text)
                                }
                                .addOnFailureListener { error ->
                                    bitmap.recycle()
                                    recognizer.close()
                                    result.error("ocr_failed", error.message, null)
                                }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun parseClickPoints(raw: Any?): List<ClickPoint> {
        if (raw !is List<*>) return emptyList()
        return raw.mapNotNull { item ->
            if (item !is Map<*, *>) return@mapNotNull null
            val x = (item["x"] as? Number)?.toFloat() ?: return@mapNotNull null
            val y = (item["y"] as? Number)?.toFloat() ?: return@mapNotNull null
            ClickPoint(x.coerceIn(0f, 1f), y.coerceIn(0f, 1f))
        }
    }

    private fun detectAnswerQuestionRect(text: Text, width: Int, height: Int): Rect? {
        data class TextLine(val box: Rect, val text: String)
        val lines = ArrayList<TextLine>()
        for (block in text.textBlocks) {
            for (line in block.lines) {
                val trimmed = line.text.trim()
                if (trimmed.isEmpty()) continue
                val box = line.boundingBox ?: continue
                if (box.width() <= 0 || box.height() <= 0) continue
                lines.add(TextLine(box, trimmed))
            }
        }
        if (lines.isEmpty()) return null
        lines.sortBy { it.box.top }

        fun isQuestionStart(t: String): Boolean {
            if (Regex("^\\d{1,3}\\s*[.、)）]").containsMatchIn(t)) return true
            if (Regex("^[一二三四五六七八九十]+[、.]\\s").containsMatchIn(t)) return true
            return false
        }

        // Find all question-start indices
        val qStarts = ArrayList<Int>()
        for (i in lines.indices) {
            if (isQuestionStart(lines[i].text)) qStarts.add(i)
        }

        val centerY = height / 2f
        val centerX = width / 2f

        // If we found question boundaries, pick the question closest to image center
        if (qStarts.size >= 2) {
            var bestStart = qStarts[0]
            var bestEnd = qStarts[1] - 1
            var bestDist = Float.MAX_VALUE
            for (qi in qStarts.indices) {
                val s = qStarts[qi]
                val e = if (qi + 1 < qStarts.size) qStarts[qi + 1] - 1 else lines.size - 1
                val midY = (lines[s].box.top + lines[e].box.bottom) / 2f
                val midX = (lines[s].box.left + lines[e].box.right) / 2f
                val d = (midY - centerY) * (midY - centerY) + (midX - centerX) * (midX - centerX)
                if (d < bestDist) { bestDist = d; bestStart = s; bestEnd = e }
            }
            var left = width; var top = height; var right = 0; var bottom = 0
            for (i in bestStart..bestEnd) {
                val b = lines[i].box
                left = minOf(left, b.left); top = minOf(top, b.top)
                right = maxOf(right, b.right); bottom = maxOf(bottom, b.bottom)
            }
            val pH = ((bottom - top) * 0.08f).toInt().coerceIn(8, 40)
            val pW = ((right - left) * 0.04f).toInt().coerceIn(6, 30)
            val l = maxOf(0, left - pW); val t = maxOf(0, top - pH)
            val r = minOf(width, right + pW); val b = minOf(height, bottom + pH)
            if (r - l < width * 0.12f || b - t < height * 0.03f) return null
            return Rect(l, t, r, b)
        }

        // Fallback: no question numbers detected — use center-line expand
        val centerIdx = lines.indices.minByOrNull { i ->
            val lc = lines[i].box
            val cy = (lc.top + lc.bottom) / 2f
            val cx = (lc.left + lc.right) / 2f
            (cy - centerY) * (cy - centerY) + (cx - centerX) * (cx - centerX)
        } ?: 0
        var topIdx = centerIdx
        for (i in centerIdx - 1 downTo 0) {
            if (isQuestionStart(lines[i].text)) break
            topIdx = i
        }
        var bottomIdx = centerIdx
        for (i in centerIdx + 1 until lines.size) {
            if (isQuestionStart(lines[i].text)) break
            bottomIdx = i
        }
        var left = width; var top = height; var right = 0; var bottom = 0
        for (i in topIdx..bottomIdx) {
            val b = lines[i].box
            left = minOf(left, b.left); top = minOf(top, b.top)
            right = maxOf(right, b.right); bottom = maxOf(bottom, b.bottom)
        }
        val pH = ((bottom - top) * 0.08f).toInt().coerceIn(8, 40)
        val pW = ((right - left) * 0.04f).toInt().coerceIn(6, 30)
        val l = maxOf(0, left - pW); val t = maxOf(0, top - pH)
        val r = minOf(width, right + pW); val b = minOf(height, bottom + pH)
        if (r - l < width * 0.12f || b - t < height * 0.03f) return null
        return Rect(l, t, r, b)
    }

    private fun decodeAnswerBitmapOriented(path: String): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        val maxDim = maxOf(bounds.outWidth, bounds.outHeight)
        while (maxDim / sample > 1600) sample *= 2
        val raw = BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { inSampleSize = sample }) ?: return null
        val orientation = runCatching {
            ExifInterface(path).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.postRotate(90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.postRotate(270f)
                matrix.postScale(-1f, 1f)
            }
        }
        if (matrix.isIdentity) return raw
        val rotated = runCatching { Bitmap.createBitmap(raw, 0, 0, raw.width, raw.height, matrix, true) }.getOrNull()
        if (rotated != null && rotated !== raw) raw.recycle()
        return rotated
    }

    private fun decodeAnswerBitmap(path: String): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        val maxDim = maxOf(bounds.outWidth, bounds.outHeight)
        while (maxDim / sample > 1600) sample *= 2
        return BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { inSampleSize = sample })
    }

    private fun renderAppIcon(drawable: Drawable, size: Int = 144): ByteArray {
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        try {
            val canvas = Canvas(bitmap)
            drawable.setBounds(0, 0, size, size)
            drawable.draw(canvas)
            val out = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
            return out.toByteArray()
        } finally {
            bitmap.recycle()
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        finishAssistantYield(false)
        appChannel?.setMethodCallHandler(null)
        appChannel = null
        textActions = null
        votedView = null
        cachedMaxMode = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    // Back on the home screen sends the app to the background instead of finishing the activity
    // (Android 12's default for launcher roots): coming back finds it as it was.
    override fun popSystemNavigator(): Boolean = moveTaskToBack(true)

    /** Flutter produced motion frames recently (owned solely by RefreshRateService in auto mode). */
    private var framesActive = false

    companion object {
        private const val ENGINE_ID = "dsh-main"
        private const val CALENDAR_PERMISSION_REQUEST = 441

        /** 设置 › 性能 › 刷新率; the Flutter side owns the stored choice. */
        private var refreshMode = "auto"

        /** Number of started [MainActivity] instances (between onStart and onStop). */
        @Volatile var startedCount = 0
            private set

        /** The activity is started (visible even while a dialog pauses it). */
        val isStarted: Boolean get() = startedCount > 0

        /** The app is on screen (resumed). */
        @Volatile var inForeground = false
            private set

        /** The activity now, for what needs one later (the splash theme of the next launches). */
        @Volatile var current: WeakReference<MainActivity>? = null
            private set
    }
}
