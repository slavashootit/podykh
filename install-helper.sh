#!/bin/sh
# Installs the Vitrets fan helper as a LaunchDaemon (root). Run with admin rights:
#   install-helper.sh <path to Подих.app> <user home>
# Undo: uninstall-helper.sh (or the «Прибрати помічника» button).
set -e
APP="$1"; USER_HOME="$2"
LABEL=ua.slava.vitrets.helper
BIN=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist
[ -x "$APP/Contents/Resources/VitretsHelper" ] || { echo "helper binary missing" >&2; exit 1; }
[ -d "$USER_HOME" ] || { echo "bad home" >&2; exit 1; }
launchctl bootout system/$LABEL 2>/dev/null || true
# bootout is asynchronous: wait until the old helper (which hands the fans back on exit) is gone
i=0; while launchctl print system/$LABEL >/dev/null 2>&1 && [ $i -lt 50 ]; do sleep 0.2; i=$((i+1)); done
mkdir -p /Library/PrivilegedHelperTools
install -o root -g wheel -m 755 "$APP/Contents/Resources/VitretsHelper" "$BIN"
mkdir -p "/Library/Application Support/Vitrets"
chown root:wheel "/Library/Application Support/Vitrets"
chmod 755 "/Library/Application Support/Vitrets"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string><string>--home</string><string>$USER_HOME</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PL
chown root:wheel "$PLIST"; chmod 644 "$PLIST"
for try in 1 2 3 4 5; do
  launchctl bootstrap system "$PLIST" 2>/dev/null && { echo installed; exit 0; }
  launchctl print system/$LABEL >/dev/null 2>&1 && { echo installed; exit 0; }
  sleep 1
done
echo "bootstrap failed" >&2; exit 1
