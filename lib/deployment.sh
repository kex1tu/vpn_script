#!/usr/bin/env bash

STATE_DIR=${STATE_DIR:-/var/lib/vpn-script}
DEPLOYMENT=""
PANEL_GUARD=/etc/systemd/system/x-ui.service.d/vpn-script-db.conf
BACKUP_SERVICE=/etc/systemd/system/vpn-script-db-prune.service
BACKUP_TIMER=/etc/systemd/system/vpn-script-db-prune.timer

deployment_error() {
    printf 'vpn-script: %s\n' "$*" >&2
    return 1
}

deployment_lock() {
    if [[ -L "$STATE_DIR" ]]; then
        deployment_error "State directory is a symbolic link"
        return 1
    fi
    install -d -m 700 "$STATE_DIR" || return 1
    if [[ ! -O "$STATE_DIR" || -L "$STATE_DIR/lock" ||
          ( -e "$STATE_DIR/lock" && ( ! -f "$STATE_DIR/lock" || ! -O "$STATE_DIR/lock" ) ) ]]; then
        deployment_error "Invalid deployment lock file"
        return 1
    fi
    exec 9>>"$STATE_DIR/lock"
    flock -n 9 || deployment_error "Another VPN operation is active"
}

deployment_active() {
    local id
    [[ -f "$STATE_DIR/active" && ! -L "$STATE_DIR/active" ]] || return 1
    read -r id < "$STATE_DIR/active" || return 1
    [[ "$id" =~ ^transaction\.[a-zA-Z0-9]+$ ]] || return 2
    [[ -d "$STATE_DIR/$id" && ! -L "$STATE_DIR/$id" ]] || return 2
    printf '%s/%s\n' "$STATE_DIR" "$id"
}

deployment_phase() {
    local state="$1" phase="$2"
    printf '%s\n' "$phase" > "$state/phase.new" &&
        mv -fT -- "$state/phase.new" "$state/phase" && sync -f "$state"
}

deployment_read_phase() {
    local state="$1" phase
    if [[ ! -e "$state/version" && ! -L "$state/version" && ! -e "$state/phase" && ! -L "$state/phase" ]]; then
        if [[ -f "$state/database-write" && ! -L "$state/database-write" ]]; then
            printf 'legacy-written\n'
            return
        fi
        if [[ ! -e "$state/database-write" && ! -L "$state/database-write" ]]; then
            printf 'legacy\n'
            return
        fi
    fi
    [[ -f "$state/version" && ! -L "$state/version" && "$(< "$state/version")" == 1 &&
       -f "$state/phase" && ! -L "$state/phase" ]] || return 1
    phase=$(< "$state/phase") || return 1
    case "$phase" in
        preparing|replacing|db_restored|services_pending|activating|complete|rolled_back) printf '%s\n' "$phase" ;;
        *) return 1 ;;
    esac
}

deployment_record() {
    local path="$1" index
    index=$(wc -l < "$DEPLOYMENT/paths")
    if [[ -e "$path" || -L "$path" ]]; then
        cp -a -- "$path" "$DEPLOYMENT/files/$index"
    fi
    printf '%s\n' "$path" >> "$DEPLOYMENT/paths"
}

deployment_begin() {
    local path unit status
    DEPLOYMENT=$(mktemp -d "$STATE_DIR/transaction.XXXXXXXX")
    mkdir "$DEPLOYMENT/files"
    : > "$DEPLOYMENT/paths"
    : > "$DEPLOYMENT/services"
    : > "$DEPLOYMENT/listeners"
    local transport xray_ports=""
    if [[ -f /usr/local/x-ui/bin/config.json ]]; then
        xray_ports=$(python3 - <<'PY'
import json
from pathlib import Path
config = json.loads(Path('/usr/local/x-ui/bin/config.json').read_text())
print(' '.join(str(item['port']) for item in config.get('inbounds', [])
               if isinstance(item.get('port'), int)))
PY
        ) || return 1
    fi
    for transport in t u; do
        ss -H "-l${transport}np" | awk -v transport="$transport" -v xray_ports="$xray_ports" '
            { for (i=1; i<=3; i++) {
                owner=(i==1 ? "nginx" : (i==2 ? "x-ui" : "xray"))
                if (index($0,"\"" owner)) {
                    address=$4; sub(/^.*:/,"",address)
                    # Unconnected outbound UDP sockets also appear in ss -lu.
                    # Only declared inbound ports must survive a core restart.
                    if (transport=="u" && owner=="xray" &&
                        !index(" " xray_ports " ", " " address " ")) continue
                    print transport, address, owner
                }
            }}' >> "$DEPLOYMENT/listeners"
    done
    dpkg-query -W -f='${Version}' nginx > "$DEPLOYMENT/nginx-version" 2>/dev/null || :
    for path in "$@"; do
        deployment_record "$path"
    done
    for unit in nginx.service x-ui.service fail2ban.service "${BACKUP_TIMER##*/}"; do
        status=$(systemctl show --property=LoadState --value "$unit")
        if [[ "$status" == loaded ]]; then
            printf '%s %s %s\n' "$unit" "$(systemctl is-active "$unit" || :)" \
                "$(systemctl is-enabled "$unit" || :)" >> "$DEPLOYMENT/services"
        else
            printf '%s missing missing\n' "$unit" >> "$DEPLOYMENT/services"
        fi
    done
    printf '1\n' > "$DEPLOYMENT/version"
    deployment_phase "$DEPLOYMENT" preparing
    printf '%s\n' "${DEPLOYMENT##*/}" > "$STATE_DIR/active.new"
    mv -f -- "$STATE_DIR/active.new" "$STATE_DIR/active"
    sync -f "$STATE_DIR"
}

deployment_stop_panel() {
    local load status main control job
    load=$(systemctl show --property=LoadState --value x-ui.service) || return 1
    [[ "$load" != not-found ]] || return 0
    [[ "$load" == loaded ]] && systemctl stop x-ui.service || return 1
    status=$(systemctl show --property=ActiveState --value x-ui.service) || return 1
    main=$(systemctl show --property=MainPID --value x-ui.service) || return 1
    control=$(systemctl show --property=ControlPID --value x-ui.service) || return 1
    job=$(systemctl show --property=Job --value x-ui.service) || return 1
    [[ "$status" == inactive && "$main" == 0 && "$control" == 0 && ( -z "$job" || "$job" == 0 ) ]]
}

deployment_block_panel() {
    [[ "$STATE_DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] || return 1
    install -m 600 /dev/null "$STATE_DIR/panel-start-blocked" &&
        sync -f "$STATE_DIR" &&
        install -d -m 755 "$(dirname "$PANEL_GUARD")" &&
        printf '[Unit]\nRequiresMountsFor=%s\nConditionPathExists=!%s/panel-start-blocked\n' \
            "$STATE_DIR" "$STATE_DIR" > "$PANEL_GUARD" &&
        sync -f "$PANEL_GUARD" && systemctl daemon-reload &&
        deployment_stop_panel
}

deployment_release_panel() {
    rm -f -- "$STATE_DIR/panel-start-blocked" && sync -f "$STATE_DIR"
}

deployment_restore_path() {
    local path="$1" copy="$2"
    if [[ -d "$path" && ! -L "$path" ]]; then
        rm -rf -- "$path" || return 1
    else
        rm -f -- "$path" || return 1
    fi
    if [[ -e "$copy" || -L "$copy" ]]; then
        mkdir -p -- "$(dirname "$path")" && cp -a -- "$copy" "$path"
    fi
}

deployment_valid_database() {
    local file="$1" result
    [[ -f "$file" && ! -L "$file" && -s "$file" ]] || return 1
    result=$(sqlite3 -batch -bail -readonly "$file" 'PRAGMA integrity_check;') &&
        [[ "$result" == ok ]]
}

deployment_backup_database() (
    local source="$1" target="$2"
    # Fix the CLI dot-command filename independently of the operation directory.
    cd -- "$(dirname "$target")" || exit 1
    install -m 600 /dev/null "$target" &&
        sqlite3 -batch -bail -readonly "$source" '.timeout 5000' ".backup ${target##*/}" &&
        deployment_valid_database "$target"
)

deployment_replace_database() (
    local source="$1" parent temporary
    parent=$(dirname "$XUIDB") || exit 1
    temporary="$parent/.vpn-script-${DEPLOYMENT##*/}.sqlite"
    if [[ -e "$temporary" || -L "$temporary" ]]; then
        [[ -f "$temporary" && ! -L "$temporary" && -O "$temporary" ]] || exit 1
        rm -f -- "$temporary" || exit 1
    fi
    trap 'rm -f -- "$temporary" "$temporary-wal" "$temporary-shm" "$temporary-journal"' EXIT
    deployment_backup_database "$source" "$temporary" &&
        sync -f "$temporary" &&
        rm -f -- "$XUIDB-wal" "$XUIDB-shm" "$XUIDB-journal" &&
        mv -fT -- "$temporary" "$XUIDB" && sync -f "$parent"
)

deployment_restore_db() {
    local state="$1" original="$2" mode owner group
    if [[ "$original" == absent ]]; then
        local temporary="${XUIDB%/*}/.vpn-script-${state##*/}.sqlite"
        rm -f -- "$XUIDB-wal" "$XUIDB-shm" "$XUIDB-journal" "$XUIDB" \
            "$temporary" "$temporary-wal" "$temporary-shm" "$temporary-journal" || return 1
        if [[ -f "$state/db-empty-directory" ]]; then
            read -r mode owner group < "$state/db-empty-directory" &&
                chmod "$mode" -- "${XUIDB%/*}" && chown "$owner:$group" -- "${XUIDB%/*}" || return 1
        fi
        [[ ! -d "${XUIDB%/*}" ]] || sync -f "${XUIDB%/*}"
        return
    fi
    read -r mode owner group < "$state/db-directory" || return 1
    DEPLOYMENT="$state" deployment_replace_database "$state/x-ui.db" || return 1
    chmod "$mode" -- "$(dirname "$XUIDB")" && chown "$owner:$group" -- "$(dirname "$XUIDB")" || return 1
    deployment_valid_database "$XUIDB" && sync -f "$(dirname "$XUIDB")"
}

deployment_prepare_database() {
    local original=absent
    install -d -m 700 "$DEPLOYMENT/candidate" || return 1
    if [[ -f "$XUIDB" ]]; then
        original=existing
        deployment_backup_database "$XUIDB" "$DEPLOYMENT/x-ui.db" &&
            stat -c '%a %u %g' -- "$(dirname "$XUIDB")" > "$DEPLOYMENT/db-directory" &&
            install -m 600 "$DEPLOYMENT/x-ui.db" "$DEPLOYMENT/candidate/x-ui.db" || return 1
    elif [[ -d "${XUIDB%/*}" ]]; then
        stat -c '%a %u %g' -- "${XUIDB%/*}" > "$DEPLOYMENT/db-empty-directory" || return 1
    fi
    printf '%s\n' "$original" > "$DEPLOYMENT/database-origin" && sync -f "$DEPLOYMENT"
}

deployment_install_database() {
    # Publish the intent before removing any SQLite sidecar or replacing the file.
    deployment_phase "$DEPLOYMENT" replacing &&
        install -d -m 700 "$(dirname "$XUIDB")" &&
        deployment_replace_database "$DEPLOYMENT/candidate/x-ui.db" &&
        deployment_valid_database "$XUIDB"
}

panel_candidate() (
    umask 077
    XUI_DB_FOLDER="$DEPLOYMENT/candidate" XUI_DB_TYPE=sqlite XUI_DB_DSN= \
        XUI_LOG_FOLDER="$DEPLOYMENT/panel-logs" \
        /usr/local/x-ui/x-ui "$@"
)

deployment_migrate_candidate() {
    local log="$DEPLOYMENT/panel-migrate.log"
    local -a diagnostics=("$log")
    install -d -m 700 "$DEPLOYMENT/panel-logs" || return 1
    install -m 600 /dev/null "$log" && panel_candidate migrate > "$log" 2>&1 ||
        { deployment_error "3X-UI migration failed"; return 1; }
    if ! grep -Fqi 'migration done!' "$log"; then
        deployment_error "3X-UI did not report SQLite migration completion"
        return 1
    fi
    if [[ -f "$DEPLOYMENT/panel-logs/3xui.log" ]]; then
        diagnostics+=("$DEPLOYMENT/panel-logs/3xui.log")
    fi
    # Container CLI runs can lack a syslog socket. The logger falls back to
    # stdout before migration starts, so that exact message is diagnostic only.
    if awk '
        $0 == "syslog backend disabled: Unix syslog delivery error" { next }
        tolower($0) ~ /error|failed|warn(ing)?|panic/ { found=1 }
        END { exit !found }
    ' "${diagnostics[@]}"; then
        deployment_error "3X-UI reported an error during SQLite migration"
    elif [[ $? != 1 ]]; then
        deployment_error "Cannot read the 3X-UI migration diagnostics"
    fi
}

deployment_rollback() {
    local state="$1" unit active enabled index path version current failed=0 phase original
    local -a paths packages
    printf 'Restoring deployment %s\n' "${state##*/}" >&2
    if ! phase=$(deployment_read_phase "$state"); then
        deployment_error "Unknown SQLite recovery phase; database was preserved"
        return 1
    fi
    case "$phase" in
        legacy-written)
            deployment_error "Legacy database journal does not record whether activation started; database and snapshot were preserved"
            return 1 ;;
        activating|complete|rolled_back)
            deployment_error "Invalid phase for SQLite rollback; database was preserved"
            return 1 ;;
    esac
    if [[ ! -d "$state/files" || ! -r "$state/services" ]] ||
       ! mapfile -t paths < "$state/paths" ||
       ! version=$(cat -- "$state/nginx-version"); then
        deployment_error "Cannot read the deployment recovery journal"
        return 1
    fi
    if [[ "$phase" == replacing ]]; then
        if [[ ! -f "$state/database-origin" || -L "$state/database-origin" ]] ||
           ! original=$(< "$state/database-origin"); then
            deployment_error "Missing SQLite recovery metadata; database was preserved"
            return 1
        fi
        case "$original" in
            existing)
                if [[ ! -f "$state/db-directory" || -L "$state/db-directory" ||
                      ! "$(< "$state/db-directory")" =~ ^[0-7]{3,4}\ [0-9]+\ [0-9]+$ ]] ||
                   ! deployment_valid_database "$state/x-ui.db"; then
                    deployment_error "Database snapshot or metadata is invalid; database was preserved"
                    return 1
                fi ;;
            absent)
                if [[ -e "$state/x-ui.db" || -L "$state/x-ui.db" ||
                      -e "$state/db-directory" || -L "$state/db-directory" ]]; then
                    deployment_error "Conflicting SQLite recovery metadata; database was preserved"
                    return 1
                fi
                if [[ -e "$state/db-empty-directory" || -L "$state/db-empty-directory" ]]; then
                    [[ -f "$state/db-empty-directory" && ! -L "$state/db-empty-directory" &&
                       "$(< "$state/db-empty-directory")" =~ ^[0-7]{3,4}\ [0-9]+\ [0-9]+$ ]] || return 1
                fi ;;
            *) return 1 ;;
        esac
        if [[ -n "${LIB_DIR:-}" ]]; then
            python3 "$LIB_DIR/panel_db.py" target || return 1
        fi
        deployment_stop_panel && deployment_restore_db "$state" "$original" &&
            deployment_phase "$state" db_restored ||
            { deployment_error "Database restore failed"; return 1; }
    elif [[ "$phase" == preparing || "$phase" == legacy ]]; then
        deployment_stop_panel || return 1
        if [[ "$phase" == preparing ]]; then
            deployment_phase "$state" db_restored || return 1
        fi
    fi
    if [[ "$phase" != services_pending ]]; then
        for ((index=${#paths[@]}-1; index>=0; index--)); do
            path=${paths[index]}
            deployment_restore_path "$path" "$state/files/$index" ||
                { printf 'Restore failed for %s\n' "$path" >&2; failed=1; }
        done
        current=$(dpkg-query -W -f='${Version}' nginx 2>/dev/null || :)
        if [[ -n "$version" && "$version" != "$current" ]]; then
            shopt -s nullglob
            packages=("$state"/nginx_*.deb)
            shopt -u nullglob
            if (( ${#packages[@]} != 1 )) || ! dpkg --force-confold -i "${packages[0]}"; then
                printf 'Restore failed for Nginx package %s\n' "$version" >&2
                failed=1
            fi
        fi
        (( failed == 0 )) && systemctl daemon-reload || return 1
        if [[ "$phase" != legacy ]]; then
            deployment_phase "$state" services_pending || return 1
        fi
    fi
    deployment_release_panel || return 1
    while read -r unit active enabled; do
        case "$enabled" in
            enabled) systemctl enable "$unit" || failed=1 ;;
            disabled|missing)
                if systemctl is-enabled --quiet "$unit"; then
                    systemctl disable "$unit" || failed=1
                fi ;;
        esac
        if [[ "$active" == active ]]; then
            if [[ "$unit" == x-ui.service ]]; then
                systemctl start "$unit" || failed=1
            else
                systemctl reload-or-restart "$unit" || failed=1
            fi
            systemctl is-active --quiet "$unit" ||
                { printf 'Restore failed for service %s\n' "$unit" >&2; failed=1; }
        elif systemctl is-active --quiet "$unit"; then
            systemctl stop "$unit" || failed=1
        fi
    done < "$state/services"
    if [[ -f "$state/firewall" ]] && ! ufw reload; then
        printf 'Firewall reload failed during rollback\n' >&2
        failed=1
    fi
    # A service may be active while its application is still starting.
    # Require every pre-existing listener before reporting successful recovery.
    if [[ -f "$state/listeners" ]]; then
        local transport port owner attempt ready
        while read -r transport port owner; do
            ready=n
            for attempt in {1..100}; do
                if check_listener "$port" "$transport" present "$owner"; then ready=y; break; fi
                sleep 0.2
            done
            if [[ "$ready" != y ]]; then
                printf 'Restore failed for listener %s/%s (%s)\n' "$port" "$transport" "$owner" >&2
                failed=1
            fi
        done < "$state/listeners"
    fi
    (( failed == 0 )) || return 1
    if [[ "$phase" == legacy ]]; then
        rm -f -- "$STATE_DIR/active" && sync -f "$STATE_DIR"
    else
        DEPLOYMENT="$state" deployment_commit rolled_back
    fi
}

deployment_activate() {
    local state="$1" configuration domain panel_port panel_path xhttp_port CERT_DIR
    local XHTTP_DOWNLOAD_PATH XHTTP_CONFIG_PATH download_password ports port attempt ready=n
    configuration=$(jq -er '
        def port: type == "number" and floor == . and . >= 1024 and . <= 65535;
        if (.domain | test("^[A-Za-z0-9.-]+$")) and (.panel_path | test("^[A-Za-z0-9_-]+$"))
           and (.panel_port | port) and (.xhttp_port | port)
           and ([.inbounds.self_raw.port,.inbounds.self_xhttp.port,
                 .inbounds.classic_raw.port,.inbounds.classic_xhttp.port] | all(.[]; port))
        then [.domain,.panel_port,.panel_path,.xhttp_port,.xhttp_download_path,.xhttp_config_path,
              ([.inbounds.self_raw.port,.inbounds.self_xhttp.port,
                .inbounds.classic_raw.port,.inbounds.classic_xhttp.port] | join(" "))] | @tsv
        else error("invalid activation parameters") end
    ' "$STATE_DIR/config.json") || return 1
    IFS=$'\t' read -r domain panel_port panel_path xhttp_port XHTTP_DOWNLOAD_PATH XHTTP_CONFIG_PATH ports <<< "$configuration"
    read -r CERT_DIR < "$state/cert-directory" || return 1
    [[ "$CERT_DIR" =~ ^/etc/letsencrypt/live/[A-Za-z0-9.-]+$ ]] || return 1
    python3 "$LIB_DIR/panel_db.py" target &&
        [[ -s "$XUIDB" && -f "$STATE_DIR/credentials" ]] &&
        nginx -t && deployment_release_panel &&
        systemctl enable x-ui.service && systemctl start x-ui.service || return 1
    for attempt in {1..20}; do
        if check_listener "$panel_port" t loopback x-ui &&
            check_listener "$xhttp_port" t loopback xray && check_listener 443 u present xray; then
            ready=y
            break
        fi
        sleep 1
    done
    [[ "$ready" == y ]] || { deployment_error "Panel or VPN listener did not pass readiness checks"; return 1; }
    for port in $ports; do
        check_listener "$port" t loopback xray || return 1
    done
    [[ "$(sqlite3 -batch -bail -readonly "$XUIDB" "SELECT value FROM settings WHERE key='subEnable';")" == false ]] &&
        systemctl reload-or-restart nginx.service || return 1
    if [[ "$XHTTP_DOWNLOAD_PATH" != none ]]; then
        download_password=$(sed -n 's/^xHTTP Download Password: //p' "$STATE_DIR/credentials") &&
            [[ "$download_password" =~ ^[a-f0-9]{48}$ ]] ||
            { deployment_error "Missing xHTTP download credentials"; return 1; }
    fi
    ready=n
    # Nginx accepts reload before its new workers are ready. Check the panel
    # endpoint and the authenticated download through the new routes together.
    for attempt in {1..25}; do
        if curl --noproxy '*' -fsS --max-time 3 --resolve "$domain:443:127.0.0.1" \
                "https://$domain/$panel_path/csrf-token" 2>/dev/null |
                jq -e '.obj | type == "string" and length > 0' >/dev/null 2>&1 &&
            { [[ "$XHTTP_DOWNLOAD_PATH" == none ]] || check_xhttp_download 2>/dev/null; }; then
            ready=y
            break
        fi
        sleep 0.2
    done
    [[ "$ready" == y ]] ||
        { deployment_error "Public panel or authenticated xHTTP download failed its readiness check"; return 1; }
    /usr/bin/python3 "$LIB_DIR/certificate_probe.py" "$domain" "$CERT_DIR/fullchain.pem" &&
        python3 "$LIB_DIR/reality.py" audit "$XUIDB" "$STATE_DIR/config.json" &&
        DEPLOYMENT="$state" deployment_commit
}

deployment_resume() {
    local state="$1" phase
    phase=$(deployment_read_phase "$state") || return 1
    case "$phase" in
        activating) deployment_activate "$state" ;;
        complete) DEPLOYMENT="$state" deployment_commit ;;
        rolled_back) DEPLOYMENT="$state" deployment_commit rolled_back ;;
        *) deployment_rollback "$state" ;;
    esac
}

deployment_exit() {
    local rc=$1 state
    trap - EXIT
    if [[ -n "$DEPLOYMENT" && -f "$STATE_DIR/active" ]]; then
        if state=$(deployment_active); then
            if [[ "$(deployment_read_phase "$state")" == activating ]]; then
                printf 'Activation incomplete. Recovery data: %s\n' "$state" >&2
            elif ! deployment_resume "$state"; then
                printf 'Rollback incomplete. Recovery data: %s\n' "$state" >&2
            fi
        else
            printf 'Cannot read the deployment recovery journal\n' >&2
        fi
        (( rc != 0 )) || rc=1
    fi
    exit "$rc"
}

deployment_commit() {
    local outcome="${1:-complete}"
    if [[ "$(deployment_read_phase "$DEPLOYMENT")" != "$outcome" ]]; then
        deployment_phase "$DEPLOYMENT" "$outcome" || return 1
    fi
    sync -f "$DEPLOYMENT" &&
        rm -f -- "$STATE_DIR/active" && sync -f "$STATE_DIR" || return 1
    DEPLOYMENT=""
    deployment_prune_completed || printf 'Could not prune completed deployment data\n' >&2
}

deployment_prune_completed() {
    local policy="${1:-retain}" state id phase active="" finished newest="" now
    local -a completed=()
    if [[ -e "$STATE_DIR/active" || -L "$STATE_DIR/active" ]]; then
        active=$(deployment_active) || return 1
    fi
    now=$(date +%s) || return 1
    for state in "$STATE_DIR"/transaction.*; do
        id=${state##*/}
        [[ "$id" =~ ^transaction\.[a-zA-Z0-9]+$ && "$state" != "$active" &&
           -d "$state" && ! -L "$state" && -O "$state" ]] || continue
        phase=$(deployment_read_phase "$state") || continue
        [[ "$phase" == complete || "$phase" == rolled_back ]] || continue
        completed+=("$state")
        [[ "$phase" == complete && "$policy" == retain &&
           -s "$state/x-ui.db" && -f "$state/x-ui.db" && ! -L "$state/x-ui.db" &&
           -f "$state/database-origin" && ! -L "$state/database-origin" &&
           "$(< "$state/database-origin")" == existing ]] || continue
        finished=$(stat -c %Y -- "$state/phase") || return 1
        if (( now - finished < 604800 )) && [[ -z "$newest" || "$state/phase" -nt "$newest/phase" ]]; then
            newest="$state"
        fi
    done
    for state in "${completed[@]}"; do
        if [[ "$state" == "$newest" ]]; then
            find "$state" -mindepth 1 -maxdepth 1 ! -name x-ui.db ! -name phase ! -name version ! -name database-origin \
                -exec rm -rf -- {} + || return 1
        else
            rm -rf -- "$state" || return 1
        fi
    done
}

deployment_install_pruner() {
    [[ "$STATE_DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] || return 1
    cat > "$BACKUP_SERVICE" <<'EOF'
[Unit]
Description=Prune completed vpn-script SQLite snapshots

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'set -eu; source /usr/local/lib/vpn-script/deployment.sh; [[ -d "$$STATE_DIR" && ! -L "$$STATE_DIR" && ! -L "$$STATE_DIR/lock" ]]; exec 9>>"$$STATE_DIR/lock"; flock -n -E 75 9 || exit $$?; deployment_prune_completed'
SuccessExitStatus=75
EOF
    printf 'Environment=STATE_DIR=%s\n' "$STATE_DIR" >> "$BACKUP_SERVICE"
    cat > "$BACKUP_TIMER" <<'EOF'
[Unit]
Description=Expire completed vpn-script SQLite snapshots

[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload && systemctl enable --now "${BACKUP_TIMER##*/}"
}

resource_digest() {
    local path="$1"
    if [[ -L "$path" ]]; then
        { printf 'symlink\n'; readlink -- "$path"; } | sha256sum | cut -d' ' -f1
    elif [[ -f "$path" ]]; then
        sha256sum -- "$path" | cut -d' ' -f1
    elif [[ ! -e "$path" ]]; then
        printf 'absent\n'
    else
        deployment_error "Unsupported resource type: $path"
    fi
}

# Only rules added with the project's comment are removed by uninstall.
allow_web_ports() {
    local port proto rules
    rules=$(LC_ALL=C ufw show added)
    if LC_ALL=C ufw status | grep -q '^Status: active'; then
        touch "$DEPLOYMENT/firewall"
    fi
    for port in 80/tcp 443/tcp 443/udp; do
        proto=${port%/*}
        if ! grep -Eq "^ufw allow ${port}([[:space:]]|$)" <<< "$rules"; then
            ufw allow "$port" comment "vpn-script-${proto}-${port#*/}"
        fi
    done
}

check_listener() {
    local port="$1" transport="$2" mode="$3" process="$4" rows
    rows=$(ss -H "-l${transport}np" "sport = :$port") || return 1
    if [[ -z "$rows" ]]; then
        [[ "$mode" == available ]]
        return
    fi
    if [[ "$process" == xray ]]; then process='xray(-linux-[[:alnum:]]+)?'; fi
    awk -v port="$port" -v mode="$mode" -v proc="$process" '
        {
            if (mode=="loopback" && $4 != "127.0.0.1:" port) exit 1
            owners=$0
            if (!match(owners, /\("[^"]+",pid=/)) exit 1
            do {
                if (substr(owners, RSTART+2, RLENGTH-8) !~ ("^(" proc ")$")) exit 1
                owners=substr(owners, RSTART+RLENGTH)
            } while (match(owners, /\("[^"]+",pid=/))
        }' <<< "$rows"
}

legacy_resource() {
    local path="$1"
    case "$path" in
        /etc/nginx/sites-enabled/*)
            [[ -L "$path" && "$(readlink -- "$path")" == "/etc/nginx/sites-available/${path##*/}" ]] ;;
        /etc/nginx/sites-available/80.conf)
            grep -Fq '/.well-known/acme-challenge/' "$path" &&
                grep -Fq 'root /var/www/html;' "$path" &&
                grep -Fq "server_name ${domain};" "$path" ;;
        "/etc/nginx/sites-available/$domain")
            grep -Fq '/dev/shm/nginx-http.sock' "$path" && grep -Fq '#X-UI Admin Panel' "$path" ;;
        /etc/nginx/stream-enabled/stream.conf)
            grep -Fq '/dev/shm/nginx-http.sock' "$path" && (grep -Fq 'upstream reality_failover' "$path" || grep -Fq 'upstream www' "$path") ;;
        /etc/nginx/snippets/includes.conf)
            grep -Fxq '    proxy_set_header X-Forwarded-Proto $scheme;' "$path" &&
                grep -Fxq '    proxy_http_version 1.1;' "$path" ;;
        /etc/nginx/conf.d/probe_security.conf)
            grep -Fq 'zone=probe_limit:10m' "$path" && grep -Fq 'log_format probe_combined' "$path" ;;
        /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh)
            grep -Fq 'systemctl restart x-ui' "$path" && grep -Fq 'systemctl reload nginx' "$path" ;;
        /etc/systemd/system/x-ui.service)
            grep -Fq 'ExecStart=/usr/local/x-ui/x-ui' "$path" ;;
        /etc/systemd/system/nginx.service.d/override.conf|/etc/systemd/system/x-ui.service.d/override.conf|/etc/systemd/system/nginx.service.d/vpn-script.conf|/etc/systemd/system/x-ui.service.d/vpn-script.conf)
            [[ "$(cat -- "$path")" == $'[Service]\nLimitNOFILE=65535' ]] ;;
        /etc/fail2ban/jail.d/99-sshd.local)
            (grep -Fq 'banaction = ufw' "$path" || grep -Fq 'banaction = iptables-allports' "$path") && grep -Fq 'findtime  = 600' "$path" ;;
        /usr/share/keyrings/nginx-archive-keyring.gpg|/etc/apt/sources.list.d/nginx-mainline.list|/etc/apt/preferences.d/99-nginx-mainline)
            [[ -f /etc/apt/sources.list.d/nginx-mainline.list ]] &&
                grep -Fq 'nginx.org/packages/mainline/' /etc/apt/sources.list.d/nginx-mainline.list ;;
        *) return 1 ;;
    esac
}

deployment_preflight_ownership() {
    local path digest previous conflicts=0
    local -a legacy=()
    for path in "$@"; do
        digest=$(resource_digest "$path")
        [[ "$digest" != absent ]] || continue
        previous=""
        if [[ -f "$STATE_DIR/owned" ]]; then
            previous=$(awk -v path="$path" '$2 == path {print $1}' "$STATE_DIR/owned")
        fi
        if [[ "$digest" == "$previous" ]]; then
            continue
        elif [[ -z "$previous" ]] && legacy_resource "$path"; then
            printf 'Legacy candidate: %s\n' "$path"
            legacy+=("$digest $path")
        else
            printf 'Resource conflict: %s\n' "$path" >&2
            conflicts=1
        fi
    done
    if [[ -f "$XUIDB" && ! -f "$STATE_DIR/config.json" ]]; then
        digest=$(sqlite3 -batch -bail -readonly "$XUIDB" \
            "SELECT key,value FROM settings WHERE key IN ('webPort','webBasePath','webListen','xrayTemplateConfig') ORDER BY id;" \
            "SELECT id,protocol,tag,enable,listen,port,stream_settings FROM inbounds ORDER BY id;" |
            sha256sum | cut -d' ' -f1)
        legacy+=("$digest $XUIDB")
        printf 'Legacy candidate: existing 3X-UI database (preserved)\n'
    fi
    if (( ${#legacy[@]} > 0 )); then
        digest=$(printf '%s\n' "${legacy[@]}" | sha256sum | cut -d' ' -f1)
        printf 'Legacy adoption token: %s\n' "$digest"
        if [[ "$DRY_RUN" != y && ( "$ADOPT_LEGACY" != y || "$ADOPT_TOKEN" != "$digest" ) ]]; then
            deployment_error "Run -dry_run y, then repeat with -adopt_legacy y -adopt_token TOKEN"
            return 1
        fi
    fi
    (( conflicts == 0 ))
}

deployment_write_owned() {
    local path digest
    : > "$STATE_DIR/owned.new"
    for path in "$@"; do
        digest=$(resource_digest "$path")
        if [[ "$digest" != absent ]]; then
            printf '%s %s\n' "$digest" "$path" >> "$STATE_DIR/owned.new"
        fi
    done
    mv -f -- "$STATE_DIR/owned.new" "$STATE_DIR/owned"
}

deployment_uninstall() {
    local digest path port rule
    local -a paths=()
    if [[ ! -f "$STATE_DIR/owned" ]]; then
        printf 'No managed resources are recorded\n'
        return
    fi
    while read -r digest path; do
        if [[ "$(resource_digest "$path")" == "$digest" ]]; then
            paths+=("$path")
        elif [[ -e "$path" || -L "$path" ]]; then
            deployment_error "Refusing to remove changed resource: $path"
            return 1
        fi
    done < "$STATE_DIR/owned"
    printf '%s\n' "${paths[@]}"
    if [[ "$DRY_RUN" == y ]]; then
        return
    fi
    deployment_begin "${paths[@]}" "$STATE_DIR/owned" "$STATE_DIR/config.json" \
        "$STATE_DIR/credentials" /etc/ufw/user.rules /etc/ufw/user6.rules /etc/nginx/nginx.conf
    trap 'deployment_exit "$?"' EXIT
    for path in "${paths[@]}"; do
        if [[ "$path" == "$BACKUP_TIMER" ]]; then
            systemctl disable --now "${BACKUP_TIMER##*/}"
        fi
        if [[ "$path" == /etc/systemd/system/x-ui.service ]]; then
            if systemctl is-active --quiet x-ui.service; then systemctl stop x-ui.service; fi
            if systemctl is-enabled --quiet x-ui.service; then systemctl disable x-ui.service; fi
        fi
        rm -f -- "$path"
    done
    if [[ -f /etc/nginx/nginx.conf ]]; then
        sed -i '/^# BEGIN vpn-script stream$/,/^# END vpn-script stream$/d;
            /^# BEGIN vpn-script sites$/,/^# END vpn-script sites$/d' /etc/nginx/nginx.conf
        nginx -t
        if systemctl is-active --quiet nginx.service; then systemctl reload nginx.service; fi
    fi
    systemctl daemon-reload
    if systemctl is-active --quiet fail2ban.service; then systemctl reload fail2ban.service; fi
    if command -v ufw >/dev/null; then
        if LC_ALL=C ufw status | grep -q '^Status: active'; then touch "$DEPLOYMENT/firewall"; fi
        for port in 80/tcp 443/tcp 443/udp; do
            rule="ufw allow $port comment 'vpn-script-${port%/*}-${port#*/}'"
            if LC_ALL=C ufw show added | grep -Fxq "$rule"; then
                ufw --force delete allow "$port" comment "vpn-script-${port%/*}-${port#*/}"
            fi
        done
    fi
    rm -f -- "$STATE_DIR/owned" "$STATE_DIR/config.json" "$STATE_DIR/credentials"
    deployment_commit
    deployment_prune_completed remove
    printf 'Managed VPN resources removed\n'
}
