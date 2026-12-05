package app.wardpulse

import android.accounts.Account
import android.accounts.AccountManager
import android.app.Activity
import android.content.Intent
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import io.flutter.plugin.common.BinaryMessenger

internal fun createGeminiAuthorization(activity: MainActivity, messenger: BinaryMessenger): GeminiAuthorizationBridge =
    GeminiMonitoringAuthorization(activity, messenger, PlayServicesGeminiAuthorization(activity))

private class PlayServicesGeminiAuthorization(private val activity: Activity) : GeminiAuthorizationSdk {
    override fun chooser(requestCode: Int): Intent =
        AccountManager.newChooseAccountIntent(null, null, arrayOf(GOOGLE_ACCOUNT_TYPE), null, null, null, null)

    override fun savedAccount(name: String): Account? =
        AccountManager.get(activity).getAccountsByType(GOOGLE_ACCOUNT_TYPE).firstOrNull { it.name == name }

    override fun authorize(account: Account, complete: (Result<GeminiSdkResult>) -> Unit) {
        val request = AuthorizationRequest.builder()
            .setAccount(account)
            .setRequestedScopes(listOf(
                Scope("https://www.googleapis.com/auth/monitoring.read"),
                Scope("openid"),
                Scope("email"),
            ))
            .setOptOutIncludingGrantedScopes(true)
            .build()
        Identity.getAuthorizationClient(activity).authorize(request).addOnCompleteListener { task ->
            complete(runCatching { decode(task.result) })
        }
    }

    override fun decodeConsent(data: Intent): GeminiSdkResult =
        decode(Identity.getAuthorizationClient(activity).getAuthorizationResultFromIntent(data))

    private fun decode(result: AuthorizationResult): GeminiSdkResult {
        val resolution = result.pendingIntent
        return if (resolution != null) {
            GeminiSdkResult(resolution, null, emptyList())
        } else {
            GeminiSdkResult(null, result.accessToken, result.grantedScopes.orEmpty())
        }
    }
}
