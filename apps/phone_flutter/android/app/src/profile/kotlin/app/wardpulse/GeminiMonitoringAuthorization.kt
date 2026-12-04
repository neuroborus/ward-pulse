package app.wardpulse

import io.flutter.plugin.common.BinaryMessenger

@Suppress("UNUSED_PARAMETER")
internal fun createGeminiAuthorization(activity: MainActivity, messenger: BinaryMessenger): GeminiAuthorizationBridge =
    InertGeminiAuthorization
