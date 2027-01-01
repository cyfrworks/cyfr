# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
"""A stand-in for what a release is written to: GitHub's releases and the
registry, as much of them as a release's run asks, on this computer alone.

It keeps to what the release goes by. A draft is listed for whoever may write,
and is there for nobody else. A file is uploaded to another address, is had from
a third that takes no token, and is there by its name from when its upload
begins. An image is an index, which names a manifest for each system, which names
a configuration and layers. Each is had by whoever brings a token, which anybody
is given where the image is not private.

`cut` ends the run that writes at one of its writes: either once it is done,
where the answer alone is lost, or half way, where a file is there without its
bytes and anything else was not done. From then on that run is answered nothing,
as when its machine is gone, until `mend`. `trouble` has each write from
one on answered otherwise the first time, and the run go on: `lost`, where it is
done and no answer comes, `502`, where it is done half way, and `429`, where it is
not done and is to come later.
With `busy` each thing that publish.py reads is refused the first time it is asked.

    python3 -I tests/lib/release_standin.py
        Is one by itself: prints where it is, and goes with who started it.
"""
import hashlib, json, re, sys, threading, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = "may-write"
REPO = "/repos/cyfrworks/cyfr"


class Standin:
    def __init__(self, looks=lambda it, what: None):
        """`looks` is told after each write what was done, as the one outside."""
        self.releases, self.private = {}, set()
        # Of each image its names, its manifests and its parts. What is withheld
        # is told of to whoever asks for it by HEAD, and not handed out.
        self.images, self.withheld = {}, set()
        self.troubled, self.busy, self.before_shown = None, None, None
        self.writes, self.at, self.half, self.gone = [], None, False, False
        self.looks, self.lock, self.last = looks, threading.RLock(), 0
        handler = type("Handler", (Handler,), {"its": self})
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.server.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        self.registry = f"127.0.0.1:{self.server.server_port}/cyfrworks"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def cut(self, at, half):
        self.at, self.half = at, half

    def mend(self):
        self.at, self.gone = None, False

    def trouble(self, kind, begins):
        self.troubled = (kind, begins, set())

    def push(self, image, of, systems=("linux/amd64", "linux/arm64")):
        """An image that is another for each `of`, by its digest alone."""
        held = self.images.setdefault(image, {"names": {}, "manifests": {}, "parts": {}})

        def put(it):
            data = json.dumps(it).encode()
            digest = f"sha256:{hashlib.sha256(data).hexdigest()}"
            held["manifests"][digest] = data
            return {"digest": digest, "size": len(data)}

        def part(what):
            data = f"{image} {of} {what}".encode()
            digest = f"sha256:{hashlib.sha256(data).hexdigest()}"
            held["parts"][digest] = data
            return {"digest": digest, "size": len(data)}
        return put({"manifests": [{**put({"config": part(f"{system} config"), "layers": [part("shared"), part(f"{system} layer")]}),
                                   "platform": dict(zip(("os", "architecture"), system.split("/")))} for system in systems]})["digest"]

    def number(self):
        self.last += 1
        return self.last

    def public(self):
        """The releases anybody sees."""
        return [it for it in self.releases.values() if not it["draft"]]

    def write(self, what, does, begins=None):
        """One write: what it answers, or nothing where the run ends at it."""
        with self.lock:
            nth = len(self.writes)
            kind, first, had = self.troubled or ("", nth + 1, None)
            if nth >= first and what not in had:
                had.add(what)
                if kind == "429":
                    raise Later(429)
                if kind == "502":
                    if begins:
                        begins()
                    raise Later(502)
                does()
                self.writes.append(what)
                self.looks(self, what)
                raise Gone
            ends = nth == self.at
            if ends and self.half:
                if begins:
                    begins()
                what = f"{what}, half way"
            else:
                said = does()
            self.writes.append(what)
            self.looks(self, what)
            if ends:
                self.gone = True
                raise Gone
            return said


class Gone(Exception):
    pass


class Later(Exception):
    pass


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def say(self, code, body=None, **headers):
        data = body if isinstance(body, bytes) else b"" if body is None else json.dumps(body).encode()
        self.send_response(code)
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def answer(self):
        size = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(size)
        where = urllib.parse.urlsplit(self.path)
        asked = dict(urllib.parse.parse_qsl(where.query))
        self.may_write = self.headers.get("Authorization", "").split(" ")[-1] == TOKEN
        try:
            if self.may_write and self.its.gone:
                raise Gone
            with self.its.lock:
                # What publish.py reads: of GitHub by its name, of the registry as nobody.
                reads = self.command in ("GET", "HEAD") and (self.headers.get("User-Agent") == "cyfr-release" or where.path.startswith("/v2/") and not self.may_write)
                if self.its.busy is not None and reads and (self.command, self.path) not in self.its.busy:
                    self.its.busy.add((self.command, self.path))
                    raise Later(503)
                self.route(re.sub("^/(api/v3|api/uploads|uploads)(?=/)", "", where.path), asked, body)
        except Gone:
            self.close_connection = True
        except Later as why:
            self.say(why.args[0], {"message": "later"}, Retry_After="0")
        except KeyError:
            self.say(404, {"message": "Not Found"})

    do_GET = do_HEAD = do_POST = do_PATCH = do_DELETE = do_PUT = answer

    # ── GitHub ───────────────────────────────────────────────────

    def shown(self, it):
        at = f"{self.its.url}{REPO}/releases/{it['id']}"
        return {**{key: it[key] for key in ("id", "tag_name", "name", "body", "draft", "prerelease", "published_at")},
                "url": at, "html_url": at, "upload_url": f"{self.its.url}/uploads{REPO}/releases/{it['id']}/assets{{?name,label}}"}

    def one(self, number):
        it = self.its.releases[int(number)]
        if it["draft"] and not self.may_write:
            raise KeyError
        return it

    def route(self, path, asked, body):
        its, does = self.its, self.command
        if does not in ("GET", "HEAD") and not self.may_write:
            return self.say(403, {"message": "Forbidden"})
        page = int(asked.get("page", 1)) - 1
        size = int(asked.get("per_page", 30))

        if path == f"{REPO}/actions/workflows/full.yml/runs":
            return self.say(200, {"workflow_runs": [{"event": "push", "head_branch": "main", "run_number": 1, "status": "completed",
                                                     "conclusion": "success", "html_url": "https://github.com/a-run"}]})
        if path == f"{REPO}/releases" and does == "GET":
            seen = [self.shown(it) for it in reversed(its.releases.values()) if self.may_write or not it["draft"]]
            return self.say(200, seen[page * size:(page + 1) * size])
        if path == f"{REPO}/releases" and does == "POST":
            given, number = json.loads(body), its.number()

            def made():
                its.releases[number] = {"id": number, "tag_name": given["tag_name"], "name": given.get("name"), "body": given.get("body"),
                                        "draft": bool(given.get("draft")), "prerelease": bool(given.get("prerelease")), "published_at": None, "assets": {}}
                return its.releases[number]
            return self.say(201, self.shown(its.write("a draft is made" if given.get("draft") else "a release is made", made)))
        if of := re.fullmatch(REPO + "/releases/tags/(.+)", path):
            return self.say(200, self.shown(next((it for it in its.public() if it["tag_name"] == of[1]), None) or {}["none"]))
        if of := re.fullmatch(REPO + r"/releases/assets/(\d+)", path):
            held, number = next(((it, int(of[1])) for it in its.releases.values() if int(of[1]) in it["assets"]), (None, None))
            self.one(held["id"] if held else -1)
            asset = held["assets"][number]
            if does == "DELETE":
                its.write(f"{asset['name']} is removed", lambda: held["assets"].pop(number))
                return self.say(204)
            return self.say(302, Location=f"{its.url}/files/{number}")
        if of := re.fullmatch(REPO + r"/releases/(\d+)/assets", path):
            release = self.one(of[1])
            if does == "GET":
                seen = [{key: value for key, value in it.items() if key != "data"} for it in release["assets"].values()]
                return self.say(200, seen[page * size:(page + 1) * size])
            name, number = asked["name"], its.number()
            if any(it["name"] == name for it in release["assets"].values()):
                return self.say(422, {"message": "already_exists"})
            asset = {"id": number, "name": name, "state": "uploaded", "size": len(body), "digest": f"sha256:{hashlib.sha256(body).hexdigest()}", "data": body}
            its.write(f"{name} is uploaded", lambda: release["assets"].update({number: asset}),
                      lambda: release["assets"].update({number: {**asset, "state": "starter", "size": 0, "digest": None, "data": b""}}))
            return self.say(201, {"id": number, "name": name})
        if of := re.fullmatch(REPO + r"/releases/(\d+)", path):
            release = self.one(of[1])
            if does == "GET":
                return self.say(200, self.shown(release))
            if does == "DELETE":
                its.write("the draft is removed" if release["draft"] else "the release is removed", lambda: its.releases.pop(release["id"]))
                return self.say(204)
            given = json.loads(body)
            shows = release["draft"] and given.get("draft") is False
            if shows and its.before_shown:
                its.before_shown(release)

            def changed():
                release.update({key: given[key] for key in ("draft", "prerelease", "name", "body", "tag_name") if key in given})
                if shows:
                    release["published_at"] = f"2027-01-01T00:00:{its.number():02}Z"
                return release
            return self.say(200, self.shown(its.write("the release is shown" if shows else "the release is changed", changed)))
        if of := re.fullmatch(r"/files/(\d+)", path):
            # Where the bytes are, a token is refused.
            if "Authorization" in self.headers:
                return self.say(400, {"message": "one way to sign in, and not two"})
            return self.say(200, next(it["assets"][int(of[1])]["data"] for it in its.releases.values() if int(of[1]) in it["assets"]))

        # ── the registry ─────────────────────────────────────────
        if path == "/token":
            # GitHub's refuses it already for an image that is private.
            if asked["scope"].split(":")[1].removeprefix("cyfrworks/") in its.private:
                return self.say(403, {"errors": [{"code": "DENIED"}]})
            return self.say(200, {"token": "anybody"})
        if of := re.fullmatch(r"/v2/cyfrworks/([a-z-]+)/(manifests|blobs)/(.+)", path):
            # What is answered is what is held here, and nothing of what was asked.
            image = next((it for it in its.images if it == of[1]), None) or {}["none"]
            kind, name, held = of[2], of[3], its.images[image]
            if does == "PUT":
                digest = next((it for it in held["manifests"] if it == body.decode()), None) or {}["none"]
                its.write(f"{image}:{name} is named", lambda: held["names"].update({name: digest}))
                return self.say(201)
            if "Authorization" not in self.headers:
                return self.say(401, WWW_Authenticate=f'Bearer realm="{its.url}/token",service="it",scope="repository:cyfrworks/{image}:pull"')
            if kind == "blobs":
                if name in its.withheld and does == "GET":
                    raise Later(503)
                return self.say(200, held["parts"][name])
            manifest = held["manifests"][name if name.startswith("sha256:") else held["names"][name]]
            return self.say(200, manifest, Docker_Content_Digest=f"sha256:{hashlib.sha256(manifest).hexdigest()}")
        raise KeyError


if __name__ == "__main__":
    print(Standin().url, flush=True)
    sys.stdin.read()
