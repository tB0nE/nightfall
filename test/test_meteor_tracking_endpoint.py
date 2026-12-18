"""Socket regressions for the real tracking endpoint, with synthetic poses."""
import pathlib
import ctypes
import socket
import struct
import subprocess
import tempfile
import time
import unittest
import os
from unittest.mock import patch

ROOT = pathlib.Path(__file__).resolve().parents[1]


class TrackingEndpointTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="nightfall-tracking-tests-")
        cls.endpoint = str(pathlib.Path(cls.temp.name) / "endpoint")
        cls.host = str(pathlib.Path(cls.temp.name) / "host")
        cls.bridge = str(pathlib.Path(cls.temp.name) / "bridge.so")
        cls.lifecycle = str(pathlib.Path(cls.temp.name) / "lifecycle")
        common = ["c++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
                  "-I" + str(ROOT / "extensions/nightfall-xr/include")]
        subprocess.run(common + [str(ROOT / "test/pcvr_meteor_tracking_endpoint_test.cpp"),
                                 str(ROOT / "extensions/nightfall-xr/src/pcvr_meteor_tracking_endpoint.cpp"),
                                 "-pthread", "-o", cls.endpoint], check=True)
        subprocess.run(common + [str(ROOT / "test/meteor_tracking_host_probe.cpp"),
                                 "-o", cls.host], check=True)
        subprocess.run(common + [str(ROOT / "test/pcvr_meteor_endpoint_lifecycle_test.cpp"),
                                 str(ROOT / "extensions/nightfall-xr/src/pcvr_meteor_tracking_endpoint.cpp"),
                                 "-pthread", "-o", cls.lifecycle], check=True)
        subprocess.run(common + [str(ROOT / "test/meteor_tracking_client_bridge.cpp"),
                                 "-pthread", "-shared", "-fPIC", "-o", cls.bridge], check=True)
        cls.library = ctypes.CDLL(cls.bridge)
        cls.library.meteor_tracking_start_v1.argtypes = [ctypes.c_char_p]
        cls.library.meteor_tracking_start_v1.restype = ctypes.c_void_p
        cls.library.meteor_tracking_pose_v1.argtypes = [ctypes.c_void_p, ctypes.c_int64,
                                                     ctypes.POINTER(ctypes.c_float),
                                                     ctypes.POINTER(ctypes.c_uint64)]
        cls.library.meteor_tracking_stop_v1.argtypes = [ctypes.c_void_p]
        cls.library.meteor_tracking_optics_v1.argtypes = [ctypes.c_void_p,ctypes.POINTER(ctypes.c_float)]
        cls.library.meteor_tracking_controller_v1.argtypes=[ctypes.c_uint,ctypes.c_int64,
            ctypes.POINTER(ctypes.c_float),ctypes.POINTER(ctypes.c_float),ctypes.POINTER(ctypes.c_uint32),ctypes.POINTER(ctypes.c_uint64)]
        cls.library.meteor_tracking_controller_v2.argtypes=[ctypes.c_uint,ctypes.c_int64,
            ctypes.POINTER(ctypes.c_float),ctypes.POINTER(ctypes.c_float),ctypes.POINTER(ctypes.c_uint32),
            ctypes.POINTER(ctypes.c_uint32),ctypes.POINTER(ctypes.c_uint64)]
        cls.library.meteor_tracking_haptic_v1.argtypes=[ctypes.c_uint,ctypes.c_float,ctypes.c_int64]
        cls.library.meteor_tracking_hand_v1.argtypes=[ctypes.c_uint,ctypes.c_int64,ctypes.POINTER(ctypes.c_float),
            ctypes.POINTER(ctypes.c_uint32),ctypes.POINTER(ctypes.c_uint64)]

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def setUp(self):
        with socket.socket() as reserve:
            reserve.bind(("127.0.0.1", 0))
            self.port = reserve.getsockname()[1]
        self.child = subprocess.Popen([self.endpoint, str(self.port)], stdout=subprocess.PIPE,
                                      text=True)
        self.addCleanup(self.cleanup_child)
        self.assertEqual(self.child.stdout.readline().strip(), "READY synthetic tracking publisher")

    def cleanup_child(self):
        if self.child.poll() is None:
            self.child.terminate()
        self.child.wait(timeout=3)
        self.child.stdout.close()

    def test_clock_and_120_fresh_samples(self):
        result = subprocess.run([self.host, str(self.port)], capture_output=True, text=True,
                                timeout=8)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(result.stdout.splitlines()), 120)
        self.assertEqual(self.child.wait(timeout=3), 0)

    def test_same_endpoint_restarts_after_cancel_disconnect_and_stall(self):
        subprocess.run([self.lifecycle],check=True,timeout=12)

    def test_reserved_bytes_rejected(self):
        request = bytearray(struct.pack("<4sHHQQQ", b"NFXC", 1, 32, 1, 0, 0))
        request[31] = 1
        with socket.create_connection(("127.0.0.1", self.port), timeout=2) as peer:
            peer.sendall(request)
            self.assertEqual(peer.recv(1), b"")
        self.assertEqual(self.child.wait(timeout=3), 1)

    def test_haptic_pulse_stop_and_replay(self):
        with socket.create_connection(("127.0.0.1",self.port),timeout=2) as peer:
            for sequence,hand,amplitude,duration in ((0,0,.5,150),(1,1,.25,50),(2,0,0,0)):
                command=struct.pack("<4sHHQIIfI",b"NFXH",1,32,42,sequence,hand,amplitude,duration)
                peer.sendall(command)
                ack=b""
                while len(ack)<32:
                    chunk=peer.recv(32-len(ack)); self.assertTrue(chunk); ack+=chunk
                self.assertEqual(ack,command)
            peer.sendall(command)  # Duplicate sequence must close, not replay vibration.
            self.assertEqual(peer.recv(1),b"")
        self.assertEqual(self.child.wait(timeout=3),1)

    def test_haptic_wrong_epoch_rejected(self):
        with socket.create_connection(("127.0.0.1",self.port),timeout=2) as peer:
            peer.sendall(struct.pack("<4sHHQIIfI",b"NFXH",1,32,43,0,0,.5,150))
            self.assertEqual(peer.recv(1),b"")
        self.assertEqual(self.child.wait(timeout=3),1)

    def test_haptic_bridge_clamps_and_rejects_invalid_values(self):
        with patch.dict(os.environ,{"METEOR_XR_CONTROLLERS":"1","METEOR_XR_TOUCH_INPUTS":"1"}):
            context=self.library.meteor_tracking_start_v1(str(self.port).encode())
            self.assertTrue(context)
            try:
                self.assertEqual(self.library.meteor_tracking_haptic_v1(0,1,10_000_000_000),1)
                self.assertEqual(self.library.meteor_tracking_haptic_v1(1,.25,-1),1)
                self.assertEqual(self.library.meteor_tracking_haptic_v1(2,.25,50_000_000),0)
                self.assertEqual(self.library.meteor_tracking_haptic_v1(0,float("nan"),50_000_000),0)
                self.assertEqual(self.library.meteor_tracking_haptic_v1(0,.25,-2),0)
                time.sleep(.1)
            finally:
                self.library.meteor_tracking_stop_v1(context)
        self.assertEqual(self.child.wait(timeout=3),0)
        output=self.child.stdout.read()
        self.assertIn("HAPTIC hand=0 amplitude=0.500 duration_ms=150",output)
        self.assertIn("HAPTIC hand=1 amplitude=0.250 duration_ms=50",output)
        self.assertEqual(self.library.meteor_tracking_haptic_v1(0,.25,50_000_000),0)

    def test_optics_packet_and_clean_close(self):
        with socket.create_connection(("127.0.0.1",self.port),timeout=2) as peer:
            peer.sendall(struct.pack("<4sHHQQQ",b"NFXO",1,32,0,0,0))
            packet=b""
            while len(packet)<112:
                chunk=peer.recv(112-len(packet))
                self.assertTrue(chunk); packet+=chunk
            magic,version,size,epoch=struct.unpack_from("<4sHHQ",packet)
            self.assertEqual((magic,version,size,epoch),(b"NFXO",1,112,42))
            eyes=struct.unpack_from("<22f",packet,16)
            self.assertAlmostEqual(eyes[11]-eyes[0],.064)
            self.assertAlmostEqual(eyes[7],-.8)
            self.assertEqual(packet[104:],bytes(8))
            peer.sendall(struct.pack("<4sHHQQQ",b"NFXQ",1,32,0,0,0))
        self.assertEqual(self.child.wait(timeout=3),0)

    def test_bridge_requests_optics_when_enabled(self):
        with patch.dict(os.environ,{"METEOR_XR_HEADSET_OPTICS":"1"}):
            context=self.library.meteor_tracking_start_v1(str(self.port).encode())
        self.assertTrue(context)
        try:
            eyes=(ctypes.c_float*22)()
            self.assertEqual(self.library.meteor_tracking_optics_v1(context,eyes),1)
            self.assertAlmostEqual(eyes[11]-eyes[0],.064)
            self.assertAlmostEqual(eyes[18],-.7)
        finally:
            self.library.meteor_tracking_stop_v1(context)
        self.assertEqual(self.child.wait(timeout=3),0)

    def test_truncated_request_disconnect_is_bounded(self):
        with socket.create_connection(("127.0.0.1", self.port), timeout=2) as peer:
            peer.sendall(b"NFXC")
        self.assertEqual(self.child.wait(timeout=3), 1)

    def test_controller_snapshot_bridge_and_disconnect(self):
        with patch.dict(os.environ,{"METEOR_XR_CONTROLLERS":"1"}):
            context=self.library.meteor_tracking_start_v1(str(self.port).encode())
        self.assertTrue(context)
        # Keep the flag enabled for the worker's later polls too.
        with patch.dict(os.environ,{"METEOR_XR_CONTROLLERS":"1"}):
            try:
                for hand in range(2):
                    poses=(ctypes.c_float*14)(); values=(ctypes.c_float*2)(); flags=ctypes.c_uint32(); stamp=ctypes.c_uint64()
                    self.assertEqual(self.library.meteor_tracking_controller_v1(hand,time.monotonic_ns(),poses,values,ctypes.byref(flags),ctypes.byref(stamp)),1)
                    self.assertEqual(flags.value,7); self.assertAlmostEqual(values[0],.25); self.assertAlmostEqual(values[1],.75)
                    self.assertAlmostEqual(poses[0],.05 if hand==0 else .45)
                self.child.terminate(); self.child.wait(timeout=3)
                deadline=time.monotonic()+3
                while time.monotonic()<deadline:
                    if not self.library.meteor_tracking_controller_v1(0,time.monotonic_ns(),poses,values,ctypes.byref(flags),ctypes.byref(stamp)):
                        self.assertEqual(flags.value,0); self.assertEqual(list(values),[0,0]); break
                    time.sleep(.01)
                else:
                    self.fail("Disconnected controller remained active")
            finally:
                self.library.meteor_tracking_stop_v1(context)

    def test_monado_bridge_pose_and_query_limits(self):
        context = self.library.meteor_tracking_start_v1(str(self.port).encode())
        self.assertTrue(context)
        try:
            pose = (ctypes.c_float * 7)()
            stamp = ctypes.c_uint64()
            self.assertEqual(self.library.meteor_tracking_pose_v1(
                context, time.monotonic_ns(), pose, ctypes.byref(stamp)), 1)
            self.assertAlmostEqual(pose[0], .25)
            self.assertAlmostEqual(pose[6], 1)
            self.assertEqual(self.library.meteor_tracking_pose_v1(
                context, time.monotonic_ns()+1_000_000_000, pose, ctypes.byref(stamp)), 0)
        finally:
            self.library.meteor_tracking_stop_v1(context)
        self.assertEqual(self.child.wait(timeout=3), 0)

    def test_extended_controller_inputs(self):
        with patch.dict(os.environ,{"METEOR_XR_CONTROLLERS":"1","METEOR_XR_TOUCH_INPUTS":"1"}):
            context=self.library.meteor_tracking_start_v1(str(self.port).encode())
            self.assertTrue(context)
            try:
                for hand in range(2):
                    poses=(ctypes.c_float*14)(); values=(ctypes.c_float*4)()
                    buttons=ctypes.c_uint32(); flags=ctypes.c_uint32(); stamp=ctypes.c_uint64()
                    self.assertEqual(self.library.meteor_tracking_controller_v2(hand,time.monotonic_ns(),poses,values,
                        ctypes.byref(buttons),ctypes.byref(flags),ctypes.byref(stamp)),1)
                    self.assertEqual(flags.value,15); self.assertEqual(buttons.value,31)
                    self.assertEqual(list(values),[.25,.75,-.5 if hand==0 else .5,.25])
                self.assertEqual(self.library.meteor_tracking_controller_v2(0,time.monotonic_ns()+1_000_000_000,
                    poses,values,ctypes.byref(buttons),ctypes.byref(flags),ctypes.byref(stamp)),0)
                self.assertEqual(list(values),[0,0,0,0]); self.assertEqual(buttons.value,0)
                self.assertEqual(flags.value,0); self.assertEqual(stamp.value,0)
            finally:
                self.library.meteor_tracking_stop_v1(context)
        self.assertEqual(self.child.wait(timeout=3),0)

    def test_hand_joints(self):
        with patch.dict(os.environ,{"METEOR_XR_CONTROLLERS":"1","METEOR_XR_TOUCH_INPUTS":"1","METEOR_XR_HAND_JOINTS":"1"}):
            context=self.library.meteor_tracking_start_v1(str(self.port).encode())
            self.assertTrue(context)
            try:
                joints=(ctypes.c_float*182)(); flags=ctypes.c_uint32(); stamp=ctypes.c_uint64()
                self.assertEqual(self.library.meteor_tracking_hand_v1(0,time.monotonic_ns(),joints,ctypes.byref(flags),ctypes.byref(stamp)),1)
                self.assertEqual(flags.value,1); self.assertTrue(stamp.value)
                self.assertAlmostEqual(joints[25*7],.25,places=5); self.assertEqual(joints[25*7+1],1)
                self.assertEqual(self.library.meteor_tracking_hand_v1(1,time.monotonic_ns(),joints,ctypes.byref(flags),ctypes.byref(stamp)),1)
                self.assertEqual(flags.value,0); self.assertEqual(joints[0],0); self.assertEqual(joints[6],1)
                self.assertEqual(self.library.meteor_tracking_hand_v1(2,time.monotonic_ns(),joints,ctypes.byref(flags),ctypes.byref(stamp)),0)
            finally:
                self.library.meteor_tracking_stop_v1(context)
        self.assertEqual(self.child.wait(timeout=3),0)

    def test_hand_joints_not_requested_without_the_flag(self):
        # An older headset drops the connection on NFXK, so the bridge only asks when told.
        with patch.dict(os.environ,{"METEOR_XR_CONTROLLERS":"1","METEOR_XR_TOUCH_INPUTS":"1"}):
            os.environ.pop("METEOR_XR_HAND_JOINTS",None)
            context=self.library.meteor_tracking_start_v1(str(self.port).encode())
            self.assertTrue(context)
            try:
                joints=(ctypes.c_float*182)(); flags=ctypes.c_uint32(); stamp=ctypes.c_uint64()
                self.assertEqual(self.library.meteor_tracking_hand_v1(0,time.monotonic_ns(),joints,ctypes.byref(flags),ctypes.byref(stamp)),0)
            finally:
                self.library.meteor_tracking_stop_v1(context)
        self.assertEqual(self.child.wait(timeout=3),0)

    def test_monado_bridge_disconnect_invalidates_pose(self):
        context = self.library.meteor_tracking_start_v1(str(self.port).encode())
        self.assertTrue(context)
        try:
            self.child.terminate()
            self.child.wait(timeout=3)
            pose = (ctypes.c_float * 7)()
            stamp = ctypes.c_uint64()
            deadline = time.monotonic()+3
            while time.monotonic() < deadline:
                if not self.library.meteor_tracking_pose_v1(
                        context, time.monotonic_ns(), pose, ctypes.byref(stamp)):
                    break
                time.sleep(.01)
            else:
                self.fail("Disconnected tracking remained valid")
        finally:
            self.library.meteor_tracking_stop_v1(context)


if __name__ == "__main__":
    unittest.main()
