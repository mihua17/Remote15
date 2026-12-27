package com.dandan.remote15.server

/**
 * 输入注入。Phase 0 实测二选一：
 * A. InputManager.injectInputEvent（scrcpy 同款，需系统级权限）
 * B. uinput 虚拟触摸设备（真多点）
 * 文字走 commit-text 整段上屏，不模拟逐键拼音（--prefer-text 经验）。
 * 红线：锁屏状态不注入、不绕锁；同一时间只允许一个操作者。
 */
class ControlInjector {
    fun touch(action: Int, pointerId: Int, x: Float, y: Float) {
        // TODO(Phase0/1)
    }
    fun key(keyCode: Int, down: Boolean) { /* TODO */ }
    fun commitText(text: String) { /* TODO */ }
}
