import gc
import queue
import threading
import unittest

import zicomm


def run_threads(count, action):
    barrier = threading.Barrier(count, timeout=15)
    results = queue.SimpleQueue()

    def worker(index):
        try:
            barrier.wait()
            results.put((action(index), None))
        except BaseException as exc:
            results.put((None, exc))

    workers = [threading.Thread(target=worker, args=(i,)) for i in range(count)]
    for thread in workers:
        thread.start()
    for thread in workers:
        thread.join()
    values = []
    for _ in workers:
        value, error = results.get_nowait()
        if error is not None:
            raise error
        values.append(value)
    return values


class ThreadTests(unittest.TestCase):
    def test_independent_sessions_and_codec(self):
        def action(index):
            count = 0
            for sequence in range(500):
                session = zicomm.Session(capacity=2)
                first = session.open_stream()
                second = session.open_stream()
                payload = bytes((index, sequence % 256))
                value = zicomm.decode(zicomm.encode(second.id, sequence, payload))
                self.assertEqual(value["payload"], payload)
                self.assertEqual(value["stream_id"], 2)
                self.assertEqual(value["sequence"], sequence)
                first.close()
                if sequence % 2:
                    session.close()
                count += 1
            return count

        self.assertEqual(run_threads(4, action), [500] * 4)
        gc.collect()

    def test_same_session_serializes_admission_and_exhaustion(self):
        session = zicomm.Session(capacity=16)

        def action(_):
            owned = []
            for _ in range(4):
                owned.append(session.open_stream())
            with self.assertRaises(zicomm.CapacityError):
                # Hold every stream until the other workers finish admission.
                all_admitted.wait()
                session.open_stream()
            return owned

        all_admitted = threading.Barrier(4, timeout=15)
        groups = run_threads(4, action)
        streams = [stream for group in groups for stream in group]
        self.assertEqual(sorted(stream.id for stream in streams), list(range(1, 17)))
        run_threads(4, lambda i: [stream.close() for stream in groups[i]])
        self.assertEqual(session.open_stream().id, 17)
        session.close()

    def test_close_races_with_use_and_repeated_close(self):
        session = zicomm.Session(capacity=8)
        first = session.open_stream()

        def action(index):
            if index < 2:
                session.close()
            else:
                try:
                    self.assertEqual(first.id, 1)
                    session.open_stream()
                except zicomm.InvalidStateError:
                    pass
            first.close()

        run_threads(4, action)
        with self.assertRaises(zicomm.InvalidStateError):
            session.open_stream()
        with self.assertRaises(zicomm.InvalidStateError):
            first.id
