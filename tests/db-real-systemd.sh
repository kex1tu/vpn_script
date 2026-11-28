#!/usr/bin/env bash
set -Eeuo pipefail
LIB_DIR=/usr/local/lib/vpn-script
STATE_DIR=/var/lib/vpn-script-db-qa
source "$LIB_DIR/deployment.sh"

case "$1" in
    prepare)
        deployment_lock
        cat > /etc/systemd/system/x-ui.service <<'EOF'
[Unit]
Description=VPN database startup guard fixture
[Service]
ExecStart=/usr/local/x-ui/x-ui
[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        python3 "$LIB_DIR/panel_db.py" target
        systemctl set-environment XUI_DB_FOLDER=/tmp/qa-foreign-db
        if python3 "$LIB_DIR/panel_db.py" target; then
            printf 'Accepted an alternative DB in the manager environment\n' >&2
            exit 1
        fi
        systemctl unset-environment XUI_DB_FOLDER
        install -d -m 755 "$(dirname "$PANEL_GUARD")"
        printf '[Service]\nEnvironment=XUI_DB_TYPE=postgres\n' > "$(dirname "$PANEL_GUARD")/qa-db-target.conf"
        systemctl daemon-reload
        if python3 "$LIB_DIR/panel_db.py" target; then
            printf 'Accepted a PostgreSQL override\n' >&2
            exit 1
        fi
        rm -f -- "$(dirname "$PANEL_GUARD")/qa-db-target.conf"
        sed -i 's@ExecStart=.*@ExecStart=/bin/sleep infinity@' /etc/systemd/system/x-ui.service
        systemctl daemon-reload
        deployment_block_panel
        systemctl enable x-ui.service
        systemctl start x-ui.service
        if systemctl is-active --quiet x-ui.service; then exit 1; fi
        deployment_install_pruner
        systemctl stop "${BACKUP_TIMER##*/}"
        ;;
    recovered)
        deployment_lock
        [[ -e "$STATE_DIR/panel-start-blocked" ]]
        if systemctl is-active --quiet x-ui.service; then exit 1; fi
        deployment_release_panel
        systemctl start x-ui.service
        systemctl is-active --quiet x-ui.service
        systemctl stop x-ui.service
        state="$STATE_DIR/transaction.expired"
        mkdir "$state"
        printf '1\n' > "$state/version"
        printf 'complete\n' > "$state/phase"
        touch -d '8 days ago' "$state/phase"
        exec 9>&-
        systemctl start "${BACKUP_SERVICE##*/}"
        [[ ! -e "$state" ]]
        printf 'PASS Persistent SQLite start guard and systemd retention worker\n'
        ;;
    *) exit 2 ;;
esac
