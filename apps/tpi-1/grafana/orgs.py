import base64
import json
import os
import pathlib
import time
import urllib.error
import urllib.parse
import urllib.request

GRAFANA = os.environ.get("GRAFANA_URL", "http://localhost:3000")
AUTH = "Basic " + base64.b64encode(
    f"{os.environ['GRAFANA_API_USERNAME']}:{os.environ['GRAFANA_API_PASSWORD']}".encode()
).decode()
ORGS = json.loads(os.environ["GRAFANA_ORGS"])
SOURCE = pathlib.Path(os.environ.get("SOURCE_DIR", "/opt/grafana-orgs"))
TARGETS = {
    "datasources": pathlib.Path(os.environ.get("DATASOURCES_DIR", "/etc/grafana/provisioning/datasources")),
    "dashboards": pathlib.Path(os.environ.get("DASHBOARDS_DIR", "/etc/grafana/provisioning/dashboards")),
}


def log(msg, **fields):
    print(json.dumps({"logger": "grafana-orgs", "msg": msg, **fields}), flush=True)


def api(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(
        GRAFANA + path,
        data=data,
        method=method,
        headers={"Authorization": AUTH, "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        return json.loads(response.read() or b"{}")


def ensure_org(name, want):
    try:
        got = api("GET", "/api/orgs/name/" + urllib.parse.quote(name))["id"]
    except urllib.error.HTTPError as err:
        if err.code != 404:
            raise
        got = api("POST", "/api/orgs", {"name": name})["orgId"]
        log("created org", org=name, id=got)
    if got != want:
        log("org has an unexpected id, its files are not provisioned", org=name, id=got, expected=want)
        return False
    return True


def sync_files(name):
    changed = set()
    for kind, target in TARGETS.items():
        source = SOURCE / f"{kind}-{name}.yaml"
        if not source.exists():
            continue
        target_file = target / f"org-{name}.yaml"
        content = source.read_bytes()
        if not target_file.exists() or target_file.read_bytes() != content:
            target_file.write_bytes(content)
            changed.add(kind)
    return changed


def main():
    log("starting", orgs=ORGS)
    pending = set()
    while True:
        try:
            for name, want in ORGS.items():
                if ensure_org(name, want):
                    pending |= sync_files(name)
            for kind in sorted(pending):
                api("POST", f"/api/admin/provisioning/{kind}/reload")
                pending.discard(kind)
                log("reloaded provisioning", kind=kind)
            delay = 60
        except (OSError, KeyError, ValueError) as err:
            log("grafana not ready", error=str(err))
            delay = 5
        time.sleep(delay)


main()
