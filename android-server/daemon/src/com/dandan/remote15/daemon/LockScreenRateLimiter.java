package com.dandan.remote15.daemon;

import java.util.ArrayDeque;

/**
 * Security rate limiter for lock-screen input injection (YueYao v1.1.0+).
 *
 * When the Android keyguard is showing, YueYao allows the authenticated device owner to
 * swipe up and type their own PIN/passcode remotely (never bypassing lock). To guard against
 * rapid-fire / automated PIN guessing bursts, every discrete lock-screen input attempt
 * (TOUCH_DOWN or KEY_DOWN) is subject to:
 *  1. Minimum inter-event interval (default 220ms between PIN-pad taps / key presses).
 *  2. Sliding-window burst cap (default max 12 events per 10s), followed by a cooldown
 *     (default 5s) before further lock-screen input is accepted.
 *
 * Active gesture continuation (TOUCH_MOVE / TOUCH_UP for an already-admitted swipe-up) is NOT
 * passed through tryAcquire() so swiping up to reveal the PIN pad stays smooth.
 */
public final class LockScreenRateLimiter {
    public static final long DEFAULT_MIN_INTERVAL_MS = 220L;
    public static final int DEFAULT_BURST_MAX_EVENTS = 12;
    public static final long DEFAULT_BURST_WINDOW_MS = 10_000L;
    public static final long DEFAULT_BURST_COOLDOWN_MS = 5_000L;

    public interface Clock {
        long nowMs();
    }

    public static final class Decision {
        public final boolean allowed;
        public final String reason;
        public final long retryAfterMs;

        private Decision(boolean allowed, String reason, long retryAfterMs) {
            this.allowed = allowed;
            this.reason = reason;
            this.retryAfterMs = retryAfterMs;
        }

        public static Decision allow() {
            return new Decision(true, "ok", 0L);
        }

        public static Decision reject(String reason, long retryAfterMs) {
            return new Decision(false, reason, Math.max(1L, retryAfterMs));
        }
    }

    private final long minIntervalMs;
    private final int burstMaxEvents;
    private final long burstWindowMs;
    private final long burstCooldownMs;
    private final Clock clock;

    private final ArrayDeque<Long> recentEventTimes = new ArrayDeque<>();
    private long lastAcceptedMs = Long.MIN_VALUE;
    private long cooldownUntilMs = Long.MIN_VALUE;

    public LockScreenRateLimiter() {
        this(
                DEFAULT_MIN_INTERVAL_MS,
                DEFAULT_BURST_MAX_EVENTS,
                DEFAULT_BURST_WINDOW_MS,
                DEFAULT_BURST_COOLDOWN_MS,
                System::currentTimeMillis
        );
    }

    public LockScreenRateLimiter(
            long minIntervalMs,
            int burstMaxEvents,
            long burstWindowMs,
            long burstCooldownMs,
            Clock clock
    ) {
        this.minIntervalMs = Math.max(0L, minIntervalMs);
        this.burstMaxEvents = Math.max(1, burstMaxEvents);
        this.burstWindowMs = Math.max(1000L, burstWindowMs);
        this.burstCooldownMs = Math.max(500L, burstCooldownMs);
        this.clock = clock != null ? clock : System::currentTimeMillis;
    }

    public synchronized Decision tryAcquire() {
        long now = clock.nowMs();

        if (cooldownUntilMs != Long.MIN_VALUE && now < cooldownUntilMs) {
            return Decision.reject("burst-cooldown", cooldownUntilMs - now);
        }
        if (cooldownUntilMs != Long.MIN_VALUE && now >= cooldownUntilMs) {
            cooldownUntilMs = Long.MIN_VALUE;
            recentEventTimes.clear();
        }

        if (lastAcceptedMs != Long.MIN_VALUE && minIntervalMs > 0L) {
            long delta = now - lastAcceptedMs;
            if (delta >= 0L && delta < minIntervalMs) {
                return Decision.reject("min-interval", minIntervalMs - delta);
            }
        }

        // Prune events older than sliding burst window
        while (!recentEventTimes.isEmpty() && (now - recentEventTimes.peekFirst()) >= burstWindowMs) {
            recentEventTimes.pollFirst();
        }

        if (recentEventTimes.size() >= burstMaxEvents) {
            cooldownUntilMs = now + burstCooldownMs;
            return Decision.reject("burst-cooldown", burstCooldownMs);
        }

        recentEventTimes.addLast(now);
        lastAcceptedMs = now;
        return Decision.allow();
    }

    public synchronized void reset() {
        recentEventTimes.clear();
        lastAcceptedMs = Long.MIN_VALUE;
        cooldownUntilMs = Long.MIN_VALUE;
    }
}
