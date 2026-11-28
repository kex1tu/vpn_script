"""Validate the installer database target and check data preserved by a deployment."""

import argparse
from collections import Counter
from contextlib import closing
import json
import os
from pathlib import Path
import re
import shlex
import sqlite3
import stat
import subprocess
import sys

from reality import REGISTRY_KEY
from xray_config import open_db


DB_ENV = {"XUI_DB_FOLDER", "XUI_DB_TYPE", "XUI_DB_DSN"}
PANEL = "/usr/local/x-ui/x-ui"
ENV_FILES = ("/etc/default/x-ui", "/etc/conf.d/x-ui", "/etc/sysconfig/x-ui")
# The installer and its routing helpers explicitly own these settings.
MANAGED_SETTINGS = {
    "subClashEnable", "subEnableRouting", "subEnable", "webListen", "webPort",
    "webBasePath", "webDomain", "webCertFile", "webKeyFile", "xrayTemplateConfig", REGISTRY_KEY,
}
LEGACY_TRAFFIC_TABLE = "vpn_script_legacy_traffic"
SERVICE_PROPERTIES = (
    "LoadState", "ExecStart", "Environment", "EnvironmentFiles", "PassEnvironment",
    "UnsetEnvironment", "RootDirectory", "RootImage", "BindPaths", "BindReadOnlyPaths",
    "TemporaryFileSystem", "NeedDaemonReload", "MainPID",
)


class DatabaseError(Exception):
    pass


def check_environment(values):
    if (values.get("XUI_DB_TYPE", "").strip().lower() not in ("", "sqlite")
            or values.get("XUI_DB_FOLDER", "") not in ("", "/etc/x-ui", "/etc/x-ui/")
            or values.get("XUI_DB_DSN", "").strip()):
        raise DatabaseError("3X-UI must use /etc/x-ui/x-ui.db (SQLite)")


def read_environment_file(name, optional):
    path = Path(name)
    try:
        if not stat.S_ISREG(path.stat().st_mode):
            raise DatabaseError("Unsupported 3X-UI environment file type")
        contents = path.read_text()
    except FileNotFoundError:
        if optional and not path.is_symlink():
            return
        raise
    # Accept the common subset of systemd and godotenv assignment syntax.
    # Refuse constructs that can change where a later assignment starts.
    for line in contents.splitlines():
        line = line.strip()
        if not line or line.startswith(("#", ";")):
            continue
        match = re.fullmatch(r"(?:export\s+)?([A-Za-z_][A-Za-z_0-9]*)\s*=\s*(.*)", line)
        if not match:
            raise DatabaseError("Ambiguous 3X-UI environment file")
        key, raw = match.groups()
        if "\\" in raw:
            raise DatabaseError("Ambiguous 3X-UI environment file")
        parts = shlex.split(raw, comments=True)
        if key in DB_ENV:
            if len(parts) > 1 or any(char in raw for char in "$#"):
                raise DatabaseError("Ambiguous 3X-UI database setting")
            check_environment({key: parts[0] if parts else ""})


def check_service_environment(data):
    for assignment in shlex.split(data):
        key, value = assignment.split("=", 1)
        check_environment({key: value})


def check_running_database(pid):
    process = Path("/proc", str(pid))
    environment = (process / "environ").read_bytes().split(b"\0")
    for key in DB_ENV:
        prefix = (key + "=").encode()
        for entry in environment:
            if entry.startswith(prefix):
                check_environment({key: os.fsdecode(entry[len(prefix):])})
    files = set()
    for descriptor in (process / "fd").iterdir():
        try:
            files.add(os.readlink(descriptor))
        except FileNotFoundError:
            continue
    if "/etc/x-ui/x-ui.db" not in files:
        raise DatabaseError("The running x-ui.service did not open the canonical SQLite database")


def check_target():
    for name in ("/etc/x-ui", "/etc/x-ui/x-ui.db", *(
        "/etc/x-ui/x-ui.db" + suffix for suffix in ("-wal", "-shm", "-journal")
    )):
        path = Path(name)
        if path.is_symlink() or (path.exists() and not (
            path.is_dir() if name == "/etc/x-ui" else path.is_file()
        )):
            raise DatabaseError("Unsupported SQLite database path or journal file")
    if not Path("/etc/x-ui/x-ui.db").exists() and any(
        Path("/etc/x-ui/x-ui.db" + suffix).exists() for suffix in ("-wal", "-shm", "-journal")
    ):
        raise DatabaseError("Found SQLite sidecars without the panel database")
    check_environment(os.environ)
    for name in ENV_FILES:
        read_environment_file(name, optional=True)
    manager = subprocess.run(["systemctl", "show-environment"], capture_output=True, text=True, check=True)
    check_service_environment(manager.stdout)
    result = subprocess.run(
        ["systemctl", "show", *("--property=" + prop for prop in SERVICE_PROPERTIES), "x-ui.service"],
        capture_output=True, text=True, check=True,
    )
    properties = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
    if properties.get("NeedDaemonReload") == "yes":
        raise DatabaseError("Reload systemd unit definitions before checking the 3X-UI database target")
    if properties.get("LoadState") == "not-found":
        return
    # systemctl omits EnvironmentFiles entirely if none were configured.
    if not (set(SERVICE_PROPERTIES) - {"EnvironmentFiles"} <= properties.keys()
            and properties["LoadState"] == "loaded"):
        raise DatabaseError("Cannot verify the effective x-ui.service configuration")
    if any(properties[prop] for prop in ("RootDirectory", "RootImage", "BindPaths",
                                         "BindReadOnlyPaths", "TemporaryFileSystem")):
        raise DatabaseError("Unsupported filesystem mapping in x-ui.service")
    command = re.fullmatch(r"\{ path=(\S+) ; argv\[\]=(.*?) ; [^{}]*\}", properties["ExecStart"])
    if not command or command[1] != PANEL or command[2] not in (PANEL, PANEL + " run"):
        raise DatabaseError("Unsupported x-ui.service start command")
    for prop in ("PassEnvironment", "UnsetEnvironment"):
        if DB_ENV & {item.split("=", 1)[0] for item in shlex.split(properties[prop])}:
            raise DatabaseError("Ambiguous 3X-UI service database environment")
    check_service_environment(properties["Environment"])
    remaining = properties.get("EnvironmentFiles", "").strip()
    while remaining:
        entry = re.match(r"(/[\w./-]+) \(ignore_errors=(yes|no)\)(?:\s+|$)", remaining)
        if not entry:
            raise DatabaseError("Ambiguous x-ui.service environment file path")
        read_environment_file(entry[1], optional=entry[2] == "yes")
        remaining = remaining[entry.end():]
    pid = int(properties["MainPID"])
    if pid > 0:
        check_running_database(pid)


def tables(db):
    return {row[0] for row in db.execute("SELECT name FROM sqlite_schema WHERE type='table'")}


def columns(db, table):
    return {row[1] for row in db.execute(f"PRAGMA table_info({table})")}


def schema(db):
    names = tables(db)
    normalized = names & {"clients", "client_inbounds"}
    if normalized == {"clients", "client_inbounds"}:
        return "normalized"
    if normalized or not {"users", "inbounds", "settings", "client_traffics"} <= names:
        raise DatabaseError("Unsupported or incomplete 3X-UI SQLite schema")
    return "legacy"


def check_links(db):
    broken, = db.execute(
        "SELECT count(*) FROM client_inbounds ci "
        "LEFT JOIN clients c ON c.id=ci.client_id LEFT JOIN inbounds i ON i.id=ci.inbound_id "
        "WHERE c.id IS NULL OR i.id IS NULL"
    ).fetchone()
    if broken:
        raise DatabaseError(f"Orphaned client links: {broken}")


def compare_rows(before, after, table, keys, fields, added=(), mutable=()):
    existing = columns(before, table)

    def rows(db):
        names = [*keys, *(name for name in fields if name in existing)]
        return {row[:len(keys)]: row[len(keys):] for row in db.execute(
            f"SELECT {','.join(names)} FROM {table}"
        )}
    original, updated = rows(before), rows(after)
    changed = sum(key not in updated or (key not in mutable and updated[key] != value)
                  for key, value in original.items())
    unexpected = updated.keys() - original.keys() - set(added)
    if changed or unexpected:
        raise DatabaseError(f"{table} preservation failed (changed or missing: {changed}, added: {len(unexpected)})")


def unmanaged_settings(db):
    return Counter((key, value) for key, value in db.execute("SELECT key, value FROM settings")
                   if key not in MANAGED_SETTINGS)


def retired_counters(before, after):
    for table in ("inbounds", "client_traffics"):
        if "all_time" in columns(before, table) and "all_time" not in columns(after, table):
            for row_id, value in before.execute(f"SELECT id, all_time FROM {table} WHERE all_time <> 0"):
                yield table, row_id, value


def traffic_archive(db):
    if LEGACY_TRAFFIC_TABLE not in tables(db):
        return set()
    return set(db.execute(f"SELECT source_table, source_id, all_time FROM {LEGACY_TRAFFIC_TABLE}"))


def archive_retired_counters(before, after):
    retired = list(retired_counters(before, after))
    if not retired:
        return
    # The pinned panel no longer models all_time. Keep the removed values
    # separate from its live usage and quota counters.
    with after:
        after.execute("BEGIN IMMEDIATE")
        after.execute(f"""CREATE TABLE IF NOT EXISTS {LEGACY_TRAFFIC_TABLE} (
            source_table TEXT NOT NULL, source_id INTEGER NOT NULL, all_time INTEGER NOT NULL,
            PRIMARY KEY (source_table, source_id)
        )""")
        after.executemany(f"INSERT INTO {LEGACY_TRAFFIC_TABLE} VALUES (?, ?, ?)", retired)


def verify_candidate(after, before=None, updated_default_user=None):
    if schema(after) != "normalized":
        raise DatabaseError("Candidate lacks normalized client tables")
    check_links(after)
    if before is None:
        return
    kind = schema(before)
    if unmanaged_settings(before) != unmanaged_settings(after):
        raise DatabaseError("Unmanaged panel settings changed")
    if traffic_archive(after) != traffic_archive(before).union(retired_counters(before, after)):
        raise DatabaseError("Historical traffic archive changed or is incomplete")
    mutable_users = () if updated_default_user is None else ((updated_default_user,),)
    compare_rows(before, after, "users", ("id",), ("username", "password", "login_epoch"),
                 added=mutable_users, mutable=mutable_users)
    old_inbounds = {row[0] for row in before.execute("SELECT id FROM inbounds")}
    new_inbounds = {
        row[0] for row in after.execute("SELECT id FROM inbounds WHERE tag LIKE 'vpn-script:%'")
    } - old_inbounds
    if not old_inbounds:
        new_inbounds.update(row[0] for row in after.execute("SELECT id FROM inbounds"))
    inbound_fields = ("user_id", "enable", "up", "down", "total", "expiry_time", "port", "protocol",
                      "traffic_reset", "traffic_reset_day", "last_traffic_reset_time")
    if "all_time" in columns(after, "inbounds"):
        inbound_fields += ("all_time",)
    compare_rows(before, after, "inbounds", ("id",), inbound_fields,
                 ((key,) for key in new_inbounds))
    new_links = list(after.execute(
        "SELECT ci.client_id, ci.inbound_id, c.email FROM client_inbounds ci "
        "JOIN clients c ON c.id=ci.client_id"
    ))
    traffic_fields = ("inbound_id", "enable", "up", "down", "total", "expiry_time", "reset", "reset_day",
                      "reset_weekday", "reset_max", "reset_count", "last_online", "last_sub_fetch")
    if "all_time" in columns(after, "client_traffics"):
        traffic_fields += ("all_time",)
    compare_rows(before, after, "client_traffics", ("email",), traffic_fields,
                 ((email,) for _, inbound, email in new_links if inbound in new_inbounds))
    if "outbound_traffics" in tables(before):
        compare_rows(before, after, "outbound_traffics", ("tag",), ("up", "down", "total"))
    if kind == "normalized":
        check_links(before)
        compare_rows(before, after, "clients", ("id",), (
            "email", "uuid", "auth", "password", "sub_id", "enable", "expiry_time", "limit_ip",
            "total_gb", "flow", "reset", "reset_day", "reset_max",
        ), ((client,) for client, inbound, _ in new_links if inbound in new_inbounds))
        compare_rows(before, after, "client_inbounds", ("client_id", "inbound_id"),
                     ("flow_override",), ((client, inbound) for client, inbound, _ in new_links
                                          if inbound in new_inbounds))
        return
    expected = {}
    for inbound, settings in before.execute("SELECT id, settings FROM inbounds"):
        for client in json.loads(settings).get("clients", []):
            email = client["email"]
            if not email or (inbound, email) in expected:
                raise DatabaseError("Ambiguous legacy client identity")
            flow = client.get("flow", "")
            if flow == "xtls-rprx-direct":
                flow = ""
            expected[inbound, email] = (
                client.get("id", ""), client.get("auth", ""), client.get("password", ""),
                int(client.get("enable", True)), client.get("expiryTime", 0),
                client.get("limitIp", 0), client.get("totalGB", 0), flow, client.get("subId", ""),
            )
    actual = {(row[0], row[1]): row[2:] for row in after.execute(
        "SELECT ci.inbound_id, c.email, c.uuid, c.auth, c.password, c.enable, "
        "c.expiry_time, c.limit_ip, c.total_gb, coalesce(ci.flow_override,''), c.sub_id "
        "FROM client_inbounds ci JOIN clients c ON c.id=ci.client_id"
    ) if row[0] not in new_inbounds}
    mismatches = 0
    for key, value in expected.items():
        migrated = actual.get(key)
        if migrated is None or migrated[:-1] != value[:-1] or (value[-1] and migrated[-1] != value[-1]):
            mismatches += 1
    if mismatches or actual.keys() != expected.keys():
        raise DatabaseError(f"Legacy client preservation failed (changed or missing: {mismatches}, "
                            f"added: {len(actual.keys() - expected.keys())})")


def saved_credentials(db, source):
    sys.path.insert(0, "/usr/local/lib/vpn-script/probe-packages")
    import bcrypt

    row = db.execute("SELECT username,password FROM users ORDER BY id LIMIT 1").fetchone()
    if row is None:
        raise DatabaseError("Cannot read the current panel account")
    fields = dict(line.split(": ", 1) for line in Path(source).read_text().splitlines()
                  if line.startswith(("Username: ", "Password: ")))
    password = fields.get("Password", "")
    if fields.get("Username") == row[0] and password and bcrypt.checkpw(
        password.encode(), row[1].encode()
    ):
        print(row[0])
        print(password)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("target", "schema", "verify", "credentials", "archive-traffic"))
    parser.add_argument("database", nargs="?")
    parser.add_argument("reference", nargs="?")
    parser.add_argument("--updated-default-user", type=int)
    args = parser.parse_args()
    try:
        if args.action == "target":
            check_target()
        elif args.action == "archive-traffic":
            with (closing(open_db(args.reference, "ro")) as before,
                  closing(open_db(args.database, "rw")) as after):
                archive_retired_counters(before, after)
        else:
            with closing(open_db(args.database, "ro")) as db:
                if args.action == "schema":
                    print(schema(db))
                elif args.action == "credentials":
                    saved_credentials(db, args.reference)
                elif args.reference:
                    with closing(open_db(args.reference, "ro")) as before:
                        verify_candidate(db, before, args.updated_default_user)
                else:
                    verify_candidate(db)
    except DatabaseError as error:
        sys.exit(f"vpn-script: {error}")
    except (OSError, ValueError, KeyError, TypeError, ImportError, sqlite3.Error, subprocess.SubprocessError):
        sys.exit(f"vpn-script: cannot complete panel database check ({args.action})")


if __name__ == "__main__":
    main()
