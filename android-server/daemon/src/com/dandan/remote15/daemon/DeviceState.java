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
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.Enumeration;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;

/**
 * Queries display geometry, rotation, refresh rate, device model, lockscreen state,
 * and local Wi-Fi LAN IPv4 addresses via Android system services.
 */
public final class DeviceState {
    public static final int[] SUPPORTED_FPS_TIERS = new int[]{30, 60, 90, 120};

    public static final class LanAddress {
        public final String iface;
        public final String ip;
        public final int prefixLen;

        public LanAddress(String iface, String ip, int prefixLen) {
            this.iface = iface;
            this.ip = ip;
            this.prefixLen = prefixLen;
        }
    }

    public static final class DisplayInfoSnapshot {
        public final String model;
        public final int width;
        public final int height;
        public final int rotation;
        public final boolean locked;
        public final boolean keyguardShowing;
        public final boolean interactive;
        public final String lanIp;
        public final int lanPrefixLen;
        public final List<String> lanIps;
        public final int displayRefreshRate;

        public DisplayInfoSnapshot(
                String model,
                int width,
                int height,
                int rotation,
                boolean locked,
                boolean interactive,
                String lanIp,
                int lanPrefixLen,
                List<String> lanIps,
                int displayRefreshRate
        ) {
            this.model = model;
            this.width = width;
            this.height = height;
            this.rotation = rotation;
            this.locked = locked;
            this.keyguardShowing = locked;
            this.interactive = interactive;
            this.lanIp = lanIp;
            this.lanPrefixLen = lanPrefixLen;
            this.lanIps = lanIps != null ? Collections.unmodifiableList(new ArrayList<>(lanIps)) : Collections.emptyList();
            this.displayRefreshRate = displayRefreshRate;
        }

        public JSONObject toJson(int currentTargetFps) throws JSONException {
            return toJson(currentTargetFps, null, null);
        }

        public JSONObject toJson(int currentTargetFps, Boolean screenOff, String screenOffMethod) throws JSONException {
            JSONObject obj = new JSONObject();
            obj.put("model", model);
            obj.put("width", width);
            obj.put("height", height);
            obj.put("rotation", rotation);
            obj.put("locked", locked);
            obj.put("keyguardShowing", keyguardShowing);
            obj.put("interactive", interactive);
            obj.put("lockScreenInputAllowed", true);
            obj.put("fileTransferSupported", true);
            obj.put("daemonVersion", Remote15Daemon.VERSION);
            // Backward-compatible primary LAN IPv4 + prefixLen
            if (lanIp != null && !lanIp.isEmpty()) {
                obj.put("lanIp", lanIp);
                if (lanPrefixLen > 0) {
                    obj.put("lanPrefixLen", lanPrefixLen);
                }
            }
            // Full wlan private IPv4 list (v0.3.1+; old clients ignore unknown fields)
            JSONArray lanArr = new JSONArray();
            for (String ip : lanIps) {
                lanArr.put(ip);
            }
            obj.put("lanIps", lanArr);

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

            if (screenOff != null) {
                obj.put("screenOff", screenOff.booleanValue());
            }
            if (screenOffMethod != null && !screenOffMethod.isEmpty()) {
                obj.put("screenOffMethod", screenOffMethod);
            }
            return obj;
        }
    }

    private final Object displayManagerGlobal;
    private final Method getDisplayInfoMethod;
    private final Object windowManager;
    private final Method isKeyguardLockedMethod;
    private final Object powerManager;
    private final Method isInteractiveMethod;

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

        Object pm = null;
        Method inter = null;
        try {
            Class<?> smClass = Class.forName("android.os.ServiceManager");
            Method getService = smClass.getDeclaredMethod("getService", String.class);
            IBinder binder = (IBinder) getService.invoke(null, "power");
            if (binder != null) {
                Class<?> stubClass = Class.forName("android.os.IPowerManager$Stub");
                Method asInterface = stubClass.getDeclaredMethod("asInterface", IBinder.class);
                pm = asInterface.invoke(null, binder);
                inter = pm.getClass().getMethod("isInteractive");
            }
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: IPowerManager init failed: " + t);
        }
        this.powerManager = pm;
        this.isInteractiveMethod = inter;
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

    public boolean isInteractive() {
        if (powerManager == null || isInteractiveMethod == null) {
            return true;
        }
        try {
            Object res = isInteractiveMethod.invoke(powerManager);
            return Boolean.TRUE.equals(res);
        } catch (Throwable t) {
            return true;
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
        List<LanAddress> lanAddrs = detectLanIpv4List();
        String primaryIp = lanAddrs.isEmpty() ? null : lanAddrs.get(0).ip;
        int primaryPrefix = lanAddrs.isEmpty() ? 0 : lanAddrs.get(0).prefixLen;
        List<String> ipStrings = new ArrayList<>(lanAddrs.size());
        for (LanAddress la : lanAddrs) {
            ipStrings.add(la.ip);
        }
        return new DisplayInfoSnapshot(
                model, width, height, rotation, isKeyguardLocked(), isInteractive(),
                primaryIp, primaryPrefix, ipStrings, refreshRate
        );
    }

    /**
     * Collects the device's private RFC1918 IPv4 addresses on wlan interfaces (ordering wlan0 first,
     * then other wlan* interfaces; falls back to eth* only if no wlan* private IPv4 exists).
     * Explicitly excludes Tailscale 100.x / CGNAT, loopback 127.x, link-local 169.254.x,
     * tun/wg/tailscale VPN interfaces, cellular (rmnet/ccmni), dummy, and p2p interfaces.
     */
    static List<LanAddress> detectLanIpv4List() {
        List<LanAddress> wlanList = new ArrayList<>();
        List<LanAddress> ethList = new ArrayList<>();
        try {
            Enumeration<NetworkInterface> ifaces = NetworkInterface.getNetworkInterfaces();
            while (ifaces != null && ifaces.hasMoreElements()) {
                NetworkInterface nif = ifaces.nextElement();
                if (!nif.isUp() || nif.isLoopback() || nif.isPointToPoint()) {
                    continue;
                }
                String name = nif.getName();
                if (name == null) continue;
                String lower = name.toLowerCase(Locale.US);
                if (isExcludedInterface(lower)) {
                    continue;
                }
                boolean isWlan = lower.startsWith("wlan");
                boolean isEth = lower.startsWith("eth");
                if (!isWlan && !isEth) {
                    continue;
                }
                for (InterfaceAddress ia : nif.getInterfaceAddresses()) {
                    InetAddress addr = ia.getAddress();
                    if (!(addr instanceof Inet4Address)) continue;
                    if (addr.isLoopbackAddress() || addr.isLinkLocalAddress()) continue;
                    byte[] b = addr.getAddress();
                    if (!isAllowedLanIpv4(b)) continue;
                    String ipStr = addr.getHostAddress();
                    if (ipStr == null || ipStr.isEmpty()) continue;
                    int prefix = ia.getNetworkPrefixLength();
                    LanAddress entry = new LanAddress(lower, ipStr, prefix);
                    if (isWlan) {
                        wlanList.add(entry);
                    } else {
                        ethList.add(entry);
                    }
                }
            }
        } catch (Throwable ignored) {}

        List<LanAddress> chosen = !wlanList.isEmpty() ? wlanList : ethList;
        chosen.sort(new Comparator<LanAddress>() {
            @Override
            public int compare(LanAddress a, LanAddress b) {
                int pa = ifacePriority(a.iface);
                int pb = ifacePriority(b.iface);
                if (pa != pb) return Integer.compare(pa, pb);
                int nc = a.iface.compareTo(b.iface);
                if (nc != 0) return nc;
                return a.ip.compareTo(b.ip);
            }
        });

        LinkedHashSet<String> seen = new LinkedHashSet<>();
        List<LanAddress> deduped = new ArrayList<>(chosen.size());
        for (LanAddress entry : chosen) {
            if (seen.add(entry.ip)) {
                deduped.add(entry);
            }
        }
        return deduped;
    }

    private static int ifacePriority(String lowerName) {
        if ("wlan0".equals(lowerName)) return 0;
        if (lowerName.startsWith("wlan")) return 1;
        if ("eth0".equals(lowerName)) return 2;
        return 3;
    }

    private static boolean isExcludedInterface(String lower) {
        return lower.startsWith("lo")
                || lower.startsWith("tun")
                || lower.startsWith("tap")
                || lower.startsWith("wg")
                || lower.startsWith("tailscale")
                || lower.startsWith("utun")
                || lower.startsWith("rmnet")
                || lower.startsWith("ccmni")
                || lower.startsWith("dummy")
                || lower.startsWith("p2p")
                || lower.startsWith("swlan")
                || lower.startsWith("ap");
    }

    /**
     * Strictly allows RFC1918 private IPv4 only (10/8, 172.16/12, 192.168/16).
     * Explicitly rejects Tailscale 100.x (including CGNAT 100.64/10), loopback 127.x, and link-local 169.254.x.
     */
    static boolean isAllowedLanIpv4(byte[] b) {
        if (b == null || b.length != 4) return false;
        int b0 = b[0] & 0xFF;
        int b1 = b[1] & 0xFF;
        if (b0 == 100 || b0 == 127) return false;
        if (b0 == 169 && b1 == 254) return false;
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
