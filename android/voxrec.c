/* voxrec: record 16 kHz mono PCM16 from the microphone through AAudio and
   write a WAV file.  Built for Android Emacs, which starts it as an
   ordinary subprocess (see ../voxmic.el).

   Usage: voxrec OUT.wav [MAX-SECONDS]

   Recording stops when standard input reaches end of file (how Emacs
   stops it: `process-send-eof'), at SIGINT, SIGTERM or SIGHUP, or after
   MAX-SECONDS (default 120), whichever comes first; the WAV is then written and the
   program exits 0.  Errors are reported on stderr with a nonzero exit.
   Android silences the microphone while the app is in the background, so
   frames recorded then are zeros; the summary line counts them.

   Build: see build.sh. */
#include <aaudio/AAudio.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static volatile sig_atomic_t stop_requested = 0;
static void on_signal(int sig) { (void)sig; stop_requested = 1; }

/* Has standard input been closed?  Input bytes are read and ignored. */
static int stdin_closed(void) {
  struct pollfd p = { .fd = 0, .events = POLLIN };
  char junk[256];
  if (poll(&p, 1, 0) <= 0) return 0;
  if (p.revents & (POLLHUP | POLLERR | POLLNVAL)) {
    if (!(p.revents & POLLIN)) return 1;
  }
  return read(0, junk, sizeof junk) <= 0;
}

static void put32(FILE *f, uint32_t v) { fwrite(&v, 4, 1, f); }
static void put16(FILE *f, uint16_t v) { fwrite(&v, 2, 1, f); }

static int fail(const char *what, aaudio_result_t r) {
  fprintf(stderr, "voxrec: %s: %s\n", what, AAudio_convertResultToText(r));
  return 1;
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: voxrec OUT.wav [MAX-SECONDS]\n");
    return 2;
  }
  const char *out = argv[1];
  double max_secs = argc > 2 ? atof(argv[2]) : 120.0;
  if (max_secs <= 0) max_secs = 120.0;
  const int rate = 16000;
  const int32_t cap = (int32_t)(max_secs * rate);

  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = on_signal;
  sigaction(SIGINT, &sa, NULL);
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGHUP, &sa, NULL);

  /* Open the output first, so a bad path fails before the mic is taken. */
  FILE *f = fopen(out, "wb");
  if (!f) { perror(out); return 1; }

  AAudioStreamBuilder *b;
  aaudio_result_t r = AAudio_createStreamBuilder(&b);
  if (r != AAUDIO_OK) return fail("createStreamBuilder", r);
  AAudioStreamBuilder_setDirection(b, AAUDIO_DIRECTION_INPUT);
  AAudioStreamBuilder_setSampleRate(b, rate);
  AAudioStreamBuilder_setChannelCount(b, 1);
  AAudioStreamBuilder_setFormat(b, AAUDIO_FORMAT_PCM_I16);
  AAudioStreamBuilder_setInputPreset(b, AAUDIO_INPUT_PRESET_VOICE_RECOGNITION);

  AAudioStream *s;
  r = AAudioStreamBuilder_openStream(b, &s);
  AAudioStreamBuilder_delete(b);
  if (r != AAUDIO_OK) return fail("openStream", r);
  if (AAudioStream_getSampleRate(s) != rate || AAudioStream_getChannelCount(s) != 1
      || AAudioStream_getFormat(s) != AAUDIO_FORMAT_PCM_I16) {
    fprintf(stderr, "voxrec: stream opened as %d Hz, %d ch, format %d; need 16000/1/PCM16\n",
            AAudioStream_getSampleRate(s), AAudioStream_getChannelCount(s),
            AAudioStream_getFormat(s));
    AAudioStream_close(s);
    return 1;
  }
  r = AAudioStream_requestStart(s);
  if (r != AAUDIO_OK) return fail("requestStart", r);
  fprintf(stderr, "voxrec: recording\n");

  int16_t *buf = malloc((size_t)cap * sizeof(int16_t));
  if (!buf) { fprintf(stderr, "voxrec: out of memory\n"); return 1; }
  int32_t got = 0;
  int status = 0;
  while (got < cap && !stop_requested) {
    int32_t want = cap - got;
    if (want > rate / 10) want = rate / 10;          /* 100 ms per read */
    int32_t n = AAudioStream_read(s, buf + got, want, 200000000LL);
    if (n < 0) {
      if (stop_requested) break;                     /* interrupted read */
      fprintf(stderr, "voxrec: read: %s after %d frames\n",
              AAudio_convertResultToText(n), got);
      status = 1;
      break;
    }
    got += n;
    if (stdin_closed()) stop_requested = 1;
  }
  AAudioStream_requestStop(s);
  AAudioStream_close(s);

  int peak = 0;
  int32_t zero = 0;
  double sq = 0;
  for (int32_t i = 0; i < got; i++) {
    int v = abs(buf[i]);
    if (v > peak) peak = v;
    if (!buf[i]) zero++;
    sq += (double)buf[i] * buf[i];
  }

  uint32_t bytes = (uint32_t)got * 2;
  fwrite("RIFF", 1, 4, f); put32(f, 36 + bytes); fwrite("WAVEfmt ", 1, 8, f);
  put32(f, 16); put16(f, 1); put16(f, 1); put32(f, rate); put32(f, rate * 2);
  put16(f, 2); put16(f, 16); fwrite("data", 1, 4, f); put32(f, bytes);
  fwrite(buf, 2, (size_t)got, f);
  if (fclose(f) != 0) { perror(out); return 1; }
  free(buf);

  fprintf(stderr, "voxrec: frames=%d seconds=%.2f peak=%d rms=%.1f zero=%d%s\n",
          got, (double)got / rate, peak, got ? sqrt(sq / got) : 0.0, zero,
          got >= cap ? " (hit max)" : "");
  return status;
}
