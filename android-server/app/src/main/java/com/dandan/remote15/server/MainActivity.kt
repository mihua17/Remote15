package com.dandan.remote15.server

import android.app.Activity
import android.os.Bundle
import android.widget.TextView

/** 配置页骨架：Phase 2 显示配对二维码、token 重置、服务状态。 */
class MainActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(TextView(this).apply {
            text = "Remote15 Server（骨架）\n端口 ${Protocol.PORT}，守护进程由 KernelSU 模块拉起。"
            textSize = 16f
            setPadding(48, 48, 48, 48)
        })
    }
}
