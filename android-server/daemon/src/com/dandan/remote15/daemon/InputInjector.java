package com.dandan.remote15.daemon;

import android.os.SystemClock;
import android.view.InputDevice;
import android.view.InputEvent;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.MotionEvent;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Injects multi-touch MotionEvents, KeyEvents, and atomic whole-string UTF-8 text commit
 * via InputManagerGlobal.injectInputEvent + IClipboard paste.
 *
 * Lock-screen security model (v1.1.0+):
 * - NEVER bypasses lock screen.
 * - While keyguard is showing, allows authenticated owner to perform swipe-up and PIN-pad taps
 *   or key events (single-finger touch & key events) under strict rate-limiting (min interval +
 *   burst cooldown via LockScreenRateLimiter).
 * - NEVER logs tap coordinates or keycodes while keyguard is showing (prevents leaking PIN).
 * - Still strictly refuses clipboard/text paste injection (0x22) while keyguard is showing.
 */
public final class InputInjector {
    private static final int INJECT_INPUT_EVENT_MODE_ASYNC = 0;
    private static final int FLAG_CANCELED = 0x20; // MotionEvent.FLAG_CANCELED

    private final DeviceState deviceState;
    private final Object inputManager;
    private final Method injectMethod;
    private final Method setDisplayIdMethod;
    private final LockScreenRateLimiter lockScreenRateLimiter = new LockScreenRateLimiter();

    private final LinkedHashMap<Integer, float[]> activePointers = new LinkedHashMap<>();
    private final Map<Integer, Long> keyDownTimes = new HashMap<>();
    private final Set<Integer> admittedLockedKeys = new HashSet<>();
    private boolean wasLocked = false;
    private boolean lockGestureAdmitted = false;
    private long touchDownTime = 0L;
    private long gestureMoveCount = 0L;
    private int gestureMaxPointers = 0;

    private final AtomicLong clipboardMutationSeq = new AtomicLong(0);
    private final ScheduledExecutorService restoreExecutor = Executors.newSingleThreadScheduledExecutor(r -> {
        Thread t = new Thread(r, "remote15-clip-restore");
        t.setDaemon(true);
        return t;
    });

    public InputInjector(DeviceState deviceState) throws Exception {
        this.deviceState = deviceState;

        Object mgr = null;
        Method inject = null;
        try {
            Class<?> imgClass = Class.forName("android.hardware.input.InputManagerGlobal");
            Method getInst = imgClass.getDeclaredMethod("getInstance");
            mgr = getInst.invoke(null);
            inject = imgClass.getDeclaredMethod("injectInputEvent", InputEvent.class, int.class);
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: InputManagerGlobal unavailable (" + t + "), trying InputManager");
            Class<?> imClass = Class.forName("android.hardware.input.InputManager");
            Method getInst = imClass.getDeclaredMethod("getInstance");
            mgr = getInst.invoke(null);
            inject = imClass.getDeclaredMethod("injectInputEvent", InputEvent.class, int.class);
        }
        this.inputManager = mgr;
        this.injectMethod = inject;

        Method setDid = null;
        try {
            setDid = InputEvent.class.getMethod("setDisplayId", int.class);
        } catch (Throwable ignored) {}
        this.setDisplayIdMethod = setDid;
    }

    public long bumpClipboardSeq() {
        return clipboardMutationSeq.incrementAndGet();
    }

    public synchronized void handleTouchPayload(byte[] payload) {
        if (payload == null || payload.length < 10) {
            Remote15Daemon.log("WARN: Invalid touch payload length: " + (payload == null ? 0 : payload.length));
            return;
        }
        ByteBuffer buf = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN);
        int action = buf.get() & 0xFF;
        int pointerId = buf.get() & 0xFF;
        float x = buf.getFloat();
        float y = buf.getFloat();
        if (!Float.isFinite(x) || !Float.isFinite(y)) {
            Remote15Daemon.log("WARN: Non-finite touch coords ignored");
            return;
        }
        injectTouch(action, pointerId, Math.max(0f, x), Math.max(0f, y));
    }

    public synchronized void onDeviceUnlocked() {
        wasLocked = false;
        lockGestureAdmitted = false;
        admittedLockedKeys.clear();
        lockScreenRateLimiter.reset();
    }

    public synchronized boolean injectWakeupIfLocked() {
        if (!deviceState.isKeyguardLocked()) {
            return false;
        }
        boolean ok = injectKeyTap(KeyEvent.KEYCODE_WAKEUP, 0);
        Remote15Daemon.log("LOCKSCREEN_WAKEUP keyguardShowing=true ok=" + ok);
        return ok;
    }

    public synchronized void injectTouch(int protoAction, int pointerId, float x, float y) {
        boolean locked = deviceState.isKeyguardLocked();
        if (!locked && wasLocked) {
            onDeviceUnlocked();
        }
        if (locked) {
            wasLocked = true;
            injectLockedTouch(protoAction, pointerId, x, y);
            return;
        }
        long now = SystemClock.uptimeMillis();

        if (protoAction == Protocol.TOUCH_DOWN) {
            boolean wasEmpty = activePointers.isEmpty();
            boolean existed = activePointers.containsKey(pointerId);
            activePointers.put(pointerId, new float[]{x, y});
            int motionAction;
            if (wasEmpty) {
                touchDownTime = now;
                gestureMoveCount = 0;
                gestureMaxPointers = 1;
                motionAction = MotionEvent.ACTION_DOWN;
            } else if (existed) {
                motionAction = MotionEvent.ACTION_MOVE;
            } else {
                gestureMaxPointers = Math.max(gestureMaxPointers, activePointers.size());
                int idx = indexOfPointer(pointerId);
                motionAction = MotionEvent.ACTION_POINTER_DOWN | (idx << MotionEvent.ACTION_POINTER_INDEX_SHIFT);
            }
            boolean ok = dispatchMotion(touchDownTime, now, motionAction, -1, 0);
            if (motionAction == MotionEvent.ACTION_DOWN) {
                Remote15Daemon.log(String.format(Locale.US,
                        "Touch ACTION_DOWN pid=%d (%.1f,%.1f) ok=%s", pointerId, x, y, ok));
            } else if ((motionAction & MotionEvent.ACTION_MASK) == MotionEvent.ACTION_POINTER_DOWN) {
                int idx = (motionAction & MotionEvent.ACTION_POINTER_INDEX_MASK) >> MotionEvent.ACTION_POINTER_INDEX_SHIFT;
                Remote15Daemon.log(String.format(Locale.US,
                        "Touch ACTION_POINTER_DOWN pid=%d idx=%d pointers=%d (%.1f,%.1f) ok=%s",
                        pointerId, idx, activePointers.size(), x, y, ok));
            }
        } else if (protoAction == Protocol.TOUCH_MOVE) {
            if (!activePointers.containsKey(pointerId)) {
                return;
            }
            activePointers.put(pointerId, new float[]{x, y});
            gestureMoveCount++;
            dispatchMotion(touchDownTime, now, MotionEvent.ACTION_MOVE, -1, 0);
        } else if (protoAction == Protocol.TOUCH_UP) {
            if (!activePointers.containsKey(pointerId)) {
                return;
            }
            activePointers.put(pointerId, new float[]{x, y});
            int idx = indexOfPointer(pointerId);
            boolean isLast = activePointers.size() == 1;
            int motionAction = isLast
                    ? MotionEvent.ACTION_UP
                    : (MotionEvent.ACTION_POINTER_UP | (idx << MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            boolean ok = dispatchMotion(touchDownTime, now, motionAction, pointerId, 0);
            int countBeforeRemove = activePointers.size();
            activePointers.remove(pointerId);
            if (isLast) {
                Remote15Daemon.log(String.format(Locale.US,
                        "Touch ACTION_UP pid=%d (%.1f,%.1f) moves=%d maxPointers=%d ok=%s",
                        pointerId, x, y, gestureMoveCount, gestureMaxPointers, ok));
                gestureMoveCount = 0;
                gestureMaxPointers = 0;
            } else {
                Remote15Daemon.log(String.format(Locale.US,
                        "Touch ACTION_POINTER_UP pid=%d idx=%d pointers=%d->%d (%.1f,%.1f) ok=%s",
                        pointerId, idx, countBeforeRemove, activePointers.size(), x, y, ok));
            }
        } else if (protoAction == Protocol.TOUCH_CANCEL) {
            if (activePointers.isEmpty()) {
                return;
            }
            if (activePointers.size() > 1 && activePointers.containsKey(pointerId)) {
                int idx = indexOfPointer(pointerId);
                int motionAction = MotionEvent.ACTION_POINTER_UP | (idx << MotionEvent.ACTION_POINTER_INDEX_SHIFT);
                boolean ok = dispatchMotion(touchDownTime, now, motionAction, pointerId, FLAG_CANCELED);
                activePointers.remove(pointerId);
                Remote15Daemon.log("Touch POINTER_CANCEL pid=" + pointerId + " idx=" + idx
                        + " remaining=" + activePointers.size() + " ok=" + ok);
            } else {
                boolean ok = dispatchMotion(touchDownTime, now, MotionEvent.ACTION_CANCEL, -1, 0);
                int prevCount = activePointers.size();
                activePointers.clear();
                Remote15Daemon.log("Touch ACTION_CANCEL cleared=" + prevCount + " moves=" + gestureMoveCount + " ok=" + ok);
                gestureMoveCount = 0;
                gestureMaxPointers = 0;
            }
        } else {
            Remote15Daemon.log("WARN: Unknown touch action: " + protoAction);
        }
    }

    /**
     * Rate-limited single-finger touch injection while keyguard is showing.
     * Coordinates are NEVER logged while locked so PIN-pad taps cannot be reconstructed from logs.
     */
    private void injectLockedTouch(int protoAction, int pointerId, float x, float y) {
        long now = SystemClock.uptimeMillis();
        if (protoAction == Protocol.TOUCH_DOWN) {
            if (!activePointers.isEmpty()) {
                // Allow single-finger swipe-up / PIN tap only while locked
                Remote15Daemon.log("LOCKSCREEN_RATELIMIT touch rejected reason=multi-touch-blocked (coords redacted)");
                return;
            }
            LockScreenRateLimiter.Decision d = lockScreenRateLimiter.tryAcquire();
            if (!d.allowed) {
                Remote15Daemon.log("LOCKSCREEN_RATELIMIT touch rejected reason=" + d.reason
                        + " retryAfterMs=" + d.retryAfterMs + " (coords redacted)");
                return;
            }
            activePointers.put(pointerId, new float[]{x, y});
            touchDownTime = now;
            gestureMoveCount = 0;
            gestureMaxPointers = 1;
            lockGestureAdmitted = true;
            boolean ok = dispatchMotion(touchDownTime, now, MotionEvent.ACTION_DOWN, -1, 0);
            Remote15Daemon.log("LOCKSCREEN_INJECT touch action=DOWN ok=" + ok + " (coords redacted)");
        } else if (protoAction == Protocol.TOUCH_MOVE) {
            if (!lockGestureAdmitted || !activePointers.containsKey(pointerId)) {
                return;
            }
            activePointers.put(pointerId, new float[]{x, y});
            gestureMoveCount++;
            dispatchMotion(touchDownTime, now, MotionEvent.ACTION_MOVE, -1, 0);
        } else if (protoAction == Protocol.TOUCH_UP) {
            if (!activePointers.containsKey(pointerId)) {
                return;
            }
            activePointers.put(pointerId, new float[]{x, y});
            boolean ok = dispatchMotion(touchDownTime, now, MotionEvent.ACTION_UP, pointerId, 0);
            activePointers.remove(pointerId);
            lockGestureAdmitted = false;
            Remote15Daemon.log("LOCKSCREEN_INJECT touch action=UP moves=" + gestureMoveCount
                    + " ok=" + ok + " (coords redacted)");
            gestureMoveCount = 0;
            gestureMaxPointers = 0;
        } else if (protoAction == Protocol.TOUCH_CANCEL) {
            if (activePointers.isEmpty()) {
                lockGestureAdmitted = false;
                return;
            }
            boolean ok = dispatchMotion(touchDownTime, now, MotionEvent.ACTION_CANCEL, -1, 0);
            activePointers.clear();
            lockGestureAdmitted = false;
            gestureMoveCount = 0;
            gestureMaxPointers = 0;
            Remote15Daemon.log("LOCKSCREEN_INJECT touch action=CANCEL ok=" + ok + " (coords redacted)");
        }
    }

    public synchronized void cancelAllTouches() {
        lockGestureAdmitted = false;
        admittedLockedKeys.clear();
        if (activePointers.isEmpty()) {
            return;
        }
        long now = SystemClock.uptimeMillis();
        dispatchMotion(touchDownTime, now, MotionEvent.ACTION_CANCEL, -1, 0);
        activePointers.clear();
        gestureMoveCount = 0;
        gestureMaxPointers = 0;
    }

    public synchronized void handleKeyPayload(byte[] payload) {
        if (payload == null || payload.length < 5) {
            Remote15Daemon.log("WARN: Invalid key payload length: " + (payload == null ? 0 : payload.length));
            return;
        }
        ByteBuffer buf = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN);
        int keyCode = buf.getInt();
        int protoAction = buf.get() & 0xFF;
        injectKey(keyCode, protoAction);
    }

    public synchronized void injectKey(int keyCode, int protoAction) {
        boolean locked = deviceState.isKeyguardLocked();
        if (!locked && wasLocked) {
            onDeviceUnlocked();
        }
        long now = SystemClock.uptimeMillis();
        int keyAction;
        long downTime;
        if (locked) {
            wasLocked = true;
            if (protoAction == Protocol.KEY_DOWN) {
                LockScreenRateLimiter.Decision d = lockScreenRateLimiter.tryAcquire();
                if (!d.allowed) {
                    Remote15Daemon.log("LOCKSCREEN_RATELIMIT key rejected reason=" + d.reason
                            + " retryAfterMs=" + d.retryAfterMs + " (keycode redacted)");
                    return;
                }
                keyAction = KeyEvent.ACTION_DOWN;
                downTime = now;
                keyDownTimes.put(keyCode, downTime);
                admittedLockedKeys.add(keyCode);
            } else if (protoAction == Protocol.KEY_UP) {
                if (!admittedLockedKeys.remove(keyCode)) {
                    return;
                }
                keyAction = KeyEvent.ACTION_UP;
                Long prev = keyDownTimes.remove(keyCode);
                downTime = prev != null ? prev : now;
            } else {
                return;
            }

            KeyEvent event = new KeyEvent(
                    downTime,
                    now,
                    keyAction,
                    keyCode,
                    0,
                    0,
                    KeyCharacterMap.VIRTUAL_KEYBOARD,
                    0,
                    0,
                    InputDevice.SOURCE_KEYBOARD
            );
            boolean ok = injectEvent(event);
            // NEVER log keyCode while locked (could be a PIN digit)
            Remote15Daemon.log("LOCKSCREEN_INJECT key action="
                    + (protoAction == Protocol.KEY_DOWN ? "DOWN" : "UP")
                    + " ok=" + ok + " (keycode redacted)");
            return;
        }

        if (protoAction == Protocol.KEY_DOWN) {
            keyAction = KeyEvent.ACTION_DOWN;
            downTime = now;
            keyDownTimes.put(keyCode, downTime);
        } else if (protoAction == Protocol.KEY_UP) {
            keyAction = KeyEvent.ACTION_UP;
            Long prev = keyDownTimes.remove(keyCode);
            downTime = prev != null ? prev : now;
        } else {
            Remote15Daemon.log("WARN: Unknown key action: " + protoAction);
            return;
        }

        KeyEvent event = new KeyEvent(
                downTime,
                now,
                keyAction,
                keyCode,
                0,
                0,
                KeyCharacterMap.VIRTUAL_KEYBOARD,
                0,
                0,
                InputDevice.SOURCE_KEYBOARD
        );
        boolean ok = injectEvent(event);
        Remote15Daemon.log("Injected key code=" + keyCode + " action=" + protoAction + " ok=" + ok);
    }

    /**
     * Commits an entire UTF-8 string (including Chinese / emoji / punctuation) in one atomic paste
     * via IClipboard.setPrimaryClip + KEYCODE_PASTE, then restores the previous clipboard if readable.
     * Never sends Unicode characters key-by-key.
     */
    public synchronized ClipboardHelper.ClipboardResult injectCommitText(String text, ClipboardHelper clipboardHelper) {
        if (deviceState.isKeyguardLocked()) {
            Remote15Daemon.log("WARN: Refused text injection while device is locked");
            return new ClipboardHelper.ClipboardResult(false, "", "device-locked");
        }
        if (text == null || text.isEmpty()) {
            return new ClipboardHelper.ClipboardResult(false, "", "empty-text");
        }

        // Save previous clipboard best-effort so commit-text does not clobber user's clipboard permanently
        ClipboardHelper.ClipboardResult prevClip = clipboardHelper.getClipboardText();
        boolean hadPrev = prevClip.ok && prevClip.text != null && !prevClip.text.isEmpty();
        String prevText = hadPrev ? prevClip.text : null;

        long seq = bumpClipboardSeq();
        ClipboardHelper.ClipboardResult setRes = clipboardHelper.setClipboardText(text);
        if (!setRes.ok) {
            return new ClipboardHelper.ClipboardResult(false, "", "clipboard-set-failed: " + setRes.detail);
        }

        // Brief yield so ClipboardService broadcasts primary clip update before paste key arrives
        try {
            Thread.sleep(30);
        } catch (InterruptedException ignored) {
            Thread.currentThread().interrupt();
        }

        boolean pasteOk = injectKeyTap(KeyEvent.KEYCODE_PASTE, 0);
        Remote15Daemon.log("Committed text atomically via clipboard+KEYCODE_PASTE (chars="
                + text.length() + ", ok=" + pasteOk + ")");

        // Restore previous clipboard (or clear temporary text if previously empty) after paste settles
        final long expectedSeq = seq;
        restoreExecutor.schedule(() -> {
            if (clipboardMutationSeq.get() != expectedSeq) {
                return;
            }
            if (prevText != null) {
                clipboardHelper.setClipboardText(prevText);
            } else if (prevClip.ok) {
                clipboardHelper.clearClipboard();
            }
        }, 450, TimeUnit.MILLISECONDS);

        return new ClipboardHelper.ClipboardResult(pasteOk, text, pasteOk ? "clipboard-paste" : "paste-inject-failed");
    }

    private boolean injectKeyTap(int keyCode, int metaState) {
        long now = SystemClock.uptimeMillis();
        KeyEvent down = new KeyEvent(
                now, now, KeyEvent.ACTION_DOWN, keyCode, 0, metaState,
                KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD
        );
        boolean okDown = injectEvent(down);
        long upTime = SystemClock.uptimeMillis();
        KeyEvent up = new KeyEvent(
                now, Math.max(now, upTime), KeyEvent.ACTION_UP, keyCode, 0, metaState,
                KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD
        );
        boolean okUp = injectEvent(up);
        return okDown && okUp;
    }

    private int indexOfPointer(int pointerId) {
        int idx = 0;
        for (Integer id : activePointers.keySet()) {
            if (id == pointerId) {
                return idx;
            }
            idx++;
        }
        return 0;
    }

    private boolean dispatchMotion(long downTime, long eventTime, int motionAction, int upPointerId, int flags) {
        int count = activePointers.size();
        if (count == 0) {
            return false;
        }
        MotionEvent.PointerProperties[] props = new MotionEvent.PointerProperties[count];
        MotionEvent.PointerCoords[] coords = new MotionEvent.PointerCoords[count];
        int i = 0;
        for (Map.Entry<Integer, float[]> e : activePointers.entrySet()) {
            MotionEvent.PointerProperties p = new MotionEvent.PointerProperties();
            p.id = e.getKey();
            p.toolType = MotionEvent.TOOL_TYPE_FINGER;
            props[i] = p;

            MotionEvent.PointerCoords c = new MotionEvent.PointerCoords();
            c.x = e.getValue()[0];
            c.y = e.getValue()[1];
            boolean isUpOrCancel = (motionAction == MotionEvent.ACTION_CANCEL)
                    || (motionAction == MotionEvent.ACTION_UP)
                    || (e.getKey() == upPointerId);
            c.pressure = isUpOrCancel ? 0.0f : 1.0f;
            c.size = isUpOrCancel ? 0.0f : 1.0f;
            c.touchMajor = isUpOrCancel ? 0.0f : 1.0f;
            c.touchMinor = isUpOrCancel ? 0.0f : 1.0f;
            coords[i] = c;
            i++;
        }

        MotionEvent event = MotionEvent.obtain(
                downTime,
                Math.max(downTime, eventTime),
                motionAction,
                count,
                props,
                coords,
                0,
                0,
                1.0f,
                1.0f,
                0,
                0,
                InputDevice.SOURCE_TOUCHSCREEN,
                flags
        );
        try {
            return injectEvent(event);
        } finally {
            event.recycle();
        }
    }

    private boolean injectEvent(InputEvent event) {
        try {
            if (setDisplayIdMethod != null) {
                setDisplayIdMethod.invoke(event, 0);
            }
            Object res = injectMethod.invoke(inputManager, event, INJECT_INPUT_EVENT_MODE_ASYNC);
            return Boolean.TRUE.equals(res);
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: injectInputEvent failed: " + t);
            return false;
        }
    }
}
