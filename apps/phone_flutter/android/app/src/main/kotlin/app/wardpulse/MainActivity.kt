package app.wardpulse

import android.content.Intent
import android.util.Log
import app.wardpulse.watchsync.ForegroundActivityTicket
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var watchRefreshChannel: MethodChannel? = null
    private var pendingWatchRefresh: PendingWatchRefresh? = null
    private var watchRefreshReady = false
    private var navigationChannel: MethodChannel? = null
    private var foregroundChannel: MethodChannel? = null
    private var foregroundTicket: String? = null
    private var geminiAuthorization: GeminiAuthorizationBridge? = null
    private var geminiAppsImport: AutoCloseable? = null
    internal var resumed = false
        private set
    private val dashboardLaunch = DashboardLaunchRequest()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (!flutterEngine.plugins.has(CursorSignInPlugin::class.java)) {
            flutterEngine.plugins.add(CursorSignInPlugin(flutterEngine))
        }

        foregroundChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "app.wardpulse/foreground_activity",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "begin" -> {
                        result.success(beginForegroundTicket())
                    }
                    "valid" ->
                        result.success(isForegroundTicketCurrent(call.arguments as? String))
                    "end" -> {
                        (call.arguments as? String)?.let(::endForegroundTicket)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        geminiAuthorization = createGeminiAuthorization(this, flutterEngine.dartExecutor.binaryMessenger)
        geminiAppsImport = createGeminiAppsImport(this, flutterEngine.dartExecutor.binaryMessenger)

        recordWatchRefresh(intent)
        watchRefreshChannel =
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                WATCH_REFRESH_CHANNEL_NAME,
            ).also { channel ->
                channel.setMethodCallHandler { call, result ->
                    when (call.method) {
                        WATCH_REFRESH_READY_METHOD -> {
                            // Dart decides whether startup can poll before creating its first load.
                            watchRefreshReady = true
                            result.success(takeWatchRefresh()?.arguments())
                        }
                        else -> result.notImplemented()
                    }
                }
            }

        navigationChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NAVIGATION_CHANNEL_NAME)
                .also { channel ->
                    channel.setMethodCallHandler { call, result ->
                        when (call.method) {
                            NAVIGATION_READY_METHOD -> {
                                dashboardLaunch.markReady()
                                flushPendingDashboardLaunch()
                                result.success(null)
                            }
                            else -> result.notImplemented()
                        }
                    }
                }
        markPendingDashboardLaunch(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        recordWatchRefresh(intent)
        flushPendingWatchRefresh()
        if (markPendingDashboardLaunch(intent)) {
            flushPendingDashboardLaunch()
        }
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        geminiAuthorization?.onResume()
    }

    override fun onPause() {
        resumed = false
        retireForegroundTicket()
        geminiAuthorization?.onPause()
        super.onPause()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (geminiAuthorization?.onActivityResult(requestCode, resultCode, data) != true) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        if (geminiAuthorization?.onRequestPermissionsResult(requestCode, permissions, grantResults) != true) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        }
    }

    override fun onDestroy() {
        retireForegroundTicket()
        closeGoogleBridges()
        super.onDestroy()
    }

    internal fun beginForegroundTicket(): String? =
        if (resumed && foregroundTicket == null) {
            ForegroundActivityTicket.begin().also { foregroundTicket = it }
        } else {
            null
        }

    internal fun isForegroundTicketCurrent(ticket: String?): Boolean =
        resumed && ticket != null && ticket == foregroundTicket && ForegroundActivityTicket.isCurrent(ticket)

    internal fun endForegroundTicket(ticket: String) {
        if (ticket == foregroundTicket) retireForegroundTicket()
    }

    private fun closeGoogleBridges() {
        geminiAppsImport?.close()
        geminiAppsImport = null
        geminiAuthorization?.close()
        geminiAuthorization = null
    }

    private fun retireForegroundTicket() {
        foregroundTicket?.let(ForegroundActivityTicket::end)
        foregroundTicket = null
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        closeGoogleBridges()
        foregroundChannel?.setMethodCallHandler(null)
        foregroundChannel = null
        retireForegroundTicket()
        watchRefreshChannel?.setMethodCallHandler(null)
        watchRefreshChannel = null
        watchRefreshReady = false
        navigationChannel?.setMethodCallHandler(null)
        navigationChannel = null
        dashboardLaunch.reset()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun markPendingDashboardLaunch(intent: Intent?): Boolean {
        if (!dashboardLaunch.record(intent?.action)) return false
        // Consume before dispatch so activity recreation cannot replay this intent.
        intent?.action = null
        return true
    }

    private fun flushPendingDashboardLaunch() {
        val channel = navigationChannel ?: return
        if (dashboardLaunch.takeReadyRequest()) {
            channel.invokeMethod(OPEN_DASHBOARD_METHOD, null)
        }
    }

    private fun flushPendingWatchRefresh() {
        if (!watchRefreshReady) return
        val channel = watchRefreshChannel ?: return
        val pending = takeWatchRefresh() ?: return
        Log.i(TAG, "Forwarding watch refresh request to Flutter.")
        channel.invokeMethod(WATCH_REFRESH_METHOD, pending.arguments())
    }

    private fun recordWatchRefresh(intent: Intent?) {
        if (intent == null) return
        val request = WatchRefreshListenerService.read(intent) ?: return
        pendingWatchRefresh?.let { WatchRefreshListenerService.consume(it.source) }
        pendingWatchRefresh = PendingWatchRefresh(intent, request)
    }

    private fun takeWatchRefresh(): WatchRefreshIntent? {
        val pending = pendingWatchRefresh ?: return null
        pendingWatchRefresh = null
        WatchRefreshListenerService.consume(pending.source)
        return pending.request
    }

    private data class PendingWatchRefresh(val source: Intent, val request: WatchRefreshIntent)

    private companion object {
        const val TAG = "WardPulseRefresh"
        const val WATCH_REFRESH_CHANNEL_NAME = "app.wardpulse/watch_refresh"
        const val WATCH_REFRESH_METHOD = "watchRefreshRequested"
        const val WATCH_REFRESH_READY_METHOD = "watchRefreshChannelReady"
        const val NAVIGATION_CHANNEL_NAME = "app.wardpulse/app_navigation"
        const val NAVIGATION_READY_METHOD = "navigationChannelReady"
        const val OPEN_DASHBOARD_METHOD = "openDashboard"
    }
}
