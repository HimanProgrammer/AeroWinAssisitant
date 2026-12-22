package com.himanprogrammer.aero

import android.app.role.RoleManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var channel: MethodChannel? = null
    private var assistPending = false

    private fun isAssist(i: Intent?) =
        i?.action == Intent.ACTION_ASSIST || i?.action == Intent.ACTION_VOICE_COMMAND

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        assistPending = isAssist(intent)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aero/phone").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "launchedByAssist" -> {
                        result.success(assistPending)
                        assistPending = false
                    }
                    "isDefaultAssistant" -> result.success(isDefaultAssistant())
                    "openAssistantSettings" -> result.success(
                        tryStart(Intent(Settings.ACTION_VOICE_INPUT_SETTINGS)) ||
                            tryStart(Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS))
                    )
                    "openUrl" -> result.success(
                        tryStart(Intent(Intent.ACTION_VIEW, Uri.parse(call.arguments as String)))
                    )
                    "openApp" -> result.success(openApp(call.arguments as String))
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (isAssist(intent)) channel?.invokeMethod("assist", null)
    }

    private fun isDefaultAssistant(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val roles = getSystemService(RoleManager::class.java) ?: return false
            return roles.isRoleHeld(RoleManager.ROLE_ASSISTANT)
        }
        return Settings.Secure.getString(contentResolver, "assistant")
            ?.startsWith("$packageName/") == true
    }

    private fun tryStart(i: Intent): Boolean = try {
        startActivity(i)
        true
    } catch (e: ActivityNotFoundException) {
        false
    } catch (e: SecurityException) {
        false
    }

    private fun openApp(name: String): Boolean {
        fun norm(s: String) = s.lowercase().filter { it.isLetterOrDigit() }
        val want = norm(name)
        if (want.isEmpty()) return false
        val apps = packageManager.queryIntentActivities(
            Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0
        ).map { norm(it.loadLabel(packageManager).toString()) to it.activityInfo.packageName }
        val hit = apps.firstOrNull { it.first == want }
            ?: apps.filter { it.first.startsWith(want) }.minByOrNull { it.first.length }
            ?: return false
        val launch = packageManager.getLaunchIntentForPackage(hit.second) ?: return false
        return tryStart(launch)
    }
}
