package com.elevenmessenger.android

import android.content.Intent
import android.widget.TextView
import android.view.View
import android.view.ViewGroup
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import core.Core
import core.Listener
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class SharedCoreTest {
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private val context get() = instrumentation.targetContext
    private fun fixture() = JSONObject(context.filesDir.resolve("mobile-fixture.json").readText())

    @Test fun encryptedStorageAndNativeBindings() {
        val plain = "Android JNI round-trip 👋".toByteArray()
        val key = ByteArray(32) { (it + 1).toByte() }
        val sealed = Core.seal(key, plain)
        assertFalse(sealed.contentEquals(plain))
        assertArrayEquals(plain, Core.open(key, sealed))
        sealed[sealed.size - 1] = (sealed.last().toInt() xor 1).toByte()
        try { Core.open(key, sealed); fail("tampering accepted") } catch (_: Exception) { }
        val sessions = JSONArray().put(fixture().getJSONObject("session"))
        val store = SessionStore(context)
        store.save(sessions)
        assertEquals(sessions.toString(), store.load().toString())
        val prefs = context.getSharedPreferences("identities", 0).getString("sealed", "")!!
        assertFalse(prefs.contains("userPriv"))
        assertFalse(prefs.contains(sessions.getJSONObject(0).getString("token")))
    }
    @Test fun realServerSendReceiveEditDeleteReconnect() {
        val f = fixture()
        val engine = Core.newEngine(f.getJSONObject("session").toString())
        try {
            assertTrue(engine.threads().contains("Mobile test"))
            val thread = f.getString("thread")
            val events = LinkedBlockingQueue<String>()
            val listener = object : Listener { override fun onEvent(event: String?) { if (event != null) events.offer(event) } }
            fun await(type: String): JSONObject {
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(15)
                while (System.nanoTime() < deadline) {
                    val raw = events.poll(1, TimeUnit.SECONDS) ?: continue
                    val event = JSONObject(engine.openFrame(raw))
                    if (event.optString("type") == type) return event
                }
                throw AssertionError("No $type event")
            }
            engine.start(listener); await("ready")
            val text = "Android JNI live test ${System.nanoTime()}"
            val stored = JSONObject(engine.send(thread, text))
            assertEquals(text, await("msg").getJSONObject("payload").getString("text"))
            assertTrue(engine.history(thread, 0).contains(text))
            engine.edit(thread, stored.getLong("id"), JSONObject().put("text", "Edited on Android").toString())
            assertEquals("Edited on Android", await("edit").getJSONObject("payload").getString("text"))
            engine.delete(thread, stored.getLong("id")); await("delete")
            assertFalse(engine.history(thread, 0).contains("Edited on Android"))
            val bytes = "Attachment from Android".toByteArray()
            val attachment = JSONObject(engine.upload(thread, "test.txt", "text/plain", bytes))
            assertArrayEquals(bytes, engine.download(thread, attachment.getString("id")))
            engine.stop(); engine.start(listener); await("ready")
            engine.send(thread, "Android after reconnect"); await("msg")
        } finally { engine.stop() }
    }
    @Test fun nativeChatScreenLoadsAndSends() {
        val f = fixture()
        SessionStore(context).save(JSONArray().put(f.getJSONObject("session")))
        val activity = instrumentation.startActivitySync(Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        fun find(v: View, text: String): TextView? {
            if (v is TextView && v.text.toString() == text) return v
            if (v is ViewGroup) for (i in 0 until v.childCount) find(v.getChildAt(i), text)?.let { return it }
            return null
        }
        fun awaitView(text: String): TextView {
            var found: TextView? = null
            repeat(150) {
                instrumentation.runOnMainSync { found = find(activity.window.decorView, text) }
                if (found != null) return found!!
                Thread.sleep(100)
            }
            throw AssertionError("Native screen never displayed: $text")
        }
        try {
            val chat = awaitView("Mobile test")
            instrumentation.runOnMainSync { chat.performClick() }
            val incoming = awaitView("Hello Android and iOS from the real server")
            var wasReacted = false
            instrumentation.runOnMainSync { wasReacted = find(activity.window.decorView, "👍 1") != null; incoming.performLongClick() }
            androidx.test.espresso.Espresso.onView(androidx.test.espresso.matcher.ViewMatchers.withText("React"))
                .perform(androidx.test.espresso.action.ViewActions.click())
            androidx.test.espresso.Espresso.onView(androidx.test.espresso.matcher.ViewMatchers.withText("👍"))
                .perform(androidx.test.espresso.action.ViewActions.click())
            if (!wasReacted) awaitView("👍 1") else {
                var remains = true
                repeat(100) {
                    instrumentation.runOnMainSync { remains = find(activity.window.decorView, "👍 1") != null }
                    if (remains) Thread.sleep(100)
                }
                assertFalse("Reaction did not toggle off", remains)
            }
            val message = "Sent from Android native UI"
            instrumentation.runOnMainSync {
                fun input(v: View): android.widget.EditText? {
                    if (v is android.widget.EditText) return v
                    if (v is ViewGroup) for (i in 0 until v.childCount) input(v.getChildAt(i))?.let { return it }
                    return null
                }
                input(activity.window.decorView)!!.setText(message)
                find(activity.window.decorView, "Send")!!.performClick()
            }
            awaitView(message)
            // Capture only the synthetic test account, never a member's screen.
            instrumentation.runOnMainSync { activity.window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE) }
            instrumentation.waitForIdleSync()
            Thread.sleep(300)
            instrumentation.uiAutomation.takeScreenshot()?.let { shot ->
                context.filesDir.resolve("mobile-ui.png").outputStream().use { shot.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }; shot.recycle()
            }
            instrumentation.runOnMainSync { activity.window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE) }
            val verifier = Core.newEngine(f.getJSONObject("session").toString())
            try { verifier.threads(); assertTrue(verifier.history(f.getString("thread"), 0).contains(message)) } finally { verifier.stop() }
        } finally { instrumentation.runOnMainSync { activity.finish() } }
    }
}
