package dshkfzs.dsh_app.autoclicker

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.accessibilityservice.GestureDescription
import android.content.ComponentName
import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Path
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.roundToInt

data class ClickPoint(val x: Float, val y: Float)

/** Accessibility gesture engine plus persistent point markers and floating controls. */
class AutoClickerAccessibilityService : AccessibilityService() {
    private data class ClickConfig(
        val points: List<ClickPoint>,
        val intervalMs: Long,
        val loops: Int,
        val loopDelayMs: Long,
        val pressDurationMs: Long,
    )

    private data class PickerPoint(var x: Float, var y: Float)

    private val main = Handler(Looper.getMainLooper())
    private val clickHandler = Handler(Looper.getMainLooper())
    private var lastConfig: ClickConfig? = null
    private var activeConfig: ClickConfig? = null
    private var token = 0
    private var pointIndex = 0
    private var loopIndex = 0

    private var pickerRoot: View? = null
    private var pickerCallback: ((List<ClickPoint>?) -> Unit)? = null
    private val markerPoints = ArrayList<PickerPoint>()
    private val markerWindows = ArrayList<View>()

    private var controllerDesired = false
    private var controllerExpanded = false
    private var controllerBubble: View? = null
    private var controllerPanel: View? = null
    private var bubbleX: Int? = null
    private var bubbleY: Int? = null
    private var panelX: Int? = null
    private var panelY: Int? = null

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit

    override fun onInterrupt() = Unit

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        cleanup()
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        cleanup()
        super.onDestroy()
    }

    private fun cleanup() {
        token++
        activeConfig = null
        running = false
        clickHandler.removeCallbacksAndMessages(null)
        pickerCallback = null
        removePickerOverlay()
        controllerDesired = false
        controllerExpanded = false
        removeControllerViews()
        markerPoints.clear()
        removeMarkerWindows()
        if (instance === this) instance = null
    }

    fun isControllerVisible(): Boolean = controllerDesired

    fun currentPoints(): List<ClickPoint> = lastConfig?.points ?: emptyList()

    fun hasConfig(): Boolean = lastConfig != null

    fun updateConfig(
        points: List<ClickPoint>,
        intervalMs: Long,
        loops: Int,
        loopDelayMs: Long,
        pressDurationMs: Long,
    ) {
        val safe = points.map { ClickPoint(it.x.coerceIn(0f, 1f), it.y.coerceIn(0f, 1f)) }
        lastConfig = ClickConfig(
            points = safe,
            intervalMs = intervalMs.coerceIn(10L, 60_000L),
            loops = loops.coerceAtLeast(0),
            loopDelayMs = loopDelayMs.coerceIn(0L, 600_000L),
            pressDurationMs = pressDurationMs.coerceIn(10L, 2_000L),
        )
        if (pickerCallback == null) {
            markerPoints.clear()
            for (point in safe) markerPoints.add(PickerPoint(point.x, point.y))
        }
        if (!running) refreshController()
    }

    fun startSequence(
        points: List<ClickPoint>,
        intervalMs: Long,
        loops: Int,
        loopDelayMs: Long,
        pressDurationMs: Long,
    ): Boolean {
        stopSequence()
        if (points.isEmpty()) return false
        updateConfig(points, intervalMs, loops, loopDelayMs, pressDurationMs)
        val cfg = lastConfig ?: return false
        activeConfig = cfg
        token++
        pointIndex = 0
        loopIndex = 0
        running = true
        controllerDesired = true
        controllerExpanded = true
        refreshController()
        clickHandler.post { clickNext(token) }
        return true
    }

    fun stopSequence() {
        token++
        activeConfig = null
        running = false
        clickHandler.removeCallbacksAndMessages(null)
        if (controllerDesired || pickerCallback != null) {
            refreshController()
        } else {
            removeControllerViews()
            refreshMarkers()
        }
    }

    private fun clickNext(activeToken: Int) {
        val cfg = activeConfig ?: return
        if (activeToken != token || !running) return
        if (pointIndex >= cfg.points.size) return
        val metrics = resources.displayMetrics
        val width = metrics.widthPixels.coerceAtLeast(1)
        val height = metrics.heightPixels.coerceAtLeast(1)
        val point = cfg.points[pointIndex]
        val x = (point.x * width).coerceIn(0f, (width - 1).toFloat())
        val y = (point.y * height).coerceIn(0f, (height - 1).toFloat())
        val path = Path().apply { moveTo(x, y) }
        val duration = cfg.pressDurationMs.coerceIn(10L, 2_000L)
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0L, duration))
            .build()
        val dispatched = runCatching {
            dispatchGesture(
                gesture,
                object : GestureResultCallback() {
                    override fun onCompleted(gestureDescription: GestureDescription?) {
                        advance(activeToken)
                    }

                    override fun onCancelled(gestureDescription: GestureDescription?) {
                        advance(activeToken)
                    }
                },
                clickHandler,
            )
        }.getOrDefault(false)
        if (!dispatched) clickHandler.postDelayed({ advance(activeToken) }, duration)
    }

    private fun advance(activeToken: Int) {
        val cfg = activeConfig ?: return
        if (activeToken != token || !running) return
        pointIndex++
        if (pointIndex < cfg.points.size) {
            clickHandler.postDelayed({ clickNext(activeToken) }, cfg.intervalMs)
            return
        }
        pointIndex = 0
        loopIndex++
        if (cfg.loops > 0 && loopIndex >= cfg.loops) {
            stopSequence()
            return
        }
        clickHandler.postDelayed({ clickNext(activeToken) }, cfg.loopDelayMs)
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).roundToInt()

    private fun overlayParams(width: Int, height: Int, flags: Int): WindowManager.LayoutParams =
        WindowManager.LayoutParams(
            width,
            height,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            flags,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
        }

    // ── Persistent point markers ─────────────────────────────────────────────

    private fun currentMarkerClicks(): List<ClickPoint> = markerPoints.map { ClickPoint(it.x, it.y) }

    private fun syncMarkersToConfig() {
        val base = lastConfig ?: ClickConfig(emptyList(), 500L, 1, 1000L, 50L)
        lastConfig = base.copy(points = currentMarkerClicks())
    }

    private fun refreshMarkers() {
        val shouldShow = markerPoints.isNotEmpty() && (pickerCallback != null || controllerDesired)
        if (!shouldShow) {
            removeMarkerWindows()
            return
        }
        rebuildMarkerWindows()
    }

    private fun removeMarkerWindows() {
        val wm = getSystemService(WindowManager::class.java)
        for (view in markerWindows) runCatching { wm.removeView(view) }
        markerWindows.clear()
    }

    private fun markerWindowPosition(point: PickerPoint, size: Int, width: Int, height: Int): Pair<Int, Int> {
        val x = (point.x * width - size / 2f).roundToInt().coerceIn(0, (width - size).coerceAtLeast(0))
        val y = (point.y * height - size / 2f).roundToInt().coerceIn(0, (height - size).coerceAtLeast(0))
        return x to y
    }

    private fun rebuildMarkerWindows() {
        val wm = getSystemService(WindowManager::class.java)
        removeMarkerWindows()
        if (markerPoints.isEmpty()) return
        val metrics = resources.displayMetrics
        val screenW = metrics.widthPixels.coerceAtLeast(1)
        val screenH = metrics.heightPixels.coerceAtLeast(1)
        val size = dp(34)
        val dragDisabled = running
        for ((index, point) in markerPoints.withIndex()) {
            val marker = TextView(this).apply {
                text = (index + 1).toString()
                setTextColor(Color.WHITE)
                textSize = 12f
                gravity = Gravity.CENTER
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(Color.argb(210, 232, 154, 43))
                    setStroke(dp(2).coerceAtLeast(1), Color.WHITE)
                }
                elevation = dp(4).toFloat()
            }
            val (startX, startY) = markerWindowPosition(point, size, screenW, screenH)
            val params = overlayParams(
                size,
                size,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                    (if (dragDisabled) WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE else 0),
            ).apply {
                x = startX
                y = startY
            }
            if (!dragDisabled) {
                marker.setOnTouchListener(object : View.OnTouchListener {
                    private var downRawX = 0f
                    private var downRawY = 0f
                    private var startPointX = 0f
                    private var startPointY = 0f
                    private var moved = false

                    override fun onTouch(v: View, event: MotionEvent): Boolean {
                        when (event.actionMasked) {
                            MotionEvent.ACTION_DOWN -> {
                                downRawX = event.rawX
                                downRawY = event.rawY
                                startPointX = point.x
                                startPointY = point.y
                                moved = false
                            }
                            MotionEvent.ACTION_MOVE -> {
                                val dx = (event.rawX - downRawX) / screenW
                                val dy = (event.rawY - downRawY) / screenH
                                if (abs(dx) > 0.002f || abs(dy) > 0.002f) moved = true
                                point.x = (startPointX + dx).coerceIn(0f, 1f)
                                point.y = (startPointY + dy).coerceIn(0f, 1f)
                                val (nx, ny) = markerWindowPosition(point, size, screenW, screenH)
                                params.x = nx
                                params.y = ny
                                runCatching { wm.updateViewLayout(v, params) }
                            }
                            MotionEvent.ACTION_UP -> {
                                if (moved) syncMarkersToConfig()
                            }
                        }
                        return true
                    }
                })
            }
            runCatching {
                wm.addView(marker, params)
                markerWindows.add(marker)
            }
        }
    }

    // ── Floating controller (bubble + panel) ─────────────────────────────────

    fun showController(expanded: Boolean = true): Boolean {
        controllerDesired = true
        controllerExpanded = expanded
        refreshController()
        return true
    }

    fun hideController(): Boolean {
        if (running) return false
        if (pickerCallback != null) {
            val cb = pickerCallback
            pickerCallback = null
            removePickerOverlay()
            markerPoints.clear()
            main.post { cb?.invoke(null) }
        }
        controllerDesired = false
        controllerExpanded = false
        removeControllerViews()
        refreshMarkers()
        return true
    }

    fun exitController(): Boolean {
        token++
        activeConfig = null
        running = false
        clickHandler.removeCallbacksAndMessages(null)
        if (pickerCallback != null) {
            val cb = pickerCallback
            pickerCallback = null
            removePickerOverlay()
            main.post { cb?.invoke(null) }
        }
        controllerDesired = false
        controllerExpanded = false
        removeControllerViews()
        markerPoints.clear()
        removeMarkerWindows()
        return true
    }

    private fun refreshController() {
        if (!controllerDesired || pickerRoot != null) {
            removeControllerViews()
            refreshMarkers()
            return
        }
        showControllerBubble()
        if (controllerExpanded) showControllerPanel() else removeControllerPanel()
        refreshMarkers()
    }

    private fun removeControllerViews() {
        removeControllerPanel()
        val bubble = controllerBubble ?: return
        controllerBubble = null
        runCatching { getSystemService(WindowManager::class.java).removeView(bubble) }
    }

    private fun removeControllerPanel() {
        val panel = controllerPanel ?: return
        controllerPanel = null
        runCatching { getSystemService(WindowManager::class.java).removeView(panel) }
    }

    private fun showControllerBubble() {
        if (controllerBubble != null) return
        val wm = getSystemService(WindowManager::class.java)
        val size = dp(36)
        val color = when {
            running -> Color.argb(210, 184, 52, 52)
            pickerCallback != null -> Color.argb(215, 214, 140, 42)
            else -> Color.argb(195, 52, 56, 64)
        }
        val bubble = TextView(this).apply {
            text = "≡"
            setTextColor(Color.WHITE)
            textSize = 16f
            gravity = Gravity.CENTER
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(color)
                setStroke(dp(1).coerceAtLeast(1), Color.argb(130, 255, 255, 255))
            }
            elevation = dp(4).toFloat()
        }
        val params = overlayParams(
            size,
            size,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_SECURE,
        ).apply {
            x = bubbleX ?: (resources.displayMetrics.widthPixels - size - dp(10)).coerceAtLeast(0)
            y = bubbleY ?: dp(220)
        }
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        var moved = false
        bubble.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    startX = params.x
                    startY = params.y
                    moved = false
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = (event.rawX - downX).toInt()
                    val dy = (event.rawY - downY).toInt()
                    if (abs(dx) > dp(4) || abs(dy) > dp(4)) moved = true
                    params.x = startX + dx
                    params.y = startY + dy
                    bubbleX = params.x
                    bubbleY = params.y
                    runCatching { wm.updateViewLayout(bubble, params) }
                }
                MotionEvent.ACTION_UP -> {
                    if (!moved) {
                        controllerExpanded = !controllerExpanded
                        refreshController()
                    }
                }
            }
            true
        }
        runCatching {
            wm.addView(bubble, params)
            controllerBubble = bubble
        }
    }

    private fun showControllerPanel() {
        val wm = getSystemService(WindowManager::class.java)
        removeControllerPanel()
        val pickerMinimized = pickerCallback != null && pickerRoot == null
        val points = lastConfig?.points ?: emptyList()
        val screenW = resources.displayMetrics.widthPixels
        val width = minOf((screenW * 0.78f).toInt(), dp(300))

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(10), dp(12), dp(10))
            background = GradientDrawable().apply {
                setColor(Color.argb(205, 54, 58, 66))
                cornerRadius = dp(14).toFloat()
                setStroke(dp(1).coerceAtLeast(1), Color.argb(110, 255, 255, 255))
            }
        }
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val title = TextView(this).apply {
            text = if (pickerMinimized) "连点器 · 取点中" else "连点器"
            setTextColor(Color.WHITE)
            textSize = 14f
            setTypeface(typeface, android.graphics.Typeface.BOLD)
        }
        val status = TextView(this).apply {
            text = if (pickerMinimized) "${markerPoints.size} 个点位" else "${points.size} 个点位 · ${if (running) "运行中" else "已停止"}"
            setTextColor(Color.parseColor("#C8CCD4"))
            textSize = 12f
            setPadding(dp(8), 0, 0, 0)
        }
        header.addView(title)
        header.addView(status)
        root.addView(header)

        val hint = TextView(this).apply {
            text = when {
                pickerMinimized -> "点位已显示在屏幕上，可直接拖动调整"
                running -> "正在按顺序点击，可点停止"
                points.isEmpty() -> "先点「取点」在屏幕上选择点击位置"
                else -> "点位已显示在屏幕上，可拖动调整后开始"
            }
            setTextColor(Color.parseColor("#C8CCD4"))
            textSize = 12f
            setPadding(0, dp(6), 0, dp(8))
        }
        root.addView(hint)

        fun action(text: String, enabled: Boolean = true, onClick: () -> Unit): TextView =
            TextView(this).apply {
                this.text = text
                setTextColor(if (enabled) Color.parseColor("#FFE0A8") else Color.parseColor("#7A7E86"))
                textSize = 13f
                gravity = Gravity.CENTER
                setPadding(dp(8), dp(8), dp(8), dp(8))
                isEnabled = enabled
                setOnClickListener { if (enabled) onClick() }
            }

        val actions = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        if (pickerMinimized) {
            actions.addView(action("继续取点") { showPickerOverlay() }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            actions.addView(action("完成") { finishPicker(currentMarkerClicks()) }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            actions.addView(action("取消") { finishPicker(null) }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        } else {
            actions.addView(action(if (points.isEmpty()) "取点" else "调整") { startPickerFromController() }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            if (running) {
                actions.addView(action("停止") { stopSequence() }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            } else {
                actions.addView(action("开始", enabled = points.isNotEmpty()) {
                    val cfg = lastConfig ?: return@action
                    startSequence(cfg.points, cfg.intervalMs, cfg.loops, cfg.loopDelayMs, cfg.pressDurationMs)
                }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            }
            actions.addView(action("收起") {
                controllerExpanded = false
                refreshController()
            }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            actions.addView(action("退出") { exitController() }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        }
        root.addView(actions)

        val params = overlayParams(
            width,
            LinearLayout.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_SECURE,
        ).apply {
            x = panelX ?: ((screenW - width) / 2).coerceAtLeast(0)
            y = panelY ?: dp(72)
        }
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
                    }
                    MotionEvent.ACTION_MOVE -> {
                        params.x = startXPos + (event.rawX - downX).toInt()
                        params.y = startYPos + (event.rawY - downY).toInt()
                        panelX = params.x
                        panelY = params.y
                        runCatching { wm.updateViewLayout(root, params) }
                    }
                    MotionEvent.ACTION_UP -> v.performClick()
                }
                return true
            }
        })
        runCatching {
            wm.addView(root, params)
            controllerPanel = root
        }
    }

    private fun startPickerFromController() {
        if (pickerCallback != null) return
        val initial = lastConfig?.points ?: currentMarkerClicks()
        controllerDesired = true
        startPointPicker(initial) { picked ->
            if (picked != null) {
                val base = lastConfig ?: ClickConfig(emptyList(), 500L, 1, 1000L, 50L)
                lastConfig = base.copy(points = picked)
            }
            if (!running) refreshController()
        }
    }

    // ── Point picker overlay ─────────────────────────────────────────────────

    fun startPointPicker(initial: List<ClickPoint>, callback: (List<ClickPoint>?) -> Unit): Boolean {
        if (pickerCallback != null) return false
        pickerCallback = callback
        markerPoints.clear()
        for (point in initial) {
            markerPoints.add(PickerPoint(point.x.coerceIn(0f, 1f), point.y.coerceIn(0f, 1f)))
        }
        return showPickerOverlay()
    }

    private fun showPickerOverlay(): Boolean {
        if (pickerRoot != null) return true
        removeControllerViews()
        val wm = getSystemService(WindowManager::class.java)
        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.argb(72, 0, 0, 0))
        }
        val params = overlayParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            0,
        )

        val hint = TextView(this).apply {
            text = "点击屏幕添加点位，拖动编号可调整；点「切应用」后点位仍会显示"
            setTextColor(Color.WHITE)
            textSize = 12f
            gravity = Gravity.CENTER
            setPadding(dp(12), dp(8), dp(12), dp(8))
            background = GradientDrawable().apply {
                setColor(Color.argb(190, 28, 31, 36))
                cornerRadius = dp(16).toFloat()
            }
            setOnTouchListener { _, _ -> true }
        }
        root.addView(
            hint,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.CENTER_HORIZONTAL,
            ).apply { topMargin = dp(24) },
        )

        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(6), dp(8), dp(6), dp(10))
            background = GradientDrawable().apply {
                setColor(Color.argb(205, 24, 27, 32))
            }
            setOnTouchListener { _, _ -> true }
        }
        fun barButton(text: String, action: () -> Unit): TextView =
            TextView(this).apply {
                this.text = text
                setTextColor(Color.WHITE)
                textSize = 13f
                gravity = Gravity.CENTER
                setPadding(dp(8), dp(8), dp(8), dp(8))
                setOnClickListener { action() }
            }
        bar.addView(barButton("撤销") {
            if (markerPoints.isNotEmpty()) {
                markerPoints.removeAt(markerPoints.lastIndex)
                rebuildMarkerWindows()
            }
        })
        bar.addView(barButton("清空") {
            markerPoints.clear()
            rebuildMarkerWindows()
        })
        bar.addView(View(this).apply { layoutParams = LinearLayout.LayoutParams(0, 1, 1f) })
        bar.addView(barButton("切应用") { minimizePicker() })
        bar.addView(barButton("取消") { finishPicker(null) })
        bar.addView(barButton("完成") { finishPicker(currentMarkerClicks()) })
        root.addView(
            bar,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            ),
        )

        root.setOnTouchListener { _, event ->
            if (event.actionMasked == MotionEvent.ACTION_UP && root.width > 0 && root.height > 0) {
                val nx = (event.x / root.width).coerceIn(0f, 1f)
                val ny = (event.y / root.height).coerceIn(0f, 1f)
                if (ny > 0.07f && ny < 0.88f) {
                    markerPoints.add(PickerPoint(nx, ny))
                    rebuildMarkerWindows()
                }
            }
            true
        }
        return runCatching {
            wm.addView(root, params)
            pickerRoot = root
            rebuildMarkerWindows()
            true
        }.getOrElse {
            pickerCallback = null
            false
        }
    }

    private fun minimizePicker() {
        removePickerOverlay()
        controllerDesired = true
        controllerExpanded = true
        refreshController()
    }

    private fun removePickerOverlay() {
        val root = pickerRoot ?: return
        pickerRoot = null
        runCatching { getSystemService(WindowManager::class.java).removeView(root) }
    }

    private fun finishPicker(result: List<ClickPoint>?) {
        val callback = pickerCallback
        pickerCallback = null
        removePickerOverlay()
        if (result != null) {
            val base = lastConfig ?: ClickConfig(emptyList(), 500L, 1, 1000L, 50L)
            lastConfig = base.copy(points = result)
            markerPoints.clear()
            for (point in result) markerPoints.add(PickerPoint(point.x, point.y))
        } else if (running) {
            markerPoints.clear()
            for (point in lastConfig?.points.orEmpty()) markerPoints.add(PickerPoint(point.x, point.y))
        } else {
            markerPoints.clear()
        }
        if (result != null) {
            controllerDesired = true
            controllerExpanded = true
            refreshController()
        } else if (running) {
            controllerDesired = true
            controllerExpanded = true
            refreshController()
        } else {
            controllerDesired = false
            controllerExpanded = false
            removeControllerViews()
            refreshMarkers()
        }
        main.post { callback?.invoke(result) }
    }

    companion object {
        @Volatile
        var instance: AutoClickerAccessibilityService? = null
            private set

        @Volatile
        var running: Boolean = false
            private set

        fun isEnabled(context: Context): Boolean {
            val manager = context.getSystemService(AccessibilityManager::class.java) ?: return false
            val expected = ComponentName(context, AutoClickerAccessibilityService::class.java)
            return manager
                .getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK)
                .any { info ->
                    val serviceInfo = info.resolveInfo?.serviceInfo ?: return@any false
                    serviceInfo.packageName == expected.packageName && serviceInfo.name == expected.className
                }
        }
    }
}
