package com.example.technowiz

import android.app.ActivityManager
import android.app.admin.DevicePolicyManager
import android.content.Context
import android.os.Build
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val QUIZ_LOCK_CHANNEL = "technowiz/quiz_lock"
    }

    private var quizLockActive = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            QUIZ_LOCK_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "startQuizLock" -> {
                    val requestPin = call.argument<Boolean>("requestPin") ?: true
                    val locked = enableQuizLock(requestPin)
                    result.success(locked)
                }

                "stopQuizLock" -> {
                    disableQuizLock()
                    result.success(true)
                }

                "isQuizLocked" -> {
                    result.success(isInLockTaskMode())
                }

                else -> result.notImplemented()
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && quizLockActive) {
            applyImmersiveSticky()
        }
    }

    private fun isInLockTaskMode(): Boolean {
        val am = getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return false
        return am.lockTaskModeState != ActivityManager.LOCK_TASK_MODE_NONE
    }

    private fun enableQuizLock(requestPin: Boolean): Boolean {
        quizLockActive = true
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        applyImmersiveSticky()

        // Only invoke startLockTask() when this app is explicitly whitelisted
        // via DevicePolicyManager (Device Owner / Kiosk mode), so Android does
        // not pop up the system "App is pinned" prompt on standard phones.
        val dpm = getSystemService(Context.DEVICE_POLICY_SERVICE) as? DevicePolicyManager
        val lockTaskPermitted = dpm?.isLockTaskPermitted(packageName) == true

        if (requestPin && lockTaskPermitted && !isInLockTaskMode()) {
            try {
                startLockTask()
            } catch (_: Throwable) {
                // Immersive sticky + FLAG_SECURE + Flutter PopScope remain active.
            }
        }
        return isInLockTaskMode() || quizLockActive
    }

    private fun disableQuizLock() {
        quizLockActive = false
        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        clearImmersiveSticky()

        if (isInLockTaskMode()) {
            try {
                stopLockTask()
            } catch (_: Throwable) {
            }
        }
    }

    private fun applyImmersiveSticky() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let { controller ->
                controller.hide(WindowInsets.Type.systemBars())
                controller.systemBarsBehavior =
                    WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                    or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                    or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_FULLSCREEN
                )
        }
    }

    private fun clearImmersiveSticky() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(true)
            window.insetsController?.let { controller ->
                controller.systemBarsBehavior =
                    WindowInsetsController.BEHAVIOR_DEFAULT
                controller.show(WindowInsets.Type.systemBars())
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_VISIBLE
        }
        window.decorView.requestApplyInsets()
    }
}
