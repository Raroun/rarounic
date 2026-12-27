# SPDX-License-Identifier: AGPL-3.0-or-later
# Allow R8 to cleanly strip unused Flutter Play Core deferred-component references
# (com.google.android.play.core.*) from release APKs for F-Droid compliance.
-dontwarn com.google.android.play.core.**
# Preserve custom UnifiedPush background service, keystore & notification bridges under R8.
-keep class space.opensocial.rarounic.RarounicUnifiedPushService { *; }
-keep class space.opensocial.rarounic.RarounicKeystoreHelper { *; }
-keep class space.opensocial.rarounic.RarounicNotificationHelper { *; }
