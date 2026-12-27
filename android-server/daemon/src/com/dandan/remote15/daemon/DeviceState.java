package com.dandan.remote15.daemon;

import android.os.Build;
import android.os.IBinder;

import org.json.JSONException;
import org.json.JSONObject;

import java.lang.reflect.Field;
import java.lang.reflect.Method;

/**
 * Queries display geometry, rotation, device model, and lockscreen state via Android system services.
 */
public final class DeviceState {
    public static final class DisplayInfoSnapshot {
        public final String model;
        public final int width;
        public final int height;
        public final int rotation;
        public final boolean locked;

        public DisplayInfoSnapshot(String model, int width, int height, int rotation, boolean locked) {
            this.model = model;
            this.width = width;
            this.height = height;
            this.rotation = rotation;
            this.locked = locked;
        }

        public JSONObject toJson() throws JSONException {
            JSONObject obj = new JSONObject();
            obj.put("model", model);
            obj.put("width", width);
            obj.put("height", height);
            obj.put("rotation", rotation);
            obj.put("locked", locked);
            return obj;
        }
    }

    private final Object displayManagerGlobal;
    private final Method getDisplayInfoMethod;
    private final Object windowManager;
    private final Method isKeyguardLockedMethod;

    public DeviceState() {
        Object dmg = null;
        Method gdi = null;
        try {
            Class<?> dmgClass = Class.forName("android.hardware.display.DisplayManagerGlobal");
            Method getInstance = dmgClass.getDeclaredMethod("getInstance");
            dmg = getInstance.invoke(null);
            gdi = dmgClass.getDeclaredMethod("getDisplayInfo", int.class);
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: DisplayManagerGlobal init failed: " + t);
        }
        this.displayManagerGlobal = dmg;
        this.getDisplayInfoMethod = gdi;

        Object wm = null;
        Method kg = null;
        try {
            Class<?> smClass = Class.forName("android.os.ServiceManager");
            Method getService = smClass.getDeclaredMethod("getService", String.class);
            IBinder binder = (IBinder) getService.invoke(null, "window");
            if (binder != null) {
                Class<?> stubClass = Class.forName("android.view.IWindowManager$Stub");
                Method asInterface = stubClass.getDeclaredMethod("asInterface", IBinder.class);
                wm = asInterface.invoke(null, binder);
                kg = wm.getClass().getMethod("isKeyguardLocked");
            }
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: IWindowManager init failed: " + t);
        }
        this.windowManager = wm;
        this.isKeyguardLockedMethod = kg;
    }

    public boolean isKeyguardLocked() {
        if (windowManager == null || isKeyguardLockedMethod == null) {
            return false;
        }
        try {
            Object res = isKeyguardLockedMethod.invoke(windowManager);
            return Boolean.TRUE.equals(res);
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: isKeyguardLocked call failed: " + t);
            return false;
        }
    }

    public DisplayInfoSnapshot query() {
        int width = 1200;
        int height = 2670;
        int rotation = 0;
        if (displayManagerGlobal != null && getDisplayInfoMethod != null) {
            try {
                Object displayInfo = getDisplayInfoMethod.invoke(displayManagerGlobal, 0);
                if (displayInfo != null) {
                    Class<?> cls = displayInfo.getClass();
                    Field wf = cls.getField("logicalWidth");
                    Field hf = cls.getField("logicalHeight");
                    Field rf = cls.getField("rotation");
                    int w = wf.getInt(displayInfo);
                    int h = hf.getInt(displayInfo);
                    int r = rf.getInt(displayInfo);
                    if (w > 0 && h > 0) {
                        width = w;
                        height = h;
                        rotation = r;
                    }
                }
            } catch (Throwable t) {
                Remote15Daemon.log("WARN: getDisplayInfo(0) failed: " + t);
            }
        }
        String model = Build.MODEL != null && !Build.MODEL.isEmpty() ? Build.MODEL : "android";
        return new DisplayInfoSnapshot(model, width, height, rotation, isKeyguardLocked());
    }

    /**
     * Computes even-aligned encode dimensions targeting 720px on the shorter side
     * (e.g., 1200x2670 -> 720x1602, 2670x1200 -> 1602x720).
     */
    public static int[] computeEncodeSize(int displayW, int displayH, int targetShortSide) {
        int shortSide = Math.min(displayW, displayH);
        if (shortSide <= targetShortSide) {
            return new int[]{displayW & ~1, displayH & ~1};
        }
        double scale = (double) targetShortSide / (double) shortSide;
        int encW = (int) Math.round(displayW * scale);
        int encH = (int) Math.round(displayH * scale);
        encW = Math.max(2, (encW + 1) & ~1);
        encH = Math.max(2, (encH + 1) & ~1);
        return new int[]{encW, encH};
    }
}
