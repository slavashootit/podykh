#!/bin/sh
# Removes the Vitrets fan helper. Stopping it hands the fans back to macOS first.
LABEL=ua.slava.vitrets.helper
launchctl bootout system/$LABEL 2>/dev/null || true
sleep 1
rm -f /Library/LaunchDaemons/$LABEL.plist /Library/PrivilegedHelperTools/$LABEL
rm -rf "/Library/Application Support/Vitrets"
rm -f /var/run/ua.slava.vitrets.active
echo removed
