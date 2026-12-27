package com.dandan.remote15.daemon;

import android.os.IBinder;

import dalvik.system.PathClassLoader;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStreamReader;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;

/**
 * Manages pseudo screen-off toggle with graceful privilege fallback:
 *  1. sysfs backlight node (/sys/class/backlight/.../brightness) when running as root (KernelSU).
 *  2. SurfaceControl.setDisplayPowerMode(token, 0/2) via DisplayControl (works under shell/root).
 *  3. Framework brightness via `cmd display get-brightness` / `set-brightness 0` fallback.
 *
 * Always restores previous brightness/power on explicit restore, client disconnect, or JVM shutdown.
 */
public final class PseudoScreenOff {
    private static final int POWER_MODE_OFF = 0;
    private static final int POWER_MODE_NORMAL = 2;

    public static final class StateResult {
        public final boolean off;
        public final String method;
        public final boolean ok;
        public final String detail;

        public StateResult(boolean off, String method, boolean ok, String detail) {
            this.off = off;
            this.method = method;
            this.ok = ok;
            this.detail = detail;
        }

        public byte[] toJsonBytes() {
            try {
                JSONObject obj = new JSONObject();
                obj.put("off", off);
                obj.put("method", method);
                obj.put("ok", ok);
                if (detail != null && !detail.isEmpty()) {
                    obj.put("detail", detail);
                }
                return obj.toString().getBytes(StandardCharsets.UTF_8);
            } catch (JSONException e) {
                return "{\"off\":false,\"method\":\"none\",\"ok\":false}".getBytes(StandardCharsets.UTF_8);
            }
        }
    }

    private boolean isOff = false;
    private String activeMethod = "none";

    private File savedSysfsFile;
    private String savedSysfsValue;

    private IBinder savedDisplayToken;
    private Method setDisplayPowerModeMethod;

    private String savedFrameworkBrightness;

    public synchronized boolean isOff() {
        return isOff;
    }

    public synchronized StateResult setScreenOff(boolean wantOff) {
        if (wantOff) {
            if (isOff) {
                return new StateResult(true, activeMethod, true, "already-off");
            }
            // Tier 1: sysfs backlight (true hardware backlight 0 when running as root)
            StateResult r1 = tryEnableSysfs();
            if (r1 != null) {
                return r1;
            }
            // Tier 2: SurfaceControl display power mode off (scrcpy -S style)
            StateResult r2 = tryEnablePowerMode();
            if (r2 != null) {
                return r2;
            }
            // Tier 3: framework brightness 0 fallback
            StateResult r3 = tryEnableFrameworkBrightness();
            if (r3 != null) {
                return r3;
            }
            return new StateResult(false, "none", false, "no available backlight/power method");
        } else {
            return restoreInternal();
        }
    }

    public synchronized void restoreIfNeeded() {
        if (isOff) {
            StateResult res = restoreInternal();
            Remote15Daemon.log("Safety restore pseudo-off: ok=" + res.ok
                    + " method=" + res.method + " detail=" + res.detail);
        }
    }

    private StateResult tryEnableSysfs() {
        File node = findWritableBacklightNode();
        if (node == null) {
            return null;
        }
        try {
            String prev = readTextFile(node).trim();
            if (prev.isEmpty()) {
                return null;
            }
            writeTextFile(node, "0\n");
            savedSysfsFile = node;
            savedSysfsValue = prev;
            isOff = true;
            activeMethod = "sysfs";
            Remote15Daemon.log("Pseudo-off enabled via sysfs (" + node.getPath() + " prev=" + prev + " -> 0)");
            return new StateResult(true, "sysfs", true, "prev=" + prev);
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: sysfs backlight write failed: " + t);
            return null;
        }
    }

    private StateResult tryEnablePowerMode() {
        try {
            IBinder token = resolvePrimaryDisplayToken();
            if (token == null) {
                return null;
            }
            Class<?> scClass = Class.forName("android.view.SurfaceControl");
            Method setPower = scClass.getMethod("setDisplayPowerMode", IBinder.class, int.class);
            setPower.invoke(null, token, POWER_MODE_OFF);
            savedDisplayToken = token;
            setDisplayPowerModeMethod = setPower;
            isOff = true;
            activeMethod = "power-mode";
            Remote15Daemon.log("Pseudo-off enabled via SurfaceControl.setDisplayPowerMode(OFF)");
            return new StateResult(true, "power-mode", true, "POWER_MODE_OFF");
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: SurfaceControl.setDisplayPowerMode unavailable: " + t);
            return null;
        }
    }

    private StateResult tryEnableFrameworkBrightness() {
        try {
            String prev = runCommandStdout("cmd", "display", "get-brightness").trim();
            if (prev.isEmpty()) {
                return null;
            }
            // Validate numeric float output
            Float.parseFloat(prev);
            int rc = runCommandExit("cmd", "display", "set-brightness", "0");
            if (rc != 0) {
                return null;
            }
            savedFrameworkBrightness = prev;
            isOff = true;
            activeMethod = "framework-brightness";
            Remote15Daemon.log("Pseudo-off enabled via cmd display set-brightness (prev=" + prev + " -> 0)");
            return new StateResult(true, "framework-brightness", true, "prev=" + prev);
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: framework brightness fallback failed: " + t);
            return null;
        }
    }

    private StateResult restoreInternal() {
        if (!isOff) {
            return new StateResult(false, activeMethod, true, "already-on");
        }
        String method = activeMethod;
        boolean ok = false;
        String detail = "";
        try {
            if ("sysfs".equals(method) && savedSysfsFile != null && savedSysfsValue != null) {
                writeTextFile(savedSysfsFile, savedSysfsValue + "\n");
                ok = true;
                detail = "restored=" + savedSysfsValue;
                Remote15Daemon.log("Pseudo-off restored via sysfs (" + savedSysfsFile.getPath() + " -> " + savedSysfsValue + ")");
            } else if ("power-mode".equals(method) && savedDisplayToken != null && setDisplayPowerModeMethod != null) {
                setDisplayPowerModeMethod.invoke(null, savedDisplayToken, POWER_MODE_NORMAL);
                ok = true;
                detail = "POWER_MODE_NORMAL";
                Remote15Daemon.log("Pseudo-off restored via SurfaceControl.setDisplayPowerMode(NORMAL)");
            } else if ("framework-brightness".equals(method) && savedFrameworkBrightness != null) {
                int rc = runCommandExit("cmd", "display", "set-brightness", savedFrameworkBrightness);
                ok = (rc == 0);
                detail = "restored=" + savedFrameworkBrightness;
                Remote15Daemon.log("Pseudo-off restored via cmd display set-brightness -> " + savedFrameworkBrightness + " rc=" + rc);
            }
        } catch (Throwable t) {
            detail = "restore error: " + t.getMessage();
            Remote15Daemon.log("WARN: pseudo-off restore failed: " + t);
        } finally {
            isOff = false;
            activeMethod = "none";
            savedSysfsFile = null;
            savedSysfsValue = null;
            savedDisplayToken = null;
            setDisplayPowerModeMethod = null;
            savedFrameworkBrightness = null;
        }
        return new StateResult(false, method, ok, detail);
    }

    private static File findWritableBacklightNode() {
        File preferred = new File("/sys/class/backlight/panel0-backlight/brightness");
        if (preferred.isFile() && preferred.canRead() && preferred.canWrite()) {
            return preferred;
        }
        File dir = new File("/sys/class/backlight");
        File[] children = dir.listFiles();
        if (children != null) {
            for (File child : children) {
                File b = new File(child, "brightness");
                if (b.isFile() && b.canRead() && b.canWrite()) {
                    return b;
                }
            }
        }
        return null;
    }

    private static IBinder resolvePrimaryDisplayToken() {
        try {
            PathClassLoader loader = new PathClassLoader("/system/framework/services.jar", ClassLoader.getSystemClassLoader());
            Class<?> dcClass = loader.loadClass("com.android.server.display.DisplayControl");
            Method getIds = dcClass.getMethod("getPhysicalDisplayIds");
            long[] ids = (long[]) getIds.invoke(null);
            if (ids != null && ids.length > 0) {
                Method getToken = dcClass.getMethod("getPhysicalDisplayToken", long.class);
                IBinder token = (IBinder) getToken.invoke(null, ids[0]);
                if (token != null) {
                    return token;
                }
            }
        } catch (Throwable t) {
            Remote15Daemon.log("INFO: DisplayControl lookup skipped/failed: " + t.getClass().getSimpleName() + ": " + t.getMessage());
        }
        return null;
    }

    private static String readTextFile(File f) throws Exception {
        byte[] buf = new byte[128];
        try (FileInputStream fis = new FileInputStream(f)) {
            int n = fis.read(buf);
            return n > 0 ? new String(buf, 0, n, StandardCharsets.UTF_8) : "";
        }
    }

    private static void writeTextFile(File f, String content) throws Exception {
        try (FileOutputStream fos = new FileOutputStream(f)) {
            fos.write(content.getBytes(StandardCharsets.UTF_8));
            fos.flush();
        }
    }

    private static String runCommandStdout(String... cmd) throws Exception {
        Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
        StringBuilder sb = new StringBuilder();
        try (BufferedReader br = new BufferedReader(new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
            String line;
            while ((line = br.readLine()) != null) {
                if (sb.length() > 0) sb.append('\n');
                sb.append(line);
            }
        }
        p.waitFor();
        return sb.toString();
    }

    private static int runCommandExit(String... cmd) throws Exception {
        Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
        try (BufferedReader br = new BufferedReader(new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
            while (br.readLine() != null) { /* drain */ }
        }
        return p.waitFor();
    }
}
