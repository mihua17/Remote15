#!/system/bin/sh
# Remote15 (月遥 YueYao) KernelSU / Magisk 开机自启守护服务（不改动任何防火墙规则）
# BFU (Before First Unlock) 就绪设计（v1.1.0+）：
# - 全程仅使用设备加密/未加密 root 路径（/data/adb/remote15、$MODDIR、/data/local/tmp），
#   不访问任何 CE 存储（/sdcard、/data/media、/data/user/0），首次解锁前即可启动。
# - Token 主路径：/data/adb/remote15/token（目录 700、文件 600，root:root，绝不打印内容）。
# - 兼容旧安装：若主路径不存在而旧路径 /data/local/tmp/remote15-token 存在，自动静默迁移。
# - 优先使用模块内置 remote15-daemon.jar，降级使用 /data/local/tmp/remote15-daemon.jar。
# - Watchdog 循环在进程异常退出后 3 秒自动拉起。

MODDIR=${0%/*}
TOKEN_DIR="/data/adb/remote15"
BFU_TOKEN_FILE="$TOKEN_DIR/token"
LEGACY_TOKEN_FILE="/data/local/tmp/remote15-token"
PORT="28183"
LOG_FILE="/data/local/tmp/remote15.log"
PID_FILE="/data/local/tmp/remote15.pid"
WATCHDOG_PID_FILE="/data/local/tmp/remote15-watchdog.pid"

# Ensure BFU root-only directory exists even if /data/local/tmp is not ready yet
mkdir -p "$TOKEN_DIR" 2>/dev/null
chown 0:0 "$TOKEN_DIR" 2>/dev/null
chmod 700 "$TOKEN_DIR" 2>/dev/null

if [ ! -d "/data/local/tmp" ]; then
    LOG_FILE="$TOKEN_DIR/remote15.log"
    PID_FILE="$TOKEN_DIR/remote15.pid"
    WATCHDOG_PID_FILE="$TOKEN_DIR/remote15-watchdog.pid"
fi

log_msg() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [remote15-service] $1" >> "$LOG_FILE"
}

resolve_token_file() {
    mkdir -p "$TOKEN_DIR" 2>/dev/null
    chown 0:0 "$TOKEN_DIR" 2>/dev/null
    chmod 700 "$TOKEN_DIR" 2>/dev/null

    # Auto-migrate from legacy path if BFU token is missing/empty (never logs token contents)
    if [ ! -s "$BFU_TOKEN_FILE" ] && [ -s "$LEGACY_TOKEN_FILE" ]; then
        if cp "$LEGACY_TOKEN_FILE" "$BFU_TOKEN_FILE" 2>/dev/null; then
            chown 0:0 "$BFU_TOKEN_FILE" 2>/dev/null
            chmod 600 "$BFU_TOKEN_FILE" 2>/dev/null
            log_msg "Migrated legacy token to BFU root-only path ($BFU_TOKEN_FILE, mode 600)"
        else
            log_msg "WARN: Failed to migrate legacy token to $BFU_TOKEN_FILE; using legacy fallback"
        fi
    fi

    if [ -s "$BFU_TOKEN_FILE" ]; then
        chown 0:0 "$BFU_TOKEN_FILE" 2>/dev/null
        chmod 600 "$BFU_TOKEN_FILE" 2>/dev/null
        echo "$BFU_TOKEN_FILE"
        return 0
    fi

    if [ -s "$LEGACY_TOKEN_FILE" ]; then
        echo "$LEGACY_TOKEN_FILE"
        return 0
    fi

    echo ""
    return 1
}

run_watchdog() {
    # Wait for Android sys.boot_completed=1 (fires during BFU on lockscreen, BEFORE user CE unlock)
    tries=0
    while [ "$(getprop sys.boot_completed)" != "1" ] && [ "$tries" -lt 60 ]; do
        sleep 2
        tries=$((tries + 1))
    done
    sleep 3

    # Stop any previous watchdog instance
    if [ -f "$WATCHDOG_PID_FILE" ]; then
        OLD_WD=$(cat "$WATCHDOG_PID_FILE" 2>/dev/null)
        if [ -n "$OLD_WD" ] && [ "$OLD_WD" != "$$" ]; then
            kill "$OLD_WD" 2>/dev/null || true
        fi
    fi
    echo "$$" > "$WATCHDOG_PID_FILE"
    CE_STATE=$(getprop sys.user.0.ce_available 2>/dev/null)
    log_msg "Watchdog started (pid=$$, moddir=$MODDIR, ce_available=${CE_STATE:-false})"

    while true; do
        JAR="$MODDIR/remote15-daemon.jar"
        if [ ! -f "$JAR" ]; then
            JAR="/data/local/tmp/remote15-daemon.jar"
        fi

        if [ ! -f "$JAR" ]; then
            log_msg "WARN: daemon jar not found at $MODDIR or /data/local/tmp; retrying in 10s"
            sleep 10
            continue
        fi

        ACTIVE_TOKEN=$(resolve_token_file)
        if [ -z "$ACTIVE_TOKEN" ] || [ ! -s "$ACTIVE_TOKEN" ]; then
            log_msg "WARN: token file missing or empty ($BFU_TOKEN_FILE / $LEGACY_TOKEN_FILE); retrying in 10s"
            sleep 10
            continue
        fi

        # Prevent unbounded log growth (>1MB -> keep tail)
        if [ -f "$LOG_FILE" ]; then
            LOG_SIZE=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
            if [ "$LOG_SIZE" -gt 1048576 ]; then
                tail -n 200 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null && mv "${LOG_FILE}.tmp" "$LOG_FILE"
            fi
        fi

        log_msg "Launching Remote15Daemon (jar=$JAR tokenPath=$ACTIVE_TOKEN port=$PORT)"
        app_process -Djava.class.path="$JAR" / com.dandan.remote15.daemon.Remote15Daemon "$ACTIVE_TOKEN" "$PORT" >> "$LOG_FILE" 2>&1 &
        CHILD_PID=$!
        echo "$CHILD_PID" > "$PID_FILE"
        wait "$CHILD_PID"
        EXIT_CODE=$?
        log_msg "Remote15Daemon exited (code=$EXIT_CODE); restarting in 3s"
        sleep 3
    done
}

# Run watchdog detached so late_start service.sh returns immediately (BFU-safe)
run_watchdog </dev/null >/dev/null 2>&1 &
