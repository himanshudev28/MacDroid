package com.droiddock.app

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull

/** The request never left this phone (no link, or the socket refused it). */
class NotSentException : Exception("Not connected to Mac")

/**
 * Register a pending reply under [reqId], run [send], and wait for the reply.
 *
 * Returns the reply, or null when none arrived within [timeoutMs]. Throws
 * [NotSentException] when [send] reports the request did not go out. In every case,
 * cancellation included, the entry is removed from [pending] again, so an abandoned
 * request can neither wait forever nor pile up in the map.
 */
internal suspend fun <T> awaitReply(
    pending: MutableMap<String, CompletableDeferred<T>>,
    reqId: String,
    timeoutMs: Long,
    send: () -> Boolean,
): T? {
    val deferred = CompletableDeferred<T>()
    pending[reqId] = deferred
    try {
        if (!send()) throw NotSentException()
        return withTimeoutOrNull(timeoutMs) { deferred.await() }
    } finally {
        pending.remove(reqId)
    }
}
