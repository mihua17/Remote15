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
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Injects touch (multi-touch structured) and key events via InputManagerGlobal.injectInputEvent.
 * Refuses injection when device is locked (protocol safety rule).
 */
public final class InputInjector {
    private static final int INJECT_INPUT_EVENT_MODE_ASYNC = 0;

    private final DeviceState deviceState;
    private final Object inputManager;
    private final Method injectMethod;
    private final Method setDisplayIdMethod;

    private final LinkedHashMap<Integer, float[]> activePointers = new LinkedHashMap<>();
    private final Map<Integer, Long> keyDownTimes = new HashMap<>();
    private long touchDownTime = 0L;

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
        injectTouch(action, pointerId, x, y);
    }

    public synchronized void injectTouch(int protoAction, int pointerId, float x, float y) {
        if (deviceState.isKeyguardLocked()) {
            Remote15Daemon.log("WARN: Refused touch injection while device is locked");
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
                motionAction = MotionEvent.ACTION_DOWN;
            } else if (existed) {
                motionAction = MotionEvent.ACTION_MOVE;
            } else {
                int idx = indexOfPointer(pointerId);
                motionAction = MotionEvent.ACTION_POINTER_DOWN | (idx << MotionEvent.ACTION_POINTER_INDEX_SHIFT);
            }
            dispatchMotion(touchDownTime, now, motionAction, -1);
        } else if (protoAction == Protocol.TOUCH_MOVE) {
            if (!activePointers.containsKey(pointerId)) {
                return;
            }
            activePointers.put(pointerId, new float[]{x, y});
            dispatchMotion(touchDownTime, now, MotionEvent.ACTION_MOVE, -1);
        } else if (protoAction == Protocol.TOUCH_UP) {
            if (!activePointers.containsKey(pointerId)) {
                return;
            }
            activePointers.put(pointerId, new float[]{x, y});
            int idx = indexOfPointer(pointerId);
            int motionAction = (activePointers.size() == 1)
                    ? MotionEvent.ACTION_UP
                    : (MotionEvent.ACTION_POINTER_UP | (idx << MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            dispatchMotion(touchDownTime, now, motionAction, pointerId);
            activePointers.remove(pointerId);
        } else if (protoAction == Protocol.TOUCH_CANCEL) {
            if (activePointers.isEmpty()) {
                return;
            }
            dispatchMotion(touchDownTime, now, MotionEvent.ACTION_CANCEL, -1);
            activePointers.clear();
        } else {
            Remote15Daemon.log("WARN: Unknown touch action: " + protoAction);
        }
    }

    public synchronized void cancelAllTouches() {
        if (activePointers.isEmpty()) {
            return;
        }
        long now = SystemClock.uptimeMillis();
        dispatchMotion(touchDownTime, now, MotionEvent.ACTION_CANCEL, -1);
        activePointers.clear();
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
        if (deviceState.isKeyguardLocked()) {
            Remote15Daemon.log("WARN: Refused key injection while device is locked");
            return;
        }
        long now = SystemClock.uptimeMillis();
        int keyAction;
        long downTime;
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

    private void dispatchMotion(long downTime, long eventTime, int motionAction, int upPointerId) {
        int count = activePointers.size();
        if (count == 0) {
            return;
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
            c.size = 1.0f;
            coords[i] = c;
            i++;
        }

        MotionEvent event = MotionEvent.obtain(
                downTime,
                eventTime,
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
                0
        );
        try {
            injectEvent(event);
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
