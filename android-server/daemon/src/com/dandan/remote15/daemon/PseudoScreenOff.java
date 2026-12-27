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
 * Manages persistent, session-independent pseudo screen-off with graceful privilege fallback:
 *  1. sysfs backlight node (/sys/class/backlight/.../brightness) when running as root (KernelSU).
 *  2. SurfaceControl.setDisplayPowerMode(token, 0/2) via DisplayControl (works under shell/root).
 *  3. Framework brightness via `cmd display get-brightness` / `set-brightness 0` fallback.
 *
 * Persistence & coexistence rules (v0.3.1+):
 * - Disconnecting a client or restarting the daemon does NOT restore brightness.
 * - State is persisted to disk (/data/local/tmp/remote15-screen-off.json by default) and
 *   re-applied once on daemon start if persisted `off=true`.
 * - No background polling loop: never fights the device's 30-min idle pseudo-off daemon or
 *   physical user interaction (hardware brightness > 0 reconciles `isOff=false` on query/toggle).
 * - Only explicit toggle-off / explicit protocol command (0x34=0) or physical interaction restores.
 */
public final class PseudoScreenOff {
    private static final int POWER_MODE_OFF = 0;
    private static final int POWER_MODE_NORMAL = 2;
    private static final String DEFAULT_STATE_PATH = "/data/local/tmp/remote15-screen-off.json";
    private static final String FALLBACK_SYSFS_RESTORE_VALUE = "25";
    private static final String FALLBACK_FRAMEWORK_RESTORE_VALUE = "0.037419118";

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

    private final File stateFile;

    private boolean isOff = false;
    private String activeMethod = "none";

    private File savedSysfsFile;
    private String savedSysfsValue;

    private IBinder savedDisplayToken;
    private Method setDisplayPowerModeMethod;

    private String savedFrameworkBrightness;
    private String appliedFrameworkOffBrightness;

    public PseudoScreenOff() {
        this(resolveDefaultStateFile());
    }

    public PseudoScreenOff(File stateFile) {
        this.stateFile = stateFile != null ? stateFile : resolveDefaultStateFile();
    }

    private static File resolveDefaultStateFile() {
        String prop = System.getProperty("remote15.screenOffStateFile");
        if (prop != null && !prop.trim().isEmpty()) {
            return new File(prop.trim());
        }
        return new File(DEFAULT_STATE_PATH);
    }

    /**
     * Loads persisted pseudo-off state on daemon start and re-applies pseudo-off if `off=true`.
     * Preserves original pre-pseudo-off restore brightness values from disk so a later explicit
     * toggle-off restores the real brightness rather than 0.
     */
    public synchronized void applyPersistedStateOnStart() {
        if (!stateFile.isFile() || !stateFile.canRead()) {
            return;
        }
        try {
            String raw = readTextFile(stateFile, 4096).trim();
            if (raw.isEmpty()) {
                return;
            }
            JSONObject obj = new JSONObject(raw);
            boolean persistedOff = obj.optBoolean("off", false);
            String persistedSysfsPath = obj.optString("sysfsPath", "");
            String persistedSysfsVal = obj.optString("savedSysfsValue", "");
            String persistedFwVal = obj.optString("savedFrameworkBrightness", "");
            String persistedFwOffVal = obj.optString("appliedFrameworkOffBrightness", "");

            if (!persistedSysfsPath.isEmpty()) {
                File f = new File(persistedSysfsPath);
                if (f.isFile()) {
                    savedSysfsFile = f;
                }
            }
            if (isPositiveIntegerString(persistedSysfsVal)) {
                savedSysfsValue = persistedSysfsVal;
            }
            if (isPositiveFloatString(persistedFwVal)) {
                savedFrameworkBrightness = persistedFwVal;
            }
            if (isNonNegativeFloatString(persistedFwOffVal)) {
                appliedFrameworkOffBrightness = persistedFwOffVal;
            }

            if (!persistedOff) {
                isOff = false;
                activeMethod = "none";
                Remote15Daemon.log("Loaded persisted pseudo-off state: off=false");
                return;
            }

            Remote15Daemon.log("Loaded persisted pseudo-off state: off=true (re-applying on daemon start)");
            StateResult applied = applyOffUsingBestTier(/* preserveExistingSaved= */ true);
            if (applied.ok && applied.off) {
                persistStateLocked();
                Remote15Daemon.log("Re-applied persisted pseudo-off on daemon start: method="
                        + applied.method + " detail=" + applied.detail);
            } else {
                Remote15Daemon.log("WARN: Failed to re-apply persisted pseudo-off on start: " + applied.detail);
            }
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: Failed to load persisted pseudo-off state (" + stateFile + "): " + t);
        }
    }

    public synchronized boolean isOff() {
        reconcileWithHardwareLocked();
        return isOff;
    }

    /**
     * Returns the current hardware-reconciled pseudo-off state (for syncing newly connected clients).
     */
    public synchronized StateResult getCurrentState() {
        reconcileWithHardwareLocked();
        return new StateResult(isOff, activeMethod, true, isOff ? "persisted-off" : "on");
    }

    public synchronized StateResult setScreenOff(boolean wantOff) {
        reconcileWithHardwareLocked();
        if (wantOff) {
            if (isOff) {
                persistStateLocked();
                return new StateResult(true, activeMethod, true, "already-off");
            }
            StateResult res = applyOffUsingBestTier(/* preserveExistingSaved= */ false);
            if (res.ok && res.off) {
                persistStateLocked();
            }
            return res;
        } else {
            return restoreInternal();
        }
    }

    /**
     * Checks whether physical interaction or OS brightness change has already restored hardware
     * brightness while `isOff` was true. Never writes to hardware — only reconciles state downward
     * (`true -> false`) so we never fight physical wake or the 30-min idle pseudo-off daemon.
     */
    private void reconcileWithHardwareLocked() {
        if (!isOff) {
            return;
        }
        try {
            if ("sysfs".equals(activeMethod)) {
                File node = savedSysfsFile != null ? savedSysfsFile : findWritableBacklightNode();
                if (node != null && node.canRead()) {
                    String cur = readTextFile(node, 128).trim();
                    if (isPositiveIntegerString(cur)) {
                        Remote15Daemon.log("Detected physical/external backlight restore (sysfs=" + cur
                                + "); clearing persisted pseudo-off state");
                        clearOffStateLocked();
                        persistStateLocked();
                    }
                }
            } else if ("framework-brightness".equals(activeMethod)) {
                // On Android 15+/17, `cmd display set-brightness 0` clamps float brightness to
                // mScreenBrightnessMinimum (e.g. 8.54597E-4) while `--unit percentage` reads 0.0.
                // Check percentage first (true 0.0 floor); fall back to float delta above applied floor.
                Float pct = tryReadFrameworkBrightnessPercentage();
                if (pct != null) {
                    if (pct > 0.02f) {
                        Remote15Daemon.log("Detected physical/external brightness restore (framework pct=" + pct
                                + "); clearing persisted pseudo-off state");
                        clearOffStateLocked();
                        persistStateLocked();
                    }
                } else {
                    String cur = runCommandStdout("cmd", "display", "get-brightness").trim();
                    if (isNonNegativeFloatString(cur)) {
                        float curVal = Float.parseFloat(cur);
                        float offFloor = isNonNegativeFloatString(appliedFrameworkOffBrightness)
                                ? Float.parseFloat(appliedFrameworkOffBrightness)
                                : 0.001f;
                        if (curVal > offFloor + 0.005f) {
                            Remote15Daemon.log("Detected physical/external brightness restore (framework=" + cur
                                    + " > floor=" + offFloor + "); clearing persisted pseudo-off state");
                            clearOffStateLocked();
                            persistStateLocked();
                        }
                    }
                }
            }
        } catch (Throwable ignored) {}
    }

    private StateResult applyOffUsingBestTier(boolean preserveExistingSaved) {
        // Tier 1: sysfs backlight (true hardware backlight 0 when running as root)
        StateResult r1 = tryEnableSysfs(preserveExistingSaved);
        if (r1 != null) {
            return r1;
        }
        // Tier 2: SurfaceControl display power mode off (scrcpy -S style)
        StateResult r2 = tryEnablePowerMode();
        if (r2 != null) {
            return r2;
        }
        // Tier 3: framework brightness 0 fallback
        StateResult r3 = tryEnableFrameworkBrightness(preserveExistingSaved);
        if (r3 != null) {
            return r3;
        }
        return new StateResult(false, "none", false, "no available backlight/power method");
    }

    private StateResult tryEnableSysfs(boolean preserveExistingSaved) {
        File node = findWritableBacklightNode();
        if (node == null) {
            return null;
        }
        try {
            String prev = readTextFile(node, 128).trim();
            if (prev.isEmpty()) {
                return null;
            }
            String restoreVal;
            if (isPositiveIntegerString(prev) && !(preserveExistingSaved && isPositiveIntegerString(savedSysfsValue))) {
                restoreVal = prev;
            } else if (isPositiveIntegerString(savedSysfsValue)) {
                restoreVal = savedSysfsValue;
            } else {
                restoreVal = FALLBACK_SYSFS_RESTORE_VALUE;
            }
            writeTextFile(node, "0\n");
            savedSysfsFile = node;
            savedSysfsValue = restoreVal;
            isOff = true;
            activeMethod = "sysfs";
            Remote15Daemon.log("Pseudo-off enabled via sysfs (" + node.getPath()
                    + " cur=" + prev + " restore=" + restoreVal + " -> 0)");
            return new StateResult(true, "sysfs", true, "prev=" + prev + ",restore=" + restoreVal);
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

    private StateResult tryEnableFrameworkBrightness(boolean preserveExistingSaved) {
        try {
            String prev = runCommandStdout("cmd", "display", "get-brightness").trim();
            if (prev.isEmpty()) {
                return null;
            }
            // Validate numeric float output
            Float.parseFloat(prev);
            String restoreVal;
            if (isPositiveFloatString(prev) && !(preserveExistingSaved && isPositiveFloatString(savedFrameworkBrightness))) {
                restoreVal = prev;
            } else if (isPositiveFloatString(savedFrameworkBrightness)) {
                restoreVal = savedFrameworkBrightness;
            } else {
                restoreVal = FALLBACK_FRAMEWORK_RESTORE_VALUE;
            }
            int rc = runCommandExit("cmd", "display", "set-brightness", "0");
            if (rc != 0) {
                return null;
            }
            String appliedFloor = runCommandStdout("cmd", "display", "get-brightness").trim();
            if (isNonNegativeFloatString(appliedFloor)) {
                appliedFrameworkOffBrightness = appliedFloor;
            } else {
                appliedFrameworkOffBrightness = "0.001";
            }
            savedFrameworkBrightness = restoreVal;
            isOff = true;
            activeMethod = "framework-brightness";
            Remote15Daemon.log("Pseudo-off enabled via cmd display set-brightness (cur=" + prev
                    + " restore=" + restoreVal + " -> 0, floor=" + appliedFrameworkOffBrightness + ")");
            return new StateResult(true, "framework-brightness", true, "prev=" + prev + ",restore=" + restoreVal);
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: framework brightness fallback failed: " + t);
            return null;
        }
    }

    private StateResult restoreInternal() {
        if (!isOff) {
            persistStateLocked();
            return new StateResult(false, activeMethod, true, "already-on");
        }
        String method = activeMethod;
        boolean ok = false;
        String detail = "";
        try {
            if ("sysfs".equals(method)) {
                File node = savedSysfsFile != null ? savedSysfsFile : findWritableBacklightNode();
                String restoreVal = isPositiveIntegerString(savedSysfsValue) ? savedSysfsValue : FALLBACK_SYSFS_RESTORE_VALUE;
                if (node != null) {
                    writeTextFile(node, restoreVal + "\n");
                    ok = true;
                    detail = "restored=" + restoreVal;
                    Remote15Daemon.log("Pseudo-off restored via sysfs (" + node.getPath() + " -> " + restoreVal + ")");
                }
            } else if ("power-mode".equals(method)) {
                IBinder token = savedDisplayToken != null ? savedDisplayToken : resolvePrimaryDisplayToken();
                Method setPower = setDisplayPowerModeMethod;
                if (setPower == null && token != null) {
                    Class<?> scClass = Class.forName("android.view.SurfaceControl");
                    setPower = scClass.getMethod("setDisplayPowerMode", IBinder.class, int.class);
                }
                if (token != null && setPower != null) {
                    setPower.invoke(null, token, POWER_MODE_NORMAL);
                    ok = true;
                    detail = "POWER_MODE_NORMAL";
                    Remote15Daemon.log("Pseudo-off restored via SurfaceControl.setDisplayPowerMode(NORMAL)");
                }
            } else if ("framework-brightness".equals(method)) {
                String restoreVal = isPositiveFloatString(savedFrameworkBrightness)
                        ? savedFrameworkBrightness
                        : FALLBACK_FRAMEWORK_RESTORE_VALUE;
                int rc = runCommandExit("cmd", "display", "set-brightness", restoreVal);
                ok = (rc == 0);
                detail = "restored=" + restoreVal;
                Remote15Daemon.log("Pseudo-off restored via cmd display set-brightness -> " + restoreVal + " rc=" + rc);
            }
        } catch (Throwable t) {
            detail = "restore error: " + t.getMessage();
            Remote15Daemon.log("WARN: pseudo-off restore failed: " + t);
        } finally {
            clearOffStateLocked();
            persistStateLocked();
        }
        return new StateResult(false, method, ok, detail);
    }

    private void clearOffStateLocked() {
        isOff = false;
        activeMethod = "none";
        savedDisplayToken = null;
        setDisplayPowerModeMethod = null;
    }

    private void persistStateLocked() {
        try {
            JSONObject obj = new JSONObject();
            obj.put("off", isOff);
            obj.put("method", activeMethod);
            if (savedSysfsFile != null) {
                obj.put("sysfsPath", savedSysfsFile.getPath());
            }
            if (isPositiveIntegerString(savedSysfsValue)) {
                obj.put("savedSysfsValue", savedSysfsValue);
            }
            if (isPositiveFloatString(savedFrameworkBrightness)) {
                obj.put("savedFrameworkBrightness", savedFrameworkBrightness);
            }
            if (isNonNegativeFloatString(appliedFrameworkOffBrightness)) {
                obj.put("appliedFrameworkOffBrightness", appliedFrameworkOffBrightness);
            }
            obj.put("updatedAtMs", System.currentTimeMillis());

            File parent = stateFile.getParentFile();
            if (parent != null && !parent.exists()) {
                parent.mkdirs();
            }
            File tmp = new File(stateFile.getPath() + ".tmp");
            writeTextFile(tmp, obj.toString() + "\n");
            if (!tmp.renameTo(stateFile)) {
                writeTextFile(stateFile, obj.toString() + "\n");
                tmp.delete();
            }
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: Failed to persist pseudo-off state to " + stateFile + ": " + t);
        }
    }

    private static boolean isPositiveIntegerString(String s) {
        if (s == null || s.isEmpty()) return false;
        try {
            return Integer.parseInt(s.trim()) > 0;
        } catch (NumberFormatException e) {
            return false;
        }
    }

    private static boolean isPositiveFloatString(String s) {
        if (s == null || s.isEmpty()) return false;
        try {
            float v = Float.parseFloat(s.trim());
            return !Float.isNaN(v) && !Float.isInfinite(v) && v > 0.00001f;
        } catch (NumberFormatException e) {
            return false;
        }
    }

    private static boolean isNonNegativeFloatString(String s) {
        if (s == null || s.isEmpty()) return false;
        try {
            float v = Float.parseFloat(s.trim());
            return !Float.isNaN(v) && !Float.isInfinite(v) && v >= 0.0f;
        } catch (NumberFormatException e) {
            return false;
        }
    }

    private static Float tryReadFrameworkBrightnessPercentage() {
        try {
            String out = runCommandStdout("cmd", "display", "get-brightness", "--unit", "percentage").trim();
            if (isNonNegativeFloatString(out)) {
                return Float.parseFloat(out);
            }
        } catch (Throwable ignored) {}
        return null;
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

    private static String readTextFile(File f, int maxBytes) throws Exception {
        byte[] buf = new byte[maxBytes];
        try (FileInputStream fis = new FileInputStream(f)) {
            int total = 0;
            while (total < buf.length) {
                int n = fis.read(buf, total, buf.length - total);
                if (n <= 0) break;
                total += n;
            }
            return total > 0 ? new String(buf, 0, total, StandardCharsets.UTF_8) : "";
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
