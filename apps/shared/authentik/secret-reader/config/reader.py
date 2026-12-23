import base64
import hashlib
import json
import os
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

import bcrypt
import psycopg

DB = {
    key: os.environ.get(f"AUTHENTIK_POSTGRESQL__{key.upper()}", "")
    for key in ("host", "port", "name", "user", "password", "sslmode", "sslrootcert", "sslcert", "sslkey")
}
DB["dbname"] = DB.pop("name")
DB = {key: value for key, value in DB.items() if value}

QUERY = (
    "SELECT o.client_id, o.client_secret"
    " FROM public.authentik_providers_oauth2_oauth2provider o"
    " JOIN public.authentik_core_provider p ON p.id = o.provider_ptr_id"
    " WHERE p.name = %s"
)


NTFY_ADMINS = "ntfy-admins"
NTFY_USERS = "ntfy-users"
NTFY_QUERY = (
    "WITH members AS ("
    " SELECT ug.user_id, bool_or(g.name = %(admins)s) AS admin,"
    " jsonb_agg(g.attributes -> 'ntfy_access') AS group_access"
    " FROM public.authentik_core_user_groups ug"
    " JOIN public.authentik_core_group g ON g.group_uuid = ug.group_id"
    " WHERE g.name IN (%(admins)s, %(users)s)"
    " GROUP BY ug.user_id)"
    " SELECT DISTINCT ON (u.username) u.username, m.admin, t.key,"
    " u.attributes -> 'ntfy_access', m.group_access"
    " FROM members m"
    " JOIN public.authentik_core_user u ON u.id = m.user_id"
    " LEFT JOIN public.authentik_core_token t ON t.user_id = u.id"
    " AND t.intent = 'app_password' AND t.identifier LIKE 'ntfy%%'"
    " AND (NOT t.expiring OR t.expires > now())"
    " WHERE u.is_active"
    " ORDER BY u.username, t.identifier DESC NULLS LAST"
)
NTFY_USERNAME = re.compile(r"[-_.+@a-zA-Z0-9]+")
NTFY_ACCESS = re.compile(r"[-_*A-Za-z0-9]{1,64}:(read-write|rw|read-only|read|ro|write-only|write|wo|deny-all|deny|none)")
BCRYPT_ALPHABET = str.maketrans(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/",
    "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
)


def lookup(name):
    with psycopg.connect(**DB, connect_timeout=5, prepare_threshold=None) as conn:
        conn.read_only = True
        return conn.execute(QUERY, (name,)).fetchone()


def ntfy_hash(key):
    salt = base64.b64encode(hashlib.sha256(key).digest()[:16]).decode()[:22].translate(BCRYPT_ALPHABET)
    return bcrypt.hashpw(key, f"$2b$10${salt}".encode()).decode()


def ntfy_env(rows, log):
    users, access = [], []
    for username, admin, key, user_access, group_access in rows:
        if not NTFY_USERNAME.fullmatch(username):
            log("ntfy: skipping %r: username has characters ntfy doesn't allow", username)
            continue
        if key is None:
            log("ntfy: skipping %s: no unexpired app password with an identifier starting with ntfy", username)
            continue
        key = key.encode()
        if len(key) > 72:
            log("ntfy: skipping %s: app password is longer than bcrypt's 72 bytes", username)
            continue
        users.append(f"{username}:{ntfy_hash(key)}:{'admin' if admin else 'user'}")
        if admin:
            continue
        for entries in [user_access, *group_access]:
            if entries is None:
                continue
            for entry in entries if isinstance(entries, list) else [entries]:
                if isinstance(entry, str) and NTFY_ACCESS.fullmatch(entry):
                    access.append(f"{username}:{entry}")
                else:
                    log("ntfy: skipping access entry %r for %s: expected 'topic:permission'", entry, username)
    env = {"NTFY_AUTH_USERS": ",".join(users)}
    if access:
        env["NTFY_AUTH_ACCESS"] = ",".join(dict.fromkeys(access))
    return env


def ntfy_lookup():
    with psycopg.connect(**DB, connect_timeout=5, prepare_threshold=None) as conn:
        conn.read_only = True
        return conn.execute(NTFY_QUERY, {"admins": NTFY_ADMINS, "users": NTFY_USERS}).fetchall()


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/ntfy":
            return self.ntfy()
        if url.path != "/oauth2":
            return self.reply(404, {"error": "not found"})
        names = parse_qs(url.query).get("name", [])
        if len(names) != 1:
            return self.reply(400, {"error": "exactly one name parameter is required"})
        try:
            row = lookup(names[0])
        except psycopg.Error as error:
            self.log_error("database error: %s", error)
            return self.reply(503, {"error": "database unavailable"})
        if row is None:
            return self.reply(404, {"error": "no OAuth2 provider with that name"})
        self.reply(200, {"client_id": row[0], "client_secret": row[1]})

    def ntfy(self):
        try:
            rows = ntfy_lookup()
        except psycopg.Error as error:
            self.log_error("database error: %s", error)
            return self.reply(503, {"error": "database unavailable"})
        env = ntfy_env(rows, self.log_error)
        if not env["NTFY_AUTH_USERS"]:
            return self.reply(404, {"error": "no ntfy group member has an app password starting with ntfy"})
        self.reply(200, env)

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)


ThreadingHTTPServer(("", 8080), Handler).serve_forever()
