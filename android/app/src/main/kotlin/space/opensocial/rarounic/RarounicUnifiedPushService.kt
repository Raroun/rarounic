// SPDX-License-Identifier: AGPL-3.0-or-later
package space.opensocial.rarounic

import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import org.unifiedpush.flutter.connector.UnifiedPushService

/**
 * Custom UnifiedPush [UnifiedPushService] that attaches [RarounicKeystoreHelper]
 * and [RarounicNotificationHelper] before starting the headless Dart background
 * engine (`--unifiedpush-bg`). This allows Friendica wake-up fetches to
 * authenticate via AndroidKeyStore and show native notifications even when the
 * foreground Activity is closed.
 */
class RarounicUnifiedPushService : UnifiedPushService() {
    override fun getEngine(context: Context): FlutterEngine {
        return FlutterEngine(context).apply {
            RarounicKeystoreHelper.registerChannel(this, context.applicationContext)
            RarounicNotificationHelper.registerChannel(
                this,
                context.applicationContext,
                isForeground = false,
            )
            localizationPlugin.sendLocalesToFlutter(
                context.resources.configuration
            )
            dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault(),
                listOf("--unifiedpush-bg")
            )
        }
    }
}
