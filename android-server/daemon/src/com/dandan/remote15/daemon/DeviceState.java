package com.dandan.remote15.daemon;

import android.os.Build;
import android.os.IBinder;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.util.Enumeration;

/**
 * Queries display geometry, rotation, refresh rate, device model, lockscreen state,
 * and local Wi-Fi LAN IPv4 address via Android system services.
 */
public final class DeviceState {
    public static final int[] SUPPORTED_FPS_TIERS = new int[]{30, 60, 90, 120};

    public static final class DisplayInfoSnapshot {
        public final String model;
        public final int width;
        public final int height;
        public final int rotation;
        public final boolean locked;
        public final String lanIp;
        public final int lanPrefixLen;
        public final int displayRefreshRate;

        public DisplayInfoSnapshot(
                String model,
                int width,
                int height,
                int rotation,
                boolean locked,
                String lanIp,
                int lanPrefixLen,
                int displayRefreshRate
        ) {
            this.model = model;
            this.width = width;
            this.height = height;
            this.rotation = rotation;
            this.locked = locked;
            this.lanIp = lanIp;
            this.lanPrefixLen = lanPrefixLen;
            this.displayRefreshRate = displayRefreshRate;
        }

        public JSONObject toJson(int currentTargetFps) throws JSONException {
            JSONObject obj = new JSONObject();
            obj.put("model", model);
            obj.put("width", width);
            obj.put("height", height);
            obj.put("rotation", rotation);
            obj.put("locked", locked);
            if (lanIp != null && !lanIp.isEmpty()) {
                obj.put("lanIp", lanIp);
                if (lanPrefixLen > 0) {
                    obj.put("lanPrefixLen", lanPrefixLen);
                }
            }
            if (displayRefreshRate > 0) {
                obj.put("displayRefreshRate", displayRefreshRate);
            }
            if (currentTargetFps > 0) {
                obj.put("targetFps", currentTargetFps);
            }
            JSONArray fpsArr = new JSONArray();
            for (int f : SUPPORTED_FPS_TIERS) {
                fpsArr.put(f);
            }
            obj.put("supportedFps", fpsArr);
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
        int refreshRate = 60;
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
                    try {
                        Method grr = cls.getMethod("getRefreshRate");
                        Object rateObj = grr.invoke(displayInfo);
                        if (rateObj instanceof Number) {
                            int rr = Math.round(((Number) rateObj).floatValue());
                            if (rr > 0) refreshRate = rr;
                        }
                    } catch (Throwable ignored) {
                        try {
                            Field rrf = cls.getField("renderFrameRate");
                            int rr = Math.round(rrf.getFloat(displayInfo));
                            if (rr > 0) refreshRate = rr;
                        } catch (Throwable ignored2) {}
                    }
                }
            } catch (Throwable t) {
                Remote15Daemon.log("WARN: getDisplayInfo(0) failed: " + t);
            }
        }
        String model = Build.MODEL != null && !Build.MODEL.isEmpty() ? Build.MODEL : "android";
        String[] lanInfo = detectLanIpv4();
        String lanIp = lanInfo != null ? lanInfo[0] : null;
        int lanPrefixLen = lanInfo != null ? Integer.parseInt(lanInfo[1]) : 0;
        return new DisplayInfoSnapshot(model, width, height, rotation, isKeyguardLocked(), lanIp, lanPrefixLen, refreshRate);
    }

    /**
     * Detects the device's primary Wi-Fi RFC1918 private IPv4 address (preferring wlan0).
     * Excludes loopback, tun/Tailscale, and cellular interfaces.
     */
    private static String[] detectLanIpv4() {
        String[] bestWlan0 = null;
        String[] bestWlan = null;
        String[] bestOther = null;
        try {
            Enumeration<NetworkInterface> ifaces = NetworkInterface.getNetworkInterfaces();
            while (ifaces != null && ifaces.hasMoreElements()) {
                NetworkInterface nif = ifaces.nextElement();
                if (!nif.isUp() || nif.isLoopback() || nif.isPointToPoint()) {
                    continue;
                }
                String name = nif.getName();
                if (name == null) continue;
                String lower = name.toLowerCase(java.util.Locale.US);
                if (lower.startsWith("tun") || lower.startsWith("rmnet") || lower.startsWith("ccmni")
                        || lower.startsWith("dummy") || lower.startsWith("p2p")) {
                    continue;
                }
                for (InterfaceAddress ia : nif.getInterfaceAddresses()) {
                    InetAddress addr = ia.getAddress();
                    if (!(addr instanceof Inet4Address)) continue;
                    byte[] b = addr.getAddress();
                    if (!isRfc1918(b)) continue;
                    String ipStr = addr.getHostAddress();
                    String prefix = String.valueOf(ia.getNetworkPrefixLength());
                    if ("wlan0".equals(lower)) {
                        bestWlan0 = new String[]{ipStr, prefix};
                    } else if (lower.startsWith("wlan") || lower.startsWith("eth")) {
                        if (bestWlan == null) bestWlan = new String[]{ipStr, prefix};
                    } else {
                        if (bestOther == null) bestOther = new String[]{ipStr, prefix};
                    }
                }
            }
        } catch (Throwable ignored) {}
        if (bestWlan0 != null) return bestWlan0;
        if (bestWlan != null) return bestWlan;
        return bestOther;
    }

    private static boolean isRfc1918(byte[] b) {
        if (b == null || b.length != 4) return false;
        int b0 = b[0] & 0xFF;
        int b1 = b[1] & 0xFF;
        if (b0 == 10) return true;
        if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
        if (b0 == 192 && b1 == 168) return true;
        return false;
    }

    /**
     * Computes even-aligned encode dimensions targeting targetShortSide on the shorter side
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
