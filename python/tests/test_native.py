import gc
from pathlib import Path
import subprocess
import sys
import unittest

import zicomm
from zicomm import _native


class NativeTests(unittest.TestCase):
    def test_actual_runtime_and_import(self):
        root = str(Path(zicomm.__file__).parents[1])
        code = """
import sys, sysconfig
sys.path.insert(0, sys.argv[1])
expected = not bool(sysconfig.get_config_var("Py_GIL_DISABLED"))
assert sys._is_gil_enabled() is expected
import zicomm._native
assert sys._is_gil_enabled() is expected
"""
        subprocess.run([sys.executable, "-I", "-X", "dev", "-c", code, root], check=True, timeout=30)

    def test_frame_round_trip_and_golden_wire_bytes(self):
        frame = zicomm.encode(stream_id=1, sequence=2, payload=b"a\x00b")
        self.assertEqual(frame.hex(), "5a434f4d0001020000000001000000000000000200000003610062")
        decoded = zicomm.decode(frame)
        del frame
        self.assertEqual(decoded, {
            "stream_id": 1, "sequence": 2, "kind": 2, "flags": 0, "payload": b"a\x00b",
        })
        for payload in (b"", b"z" * 65536):
            frame = zicomm.encode(2**32 - 1, 2**64 - 1, payload)
            self.assertEqual(zicomm.decode(frame)["payload"], payload)
            self.assertEqual(zicomm.decode(frame)["sequence"], 2**64 - 1)

    def test_argument_and_wire_errors(self):
        with self.assertRaises(ValueError):
            zicomm.Session(0)
        with self.assertRaises(ValueError):
            zicomm.Session(65537)
        with self.assertRaises(TypeError):
            zicomm.Stream()
        with self.assertRaises(OverflowError):
            zicomm.encode(1, -1, b"")
        with self.assertRaises(OverflowError):
            zicomm.encode(1, 2**64, b"")
        with self.assertRaises(ValueError):
            zicomm.encode(2**32, 0, b"")
        with self.assertRaises(TypeError):
            zicomm.encode(1, 0, bytearray(b"mutable"))
        with self.assertRaises(zicomm.CapacityError):
            zicomm.encode(1, 0, b"z" * 65537)
        with self.assertRaises(ValueError):
            zicomm.decode(b"ZCOM")
        with self.assertRaises(TypeError):
            zicomm.decode(memoryview(b"ZCOM"))

    def test_capacity_retirement_and_stale_handle(self):
        session = zicomm.Session(capacity=1)
        first = session.open_stream()
        self.assertEqual(first.id, 1)
        with self.assertRaises(zicomm.CapacityError):
            session.open_stream()
        first.close()
        first.close()
        second = session.open_stream()
        self.assertEqual(second.id, 2)
        with self.assertRaises(zicomm.InvalidStateError):
            first.id
        first.close()
        self.assertEqual(second.id, 2)
        session.close()
        session.close()
        second.close()
        with self.assertRaises(zicomm.InvalidStateError):
            second.id
        with self.assertRaises(zicomm.InvalidStateError):
            session.open_stream()

    def test_stream_retains_parent(self):
        session = zicomm.Session()
        stream = session.open_stream()
        del session
        gc.collect()
        self.assertEqual(stream.id, 1)
        stream.close()
        with self.assertRaises(zicomm.InvalidStateError):
            stream.id

    @unittest.skipUnless(hasattr(_native, "_lifecycle_probe"), "developer wheel probe")
    def test_ingress_and_egress_ownership(self):
        for original in (b"", b"payload", b"\x13" * 65536):
            encoded, received = _native._lifecycle_probe(original, False)
            self.assertEqual(zicomm.decode(encoded)["sequence"], 0)
            self.assertEqual(zicomm.decode(encoded)["payload"], original)
            self.assertEqual(received, original)

    @unittest.skipUnless(hasattr(_native, "_lifecycle_probe"), "developer wheel probe")
    def test_committed_failure_and_next_independent_exchange(self):
        encoded, received = _native._lifecycle_probe(b"failed delivery", True)
        self.assertEqual(zicomm.decode(encoded)["sequence"], 0)
        self.assertIsNone(received)
        encoded, received = _native._lifecycle_probe(b"independent delivery", False)
        self.assertEqual(zicomm.decode(encoded)["sequence"], 0)
        self.assertEqual(received, b"independent delivery")

    def test_interpreter_shutdown_with_live_objects(self):
        root = str(Path(zicomm.__file__).parents[1])
        code = """
import gc, sys
sys.path.insert(0, sys.argv[1])
import zicomm
for _ in range(1000):
    session = zicomm.Session()
    stream = session.open_stream()
    del session
gc.collect()
# The final stream and its parent remain live until interpreter shutdown.
assert stream.id == 1
"""
        subprocess.run([sys.executable, "-I", "-X", "dev", "-c", code, root], check=True, timeout=30)
