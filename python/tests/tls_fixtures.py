"""Ephemeral PKI for loopback qualification. Uses the OpenSSL 3.5 CLI."""

import ssl
import subprocess
from pathlib import Path


def generate(directory):
    root = Path(directory)

    def run(*args):
        subprocess.run(("openssl", *args), cwd=root, check=True, capture_output=True, timeout=15)

    for ca in ("trusted", "foreign"):
        run("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
            "-noenc", "-keyout", f"{ca}.key", "-out", f"{ca}.pem", "-days", "2",
            "-subj", f"/CN=Zicomm test {ca}", "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign")

    for name, ca, usage, san in (
        ("server", "trusted", "serverAuth", "DNS:server.test,IP:127.0.0.1"),
        ("client", "trusted", "clientAuth", "DNS:client.test"),
        ("wrong-host", "trusted", "serverAuth", "DNS:wrong.test"),
        ("expired", "trusted", "serverAuth", "DNS:server.test"),
        ("foreign-server", "foreign", "serverAuth", "DNS:server.test"),
        ("foreign-client", "foreign", "clientAuth", "DNS:client.test"),
        ("wrong-usage", "trusted", "serverAuth", "DNS:client.test"),
    ):
        run("req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-noenc",
            "-keyout", f"{name}.key", "-out", f"{name}.csr", "-subj", f"/CN={name}")
        extensions = root / "leaf.ext"
        extensions.write_text(f"subjectAltName={san}\nextendedKeyUsage={usage}\nkeyUsage=digitalSignature\n")
        dates = ("-not_before", "20190101000000Z", "-not_after", "20200101000000Z") if name == "expired" else ("-days", "2")
        run("x509", "-req", "-in", f"{name}.csr", "-CA", f"{ca}.pem", "-CAkey", f"{ca}.key",
            "-CAcreateserial", "-out", f"{name}.pem", "-extfile", extensions.name, *dates)
    return root


def context(root, server, identity=None):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER if server else ssl.PROTOCOL_TLS_CLIENT)
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.hostname_checks_common_name = False
    ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_3
    ctx.load_verify_locations(root / "trusted.pem")
    if identity:
        ctx.load_cert_chain(root / f"{identity}.pem", root / f"{identity}.key")
    return ctx
