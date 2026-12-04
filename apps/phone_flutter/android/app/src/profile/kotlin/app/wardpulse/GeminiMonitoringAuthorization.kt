package app.wardpulse

import io.flutter.plugin.common.BinaryMessenger

@Suppress("UNUSED_PARAMETER")
internal fun createGeminiAuthorization(activity: MainActivity, messenger: BinaryMessenger): GeminiAuthorizationBridge =
    InertGeminiAuthorization

@Suppress("UNUSED_PARAMETER")
internal fun createGeminiAppsImport(activity: MainActivity, messenger: BinaryMessenger): AutoCloseable? = null
