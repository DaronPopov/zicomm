import asyncio
from concurrent.futures import ThreadPoolExecutor
import socket
from tempfile import TemporaryDirectory
import unittest

import zicomm as z

from tls_fixtures import context, generate


def policy(name, revision, *operations):
    return z.Policy(revision, [z.Rule(name, operation, z.Effect.ALLOW)
                              for operation in operations])


def listener():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    sock.listen()
    sock.settimeout(5)
    return sock


class NativeSecurityTests(unittest.TestCase):
    def test_transport_capabilities_describe_the_native_build(self):
        flags = z.transport_capabilities(z.TransportKind.MEMORY)
        self.assertTrue(flags & z.TransportCapability.ZIG_ENGINE_SELECTED)
        flags = z.transport_capabilities(z.TransportKind.TLS)
        self.assertTrue(flags & z.TransportCapability.AUTH_CAPABLE)
        self.assertFalse(flags & z.TransportCapability.ZIG_ENGINE_SELECTED)

    def test_owned_policy_and_explicit_guarded_lifecycle(self):
        peer = z.Evidence(z.PeerSecurity.AUTHENTICATED_INTEGRITY, "Server.Test")
        failed = z.Evidence(z.PeerSecurity.FAILED, "Server.Test")
        self.assertEqual(peer.identity(), z.Identity("Server.Test"))
        with self.assertRaises(z.AuthorizationError) as caught:
            failed.identity()
        self.assertEqual(caught.exception.status, z.Denial.TRANSPORT_NOT_AUTHENTICATED)
        with self.assertRaises(ValueError):
            policy("*.test", 1, z.Operation.SEND_FRAME)
        with self.assertRaises(ValueError):
            z.Policy(0)
        with self.assertRaises(z.CapacityError):
            z.Policy(1, [z.Rule("server.test", z.Operation.SEND_FRAME, z.Effect.ALLOW)] * 33)

        allow = policy("server.test", 1, *z.Operation)
        deny = z.Policy(2)
        self.assertTrue(allow.authorize(peer, z.Operation.SEND_FRAME).allowed)
        self.assertEqual(deny.authorize(peer, z.Operation.SEND_FRAME),
                         z.AuthorizationDecision(2, z.Denial.NO_MATCHING_RULE))
        allowed_snapshot = peer.snapshot(allow)
        denied_snapshot = peer.snapshot(deny)
        failed_snapshot = failed.snapshot(allow)
        session = z.Session(1)
        self.addCleanup(session.close)
        session.start_frames()
        with self.assertRaises(z.AuthorizationError) as caught:
            session.open_stream_guarded(denied_snapshot)
        self.assertEqual(caught.exception.status, z.Denial.NO_MATCHING_RULE)
        stream = session.open_stream_guarded(allowed_snapshot)
        self.assertEqual(stream.id, 1)
        stream.prepare(b"cancel")
        session.cancel_prepared()
        stream.prepare(b"data")
        with self.assertRaises(z.AuthorizationError):
            session.commit_prepared(denied_snapshot)
        wire = session.commit_prepared(allowed_snapshot)
        self.assertEqual(z.decode(wire)["sequence"], 0)
        self.assertEqual(z.decode(wire)["payload"], b"data")
        with self.assertRaises(z.InvalidStateError):
            session.cancel_prepared()
        session.finish_send(True)
        with self.assertRaises(z.InvalidStateError):
            session.finish_send(True)

        used, stream_id, size = session.feed(wire, 0)
        self.assertEqual((used, stream_id, size), (len(wire), 1, 4))
        for snapshot, reason in ((denied_snapshot, z.Denial.NO_MATCHING_RULE),
                                 (failed_snapshot, z.Denial.TRANSPORT_NOT_AUTHENTICATED)):
            with self.assertRaises(z.AuthorizationError) as caught:
                session.accept_pending(size, snapshot)
            self.assertEqual(caught.exception.status, reason)
        copied = session.accept_pending(size, allowed_snapshot)
        with self.assertRaises(z.InvalidStateError):
            session.accept_pending(size, allowed_snapshot)
        session.settle_receive()
        self.assertEqual(copied, b"data")
        session.feed(z.encode(stream_id=1, sequence=1, payload=b"next"), 0)
        session.abandon_pending()
        with self.assertRaises(z.InvalidStateError):
            session.feed(wire, 0)
        stream.close()

    def test_snapshot_keeps_native_policy_alive(self):
        evidence = z.Evidence(z.PeerSecurity.AUTHENTICATED_INTEGRITY, "server.test")
        snapshot = evidence.snapshot(policy("server.test", 2, z.Operation.OPEN_STREAM))
        session = z.Session(1)
        self.addCleanup(session.close)
        stream = session.open_stream_guarded(snapshot)
        stream.close()


class TLSSecurityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.pki = generate(directory.name)

    def test_verified_tls_to_guarded_protocol_and_replacement(self):
        def server(sock):
            incoming, _ = sock.accept()
            incoming.settimeout(5)
            with z.adopt_tls_socket(incoming, ssl_context=context(self.pki, True, "server"),
                                    peer_dns_name="client.test", capacity=1) as conn:
                self.assertEqual(conn.evidence.identity(), z.Identity("client.test"))
                conn.configure_policy(policy("client.test", 1, z.Operation.OPEN_STREAM))
                stream = conn.open_stream()
                self.assertEqual(stream.id, 1)
                with self.assertRaises(z.AuthorizationError) as caught:
                    stream.recv()
                self.assertEqual(caught.exception.status, z.Denial.NO_MATCHING_RULE)
                conn.configure_policy(policy("client.test", 2, z.Operation.RECEIVE_FRAME,
                                             z.Operation.SEND_FRAME))
                self.assertEqual(stream.recv(), b"zero")
                self.assertEqual(stream.recv(), b"one")
                self.assertEqual(stream.recv(), b"explicit handoff")
                stream.send(b"ack")

        with listener() as sock, ThreadPoolExecutor(max_workers=1) as pool:
            serving = pool.submit(server, sock)
            with z.connect_tls(*sock.getsockname(), ssl_context=context(self.pki, False, "client"),
                               server_hostname="server.test", capacity=1) as conn:
                self.assertEqual(conn.evidence.identity(), z.Identity("server.test"))
                conn.configure_policy(z.Policy(1))
                with self.assertRaises(z.AuthorizationError):
                    conn.open_stream()
                conn.configure_policy(policy("server.test", 2, z.Operation.OPEN_STREAM))
                stream = conn.open_stream()
                self.assertEqual(stream.id, 1)
                with self.assertRaises(z.AuthorizationError):
                    stream.send(b"denied")
                conn.configure_policy(policy("server.test", 3, z.Operation.SEND_FRAME,
                                             z.Operation.RECEIVE_FRAME))
                stream.send(b"zero")
                stream.send(b"one")
                stream._native.prepare(b"explicit handoff")
                wire = conn._session.commit_prepared(conn.evidence.snapshot(conn._policy))
                self.assertEqual(z.decode(wire)["sequence"], 2)
                with self.assertRaises(z.InvalidStateError):
                    stream._native.prepare(b"still committed")
                try:
                    conn._socket.sendall(wire)
                except BaseException:
                    conn._session.finish_send(False)
                    raise
                conn._session.finish_send(True)
                self.assertEqual(stream.recv(), b"ack")
            self.assertEqual(conn.evidence.state, z.PeerSecurity.FAILED)
            serving.result(timeout=5)

    def test_verified_chain_does_not_grant_an_unconfigured_or_wrong_dns_name(self):
        def server(sock):
            incoming, _ = sock.accept()
            incoming.settimeout(5)
            with self.assertRaisesRegex(z.TransportError, "configured exact DNS SAN"):
                z.adopt_tls_socket(incoming, ssl_context=context(self.pki, True, "server"),
                                   peer_dns_name="not-client.test")

        with listener() as sock, ThreadPoolExecutor(max_workers=1) as pool:
            serving = pool.submit(server, sock)
            conn = z.connect_tls(*sock.getsockname(), ssl_context=context(self.pki, False, "client"))
            try:
                with self.assertRaises(z.AuthorizationError) as caught:
                    conn.evidence.identity()
                self.assertEqual(caught.exception.status, z.Denial.IDENTITY_UNAVAILABLE)
            finally:
                conn._close()
            serving.result(timeout=5)

    def test_verified_peer_transport_failure_invalidates_new_authorization(self):
        def server(sock):
            incoming, _ = sock.accept()
            incoming.settimeout(5)
            conn = z.adopt_tls_socket(incoming, ssl_context=context(self.pki, True, "server"),
                                      peer_dns_name="client.test")
            try:
                conn.configure_policy(policy("client.test", 1, *z.Operation))
                self.assertEqual(conn.open_stream().recv(), b"before failure")
            finally:
                conn._close()  # Drop TCP without TLS close_notify.

        with listener() as sock, ThreadPoolExecutor(max_workers=1) as pool:
            serving = pool.submit(server, sock)
            with z.connect_tls(*sock.getsockname(), ssl_context=context(self.pki, False, "client"),
                               server_hostname="server.test") as conn:
                snapshot = policy("server.test", 1, *z.Operation)
                conn.configure_policy(snapshot)
                stream = conn.open_stream()
                self.assertTrue(snapshot.authorize(conn.evidence, z.Operation.SEND_FRAME).allowed)
                stream.send(b"before failure")
                with self.assertRaises(z.TransportError):
                    stream.recv()
                self.assertEqual(snapshot.authorize(conn.evidence, z.Operation.SEND_FRAME).denial,
                                 z.Denial.TRANSPORT_NOT_AUTHENTICATED)
                with self.assertRaises(z.InvalidStateError):
                    conn.open_stream()
            serving.result(timeout=5)

    def test_async_tls_guards_use_the_same_verified_connection(self):
        async def run(sock):
            loop = asyncio.get_running_loop()

            async def server():
                incoming, _ = await loop.sock_accept(sock)
                incoming.setblocking(False)
                async with await z.adopt_tls_socket_async(
                    incoming, ssl_context=context(self.pki, True, "server"),
                    peer_dns_name="client.test",
                ) as conn:
                    self.assertEqual(conn.evidence.identity(), z.Identity("client.test"))
                    conn.configure_policy(policy("client.test", 1, *z.Operation))
                    stream = await conn.open_stream()
                    self.assertEqual(await stream.recv(), b"async")
                    await stream.send(b"ack")

            async with asyncio.TaskGroup() as group:
                group.create_task(server())
                async with z.connect_tls_async(
                    *sock.getsockname(), ssl_context=context(self.pki, False, "client"),
                    server_hostname="server.test",
                ) as conn:
                    conn.configure_policy(policy("server.test", 1, z.Operation.OPEN_STREAM))
                    stream = await conn.open_stream()
                    with self.assertRaises(z.AuthorizationError):
                        await stream.send(b"denied")
                    conn.configure_policy(policy("server.test", 2, *z.Operation))
                    await stream.send(b"async")
                    self.assertEqual(await stream.recv(), b"ack")

        with listener() as sock:
            sock.setblocking(False)
            asyncio.run(asyncio.wait_for(run(sock), 15))
