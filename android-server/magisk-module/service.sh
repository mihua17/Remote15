#!/system/bin/sh
# Remote15 开机自启（骨架，未部署）。部署前必须：
# 1. 生成随机 token 存入本目录 token.txt（chmod 600），iPhone 端配对填入
# 2. 防火墙只放行局域网/Tailscale 来源到 28183，绝不公网开放
# 3. 与 muse-adb 模块的防火墙规则合并审查，避免互相覆盖
MODDIR=${0%/*}
# TODO(Phase1): 等待网络就绪后拉起守护进程，并写日志到 $MODDIR/remote15.log
# app_process / am startservice 拉起方式在 Phase 0 验证后定稿
