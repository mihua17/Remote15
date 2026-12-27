package com.dandan.remote15.daemon;

import android.content.AttributionSource;
import android.content.Context;
import android.content.ContextWrapper;
import android.os.Build;
import android.os.Process;

/**
 * Minimal ContextWrapper presenting shell ("com.android.shell") identity and AttributionSource
 * so Android 12+ AudioRecord.Builder.setContext(...) succeeds under app_process.
 */
public final class FakeShellContext extends ContextWrapper {
    public static final String SHELL_PACKAGE = "com.android.shell";

    public FakeShellContext() {
        super(null);
    }

    @Override
    public String getPackageName() {
        return SHELL_PACKAGE;
    }

    @Override
    public String getOpPackageName() {
        return SHELL_PACKAGE;
    }

    @Override
    public String getAttributionTag() {
        return null;
    }

    @Override
    public Context getApplicationContext() {
        return this;
    }

    @Override
    public int getDeviceId() {
        return 0;
    }

    @Override
    public AttributionSource getAttributionSource() {
        if (Build.VERSION.SDK_INT >= 31) {
            return new AttributionSource.Builder(Process.myUid())
                    .setPackageName(SHELL_PACKAGE)
                    .setPid(Process.myPid())
                    .build();
        }
        return super.getAttributionSource();
    }
}
