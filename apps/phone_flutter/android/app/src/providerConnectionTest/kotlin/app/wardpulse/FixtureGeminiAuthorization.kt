package app.wardpulse

import android.accounts.Account
import android.accounts.AccountManager
import android.app.Activity
import android.app.PendingIntent
import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal fun createGeminiAuthorization(activity: MainActivity, messenger: BinaryMessenger): GeminiAuthorizationBridge {
    val sdk = FixtureGeminiAuthorization(activity)
    val bridge = GeminiMonitoringAuthorization(activity, messenger, sdk)
    val control = MethodChannel(messenger, "app.wardpulse/provider_connection_test/gemini")
    control.setMethodCallHandler(sdk::handle)
    return object : GeminiAuthorizationBridge by bridge {
        override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
            val handled = bridge.onActivityResult(requestCode, resultCode, data)
            if (handled) sdk.observeActivityResult(requestCode, resultCode)
            return handled
        }

        override fun close() {
            control.setMethodCallHandler(null)
            sdk.close()
            bridge.close()
        }
    }
}

private const val ACCOUNT = "gemini-fixture@example.invalid"
private const val TOKEN = "synthetic-gemini-grant"
private const val DUPLICATE = "duplicate"
private const val DENY = "deny"
private const val ACCESS_TOKEN = "token"
private const val SCOPES = "scopes"

private object FixtureActivityResults {
    var consents = 0
}

private class FixtureGeminiAuthorization(private val activity: MainActivity) : GeminiAuthorizationSdk {
    private var chooserCode: Int? = null
    private var chooserResult: PendingIntent? = null
    private var replayCode: Int? = null
    private val replayResults = mutableListOf<String>()
    private var heldCompletion: (() -> Unit)? = null
    private var replayChooser = false
    private var denyConsent = false
    private var holdAuthorization = false
    private var authorizations = 0
    private var consentLaunches = 0
    private var lastAuthorizedAccount: String? = null

    fun handle(call: MethodCall, reply: MethodChannel.Result) {
        when (call.method) {
            "configure" -> {
                replayChooser = call.argument<Boolean>("replayChooser") == true
                denyConsent = call.argument<Boolean>("denyConsent") == true
                holdAuthorization = call.argument<Boolean>("holdAuthorization") == true
                reply.success(null)
            }
            "state" -> reply.success(mapOf(
                "consents" to FixtureActivityResults.consents,
                "consentLaunches" to consentLaunches,
                "replayResults" to replayResults.toList(),
                "held" to (heldCompletion != null),
                "authorizations" to authorizations,
                "lastAccount" to lastAuthorizedAccount,
            ))
            "releaseAuthorization" -> {
                val complete = checkNotNull(heldCompletion)
                heldCompletion = null
                complete()
                reply.success(null)
            }
            else -> reply.notImplemented()
        }
    }

    override fun chooser(requestCode: Int): Intent {
        val previous = chooserResult
        val replay = replayChooser
        replayChooser = false
        if (replay) {
            replayCode = checkNotNull(chooserCode)
            replayResults.clear()
        }
        if (!replay) previous?.cancel()
        chooserCode = requestCode
        chooserResult = activity.createPendingResult(
            requestCode, Intent(), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT,
        )
        return Intent(activity, GeminiFixtureChooserActivity::class.java).apply {
            if (replay) putExtra(DUPLICATE, checkNotNull(previous))
        }
    }

    fun observeActivityResult(requestCode: Int, resultCode: Int) {
        val previous = replayCode ?: return
        when {
            requestCode == previous && resultCode == Activity.RESULT_CANCELED ->
                replayResults.add("previous")
            requestCode == chooserCode -> {
                if (resultCode == Activity.RESULT_OK) replayResults.add("current")
                replayCode = null
            }
        }
    }

    override fun savedAccount(name: String): Account? =
        if (name == ACCOUNT) Account(name, GOOGLE_ACCOUNT_TYPE) else null

    override fun authorize(account: Account, complete: (Result<GeminiSdkResult>) -> Unit) {
        lastAuthorizedAccount = account.name
        val intent = Intent(activity, GeminiFixtureConsentActivity::class.java).putExtra(DENY, denyConsent)
        val resolution = PendingIntent.getActivity(
            activity, ++authorizations, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT,
        )
        denyConsent = false
        val resolve = { complete(Result.success(GeminiSdkResult(resolution, null, emptyList()))) }
        if (holdAuthorization) {
            holdAuthorization = false
            check(heldCompletion == null)
            heldCompletion = resolve
        } else {
            // Complete after the admission callback, as Play Services does.
            activity.window.decorView.post { resolve() }
        }
    }

    override fun decodeConsent(data: Intent): GeminiSdkResult =
        GeminiSdkResult(null, data.getStringExtra(ACCESS_TOKEN), data.getStringArrayListExtra(SCOPES).orEmpty())

    override fun launchConsent(activity: Activity, resolution: PendingIntent, requestCode: Int) {
        consentLaunches++
        super.launchConsent(activity, resolution, requestCode)
    }

    fun close() {
        chooserResult?.cancel()
        heldCompletion = null
    }
}

class GeminiFixtureChooserActivity : Activity() {
    @Suppress("DEPRECATION")
    override fun onPostResume() {
        super.onPostResume()
        if (isFinishing) return
        val duplicate = intent.getParcelableExtra<PendingIntent>(DUPLICATE)
        if (duplicate != null) {
            // Queue the old result before returning this chooser's own result.
            duplicate.send(RESULT_CANCELED)
        }
        setResult(RESULT_OK, Intent().apply {
            putExtra(AccountManager.KEY_ACCOUNT_TYPE, GOOGLE_ACCOUNT_TYPE)
            putExtra(AccountManager.KEY_ACCOUNT_NAME, ACCOUNT)
        })
        finish()
    }
}

class GeminiFixtureConsentActivity : Activity() {
    override fun onPostResume() {
        super.onPostResume()
        if (isFinishing) return
        FixtureActivityResults.consents++
        if (!intent.getBooleanExtra(DENY, false)) {
            setResult(RESULT_OK, Intent().apply {
                putExtra(ACCESS_TOKEN, TOKEN)
                putStringArrayListExtra(SCOPES, arrayListOf(
                    "https://www.googleapis.com/auth/monitoring.read",
                    "openid",
                    "email",
                ))
            })
        }
        finish()
    }
}
