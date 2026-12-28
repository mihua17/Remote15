#!/system/bin/sh
# Remote15 (月遥 YueYao) KernelSU / Magisk module install hook (customize.sh)
# Migrates legacy token from /data/local/tmp/remote15-token to BFU-readable,
# device-encrypted / root-only /data/adb/remote15/token (mode 600 root:root).
# NEVER prints token contents.

TOKEN_DIR="/data/adb/remote15"
BFU_TOKEN_FILE="$TOKEN_DIR/token"
LEGACY_TOKEN_FILE="/data/local/tmp/remote15-token"

ui_print "- Installing 月遥 YueYao Server v1.1.0 (BFU lock-screen + file transfer)"

mkdir -p "$TOKEN_DIR" 2>/dev/null
chown 0:0 "$TOKEN_DIR" 2>/dev/null
chmod 700 "$TOKEN_DIR" 2>/dev/null

if [ -s "$BFU_TOKEN_FILE" ]; then
    chown 0:0 "$BFU_TOKEN_FILE" 2>/dev/null
    chmod 600 "$BFU_TOKEN_FILE" 2>/dev/null
    ui_print "- Existing BFU token verified at $BFU_TOKEN_FILE (mode 600, root-only)"
elif [ -s "$LEGACY_TOKEN_FILE" ]; then
    cp "$LEGACY_TOKEN_FILE" "$BFU_TOKEN_FILE" 2>/dev/null
    if [ -s "$BFU_TOKEN_FILE" ]; then
        chown 0:0 "$BFU_TOKEN_FILE" 2>/dev/null
        chmod 600 "$BFU_TOKEN_FILE" 2>/dev/null
        ui_print "- Migrated token to BFU root-only path $BFU_TOKEN_FILE (mode 600)"
    else
        ui_print "! WARN: Could not copy legacy token; service.sh will retry on boot"
    fi
else
    ui_print "! NOTE: No token found yet. Write your pairing token to:"
    ui_print "    $BFU_TOKEN_FILE (chmod 600, root-only)"
    ui_print "  (Legacy $LEGACY_TOKEN_FILE is also auto-migrated on boot.)"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
