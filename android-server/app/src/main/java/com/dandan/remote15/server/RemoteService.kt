package com.dandan.remote15.server

import android.app.Service
import android.content.Intent
import android.os.IBinder

/** 前台服务骨架：保活 + 拉起 SessionServer。token 从模块目录读取（root 可读，绝不硬编码）。 */
class RemoteService : Service() {
    private var server: SessionServer? = null
    override fun onBind(intent: Intent?): IBinder? = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // TODO(Phase1): 读 token 文件 -> SessionServer(token).start() -> 前台通知
        return START_STICKY
    }
    override fun onDestroy() { server?.stop(); super.onDestroy() }
}
