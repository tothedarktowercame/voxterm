/* voxplay FILE.wav | voxplay - : play mono or stereo PCM16 through AAudio.
   In file mode Emacs sends EOF on stdin to cancel, as for voxrec.
   The VOXPLAY_HOST build reads the same input and reports its frame count. */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#ifndef VOXPLAY_HOST
#include <aaudio/AAudio.h>
#endif

typedef struct {
  int fd;
  int32_t rate, channels;
  uint32_t bytes;
#ifndef VOXPLAY_HOST
  AAudioStream *stream;
#endif
} wav;

static volatile sig_atomic_t stop_requested;
static void on_signal(int sig) { (void)sig; stop_requested = 1; }

static int fail(const char *message) {
  if (!stop_requested) fprintf(stderr, "voxplay: %s\n", message);
  return -1;
}

static int stopping(const wav *w) {
#ifndef VOXPLAY_HOST
  if (!stop_requested && w->fd != STDIN_FILENO) {
    struct pollfd p = { .fd = STDIN_FILENO, .events = POLLIN };
    char junk[256];
    if (poll(&p, 1, 0) > 0) {
      if (p.revents & (POLLHUP | POLLERR | POLLNVAL)) stop_requested = 1;
      else if ((p.revents & POLLIN) && read(p.fd, junk, sizeof junk) == 0)
        stop_requested = 1;
    }
  }
#else
  (void)w;
#endif
  return stop_requested;
}

/* A pipe can split a header or even a single sample across writes. */
static ssize_t input(wav *w, void *buf, size_t size) {
  while (!stopping(w)) {
    if (w->fd == STDIN_FILENO) {
      struct pollfd p = { .fd = w->fd, .events = POLLIN };
      int ready = poll(&p, 1, 20);
      if (ready == 0 || (ready < 0 && errno == EINTR)) continue;
      if (ready < 0) return fail(strerror(errno));
    }
    ssize_t n = read(w->fd, buf, size);
    if (n >= 0) return n;
    if (errno != EINTR) return fail(strerror(errno));
  }
  return -1;
}

static int read_exact(wav *w, unsigned char *buf, size_t size) {
  while (size) {
    ssize_t n = input(w, buf, size);
    if (n < 0) return -1;
    if (!n) return fail("not a complete WAV: truncated header or chunk");
    buf += n;
    size -= (size_t)n;
  }
  return 0;
}

static uint16_t le16(const unsigned char *p) {
  return (uint16_t)(p[0] | p[1] << 8);
}

static uint32_t le32(const unsigned char *p) {
  return le16(p) | (uint32_t)le16(p + 2) << 16;
}

/* WAVE_FORMAT_EXTENSIBLE can also carry PCM16. Check the valid bits and
   the complete PCM subformat GUID, not just its first two bytes. */
static int read_format(wav *w, uint32_t *size) {
  static const unsigned char pcm[16] = {
    1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71
  };
  unsigned char fmt[40];
  if (*size < 16) return fail("short WAV fmt chunk");
  if (read_exact(w, fmt, 16) < 0) return -1;
  *size -= 16;
  if (le16(fmt + 14) != 16) return fail("expected PCM16 WAV");
  if (le16(fmt) == 0xfffe) {
    if (*size < 24) return fail("short extensible WAV fmt chunk");
    if (read_exact(w, fmt + 16, 24) < 0) return -1;
    if (le16(fmt + 16) < 22 || le16(fmt + 18) != 16 || memcmp(fmt + 24, pcm, 16))
      return fail("expected PCM16 WAV");
    *size -= 24;
  } else if (le16(fmt) != 1) {
    return fail("expected PCM16 WAV");
  }
  w->channels = le16(fmt + 2);
  if (w->channels != 1 && w->channels != 2)
    return fail("expected mono or stereo WAV");
  uint32_t rate = le32(fmt + 4);
  if (!rate || rate > INT32_MAX) return fail("invalid WAV sample rate");
  w->rate = (int32_t)rate;
  if (le16(fmt + 12) != 2 * w->channels)
    return fail("invalid PCM16 frame size");
  return 0;
}

static int read_header(wav *w) {
  unsigned char buf[4096];
  if (read_exact(w, buf, 12) < 0) return -1;
  if (memcmp(buf, "RIFF", 4) || memcmp(buf + 8, "WAVE", 4))
    return fail("not a RIFF WAV file");

  /* A streaming writer may not know the RIFF length. Use chunk lengths,
     including the pad byte after each odd-sized chunk, without seeking. */
  for (;;) {
    if (read_exact(w, buf, 8) < 0) return -1;
    uint32_t size = le32(buf + 4);
    if (!memcmp(buf, "data", 4)) {
      if (!w->rate) return fail("WAV data before fmt chunk");
      w->bytes = size;
      return 0;
    }
    if (!memcmp(buf, "fmt ", 4) && read_format(w, &size) < 0) return -1;
    uint64_t skip = (uint64_t)size + (size & 1);
    while (skip) {
      size_t n = skip < sizeof buf ? (size_t)skip : sizeof buf;
      if (read_exact(w, buf, n) < 0) return -1;
      skip -= n;
    }
  }
}

#ifndef VOXPLAY_HOST
#define WAIT_NS 20000000LL
#define MAX_IDLE_WAITS 250  /* five seconds without output progress */

static int open_output(wav *w) {
  AAudioStreamBuilder *builder;
  aaudio_result_t r = AAudio_createStreamBuilder(&builder);
  if (r != AAUDIO_OK) return fail(AAudio_convertResultToText(r));
  AAudioStreamBuilder_setDirection(builder, AAUDIO_DIRECTION_OUTPUT);
  AAudioStreamBuilder_setSampleRate(builder, w->rate);
  AAudioStreamBuilder_setChannelCount(builder, w->channels);
  AAudioStreamBuilder_setFormat(builder, AAUDIO_FORMAT_PCM_I16);
  AAudioStreamBuilder_setUsage(builder, AAUDIO_USAGE_ASSISTANT);
  AAudioStreamBuilder_setContentType(builder, AAUDIO_CONTENT_TYPE_SPEECH);
  AAudioStream *stream;
  r = AAudioStreamBuilder_openStream(builder, &stream);
  AAudioStreamBuilder_delete(builder);
  if (r != AAUDIO_OK) return fail(AAudio_convertResultToText(r));
  w->stream = stream;
  if (AAudioStream_getSampleRate(w->stream) != w->rate ||
      AAudioStream_getChannelCount(w->stream) != w->channels ||
      AAudioStream_getFormat(w->stream) != AAUDIO_FORMAT_PCM_I16)
    return fail("AAudio did not open the requested PCM16 format");
  r = AAudioStream_requestStart(w->stream);
  return r == AAUDIO_OK ? 0 : fail(AAudio_convertResultToText(r));
}

static int write_frames(wav *w, const int16_t *samples, int32_t frames) {
  int idle = 0;
  while (frames && !stopping(w)) {
    aaudio_result_t n = AAudioStream_write(w->stream, samples, frames, WAIT_NS);
    if (n < 0) return fail(AAudio_convertResultToText(n));
    idle = n ? 0 : idle + 1;
    if (idle >= MAX_IDLE_WAITS) return fail("AAudio write stalled");
    samples += n * w->channels;
    frames -= n;
  }
  return 0;
}

/* A normal stop drains the queue. Keep checking for cancellation while
   the endpoint consumes the last frames, before requesting that stop. */
static int drain(wav *w) {
  AAudioStream *s = w->stream;
  int64_t end = AAudioStream_getFramesWritten(s);
  int64_t previous = -1;
  int idle = 0;
  while (!stopping(w)) {
    int64_t position = AAudioStream_getFramesRead(s);
    if (position >= end) break;
    idle = position == previous ? idle + 1 : 0;
    if (idle >= MAX_IDLE_WAITS) return fail("AAudio playback stalled");
    previous = position;
    aaudio_stream_state_t state = AAudioStream_getState(s);
    if (state == AAUDIO_STREAM_STATE_DISCONNECTED)
      return fail("AAudio output disconnected");
    aaudio_result_t r = AAudioStream_waitForStateChange(s, state, &state, WAIT_NS);
    if (r != AAUDIO_OK && r != AAUDIO_ERROR_TIMEOUT)
      return fail(AAudio_convertResultToText(r));
  }
  if (stopping(w)) return 0;
  aaudio_result_t r = AAudioStream_requestStop(s);
  if (r != AAUDIO_OK) return fail(AAudio_convertResultToText(r));
  aaudio_stream_state_t state = AAudioStream_getState(s);
  idle = 0;
  while (!stopping(w) && state != AAUDIO_STREAM_STATE_STOPPED) {
    if (++idle >= MAX_IDLE_WAITS) return fail("AAudio stop timed out");
    if (state == AAUDIO_STREAM_STATE_DISCONNECTED)
      return fail("AAudio output disconnected");
    r = AAudioStream_waitForStateChange(s, state, &state, WAIT_NS);
    if (r != AAUDIO_OK && r != AAUDIO_ERROR_TIMEOUT)
      return fail(AAudio_convertResultToText(r));
  }
  return 0;
}

static void cancel_output(AAudioStream *s) {
  if (AAudioStream_requestPause(s) != AAUDIO_OK) return;
  aaudio_stream_state_t state = AAudioStream_getState(s);
  if (state == AAUDIO_STREAM_STATE_PAUSING)
    AAudioStream_waitForStateChange(s, state, &state, WAIT_NS);
  if (state == AAUDIO_STREAM_STATE_PAUSED) AAudioStream_requestFlush(s);
}
#endif

static int play(wav *w) {
  int16_t samples[2048];
  unsigned char *buf = (unsigned char *)samples;
  size_t frame_size = 2 * w->channels, held = 0;
  uint32_t left = w->bytes;
  int streamed = left == 0 || left == UINT32_MAX;
  uint64_t frames = 0;
  if (!streamed && left % frame_size) return fail("incomplete PCM16 frame");

  while (!stopping(w) && (streamed || left)) {
    size_t want = sizeof samples - held;
    if (!streamed && left < want) want = left;
    ssize_t n = input(w, buf + held, want);
    if (n < 0) return -1;
    if (!n) {
      /* On a pipe the writer may not know the length: espeak-ng --stdout
         declares 0x7ffff000 bytes and sends what it has.  End of input is
         then the end of the audio.  A file that stops short is an error. */
      if (!streamed && w->fd != STDIN_FILENO) return fail("truncated WAV data");
      break;
    }
    if (!streamed) left -= (uint32_t)n;
    size_t total = held + (size_t)n;
    int32_t count = (int32_t)(total / frame_size);
    if (!count) { held = total; continue; }
#ifndef VOXPLAY_HOST
    if (!w->stream && open_output(w) < 0) return -1;
    if (write_frames(w, samples, count) < 0) return -1;
#endif
    frames += count;
    held = total % frame_size;
    if (held) memmove(buf, buf + total - held, held);
  }
  if (stopping(w)) return 0;
  if (held) return fail("incomplete PCM16 frame");
#ifdef VOXPLAY_HOST
  printf("rate=%d channels=%d frames=%" PRIu64 "\n", w->rate, w->channels, frames);
#else
  if (frames) return drain(w);
#endif
  return 0;
}

int main(int argc, char **argv) {
  if (argc != 2) {
    fprintf(stderr, "voxplay: usage: voxplay FILE.wav | voxplay -\n");
    return 2;
  }
  struct sigaction sa = { .sa_handler = on_signal };
  sigemptyset(&sa.sa_mask);
  sigaction(SIGINT, &sa, NULL);
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGHUP, &sa, NULL);

  wav w = { .fd = STDIN_FILENO };
  if (strcmp(argv[1], "-")) {
    w.fd = open(argv[1], O_RDONLY);
    if (w.fd < 0) {
      if (stop_requested) return 0;
      fprintf(stderr, "voxplay: %s: %s\n", argv[1], strerror(errno));
      return 1;
    }
#ifndef VOXPLAY_HOST
    /* open() reused descriptor zero because stdin was already closed. */
    if (w.fd == STDIN_FILENO) { close(w.fd); return 0; }
#endif
  }
  int status = read_header(&w);
  if (!status) status = play(&w);
#ifndef VOXPLAY_HOST
  if (w.stream) {
    if (stop_requested || status) cancel_output(w.stream);
    aaudio_result_t r = AAudioStream_close(w.stream);
    if (!status && r != AAUDIO_OK) status = fail(AAudio_convertResultToText(r));
  }
#endif
  if (w.fd != STDIN_FILENO) close(w.fd);
  return stop_requested ? 0 : status != 0;
}
