#!/bin/bash
set -uo pipefail
export HOME=/root
WEBHOOK="${HA_WEBHOOK_URL:?HA_WEBHOOK_URL not set, see /etc/ansible-update.env}"
MAIL_TO="${MAIL_TO:-}"
LOG=$(mktemp)
trap 'rm -f "$LOG"' EXIT
START=$(date '+%d.%m.%Y %H:%M:%S')

cd /root/ansible-prometheus
if git pull --ff-only >"$LOG" 2>&1 && ansible-playbook -i inventory/hosts.yml update.yml >>"$LOG" 2>&1; then
  STATUS=ok
else
  STATUS=failed
fi
END=$(date '+%d.%m.%Y %H:%M:%S')

SUMMARY=$( {
  grep -E '"msg": "(Reboot required|Manual update)' "$LOG" | sed 's/.*"msg": "//; s/"$//'
  sed -n '/PLAY RECAP/,$p' "$LOG" | grep -E 'failed=[1-9]|unreachable=[1-9]' | awk '{print $1 " fehlgeschlagen"}'
} | sort -u )

if [ -n "$MAIL_TO" ]; then
  {
    printf 'To: %s\n' "$MAIL_TO"
    printf 'Subject: [ansible] update %s (%s)\n' "$STATUS" "${START%% *}"
    printf 'MIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n'
    printf '%s ### START ###\n%s #### END ###\n\nSTATUS: %s\n' "$START" "$END" "$STATUS"
    if [ -n "$SUMMARY" ]; then
      printf '\nSUMMARY:\n\n%s\n' "$SUMMARY"
    fi
    printf '\nDETAILS:\n\n'
    cat "$LOG"
  } | msmtp -t || echo "Sending mail to $MAIL_TO failed, see /var/log/msmtp.log" >&2
fi

python3 - "$STATUS" "$SUMMARY" "$WEBHOOK" <<'PY'
import json, sys, urllib.request
status, summary, url = sys.argv[1:4]
req = urllib.request.Request(url, data=json.dumps({"status": status, "summary": summary}).encode(), headers={"Content-Type": "application/json"})
urllib.request.urlopen(req, timeout=10)
PY

cat "$LOG"
[ "$STATUS" = ok ]
