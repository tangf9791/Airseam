# -*- coding: utf-8 -*-
"""Windows GStreamer 1.28 TCP Annex-B Turbo receiver worker (--turbo-worker).

Reuses the bundled uxplay GStreamer runtime (+0 MB binary overhead) to receive
zero-loss, bounded-latency HEVC/H.264 Annex-B Access Units over dedicated
TCP_NODELAY from Airseam Mac Companion's TurboStreamer and push them directly
into `appsrc ! h265parse/h264parse ! d3d11*dec ! d3d11videosink`.
"""

from __future__ import annotations

import argparse
from collections import deque
import ctypes
import json
import os
import socket
import struct
import sys
import threading
import time
from pathlib import Path

GST_STATE_NULL = 1
GST_STATE_PLAYING = 4
GST_STATE_CHANGE_FAILURE = 0

GST_PAD_PROBE_TYPE_BUFFER = 16
GST_PAD_PROBE_OK = 1

GST_MESSAGE_EOS = 1 << 0
GST_MESSAGE_ERROR = 1 << 1

_MAX_FRAME_BYTES = 16 * 1024 * 1024


class _GstPadProbeInfo(ctypes.Structure):
    """Matches GstPadProbeInfo on Windows x64 (LLP64 ABI)."""

    _fields_ = [
        ("type", ctypes.c_uint32),
        ("id", ctypes.c_ulong),
        ("data", ctypes.c_void_p),
        ("offset", ctypes.c_uint64),
        ("size", ctypes.c_uint32),
    ]


_PAD_PROBE_CB = ctypes.CFUNCTYPE(
    ctypes.c_int,
    ctypes.c_void_p,
    ctypes.POINTER(_GstPadProbeInfo),
    ctypes.c_void_p,
)


def build_turbo_pipeline_desc(
    port: int,
    codec: str = "hevc",
    video_sink: str = "d3d11videosink",
    hw_decode: bool = True,
    jitter_ms: int = 12,
) -> tuple[str, str]:
    """Build a zero-wait GStreamer appsrc decode+render pipeline string.

    `port` and `jitter_ms` are kept for API compatibility; transport framing is
    handled by the worker's TCP_NODELAY receiver pushing exact Access Units.
    Returns (pipeline_description, decoder_element_name).
    """
    _ = (port, jitter_ms)
    c = "h264" if str(codec).strip().lower() == "h264" else "hevc"
    sink = "d3d12videosink" if str(video_sink).strip().lower() == "d3d12videosink" else "d3d11videosink"

    if c == "h264":
        media_caps = "video/x-h264,stream-format=byte-stream,alignment=au"
        parser = "h264parse config-interval=-1"
        if hw_decode:
            # Zero-frame-lag H.264 path: avdec_h264 (max-threads=1) flushes every frame
            # immediately (~4.7ms at 2560x1440) and uploads straight to GPU via d3d11upload.
            # Async GPU decoders (d3d11h264dec/d3d12h264dec) hold 1 full frame on idle!
            dec = "avdec_h264(0-lag)"
            sink = "d3d11videosink"
            chain = "avdec_h264 name=dec max-threads=1 ! d3d11upload ! d3d11colorconvert ! "
        else:
            dec = "avdec_h264"
            chain = "avdec_h264 name=dec max-threads=1 ! videoconvert ! "
    else:
        media_caps = "video/x-h265,stream-format=byte-stream,alignment=au"
        parser = "h265parse config-interval=-1"
        if hw_decode:
            dec = "d3d12h265dec" if sink == "d3d12videosink" else "d3d11h265dec"
            dec_props = " discard-corrupted-frames=true" if dec == "d3d11h265dec" else ""
            chain = f"{dec} name=dec{dec_props} ! "
        else:
            dec = "avdec_h265"
            chain = "avdec_h265 name=dec ! videoconvert ! "

    desc = (
        f"appsrc name=src is-live=true format=time do-timestamp=true stream-type=stream "
        f'block=false max-bytes=0 caps="{media_caps}" '
        f"! {parser} ! {chain}"
        f"{sink} name=sink sync=false qos=false async=false "
        f"enable-last-sample=false enable-navigation-events=false force-aspect-ratio=false"
    )
    return desc, dec


def _resolve_uxplay_dir() -> Path | None:
    env_exe = os.environ.get("UXPLAY_EXE")
    if env_exe and Path(env_exe).is_file():
        return Path(env_exe).resolve().parent
    candidates: list[Path] = []
    if getattr(sys, "frozen", False):
        app_dir = Path(sys.executable).resolve().parent
        meipass = Path(getattr(sys, "_MEIPASS", app_dir))
        candidates += [
            app_dir / "uxplay",
            meipass / "uxplay",
            Path(os.environ.get("LOCALAPPDATA", str(Path.home()))) / "Airseam" / "uxplay",
        ]
    else:
        here = Path(__file__).resolve().parent
        candidates += [here / "uxplay", Path.cwd() / "uxplay"]
    for d in candidates:
        if (d / "bin" / "libgstreamer-1.0-0.dll").is_file():
            return d
    return None


def _emit(payload: dict) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


class _GstBinding:
    def __init__(self, uxplay_dir: Path):
        self.uxplay_dir = uxplay_dir
        bin_dir = uxplay_dir / "bin"
        plugin_dir = uxplay_dir / "lib" / "gstreamer-1.0"
        scanner = uxplay_dir / "libexec" / "gstreamer-1.0" / "gst-plugin-scanner.exe"
        schemas = uxplay_dir / "share" / "glib-2.0" / "schemas"
        rt = Path(os.environ.get("LOCALAPPDATA", str(Path.home()))) / "Airseam"
        try:
            rt.mkdir(parents=True, exist_ok=True)
        except OSError:
            pass

        if hasattr(os, "add_dll_directory"):
            os.add_dll_directory(str(bin_dir))
        os.environ["PATH"] = str(bin_dir) + os.pathsep + os.environ.get("PATH", "")
        if plugin_dir.is_dir():
            os.environ["GST_PLUGIN_PATH"] = str(plugin_dir)
        if scanner.is_file():
            os.environ["GST_PLUGIN_SCANNER"] = str(scanner)
        if schemas.is_dir():
            os.environ["GSETTINGS_SCHEMA_DIR"] = str(schemas)
        os.environ["GST_REGISTRY"] = str(rt / "gstreamer-registry.bin")

        self.gst = ctypes.CDLL(str(bin_dir / "libgstreamer-1.0-0.dll"))
        self.gstapp = ctypes.CDLL(str(bin_dir / "libgstapp-1.0-0.dll"))
        self.gstvideo = ctypes.CDLL(str(bin_dir / "libgstvideo-1.0-0.dll"))
        self.glib = ctypes.CDLL(str(bin_dir / "libglib-2.0-0.dll"))

        gst = self.gst
        gst.gst_init.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        gst.gst_init.restype = None
        gst.gst_version_string.argtypes = []
        gst.gst_version_string.restype = ctypes.c_char_p
        gst.gst_parse_launch.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p)]
        gst.gst_parse_launch.restype = ctypes.c_void_p
        gst.gst_bin_get_by_name.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        gst.gst_bin_get_by_name.restype = ctypes.c_void_p
        gst.gst_element_get_static_pad.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        gst.gst_element_get_static_pad.restype = ctypes.c_void_p
        gst.gst_pad_add_probe.argtypes = [ctypes.c_void_p, ctypes.c_int, _PAD_PROBE_CB, ctypes.c_void_p, ctypes.c_void_p]
        gst.gst_pad_add_probe.restype = ctypes.c_ulong
        gst.gst_element_set_state.argtypes = [ctypes.c_void_p, ctypes.c_int]
        gst.gst_element_set_state.restype = ctypes.c_int
        gst.gst_element_get_bus.argtypes = [ctypes.c_void_p]
        gst.gst_element_get_bus.restype = ctypes.c_void_p
        gst.gst_bus_timed_pop_filtered.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_int]
        gst.gst_bus_timed_pop_filtered.restype = ctypes.c_void_p
        gst.gst_message_parse_error.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_void_p)]
        gst.gst_message_parse_error.restype = None
        gst.gst_pad_get_current_caps.argtypes = [ctypes.c_void_p]
        gst.gst_pad_get_current_caps.restype = ctypes.c_void_p
        gst.gst_caps_get_structure.argtypes = [ctypes.c_void_p, ctypes.c_uint]
        gst.gst_caps_get_structure.restype = ctypes.c_void_p
        gst.gst_structure_get_int.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.POINTER(ctypes.c_int)]
        gst.gst_structure_get_int.restype = ctypes.c_int
        gst.gst_buffer_new_allocate.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p]
        gst.gst_buffer_new_allocate.restype = ctypes.c_void_p
        gst.gst_buffer_fill.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]
        gst.gst_buffer_fill.restype = ctypes.c_size_t
        gst.gst_mini_object_unref.argtypes = [ctypes.c_void_p]
        gst.gst_mini_object_unref.restype = None
        gst.gst_object_unref.argtypes = [ctypes.c_void_p]
        gst.gst_object_unref.restype = None

        self.gstapp.gst_app_src_push_buffer.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        self.gstapp.gst_app_src_push_buffer.restype = ctypes.c_int
        self.gstapp.gst_app_src_end_of_stream.argtypes = [ctypes.c_void_p]
        self.gstapp.gst_app_src_end_of_stream.restype = ctypes.c_int

        self.gstvideo.gst_video_overlay_expose.argtypes = [ctypes.c_void_p]
        self.gstvideo.gst_video_overlay_expose.restype = None

        self.glib.g_free.argtypes = [ctypes.c_void_p]
        self.glib.g_free.restype = None
        self.glib.g_error_free.argtypes = [ctypes.c_void_p]
        self.glib.g_error_free.restype = None

        gst.gst_init(None, None)

    def version(self) -> str:
        raw = self.gst.gst_version_string()
        return raw.decode("utf-8", errors="replace") if raw else "unknown"


class _GErrorHeader(ctypes.Structure):
    _fields_ = [
        ("domain", ctypes.c_uint32),
        ("code", ctypes.c_int),
        ("message", ctypes.c_char_p),
    ]


def _extract_gerror(binding: _GstBinding, gerr_ptr: ctypes.c_void_p) -> str:
    if not gerr_ptr.value:
        return "unknown GStreamer error"
    try:
        err_obj = ctypes.cast(gerr_ptr, ctypes.POINTER(_GErrorHeader)).contents
        msg = err_obj.message.decode("utf-8", errors="replace") if err_obj.message else "error"
    finally:
        binding.glib.g_error_free(gerr_ptr)
    return msg


def _recv_exact(sock: socket.socket, size: int, stop_event: threading.Event) -> bytes | None:
    buf = bytearray(size)
    view = memoryview(buf)
    got = 0
    while got < size and not stop_event.is_set():
        try:
            n = sock.recv_into(view[got:], size - got)
        except socket.timeout:
            continue
        except OSError:
            return None
        if n <= 0:
            return None
        got += n
    if got < size:
        return None
    return bytes(buf)


def _run_self_test(binding: _GstBinding) -> int:
    gst = binding.gst
    checks = [
        ("HEVC_HW", build_turbo_pipeline_desc(0, "hevc", "d3d11videosink", True, 12)),
        ("H264_HW", build_turbo_pipeline_desc(0, "h264", "d3d11videosink", True, 12)),
        ("HEVC_SW", build_turbo_pipeline_desc(0, "hevc", "d3d11videosink", False, 12)),
    ]
    results: dict[str, bool] = {}
    for label, (desc, _dec) in checks:
        gerr = ctypes.c_void_p()
        pipe = gst.gst_parse_launch(desc.encode("utf-8"), ctypes.byref(gerr))
        if not pipe:
            msg = _extract_gerror(binding, gerr)
            _emit({"event": "self_test", "ok": False, "failed": label, "msg": msg})
            return 2
        if gerr.value:
            binding.glib.g_error_free(gerr)
        src = gst.gst_bin_get_by_name(pipe, b"src")
        sink = gst.gst_bin_get_by_name(pipe, b"sink")
        spad = gst.gst_element_get_static_pad(sink, b"sink") if sink else None
        ok = bool(src and sink and spad)
        results[label] = ok
        for p in (spad, src, sink, pipe):
            if p:
                gst.gst_object_unref(p)
        if not ok:
            _emit({"event": "self_test", "ok": False, "failed": label, "msg": "missing src/sink element"})
            return 3
    _emit({
        "event": "self_test",
        "ok": True,
        "version": binding.version(),
        "transport": "tcp-annexb-appsrc",
        "pipelines": results,
    })
    return 0


def run_turbo_worker(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--turbo-worker", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--hwnd", type=int, default=0)  # kept for CLI compatibility
    parser.add_argument("--port", type=int, default=24820)
    parser.add_argument("--codec", default="hevc")
    parser.add_argument("--sink", default="d3d11videosink")
    parser.add_argument("--jitter", type=int, default=12)
    args, _unknown = parser.parse_known_args(argv)

    ux_dir = _resolve_uxplay_dir()
    if ux_dir is None:
        _emit({"event": "error", "msg": "Bundled GStreamer runtime (uxplay/bin) not found"})
        return 1

    try:
        binding = _GstBinding(ux_dir)
    except OSError as exc:
        _emit({"event": "error", "msg": f"Failed to load GStreamer DLLs: {exc}"})
        return 1

    if args.self_test:
        return _run_self_test(binding)

    gst = binding.gst
    gstapp = binding.gstapp
    gstvideo = binding.gstvideo
    stop_event = threading.Event()
    state_lock = threading.Lock()
    shared = {
        "appsrc": None,
        "sink": None,
        "frame_count": 0,
        "rx_bytes": 0,
        "dec_ms_sum": 0.0,
        "dec_ms_count": 0,
        "seen_frame": False,
        "first_emitted": False,
        "width": 0,
        "height": 0,
    }
    push_times: deque[float] = deque(maxlen=32)
    callbacks_keepalive: list[_PAD_PROBE_CB] = []

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        srv.bind(("0.0.0.0", int(args.port)))
        srv.listen(2)
        srv.settimeout(0.5)
    except OSError as exc:
        srv.close()
        _emit({"event": "error", "msg": f"Failed to listen on TCP port {args.port}: {exc}"})
        return 4

    def _on_stdin() -> None:
        try:
            for raw_line in sys.stdin:
                cmd = raw_line.strip().lower()
                if cmd == "stop":
                    stop_event.set()
                    break
                if cmd == "expose":
                    with state_lock:
                        sink_ptr = shared["sink"]
                    if sink_ptr:
                        try:
                            gstvideo.gst_video_overlay_expose(sink_ptr)
                        except OSError:
                            pass
        except (OSError, ValueError):
            stop_event.set()

    def _tcp_recv_loop() -> None:
        while not stop_event.is_set():
            try:
                conn, _addr = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                conn.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2 * 1024 * 1024)
                if hasattr(socket, "IP_TOS"):
                    try:
                        conn.setsockopt(socket.IPPROTO_IP, socket.IP_TOS, 0x10)
                    except OSError:
                        pass
                conn.settimeout(0.5)
            except OSError:
                conn.close()
                continue
            try:
                while not stop_event.is_set():
                    hdr = _recv_exact(conn, 4, stop_event)
                    if hdr is None:
                        break
                    (frame_len,) = struct.unpack(">I", hdr)
                    if frame_len <= 0 or frame_len > _MAX_FRAME_BYTES:
                        break
                    payload = _recv_exact(conn, frame_len, stop_event)
                    if payload is None:
                        break
                    with state_lock:
                        src_ptr = shared["appsrc"]
                        shared["rx_bytes"] += frame_len + 4
                    if not src_ptr:
                        continue
                    gbuf = gst.gst_buffer_new_allocate(None, frame_len, None)
                    if not gbuf:
                        continue
                    gst.gst_buffer_fill(gbuf, 0, payload, frame_len)
                    with state_lock:
                        push_times.append(time.perf_counter())
                    # gst_app_src_push_buffer takes ownership of gbuf (transfer-full).
                    gstapp.gst_app_src_push_buffer(src_ptr, gbuf)
            finally:
                try:
                    conn.close()
                except OSError:
                    pass

    def _build_and_start(hw_decode: bool):
        desc, dec_name = build_turbo_pipeline_desc(
            port=args.port,
            codec=args.codec,
            video_sink=args.sink,
            hw_decode=hw_decode,
            jitter_ms=args.jitter,
        )
        gerr = ctypes.c_void_p()
        pipe = gst.gst_parse_launch(desc.encode("utf-8"), ctypes.byref(gerr))
        if not pipe:
            return None, None, None, None, [], dec_name, _extract_gerror(binding, gerr)
        if gerr.value:
            binding.glib.g_error_free(gerr)

        appsrc = gst.gst_bin_get_by_name(pipe, b"src")
        sink = gst.gst_bin_get_by_name(pipe, b"sink")
        bus = gst.gst_element_get_bus(pipe)
        spad = gst.gst_element_get_static_pad(sink, b"sink") if sink else None

        if not (appsrc and sink and bus and spad):
            for p in (spad, appsrc, sink, bus, pipe):
                if p:
                    gst.gst_object_unref(p)
            return None, None, None, None, [], dec_name, "missing required pipeline element or pad"

        # Let d3d11videosink/d3d12videosink own its native Win32 SwapChain HWND;
        # parent Airseam embeds GSTD3D11/GstD3D12Hwnd via SetParent.
        local_cbs: list[_PAD_PROBE_CB] = []

        def _buffer_probe(pad, _info_ptr, _user):
            try:
                now_pc = time.perf_counter()
                with state_lock:
                    shared["frame_count"] += 1
                    shared["seen_frame"] = True
                    need_dims = (shared["width"] == 0 or shared["height"] == 0)
                    if push_times:
                        dt_ms = (now_pc - push_times.popleft()) * 1000.0
                        if 0.0 <= dt_ms <= 5000.0:
                            shared["dec_ms_sum"] += dt_ms
                            shared["dec_ms_count"] += 1
                if need_dims:
                    caps = gst.gst_pad_get_current_caps(pad)
                    if caps:
                        try:
                            st = gst.gst_caps_get_structure(caps, 0)
                            if st:
                                w = ctypes.c_int(0)
                                h = ctypes.c_int(0)
                                ok_w = gst.gst_structure_get_int(st, b"width", ctypes.byref(w))
                                ok_h = gst.gst_structure_get_int(st, b"height", ctypes.byref(h))
                                if ok_w and ok_h and w.value > 0 and h.value > 0:
                                    with state_lock:
                                        shared["width"] = int(w.value)
                                        shared["height"] = int(h.value)
                        finally:
                            gst.gst_mini_object_unref(caps)
            except Exception:  # noqa: BLE001
                pass
            return GST_PAD_PROBE_OK

        buf_cb = _PAD_PROBE_CB(_buffer_probe)
        local_cbs.append(buf_cb)
        gst.gst_pad_add_probe(spad, GST_PAD_PROBE_TYPE_BUFFER, buf_cb, None, None)

        ret = gst.gst_element_set_state(pipe, GST_STATE_PLAYING)
        if ret == GST_STATE_CHANGE_FAILURE:
            gst.gst_element_set_state(pipe, GST_STATE_NULL)
            for p in (spad, appsrc, sink, bus, pipe):
                if p:
                    gst.gst_object_unref(p)
            return None, None, None, None, [], dec_name, f"{dec_name} failed to enter PLAYING state"

        gst.gst_object_unref(spad)
        return pipe, appsrc, sink, bus, local_cbs, dec_name, ""

    def _teardown(pipe, appsrc, sink, bus) -> None:
        with state_lock:
            shared["appsrc"] = None
            shared["sink"] = None
        if pipe:
            gst.gst_element_set_state(pipe, GST_STATE_NULL)
        for p in (appsrc, sink, bus, pipe):
            if p:
                gst.gst_object_unref(p)

    hw_mode = True
    pipe, appsrc, sink, bus, cbs, dec_name, err_msg = _build_and_start(True)
    if pipe is None:
        hw_mode = False
        pipe, appsrc, sink, bus, cbs, dec_name, err_msg2 = _build_and_start(False)
        if pipe is None:
            srv.close()
            _emit({"event": "error", "msg": err_msg2 or err_msg})
            return 2
        _emit({"event": "decoder_fallback", "decoder": dec_name, "reason": err_msg})

    callbacks_keepalive.extend(cbs)
    with state_lock:
        shared["appsrc"] = appsrc
        shared["sink"] = sink

    threading.Thread(target=_on_stdin, daemon=True, name="turbo-stdin").start()
    threading.Thread(target=_tcp_recv_loop, daemon=True, name="turbo-tcp").start()

    _emit({
        "event": "ready",
        "port": int(args.port),
        "codec": "h264" if str(args.codec).lower() == "h264" else "hevc",
        "decoder": dec_name,
        "hw": hw_mode,
        "transport": "tcp",
    })

    last_stats = time.monotonic()
    last_frames = 0
    last_rx_bytes = 0
    exit_code = 0

    try:
        while not stop_event.is_set():
            msg = gst.gst_bus_timed_pop_filtered(
                bus,
                50_000_000,  # 50 ms
                GST_MESSAGE_ERROR | GST_MESSAGE_EOS,
            )
            if msg:
                gerr = ctypes.c_void_p()
                dbg = ctypes.c_void_p()
                gst.gst_message_parse_error(msg, ctypes.byref(gerr), ctypes.byref(dbg))
                gst.gst_mini_object_unref(msg)
                if dbg.value:
                    binding.glib.g_free(dbg)
                if gerr.value:
                    emsg = _extract_gerror(binding, gerr)
                    if hw_mode:
                        _teardown(pipe, appsrc, sink, bus)
                        hw_mode = False
                        pipe, appsrc, sink, bus, cbs, dec_name, sw_err = _build_and_start(False)
                        if pipe is None:
                            _emit({"event": "error", "msg": sw_err or emsg})
                            exit_code = 3
                            break
                        callbacks_keepalive.extend(cbs)
                        with state_lock:
                            shared["appsrc"] = appsrc
                            shared["sink"] = sink
                        _emit({"event": "decoder_fallback", "decoder": dec_name, "reason": emsg})
                        continue
                    _emit({"event": "error", "msg": emsg})
                    exit_code = 3
                    break
                break

            now = time.monotonic()
            with state_lock:
                seen = shared["seen_frame"]
                first_emitted = shared["first_emitted"]
                w = shared["width"]
                h = shared["height"]
                fc = shared["frame_count"]
                rb = shared["rx_bytes"]
                if seen and not first_emitted:
                    shared["first_emitted"] = True

            if seen and not first_emitted:
                _emit({"event": "first_frame", "width": w, "height": h})

            if now - last_stats >= 1.0:
                dt = max(0.001, now - last_stats)
                fps = (fc - last_frames) / dt
                mbps = ((rb - last_rx_bytes) * 8.0) / (dt * 1_000_000.0)
                with state_lock:
                    dms = shared["dec_ms_sum"]
                    dcnt = shared["dec_ms_count"]
                    shared["dec_ms_sum"] = 0.0
                    shared["dec_ms_count"] = 0
                avg_dec_ms = (dms / dcnt) if dcnt > 0 else 0.0
                last_stats = now
                last_frames = fc
                last_rx_bytes = rb
                if seen:
                    _emit({
                        "event": "stats",
                        "fps": round(fps, 1),
                        "width": w,
                        "height": h,
                        "mbps": round(mbps, 2),
                        "dec_ms": round(avg_dec_ms, 1),
                    })
    finally:
        stop_event.set()
        try:
            srv.close()
        except OSError:
            pass
        _teardown(pipe, appsrc, sink, bus)
    return exit_code


if __name__ == "__main__":
    sys.exit(run_turbo_worker(sys.argv[1:]))
