package app.wardpulse

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import app.wardpulse.watchsync.ForegroundActivityTicket
import java.security.MessageDigest
import java.util.UUID

/** Local prototype. The signed-in decoder and explicit foreground caller are still gated. */
internal object AntigravityQuotaBridge {
    data class Window(val usedPercent: Double?, val verifiedResetAtMillis: Long? = null)
    data class Quota(val accountScope: String, val weekly: Window, val fiveHour: Window? = null)
    data class Observation(val quota: Quota, val observedAtMillis: Long)

    private const val RESULT_ACTION = "app.wardpulse.ANTIGRAVITY_QUOTA_RESULT"
    private const val TERMUX_PACKAGE = "com.termux"
    private const val COMMAND = "com.termux.RUN_COMMAND"
    private const val PERMISSION = "com.termux.permission.RUN_COMMAND"
    private const val TIMEOUT_MS = 30_000L
    private const val MAX_OUTPUT = 64 * 1024
    private val handler = Handler(Looper.getMainLooper())
    private var lastActivityTicket: String? = null
    private var pending: Request? = null

    private class Request(
        val uri: Uri,
        val activityTicket: String,
        val accountScope: String,
        val callback: PendingIntent,
        val elapsedDeadline: Long,
        val decode: (String) -> Quota?,
        val complete: (Observation?) -> Unit,
    ) {
        val timeout = Runnable { retire(this)?.complete?.invoke(null) }
    }

    /**
     * Dispatch only from the foreground caller with a separately qualified
     * SHA-256 digest of the installed Termux APK's current signing certificate.
     */
    fun launch(
        activity: Activity,
        activityTicket: String,
        accountScope: String,
        qualifiedSignerSha256: ByteArray?,
        decode: (String) -> Quota?,
        complete: (Observation?) -> Unit,
    ) {
        if (activity.isFinishing || activity.isDestroyed ||
            !Build.SUPPORTED_ABIS.contains("arm64-v8a") ||
            activity.checkSelfPermission(PERMISSION) != PackageManager.PERMISSION_GRANTED
        ) {
            complete(null)
            return
        }
        request(
            activity, activityTicket, accountScope, qualifiedSignerSha256,
            { currentSigner(activity.packageManager) }, decode, complete, activity::startService,
        )
    }

    @Suppress("DEPRECATION")
    private fun currentSigner(packageManager: PackageManager): ByteArray? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return null
        return try {
            packageManager.getPackageInfo(TERMUX_PACKAGE, PackageManager.GET_SIGNING_CERTIFICATES)
                .signingInfo?.apkContentsSigners?.singleOrNull()?.toByteArray()
        } catch (_: PackageManager.NameNotFoundException) {
            null
        } catch (_: SecurityException) {
            null
        }
    }

    // The test seam supplies a synthetic signer and dispatcher and uses the same PendingIntent.
    fun request(
        context: Context,
        activityTicket: String,
        accountScope: String,
        qualifiedSignerSha256: ByteArray?,
        readCurrentSigner: () -> ByteArray?,
        decode: (String) -> Quota?,
        complete: (Observation?) -> Unit,
        dispatch: (Intent) -> ComponentName?,
    ) {
        check(Looper.myLooper() == Looper.getMainLooper())
        val prior = pending
        if (prior != null && !ForegroundActivityTicket.isCurrent(prior.activityTicket)) {
            retire(prior)?.complete?.invoke(null)
        }
        if (pending != null || lastActivityTicket == activityTicket ||
            !ForegroundActivityTicket.isCurrent(activityTicket) ||
            accountScope.isBlank() || accountScope.trim() != accountScope ||
            qualifiedSignerSha256?.size != 32
        ) {
            complete(null)
            return
        }
        val signerDigest = readCurrentSigner()?.let { MessageDigest.getInstance("SHA-256").digest(it) }
        if (signerDigest == null || !MessageDigest.isEqual(qualifiedSignerSha256, signerDigest)) {
            complete(null)
            return
        }
        lastActivityTicket = activityTicket
        val uri = Uri.Builder().scheme("wardpulse-antigravity").authority("result")
            .appendPath(UUID.randomUUID().toString()).build()
        // Termux can supply the result extras. The fixed, private component, action
        // and data are already set and cannot be replaced by fill-in extras.
        val callback = PendingIntent.getBroadcast(
            context, 0,
            Intent(context, AntigravityQuotaReceiver::class.java).setAction(RESULT_ACTION).setData(uri),
            PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_MUTABLE,
        )
        val request = Request(
            uri, activityTicket, accountScope, callback, SystemClock.elapsedRealtime() + TIMEOUT_MS,
            decode, complete,
        )
        pending = request
        handler.postDelayed(request.timeout, TIMEOUT_MS)
        val command = Intent(COMMAND)
            .setClassName(TERMUX_PACKAGE, "com.termux.app.RunCommandService")
            .putExtra("${COMMAND}_PATH", "/data/data/com.termux/files/usr/bin/agy")
            .putExtra("${COMMAND}_ARGUMENTS", arrayOf("usage", "--json"))
            // Run without opening a terminal Activity that would retire this action.
            .putExtra("${COMMAND}_BACKGROUND", true)
            .putExtra("${COMMAND}_PENDING_INTENT", callback)
        val started = try {
            ForegroundActivityTicket.isCurrent(activityTicket) && dispatch(command) != null
        } catch (_: RuntimeException) {
            false
        }
        if (!started) retire(request)?.complete?.invoke(null)
    }

    fun receive(intent: Intent) {
        val request = pending ?: return
        if (intent.action != RESULT_ACTION || intent.data != request.uri) return
        retire(request)
        val quota = if (ForegroundActivityTicket.isCurrent(request.activityTicket) &&
            SystemClock.elapsedRealtime() <= request.elapsedDeadline
        ) {
            try {
                val result = intent.getBundleExtra("result")
                val output = result?.getString("stdout")
                if (result != null && result.getInt("exitCode", -1) == 0 && result.getInt("err", 0) == 0 &&
                    !output.isNullOrEmpty() && output.length <= MAX_OUTPUT
                ) request.decode(output) else null
            } catch (_: Exception) {
                null
            }
        } else null
        request.complete(
            quota?.takeIf {
                it.accountScope == request.accountScope &&
                    ForegroundActivityTicket.isCurrent(request.activityTicket)
            }?.let { Observation(it, System.currentTimeMillis()) },
        )
    }

    private fun retire(request: Request): Request? {
        if (pending !== request) return null
        pending = null
        handler.removeCallbacks(request.timeout)
        request.callback.cancel()
        return request
    }
}

/** Non-exported. The explicit one-shot PendingIntent is the callback capability. */
class AntigravityQuotaReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        AntigravityQuotaBridge.receive(intent)
    }
}
