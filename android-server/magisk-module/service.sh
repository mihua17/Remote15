#!/system/bin/sh
# Remote15 (月遥) KernelSU / Magisk 开机自启守护服务（不改动任何防火墙规则）
# - Token 固定从 /data/local/tmp/remote15-token 读取（权限 600，绝不硬编码）
# - 优先使用模块内置 remote15-daemon.jar，降级使用 /data/local/tmp/remote15-daemon.jar
# - Watchdog 循环在进程异常退出后 3 秒自动拉起

MODDIR=${0%/*}
TOKEN_FILE="/data/local/tmp/remote15-token"
PORT="28183"
LOG_FILE="/data/local/tmp/remote15.log"
PID_FILE="/data/local/tmp/remote15.pid"
WATCHDOG_PID_FILE="/data/local/tmp/remote15-watchdog.pid"

log_msg() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [remote15-service] $1" >> "$LOG_FILE"
}

run_watchdog() {
    # Wait for Android boot_completed (up to 120s)
    tries=0
    while [ "$(getprop sys.boot_completed)" != "1" ] && [ "$tries" -lt 60 ]; do
        sleep 2
        tries=$((tries + 1))
    done
    sleep 5

    # Stop any previous watchdog instance
    if [ -f "$WATCHDOG_PID_FILE" ]; then
        OLD_WD=$(cat "$WATCHDOG_PID_FILE" 2>/dev/null)
        if [ -n "$OLD_WD" ] && [ "$OLD_WD" != "$$" ]; then
            kill "$OLD_WD" 2>/dev/null || true
        fi
    fi
    echo "$$" > "$WATCHDOG_PID_FILE"
    log_msg "Watchdog started (pid=$$, moddir=$MODDIR)"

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

        if [ ! -f "$TOKEN_FILE" ] || [ ! -s "$TOKEN_FILE" ]; then
            log_msg "WARN: token file missing or empty ($TOKEN_FILE); retrying in 10s"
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

        log_msg "Launching Remote15Daemon (jar=$JAR port=$PORT)"
        app_process -Djava.class.path="$JAR" / com.dandan.remote15.daemon.Remote15Daemon "$TOKEN_FILE" "$PORT" >> "$LOG_FILE" 2>&1 &
        CHILD_PID=$!
        echo "$CHILD_PID" > "$PID_FILE"
        wait "$CHILD_PID"
        EXIT_CODE=$?
        log_msg "Remote15Daemon exited (code=$EXIT_CODE); restarting in 3s"
        sleep 3
    done
}

# Run watchdog detached so late_start service.sh returns immediately
run_watchdog </dev/null >/dev/null 2>&1 &
