package dshkfzs.dsh_app.answer

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.TextRecognizer
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions
import dshkfzs.dsh_app.R
import dshkfzs.dsh_app.mlkit.MlKitRuntime
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Floating answer bubble: captures the screen on tap, runs local ML Kit OCR,
 * matches the local Excel-imported question bank and shows the answer in an overlay.
 */
class AnswerOverlayService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private var captureThread: HandlerThread? = null
    private var captureHandler: Handler? = null
    private var projection: MediaProjection? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var imageReader: ImageReader? = null
    private val imageLock = Any()
    private var latestImage: Image? = null
    private var windowManager: WindowManager? = null
    private var bubble: View? = null
    private var panel: View? = null
    private var panelTitle: TextView? = null
    private var panelBody: TextView? = null
    private var panelX: Int? = null
    private var panelY: Int? = null
    private var panelW: Int? = null
    private var panelH: Int? = null
    private var recognizer: TextRecognizer? = null
    private var busy = false
    private var bankPath: String? = null
    private var apiKey: String = ""
    private var aiModel: String = "deepseek-flash"
    @Volatile private var stopped = false

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            cleanup()
        }
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        windowManager = getSystemService(WindowManager::class.java)
        runCatching { MlKitRuntime.initialize(applicationContext) }
        recognizer = runCatching {
            TextRecognition.getClient(ChineseTextRecognizerOptions.Builder().build())
        }.getOrNull()
        bankPath = pendingBankPath
        apiKey = pendingApiKey
        aiModel = pendingModel
        createNotificationChannel()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (stopped) return START_NOT_STICKY
        val code = intent?.getIntExtra("result_code", Activity.RESULT_CANCELED) ?: Activity.RESULT_CANCELED
        val data = if (Build.VERSION.SDK_INT >= 33) {
            intent?.getParcelableExtra("result_data", Intent::class.java)
        } else {
            intent?.getParcelableExtra<Intent>("result_data")
        }
        if (code != Activity.RESULT_OK || data == null) {
            cleanup()
            return START_NOT_STICKY
        }
        try {
            startForegroundCompat()
            val manager = getSystemService(MediaProjectionManager::class.java)
            val capture = manager.getMediaProjection(code, data) ?: run {
                cleanup()
                return START_NOT_STICKY
            }
            projection = capture
            capture.registerCallback(projectionCallback, main)
            startCapture(capture)
            showBubble()
        } catch (_: Exception) {
            cleanup()
        }
        return START_NOT_STICKY
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java)
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "答题悬浮窗", NotificationManager.IMPORTANCE_MIN).apply {
                        setShowBadge(false)
                        lockscreenVisibility = Notification.VISIBILITY_SECRET
                        enableVibration(false)
                        setSound(null, null)
                    },
                )
            }
            runCatching { manager.deleteNotificationChannel("answer_overlay") }
            runCatching { manager.cancel(NOTIFICATION_ID) }
        }
    }

    private fun hideForegroundNotification() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            runCatching { getSystemService(NotificationManager::class.java).cancel(NOTIFICATION_ID) }
        }
    }

    @Suppress("DEPRECATION")
    private fun startForegroundCompat() {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            Notification.Builder(this)
        }
        val notification = builder
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentTitle("")
            .setContentText("")
            .setOngoing(true)
            .setShowWhen(false)
            .setPriority(Notification.PRIORITY_MIN)
            .setVisibility(Notification.VISIBILITY_SECRET)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        main.post { hideForegroundNotification() }
        main.postDelayed({ hideForegroundNotification() }, 600L)
    }

    private fun startCapture(capture: MediaProjection) {
        val metrics = resources.displayMetrics
        val scale = minOf(1.0, 1280.0 / maxOf(metrics.widthPixels, metrics.heightPixels))
        val width = (metrics.widthPixels * scale).roundToInt().coerceAtLeast(1)
        val height = (metrics.heightPixels * scale).roundToInt().coerceAtLeast(1)
        val thread = HandlerThread("answer-capture").apply { start() }
        captureThread = thread
        val handler = Handler(thread.looper)
        captureHandler = handler
        val reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 3)
        reader.setOnImageAvailableListener({ source ->
            val image = try {
                source.acquireLatestImage()
            } catch (_: Exception) {
                null
            } ?: return@setOnImageAvailableListener
            synchronized(imageLock) {
                latestImage?.close()
                latestImage = image
            }
        }, handler)
        imageReader = reader
        virtualDisplay = capture.createVirtualDisplay(
            "answer-capture",
            width,
            height,
            metrics.densityDpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            reader.surface,
            null,
            handler,
        )
    }

    private fun overlayParams(width: Int, height: Int, gravity: Int, x: Int, y: Int): WindowManager.LayoutParams =
        WindowManager.LayoutParams(
            width,
            height,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_SECURE,
            PixelFormat.TRANSLUCENT,
        ).apply {
            this.gravity = gravity
            this.x = x
            this.y = y
        }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).roundToInt()

    private fun showBubble() {
        if (bubble != null || stopped) return
        val wm = windowManager ?: return
        val size = dp(24)
        val view = TextView(this).apply {
            text = ""
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.argb(82, 232, 154, 43))
                setStroke(dp(1).coerceAtLeast(1), Color.argb(90, 255, 255, 255))
            }
            elevation = dp(2).toFloat()
        }
        val params = overlayParams(size, size, Gravity.TOP or Gravity.START, dp(12), dp(180))
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        var moved = false
        view.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    startX = params.x
                    startY = params.y
                    moved = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = (event.rawX - downX).toInt()
                    val dy = (event.rawY - downY).toInt()
                    if (abs(dx) > dp(4) || abs(dy) > dp(4)) moved = true
                    params.x = startX + dx
                    params.y = startY + dy
                    runCatching { wm.updateViewLayout(view, params) }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    if (!moved) captureAndRead()
                    true
                }
                else -> true
            }
        }
        runCatching {
            wm.addView(view, params)
            bubble = view
        }
    }

    private fun captureAndRead() {
        if (busy || stopped) return
        busy = true
        showPanel("正在识别屏幕…", "正在截屏并识别题目，请稍候。")
        val handler = captureHandler
        if (handler == null) {
            busy = false
            showPanel("读取失败", "悬浮窗还没有准备好，请稍后再试。")
            return
        }
        handler.post {
            val bitmap = synchronized(imageLock) {
                val image = latestImage
                if (image == null) null else imageToBitmap(image)
            }
            if (bitmap == null) {
                main.post {
                    busy = false
                    showPanel("读取失败", "还没有获取到屏幕画面，请稍后再点一次悬浮球。")
                }
                return@post
            }
            val client = recognizer
            if (client == null) {
                bitmap.recycle()
                main.post {
                    busy = false
                    showPanel("识别失败", "文字识别组件未准备好，请重新开启悬浮窗。")
                }
                return@post
            }
            client.process(InputImage.fromBitmap(bitmap, 0))
                .addOnSuccessListener { result ->
                    if (!bitmap.isRecycled) bitmap.recycle()
                    val text = result.text.trim()
                    val matched = matchQuestion(text)
                    main.post {
                        if (matched != null) {
                            busy = false
                            showMatch(matched, text)
                        } else {
                            handleNoLocalMatch(text)
                        }
                    }
                }
                .addOnFailureListener {
                    if (!bitmap.isRecycled) bitmap.recycle()
                    main.post {
                        busy = false
                        showPanel("识别失败", "屏幕文字识别失败，请重试。")
                    }
                }
        }
    }

    private fun imageToBitmap(image: Image): Bitmap? {
        return try {
            val plane = image.planes[0]
            val buffer = plane.buffer
            val pixelStride = plane.pixelStride
            val rowStride = plane.rowStride
            val rowPadding = rowStride - pixelStride * image.width
            val padded = Bitmap.createBitmap(
                image.width + rowPadding / pixelStride,
                image.height,
                Bitmap.Config.ARGB_8888,
            )
            buffer.rewind()
            padded.copyPixelsFromBuffer(buffer)
            if (rowPadding == 0) {
                padded
            } else {
                val trimmed = Bitmap.createBitmap(padded, 0, 0, image.width, image.height)
                padded.recycle()
                trimmed
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun handleNoLocalMatch(ocrText: String) {
        if (stopped) return
        if (ocrText.isBlank()) {
            busy = false
            showPanel("本地题库未找到", "没有识别到文字，请对准题目后再点一次悬浮球。")
            return
        }
        showPanel("该题不在本地题库", "正在调用 AI 识别解答，请稍候…\n\n识别内容：\n${ocrText.take(600)}")
        val engine = runCatching { FlutterEngineCache.getInstance().get("dsh-main") }.getOrNull()
        if (engine != null) {
            askViaFlutter(engine, ocrText)
            return
        }
        val key = apiKey.trim()
        if (key.isNotEmpty()) {
            askAi(ocrText, key)
        } else {
            busy = false
            showPanel(
                "该题不在本地题库",
                "未检测到可用账户或 API Key，请先登录 DeepSeek 或填写 API Key。\n\n识别内容：\n${ocrText.take(800)}",
            )
        }
    }

    private fun askViaFlutter(engine: FlutterEngine, ocrText: String) {
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "dsh/answer_ai")
        try {
            channel.invokeMethod(
                "ask",
                mapOf("text" to ocrText),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        val answer = (result as? String)?.trim().orEmpty()
                        main.post {
                            if (stopped) return@post
                            if (answer.isNotEmpty()) {
                                busy = false
                                showPanel("AI 解答 · 该题不在本地题库", "该题不在本地题库，已调用 AI：\n\n$answer")
                            } else {
                                fallbackToApiKey(ocrText, "AI 没有返回内容")
                            }
                        }
                    }

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        main.post {
                            if (!stopped) fallbackToApiKey(ocrText, errorMessage ?: errorCode)
                        }
                    }

                    override fun notImplemented() {
                        main.post {
                            if (!stopped) fallbackToApiKey(ocrText, "账户 AI 通道不可用")
                        }
                    }
                },
            )
        } catch (e: Exception) {
            fallbackToApiKey(ocrText, e.message ?: "账户 AI 通道不可用")
        }
    }

    private fun fallbackToApiKey(ocrText: String, reason: String) {
        val key = apiKey.trim()
        if (key.isNotEmpty()) {
            askAi(ocrText, key)
            return
        }
        busy = false
        showPanel(
            "该题不在本地题库",
            "AI 调用失败：$reason\n\n请确认已登录 DeepSeek 且引擎正在运行，或在设置中配置 API Key。\n\n识别内容：\n${ocrText.take(800)}",
        )
    }

    private fun askAi(ocrText: String, key: String) {
        Thread {
            var answer = ""
            var error = ""
            var connection: HttpURLConnection? = null
            try {
                val url = URL("https://api.deepseek.com/anthropic/v1/messages")
                connection = (url.openConnection() as HttpURLConnection).apply {
                    requestMethod = "POST"
                    connectTimeout = 15000
                    readTimeout = 30000
                    doOutput = true
                    setRequestProperty("content-type", "application/json")
                    setRequestProperty("anthropic-version", "2023-06-01")
                    setRequestProperty("x-api-key", key)
                }
                val messages = JSONArray().put(
                    JSONObject()
                        .put("role", "user")
                        .put("content", "请解答下面这道题：\n${ocrText.take(4000)}"),
                )
                val payload = JSONObject()
                    .put("model", aiModel.ifBlank { "deepseek-flash" })
                    .put("max_tokens", 900)
                    .put("stream", false)
                    .put("thinking", JSONObject().put("type", "disabled"))
                    .put(
                        "system",
                        "你是答题助手。请根据题目给出答案和简要解析：选择题给出正确选项字母和内容，判断题回答对或错；不要编造，题目不清晰时请说明。",
                    )
                    .put("messages", messages)
                    .toString()
                connection.outputStream.use { it.write(payload.toByteArray(Charsets.UTF_8)) }
                val code = connection.responseCode
                val stream = if (code in 200..299) connection.inputStream else connection.errorStream
                val raw = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
                if (code !in 200..299) {
                    error = "HTTP $code"
                } else {
                    val root = JSONObject(raw)
                    val out = StringBuilder()
                    val content = root.optJSONArray("content")
                    if (content != null) {
                        for (i in 0 until content.length()) {
                            val item = content.optJSONObject(i) ?: continue
                            val text = item.optString("text")
                            if (text.isNotBlank()) out.append(text)
                        }
                    }
                    if (out.isBlank()) {
                        val choices = root.optJSONArray("choices")
                        if (choices != null && choices.length() > 0) {
                            val text = choices.optJSONObject(0)?.optJSONObject("message")?.optString("content")
                            if (!text.isNullOrBlank()) out.append(text)
                        }
                    }
                    answer = out.toString().trim()
                    if (answer.isEmpty()) error = "AI 返回为空"
                }
            } catch (e: Exception) {
                error = e.message ?: "网络错误"
            } finally {
                runCatching { connection?.disconnect() }
            }
            main.post {
                if (stopped) return@post
                busy = false
                if (answer.isNotEmpty()) {
                    showPanel("AI 解答 · 该题不在本地题库", "该题不在本地题库，已调用 AI：\n\n$answer")
                } else {
                    showPanel(
                        "该题不在本地题库",
                        "调用 AI 失败${if (error.isBlank()) "" else "：$error"}\n\n识别内容：\n${ocrText.take(800)}",
                    )
                }
            }
        }.start()
    }

    private fun showMatch(question: BankQuestion?, ocrText: String) {
        if (question == null) {
            val body = if (ocrText.isBlank()) {
                "没有识别到文字，请对准题目后再点一次悬浮球。"
            } else {
                "未匹配到本地题库，识别内容：\n${ocrText.take(1500)}"
            }
            showPanel("本地题库未找到", body)
            return
        }
        val body = StringBuilder()
        for ((key, value) in question.options) {
            body.append(key).append(". ").append(value).append('\n')
        }
        body.append("答案：").append(question.answer).append('\n')
        if (question.analysis.isNotBlank()) body.append("解析：").append(question.analysis).append('\n')
        body.append("\n识别题干：").append(question.stem)
        showPanel("答案：${question.answer}", body.toString())
    }

    private fun showPanel(title: String, body: String) {
        main.post {
            if (stopped) return@post
            val existingTitle = panelTitle
            val existingBody = panelBody
            if (panel != null && existingTitle != null && existingBody != null) {
                existingTitle.text = title
                existingBody.text = body
                existingBody.scrollTo(0, 0)
                return@post
            }
            val wm = windowManager ?: return@post
            val screenW = resources.displayMetrics.widthPixels
            val screenH = resources.displayMetrics.heightPixels
            val width = panelW ?: minOf((screenW * 0.9f).toInt(), dp(380))
            val initialHeight = panelH ?: minOf(dp(290), (screenH * 0.55f).toInt())
            val startX = panelX ?: ((screenW - width) / 2).coerceAtLeast(0)
            val startY = panelY ?: dp(80)
            val params = overlayParams(width, initialHeight, Gravity.TOP or Gravity.START, startX, startY)

            val root = FrameLayout(this).apply {
                background = GradientDrawable().apply {
                    setColor(Color.argb(184, 92, 96, 104))
                    cornerRadius = dp(14).toFloat()
                    setStroke(dp(1).coerceAtLeast(1), Color.argb(110, 255, 255, 255))
                }
                clipToOutline = true
            }
            val content = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(14), dp(10), dp(14), dp(12))
            }
            val header = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            val titleView = TextView(this).apply {
                text = title
                setTextColor(Color.WHITE)
                textSize = 15f
                setTypeface(typeface, Typeface.BOLD)
            }
            val close = TextView(this).apply {
                text = "关闭"
                setTextColor(Color.parseColor("#FFE0A8"))
                textSize = 13f
                setPadding(dp(12), dp(4), dp(4), dp(4))
                setOnClickListener { removePanel() }
            }
            header.addView(titleView, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            header.addView(close)
            val bodyView = TextView(this).apply {
                text = body
                setTextColor(Color.parseColor("#F2F3F5"))
                textSize = 14f
                setLineSpacing(0f, 1.25f)
                setPadding(0, dp(8), 0, 0)
            }
            val scroll = ScrollView(this).apply {
                addView(bodyView, FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                ))
            }
            content.addView(header)
            content.addView(scroll, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            ))
            root.addView(content, FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ))
            header.setOnTouchListener(object : View.OnTouchListener {
                private var downX = 0f
                private var downY = 0f
                private var startXPos = 0
                private var startYPos = 0

                override fun onTouch(v: View, event: MotionEvent): Boolean {
                    when (event.actionMasked) {
                        MotionEvent.ACTION_DOWN -> {
                            downX = event.rawX
                            downY = event.rawY
                            startXPos = params.x
                            startYPos = params.y
                            true
                        }
                        MotionEvent.ACTION_MOVE -> {
                            params.x = startXPos + (event.rawX - downX).toInt()
                            params.y = startYPos + (event.rawY - downY).toInt()
                            panelX = params.x
                            panelY = params.y
                            runCatching { wm.updateViewLayout(root, params) }
                            true
                        }
                        MotionEvent.ACTION_UP -> {
                            panelX = params.x
                            panelY = params.y
                            v.performClick()
                            true
                        }
                        else -> true
                    }
                    return true
                }
            })
            val minW = dp(200)
            val minH = dp(150)
            fun addHandle(handleW: Int, handleH: Int, gravity: Int, left: Boolean, top: Boolean, right: Boolean, bottom: Boolean) {
                val handle = View(this).apply { setBackgroundColor(Color.TRANSPARENT) }
                root.addView(handle, FrameLayout.LayoutParams(handleW, handleH, gravity))
                handle.setOnTouchListener(object : View.OnTouchListener {
                    private var downX = 0f
                    private var downY = 0f
                    private var startW = 0
                    private var startH = 0
                    private var startXPos = 0
                    private var startYPos = 0

                    override fun onTouch(v: View, event: MotionEvent): Boolean {
                        when (event.actionMasked) {
                            MotionEvent.ACTION_DOWN -> {
                                downX = event.rawX
                                downY = event.rawY
                                startW = params.width
                                startH = params.height
                                startXPos = params.x
                                startYPos = params.y
                                true
                            }
                            MotionEvent.ACTION_MOVE -> {
                                val dx = (event.rawX - downX).toInt()
                                val dy = (event.rawY - downY).toInt()
                                var x = startXPos
                                var y = startYPos
                                var w = startW
                                var h = startH
                                if (left) {
                                    w = startW - dx
                                    if (w < minW) w = minW
                                    x = startXPos + (startW - w)
                                } else if (right) {
                                    w = startW + dx
                                    if (w < minW) w = minW
                                }
                                if (top) {
                                    h = startH - dy
                                    if (h < minH) h = minH
                                    y = startYPos + (startH - h)
                                } else if (bottom) {
                                    h = startH + dy
                                    if (h < minH) h = minH
                                }
                                if (w > screenW) w = screenW
                                if (h > screenH) h = screenH
                                if (x < 0) x = 0
                                if (y < 0) y = 0
                                if (x + w > screenW) w = screenW - x
                                if (y + h > screenH) h = screenH - y
                                params.x = x
                                params.y = y
                                params.width = w
                                params.height = h
                                panelX = x
                                panelY = y
                                panelW = w
                                panelH = h
                                runCatching { wm.updateViewLayout(root, params) }
                                true
                            }
                            MotionEvent.ACTION_UP -> {
                                panelX = params.x
                                panelY = params.y
                                panelW = params.width
                                panelH = params.height
                                v.performClick()
                                true
                            }
                            else -> true
                        }
                        return true
                    }
                })
            }
            val edge = dp(14)
            val corner = dp(26)
            addHandle(FrameLayout.LayoutParams.MATCH_PARENT, edge, Gravity.TOP or Gravity.CENTER_HORIZONTAL,
                left = false, top = true, right = false, bottom = false)
            addHandle(FrameLayout.LayoutParams.MATCH_PARENT, edge, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
                left = false, top = false, right = false, bottom = true)
            addHandle(edge, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.START or Gravity.CENTER_VERTICAL,
                left = true, top = false, right = false, bottom = false)
            addHandle(edge, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.END or Gravity.CENTER_VERTICAL,
                left = false, top = false, right = true, bottom = false)
            addHandle(corner, corner, Gravity.TOP or Gravity.START, left = true, top = true, right = false, bottom = false)
            addHandle(corner, corner, Gravity.TOP or Gravity.END, left = false, top = true, right = true, bottom = false)
            addHandle(corner, corner, Gravity.BOTTOM or Gravity.START, left = true, top = false, right = false, bottom = true)
            addHandle(corner, corner, Gravity.BOTTOM or Gravity.END, left = false, top = false, right = true, bottom = true)
            runCatching {
                wm.addView(root, params)
                panel = root
                panelTitle = titleView
                panelBody = bodyView
            }
        }
    }

    private fun removePanel() {
        main.post {
            val view = panel ?: return@post
            runCatching { windowManager?.removeView(view) }
            panel = null
            panelTitle = null
            panelBody = null
        }
    }

    private fun normalizeStem(text: String): String {
        val out = StringBuilder()
        for (ch in text) {
            var code = ch.code
            if (code in 0xFF01..0xFF5E) code -= 0xFEE0
            val isDigit = code in 0x30..0x39
            val isLower = code in 0x61..0x7A
            val isUpper = code in 0x41..0x5A
            val isCjk = code in 0x4E00..0x9FFF
            if (isDigit || isLower || isCjk) {
                out.append(code.toChar())
            } else if (isUpper) {
                out.append((code + 32).toChar())
            }
        }
        return out.toString()
    }

    private fun bigrams(value: String): Set<String> {
        if (value.length < 2) return setOf(value)
        val out = HashSet<String>()
        for (i in 0 until value.length - 1) out.add(value.substring(i, i + 2))
        return out
    }

    private fun similarity(left: String, right: String): Double {
        if (left.isEmpty() || right.isEmpty()) return 0.0
        if (left == right) return 1.0
        val a = bigrams(left)
        val b = bigrams(right)
        if (a.isEmpty() || b.isEmpty()) return 0.0
        val overlap = a.count { it in b }
        val union = a.size + b.size - overlap
        return if (union == 0) 0.0 else overlap.toDouble() / union
    }

    private data class BankQuestion(
        val stem: String,
        val options: Map<String, String>,
        val answer: String,
        val analysis: String,
    )

    private fun loadBank(): List<BankQuestion> {
        val path = bankPath ?: return emptyList()
        return try {
            val root = JSONObject(File(path).readText())
            val array = root.optJSONArray("questions") ?: return emptyList()
            val out = ArrayList<BankQuestion>()
            for (i in 0 until array.length()) {
                val item = array.optJSONObject(i) ?: continue
                val stem = item.optString("stem").trim()
                val answer = item.optString("answer").trim()
                if (stem.isEmpty() || answer.isEmpty()) continue
                val options = LinkedHashMap<String, String>()
                val optionObject = item.optJSONObject("options")
                if (optionObject != null) {
                    val keys = ArrayList<String>()
                    val iterator = optionObject.keys()
                    while (iterator.hasNext()) keys.add(iterator.next())
                    keys.sort()
                    for (key in keys) options[key] = optionObject.optString(key)
                }
                out.add(BankQuestion(stem, options, answer, item.optString("analysis").trim()))
            }
            out
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun matchQuestion(ocrText: String): BankQuestion? {
        val query = normalizeStem(ocrText)
        if (query.isEmpty()) return null
        var best: BankQuestion? = null
        var bestScore = 0.0
        for (question in loadBank()) {
            val stem = normalizeStem(question.stem)
            if (stem.isEmpty()) continue
            val score = when {
                stem == query -> 1.0
                stem.length >= 4 && query.contains(stem) -> 0.95
                query.length >= 4 && stem.contains(query) -> minOf(1.0, query.length.toDouble() / stem.length + 0.2)
                else -> similarity(stem, query)
            }
            if (score > bestScore) {
                bestScore = score
                best = question
            }
        }
        return if (bestScore >= 0.62) best else null
    }

    private fun cleanup() {
        if (stopped) return
        stopped = true
        if (instance === this) instance = null
        discardOverlays()
        runCatching { virtualDisplay?.release() }
        virtualDisplay = null
        runCatching { imageReader?.setOnImageAvailableListener(null, null) }
        runCatching { imageReader?.close() }
        imageReader = null
        synchronized(imageLock) {
            runCatching { latestImage?.close() }
            latestImage = null
        }
        runCatching { projection?.unregisterCallback(projectionCallback) }
        runCatching { projection?.stop() }
        projection = null
        runCatching { recognizer?.close() }
        recognizer = null
        runCatching { captureThread?.quitSafely() }
        captureThread = null
        captureHandler = null
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf()
    }

    private fun discardOverlays() {
        main.post {
            panel?.let { runCatching { windowManager?.removeView(it) } }
            panel = null
            panelTitle = null
            panelBody = null
            bubble?.let { runCatching { windowManager?.removeView(it) } }
            bubble = null
        }
    }

    override fun onDestroy() {
        cleanup()
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_ID = "answer_overlay_quiet"
        private const val NOTIFICATION_ID = 4721

        @Volatile private var instance: AnswerOverlayService? = null

        @Volatile var pendingBankPath: String? = null

        @Volatile var pendingApiKey: String = ""

        @Volatile var pendingModel: String = "deepseek-flash"

        val running: Boolean get() = instance?.stopped == false

        fun stop(context: Context) {
            instance?.cleanup()
            runCatching { context.stopService(Intent(context, AnswerOverlayService::class.java)) }
        }
    }
}
