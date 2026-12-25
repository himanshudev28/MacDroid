package com.droiddock.app

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.telephony.SignalStrength
import android.telephony.SubscriptionManager
import android.telephony.TelephonyCallback
import android.telephony.TelephonyDisplayInfo
import android.telephony.TelephonyManager
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import org.json.JSONObject

/**
 * The phone-status fields on `device-info`: `signal` (0-4 bars), `net`
 * (wifi|5g|4g|3g|2g|none), `ringer` (normal|vibrate|silent), and `storageFree` /
 * `storageTotal` in bytes. Every field is optional; the Mac shows only what is there.
 *
 * Built to cost nothing when idle:
 *  - The listeners exist only while a Mac is linked ([start] on link-up, [stop] on link-down).
 *  - Nothing polls and nothing runs on a timer. A listener stores the new value and calls
 *    [DeviceInfo.maybePush], which sends only when a value the Mac shows has changed and the
 *    last push is at least 30 s old.
 *  - Storage is read only when a push is going out anyway; it never causes one.
 *
 * Mobile signal comes from the SIM that carries mobile data (dual-SIM phones), and no carrier
 * name or raw signal power is ever sent. The mobile generation needs the Phone permission;
 * without it `net` is left out while on mobile data.
 */
object PhoneStatus {
    /** The values whose change is worth telling the Mac about. Null = unknown, and left out. */
    data class Reading(val signal: Int?, val net: String?, val ringer: String?)

    private const val DATA_SUB_CHANGED = "android.intent.action.ACTION_DEFAULT_DATA_SUBSCRIPTION_CHANGED"

    // TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_*, as plain numbers so the pure mapper below
    // does not depend on an API 30 class.
    private const val OVERRIDE_NR_NSA = 3
    private const val OVERRIDE_NR_NSA_MMWAVE = 4
    private const val OVERRIDE_NR_ADVANCED = 5

    private val main by lazy { Handler(Looper.getMainLooper()) }

    /** Non-null exactly while the listeners are registered. */
    @Volatile private var app: Context? = null
    @Volatile private var tm: TelephonyManager? = null
    @Volatile private var level: Int? = null
    @Volatile private var networkType = TelephonyManager.NETWORK_TYPE_UNKNOWN
    @Volatile private var overrideType = 0
    @Volatile private var ringerMode: Int? = null
    private var ringerReceiver: BroadcastReceiver? = null
    private var subReceiver: BroadcastReceiver? = null
    private var unregisterTelephony: (() -> Unit)? = null
    private var subId = SubscriptionManager.INVALID_SUBSCRIPTION_ID
    private var generation = 0

    // ── Pure parts (unit-tested) ────────────────────────────────────────────

    /** Bars 0-4, or null when there is no usable SIM or no reading. Never a dBm value. */
    internal fun quantiseSignal(level: Int?, simReady: Boolean): Int? =
        if (!simReady || level == null || level < 0) null else level.coerceAtMost(4)

    /**
     * The mobile generation for a data network type. [overrideType] is what the status bar shows
     * instead: non-standalone 5G reports LTE underneath, so the override decides it.
     */
    @Suppress("DEPRECATION") // NETWORK_TYPE_IDEN: long gone, still a value an old modem can report
    internal fun generationOf(networkType: Int, overrideType: Int): String? {
        if (overrideType == OVERRIDE_NR_NSA || overrideType == OVERRIDE_NR_NSA_MMWAVE ||
            overrideType == OVERRIDE_NR_ADVANCED
        ) return "5g"
        return when (networkType) {
            TelephonyManager.NETWORK_TYPE_NR -> "5g"
            TelephonyManager.NETWORK_TYPE_LTE, 19 /* LTE_CA, hidden */ -> "4g"
            TelephonyManager.NETWORK_TYPE_UMTS, TelephonyManager.NETWORK_TYPE_EVDO_0,
            TelephonyManager.NETWORK_TYPE_EVDO_A, TelephonyManager.NETWORK_TYPE_HSDPA,
            TelephonyManager.NETWORK_TYPE_HSUPA, TelephonyManager.NETWORK_TYPE_HSPA,
            TelephonyManager.NETWORK_TYPE_EVDO_B, TelephonyManager.NETWORK_TYPE_EHRPD,
            TelephonyManager.NETWORK_TYPE_HSPAP, TelephonyManager.NETWORK_TYPE_TD_SCDMA -> "3g"
            TelephonyManager.NETWORK_TYPE_GPRS, TelephonyManager.NETWORK_TYPE_EDGE,
            TelephonyManager.NETWORK_TYPE_CDMA, TelephonyManager.NETWORK_TYPE_1xRTT,
            TelephonyManager.NETWORK_TYPE_IDEN, TelephonyManager.NETWORK_TYPE_GSM -> "2g"
            else -> null
        }
    }

    /**
     * What the phone is online over. Null (field left out) when it is something this list has no
     * word for, such as Ethernet, or mobile data whose generation could not be read.
     */
    internal fun netOf(online: Boolean, wifi: Boolean, cellular: Boolean, generation: String?): String? = when {
        !online -> "none"
        wifi -> "wifi"
        cellular -> generation
        else -> null
    }

    internal fun ringerOf(mode: Int?): String? = when (mode) {
        AudioManager.RINGER_MODE_NORMAL -> "normal"
        AudioManager.RINGER_MODE_VIBRATE -> "vibrate"
        AudioManager.RINGER_MODE_SILENT -> "silent"
        else -> null
    }

    // ── Reading ─────────────────────────────────────────────────────────────

    /** The current values, from what the listeners last stored. No system calls beyond the SIM state. */
    fun reading(): Reading {
        val t = tm
        val simReady = t != null && runCatching { t.simState == TelephonyManager.SIM_STATE_READY }.getOrDefault(false)
        return Reading(
            signal = quantiseSignal(level, simReady),
            net = netOf(
                NetworkWatch.online.value, NetworkWatch.wifi, NetworkWatch.cellular,
                generationOf(networkType, overrideType),
            ),
            ringer = ringerOf(ringerMode),
        )
    }

    /** Adds the status fields to a `device-info` that is about to be sent. */
    fun addTo(out: JSONObject, reading: Reading) {
        reading.signal?.let { out.put("signal", it) }
        reading.net?.let { out.put("net", it) }
        reading.ringer?.let { out.put("ringer", it) }
        // Internal storage, where apps, photos and downloads live. Read here and only here.
        runCatching {
            val fs = StatFs(Environment.getDataDirectory().path)
            val total = fs.totalBytes
            if (total > 0) out.put("storageFree", fs.availableBytes.coerceIn(0, total)).put("storageTotal", total)
        }
    }

    // ── Listeners: only while a Mac is linked ───────────────────────────────

    /** Idempotent. Seeds every value right away, so the link-up push already carries them. */
    @Synchronized
    fun start(ctx: Context) {
        if (app != null) return
        val a = ctx.applicationContext
        app = a
        ringerMode = runCatching { (a.getSystemService(Context.AUDIO_SERVICE) as AudioManager).ringerMode }.getOrNull()
        val ringer = object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                val mode = i.getIntExtra(AudioManager.EXTRA_RINGER_MODE, -1)
                if (mode < 0 || mode == ringerMode) return
                ringerMode = mode
                changed()
            }
        }
        // Sent by the system itself, which a not-exported receiver still hears; no app can fake it.
        runCatching {
            ContextCompat.registerReceiver(
                a, ringer, IntentFilter(AudioManager.RINGER_MODE_CHANGED_ACTION), ContextCompat.RECEIVER_NOT_EXPORTED
            )
            ringerReceiver = ringer
        }
        val sub = object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) = onDataSimMaybeChanged()
        }
        // The telephony process sends this one, so the receiver has to be exported. It carries
        // no data we use: the handler re-reads the real default SIM and does nothing if it is
        // the same, so a forged broadcast changes nothing.
        runCatching {
            ContextCompat.registerReceiver(a, sub, IntentFilter(DATA_SUB_CHANGED), ContextCompat.RECEIVER_EXPORTED)
            subReceiver = sub
        }
        listenTelephony(a)
    }

    @Synchronized
    fun stop() {
        val a = app ?: return
        app = null
        generation++
        ringerReceiver?.let { r -> runCatching { a.unregisterReceiver(r) } }
        ringerReceiver = null
        subReceiver?.let { r -> runCatching { a.unregisterReceiver(r) } }
        subReceiver = null
        stopTelephony()
    }

    /** A value the Mac shows may have changed: let [DeviceInfo] decide whether to send. */
    internal fun changed() {
        val a = app ?: return
        DeviceInfo.maybePush(a)
    }

    private fun defaultDataSub(): Int =
        runCatching { SubscriptionManager.getDefaultDataSubscriptionId() }
            .getOrDefault(SubscriptionManager.INVALID_SUBSCRIPTION_ID)

    private fun onDataSimMaybeChanged() {
        synchronized(this) {
            val a = app ?: return
            if (defaultDataSub() == subId) return
            stopTelephony()
            listenTelephony(a)
        }
        // Outside the lock: a push must never be started while holding it.
        changed()
    }

    private fun stopTelephony() {
        unregisterTelephony?.let { u -> runCatching { u() } }
        unregisterTelephony = null
        tm = null
    }

    /** Caller holds the lock. */
    private fun listenTelephony(a: Context) {
        val base = a.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager ?: return
        subId = defaultDataSub()
        val t = if (subId != SubscriptionManager.INVALID_SUBSCRIPTION_ID) {
            runCatching { base.createForSubscriptionId(subId) }.getOrDefault(base)
        } else base
        tm = t
        val phonePerm = a.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) == PackageManager.PERMISSION_GRANTED
        level = if (Build.VERSION.SDK_INT >= 28) runCatching { t.signalStrength?.level }.getOrNull() else null
        networkType = if (phonePerm) {
            runCatching { t.dataNetworkType }.getOrDefault(TelephonyManager.NETWORK_TYPE_UNKNOWN)
        } else TelephonyManager.NETWORK_TYPE_UNKNOWN
        overrideType = 0
        val gen = ++generation
        if (Build.VERSION.SDK_INT >= 31) {
            unregisterTelephony = Modern.register(t, phonePerm)
        } else {
            // The old listener has to be created on a thread with a looper.
            main.post {
                synchronized(this) {
                    if (generation == gen && app != null) unregisterTelephony = Legacy.register(t, phonePerm)
                }
            }
        }
    }

    private fun onSignal(strength: SignalStrength?) {
        val l = runCatching { strength?.level }.getOrNull()
        if (l == level) return
        level = l
        changed()
    }

    /** [override] below zero means "not reported by this callback": keep what we have. */
    private fun onNetworkType(type: Int, override: Int) {
        val before = generationOf(networkType, overrideType)
        networkType = type
        if (override >= 0) overrideType = override
        if (generationOf(networkType, overrideType) != before) changed()
    }

    @RequiresApi(31)
    private object Modern {
        private class Signal : TelephonyCallback(), TelephonyCallback.SignalStrengthsListener {
            override fun onSignalStrengthsChanged(signalStrength: SignalStrength) = onSignal(signalStrength)
        }

        private class Display : TelephonyCallback(), TelephonyCallback.DisplayInfoListener {
            override fun onDisplayInfoChanged(info: TelephonyDisplayInfo) =
                onNetworkType(info.networkType, info.overrideNetworkType)
        }

        /**
         * Two callbacks, not one: the display-info half needs the Phone permission, and one
         * refused listener would take the signal bars down with it.
         */
        fun register(t: TelephonyManager, phonePerm: Boolean): () -> Unit {
            val direct = java.util.concurrent.Executor { it.run() }
            val registered = ArrayList<TelephonyCallback>(2)
            runCatching { Signal().also { t.registerTelephonyCallback(direct, it); registered.add(it) } }
            if (phonePerm) {
                runCatching { Display().also { t.registerTelephonyCallback(direct, it); registered.add(it) } }
            }
            return { registered.forEach { cb -> runCatching { t.unregisterTelephonyCallback(cb) } } }
        }
    }

    /** Android 8-11. */
    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    private object Legacy {
        private open class Listener : android.telephony.PhoneStateListener() {
            override fun onSignalStrengthsChanged(signalStrength: SignalStrength?) = onSignal(signalStrength)
            override fun onDataConnectionStateChanged(state: Int, networkType: Int) = onNetworkType(networkType, -1)
        }

        @RequiresApi(30)
        private class Listener30 : Listener() {
            override fun onDisplayInfoChanged(info: TelephonyDisplayInfo) =
                onNetworkType(info.networkType, info.overrideNetworkType)
        }

        fun register(t: TelephonyManager, phonePerm: Boolean): () -> Unit {
            val basic = android.telephony.PhoneStateListener.LISTEN_SIGNAL_STRENGTHS or android.telephony.PhoneStateListener.LISTEN_DATA_CONNECTION_STATE
            val withDisplay = Build.VERSION.SDK_INT >= 30 && phonePerm
            val listener = if (withDisplay) Listener30() else Listener()
            val full = if (withDisplay) basic or android.telephony.PhoneStateListener.LISTEN_DISPLAY_INFO_CHANGED else basic
            runCatching { t.listen(listener, full) }
                .recoverCatching { t.listen(listener, android.telephony.PhoneStateListener.LISTEN_SIGNAL_STRENGTHS) }
            return { t.listen(listener, android.telephony.PhoneStateListener.LISTEN_NONE) }
        }
    }
}
