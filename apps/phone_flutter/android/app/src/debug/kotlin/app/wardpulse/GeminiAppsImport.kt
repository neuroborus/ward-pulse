package app.wardpulse

import android.content.ActivityNotFoundException
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

internal fun createGeminiAppsImport(activity: MainActivity, messenger: BinaryMessenger): AutoCloseable {
    val session = UUID.randomUUID().toString()
    val channel = MethodChannel(messenger, "app.wardpulse/gemini_apps_import")
    channel.setMethodCallHandler { call, result ->
        val current = activity.resumed && call.arguments == session
        when (call.method) {
            "begin" -> result.success(session.takeIf { activity.resumed })
            "valid" -> result.success(current)
            "openFirefox" -> result.success(current && openUsageLimits(activity))
            "paste" -> result.success(if (current && activity.hasWindowFocus()) plainReceipt(activity) else null)
            else -> result.notImplemented()
        }
    }
    return AutoCloseable {
        channel.setMethodCallHandler(null)
        channel.invokeMethod("retired", session)
    }
}

private fun openUsageLimits(activity: MainActivity): Boolean = try {
    activity.startActivity(
        Intent(Intent.ACTION_VIEW, Uri.parse("https://gemini.google.com/usage?hl=en"))
            .setPackage("org.mozilla.firefox"),
    )
    true
} catch (_: ActivityNotFoundException) {
    false
} catch (_: SecurityException) {
    false
}

private fun plainReceipt(activity: MainActivity): String? {
    val clipboard = activity.getSystemService(ClipboardManager::class.java) ?: return null
    val clip = try {
        clipboard.primaryClip
    } catch (_: SecurityException) {
        null
    } ?: return null
    val description = clip.description
    if (clip.itemCount != 1 || description.mimeTypeCount != 1 ||
        description.getMimeType(0) != ClipDescription.MIMETYPE_TEXT_PLAIN
    ) return null
    val item = clip.getItemAt(0)
    if (item.uri != null || item.intent != null || item.htmlText != null) return null
    val text = item.text as? String ?: return null
    return text.takeIf { it.length <= 1024 && it.toByteArray(Charsets.UTF_8).size <= 1024 }
}
