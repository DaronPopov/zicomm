import asyncio
from hashlib import sha256
import socket
import ssl
import struct
import tempfile
from threading import Event
import unittest
from unittest.mock import patch

import zicomm

from test_network import listener, tcp_pair
from test_threads import run_threads
from tls_fixtures import context, generate


def setUpModule():
    global temporary, certs
    temporary = tempfile.TemporaryDirectory(prefix="zicomm-test-pki-")
    unittest.addModuleCleanup(temporary.cleanup)
    certs = generate(temporary.name)


class SecureTests(unittest.TestCase):
    def test_sync_verified_dns_and_ip_bidirectional_streams(self):
        server_context = context(certs, True, "server")
        client_context = context(certs, False, "client")
        fingerprint = sha256(ssl.PEM_cert_to_DER_cert((certs / "client.pem").read_text())).hexdigest()
        for name in ("server.test", "127.0.0.1"):
            with listener() as server:
                address = server.getsockname()

                def exchange(index):
                    if index == 0:
                        raw, _ = server.accept()
                        raw.settimeout(10)
                        conn = zicomm.adopt_tls_socket(raw, ssl_context=server_context, capacity=2)
                    else:
                        conn = zicomm.connect_tls(*address, ssl_context=client_context,
                                                  server_hostname=name, capacity=2)
                    with conn:
                        self.assertEqual(conn.peer_identity.version, "TLSv1.3")
                        self.assertTrue(conn.peer_identity.cipher.startswith("TLS_"))
                        if index == 0:
                            self.assertEqual(conn.peer_identity.fingerprint_sha256, fingerprint)
                        else:
                            self.assertIn(("DNS", "server.test"), conn.peer_identity.subject_alt_names)
                        a, b = conn.open_stream(), conn.open_stream()
                        for payload in (b"", b"a" * 65536, b"b" * 65536, b"last"):
                            if index == 0:
                                self.assertEqual(a.recv(), payload)
                                b.send(payload)
                            else:
                                a.send(payload)
                                self.assertEqual(b.recv(), payload)
                        a.close()
                        b.close()
                        if index == 1:
                            self.assertIsNone(conn.recv())

                run_threads(2, exchange)

    def test_server_rejects_clients_before_native_session(self):
        for name in (None, "foreign-client", "wrong-usage", "TLS12", "plaintext", "abrupt"):
            with self.subTest(name=name), listener() as server:
                server_ctx = context(certs, True, "server")
                address = server.getsockname()
                with patch("zicomm._transport.Session", side_effect=AssertionError("unauthenticated admission")):

                    def exchange(index):
                        if index == 0:
                            raw, _ = server.accept()
                            with self.assertRaises(zicomm.TransportError):
                                zicomm.adopt_tls_socket(raw, ssl_context=server_ctx)
                            self.assertEqual(raw.fileno(), -1)
                        else:
                            with socket.create_connection(address, timeout=5) as raw:
                                if name == "plaintext":
                                    raw.sendall(b"untrusted plaintext bytes\n")
                                elif name != "abrupt":
                                    client = context(certs, False, "client" if name == "TLS12" else name)
                                    if name == "TLS12":
                                        client.minimum_version = client.maximum_version = ssl.TLSVersion.TLSv1_2
                                    with self.assertRaises(OSError):
                                        with client.wrap_socket(raw, server_hostname="server.test") as channel:
                                            channel.recv(1)
                    run_threads(2, exchange)

    def test_client_rejects_untrusted_wrong_or_expired_servers(self):
        for identity in ("foreign-server", "wrong-host", "expired", "plaintext"):
            with self.subTest(identity=identity), listener() as server:
                address = server.getsockname()
                with patch("zicomm._transport.Session", side_effect=AssertionError("unauthenticated admission")):

                    def exchange(index):
                        if index == 0:
                            raw, _ = server.accept()
                            with raw:
                                raw.settimeout(5)
                                if identity == "plaintext":
                                    raw.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
                                else:
                                    with self.assertRaises(OSError):
                                        context(certs, True, identity).wrap_socket(raw, server_side=True)
                        else:
                            with self.assertRaises(zicomm.TransportError) as error:
                                zicomm.connect_tls(*address, ssl_context=context(certs, False, "client"),
                                                    server_hostname="server.test")
                            if identity != "plaintext":
                                self.assertIsInstance(error.exception.__cause__, ssl.SSLCertVerificationError)
                    run_threads(2, exchange)

    def test_invalid_contexts_and_malformed_pem(self):
        good = context(certs, False, "client")
        for attr, value in (("check_hostname", False), ("hostname_checks_common_name", True),
                            ("minimum_version", ssl.TLSVersion.TLSv1_2), ("post_handshake_auth", True)):
            ctx = context(certs, False, "client")
            setattr(ctx, attr, value)
            with self.subTest(attr=attr), self.assertRaises(ValueError):
                zicomm.connect_tls("127.0.0.1", 1, ssl_context=ctx)
        with self.assertRaises(ValueError):
            zicomm.connect_tls("127.0.0.1", 1, ssl_context=good, connect_timeout=float("inf"))
        with self.assertRaises(ValueError):
            zicomm.connect_tls("127.0.0.1", 1, ssl_context=context(certs, True, "server"))
        raw, peer = tcp_pair()
        with raw, peer:
            server_ctx = context(certs, True, "server")
            server_ctx.verify_mode = ssl.CERT_OPTIONAL
            with self.assertRaises(ValueError):
                zicomm.adopt_tls_socket(raw, ssl_context=server_ctx)
            self.assertNotEqual(raw.fileno(), -1)
        empty_trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        empty_trust.hostname_checks_common_name = False
        empty_trust.minimum_version = empty_trust.maximum_version = ssl.TLSVersion.TLSv1_3
        with self.assertRaisesRegex(ValueError, "trust anchors"):
            zicomm.connect_tls("127.0.0.1", 1, ssl_context=empty_trust)
        malformed = certs / "malformed.pem"
        malformed.write_text("-----BEGIN CERTIFICATE-----\nbad DER\n-----END CERTIFICATE-----\n")
        with self.assertRaises(ssl.SSLError):
            good.load_cert_chain(malformed)

    def test_sync_handshake_timeout_precedes_allocation(self):
        raw, peer = tcp_pair()
        with raw, peer, patch("zicomm._transport.Session", side_effect=AssertionError("unauthenticated admission")):
            with self.assertRaises(zicomm.TransportError) as exc:
                zicomm.adopt_tls_socket(raw, ssl_context=context(certs, True, "server"), handshake_timeout=0.05)
            self.assertIsInstance(exc.exception.__cause__, TimeoutError)
            self.assertEqual(raw.fileno(), -1)
            self.assertEqual(peer.recv(1), b"")

    def test_sync_abort_in_committed_write(self):
        client, peer = tcp_pair()
        partial, reset = Event(), Event()

        class PartialSocket(ssl.SSLSocket):
            def send(self, data, flags=0):
                if not partial.is_set():
                    n = super().send(data[:11], flags)
                    partial.set()
                    if not reset.wait(5):
                        raise AssertionError("peer reset stalled")
                    return n
                return super().send(data, flags)

        # The raw TCP peer receives real encrypted bytes, then resets the link.
        client_ctx = context(certs, False, "client")
        client_ctx.sslsocket_class = PartialSocket
        server_ctx = context(certs, True, "server")
        with client, peer:
            def exchange(index):
                if index == 0:
                    with server_ctx.wrap_socket(peer, server_side=True) as channel:
                        self.assertTrue(partial.wait(5))
                        channel.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                        channel.close()
                        reset.set()
                else:
                    # Use the normal client connect through a listener in the other tests.
                    from zicomm._tls import _wrap_sync
                    with _wrap_sync(client, client_ctx, "server.test", 1, 5, 5) as conn:
                        stream = conn.open_stream()
                        with self.assertRaises(zicomm.TransportError):
                            # More than one TLS record gives the reset a committed suffix.
                            stream.send(b"x" * 65536)
                        with self.assertRaises(zicomm.InvalidStateError):
                            conn.open_stream()
            run_threads(2, exchange)

    def test_bad_record_during_exchange_is_terminal(self):
        raw, peer = tcp_pair()
        server_ctx = context(certs, True, "server")
        client_ctx = context(certs, False, "client")
        with raw, peer:
            def exchange(index):
                if index == 0:
                    with zicomm.adopt_tls_socket(raw, ssl_context=server_ctx) as conn:
                        stream = conn.open_stream()
                        self.assertEqual(stream.recv(), b"before alert")
                        with self.assertRaises(zicomm.TransportError) as error:
                            stream.recv()
                        self.assertIsInstance(error.exception.__cause__, ssl.SSLError)
                        reason = error.exception.__cause__.reason
                        self.assertTrue("BAD_RECORD_MAC" in reason or reason == "RECORD_LAYER_FAILURE")
                        with self.assertRaises(zicomm.InvalidStateError):
                            stream.send(b"closed")
                else:
                    with client_ctx.wrap_socket(peer, server_hostname="server.test") as channel:
                        channel.sendall(zicomm.encode(1, 0, b"before alert"))
                        # A real TLS application-data record with an invalid authentication tag.
                        with socket.socket(fileno=channel.detach()) as corrupt:
                            corrupt.sendall(b"\x17\x03\x03\x00\x11" + bytes(17))

            run_threads(2, exchange)


class AsyncSecureTests(unittest.IsolatedAsyncioTestCase):
    async def test_authenticated_independent_async_connections(self):
        server_ctx = context(certs, True, "server")
        client_ctx = context(certs, False, "client")
        loop = asyncio.get_running_loop()
        with listener() as server:
            server.setblocking(False)

            async def endpoint(raw):
                raw.setblocking(False)
                async with await zicomm.adopt_tls_socket_async(raw, ssl_context=server_ctx, capacity=2) as conn:
                    self.assertIn(("DNS", "client.test"), conn.peer_identity.subject_alt_names)
                    a, b = await conn.open_stream(), await conn.open_stream()
                    for _ in range(4):
                        await b.send(await a.recv())

            async def client(index):
                async with zicomm.connect_tls_async(*server.getsockname(), ssl_context=client_ctx, capacity=2) as conn:
                    self.assertEqual(conn.peer_identity.version, "TLSv1.3")
                    a, b = await conn.open_stream(), await conn.open_stream()
                    for payload in (b"", bytes((index,)) * 65536, b"y" * 65536, b"end"):
                        await a.send(payload)
                        self.assertEqual(await b.recv(), payload)
                    self.assertIsNone(await conn.recv())

            async with asyncio.timeout(15), asyncio.TaskGroup() as work:
                for index in range(8):
                    work.create_task(client(index))
                for _ in range(8):
                    raw, _ = await loop.sock_accept(server)
                    work.create_task(endpoint(raw))

    async def test_async_handshake_cancellation_and_timeout_precede_allocation(self):
        loop = asyncio.get_running_loop()
        for fail in ("client-cancel", "server-cancel", "server-timeout"):
            with self.subTest(fail=fail), patch(
                "zicomm._transport.Session", side_effect=AssertionError("unauthenticated admission")
            ):
                async with asyncio.timeout(12):
                    if fail == "client-cancel":
                        with listener() as server:
                            server.setblocking(False)

                            async def connect():
                                async with zicomm.connect_tls_async(
                                    *server.getsockname(), ssl_context=context(certs, False, "client"),
                                ):
                                    self.fail("silent TCP peer completed TLS")

                            task = asyncio.create_task(connect())
                            raw, _ = await loop.sock_accept(server)
                            with raw:
                                self.assertTrue(await loop.sock_recv(raw, 1024))
                                task.cancel()
                                with self.assertRaises(asyncio.CancelledError):
                                    await task
                                while await loop.sock_recv(raw, 4096):
                                    pass
                    else:
                        raw, peer = tcp_pair()
                        with raw, peer:
                            raw.setblocking(False)
                            peer.setblocking(False)
                            adoption = zicomm.adopt_tls_socket_async(
                                raw, ssl_context=context(certs, True, "server"), handshake_timeout=0.05,
                            )
                            if fail == "server-timeout":
                                with self.assertRaises(zicomm.TransportError):
                                    await adoption
                            else:
                                task = asyncio.create_task(adoption)
                                await asyncio.sleep(0)
                                task.cancel()
                                with self.assertRaises(asyncio.CancelledError):
                                    await task
                            self.assertEqual(await loop.sock_recv(peer, 1), b"")

    async def test_async_rejects_missing_client_before_native_session(self):
        raw, peer = tcp_pair()
        with raw, peer, patch("zicomm._transport.Session", side_effect=AssertionError("unauthenticated admission")):
            raw.setblocking(False)
            peer.setblocking(False)
            server_ctx = context(certs, True, "server")
            client_ctx = context(certs, False)

            async def server():
                with self.assertRaises(zicomm.TransportError):
                    await zicomm.adopt_tls_socket_async(raw, ssl_context=server_ctx)

            async with asyncio.timeout(10), asyncio.TaskGroup() as work:
                work.create_task(server())
                try:
                    reader, writer = await asyncio.open_connection(
                        sock=peer, ssl=client_ctx, server_hostname="server.test",
                    )
                    try:
                        self.assertEqual(await reader.read(1), b"")
                    finally:
                        writer.transport.abort()
                except OSError:
                    pass

    async def test_async_hostname_rejection_precedes_allocation(self):
        loop = asyncio.get_running_loop()
        with listener() as server, patch(
            "zicomm._transport.Session", side_effect=AssertionError("unauthenticated admission")
        ):
            server.setblocking(False)

            async def accept():
                raw, _ = await loop.sock_accept(server)
                with raw, self.assertRaises(zicomm.TransportError):
                    await zicomm.adopt_tls_socket_async(raw, ssl_context=context(certs, True, "server"))

            async with asyncio.timeout(10), asyncio.TaskGroup() as work:
                work.create_task(accept())
                with self.assertRaises(zicomm.TransportError) as exc:
                    async with zicomm.connect_tls_async(
                        *server.getsockname(), ssl_context=context(certs, False, "client"),
                        server_hostname="bad.test",
                    ):
                        self.fail("wrong server hostname")
                self.assertIsInstance(exc.exception.__cause__, ssl.SSLCertVerificationError)

    async def test_cancel_after_real_tls_write(self):
        ready = asyncio.Event()
        raw, peer = tcp_pair()
        with raw, peer:
            raw.setblocking(False)
            peer.setblocking(False)

            async def sender():
                async with await zicomm.adopt_tls_socket_async(
                    raw, ssl_context=context(certs, True, "server"),
                ) as conn:
                    stream = await conn.open_stream()

                    async def stalled_drain():
                        ready.set()
                        await asyncio.get_running_loop().create_future()

                    with patch.object(conn._writer, "drain", stalled_drain):
                        with self.assertRaises(asyncio.CancelledError):
                            await stream.send(b"committed")
                    with self.assertRaises(zicomm.InvalidStateError):
                        await stream.send(b"retry")

            async with asyncio.timeout(10):
                send = asyncio.create_task(sender())
                reader, writer = await asyncio.open_connection(
                    sock=peer, ssl=context(certs, False, "client"), server_hostname="server.test",
                )
                try:
                    await ready.wait()
                    self.assertEqual(await reader.readexactly(33), zicomm.encode(1, 0, b"committed"))
                    send.cancel()
                    await send
                finally:
                    writer.transport.abort()

    async def test_disconnect_and_cancellation_during_receive(self):
        for cancel in (False, True):
            with self.subTest(cancel=cancel):
                waiting = asyncio.Event()
                raw, peer = tcp_pair()
                with raw, peer:
                    raw.setblocking(False)
                    peer.setblocking(False)

                    async def receiver():
                        async with await zicomm.adopt_tls_socket_async(
                            raw, ssl_context=context(certs, True, "server"),
                        ) as conn:
                            stream = await conn.open_stream()
                            waiting.set()
                            error = asyncio.CancelledError if cancel else zicomm.TransportError
                            with self.assertRaises(error):
                                await stream.recv()
                            with self.assertRaises(zicomm.InvalidStateError):
                                await stream.send(b"closed")

                    async with asyncio.timeout(10):
                        task = asyncio.create_task(receiver())
                        _, writer = await asyncio.open_connection(
                            sock=peer, ssl=context(certs, False, "client"), server_hostname="server.test",
                        )
                        try:
                            await waiting.wait()
                            if cancel:
                                task.cancel()
                            else:
                                # Abort TCP without sending TLS close_notify.
                                writer.transport.abort()
                            await task
                        finally:
                            writer.transport.abort()

    async def test_slow_consumer_releases_tls_write_pressure(self):
        ready = asyncio.Event()
        raw, peer = tcp_pair()
        payload = b"x" * 65536
        with raw, peer:
            raw.setblocking(False)
            peer.setblocking(False)
            raw.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)

            async def sender():
                async with await zicomm.adopt_tls_socket_async(
                    raw, ssl_context=context(certs, True, "server"),
                ) as conn:
                    stream = await conn.open_stream()
                    drain = conn._writer.drain

                    async def observe_drain():
                        if conn._writer.transport.get_write_buffer_size():
                            ready.set()
                        await drain()

                    with patch.object(conn._writer, "drain", observe_drain):
                        for _ in range(16):
                            await stream.send(payload)

            async with asyncio.timeout(20), asyncio.TaskGroup() as work:
                work.create_task(sender())
                from zicomm._tls import _wrap_async
                async with await _wrap_async(peer, context(certs, False, "client"),
                                             "server.test", 1, 5, 5) as conn:
                    stream = await conn.open_stream()
                    await ready.wait()
                    for _ in range(16):
                        self.assertEqual(await stream.recv(), payload)
