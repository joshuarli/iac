import base64
import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from tools.iac.accept import verify_files
from tools.iac.adapters import RenderedFile, stuff
from tools.iac.inventory import Inventory
from tools.iac.transport import CommandResult, TransportError

ROOT = Path(__file__).resolve().parents[1]
LIVE = {
    "/etc/init.d/stuff-reader-tunnel": "d34b3ad88ba4918fe2796e45c35c466e38ce97495ce4fc6ed68c695dd9de7417",
    "/etc/init.d/stuff-replica-sync": "6ad55a3ad100fef2e78e8b6a2057803e13b72183173986c7c0ca007e37254734",
    "/etc/init.d/stuff-store": "cdda68a6b6b5cd5a09676e3eefe8cfdc97656603b220e4879030bb87fa8924ac",
    "/etc/init.d/stuff-store-tunnel": "f1ee5d56255d9d3315c5a0c40ed12072e3333783e645095b572bca9ef3d4a83b",
    "/etc/init.d/stuff-native": "205e8768a5e5d275f98d9ff116614152bf68172e046932e0225e3a55054b67df",
    "/etc/init.d/stuff-store@stuff-primary": "f78b4f4597a8a476d4c16097a5d9b9eca47b6496b2eb9d19cbf0440427c1c91d",
    "/etc/conf.d/stuff-native.publisher": "015c50d4d86fa70f6912774cd5a28a35aa88e3bfc5708ccdb240532a864d7f25",
    "/etc/conf.d/stuff-native.reader-a": "b1b1883e3771874f30af3e0651919589b7e41b05acb444c1de66e5e7754b453a",
    "/etc/conf.d/stuff-native.reader-b": "f4aba15534d44b9f834a01e422d7717237ac66781f6548e4fc9c33341d3ddef5",
    "/etc/init.d/stuff-primary-vm": "98791408178ea382a02f853b9f291e801d3ed56dc6af84014c1e5c06f1ef0852",
    "/etc/init.d/stuff-primary-vm-watchdog": "b3bda05f942c43cf370f90926862a9ac8fc70ed410f5d692babf7b822817c5a8",
    "/etc/conf.d/stuff-primary-vm": "d52d7674f76cd1a208b00ddc84697f24f589f7bd5a3b68f599826d9ec8adc6c2",
}
UNIFIED = "stuff.17166969.xyz"
PUBLICATION = "stuff-publish.17166969.xyz"
TUNNEL = "5656ecc8-b9bd-4d70-8adb-14ff8cc91631"


def sha256(body: bytes) -> str:
    return hashlib.sha256(body).hexdigest()


class FakeTransport:
    def __init__(
        self,
        files: dict[tuple[str, str], tuple[int, str, str]],
        digest: dict[tuple[str, str], str] | None = None,
    ) -> None:
        self.files = files
        self.digest = digest or {}

    def run(self, host, script):
        for (host_id, path), (mode, owner, group) in self.files.items():
            if host_id == host.id and path in script.split():
                value = self.digest.get((host_id, path), hashlib.sha256(b"").hexdigest())
                return CommandResult(stdout=f"{mode:o} {owner} {group}\n{value}  {path}\n", stderr="")
        raise TransportError(host.id, "command exited 1: missing")


class FakeLive:
    def __init__(self, pages, ssh):
        self.pages = pages
        self.scripts = ssh
        self.requested = []

    def http(self, url, *, method="GET", headers=None):
        self.requested.append(url)
        if url not in self.pages:
            raise AssertionError(f"unexpected request {url}")
        return self.pages[url]

    def ssh(self, host, script):
        for marker, output in self.scripts.items():
            if marker in script:
                return output
        raise AssertionError(f"unexpected script on {host}: {script}")


def response(body: bytes, status: int = 200, content_type: str = "application/json"):
    return stuff.Response(status, {"content-type": content_type}, body)


def document(value) -> bytes:
    return json.dumps(value).encode()


def healthz(role: str, status: str = "ok", authority: str | None = None) -> bytes:
    checks = {"store": {"status": "ok", "ms": 1}}
    if role == "publisher":
        checks["authority"] = {"status": "ok", "detail": authority or "native", "ms": 0}
    return document({"status": status, "service": "stuff", "role": role, "release": stuff.RELEASE, "checks": checks})


def identity(role: str, authority: str | None = None) -> bytes:
    value = {
        "role": role,
        "release": stuff.RELEASE,
        "sourceCommit": stuff.SOURCE_REVISION,
        "artifactSha256": stuff.ARTIFACT_SHA256,
        "authority": None if authority is None else {"publication": authority, "generation": 2},
    }
    return document(value)


def dns_documents(cloudflare, overrides=None) -> bytes:
    overrides = overrides or {}
    record = {
        "type": "CNAME",
        "content": f"{cloudflare.tunnel}.cfargotunnel.com",
        "proxied": True,
    }
    parts = []
    for name in (*cloudflare.routes, cloudflare.publication_host):
        current = dict(record)
        if name == cloudflare.publication_host:
            current = {"type": "A", "content": "100.68.104.43", "proxied": False}
        current.update(overrides.get(name, {}))
        parts.append(
            document(
                {
                    "success": True,
                    "result": [{"name": name, **current}],
                }
            )
        )
    return b"".join(parts)


def good_pages(cloudflare):
    crate = b"crate-body"
    crate_digest = sha256(crate)
    npm_tarball = b"npm-tarball-body"
    npm_integrity = base64.b64encode(hashlib.sha512(npm_tarball).digest()).decode()
    wheel = b"wheel-body"
    wheel_digest = sha256(wheel)
    oci_digest = sha256(b"oci-config")
    oci_layer = b"oci-layer-body"
    oci_layer_digest = sha256(oci_layer)
    mirror_body = b"mirror-large-body"
    mirror_digest = sha256(mirror_body)
    pages = {
        f"https://{UNIFIED}/healthz": response(healthz("reader")),
        f"https://{cloudflare.hosts['cargo']}/current/catalog.json": response(
            document({"generation": "cargo-gen", "packages": [{"name": "abscissa_core", "versions": [{"version": "0.9.0", "yanked": False}]}]})
        ),
        f"https://{cloudflare.hosts['cargo']}/generations/cargo-gen/crates-io/ab/sc/abscissa_core": response(
            document({"name": "abscissa_core", "vers": "0.9.0", "cksum": crate_digest})
        ),
        f"https://{cloudflare.hosts['cargo_blobs']}/blobs/{crate_digest}.crate": response(crate),
        f"https://{cloudflare.hosts['npm']}/current/catalog.json": response(
            document({"generation": "npm-gen", "packages": [{"name": "@ampproject/remapping", "versions": [{"version": "2.3.0", "yanked": False}]}]})
        ),
        f"https://{cloudflare.hosts['npm']}/generations/npm-gen/@ampproject%2Fremapping": response(
            document(
                {
                    "dist-tags": {"latest": "2.3.0"},
                    "versions": {
                        "2.3.0": {
                            "dist": {
                                "tarball": f"https://{cloudflare.hosts['npm']}/current/-/tarballs/t.tgz",
                                "integrity": f"sha512-{npm_integrity}",
                                "shasum": hashlib.sha1(npm_tarball).hexdigest(),
                            }
                        }
                    },
                }
            )
        ),
        f"https://{cloudflare.hosts['npm']}/current/-/tarballs/t.tgz": response(npm_tarball),
        f"https://{cloudflare.hosts['pypi']}/current/catalog.json": response(
            document({"generation": "pypi-gen", "packages": [{"name": "annotated-doc", "versions": [{"version": "0.0.6", "yanked": False}]}]})
        ),
        f"https://{cloudflare.hosts['pypi']}/generations/pypi-gen/simple/annotated-doc/": response(
            (
                '<a href="../../wheels/annotated_doc-0.0.6-py3-none-any.whl#sha256='
                f'{wheel_digest}">wheel</a>'
            ).encode(),
            content_type="text/html",
        ),
        f"https://{cloudflare.hosts['pypi']}/generations/pypi-gen/wheels/annotated_doc-0.0.6-py3-none-any.whl": response(wheel),
        f"https://{cloudflare.hosts['oci']}/current/catalog.json": response(
            document({"generation": "oci-gen", "packages": [{"name": "example/app", "latest": "stable", "versions": [{"version": "stable"}]}]})
        ),
        f"https://{cloudflare.hosts['oci']}/v2/example/app/manifests/stable": response(
            document({"manifests": [{"digest": "sha256:" + oci_digest}]})
        ),
        f"https://{cloudflare.hosts['oci']}/v2/example/app/manifests/sha256:{oci_digest}": response(
            document(
                {
                    "config": {"digest": "sha256:" + oci_digest},
                    "layers": [{"digest": "sha256:" + oci_layer_digest}],
                }
            )
        ),
        f"https://{cloudflare.hosts['oci_blobs']}/sha256/{oci_layer_digest}": response(oci_layer),
        f"https://{cloudflare.hosts['mirror']}/current/catalog.json": response(
            document(
                {
                    "generation": "mirror-gen",
                    "artifacts": [
                        {"file": "small.tar.xz", "bytes": 1, "sha256": sha256(b"s")},
                        {"file": "large.tar.xz", "bytes": len(mirror_body), "sha256": mirror_digest},
                    ]
                }
            )
        ),
        f"https://{cloudflare.hosts['mirror']}/generations/mirror-gen/SHA256SUMS": response(
            f"{mirror_digest}  large.tar.xz\n{sha256(b's')}  small.tar.xz\n".encode()
        ),
        f"https://{cloudflare.hosts['mirror']}/generations/mirror-gen/large.tar.xz": response(mirror_body),
    }
    scripts = {
        "dns_records": dns_documents(cloudflare).decode(),
        "aws-sigv4": "".join(
            f"{bucket} 200 {'404' if bucket == stuff.BLOB_BUCKET else '200'}\n" for bucket in cloudflare.buckets
        ),
        "TUNNEL_TOKEN": f"{cloudflare.account}\n{cloudflare.tunnel}\n4\n",
        "8095": (
            "8095 "
            + identity("publisher", "native").decode()
            + "\n8091 "
            + identity("reader").decode()
            + "\n8093 "
            + identity("reader").decode()
            + f"\n{stuff.ARTIFACT_SHA256}  {stuff.ARTIFACT_PATH}\n"
        ),
        "stuff-publish": healthz("publisher").decode(),
    }
    return pages, scripts


class CloudflareTests(unittest.TestCase):
    def test_identities(self) -> None:
        cloudflare = stuff.load_cloudflare(ROOT)
        self.assertEqual(cloudflare.zone, "17166969.xyz")
        self.assertEqual(cloudflare.tunnel, TUNNEL)
        self.assertEqual(cloudflare.worker, "stuff-failover")
        self.assertEqual(cloudflare.publication_host, PUBLICATION)
        self.assertEqual(len(cloudflare.routes), 8)
        self.assertEqual(cloudflare.buckets, stuff.BUCKETS)
        self.assertEqual(stuff._declared(cloudflare), [])

    def test_declared_rejects_route_drift(self) -> None:
        cloudflare = stuff.load_cloudflare(ROOT)
        drifted = stuff.Cloudflare(
            zone=cloudflare.zone,
            zone_id=cloudflare.zone_id,
            account=cloudflare.account,
            tunnel=cloudflare.tunnel,
            worker=cloudflare.worker,
            publication_host=cloudflare.publication_host,
            routes=cloudflare.routes[:-1],
            buckets=cloudflare.buckets,
            hosts=cloudflare.hosts,
        )
        self.assertEqual(len(stuff._declared(drifted)), 1)

    def test_rejects_publication_route_and_unknown_key(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "inventory" / "shared").mkdir(parents=True)
        path = root / stuff.SHARED
        body = (
            '[zone]\nname = "a"\nid = "b"\n[tunnel]\naccount = "c"\nid = "d"\n'
            '[worker]\nname = "w"\npublication_host = "p"\nroutes = [%s]\nbuckets = ["b"]\n'
            '[hosts]\nunified = "u"\ncargo = "c"\ncargo_blobs = "cb"\nnpm = "n"\npypi = "py"\n'
            'oci = "o"\noci_blobs = "ob"\nmirror = "m"\n'
        )
        path.write_text("schema = 1\n" + body % '"p"', encoding="utf-8")
        with self.assertRaisesRegex(stuff.AdapterError, "must not be a routed host"):
            stuff.load_cloudflare(root)
        path.write_text("schema = 1\nextra = 1\n" + body % '"u"', encoding="utf-8")
        with self.assertRaisesRegex(stuff.AdapterError, "unknown top-level key"):
            stuff.load_cloudflare(root)

    def test_rejects_wrong_schema(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "inventory" / "shared").mkdir(parents=True)
        (root / stuff.SHARED).write_text("schema = 2\n", encoding="utf-8")
        with self.assertRaisesRegex(stuff.AdapterError, "schema"):
            stuff.load_cloudflare(root)


class RenderTests(unittest.TestCase):
    def render(self):
        inventory = Inventory.load(ROOT)
        return inventory, stuff.render(ROOT, inventory)

    def digest_key(self, item: RenderedFile) -> str:
        host = "@stuff-primary" if item.host == "stuff-primary" and item.path == "/etc/init.d/stuff-store" else ""
        return item.path + host

    def test_rendered_hashes(self) -> None:
        _, files = self.render()
        self.assertEqual({item.host for item in files}, {"lisa", "stuff-primary", "threadripper"})
        self.assertEqual({self.digest_key(item) for item in files}, set(LIVE))
        for item in files:
            self.assertEqual(item.sha256, LIVE[self.digest_key(item)], item.path)
            self.assertEqual((item.owner, item.group), ("root", "root"))
            self.assertTrue(item.content, item.path)

    def test_byte_identical(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(
            {(item.host, item.path): (item.mode, item.owner, item.group) for item in files},
            {(item.host, item.path): item.sha256 for item in files},
        )
        self.assertEqual(verify_files(files, inventory.hosts, transport), ())

    def test_negative_fixture_per_file(self) -> None:
        inventory, files = self.render()
        for item in files:
            with self.subTest(host=item.host, path=item.path):
                changed = item.content[:-1] + bytes([item.content[-1] ^ 1])
                transport = FakeTransport(
                    {(entry.host, entry.path): (entry.mode, entry.owner, entry.group) for entry in files},
                    {
                        (entry.host, entry.path): (
                            sha256(changed)
                            if (entry.host, entry.path) == (item.host, item.path)
                            else entry.sha256
                        )
                        for entry in files
                    },
                )
                errors = verify_files(files, inventory.hosts, transport)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(item.path, errors[0])
                self.assertIn("digest", errors[0])

    def test_mode_mismatch(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(
            {
                (item.host, item.path): (
                    0o644 if item.mode == 0o755 else item.mode,
                    item.owner,
                    item.group,
                )
                for item in files
            },
            {(item.host, item.path): item.sha256 for item in files},
        )
        errors = verify_files(files, inventory.hosts, transport)
        self.assertEqual(len(errors), 8, errors)
        for error in errors:
            self.assertIn("mode 644, expected 755", error)


class VerifyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.inventory = Inventory.load(ROOT)
        self.cloudflare = stuff.load_cloudflare(ROOT)
        self.pages, self.scripts = good_pages(self.cloudflare)

    def live(self):
        return FakeLive(self.pages, self.scripts)

    def verify(self) -> tuple[str, ...]:
        return stuff.verify(self.inventory, FakeTransport({}), self.live())

    def test_verify_ok(self) -> None:
        live = self.live()
        self.assertEqual(stuff.verify(self.inventory, FakeTransport({}), live), ())
        self.assertIn(
            f"https://{self.cloudflare.hosts['mirror']}/generations/mirror-gen/large.tar.xz",
            live.requested,
        )
        self.assertIn(
            f"https://{self.cloudflare.hosts['oci_blobs']}/sha256/{sha256(b'oci-layer-body')}",
            live.requested,
        )

    def test_reader_health_degraded(self) -> None:
        self.pages[f"https://{UNIFIED}/healthz"] = response(healthz("reader", status="degraded"))
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("status is 'degraded'", errors[0])

    def test_publisher_authority_legacy(self) -> None:
        self.scripts["stuff-publish"] = healthz("publisher", authority="legacy").decode()
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("authority is 'legacy'", errors[0])

    def test_artifact_and_source_drift(self) -> None:
        text = self.scripts["8095"].replace(stuff.SOURCE_REVISION, "0" * 40)
        text = text.replace(stuff.ARTIFACT_SHA256, "1" * 64)
        self.scripts["8095"] = text
        errors = self.verify()
        self.assertEqual(len(errors), 7, errors)
        self.assertTrue(any("sourceCommit" in error for error in errors))
        self.assertTrue(any("artifactSha256" in error for error in errors))
        self.assertTrue(any(stuff.ARTIFACT_PATH in error for error in errors))

    def test_instance_authority_legacy(self) -> None:
        self.scripts["8095"] = self.scripts["8095"].replace(identity("publisher", "native").decode(), identity("publisher", "legacy").decode())
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("authority is 'legacy'", errors[0])

    def test_tunnel_identity_drift(self) -> None:
        self.scripts["TUNNEL_TOKEN"] = f"{self.cloudflare.account}\n{'0' * 36}\n4\n"
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("tunnel id", errors[0])

    def test_tunnel_without_connections(self) -> None:
        self.scripts["TUNNEL_TOKEN"] = f"{self.cloudflare.account}\n{self.cloudflare.tunnel}\n0\n"
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("no active tunnel connections", errors[0])

    def test_dns_route_drift(self) -> None:
        self.scripts["dns_records"] = dns_documents(
            self.cloudflare, {self.cloudflare.routes[0]: {"content": "elsewhere.example"}}
        ).decode()
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(self.cloudflare.routes[0], errors[0])
        self.assertIn("tunnel CNAME", errors[0])

    def test_publication_host_proxied(self) -> None:
        self.scripts["dns_records"] = dns_documents(
            self.cloudflare, {PUBLICATION: {"proxied": True}}
        ).decode()
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(PUBLICATION, errors[0])
        self.assertIn("direct tailnet address", errors[0])

    def test_replica_bucket_missing(self) -> None:
        self.scripts["aws-sigv4"] = "".join(
            f"{bucket} 200 {'404' if bucket == stuff.BLOB_BUCKET else '200'}\n"
            for bucket in self.cloudflare.buckets[:-1]
        )
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(self.cloudflare.buckets[-1], errors[0])
        self.assertIn("no result", errors[0])

    def test_replica_current_missing(self) -> None:
        self.scripts["aws-sigv4"] = "".join(
            f"{bucket} 200 {'500' if bucket == 'stuff-mycrates' else ('404' if bucket == stuff.BLOB_BUCKET else '200')}\n"
            for bucket in self.cloudflare.buckets
        )
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("stuff-mycrates", errors[0])
        self.assertIn("current pointer returned 500", errors[0])

    def test_registry_digest_mismatch(self) -> None:
        cases = {
            "cargo": f"https://{self.cloudflare.hosts['cargo_blobs']}/blobs/{sha256(b'crate-body')}.crate",
            "npm": f"https://{self.cloudflare.hosts['npm']}/current/-/tarballs/t.tgz",
            "pypi": f"https://{self.cloudflare.hosts['pypi']}/generations/pypi-gen/wheels/annotated_doc-0.0.6-py3-none-any.whl",
            "oci": f"https://{self.cloudflare.hosts['oci_blobs']}/sha256/{sha256(b'oci-layer-body')}",
            "mirror": f"https://{self.cloudflare.hosts['mirror']}/generations/mirror-gen/large.tar.xz",
        }
        for name, url in cases.items():
            with self.subTest(name):
                pages, scripts = good_pages(self.cloudflare)
                original = pages[url]
                pages[url] = stuff.Response(original.status, original.headers, original.body[:-1])
                errors = stuff.verify(self.inventory, FakeTransport({}), FakeLive(pages, scripts))
                self.assertEqual(len(errors), 1, errors)
                self.assertIn("digest does not match", errors[0])

    def test_current_pointer_missing(self) -> None:
        url = f"https://{self.cloudflare.hosts['pypi']}/current/catalog.json"
        self.pages[url] = response(b"not found", status=404, content_type="text/plain")
        errors = self.verify()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("HTTP 404", errors[0])

    def test_unknown_shared_file(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            with self.assertRaisesRegex(stuff.AdapterError, "missing"):
                stuff.load_cloudflare(root)
