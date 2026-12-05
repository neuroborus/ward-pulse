package app.wardpulse

import android.app.PendingIntent
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.test.InstrumentationTestCase
import app.wardpulse.watchsync.ForegroundActivityTicket
import org.json.JSONObject
import java.security.MessageDigest
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

@Suppress("DEPRECATION")
class AntigravityQuotaBridgeTest : InstrumentationTestCase() {
    private val context get() = instrumentation.targetContext
    private data class Reply(val observation: AntigravityQuotaBridge.Observation?)

    private val replies = LinkedBlockingQueue<Reply>()
    private val scope = "local-test@example.invalid"
    private val signer = "synthetic certificate".toByteArray()
    private val qualifiedSigner = MessageDigest.getInstance("SHA-256").digest(signer)

    fun testFixedIntentAndPrivateSingleUseResult() {
        var callback: PendingIntent? = null
        withActivityTicket { ticket ->
            instrumentation.runOnMainSync {
                AntigravityQuotaBridge.request(
                    context, ticket, scope, qualifiedSigner, { signer }, ::decode, ::complete,
                ) { intent ->
                    assertEquals("com.termux.RUN_COMMAND", intent.action)
                    assertEquals("com.termux/com.termux.app.RunCommandService", intent.component?.flattenToString())
                    assertEquals("/data/data/com.termux/files/usr/bin/agy", intent.getStringExtra("com.termux.RUN_COMMAND_PATH"))
                    assertEquals(listOf("usage", "--json"), intent.getStringArrayExtra("com.termux.RUN_COMMAND_ARGUMENTS")?.toList())
                    assertTrue(intent.getBooleanExtra("com.termux.RUN_COMMAND_BACKGROUND", false))
                    callback = intent.getParcelableExtra("com.termux.RUN_COMMAND_PENDING_INTENT")
                    intent.component
                }
                // A look-alike reply with no capability cannot consume the live request.
                AntigravityQuotaReceiver().onReceive(
                    context,
                    result(scope).setAction("app.wardpulse.ANTIGRAVITY_QUOTA_RESULT")
                        .setData(Uri.parse("wardpulse-antigravity://result/wrong-ticket")),
                )
                assertTrue(replies.isEmpty())
            }
            val receipt = checkNotNull(callback)
            receipt.send(context, 0, result(scope))
            assertEquals(0.0, checkNotNull(next()?.quota?.weekly?.usedPercent), 0.0)
            try {
                receipt.send(context, 0, result(scope))
                fail("A consumed callback must reject replay.")
            } catch (_: PendingIntent.CanceledException) {
                // The system granted the explicit PendingIntent once.
            }
        }
    }

    fun testWrongAccountRetiredActivityAndMissingCommandLeaveNoReading() {
        for (case in listOf("wrong-account", "retired", "missing", "denied", "unqualified")) {
            withActivityTicket { ticket ->
                var callback: PendingIntent? = null
                instrumentation.runOnMainSync {
                    AntigravityQuotaBridge.request(
                        context, ticket, scope, qualifiedSigner, { signer }, ::decode, ::complete,
                    ) { intent ->
                        when (case) {
                            "missing" -> null
                            "denied" -> throw SecurityException()
                            else -> {
                                callback = intent.getParcelableExtra("com.termux.RUN_COMMAND_PENDING_INTENT")
                                intent.component
                            }
                        }
                    }
                    if (case == "retired") ForegroundActivityTicket.end(ticket)
                }
                if (case == "unqualified") {
                    callback?.send(context, 0, bundleResult("{}"))
                } else {
                    val returnedScope = if (case == "wrong-account") "other@example.invalid" else scope
                    callback?.send(context, 0, result(returnedScope))
                }
                assertNull(case, next())
            }
        }
    }

    fun testUnqualifiedTermuxCannotReceiveCallback() {
        for ((expectedDigest, installedSigner) in listOf(
            null to signer,
            ByteArray(31) to signer,
            qualifiedSigner to null,
            qualifiedSigner to "different certificate".toByteArray(),
        )) {
            withActivityTicket { ticket ->
                var dispatched = false
                instrumentation.runOnMainSync {
                    AntigravityQuotaBridge.request(
                        context, ticket, scope, expectedDigest, { installedSigner }, ::decode, ::complete,
                    ) {
                        dispatched = true
                        null
                    }
                }
                assertFalse("An unqualified Termux installation reached dispatch.", dispatched)
                assertNull(next())
            }
        }
    }

    private fun withActivityTicket(run: (String) -> Unit) {
        val ticket = checkNotNull(ForegroundActivityTicket.begin())
        try {
            run(ticket)
        } finally {
            ForegroundActivityTicket.end(ticket)
        }
    }

    private fun result(account: String) = bundleResult("""{"accountScope":"$account","weekly":0}""")

    private fun bundleResult(stdout: String) = Intent().putExtra("result", Bundle().apply {
        putInt("exitCode", 0)
        putString("stdout", stdout)
    })

    private fun decode(output: String): AntigravityQuotaBridge.Quota? {
        val json = JSONObject(output)
        if (!json.has("accountScope") || !json.has("weekly")) return null
        return AntigravityQuotaBridge.Quota(
            json.getString("accountScope"),
            AntigravityQuotaBridge.Window(json.getDouble("weekly")),
        )
    }

    private fun complete(result: AntigravityQuotaBridge.Observation?) {
        replies.add(Reply(result))
    }

    private fun next(): AntigravityQuotaBridge.Observation? =
        checkNotNull(replies.poll(5, TimeUnit.SECONDS)).observation
}
