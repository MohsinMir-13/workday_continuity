package com.workdaycontinuity.localstorage

import io.flutter.embedding.engine.plugins.FlutterPlugin

/** Installs a manifest merge rule that disables Android app data backup. */
class WorkdayLocalStoragePlugin : FlutterPlugin {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        // No runtime channel is needed on Android. allowBackup=false is applied
        // by the plugin manifest merge before the application is packaged.
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        // Nothing to release.
    }
}
