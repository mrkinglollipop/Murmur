#!/usr/bin/env bash
# Only for disposable GitHub-hosted macOS 27 guests. This image preconfigures
# TCC through its databases; do not change SIP or permissions on a real Mac.
# GitHub runner image source (xcode-27-arm64/20261216.0451):
# images/macos/scripts/build/configure-tccdb-macos-27.sh
set -euo pipefail
[[ ${RUNNER_ENVIRONMENT:-} == github-hosted && "$(sw_vers -productVersion)" == 27.* ]]

system_db='/Library/Application Support/com.apple.TCC/TCC.db'
protected_system='/private/var/containers/Data/ProtectedSystem'
user_db=$(sudo -n find "$protected_system" -mindepth 6 -maxdepth 6 -type f \
    -path '*/Data/Library/Application Support/com.apple.TCC/TCC.db' -print)
if [[ "$user_db" == *$'\n'* ]]; then
    user_db=$(sudo -n lsof -c tccd -Fn | sed -n 's/^n//p' |
        grep '/ProtectedSystem/.*/com\.apple\.TCC/TCC\.db$' | sort -u || true)
fi
if [[ -z "$user_db" || "$user_db" == *$'\n'* ]]; then
    echo "::error::Unable to identify the active macOS 27 user privacy database."
    exit 1
fi
sudo -n test -f "$system_db"

grant() {
    local db=$1 service=$2 bundle=$3
    sudo -n /usr/bin/sqlite3 -bail "$db" "
        INSERT OR REPLACE INTO access
        (service, client, client_type, auth_value, auth_reason, auth_version,
         indirect_object_identifier, flags, last_modified, pid, pid_version,
         boot_uuid, last_reminded)
        VALUES('kTCCService$service', '$bundle', 0, 2, 4, 1,
               'UNUSED', 0, strftime('%s','now'), NULL, NULL, 'UNUSED', strftime('%s','now'));
    "
    echo "Provisioned $service for $bundle"
}
grant "$user_db" Microphone com.matt.voice-dictation
grant "$system_db" Accessibility com.matt.voice-dictation
grant "$system_db" ListenEvent com.matt.voice-dictation
grant "$system_db" PostEvent com.matt.voice-dictation
grant "$system_db" Accessibility org.murmur.ci.live-dictation
grant "$system_db" PostEvent org.murmur.ci.live-dictation
