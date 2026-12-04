package app.wardpulse.watchsync

import android.content.Context
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference

/** Orders foreground storage commits against Activity pause and detach. */
object ForegroundActivityTicket {
    private val active = AtomicReference<String?>()

    fun begin(): String? {
        val ticket = UUID.randomUUID().toString()
        return if (active.compareAndSet(null, ticket)) ticket else null
    }

    fun isCurrent(ticket: String): Boolean = active.get() == ticket

    fun end(ticket: String) {
        val current = active.get()
        if (current == ticket) active.compareAndSet(current, null)
    }

    fun admitSelection(
        context: Context,
        connection: String,
        generation: Long,
        expected: Map<String, String>,
        ticket: String,
        initiate: Runnable,
    ): Boolean = ConnectionCacheChannel.engine(context.applicationContext).admitForegroundSelection(
        connection, generation, expected, { isCurrent(ticket) }, initiate,
    )

    // The atomic read admits the effect. Retirement never waits for admitted I/O.
    internal fun <T> commit(ticket: String?, write: () -> T): T? =
        if (ticket == null || isCurrent(ticket)) write() else null
}
