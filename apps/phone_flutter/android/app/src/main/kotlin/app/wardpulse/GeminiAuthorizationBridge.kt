package app.wardpulse

import android.content.Intent

internal interface GeminiAuthorizationBridge {
    fun onPause() {}
    fun onResume() {}
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean = false
    fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, results: IntArray): Boolean = false
    fun close() {}
}

internal object InertGeminiAuthorization : GeminiAuthorizationBridge
