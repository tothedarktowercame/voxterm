/* voxrec: microphone capture for Android Emacs (see ../voxmic.el).

   voxrec OUT.wav [MAX-SECONDS]
       Record 16 kHz mono PCM16 until standard input closes (how Emacs stops
       it: `process-send-eof'), SIGINT/SIGTERM/SIGHUP, or MAX-SECONDS
       (default 120), then write OUT.wav.

   voxrec --vad DIR [--sens S] [--in FILE.wav]
       Always-listening mode, the phone's version of the browser page's 🚀
       mode (index.html: calibrate, the frame loop, closeSegment).  Listens
       until standard input closes, and writes each speech segment to
       DIR/seg-N.wav.  Standard output, one line per event, flushed:
         CAL floor=F threshold=T
         SEG DIR/seg-N.wav seconds=S speech=K
         DROP short seconds=S
         END
       speech=K is the number of 64 ms frames above the threshold; Emacs
       decides whether that is enough (the page wants 5, or 3 when text is
       already buffered).  --in reads a WAV instead of the microphone, for
       tests on any machine (build with -DVOXREC_HOST).

   Android silences the microphone while the app is in the background; the
   recorder then sees zeros, which never open a segment.

   Build: see build.sh. */
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifndef VOXREC_HOST
#include <aaudio/AAudio.h>
#endif

#define RATE 16000
#define FRAME 1024              /* 64 ms */
#define PREROLL_FRAMES 6        /* ~384 ms kept before speech is detected */
#define START_FRAMES 2          /* ~128 ms above threshold opens a segment */
#define PAUSE_FRAMES 8          /* ~512 ms below threshold closes it (page: 500 ms) */
#define CAL_FRAMES 16           /* ~1 s of ambient */
#define MAX_SEG_FRAMES 313      /* ~20 s */
#define MIN_SEG_SEC 0.35

static volatile sig_atomic_t stop_requested = 0;
static void on_signal(int sig) { (void)sig; stop_requested = 1; }

/* Has standard input been closed?  Input bytes are read and ignored. */
static int stdin_closed(void) {
  struct pollfd p = { .fd = 0, .events = POLLIN };
  char junk[256];
  if (poll(&p, 1, 0) <= 0) return 0;
  if ((p.revents & (POLLHUP | POLLERR | POLLNVAL)) && !(p.revents & POLLIN)) return 1;
  return read(0, junk, sizeof junk) <= 0;
}

static void put32(FILE *f, uint32_t v) { fwrite(&v, 4, 1, f); }
static void put16(FILE *f, uint16_t v) { fwrite(&v, 2, 1, f); }

static int write_wav(const char *path, const int16_t *s, int32_t n) {
  FILE *f = fopen(path, "wb");
  if (!f) { perror(path); return -1; }
  uint32_t bytes = (uint32_t)n * 2;
  fwrite("RIFF", 1, 4, f); put32(f, 36 + bytes); fwrite("WAVEfmt ", 1, 8, f);
  put32(f, 16); put16(f, 1); put16(f, 1); put32(f, RATE); put32(f, RATE * 2);
  put16(f, 2); put16(f, 16); fwrite("data", 1, 4, f); put32(f, bytes);
  fwrite(s, 2, (size_t)n, f);
  if (fclose(f) != 0) { perror(path); return -1; }
  return 0;
}

/* ---- sample sources: the microphone, or a WAV file for tests ---- */

typedef struct {
  FILE *file;                   /* --in */
#ifndef VOXREC_HOST
  AAudioStream *stream;
#endif
} source;

/* Read up to N samples; return the count, 0 at end, -1 on error. */
static int32_t source_read(source *src, int16_t *buf, int32_t n) {
  if (src->file) {
    size_t got = fread(buf, 2, (size_t)n, src->file);
    return (int32_t)got;
  }
#ifndef VOXREC_HOST
  int32_t got = AAudioStream_read(src->stream, buf, n, 200000000LL);
  if (got < 0) {
    if (stop_requested) return 0;
    fprintf(stderr, "voxrec: read: %s\n", AAudio_convertResultToText(got));
    return -1;
  }
  return got;
#else
  return -1;
#endif
}

static int source_open_file(source *src, const char *path) {
  memset(src, 0, sizeof *src);
  src->file = fopen(path, "rb");
  if (!src->file) { perror(path); return -1; }
  /* Find the data chunk of a 16 kHz mono PCM16 WAV. */
  char id[4]; uint32_t size;
  if (fseek(src->file, 12, SEEK_SET) != 0) return -1;
  while (fread(id, 1, 4, src->file) == 4 && fread(&size, 4, 1, src->file) == 1) {
    if (!memcmp(id, "data", 4)) return 0;
    fseek(src->file, size, SEEK_CUR);
  }
  fprintf(stderr, "voxrec: %s: no data chunk\n", path);
  return -1;
}

static int source_open_mic(source *src) {
  memset(src, 0, sizeof *src);
#ifdef VOXREC_HOST
  fprintf(stderr, "voxrec: host build has no microphone; use --in\n");
  return -1;
#else
  AAudioStreamBuilder *b;
  aaudio_result_t r = AAudio_createStreamBuilder(&b);
  if (r != AAUDIO_OK) {
    fprintf(stderr, "voxrec: createStreamBuilder: %s\n", AAudio_convertResultToText(r));
    return -1;
  }
  AAudioStreamBuilder_setDirection(b, AAUDIO_DIRECTION_INPUT);
  AAudioStreamBuilder_setSampleRate(b, RATE);
  AAudioStreamBuilder_setChannelCount(b, 1);
  AAudioStreamBuilder_setFormat(b, AAUDIO_FORMAT_PCM_I16);
  AAudioStreamBuilder_setInputPreset(b, AAUDIO_INPUT_PRESET_VOICE_RECOGNITION);
  r = AAudioStreamBuilder_openStream(b, &src->stream);
  AAudioStreamBuilder_delete(b);
  if (r != AAUDIO_OK) {
    fprintf(stderr, "voxrec: openStream: %s\n", AAudio_convertResultToText(r));
    return -1;
  }
  if (AAudioStream_getSampleRate(src->stream) != RATE
      || AAudioStream_getChannelCount(src->stream) != 1
      || AAudioStream_getFormat(src->stream) != AAUDIO_FORMAT_PCM_I16) {
    fprintf(stderr, "voxrec: stream opened as %d Hz, %d ch, format %d; need 16000/1/PCM16\n",
            AAudioStream_getSampleRate(src->stream), AAudioStream_getChannelCount(src->stream),
            AAudioStream_getFormat(src->stream));
    return -1;
  }
  r = AAudioStream_requestStart(src->stream);
  if (r != AAUDIO_OK) {
    fprintf(stderr, "voxrec: requestStart: %s\n", AAudio_convertResultToText(r));
    return -1;
  }
  return 0;
#endif
}

static void source_close(source *src) {
  if (src->file) fclose(src->file);
#ifndef VOXREC_HOST
  if (src->stream) {
    AAudioStream_requestStop(src->stream);
    AAudioStream_close(src->stream);
  }
#endif
}

/* ---- one-shot recording ---- */

static int record_once(const char *out, double max_secs) {
  if (max_secs <= 0) max_secs = 120.0;
  const int32_t cap = (int32_t)(max_secs * RATE);
  /* Open the output first, so a bad path fails before the mic is taken. */
  FILE *probe = fopen(out, "wb");
  if (!probe) { perror(out); return 1; }
  fclose(probe);

  source src;
  if (source_open_mic(&src) != 0) return 1;
  fprintf(stderr, "voxrec: recording\n");
  int16_t *buf = malloc((size_t)cap * sizeof(int16_t));
  if (!buf) { fprintf(stderr, "voxrec: out of memory\n"); return 1; }
  int32_t got = 0;
  int status = 0;
  while (got < cap && !stop_requested) {
    int32_t want = cap - got;
    if (want > RATE / 10) want = RATE / 10;          /* 100 ms per read */
    int32_t n = source_read(&src, buf + got, want);
    if (n < 0) { status = 1; break; }
    got += n;
    if (stdin_closed()) stop_requested = 1;
  }
  source_close(&src);

  int peak = 0;
  int32_t zero = 0;
  double sq = 0;
  for (int32_t i = 0; i < got; i++) {
    int v = abs(buf[i]);
    if (v > peak) peak = v;
    if (!buf[i]) zero++;
    sq += (double)buf[i] * buf[i];
  }
  if (write_wav(out, buf, got) != 0) return 1;
  free(buf);
  fprintf(stderr, "voxrec: frames=%d seconds=%.2f peak=%d rms=%.1f zero=%d%s\n",
          got, (double)got / RATE, peak, got ? sqrt(sq / got) : 0.0, zero,
          got >= cap ? " (hit max)" : "");
  return status;
}

/* ---- always listening ---- */

static double frame_rms(const int16_t *f) {
  double sq = 0;
  for (int i = 0; i < FRAME; i++) { double x = f[i] / 32768.0; sq += x * x; }
  return sqrt(sq / FRAME);
}

static int cmp_double(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return x < y ? -1 : x > y;
}

static int listen_vad(const char *dir, double sens, const char *in) {
  source src;
  if ((in ? source_open_file(&src, in) : source_open_mic(&src)) != 0) return 1;

  static int16_t ring[PREROLL_FRAMES][FRAME];
  int ring_n = 0, ring_head = 0;            /* ring_head: next slot to write */
  int16_t *seg = malloc((size_t)MAX_SEG_FRAMES * FRAME * sizeof(int16_t));
  if (!seg) { fprintf(stderr, "voxrec: out of memory\n"); return 1; }
  int seg_frames = 0, speech = 0, above = 0, below = 0, in_speech = 0;
  int frames_since_close = 1 << 30, seg_no = 0;
  double cal[CAL_FRAMES]; int cal_n = 0;
  double threshold = 0;
  int16_t frame[FRAME];
  int status = 0;
  char path[4096];

#define CLOSE_SEGMENT() do {                                                 \
    double secs_ = (double)seg_frames * FRAME / RATE;                        \
    if (secs_ < MIN_SEG_SEC) {                                               \
      printf("DROP short seconds=%.2f\n", secs_);                            \
    } else {                                                                 \
      snprintf(path, sizeof path, "%s/seg-%d.wav", dir, ++seg_no);           \
      if (write_wav(path, seg, seg_frames * FRAME) == 0)                     \
        printf("SEG %s seconds=%.2f speech=%d\n", path, secs_, speech);      \
      else status = 1;                                                       \
    }                                                                        \
    fflush(stdout);                                                          \
    in_speech = 0; above = 0; below = 0; seg_frames = 0; speech = 0;         \
    frames_since_close = 0;                                                  \
  } while (0)

  while (!stop_requested) {
    int32_t got = 0;
    while (got < FRAME) {
      int32_t n = source_read(&src, frame + got, FRAME - got);
      if (n <= 0) { if (n < 0) status = 1; stop_requested = 1; break; }
      got += n;
    }
    if (got < FRAME) break;
    if (!in && stdin_closed()) stop_requested = 1;

    double rms = frame_rms(frame);
    if (cal_n < CAL_FRAMES) {
      cal[cal_n++] = rms;
      if (cal_n == CAL_FRAMES) {
        qsort(cal, CAL_FRAMES, sizeof cal[0], cmp_double);
        double floor_ = cal[CAL_FRAMES / 2];
        if (floor_ <= 0) floor_ = 0.004;
        threshold = floor_ * sens;
        if (threshold < 0.005) threshold = 0.005;
        printf("CAL floor=%.4f threshold=%.4f\n", floor_, threshold);
        fflush(stdout);
      }
      continue;
    }

    memcpy(ring[ring_head], frame, sizeof frame);
    ring_head = (ring_head + 1) % PREROLL_FRAMES;
    if (ring_n < PREROLL_FRAMES) ring_n++;
    frames_since_close++;

    if (!in_speech) {
      above = rms > threshold ? above + 1 : 0;
      if (above >= START_FRAMES) {
        int pre = frames_since_close < PREROLL_FRAMES ? frames_since_close : PREROLL_FRAMES;
        if (pre > ring_n) pre = ring_n;
        seg_frames = 0;
        for (int k = pre; k >= 1; k--) {
          int slot = (ring_head - k + PREROLL_FRAMES) % PREROLL_FRAMES;
          memcpy(seg + (size_t)seg_frames++ * FRAME, ring[slot], sizeof frame);
        }
        in_speech = 1; below = 0; speech = above;
      }
    } else {
      memcpy(seg + (size_t)seg_frames++ * FRAME, frame, sizeof frame);
      if (rms > threshold) { speech++; below = 0; } else below++;
      if (below >= PAUSE_FRAMES || seg_frames >= MAX_SEG_FRAMES) CLOSE_SEGMENT();
    }
  }
  if (in_speech) CLOSE_SEGMENT();     /* turning the mic off sends what was said */
  source_close(&src);
  free(seg);
  printf("END\n");
  fflush(stdout);
  return status;
#undef CLOSE_SEGMENT
}

int main(int argc, char **argv) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = on_signal;
  sigaction(SIGINT, &sa, NULL);
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGHUP, &sa, NULL);
  signal(SIGPIPE, SIG_IGN);

  if (argc >= 3 && !strcmp(argv[1], "--vad")) {
    const char *dir = argv[2], *in = NULL;
    double sens = 3.5;
    for (int i = 3; i + 1 < argc; i += 2) {
      if (!strcmp(argv[i], "--sens")) sens = atof(argv[i + 1]);
      else if (!strcmp(argv[i], "--in")) in = argv[i + 1];
      else { fprintf(stderr, "voxrec: unknown option %s\n", argv[i]); return 2; }
    }
    return listen_vad(dir, sens, in);
  }
  if (argc < 2 || argv[1][0] == '-') {
    fprintf(stderr, "usage: voxrec OUT.wav [MAX-SECONDS]\n"
                    "       voxrec --vad DIR [--sens S] [--in FILE.wav]\n");
    return 2;
  }
  return record_once(argv[1], argc > 2 ? atof(argv[2]) : 120.0);
}
