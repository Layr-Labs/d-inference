#!/usr/bin/env python3
"""Exercise the real CLI HTTP API using temporary state and a local catalog.

No provider is started. Settings and a cancelled local login use temporary state.
"""
import argparse
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid


WAITLIST_TITLES = {"cluster": "Clusters", "sandbox": "Darkbloom Sandbox"}


def waitlist_place(server, feature):
    joined = feature in server.waitlist_joined or feature == "sandbox" and server.sandbox_waitlisted
    status = "approved" if feature == "cluster" else ("waitlisted" if joined else "none")
    place = {"feature": feature, "title": WAITLIST_TITLES[feature], "summary": "Fixture waitlist",
             "start_command": "darkbloom " + feature, "status": status}
    if status == "waitlisted":
        place.update(position=3, requested_at="2026-11-08T00:00:00Z")
    return place


class Catalog(http.server.BaseHTTPRequestHandler):
    def send_json(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def waitlists(self, method):
        """The coordinator's waitlist routes: a login token for the list; a join keeps its place."""
        feature = self.path[len("/v1/waitlists/"):] if self.path.startswith("/v1/waitlists/") else None
        if feature is None:
            if not self.headers.get("Authorization"):
                return self.send_json(401, {"error": {"message": "login required"}})
            return self.send_json(200, {"data": [waitlist_place(self.server, name) for name in WAITLIST_TITLES]})
        if feature not in WAITLIST_TITLES:
            return self.send_json(404, {"error": {"message": "no such waitlist"}})
        if method == "POST":
            assert self.rfile.read(int(self.headers.get("Content-Length", "0"))) == b"{}"
            self.server.waitlist_joined.add(feature)
        return self.send_json(200, waitlist_place(self.server, feature))

    def do_POST(self):
        self.server.posts.append(self.path)
        if self.path.startswith("/v1/waitlists"):
            return self.waitlists("POST")
        if self.server.issue_codes:
            # A code the user must approve in the browser; it stays pending until cancelled.
            assert self.path in ("/v1/device/code", "/v1/device/token"), self.path
            body = {"status": "authorization_pending"} if self.path == "/v1/device/token" else {
                "device_code": "fixture-device", "user_code": "TEST-CODE", "expires_in": 60, "interval": 1,
                "verification_uri": f"http://127.0.0.1:{self.server.server_port}/link-page"}
            data = json.dumps(body).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        assert self.path == "/v1/device/code", self.path
        self.server.link_started.set()
        self.server.link_release.wait(10)
        try:
            self.send_response(503)
            self.end_headers()
            self.wfile.write(b"fixture login cancelled")
        except (BrokenPipeError, ConnectionResetError):
            # Cancelling the login drops the CLI's connection before this
            # fixture replies, so a disconnected client here is expected.
            pass

    def do_GET(self):
        self.server.reads.append(self.path)
        assert self.path not in ("/v1/releases/desktop", "/v1/provider/desktop"), "obsolete dashboard request"
        if self.path.startswith("/v1/waitlists"):
            return self.waitlists("GET")
        if self.path == "/v1/releases/latest":
            assert self.headers.get("Authorization") is None
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"version":"0.9.16","active":true,"changelog":"Faster recovery","created_at":"2026-10-02T00:00:00Z"}')
            return
        if self.path in ("/v1/stats", "/v1/leaderboard?metric=earnings&window=24h"):
            assert self.headers.get("Authorization") is None
            payload = {"total_tokens": 9007199254740993, "active_providers": 7,
                       "provider_regions": [{"region": "Tokyo", "country": "Japan",
                                             "latitude": 35, "longitude": 139, "providers": 7}]} if self.path == "/v1/stats" else {
                "metric": "earnings", "window": "24h", "entries": [{"rank": 1, "pseudonym": "fixture-provider", "tokens": 9007199254740993,
                             "earnings_micro_usd": 12345678}]}
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(payload).encode())
            return
        if self.path == "/v1/provider/account-earnings?limit=1000":
            authorization = self.headers.get("Authorization")
            account_authorization = "Bearer darkbloom-at-" + "a" * 64
            assert authorization in ("Bearer fixture-provider-token", "Bearer fixture-provider-token-2", account_authorization)
            if self.server.hold_insights:
                self.server.insights_started.set()
                self.server.insights_release.wait(10)
            payload = {"account_id":"fixture", "total_micro_usd":0, "count":1, "available_balance_micro_usd":0,
                "earnings":[{"id":1,"provider_key":"fixture-key","provider_id":"fixture-mac","model":"fixture-model","amount_micro_usd":0,"prompt_tokens":0,"completion_tokens":9007199254740993,"created_at":"2026-10-05T00:00:00Z"}]}
            if authorization == account_authorization:
                payload["email"] = "fixture@example.com"
            body = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"models":[]}')

    def do_DELETE(self):
        assert self.path == "/v1/device/token"
        assert self.headers.get("Authorization", "").startswith("Bearer darkbloom-at-")
        self.send_response(204)
        self.end_headers()

    def log_message(self, *_):
        pass


def copy_binary(source, destination):
    # A clone is instant on APFS; fall back to a byte copy elsewhere.
    if subprocess.run(["/bin/cp", "-c", str(source), str(destination)], capture_output=True).returncode != 0:
        shutil.copy2(source, destination)


def check_replacement_exit(binary, root, config, env):
    """A serve process exits once its executable is replaced, so launchd relaunches the new one."""
    copy = root / "replaceable" / "darkbloom"
    copy.parent.mkdir()
    copy_binary(binary, copy)
    env = dict(env, DARKBLOOM_DESKTOP_DIR=str(root / "replaceable-desktop"))
    with (root / "replaceable.log").open("w") as log:
        process = subprocess.Popen([str(copy), "desktop", "serve", "--config", str(config),
                                    "--replacement-check-seconds", "1"], env=env, stdout=log, stderr=log)
        try:
            discovery = root / "replaceable-desktop/connection.json"
            for _ in range(100):
                if discovery.exists() or process.poll() is not None:
                    break
                time.sleep(.1)
            assert discovery.exists(), (root / "replaceable.log").read_text()
            time.sleep(2.5)
            assert process.poll() is None, "API exited although its executable was unchanged"
            replacement = copy.with_name(".darkbloom.new")
            copy_binary(binary, replacement)
            os.replace(replacement, copy)
            assert process.wait(timeout=10) == 0, (root / "replaceable.log").read_text()
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def check_isolated_home(binary, root, server, env):
    """`cluster`, `sandbox`, `sandbox-logs` and `sandbox_setup` run this build's own commands, which read this Mac's
    pairing, Darkbloom Sandbox add-on and default provider.toml: here a home of their own, so nothing real is read or
    asked over the cable, and the setup's waitlist check reaches only the fixture coordinator."""
    home = root / "home"
    (home / ".config/darkbloom").mkdir(parents=True)
    config = home / ".config/darkbloom/provider.toml"
    config.write_text(f'[provider]\nname = "Isolated fixture"\nauto_update = false\n'
                      f'[coordinator]\nurl = "http://127.0.0.1:{server.server_port}"\n')
    env = dict(env, HOME=str(home), CFFIXED_USER_HOME=str(home), DARKBLOOM_DESKTOP_DIR=str(root / "isolated-desktop"),
               DARKBLOOM_SANDBOX_ROOT=str(root / "sandbox-addon"))
    with (root / "isolated.log").open("w") as log:
        process = subprocess.Popen([str(binary), "desktop", "serve", "--config", str(config)], env=env, stdout=log,
                                   stderr=log)
        try:
            discovery = root / "isolated-desktop/connection.json"
            for _ in range(100):
                if discovery.exists() or process.poll() is not None:
                    break
                time.sleep(.1)
            assert discovery.exists(), (root / "isolated.log").read_text()
            connection = json.loads(discovery.read_text())

            def request(path="state", body=None):
                req = urllib.request.Request(f'http://127.0.0.1:{connection["port"]}/control/v1/{path}',
                                             data=json.dumps(body).encode() if body else None,
                                             headers={"Content-Type": "application/json",
                                                      "Authorization": "Bearer " + connection["token"]})
                try:
                    with urllib.request.urlopen(req, timeout=45) as response:
                        return response.status, json.load(response)
                except urllib.error.HTTPError as error:
                    return error.code, json.load(error)

            code, cluster = request("cluster")
            assert code == 200 and cluster["schema"] == 1 and cluster["state"] == "not_paired", cluster
            assert cluster["exit_code"] == 6 and cluster["paired"] is False and "error" not in cluster, cluster
            assert {"role", "this_mac", "other_mac", "model", "mode", "split", "serves", "reason", "next", "lines",
                    "service"} <= set(cluster), cluster
            code, sandbox = request("sandbox")
            assert code == 200 and sandbox["state"] == "not_installed" and sandbox["installed"] is False, sandbox
            assert sandbox["last_update_check"] is None and "error" not in sandbox, sandbox
            code, logs = request("sandbox-logs")
            assert code == 200 and "error" not in logs and isinstance(logs["observed_at"], (int, float)), logs
            assert logs["lines"] and "not set up on this Mac" in logs["lines"][0], logs
            # A first setup asks the fixture whether the account was approved; waitlisted, it stops before anything
            # is checked, downloaded or installed, and says so in lines the app reads from `--json-events`.
            server.sandbox_waitlisted = True
            setup_id = str(uuid.uuid4())
            code, operation = request("actions", {"id": setup_id, "action": "sandbox_setup", "linux_slots": 1})
            assert code == 202 and operation["cancellable"], operation
            for _ in range(300):
                operation = [item for item in request()[1]["operations"] if item["id"] == setup_id][0]
                if operation["state"] != "running":
                    break
                time.sleep(.1)
            assert operation["state"] == "failed", operation
            assert any(line.startswith("You're on the Darkbloom Sandbox waitlist: #3 in line")
                       for line in operation["lines"]), operation
            assert "Nothing was installed." in operation["message"], operation
            assert "/v1/waitlists/sandbox" in server.reads, server.reads
            assert not (root / "sandbox-addon").exists()
        finally:
            process.terminate()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--hold", action="store_true", help="Keep the isolated API available for a manual Electron bridge check")
    args = parser.parse_args()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Catalog)
    server.reads = []
    server.posts = []
    server.waitlist_joined = set()
    server.sandbox_waitlisted = False
    server.link_started = threading.Event()
    server.issue_codes = False
    server.link_release = threading.Event()
    server.hold_insights = False
    server.insights_started = threading.Event()
    server.insights_release = threading.Event()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="darkbloom-desktop-test-") as temporary:
        root = Path(temporary)
        cache = root / "models"
        cache.mkdir()
        config = root / "provider.toml"
        config.write_text(f'''[provider]
name = "Desktop fixture"
auto_update = false
[coordinator]
url = "http://127.0.0.1:{server.server_port}"
[backend]
model_cache_directory = "{cache}"
idle_timeout_mins = 60
''')
        # A state file left behind by an older provider that has since exited.
        (root / "state.json").write_text(json.dumps({
            "schema": 1, "pid": 999999, "written_at": 1, "started_at": 1, "version": "0.0.1",
            "process_identity": {"pid": 999999, "start_time_micros": 1000000},
            "lifecycle": {"coordinator_acknowledged": False, "remaining": 0, "outcome": "serving"},
            "warm_models": [], "inference_active": False,
            "stats": {"requests_served": 0, "tokens_generated": 0, "usage_gaps": 0}}))
        env = dict(os.environ, DARKBLOOM_DESKTOP_DIR=str(root / "desktop"),
                   DARKBLOOM_AUTH_TOKEN_PATH=str(root / "auth"),
                   DARKBLOOM_STATE_FILE=str(root / "state.json"),
                   DARKBLOOM_LOCAL_DIR=str(root / "local"),
                   DARKBLOOM_NO_UPDATE_CHECK="1")
        with (root / "log").open("w") as log:
            process = subprocess.Popen([str(args.binary.resolve()), "desktop", "serve", "--config", str(config)], env=env, stdout=log, stderr=log)
            try:
                discovery = root / "desktop/connection.json"
                for _ in range(100):
                    if discovery.exists():
                        break
                    if process.poll() is not None:
                        raise AssertionError((root / "log").read_text())
                    time.sleep(.1)
                connection = json.loads(discovery.read_text())
                assert discovery.stat().st_mode & 0o077 == 0

                def request(path="state", body=None, auth=True, origin=None):
                    headers = {"Content-Type": "application/json"}
                    if auth:
                        headers["Authorization"] = "Bearer " + connection["token"]
                    if origin:
                        headers["Origin"] = origin
                    req = urllib.request.Request(f'http://127.0.0.1:{connection["port"]}/control/v1/{path}',
                                                 data=json.dumps(body).encode() if body else None, headers=headers)
                    try:
                        with urllib.request.urlopen(req, timeout=15) as response:
                            return response.status, json.load(response)
                    except urllib.error.HTTPError as error:
                        return error.code, json.load(error)

                assert request(auth=False)[0] == 401
                assert request(origin="https://untrusted.example")[0] == 401
                code, snapshot = request()
                assert code == 200 and snapshot["machine"]["name"] == "Desktop fixture", snapshot
                assert snapshot["state"] == "stopped" and not snapshot["linked"] and not snapshot["linked_elsewhere"]
                assert snapshot["machine"]["version"] == snapshot["version"] != "0.0.1", snapshot["machine"]
                code, release_history = request("release-history")
                assert code == 200 and "minimum_provider_version" not in release_history, release_history
                assert release_history["history"][0]["notes"] == "Faster recovery", release_history
                assert request("release")[1]["version"] == "0.9.16"
                assert server.reads.count("/v1/releases/latest") == 1, server.reads
                code, network = request("network")
                assert code == 200 and network["total_tokens"] == "9007199254740993", network
                assert network["provider_regions"][0]["region"] == "Tokyo", network
                code, leaders = request("leaderboard")
                assert code == 200 and leaders["entries"][0]["earnings_micro_usd"] == "12345678", leaders
                assert leaders["metric"] == "earnings" and leaders["window"] == "24h", leaders
                assert leaders["entries"][0]["tokens"] == "9007199254740993", leaders
                initial_account = snapshot["account_revision"]
                assert request("insights-week")[0] == 401
                base = f"http://127.0.0.1:{server.server_port}"

                def save_token(token, issued_by=base):
                    """The provider token as `login` saves it, with the record of the coordinator that issued it."""
                    (root / "auth").write_text(token)
                    (root / "auth").chmod(0o600)
                    record = root / "auth.issuer.json"
                    if issued_by is None:
                        record.unlink(missing_ok=True)
                        return
                    record.write_text(json.dumps({"tokenHash": hashlib.sha256(token.encode()).hexdigest(),
                                                  "coordinatorURL": issued_by + "/v1/device/token"}))
                    record.chmod(0o600)

                # A token with no issuer record counts as the build's own coordinator's, and one another coordinator
                # issued is that one's: neither links this Mac here, no account read sends it to this coordinator,
                # and `link` says to unlink first.
                for issuer in (None, "https://elsewhere.invalid"):
                    save_token("fixture-provider-token", issued_by=issuer)
                    elsewhere = request()[1]
                    assert not elsewhere["linked"] and elsewhere["linked_elsewhere"], elsewhere
                    assert elsewhere["account_revision"] == initial_account, elsewhere
                    assert request("insights-week")[0] == 401
                code, operation = request("actions", {"id": str(uuid.uuid4()), "action": "link"})
                assert code == 202, operation
                for _ in range(40):
                    snapshot = request()[1]
                    if snapshot["operations"][0]["state"] != "running": break
                    time.sleep(.1)
                refused = snapshot["operations"][0]
                assert refused["state"] == "failed", refused
                assert refused["message"] == ("This Mac's saved login is for another coordinator, so it isn't sent to "
                                              "this one. Unlink this Mac, then link it again."), refused
                save_token("fixture-provider-token")
                linked_snapshot = request()[1]
                assert linked_snapshot["linked"] and not linked_snapshot["linked_elsewhere"], linked_snapshot
                assert linked_snapshot["account_revision"] != initial_account
                assert "fixture-provider-token" not in json.dumps(linked_snapshot)
                for resource, window in (("insights-week", "7d"), ("insights-month", "30d")):
                    code, insights = request(resource)
                    assert code == 200 and insights["window"] == window, insights
                    assert insights["lifetime"]["completion_tokens"] == "9007199254740993"
                save_token("fixture-provider-token-2")
                server.hold_insights = True
                inflight_result = []
                inflight = threading.Thread(target=lambda: inflight_result.append(request("insights-week")))
                inflight.start()
                assert server.insights_started.wait(5), "insights request did not reach fixture"
                (root / "auth").unlink()
                server.insights_release.set()
                inflight.join(10)
                assert inflight_result and inflight_result[0][0] == 401, inflight_result
                server.hold_insights = False
                assert request()[1]["account_revision"] != linked_snapshot["account_revision"]
                assert request("insights-week")[0] == 401
                # Native dashboard sign-out must leave provider linkage intact.
                save_token("fixture-provider-token")
                account_file = root / "desktop" / ("account-" + hashlib.sha256(base.encode()).hexdigest() + ".json")
                account_file.write_text(json.dumps({"base":base,"token":"darkbloom-at-" + "a" * 64,"expiresAt":time.time()+86400-978307200}))
                account_file.chmod(0o600)
                assert request()[1]["account"]["signed_in"] is True
                for _ in range(40):
                    snapshot = request()[1]
                    if snapshot["account"].get("email") == "fixture@example.com": break
                    time.sleep(.1)
                assert snapshot["account"].get("email") == "fixture@example.com", snapshot["account"]
                assert json.loads(account_file.read_text())["email"] == "fixture@example.com"
                assert "darkbloom-at-" not in json.dumps(snapshot), "account token leaked to renderer"
                code, signout = request("actions", {"id":str(uuid.uuid4()),"action":"account-signout"})
                assert code == 202, signout
                for _ in range(40):
                    snapshot = request()[1]
                    if snapshot["operations"][0]["state"] != "running": break
                    time.sleep(.1)
                assert snapshot["operations"][0]["state"] == "succeeded", snapshot
                assert snapshot["linked"] and not snapshot["account"]["signed_in"], snapshot
                assert not snapshot["account"].get("email"), "signed-out identity remained visible"
                assert (root / "auth").read_text() == "fixture-provider-token"
                assert not account_file.exists()
                assert request("insights-week")[0] == 401
                (root / "auth").unlink()
                code, rejected = request("actions", {"id": str(uuid.uuid4()), "action": "start", "models": ["--force"]})
                assert code == 400 and rejected["error"] == "Invalid model ID", rejected
                code, malformed = request("actions", {"action": "start"})
                assert code == 400 and malformed["error"] == "Invalid request body", malformed
                code, oversized = request("actions", {"id": str(uuid.uuid4()), "action": "settings", "name": "x" * 17000})
                assert code == 413, (code, oversized)
                code, unknown = request("not-a-resource")
                assert code == 404 and unknown["error"] == "Unknown resource", unknown
                streams = []
                try:
                    for _ in range(8):
                        stream = http.client.HTTPConnection("127.0.0.1", connection["port"], timeout=15)
                        stream.request("GET", "/control/v1/events", headers={"Authorization": "Bearer " + connection["token"]})
                        assert stream.getresponse().status == 200
                        streams.append(stream)
                    code, limited = request("events")
                    assert code == 429, (code, limited)
                finally:
                    for stream in streams:
                        stream.close()
                action = {"id": str(uuid.uuid4()), "action": "settings", "revision": snapshot["settings"]["revision"],
                          "name": "Updated fixture", "idle_minutes": 15, "auto_update": False}
                code, operation = request("actions", action)
                assert code == 202, operation
                for _ in range(40):
                    snapshot = request()[1]
                    if snapshot["operations"][0]["state"] != "running":
                        break
                    time.sleep(.1)
                assert snapshot["operations"][0]["state"] == "succeeded", snapshot
                assert snapshot["settings"]["name"] == "Updated fixture"
                before = hashlib.sha256(config.read_bytes()).hexdigest()
                assert request("actions", action)[1]["id"] == operation["id"]
                assert hashlib.sha256(config.read_bytes()).hexdigest() == before
                conflict = dict(action, name="Unexpected overwrite")
                assert request("actions", conflict)[0] == 400
                link_id = str(uuid.uuid4())
                assert request("actions", {"id": link_id, "action": "link"})[0] == 202
                assert server.link_started.wait(10), "Native login did not reach the local server"
                code, cancelling = request("actions", {"id": str(uuid.uuid4()), "action": "cancel", "operation": link_id})
                assert code == 202 and cancelling["state"] == "running", cancelling
                assert not cancelling["cancellable"], cancelling
                server.link_release.set()
                for _ in range(40):
                    snapshot = request()[1]
                    if snapshot["operations"][0]["state"] != "running":
                        break
                    time.sleep(.1)
                assert snapshot["operations"][0]["state"] == "cancelled", snapshot
                assert not snapshot["linked"] and snapshot["link"] is None, snapshot
                # The app shows the code and opens the link page only when the user asks for it.
                server.issue_codes = True
                link_id = str(uuid.uuid4())
                assert request("actions", {"id": link_id, "action": "link"})[0] == 202
                for _ in range(50):
                    snapshot = request()[1]
                    if snapshot.get("link") and snapshot["link"].get("code"):
                        break
                    time.sleep(.1)
                assert snapshot["link"]["code"] == "TEST-CODE", snapshot
                assert snapshot["link"]["url"].endswith("/link-page"), snapshot
                time.sleep(2)
                assert "/link-page" not in server.reads, "the link page was opened without a click"
                assert request("actions", {"id": str(uuid.uuid4()), "action": "cancel", "operation": link_id})[0] == 202
                for _ in range(40):
                    snapshot = request()[1]
                    if snapshot["operations"][0]["state"] != "running":
                        break
                    time.sleep(.1)
                assert snapshot["operations"][0]["state"] == "cancelled", snapshot
                server.issue_codes = False

                def finished(operation_id, path_request=request, seconds=30):
                    for _ in range(int(seconds * 10)):
                        current = path_request()[1]
                        found = [item for item in current["operations"] if item["id"] == operation_id]
                        if found and found[0]["state"] != "running":
                            return found[0], current
                        time.sleep(.1)
                    raise AssertionError(f"{operation_id} still running")

                # Feature waitlists: the CLI's own client, with this Mac's login token, against the fixture.
                code, waitlists = request("waitlists")
                assert code == 200 and waitlists == {"data": [], "code": "login", "error":
                    "Link this Mac to your Darkbloom account first: darkbloom login"}, waitlists
                (root / "auth").write_text("fixture-provider-token")
                (root / "auth").chmod(0o600)
                code, waitlists = request("waitlists")
                assert code == 200 and [entry["feature"] for entry in waitlists["data"]] == ["cluster", "sandbox"], waitlists
                assert waitlists["data"][1]["status"] == "none" and "error" not in waitlists, waitlists
                join_id = str(uuid.uuid4())
                assert request("actions", {"id": join_id, "action": "waitlist_join", "feature": "sandboxes"})[0] == 202
                joined, snapshot = finished(join_id)
                assert joined["state"] == "succeeded", joined
                assert joined["message"].startswith("You're on the Darkbloom Sandbox waitlist: #3 in line"), joined
                assert server.posts.count("/v1/waitlists/sandbox") == 1, server.posts
                # The join makes the next read ask again.
                assert request("waitlists")[1]["data"][1]["status"] == "waitlisted"
                code, refused = request("actions", {"id": str(uuid.uuid4()), "action": "waitlist_join", "feature": "Sandbox"})
                assert code == 400 and refused["error"] == "Invalid waitlist", refused
                (root / "auth").unlink()

                # How this Mac serves: provider.toml's [local], written with the CLI's own writers.
                local = snapshot["local"]
                assert set(local) == {"mode", "me_first", "me_first_idle_minutes", "route", "route_key", "port", "bind",
                                      "paused_until"}, local
                assert local["mode"] is None and local["me_first"] is True and local["me_first_idle_minutes"] == 2, local
                assert local["port"] is None and local["bind"] == "127.0.0.1" and local["paused_until"] is None, local
                assert isinstance(local["route_key"], bool) and local["route"] in ("this-mac", "my-macs"), local
                assert {"cluster", "cluster_session", "sandbox", "waitlists", "local_serving", "tool_setup",
                        "update_rollback"} <= set(snapshot["capabilities"]), snapshot["capabilities"]
                settings_id = str(uuid.uuid4())
                assert request("actions", {"id": settings_id, "action": "local_settings", "me_first": False,
                                           "me_first_idle_minutes": 30})[0] == 202
                saved, snapshot = finished(settings_id)
                assert saved["state"] == "succeeded" and saved["message"].startswith("Saved."), saved
                assert snapshot["local"]["me_first"] is False and snapshot["local"]["me_first_idle_minutes"] == 30, snapshot["local"]
                assert "me_first = false" in config.read_text() and "me_first_idle_minutes = 30" in config.read_text()
                route_id = str(uuid.uuid4())
                assert request("actions", {"id": route_id, "action": "route", "route": "this-mac"})[0] == 202
                routed, snapshot = finished(route_id)
                assert routed["state"] == "succeeded" and routed["message"].startswith("✓ Saved."), routed
                assert re.search(r"""^route = ["']this-mac["']$""", config.read_text(), re.M), config.read_text()
                assert snapshot["local"]["route"] == "this-mac", snapshot["local"]
                code, refused = request("actions", {"id": str(uuid.uuid4()), "action": "route_key", "key": "two words"})
                assert code == 400 and "two words" not in refused["error"], refused
                code, refused = request("actions", {"id": str(uuid.uuid4()), "action": "start", "models": ["m"],
                                                    "local": True, "network": True})
                assert code == 400 and refused["error"].startswith("Choose one way to serve"), refused

                check_isolated_home(args.binary.resolve(), root, server, env)
                check_replacement_exit(args.binary.resolve(), root, config, env)
                print("desktop-api: authentication, isolation, account insights, exact counters, state, settings, idempotency, cancellation, validation, error statuses, waitlists, local serving, cluster and sandbox resources, sandbox setup events, and replaced-executable exit passed")
                if args.hold:
                    print("DARKBLOOM_DESKTOP_DIR=" + str(root / "desktop"), flush=True)
                    input("Press Enter to stop the isolated API: ")
            finally:
                server.link_release.set()
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
    server.shutdown()


if __name__ == "__main__":
    main()
