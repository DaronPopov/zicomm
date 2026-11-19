import asyncio
import socket
import struct
import unittest
from unittest.mock import patch

import zicomm

from test_network import listener, tcp_pair


class AsyncTests(unittest.IsolatedAsyncioTestCase):
    async def test_connect_and_multiple_independent_bidirectional_sessions(self):
        loop = asyncio.get_running_loop()
        async with asyncio.timeout(15):
            with listener() as server:
                server.setblocking(False)

                async def serve(raw):
                    raw.setblocking(False)
                    async with zicomm.adopt_socket_async(raw, capacity=2) as conn:
                        a = await conn.open_stream()
                        b = await conn.open_stream()
                        for _ in range(3):
                            b_payload = await a.recv()
                            await b.send(b_payload)

                async def client(index):
                    async with zicomm.connect_async(*server.getsockname(), capacity=2) as conn:
                        a = await conn.open_stream()
                        b = await conn.open_stream()
                        for payload in (b"", bytes((index,)) * 65536, b"end"):
                            await a.send(payload)
                            self.assertEqual(await b.recv(), payload)
                        a.close()
                        b.close()

                async with asyncio.TaskGroup() as work:
                    for index in range(4):
                        work.create_task(client(index))
                    for _ in range(4):
                        raw, _ = await loop.sock_accept(server)
                        work.create_task(serve(raw))

    async def test_cancel_before_commit_and_forbid_other_tasks(self):
        raw, peer = tcp_pair()
        with raw, peer:
            raw.setblocking(False)
            peer.setblocking(False)
            async with zicomm.adopt_socket_async(raw) as conn:
                stream = await conn.open_stream()
                wrong = asyncio.create_task(stream.send(b"other"))
                with self.assertRaises(zicomm.InvalidStateError):
                    await wrong
                task = asyncio.current_task()
                task.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await stream.send(b"cancelled")
                task.uncancel()
                await stream.send(b"first")
                async with zicomm.adopt_socket_async(peer) as receiver:
                    incoming = await receiver.open_stream()
                    async with asyncio.timeout(10):
                        self.assertEqual(await incoming.recv(), b"first")

    async def test_cancel_after_commit_closes_after_real_partial_write(self):
        raw, peer = tcp_pair()
        loop = asyncio.get_running_loop()
        reached = asyncio.Event()
        with raw, peer:
            raw.setblocking(False)
            peer.setblocking(False)

            async def pause(sock, wire):
                # Inject a schedule point after bytes actually cross TCP.
                self.assertEqual(sock.send(wire[:11]), 11)
                reached.set()
                await loop.create_future()

            async def sender():
                async with zicomm.adopt_socket_async(raw) as conn:
                    stream = await conn.open_stream()
                    with self.assertRaises(asyncio.CancelledError):
                        await stream.send(b"lost suffix")
                    with self.assertRaises(zicomm.InvalidStateError):
                        await stream.send(b"retry")

            async with asyncio.timeout(10):
                with patch.object(loop, "sock_sendall", pause):
                    task = asyncio.create_task(sender())
                    await reached.wait()
                    task.cancel()
                    await task
                async with zicomm.adopt_socket_async(peer) as conn:
                    stream = await conn.open_stream()
                    with self.assertRaises(zicomm.TransportError):
                        await stream.recv()

    async def test_receive_cancellation_closes_connection(self):
        raw, peer = tcp_pair()
        with raw, peer:
            raw.setblocking(False)
            peer.setblocking(False)
            waiting = asyncio.Event()

            async def receiver():
                async with zicomm.adopt_socket_async(raw) as conn:
                    stream = await conn.open_stream()
                    waiting.set()
                    with self.assertRaises(asyncio.CancelledError):
                        await stream.recv()
                    with self.assertRaises(zicomm.InvalidStateError):
                        await conn.open_stream()

            async with asyncio.timeout(10):
                task = asyncio.create_task(receiver())
                await waiting.wait()
                task.cancel()
                await task
                self.assertEqual(await asyncio.get_running_loop().sock_recv(peer, 1), b"")

    async def test_socket_backpressure_resumes_bounded_transfer(self):
        blocked = asyncio.Event()

        class ObservedSocket(socket.socket):
            def send(self, data):
                try:
                    count = super().send(data)
                except BlockingIOError:
                    blocked.set()
                    raise
                if count < len(data):
                    blocked.set()
                return count

        raw, peer = tcp_pair(ObservedSocket)
        payload = b"z" * 65536
        with raw, peer:
            raw.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
            raw.setblocking(False)
            peer.setblocking(False)

            async def sender():
                async with zicomm.adopt_socket_async(raw) as conn:
                    stream = await conn.open_stream()
                    for _ in range(16):
                        await stream.send(payload)

            async with asyncio.timeout(15), asyncio.TaskGroup() as work:
                work.create_task(sender())
                await blocked.wait()
                async with zicomm.adopt_socket_async(peer) as conn:
                    stream = await conn.open_stream()
                    for _ in range(16):
                        self.assertEqual(await stream.recv(), payload)

    async def test_reset_during_blocked_send_is_connection_local(self):
        blocked = asyncio.Event()

        class ObservedSocket(socket.socket):
            def send(self, data):
                try:
                    n = super().send(data)
                except BlockingIOError:
                    blocked.set()
                    raise
                if n < len(data):
                    blocked.set()
                return n

        raw, peer = tcp_pair(ObservedSocket)
        healthy, healthy_peer = tcp_pair()
        with raw, peer, healthy, healthy_peer:
            raw.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
            for sock in (raw, healthy, healthy_peer):
                sock.setblocking(False)

            async def bad_sender():
                async with zicomm.adopt_socket_async(raw) as conn:
                    stream = await conn.open_stream()
                    with self.assertRaises(zicomm.TransportError):
                        for _ in range(16):
                            await stream.send(b"x" * 65536)
                    with self.assertRaises(zicomm.InvalidStateError):
                        await stream.send(b"retry")

            async with asyncio.timeout(15), asyncio.TaskGroup() as work:
                work.create_task(bad_sender())
                await blocked.wait()
                peer.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                peer.close()
                async with (zicomm.adopt_socket_async(healthy) as tx,
                            zicomm.adopt_socket_async(healthy_peer) as rx):
                    send = await tx.open_stream()
                    recv = await rx.open_stream()
                    await send.send(b"still healthy")
                    self.assertEqual(await recv.recv(), b"still healthy")

    async def test_reset_while_waiting_for_receive(self):
        raw, peer = tcp_pair()
        waiting = asyncio.Event()
        with raw, peer:
            raw.setblocking(False)

            async def receiver():
                async with zicomm.adopt_socket_async(raw) as conn:
                    stream = await conn.open_stream()
                    waiting.set()
                    with self.assertRaises(zicomm.TransportError):
                        await stream.recv()
                    with self.assertRaises(zicomm.InvalidStateError):
                        await conn.open_stream()

            async with asyncio.timeout(10), asyncio.TaskGroup() as work:
                work.create_task(receiver())
                await waiting.wait()
                peer.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                peer.close()
