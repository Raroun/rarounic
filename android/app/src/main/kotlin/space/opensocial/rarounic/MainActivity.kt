// SPDX-License-Identifier: AGPL-3.0-or-later
package space.opensocial.rarounic

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        RarounicNotificationHelper.attachActivity(this)
        RarounicNotificationHelper.handleLaunchIntent(intent, deliverImmediately = false)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        RarounicNotificationHelper.handleLaunchIntent(intent, deliverImmediately = true)
    }

    override fun onDestroy() {
        RarounicNotificationHelper.detachActivity(this)
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        RarounicKeystoreHelper.registerChannel(flutterEngine, applicationContext)
        RarounicNotificationHelper.registerChannel(
            flutterEngine,
            applicationContext,
            isForeground = true,
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (RarounicNotificationHelper.onRequestPermissionsResult(requestCode, grantResults)) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }
}
