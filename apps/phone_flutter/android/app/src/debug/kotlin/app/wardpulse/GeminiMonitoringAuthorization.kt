package app.wardpulse

import android.Manifest
import android.accounts.Account
import android.accounts.AccountManager
import android.app.Activity
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import app.wardpulse.watchsync.ForegroundActivityTicket
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal fun createGeminiAuthorization(activity: MainActivity, messenger: BinaryMessenger): GeminiAuthorizationBridge =
    GeminiMonitoringAuthorization(activity, messenger, PlayServicesGeminiAuthorization(activity))

private const val GOOGLE_ACCOUNT_TYPE = "com.google"

internal interface GeminiAuthorizationSdk {
    fun chooser(): Intent
    fun savedAccount(name: String): Account?
    fun authorize(account: Account, complete: (Result<GeminiSdkResult>) -> Unit)
    fun decodeConsent(data: Intent): GeminiSdkResult
}

internal data class GeminiSdkResult(
    val resolution: PendingIntent?,
    val accessToken: String?,
    val scopes: List<String>,
)

private class PlayServicesGeminiAuthorization(private val activity: Activity) : GeminiAuthorizationSdk {
    override fun chooser(): Intent =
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

private class GeminiMonitoringAuthorization(
    private val activity: MainActivity,
    messenger: BinaryMessenger,
    private val sdk: GeminiAuthorizationSdk,
) : GeminiAuthorizationBridge {
    private enum class Stage { SELECTING, ACCOUNT_PERMISSION, CHOOSER, CONFIRMING, SDK, CONSENT, FINISHED }

    private class Transaction(
        val id: String,
        val generation: Long,
        val expected: Map<String, String>,
        val project: String,
        val savedAccountName: String?,
        var ticket: String,
        var reply: MethodChannel.Result?,
    ) {
        var stage = Stage.SELECTING
        var account: Account? = null
        var external: External? = null
    }

    private class External(val code: Int, val stage: Stage) {
        var paused = false
        var returned: (() -> Unit)? = null
    }

    private val channel = MethodChannel(messenger, "app.wardpulse/gemini_monitoring_authorization")
    private var current: Transaction? = null

    init {
        channel.setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, reply: MethodChannel.Result) {
        when (call.method) {
            "begin" -> begin(call, reply)
            "authorize" -> {
                val transaction = current
                if (transaction == null || transaction.stage != Stage.CONFIRMING ||
                    transaction.id != call.arguments
                ) {
                    reply.success(null)
                    return
                }
                transaction.reply = reply
                transaction.stage = Stage.SDK
                admit(transaction, Stage.SDK) {
                    sdk.authorize(checkNotNull(transaction.account)) { result ->
                        if (!owns(transaction, Stage.SDK)) return@authorize
                        result.fold(
                            onSuccess = { response ->
                                val resolution = response.resolution
                                if (resolution == null) {
                                    admit(transaction, Stage.SDK) { grant(transaction, response) }
                                } else {
                                    launch(transaction, Stage.SDK, Stage.CONSENT) { code ->
                                        activity.startIntentSenderForResult(resolution.intentSender, code, null, 0, 0, 0)
                                    }
                                }
                            },
                            onFailure = { failIfCurrent(transaction, Stage.SDK) },
                        )
                    }
                }
            }
            "cancel" -> {
                current?.takeIf { it.id == call.arguments }?.let(::retire)
                reply.success(null)
            }
            else -> reply.notImplemented()
        }
    }

    private fun begin(call: MethodCall, reply: MethodChannel.Result) {
        val id = call.argument<String>("action")
        val generation = call.argument<Number>("generation")?.toLong()
        val expected = call.argument<Map<String, String>>("expected")
        val project = call.argument<String>("projectId")
        val ticket = call.argument<String>("activityTicket")
        if (id == null || generation == null || expected == null || project == null || !projectId.matches(project) || ticket == null ||
            !activity.isForegroundTicketCurrent(ticket)
        ) {
            reply.success(null)
            return
        }
        // Dart cancels the previous action before acquiring a new shared ticket.
        if (current != null) {
            reply.success(null)
            return
        }
        val saved = call.argument<String>("accountId")
        val transaction = Transaction(id, generation, expected, project, saved, ticket, reply)
        current = transaction
        if (saved == null) {
            launch(transaction, Stage.SELECTING, Stage.CHOOSER) { code ->
                activity.startActivityForResult(sdk.chooser(), code)
            }
        } else if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.N_MR1 &&
            activity.checkSelfPermission(Manifest.permission.GET_ACCOUNTS) != PackageManager.PERMISSION_GRANTED
        ) {
            launch(transaction, Stage.SELECTING, Stage.ACCOUNT_PERMISSION) { code ->
                activity.requestPermissions(arrayOf(Manifest.permission.GET_ACCOUNTS), code)
            }
        } else {
            admit(transaction, Stage.SELECTING) { selectSaved(transaction) }
        }
    }

    private fun selectSaved(transaction: Transaction) {
        val account = sdk.savedAccount(checkNotNull(transaction.savedAccountName))
        if (account == null) fail(transaction, "account_missing")
        else select(transaction, account)
    }

    private fun owns(transaction: Transaction, stage: Stage): Boolean =
        current === transaction && transaction.stage == stage

    private fun admit(transaction: Transaction, stage: Stage, initiate: () -> Unit) {
        if (!owns(transaction, stage)) return
        if (!activity.isForegroundTicketCurrent(transaction.ticket)) {
            retire(transaction)
            return
        }
        val admitted = try {
            ForegroundActivityTicket.admitSelection(
                activity, "google.gemini-api.platform", transaction.generation,
                transaction.expected, transaction.ticket, Runnable(initiate),
            )
        } catch (_: Exception) {
            fail(transaction, "unavailable")
            return
        }
        if (!admitted) retire(transaction)
    }

    private fun launch(transaction: Transaction, from: Stage, stage: Stage, start: (Int) -> Unit) {
        admit(transaction, from) {
            val code = nextRequestCode()
            transaction.stage = stage
            transaction.external = External(code, stage)
            start(code)
        }
    }

    private fun select(transaction: Transaction, account: Account) {
        transaction.account = account
        transaction.stage = Stage.CONFIRMING
        answer(transaction, mapOf(
            "accountId" to account.name,
            "projectId" to transaction.project,
            "activityTicket" to transaction.ticket,
        ))
    }

    private fun grant(transaction: Transaction, grant: GeminiSdkResult) {
        val token = grant.accessToken
        if (grant.resolution != null || token.isNullOrEmpty()) {
            fail(transaction, "unavailable")
            return
        }
        transaction.stage = Stage.FINISHED
        answer(transaction, mapOf(
            "accountId" to checkNotNull(transaction.account).name,
            "projectId" to transaction.project,
            "activityTicket" to transaction.ticket,
            "accessToken" to token,
            "scopes" to grant.scopes,
        ))
    }

    private fun failIfCurrent(transaction: Transaction, stage: Stage) {
        admit(transaction, stage) { fail(transaction, "unavailable") }
    }

    private fun answer(transaction: Transaction, value: Map<String, Any>) {
        val reply = transaction.reply
        transaction.reply = null
        reply?.success(value)
    }

    private fun fail(transaction: Transaction, error: String) {
        if (current !== transaction) return
        if (!activity.isForegroundTicketCurrent(transaction.ticket)) {
            retire(transaction)
            return
        }
        transaction.stage = Stage.FINISHED
        transaction.external = null
        answer(transaction, mapOf("failure" to error, "activityTicket" to transaction.ticket))
    }

    private fun retire(transaction: Transaction) {
        if (current !== transaction) return
        current = null
        activity.endForegroundTicket(transaction.ticket)
        val reply = transaction.reply
        transaction.reply = null
        reply?.success(null)
    }

    override fun onPause() {
        val transaction = current ?: return
        val external = transaction.external
        if (external != null && external.stage == transaction.stage && !external.paused) {
            external.paused = true
        } else {
            retire(transaction)
        }
    }

    override fun onResume() {
        current?.let(::consumeResult)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        results: IntArray,
    ): Boolean = receive(requestCode, permissionResult = true) { transaction ->
        if (permissions.singleOrNull() == Manifest.permission.GET_ACCOUNTS &&
            results.singleOrNull() == PackageManager.PERMISSION_GRANTED
        ) {
            selectSaved(transaction)
        } else {
            fail(transaction, "account_permission_denied")
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean =
        receive(requestCode) { transaction ->
            if (resultCode != Activity.RESULT_OK || data == null) {
                retire(transaction)
            } else if (transaction.stage == Stage.CHOOSER) {
                val type = data.getStringExtra(AccountManager.KEY_ACCOUNT_TYPE)
                val name = data.getStringExtra(AccountManager.KEY_ACCOUNT_NAME)
                if (type != GOOGLE_ACCOUNT_TYPE || name.isNullOrBlank() ||
                    name.trim() != name || name.any { it.isISOControl() }
                ) {
                    fail(transaction, "unavailable")
                } else {
                    select(transaction, Account(name, type))
                }
            } else {
                grant(transaction, sdk.decodeConsent(data))
            }
        }

    private fun receive(
        code: Int,
        permissionResult: Boolean = false,
        deliver: (Transaction) -> Unit,
    ): Boolean {
        if (code !in FIRST_CODE until nextCode) return false
        val transaction = current ?: return true
        val external = transaction.external ?: return true
        val permission = external.stage == Stage.ACCOUNT_PERMISSION
        if (external.code == code && external.stage == transaction.stage &&
            permission == permissionResult && external.returned == null
        ) {
            external.returned = { deliver(transaction) }
            consumeResult(transaction)
        }
        return true
    }

    private fun consumeResult(transaction: Transaction) {
        val external = transaction.external ?: return
        val deliver = external.returned ?: return
        if (!activity.resumed || !owns(transaction, external.stage)) return
        transaction.external = null
        if (external.paused) {
            val fresh = activity.beginForegroundTicket()
            if (fresh == null) {
                retire(transaction)
                return
            }
            transaction.ticket = fresh
        }
        admit(transaction, external.stage, deliver)
    }

    override fun close() {
        channel.setMethodCallHandler(null)
        current?.let(::retire)
    }

    private companion object {
        const val FIRST_CODE = 0x6000
        const val LAST_CODE = 0x7fff
        val projectId = Regex("[a-z][a-z0-9-]{4,28}[a-z0-9]")
        var nextCode = FIRST_CODE

        fun nextRequestCode(): Int {
            check(nextCode <= LAST_CODE)
            return nextCode++
        }
    }
}
