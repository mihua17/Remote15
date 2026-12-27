package com.dandan.remote15.daemon;

import android.content.ClipData;
import android.os.IBinder;
import android.os.Process;

import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;

/**
 * Reads and writes Android system clipboard via hidden IClipboard service.
 * Adapts across Android 10-17 method signatures and uid=2000 (shell) / uid=0 (root) identities.
 * Gracefully reports errors if Android 10+ background clipboard read restrictions block access.
 */
public final class ClipboardHelper {
    public static final class ClipboardResult {
        public final boolean ok;
        public final String text;
        public final String detail;

        public ClipboardResult(boolean ok, String text, String detail) {
            this.ok = ok;
            this.text = text;
            this.detail = detail;
        }
    }

    private final Object iClipboard;
    private final String[] candidatePackages;

    public ClipboardHelper() {
        Object svc = null;
        try {
            Class<?> sm = Class.forName("android.os.ServiceManager");
            IBinder binder = (IBinder) sm.getMethod("getService", String.class).invoke(null, "clipboard");
            if (binder != null) {
                Class<?> stub = Class.forName("android.content.IClipboard$Stub");
                svc = stub.getMethod("asInterface", IBinder.class).invoke(null, binder);
            }
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: IClipboard init failed: " + t);
        }
        this.iClipboard = svc;
        if (Process.myUid() == 0) {
            this.candidatePackages = new String[]{"com.android.shell", "android", "root", null};
        } else {
            this.candidatePackages = new String[]{"com.android.shell", null};
        }
    }

    public synchronized ClipboardResult getClipboardText() {
        if (iClipboard == null) {
            return new ClipboardResult(false, "", "IClipboard unavailable");
        }
        Throwable lastErr = null;
        for (String pkg : candidatePackages) {
            try {
                ClipData clip = invokeGetPrimaryClip(pkg);
                if (clip == null || clip.getItemCount() == 0) {
                    return new ClipboardResult(true, "", "empty");
                }
                CharSequence cs = clip.getItemAt(0).getText();
                String text = cs != null ? cs.toString() : "";
                return new ClipboardResult(true, text, text.isEmpty() ? "empty" : "ok");
            } catch (Throwable t) {
                lastErr = unwrap(t);
            }
        }
        String reason = lastErr != null
                ? (lastErr.getClass().getSimpleName() + ": " + lastErr.getMessage())
                : "blocked";
        Remote15Daemon.log("WARN: getClipboardText failed: " + reason);
        return new ClipboardResult(false, "", reason);
    }

    public synchronized ClipboardResult setClipboardText(String text) {
        if (iClipboard == null) {
            return new ClipboardResult(false, "", "IClipboard unavailable");
        }
        String safeText = text != null ? text : "";
        ClipData clip = ClipData.newPlainText("yueyao", safeText);
        Throwable lastErr = null;
        for (String pkg : candidatePackages) {
            try {
                invokeSetPrimaryClip(clip, pkg);
                return new ClipboardResult(true, safeText, "ok");
            } catch (Throwable t) {
                lastErr = unwrap(t);
            }
        }
        String reason = lastErr != null
                ? (lastErr.getClass().getSimpleName() + ": " + lastErr.getMessage())
                : "set failed";
        Remote15Daemon.log("WARN: setClipboardText failed: " + reason);
        return new ClipboardResult(false, "", reason);
    }

    public synchronized boolean clearClipboard() {
        if (iClipboard == null) {
            return false;
        }
        for (String pkg : candidatePackages) {
            try {
                invokeClearPrimaryClip(pkg);
                return true;
            } catch (Throwable ignored) {}
        }
        return false;
    }

    private ClipData invokeGetPrimaryClip(String pkg) throws Exception {
        Class<?> cls = iClipboard.getClass();
        // Android 14-17: getPrimaryClip(String pkg, String attributionTag, int userId, int deviceId)
        try {
            Method m = cls.getMethod("getPrimaryClip", String.class, String.class, int.class, int.class);
            return (ClipData) m.invoke(iClipboard, pkg, null, 0, 0);
        } catch (NoSuchMethodException ignored) {}
        // Android 12-13: getPrimaryClip(String pkg, String attributionTag, int userId)
        try {
            Method m = cls.getMethod("getPrimaryClip", String.class, String.class, int.class);
            return (ClipData) m.invoke(iClipboard, pkg, null, 0);
        } catch (NoSuchMethodException ignored) {}
        // Android 10-11: getPrimaryClip(String pkg, int userId)
        try {
            Method m = cls.getMethod("getPrimaryClip", String.class, int.class);
            return (ClipData) m.invoke(iClipboard, pkg, 0);
        } catch (NoSuchMethodException ignored) {}
        Method m = cls.getMethod("getPrimaryClip", String.class);
        return (ClipData) m.invoke(iClipboard, pkg);
    }

    private void invokeSetPrimaryClip(ClipData clip, String pkg) throws Exception {
        Class<?> cls = iClipboard.getClass();
        // Android 14-17: setPrimaryClip(ClipData, String pkg, String attributionTag, int userId, int deviceId)
        try {
            Method m = cls.getMethod("setPrimaryClip", ClipData.class, String.class, String.class, int.class, int.class);
            m.invoke(iClipboard, clip, pkg, null, 0, 0);
            return;
        } catch (NoSuchMethodException ignored) {}
        // Android 12-13: setPrimaryClip(ClipData, String pkg, String attributionTag, int userId)
        try {
            Method m = cls.getMethod("setPrimaryClip", ClipData.class, String.class, String.class, int.class);
            m.invoke(iClipboard, clip, pkg, null, 0);
            return;
        } catch (NoSuchMethodException ignored) {}
        // Android 10-11: setPrimaryClip(ClipData, String pkg, int userId)
        try {
            Method m = cls.getMethod("setPrimaryClip", ClipData.class, String.class, int.class);
            m.invoke(iClipboard, clip, pkg, 0);
            return;
        } catch (NoSuchMethodException ignored) {}
        Method m = cls.getMethod("setPrimaryClip", ClipData.class, String.class);
        m.invoke(iClipboard, clip, pkg);
    }

    private void invokeClearPrimaryClip(String pkg) throws Exception {
        Class<?> cls = iClipboard.getClass();
        try {
            Method m = cls.getMethod("clearPrimaryClip", String.class, String.class, int.class, int.class);
            m.invoke(iClipboard, pkg, null, 0, 0);
            return;
        } catch (NoSuchMethodException ignored) {}
        try {
            Method m = cls.getMethod("clearPrimaryClip", String.class, String.class, int.class);
            m.invoke(iClipboard, pkg, null, 0);
            return;
        } catch (NoSuchMethodException ignored) {}
        Method m = cls.getMethod("clearPrimaryClip", String.class, int.class);
        m.invoke(iClipboard, pkg, 0);
    }

    private static Throwable unwrap(Throwable t) {
        if (t instanceof InvocationTargetException && t.getCause() != null) {
            return t.getCause();
        }
        return t;
    }
}
