package com.droiddock.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Build
import android.os.SystemClock
import org.json.JSONObject

/**
 * The rule for a status push: send when something the Mac shows has changed, and never more
 * often than every [minGapMs]. There is no timer behind it. A change that arrives inside the gap
 * is not lost: the comparison is against what was last *sent*, so the next event after the gap
 * (the battery broadcast alone comes round often enough) carries it.
 *
 * Plain logic, no clock of its own: the caller passes the time in.
 */
internal class PushGate<K>(private val minGapMs: Long) {
    private var has = false
    private var lastKey: K? = null
    private var lastAt = 0L

    /** True while the last push is younger than the gap, so nothing is worth even reading. */
    fun cooling(nowMs: Long): Boolean = has && nowMs - lastAt < minGapMs

    fun shouldPush(key: K, nowMs: Long, force: Boolean = false): Boolean = when {
        force || !has -> true
        nowMs - lastAt < minGapMs -> false
        else -> key != lastKey
    }

    fun sent(key: K, nowMs: Long) {
        has = true
        lastKey = key
        lastAt = nowMs
    }

    /** The push recorded with [sent] never left: forget it, so the next event tries again. */
    fun failed(key: K) {
        if (has && lastKey == key) reset()
    }

    fun reset() {
        has = false
        lastKey = null
        lastAt = 0L
    }
}

/**
 * Pushes device, battery and phone-status info to the Mac (`device-info`, caps:"info"), so it can
 * render a device card when no ADB connection exists. The status fields come from [PhoneStatus].
 *
 * Once on link-up, then only when a shown value changes and at most every 30 s ([PushGate]).
 * The battery receiver and the status listeners are registered while a Mac is linked and removed
 * when the last link drops.
 */
object DeviceInfo {
    const val MIN_GAP_MS = 30_000L

    /** Everything whose change is worth a push. Storage is deliberately not in here. */
    internal data class Key(val battery: Int?, val charging: Boolean, val status: PhoneStatus.Reading)

    private val lock = Any()
    private val gate = PushGate<Key>(MIN_GAP_MS)
    private var receiver: BroadcastReceiver? = null
    @Volatile private var battery: Int? = null
    @Volatile private var charging = false

    /** Battery from an ACTION_BATTERY_CHANGED intent: no system call needed. */
    private fun noteBattery(i: Intent?) {
        i ?: return
        val raw = i.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = i.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
        if (raw >= 0 && scale > 0) battery = (raw * 100 / scale).takeIf { it in 0..100 }
        charging = i.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0
    }

    /** A fresh battery reading, for the link-up push. */
    private fun readBattery(ctx: Context) {
        noteBattery(runCatching { ctx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) }.getOrNull())
        val level = runCatching {
            (ctx.getSystemService(Context.BATTERY_SERVICE) as BatteryManager)
                .getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        }.getOrDefault(-1)
        if (level in 0..100) battery = level
    }

    private fun key() = Key(battery, charging, PhoneStatus.reading())

    internal fun message(key: Key): JSONObject {
        val out = JSONObject()
            .put("type", "device-info")
            .put("model", "${Build.MANUFACTURER} ${Build.MODEL}".trim())
            .put("android", Build.VERSION.RELEASE)
            .put("sdk", Build.VERSION.SDK_INT)
            .put("battery", key.battery)
            .put("charging", key.charging)
        PhoneStatus.addTo(out, key.status)
        return out
    }

    /** Push now, whatever was sent before; called on link-up. */
    fun push(ctx: Context) {
        val app = ctx.applicationContext
        // Normally already done by [onLinkUp]; harmless to repeat, and it guarantees the status
        // values are seeded before the first reading.
        onLinkUp(app)
        readBattery(app)
        send(key(), SystemClock.elapsedRealtime(), force = true)
    }

    /**
     * Something may have changed (battery broadcast, signal, network, ringer). Sends only if the
     * gate agrees; costs one time comparison while the last push is under 30 s old.
     */
    internal fun maybePush(app: Context) {
        // ACTION_BATTERY_CHANGED is one of the highest-frequency broadcasts on Android, and
        // signal strength is not far behind: build nothing for a message that cannot go out.
        if (!ConnectionManager.connected.value) return
        val now = SystemClock.elapsedRealtime()
        synchronized(lock) { if (gate.cooling(now)) return }
        send(key(), now, force = false)
    }

    private fun send(key: Key, now: Long, force: Boolean) {
        synchronized(lock) {
            if (!gate.shouldPush(key, now, force)) return
            // Claimed before sending, so two events racing here produce one message.
            gate.sent(key, now)
        }
        // Outside the lock: the send path must never be entered while holding it.
        val ok = runCatching { ConnectionManager.send(message(key)) }.getOrDefault(false)
        if (!ok) synchronized(lock) { gate.failed(key) }
    }

    /** First link is up: start watching. Idempotent. */
    fun onLinkUp(ctx: Context) {
        val app = ctx.applicationContext
        PhoneStatus.start(app)
        synchronized(lock) {
            if (receiver != null) return
            val r = object : BroadcastReceiver() {
                override fun onReceive(c: Context?, i: Intent?) {
                    noteBattery(i)
                    maybePush(app)
                }
            }
            runCatching { app.registerReceiver(r, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) }
                .onSuccess { receiver = r }
        }
    }

    /** Last link is gone: stop every listener, and forget what the previous Mac was told. */
    fun onLinkDown(ctx: Context) {
        val app = ctx.applicationContext
        PhoneStatus.stop()
        synchronized(lock) {
            receiver?.let { r -> runCatching { app.unregisterReceiver(r) } }
            receiver = null
            gate.reset()
        }
    }
}
