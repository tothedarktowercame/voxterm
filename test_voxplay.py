"""Run with python3 test_voxplay.py. No Android device or audio output needed."""
import io
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
import wave


ROOT = Path(__file__).resolve().parent


def wav_bytes(rate=16000, channels=1, width=2, frames=37):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setnchannels(channels)
        wav.setsampwidth(width)
        wav.setframerate(rate)
        wav.writeframes(bytes(frames * channels * width))
    return buf.getvalue()


class Voxplay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.work = Path(directory.name)
        cls.player = cls.work / "voxplay"
        subprocess.run(["sh", "android/build.sh", "host"], cwd=ROOT, check=True,
                       env=dict(os.environ, PROG="voxplay", OUT=str(cls.player)))

    def play(self, data, stdin=False):
        if stdin:
            args, payload = [self.player, "-"], data
        else:
            path = self.work / "input.wav"
            path.write_bytes(data)
            args, payload = [self.player, path], None
        return subprocess.run(args, input=payload, capture_output=True, timeout=5)

    def check_frames(self, data, rate, channels, frames, stdin=False):
        result = self.play(data, stdin)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, b"")
        self.assertEqual(result.stdout, f"rate={rate} channels={channels} frames={frames}\n".encode())

    def check_error(self, data, message):
        result = self.play(data)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(result.stderr.startswith(b"voxplay: "), result.stderr)
        self.assertIn(message, result.stderr)
        self.assertEqual(result.stdout, b"")

    def test_mono(self):
        self.check_frames(wav_bytes(), 16000, 1, 37)

    def test_stereo(self):
        self.check_frames(wav_bytes(22050, 2, frames=2049), 22050, 2, 2049)

    def test_extra_chunk(self):
        data = wav_bytes(44100)
        pos = data.index(b"data")
        chunk = b"JUNK" + struct.pack("<I", 3) + b"abc\0"
        data = data[:pos] + chunk + data[pos:]
        data = data[:4] + struct.pack("<I", len(data) - 8) + data[8:]
        self.check_frames(data, 44100, 1, 37, stdin=True)

    def test_streamed(self):
        data = bytearray(wav_bytes(22050, 2, frames=1025))
        for size in (0xFFFFFFFF, 0):
            with self.subTest(size=size):
                struct.pack_into("<I", data, data.index(b"data") + 4, size)
                self.check_frames(data, 22050, 2, 1025, stdin=True)

    def test_espeak_placeholder_length_on_a_pipe(self):
        # espeak-ng --stdout on phone2 (2026-12-29): data size 0x7ffff000.
        data = bytearray(wav_bytes(22050, 1, frames=501))
        struct.pack_into("<I", data, data.index(b"data") + 4, 0x7FFFF000)
        self.check_frames(data, 22050, 1, 501, stdin=True)

    def test_non_wav(self):
        self.check_error(b"this is not a WAV file", b"not a RIFF WAV")

    def test_8_bit(self):
        self.check_error(wav_bytes(width=1), b"PCM16")

    def test_extensible_pcm(self):
        data = bytearray(wav_bytes(48000, 2))
        pos = data.index(b"data")
        pcm = bytes.fromhex("01000000 0000 1000 8000 00aa00389b71")
        data[pos:pos] = struct.pack("<HHI", 22, 16, 3) + pcm
        struct.pack_into("<I", data, 4, len(data) - 8)
        struct.pack_into("<IH", data, data.index(b"fmt ") + 4, 40, 0xFFFE)
        self.check_frames(data, 48000, 2, 37, stdin=True)
        data[pos + 8] = 3  # IEEE float subformat
        self.check_error(data, b"PCM16")

    def test_truncated_data(self):
        self.check_error(wav_bytes()[:-2], b"truncated WAV data")

    def test_trailing_chunk_is_not_audio(self):
        data = wav_bytes() + b"JUNK" + struct.pack("<I", 4) + b"abcd"
        data = data[:4] + struct.pack("<I", len(data) - 8) + data[8:]
        self.check_frames(data, 16000, 1, 37, stdin=True)


if __name__ == "__main__":
    unittest.main()
