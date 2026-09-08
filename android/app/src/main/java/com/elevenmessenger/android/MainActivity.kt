package com.elevenmessenger.android

import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.*
import core.Core
import core.Engine
import core.Listener
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors

/** Native host: Go owns protocol/crypto, Android owns UI, lifecycle and keys. */
class MainActivity : Activity() {
    private val worker = Executors.newSingleThreadExecutor()
    private lateinit var store: SessionStore
    private var sessions = JSONArray()
    private var engine: Engine? = null
    private var current: JSONObject? = null
    private var epoch = 0
    private var started = false
    private var socketEpoch = 0
    private var screen = "join"
    private var thread = ""
    private var threadTitle = ""
    private var threadEpoch = 0
    private val messages = sortedMapOf<Long, JSONObject>()
    private lateinit var root: LinearLayout
    private var status: TextView? = null
    private var feed: LinearLayout? = null
    private var scroll: ScrollView? = null
    private var composer: EditText? = null
    private var reply: JSONObject? = null
    private var sending = false
    private var pickedThread = ""
    private var pickedEpoch = 0
    private var exporting: Pair<String, String>? = null
    private val purple = Color.rgb(112, 83, 219)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Chat content and identity entry stay out of task-switcher snapshots.
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        store = SessionStore(this)
        try { sessions = store.load() } catch (_: Exception) {
            showJoin()
            AlertDialog.Builder(this).setTitle("Saved identity unavailable")
                .setMessage("This device could not unlock its saved identity. Use an add-device link to sign in again.")
                .setPositiveButton("OK", null).show()
            return
        }
        val base = savedInstanceState?.getString("base")
        val selected = (0 until sessions.length()).map { sessions.getJSONObject(it) }.firstOrNull { it.optString("base") == base }
            ?: sessions.optJSONObject(0)
        if (selected != null) activate(selected) else showJoin(intent?.dataString ?: "")
        if (intent?.dataString != null && selected != null) showJoin(intent.dataString!!)
    }
    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); setIntent(intent); intent.dataString?.let { showJoin(it) } }
    override fun onSaveInstanceState(out: Bundle) { super.onSaveInstanceState(out); out.putString("base", current?.optString("base")) }
    override fun onStart() { super.onStart(); started = true; connect() }
    override fun onStop() { started = false; socketEpoch++; engine?.stop(); super.onStop() }
    override fun onDestroy() { engine?.stop(); worker.shutdown(); super.onDestroy() }
    @Deprecated("Native back navigation")
    override fun onBackPressed() { if (screen == "chat" || (screen == "join" && current != null)) showThreads() else super.onBackPressed() }

    private fun dp(n: Int) = (n * resources.displayMetrics.density).toInt()
    private fun label(text: String, size: Float = 16f) = TextView(this).apply { this.text = text; textSize = size; setTextColor(Color.rgb(35, 31, 48)); setPadding(dp(8), dp(6), dp(8), dp(6)) }
    private fun button(text: String, action: () -> Unit) = Button(this, null, android.R.attr.borderlessButtonStyle).apply {
        this.text = text; textSize = 15f; isAllCaps = false; setTextColor(purple)
        minWidth = 0; minimumWidth = 0; minHeight = dp(44); minimumHeight = dp(44)
        setPadding(dp(12), dp(6), dp(12), dp(6))
        background = android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x207053DB),
            GradientDrawable().apply { setColor(0x0A7053DB); cornerRadius = dp(12).toFloat() }, null)
        setOnClickListener { action() }
    }
    private fun column() = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    private fun shell(title: String, back: Boolean = false) {
        root = column().apply { setPadding(dp(12), dp(8), dp(12), dp(8)); setBackgroundColor(Color.rgb(250, 249, 253)) }
        root.setOnApplyWindowInsetsListener { view, insets -> view.setPadding(dp(12), insets.systemWindowInsetTop + dp(8), dp(12), insets.systemWindowInsetBottom + dp(8)); insets }
        val bar = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
        if (back) bar.addView(button("‹") { showThreads() })
        bar.addView(label(title, 24f).apply { setTypeface(null, Typeface.BOLD) }, LinearLayout.LayoutParams(0, -2, 1f))
        bar.addView(button("⋯") { menu() })
        root.addView(bar)
        status = label(if (screen == "join") "" else "End-to-end encrypted", 12f).apply { setTextColor(purple) }; root.addView(status)
        setContentView(root)
    }
    private fun error(message: String) { status?.text = message; Toast.makeText(this, message, Toast.LENGTH_LONG).show() }
    private fun <T> background(task: () -> T, done: (T) -> Unit) {
        val generation = epoch
        val screenGeneration = threadEpoch
        worker.execute {
            try { val result = task(); runOnUiThread { if (!isDestroyed && generation == epoch) done(result) } }
            catch (e: Exception) { runOnUiThread { if (!isDestroyed && generation == epoch && screenGeneration == threadEpoch) { sending = false; composer?.isEnabled = true; error(e.message ?: "Please try again") } } }
        }
    }
    private fun activate(session: JSONObject) {
        epoch++; socketEpoch++; threadsBusy = false; engine?.stop(); current = session; thread = ""; messages.clear()
        try { engine = Core.newEngine(session.toString()); showThreads(); if (started) connect() }
        catch (_: Exception) { current = null; engine = null; showJoin(); error("Could not open saved identity") }
    }
    private fun connect() {
        val active = engine ?: return
        val generation = ++socketEpoch
        active.start(object : Listener {
            override fun onEvent(event: String?) {
                if (event == null || worker.isShutdown) return
                worker.execute {
                    val frame = try { JSONObject(active.openFrame(event)) } catch (_: Exception) { JSONObject().put("type", "refresh") }
                    runOnUiThread {
                        if (generation != socketEpoch || !started || isDestroyed) return@runOnUiThread
                        when (frame.optString("type")) {
                            "ready" -> { status?.text = "Connected · end-to-end encrypted"; if (screen == "threads") refreshThreads() else if (screen == "chat") loadHistory() }
                            "disconnected" -> status?.text = "Reconnecting…"
                            "msg", "edit" -> if (frame.optString("thread_id") == thread && !frame.optBoolean("ephemeral")) {
                                messages[frame.optLong("id")] = frame; renderMessages(true)
                            } else if (screen == "threads") refreshThreads()
                            "delete" -> if (frame.optString("thread_id") == thread) { messages.remove(frame.optLong("id")); renderMessages(false) }
                            "refresh", "threads", "key", "label" -> if (screen == "threads") refreshThreads()
                        }
                    }
                }
            }
        })
    }
    private fun showJoin(link: String = "") {
        screen = "join"
        thread = ""; threadEpoch++; feed = null; composer = null
        shell("Welcome to Eleven")
        root.addView(label("Private conversations, on Android.", 20f))
        root.addView(label("Paste an invite or an add-device link from Eleven. To use your existing identity, create an add-device link on your signed-in device."))
        val name = EditText(this).apply { hint = "Your display name"; setSingleLine(); setText(current?.optString("name") ?: "") }
        val invite = EditText(this).apply { hint = "Complete invite link"; setText(link); inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD; setSingleLine() }
        root.addView(name); root.addView(invite)
        val join = button("Join space") {
            status?.text = "Joining…"
            val input = invite.text.toString(); val display = name.text.toString()
            background({ Core.join(input, display) }) { raw ->
                val session = JSONObject(raw)
                val next = JSONArray()
                for (i in 0 until sessions.length()) if (sessions.getJSONObject(i).optString("base") != session.optString("base")) next.put(sessions.getJSONObject(i))
                next.put(session)
                try { store.save(next); sessions = next; activate(session) }
                catch (_: Exception) { error("Joined, but could not save this identity. Keep this app open and try again."); activate(session) }
            }
        }
        root.addView(join)
        if (current != null) root.addView(button("Back to chats") { showThreads() })
    }
    private var threadsBusy = false
    private var threadList: LinearLayout? = null
    private fun showThreads() {
        screen = "threads"
        thread = ""; threadEpoch++; reply = null; messages.clear(); feed = null; composer = null
        shell("Eleven")
        root.addView(label(current?.optString("base")?.removePrefix("https://") ?: "", 13f))
        val actions = LinearLayout(this)
        actions.addView(button("New chat") { newChat() }, LinearLayout.LayoutParams(0, -2, 1f))
        actions.addView(button("Refresh") { refreshThreads() }, LinearLayout.LayoutParams(0, -2, 1f))
        root.addView(actions)
        val list = column(); threadList = list
        root.addView(ScrollView(this).apply { addView(list) }, LinearLayout.LayoutParams(-1, 0, 1f))
        refreshThreads()
    }
    private fun refreshThreads() {
        val active = engine ?: return
        if (threadsBusy) return
        threadsBusy = true
        // Reset in both success and failure: the generic helper is intentionally
        // not used here because this guard must never survive an error/epoch.
        val generation = epoch
        worker.execute {
            val result = runCatching { JSONArray(active.threads()) }
            runOnUiThread {
                threadsBusy = false
                if (generation != epoch || screen != "threads" || isDestroyed) return@runOnUiThread
                result.onFailure { error(it.message ?: "Could not load chats") }.onSuccess { rows ->
                    val list = threadList ?: return@onSuccess; list.removeAllViews()
                    if (rows.length() == 0) list.addView(label("No chats yet. A member may need to share keys with you. Keep your other device online and refresh."))
                    val sorted = (0 until rows.length()).map { rows.getJSONObject(it) }.sortedByDescending { it.optLong("last_at") }
                    for (row in sorted) list.addView(button(row.optString("title") + if (row.optBoolean("locked")) " · waiting for key" else "") {
                        if (row.optBoolean("locked")) error("Keep a signed-in device online to share this chat’s key") else openThread(row.getString("id"), row.getString("title"))
                    })
                }
            }
        }
    }
    private fun openThread(id: String, title: String) {
        screen = "chat"; sending = false
        thread = id; threadTitle = title; threadEpoch++; messages.clear(); reply = null
        shell(title, true)
        root.addView(button("Load older messages") { loadHistory(messages.keys.firstOrNull() ?: 0) })
        feed = column(); scroll = ScrollView(this).apply { isFillViewport = true; addView(feed) }
        root.addView(scroll, LinearLayout.LayoutParams(-1, 0, 1f))
        composer = EditText(this).apply { hint = "Message"; maxLines = 5; minLines = 1; contentDescription = "Message" }
        val bar = LinearLayout(this).apply { gravity = Gravity.BOTTOM }
        bar.addView(button("+") {
            pickedThread = thread; pickedEpoch = epoch
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply { type = "*/*"; addCategory(Intent.CATEGORY_OPENABLE) }, 41)
        })
        bar.addView(composer, LinearLayout.LayoutParams(0, -2, 1f))
        bar.addView(button("Send") { send() }); root.addView(bar)
        loadHistory()
    }
    private fun loadHistory(before: Long = 0) {
        val active = engine ?: return; val id = thread; val generation = threadEpoch
        val knownAtStart = messages.keys.toSet()
        if (id.isEmpty()) return
        background({ JSONArray(active.history(id, before)) }) { rows ->
            if (generation != threadEpoch || id != thread) return@background
            if (before == 0L && rows.length() > 0) {
                val lower = (0 until rows.length()).minOf { rows.getJSONObject(it).getLong("id") }
                messages.keys.filter { it >= lower && it in knownAtStart }.toList().forEach { messages.remove(it) }
            }
            if (before == 0L && rows.length() == 0) knownAtStart.forEach { messages.remove(it) }
            for (i in 0 until rows.length()) { val row = rows.getJSONObject(i); if (row.optLong("tombstone_of") > 0) messages.remove(row.optLong("tombstone_of")); messages[row.getLong("id")] = row }
            renderMessages(before == 0L)
        }
    }
    private fun send() {
        val active = engine ?: return; val input = composer ?: return
        val text = input.text.toString(); if (text.isBlank() || sending) return
        val id = thread; val generation = threadEpoch
        val payload = JSONObject().put("text", text).put("ts", System.currentTimeMillis())
        reply?.let { row -> val p = row.optJSONObject("payload") ?: JSONObject(); payload.put("replyTo", JSONObject().put("id", row.getLong("id")).put("name", p.optString("name")).put("snippet", p.optString("text"))) }
        sending = true; input.isEnabled = false
        background({ active.sendPayload(id, payload.toString()) }) {
            if (generation != threadEpoch) return@background
            sending = false
            input.isEnabled = true; input.setText(""); input.hint = "Message"; reply = null; loadHistory()
        }
    }
    private fun renderMessages(toBottom: Boolean) {
        val list = feed ?: return
        val nearBottom = scroll?.let { it.getChildAt(0).height - (it.scrollY + it.height) < dp(140) } ?: true
        list.removeAllViews()
        val reactions = mutableMapOf<Long, MutableMap<String, JSONObject>>()
        for ((_, row) in messages) {
            val p = row.optJSONObject("payload") ?: continue
            if (p.optString("type") == "reaction") {
                val target = p.optLong("targetSid")
                reactions.getOrPut(target) { mutableMapOf() }[p.optString("emoji") + "/" + p.optString("uid", p.optString("name"))] = p
            }
        }
        for ((id, row) in messages) {
            if (row.optLong("tombstone_of") > 0) continue
            val p = row.optJSONObject("payload")
            if (p?.optString("type") == "reaction") continue
            val mine = if (!p?.optString("uid").isNullOrEmpty()) p!!.optString("uid") == engine?.userID() else p?.optString("name") == current?.optString("name")
            val bubble = column().apply {
                setPadding(dp(10), dp(6), dp(10), dp(8))
                background = GradientDrawable().apply { setColor(if (mine) Color.rgb(235, 228, 255) else Color.WHITE); cornerRadius = dp(16).toFloat() }
            }
            val rowLayout = LinearLayout(this).apply { gravity = if (mine) Gravity.RIGHT else Gravity.LEFT; setPadding(0, dp(4), 0, dp(4)) }
            rowLayout.addView(bubble, LinearLayout.LayoutParams((resources.displayMetrics.widthPixels * .82).toInt(), -2))
            if (p == null) bubble.addView(label("Unable to decrypt this message", 14f)) else {
                bubble.addView(label(p.optString("name"), 12f).apply { setTextColor(purple); setTypeface(null, Typeface.BOLD) })
                p.optJSONObject("replyTo")?.let { bubble.addView(label("↪ ${it.optString("name")}: ${it.optString("snippet")}", 12f)) }
                val kind = p.optString("type")
                val text = p.optString("text").ifEmpty { if (kind.isNotEmpty()) "App activity · $kind" else "" }
                if (text.isNotEmpty()) bubble.addView(label(text).apply { setTextIsSelectable(true); setOnLongClickListener { messageMenu(row, mine); true } })
                p.optJSONArray("attachments")?.let { attachments -> for (i in 0 until attachments.length()) {
                    val a = attachments.getJSONObject(i)
                    bubble.addView(button("📎 ${a.optString("name", "Attachment")}") { attachment(a) })
                } }
                val emojis = reactions[id]?.values?.filter { it.optBoolean("on", true) }?.groupingBy { it.optString("emoji") }?.eachCount()
                if (!emojis.isNullOrEmpty()) bubble.addView(label(emojis.entries.joinToString("  ") { "${it.key} ${it.value}" }, 14f))
                val at = row.optLong("created_at") * 1000L
                if (at > 0) bubble.addView(label(android.text.format.DateFormat.getTimeFormat(this).format(java.util.Date(at)) + if (row.optLong("edited_at") > 0) " · Edited" else "", 11f).apply { setTextColor(Color.GRAY) })
                bubble.setOnLongClickListener { messageMenu(row, mine); true }
            }
            list.addView(rowLayout)
        }
        if (messages.isEmpty()) list.addView(label("No messages yet. Say hello."))
        if (toBottom && nearBottom) scroll?.post { scroll?.fullScroll(View.FOCUS_DOWN) }
    }
    private fun messageMenu(row: JSONObject, mine: Boolean) {
        val actions = if (mine) arrayOf("Reply", "React", "Copy text", "Edit", "Delete") else arrayOf("Reply", "React", "Copy text")
        AlertDialog.Builder(this).setItems(actions) { _, which -> when (actions[which]) {
            "Reply" -> { reply = row; composer?.hint = "Reply to ${row.optJSONObject("payload")?.optString("name")}"; composer?.requestFocus() }
            "Copy text" -> (getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager)
                .setPrimaryClip(android.content.ClipData.newPlainText("Message", row.optJSONObject("payload")?.optString("text") ?: ""))
            "React" -> AlertDialog.Builder(this).setItems(arrayOf("👍", "❤️", "😂", "🎉", "👀")) { _, index ->
                val active = engine ?: return@setItems; val id = thread
                val emoji = arrayOf("👍", "❤️", "😂", "🎉", "👀")[index]
                val previous = messages.values.mapNotNull { it.optJSONObject("payload") }.lastOrNull {
                    it.optString("type") == "reaction" && it.optLong("targetSid") == row.getLong("id") && it.optString("emoji") == emoji && it.optString("uid") == active.userID()
                }
                val p = JSONObject().put("type", "reaction").put("targetSid", row.getLong("id")).put("targetUid", row.optJSONObject("payload")?.optString("uid")).put("targetText", row.optJSONObject("payload")?.optString("text")).put("emoji", arrayOf("👍", "❤️", "😂", "🎉", "👀")[index]).put("on", !(previous?.optBoolean("on") ?: false)).put("ts", System.currentTimeMillis())
                background({ active.sendPayload(id, p.toString()) }) { loadHistory() }
            }.show()
            "Edit" -> {
                val original = row.optJSONObject("payload") ?: return@setItems
                val text = EditText(this).apply { setText(original.optString("text")) }
                AlertDialog.Builder(this).setTitle("Edit message").setView(text).setNegativeButton("Cancel", null).setPositiveButton("Save") { _, _ ->
                    val active = engine ?: return@setPositiveButton; val id = thread
                    val p = JSONObject(original.toString()).put("text", text.text.toString())
                    background({ active.edit(id, row.getLong("id"), p.toString()) }) { status?.text = "Edit requested" }
                }.show()
            }
            "Delete" -> AlertDialog.Builder(this).setMessage("Delete this message?").setNegativeButton("Cancel", null).setPositiveButton("Delete") { _, _ ->
                val active = engine ?: return@setPositiveButton; val id = thread
                background({ active.delete(id, row.getLong("id")) }) { status?.text = "Deletion requested" }
            }.show()
        } }.show()
    }
    private fun newChat() {
        val active = engine ?: return
        fun create(kind: String, title: String, ids: JSONArray) {
            background({ active.createChat(kind, title, ids.toString()) }) { refreshThreads() }
        }
        AlertDialog.Builder(this).setTitle("New chat").setItems(arrayOf("Direct message", "Group", "Notes")) { _, kind ->
            if (kind == 2) { create("self", "", JSONArray()); return@setItems }
            background({ JSONArray(active.people()) }) { people ->
                val labels = (0 until people.length()).map { people.getJSONObject(it).getString("name") }.toTypedArray()
                if (labels.isEmpty()) { error("No other members with encryption keys yet"); return@background }
                if (kind == 0) {
                    AlertDialog.Builder(this).setTitle("Choose a person").setItems(labels) { _, i ->
                        create("dm", "", JSONArray().put(people.getJSONObject(i).getString("id")))
                    }.show()
                } else {
                    val selected = BooleanArray(labels.size)
                    AlertDialog.Builder(this).setTitle("Group members").setMultiChoiceItems(labels, selected) { _, i, checked -> selected[i] = checked }
                        .setNegativeButton("Cancel", null).setPositiveButton("Next") { _, _ ->
                            val ids = JSONArray(); for (i in selected.indices) if (selected[i]) ids.put(people.getJSONObject(i).getString("id"))
                            val name = EditText(this).apply { hint = "Group name"; setSingleLine() }
                            AlertDialog.Builder(this).setTitle("Name your group").setView(name).setNegativeButton("Cancel", null)
                                .setPositiveButton("Create") { _, _ -> create("group", name.text.toString(), ids) }.show()
                        }.show()
                }
            }
        }.show()
    }

    private fun attachment(a: JSONObject) {
        val active = engine ?: return; val id = thread
        val options = if (a.optString("type").startsWith("image/")) arrayOf("View image", "Save a copy") else arrayOf("Save a copy")
        AlertDialog.Builder(this).setTitle(a.optString("name", "Attachment")).setItems(options) { _, which ->
            if (options[which] == "View image") {
                background({
                    val bytes = active.download(id, a.getString("id"))
                    val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
                    val sample = (maxOf(bounds.outWidth, bounds.outHeight) / 2048).coerceAtLeast(1)
                    android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, android.graphics.BitmapFactory.Options().apply { inSampleSize = sample })
                        ?: throw IllegalArgumentException("Could not display image")
                }) { bitmap ->
                    val image = ImageView(this).apply { setImageBitmap(bitmap); adjustViewBounds = true }
                    AlertDialog.Builder(this).setView(image).setPositiveButton("Close", null).show()
                }
            } else {
                exporting = id to a.getString("id"); pickedEpoch = epoch
                startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    type = a.optString("type", "application/octet-stream"); addCategory(Intent.CATEGORY_OPENABLE)
                    putExtra(Intent.EXTRA_TITLE, a.optString("name", "attachment"))
                }, 42)
            }
        }.show()
    }
    @Deprecated("Platform document picker result")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (resultCode != RESULT_OK || pickedEpoch != epoch) return
        val uri = data?.data ?: return; val active = engine ?: return
        if (requestCode == 42) {
            val export = exporting ?: return; exporting = null
            background({
                val bytes = active.download(export.first, export.second)
                contentResolver.openOutputStream(uri)?.use { it.write(bytes) } ?: throw IllegalStateException("Could not save file")
            }) { status?.text = "Attachment saved" }
        } else if (requestCode == 41) {
            val destination = pickedThread
            status?.text = "Encrypting and uploading…"
            background({
                var name = "attachment"
                contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                    if (cursor.moveToFirst()) name = cursor.getString(0)
                }
                var mime = contentResolver.getType(uri) ?: "application/octet-stream"
                var bytes = contentResolver.openInputStream(uri)?.use { input ->
                    val out = java.io.ByteArrayOutputStream(); val buffer = ByteArray(8192)
                    while (true) { val n = input.read(buffer); if (n < 0) break; if (out.size() + n > 20 * 1024 * 1024) throw IllegalArgumentException("Choose an attachment under 20 MB"); out.write(buffer, 0, n) }
                    out.toByteArray()
                } ?: throw IllegalArgumentException("Could not read attachment")
                // Ordinary photos are resized/re-encoded before encryption, removing
                // EXIF/location metadata. GIFs stay files to preserve animation.
                var width = 0; var height = 0
                if (mime.startsWith("image/") && mime != "image/gif") {
                    val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
                    var bitmap = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size,
                        android.graphics.BitmapFactory.Options().apply { inSampleSize = (maxOf(bounds.outWidth, bounds.outHeight) / 2048).coerceAtLeast(1) })
                        ?: throw IllegalArgumentException("Could not read photo")
                    val orientation = runCatching { androidx.exifinterface.media.ExifInterface(java.io.ByteArrayInputStream(bytes))
                        .getAttributeInt(androidx.exifinterface.media.ExifInterface.TAG_ORIENTATION, 1) }.getOrDefault(1)
                    val matrix = android.graphics.Matrix()
                    when (orientation) {
                        2 -> matrix.setScale(-1f, 1f)
                        3 -> matrix.setRotate(180f)
                        4 -> matrix.setScale(1f, -1f)
                        5 -> { matrix.setRotate(90f); matrix.postScale(-1f, 1f) }
                        6 -> matrix.setRotate(90f)
                        7 -> { matrix.setRotate(-90f); matrix.postScale(-1f, 1f) }
                        8 -> matrix.setRotate(-90f)
                    }
                    if (!matrix.isIdentity) {
                        val upright = android.graphics.Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
                        if (upright !== bitmap) bitmap.recycle()
                        bitmap = upright
                    }
                    width = bitmap.width; height = bitmap.height
                    bytes = java.io.ByteArrayOutputStream().also { bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, 85, it) }.toByteArray()
                    bitmap.recycle(); name = name.substringBeforeLast('.', name) + ".jpg"; mime = "image/jpeg"
                }
                val descriptor = JSONObject(active.upload(destination, name, mime, bytes))
                if (width > 0) descriptor.put("w", width).put("h", height)
                active.sendPayload(destination, JSONObject().put("text", "").put("ts", System.currentTimeMillis()).put("attachments", JSONArray().put(descriptor)).toString())
            }) { status?.text = "Attachment sent"; if (thread == destination) loadHistory() }
        }
    }

    private fun menu() {
        val options = mutableListOf("Add a space", "Switch space", "Remove this space")
        AlertDialog.Builder(this).setItems(options.toTypedArray()) { _, which -> when (which) {
            0 -> showJoin()
            1 -> AlertDialog.Builder(this).setItems((0 until sessions.length()).map { sessions.getJSONObject(it).optString("base").removePrefix("https://") }.toTypedArray()) { _, i -> activate(sessions.getJSONObject(i)) }.show()
            2 -> AlertDialog.Builder(this).setMessage("Remove this space from this device? You will need a new add-device link to return.").setNegativeButton("Cancel", null).setPositiveButton("Remove") { _, _ ->
                val next = JSONArray(); for (i in 0 until sessions.length()) if (sessions.getJSONObject(i).optString("base") != current?.optString("base")) next.put(sessions.getJSONObject(i))
                try { store.save(next) } catch (_: Exception) { error("Could not remove saved identity"); return@setPositiveButton }
                sessions = next; epoch++; engine?.stop(); engine = null; current = null
                if (next.length() > 0) activate(next.getJSONObject(0)) else showJoin()
            }.show()
        } }.show()
    }
}
