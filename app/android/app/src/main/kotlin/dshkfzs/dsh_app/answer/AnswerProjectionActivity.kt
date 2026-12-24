package dshkfzs.dsh_app.answer

import android.app.Activity
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.os.Bundle

/** Asks for the one system screen-capture consent used by [AnswerOverlayService]. */
class AnswerProjectionActivity : Activity() {
    private var requested = false
    private var handedOff = false

    @Suppress("DEPRECATION")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        requested = savedInstanceState?.getBoolean("requested") == true
        if (requested) return
        requested = true
        try {
            val manager = getSystemService(MediaProjectionManager::class.java)
            startActivityForResult(manager.createScreenCaptureIntent(), REQUEST)
        } catch (_: Exception) {
            finish()
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putBoolean("requested", requested)
        super.onSaveInstanceState(outState)
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST || handedOff) return
        if (resultCode != RESULT_OK || data == null) {
            finish()
            return
        }
        try {
            startForegroundService(
                Intent(this, AnswerOverlayService::class.java)
                    .putExtra("result_code", resultCode)
                    .putExtra("result_data", data),
            )
            handedOff = true
        } catch (_: Exception) {}
        finish()
    }

    companion object {
        private const val REQUEST = 41
    }
}
