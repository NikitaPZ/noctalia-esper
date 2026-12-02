#!/usr/bin/env python3
# Esper realtime STT bridge: streams mic audio to Mistral's realtime
# transcription websocket and prints one JSON event per line on stdout:
# ready, delta, turn, done, warn, error, level (mic RMS, see below).
#
# Standalone terminal test:
#   printf '%s' "$MISTRAL_API_KEY" > /tmp/k
#   python3 esper/stt_realtime.py --key-file /tmp/k --sample-rate 16000 --pid-file /tmp/stt.pid
#   # optional: --language en --bias-json /tmp/bias.json
#   # canned audio instead of the mic: --mic-cmd 'cat /path/to/speech.wav'
# Capture formats: pw-record writing to stdout (a pipe, "-") emits Sun AU
# (".snd" magic, big-endian pcm_s16be), NOT RIFF/WAVE - writing to a real file
# emits WAV. Mic.sniff() detects AU vs WAV vs raw and normalizes (header skip
# for both containers, byteswap for AU), so default pw-record "-" capture,
# genuine WAV via --mic-cmd 'cat file.wav', and raw PCM (arecord / a
# headerless --mic-cmd) all work.
# Speak one sentence; expect {"type":"ready"}, streaming {"type":"delta",...},
# {"type":"turn","event":"start"}, then after you pause
# {"type":"turn","event":"end",...}, {"type":"done","text":...}, exit 0.
#
# Stdlib only (python3 is already a manifest dependency). The API key is read
# from --key-file and sent solely in the websocket Upgrade header - never as
# an argv value, never logged.
import argparse, base64, ctypes, hashlib, json, os, select, shlex, shutil, signal
import socket, ssl, subprocess, sys, time, urllib.parse

HOST, PORT = "api.mistral.ai", 443
WS_PATH = "/v1/audio/transcriptions/realtime"
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"  # RFC 6455 section 1.3
DEFAULT_MODEL = "voxtral-mini-transcribe-realtime-3"
EVENT_TIMEOUT, SESSION_TIMEOUT, DONE_TIMEOUT = 20, 180, 8  # watchdogs (s); on DONE_TIMEOUT expiry the bridge delivers the streamed-so-far text as a partial done rather than failing
SILENCE_TIMEOUT = 6  # post-ready: turn.end should arrive within ~3s of silence (min_silence_ms 500 + end_timeout_ms 3000 defaults); this bounds a session whose turn detection did not apply
RECV_TIMEOUT = 1.0     # per-recv timeout so signals/watchdog stay responsive
LEVEL_EMIT_INTERVAL = 0.1  # seconds; ~10 level events/s max

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def byteswap16(b):
    # AU 16-bit-linear samples are big-endian; the session declares pcm_s16le
    out = bytearray(len(b))
    out[0::2] = b[1::2]
    out[1::2] = b[0::2]
    return bytes(out)

# ---- minimal RFC 6455 client: text frames, masked sends, ping -> pong ----

def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        part = sock.recv(n - len(buf))
        if not part:
            raise ConnectionError("websocket closed")
        buf += part
    return buf

def ws_send(sock, opcode, payload):
    # client->server frames MUST be masked (RFC 6455 section 5.3): XOR the
    # payload with a random 4-byte key so the plaintext JSON never sits on
    # the wire verbatim
    mask = os.urandom(4)
    header = bytearray([0x80 | opcode, 0x80])  # FIN + mask bit; length patched below
    n = len(payload)
    if n < 126:
        header[1] |= n
    elif n < 65536:
        header[1] |= 126
        header += n.to_bytes(2, "big")
    else:
        header[1] |= 127
        header += n.to_bytes(8, "big")
    header += mask
    sock.sendall(bytes(header) + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

def ws_recv(sock):
    # one complete message ("msg", bytes) even across continuation frames
    # (events here are small text frames), or ("close", ...); pings get pongs
    frags = []
    while True:
        b1, b2 = recv_exact(sock, 2)
        fin, opcode, masked, n = b1 & 0x80, b1 & 0x0F, b2 & 0x80, b2 & 0x7F
        if n == 126:
            n = int.from_bytes(recv_exact(sock, 2), "big")
        elif n == 127:
            n = int.from_bytes(recv_exact(sock, 8), "big")
        mask = recv_exact(sock, 4) if masked else b""
        payload = recv_exact(sock, n) if n else b""
        if masked:  # server frames are unmasked per RFC, but handle either way
            payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        if opcode == 0x9:  # ping -> pong (section 5.5.2)
            ws_send(sock, 0xA, payload)
            continue
        if opcode == 0x8:
            return ("close", payload)
        frags.append(payload)
        if fin:
            return ("msg", b"".join(frags))

def connect(model, key):
    # IPv4-only: this machine has no IPv6 egress, so resolve with AF_INET and
    # connect to the explicit address instead of letting getaddrinfo pick v6
    addr = socket.getaddrinfo(HOST, PORT, socket.AF_INET, socket.SOCK_STREAM)[0][4]
    raw = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    raw.settimeout(10)
    raw.connect(addr)
    sock = ssl.create_default_context().wrap_socket(raw, server_hostname=HOST)
    ws_key = base64.b64encode(os.urandom(16)).decode()
    sock.sendall((
        f"GET {WS_PATH}?model={urllib.parse.quote(model)} HTTP/1.1\r\n"
        f"Host: {HOST}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {ws_key}\r\nSec-WebSocket-Version: 13\r\n"
        f"Authorization: Bearer {key}\r\n"  # key only ever in this header, in memory
        "\r\n"
    ).encode())
    head = b""
    while b"\r\n\r\n" not in head:  # byte-wise: never read past the headers into frames
        b = sock.recv(1)
        if not b:
            raise ConnectionError("closed during websocket handshake")
        head += b
    parts = head.split(b"\r\n", 1)[0].decode(errors="replace").split()
    if len(parts) < 2 or parts[1] != "101":
        raise ConnectionError("handshake rejected: " + " ".join(parts))
    expect = base64.b64encode(hashlib.sha1((ws_key + WS_GUID).encode()).digest())
    if expect not in head:
        raise ConnectionError("bad Sec-WebSocket-Accept")
    sock.settimeout(RECV_TIMEOUT)
    return sock

# ---- mic child: capture process whose stdout is reduced to raw PCM ----

class Mic:
    def __init__(self, args):
        if args.mic_cmd:
            cmd = shlex.split(args.mic_cmd)
        elif shutil.which("pw-record"):
            # "-" writes to stdout (a pipe), which makes pw-record emit Sun AU
            # (big-endian), not WAV; sniff() below detects and converts it
            cmd = ["pw-record", "--rate", str(args.sample_rate), "--channels", "1", "-"]
        elif shutil.which("arecord"):
            cmd = ["arecord", "-D", "default", "-f", "S16_LE", "-r", str(args.sample_rate), "-c", "1"]
        else:
            raise RuntimeError("no pw-record/arecord on PATH and no --mic-cmd given")
        # PR_SET_PDEATHSIG: if the bridge itself is SIGKILLed, the kernel kills
        # the mic child too, so a killed session can never orphan pw-record
        def pdeathsig():
            ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG = 1
        self.proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, preexec_fn=pdeathsig)
        self.fd = self.proc.stdout.fileno()
        self.buf = b""
        self.swap = False  # samples are big-endian and need byteswap16 (set by sniff)

    def _fill(self, n):
        while len(self.buf) < n:
            chunk = os.read(self.fd, 65536)
            if not chunk:
                return False
            self.buf += chunk
        return True

    def sniff(self):
        # Detect the container the capture wrote and reduce the stream to raw
        # s16le PCM. Returns (swap, sample_rate): swap=True when samples are
        # big-endian and must be byteswapped on append (the session declares
        # pcm_s16le); sample_rate is the container's declared rate, or None for
        # raw passthrough (then the --sample-rate flag stands).
        if not self._fill(4):
            return False, None
        if self.buf[:4] == b"RIFF":
            # WAV: "RIFF"<size>"WAVE" then chunks <id 4><size 4><data, padded
            # to even>. Walk chunks (tolerating arbitrary intermediate ones),
            # remember the fmt chunk's sample rate, and stop after the "data"
            # chunk header so only raw PCM remains. WAV samples are LE.
            if not self._fill(12):
                return False, None
            self.buf = self.buf[12:]
            rate = None
            while self._fill(8):
                cid, size = self.buf[:4], int.from_bytes(self.buf[4:8], "little")
                self.buf = self.buf[8:]
                if cid == b"data":
                    return False, rate
                if not self._fill(size + (size & 1)):
                    return False, rate
                if cid == b"fmt " and size >= 8:
                    rate = int.from_bytes(self.buf[4:8], "little")  # fmt payload bytes 4-8 = sample rate
                self.buf = self.buf[size + (size & 1):]
        if self.buf[:4] == b".snd":
            # Sun AU, big-endian header (pw-record to a stdout pipe emits
            # this): <magic 4><data offset 4><encoding 4><rate 4><channels 4>
            if not self._fill(24):
                return False, None
            data_off = int.from_bytes(self.buf[4:8], "big")
            encoding = int.from_bytes(self.buf[12:16], "big")
            rate = int.from_bytes(self.buf[16:20], "big")
            if not (24 <= data_off <= 1_000_000):
                data_off = 24
            if not self._fill(data_off):
                return False, None
            self.buf = self.buf[data_off:]
            # encoding 3 = 16-bit linear PCM, stored big-endian in AU
            return encoding == 3, (rate if rate > 0 else None)
        # raw output (arecord, headerless --mic-cmd, ffmpeg raw): passthrough
        return False, None

    def read_pcm(self, n):
        if not self._fill(n):
            return b""
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self.proc.kill()

def main():
    ap = argparse.ArgumentParser(description="Esper realtime STT bridge (JSON lines on stdout)")
    ap.add_argument("--key-file", required=True, help="file holding the API key (never an argv value)")
    ap.add_argument("--model", default=DEFAULT_MODEL)
    ap.add_argument("--language", default="")
    ap.add_argument("--sample-rate", type=int, default=16000)
    ap.add_argument("--bias-json", default="", help="path to a JSON array of context_bias strings")
    ap.add_argument("--pid-file", default="")
    ap.add_argument("--mic-cmd", default="", help="override capture command, e.g. 'cat speech.wav'")
    args = ap.parse_args()

    try:
        with open(args.key_file) as f:
            key = f.read().strip()
        if not key:
            raise ValueError("key file is empty")
    except (OSError, ValueError) as e:
        emit({"type": "error", "message": f"cannot read key file: {e}"})
        return 1
    if args.pid_file:
        with open(args.pid_file, "w") as f:
            f.write(str(os.getpid()))
    bias = []
    if args.bias_json:
        with open(args.bias_json) as f:
            loaded = json.load(f)
        bias = [str(x) for x in loaded] if isinstance(loaded, list) else []

    sig = {"stop": False}
    signal.signal(signal.SIGTERM, lambda s, f: sig.update(stop=True))  # -> graceful wrap-up
    signal.signal(signal.SIGINT, lambda s, f: sig.update(stop=True))

    sock = mic = None
    code = 1
    try:
        sock = connect(args.model, key)
        mic = Mic(args)
        mic.swap, mic_rate = mic.sniff()
        # trust the container's declared rate over the CLI flag: a mismatch
        # would silently poison the session (wrong-speed audio, VAD sees noise)
        sample_rate = mic_rate or args.sample_rate
        chunk_bytes = max(320, sample_rate * 2 // 10)  # 100 ms of s16le mono at the true rate
        if mic_rate is not None and mic_rate != args.sample_rate:
            emit({"type": "warn", "message": f"mic reports {mic_rate} Hz, requested {args.sample_rate} Hz; using {mic_rate}"})
        start = last_event = time.monotonic()
        created = ready = sent_end = wrapping = False
        acc = ""  # streamed-so-far transcript, delivered as a partial done on wrap-up timeout
        wrap_deadline = 0.0
        last_level_at = 0.0  # level-event throttle clock (see the mic branch below)

        def send(obj):
            ws_send(sock, 0x1, json.dumps(obj).encode())

        def finalize():
            # one utterance per session: stop the mic, close the input side so
            # the server finishes turn detection and sends transcription.done
            nonlocal sent_end, wrapping, wrap_deadline
            if mic is not None:
                mic.stop()
            if not sent_end:
                sent_end = True
                send({"type": "input_audio.end"})
            wrapping = True
            wrap_deadline = time.monotonic() + DONE_TIMEOUT

        while True:
            now = time.monotonic()
            if sig["stop"] and not wrapping:
                finalize()
            # watchdog budget by phase: before `ready` the 20s handshake budget
            # applies; after `ready`, 6s with no server event means the user went
            # silent and no turn.end is coming, so finalize exactly as turn.end
            # would (stop mic, input_audio.end, wait for transcription.done)
            if not wrapping and (now - last_event > (SILENCE_TIMEOUT if ready else EVENT_TIMEOUT) or now - start > SESSION_TIMEOUT):
                finalize()
            if wrapping and now > wrap_deadline:
                # no transcription.done in time: deliver the streamed-so-far
                # text as a partial done so callers keep one delivery path
                emit({"type": "done", "text": acc, "language": "", "partial": True})
                code = 0
                break
            want_mic = ready and not sent_end
            if sock.pending() > 0:  # decrypted bytes already buffered: skip select
                readable = [sock]
            else:
                readable, _, _ = select.select([sock] + ([mic.fd] if want_mic else []), [], [], 0.5)
            if sock in readable or sock.pending() > 0:
                try:
                    kind, payload = ws_recv(sock)
                except (socket.timeout, ssl.SSLError):
                    continue
                last_event = time.monotonic()
                if kind == "close":
                    emit({"type": "error", "message": "server closed the websocket"})
                    break
                try:
                    ev = json.loads(payload.decode("utf-8"))
                except (ValueError, UnicodeDecodeError):
                    continue
                if not isinstance(ev, dict):
                    continue
                t = ev.get("type", "")
                if t == "session.created" and not created:
                    created = True
                    # session fields freeze once audio starts, so this must go
                    # BEFORE the first input_audio.append
                    session = {"audio_format": {"encoding": "pcm_s16le", "sample_rate": sample_rate},
                               "turn_detection": {}}  # enables turn.start / turn.end
                    if args.language:
                        session["language"] = args.language
                    if bias:
                        session["context_bias"] = bias  # same entries as the file endpoint
                    send({"type": "session.update", "session": session})
                elif t == "session.updated":
                    ready = True
                    # the echo is the session the server actually applied - it
                    # shows turn_detection when it took, so consumers can tell
                    emit({"type": "ready", "session": ev.get("session")})
                elif t == "transcription.text.delta":
                    # deltas are append-only: forward as-is, never re-assembled;
                    # also accumulate so the wrap-up timeout can deliver a partial
                    text = ev.get("text") or ev.get("delta") or ""
                    acc += text
                    emit({"type": "delta", "text": text})
                elif t.startswith("turn."):
                    out = {"type": "turn", "event": t[len("turn."):]}
                    if "end_reason" in ev:
                        out["end_reason"] = ev["end_reason"]
                    emit(out)
                    if out["event"] == "end" and not wrapping:
                        finalize()
                elif t == "transcription.done":
                    emit({"type": "done", "text": ev.get("text", ""), "language": ev.get("language", ""), "partial": False})
                    code = 0
                    break
                elif t == "error":
                    emit({"type": "error", "message": json.dumps(ev.get("error", ev))[:300]})
                    break
            elif want_mic and mic.fd in readable:
                pcm = mic.read_pcm(chunk_bytes)
                if mic.swap:
                    pcm = byteswap16(pcm)
                if pcm:
                    # level events: RMS of the s16 chunk, normalized to 0..1; the panel's
                    # sparkline is the only consumer, so 10 Hz is plenty and keeps the
                    # onLine callback inside its CPU budget. (sq, not acc: acc is the
                    # transcript accumulator and must stay a string.)
                    now = time.monotonic()
                    if now - last_level_at >= LEVEL_EMIT_INTERVAL:
                        last_level_at = now
                        sq = 0
                        for j in range(0, len(pcm) - 1, 2):
                            v = pcm[j] | (pcm[j+1] << 8)
                            if v >= 32768: v -= 65536
                            sq += v * v
                        rms = min(1.0, (sq / max(1, len(pcm) // 2)) ** 0.5 / 32768)
                        emit({"type": "level", "rms": round(rms, 3)})
                    send({"type": "input_audio.append", "audio": base64.b64encode(pcm).decode()})
                else:  # mic EOF (e.g. --mic-cmd cat finished): close the input side
                    finalize()
    except (OSError, ConnectionError, RuntimeError, ValueError) as e:
        emit({"type": "error", "message": str(e)[:300]})
        code = 1
    finally:
        if mic is not None:
            mic.stop()  # never leave the capture child behind, whatever the exit path
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
        if args.pid_file:
            try:
                os.unlink(args.pid_file)
            except OSError:
                pass
    return code

if __name__ == "__main__":
    sys.exit(main())
