import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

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


def lookup(name):
    with psycopg.connect(**DB, connect_timeout=5, prepare_threshold=None) as conn:
        conn.read_only = True
        return conn.execute(QUERY, (name,)).fetchone()


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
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

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)


ThreadingHTTPServer(("", 8080), Handler).serve_forever()
