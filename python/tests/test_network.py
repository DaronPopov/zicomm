import socket
import unittest

import zicomm

from test_threads import run_threads


def listener():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    sock.listen()
    sock.settimeout(10)
    return sock


def tcp_pair(client_type=socket.socket):
    with listener() as server:
        client = client_type()
        try:
            client.settimeout(10)
            client.connect(server.getsockname())
            peer, _ = server.accept()
            peer.settimeout(10)
            return client, peer
        except BaseException:
            client.close()
            raise


class LimitedSocket(socket.socket):
    def send(self, data):
        return super().send(data[:31])

    def recv(self, size):
        return super().recv(min(size, 197))


class BrokenSocket(socket.socket):
    def send(self, data):
        if getattr(self, "wrote", False):
            raise OSError("injected failure after a real partial socket write")
        self.wrote = True
        return super().send(data[:11])


class NetworkTests(unittest.TestCase):
    def test_connect_fragmentation_and_bounded_multi_frame_transfer(self):
        with listener() as server:
            host, port = server.getsockname()

            def exchange(index):
                if index == 0:
                    raw, _ = server.accept()
                    raw.settimeout(10)
                    conn = zicomm.adopt_socket(raw, capacity=2)
                else:
                    conn = zicomm.connect(host, port, capacity=2, timeout=10)
                with conn:
                    a = conn.open_stream()
                    b = conn.open_stream()
                    large = b"x" * 65536
                    for payload in (b"", large, large, large, b"final"):
                        if index == 0:
                            self.assertEqual(a.recv(), payload)
                            b.send(payload)
                        else:
                            a.send(payload)
                            self.assertEqual(b.recv(), payload)
                    a.close()
                    b.close()

            run_threads(2, exchange)

        left, right = tcp_pair(LimitedSocket)
        with left, right, zicomm.adopt_socket(left) as a, zicomm.adopt_socket(right) as b:
            sender = a.open_stream()
            receiver = b.open_stream()
            payload = b"limited" * 1024
            sender.send(payload)
            self.assertEqual(receiver.recv(), payload)
            receiver.send(payload)
            self.assertEqual(sender.recv(), payload)

    def test_pending_backpressure_preserves_coalesced_suffix(self):
        raw, peer = tcp_pair()
        with raw, peer, zicomm.adopt_socket(raw, capacity=2) as conn:
            a = conn.open_stream()
            b = conn.open_stream()
            peer.sendall(zicomm.encode(b.id, 0, b"second") + zicomm.encode(a.id, 0, b"first"))
            with self.assertRaises(zicomm.BackpressureError) as blocked:
                a.recv()
            self.assertEqual(blocked.exception.stream_id, b.id)
            with self.assertRaises(zicomm.BackpressureError):
                b.close()
            self.assertEqual(b.recv(), b"second")
            self.assertEqual(a.recv(), b"first")
            peer.shutdown(socket.SHUT_WR)
            self.assertIsNone(a.recv())
            self.assertIsNone(conn.recv())

    def test_sequence_rejection_and_truncated_disconnect(self):
        for mode in ("duplicate", "truncated"):
            raw, peer = tcp_pair()
            with raw, peer, zicomm.adopt_socket(raw) as conn:
                stream = conn.open_stream()
                frame = zicomm.encode(stream.id, 0, b"payload")
                if mode == "duplicate":
                    peer.sendall(frame + frame)
                    self.assertEqual(stream.recv(), b"payload")
                    with self.assertRaises(zicomm.SequenceError):
                        stream.recv()
                else:
                    peer.sendall(frame[:11])
                    peer.shutdown(socket.SHUT_WR)
                    with self.assertRaises(zicomm.TransportError):
                        stream.recv()
                with self.assertRaises(zicomm.InvalidStateError):
                    conn.open_stream()

    def test_partial_send_failure_and_wrong_owner(self):
        raw, peer = tcp_pair(BrokenSocket)
        with raw, peer, zicomm.adopt_socket(raw) as conn:
            stream = conn.open_stream()

            def wrong_owner(_):
                with self.assertRaises(zicomm.InvalidStateError):
                    stream.send(b"wrong owner")

            run_threads(1, wrong_owner)
            with self.assertRaises(zicomm.CapacityError):
                stream.send(b"x" * 65537)
            with self.assertRaises(zicomm.TransportError):
                stream.send(b"failed")
            with peer.makefile("rb") as incoming:
                self.assertEqual(incoming.read(11), zicomm.encode(1, 0, b"failed")[:11])
                self.assertEqual(incoming.read(1), b"")
            with self.assertRaises(zicomm.InvalidStateError):
                stream.send(b"retry")

    def test_independent_threaded_connections_and_repeated_cleanup(self):
        def exchange(index):
            for _ in range(8):
                left, right = tcp_pair()
                with left, right, zicomm.adopt_socket(left) as a, zicomm.adopt_socket(right) as b:
                    tx, rx = a.open_stream(), b.open_stream()
                    data = bytes((index,))
                    tx.send(data)
                    self.assertEqual(rx.recv(), data)
                    rx.send(data)
                    self.assertEqual(tx.recv(), data)
                a.close()
                b.close()

        run_threads(4, exchange)

    def test_loopback_only(self):
        for host in ("localhost", "192.0.2.1"):
            with self.assertRaises(ValueError):
                zicomm.connect(host, 9000)

    def test_close_releases_an_unaccepted_pending_frame(self):
        raw, peer = tcp_pair()
        with raw, peer, zicomm.adopt_socket(raw, capacity=2) as conn:
            pending, other = conn.open_stream(), conn.open_stream()
            peer.sendall(zicomm.encode(pending.id, 0, b"pending"))
            with self.assertRaises(zicomm.BackpressureError):
                other.recv()
            with self.assertRaises(zicomm.BackpressureError):
                pending.close()
            conn.close()
            conn.close()
            self.assertEqual(peer.recv(1), b"")
