// The watch's Speex, on a computer: the firmware's own fixed-point copy with the same settings, in the
// same order, as voice_speex.c, including its clamped gain. speex_lab.py builds and calls it.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <pbl/kernel/malloc.h>
#include <speex/speex.h>

#define FRAME 320
#define MAX_FRAME_BYTES 200

extern const SpeexMode speex_wb_mode;

void *pbl_zalloc_check(size_t size) { return calloc(1, size); }
void *pbl_realloc(void *ptr, size_t size) { return realloc(ptr, size); }
void pbl_free(void *ptr) { free(ptr); }

// Codes `frames` frames and decodes them again into `out`. Returns the coded bytes, or -1.
int lab_round_trip(const int16_t *pcm, int frames, int bit_rate, int gain, int16_t *out) {
  void *enc = speex_encoder_init(&speex_wb_mode);
  void *dec = speex_decoder_init(&speex_wb_mode);
  int value = 6;
  speex_encoder_ctl(enc, SPEEX_SET_QUALITY, &value);
  value = 1;
  speex_encoder_ctl(enc, SPEEX_SET_COMPLEXITY, &value);
  value = 16000;
  speex_encoder_ctl(enc, SPEEX_SET_SAMPLING_RATE, &value);
  value = bit_rate;
  speex_encoder_ctl(enc, SPEEX_SET_BITRATE, &value);
  value = 1;
  speex_decoder_ctl(dec, SPEEX_SET_ENH, &value);

  SpeexBits bits;
  speex_bits_init(&bits);
  int total = 0;
  for (int i = 0; i < frames && total >= 0; i++) {
    int16_t frame[FRAME];
    for (int k = 0; k < FRAME; k++) {
      const int32_t boosted = pcm[i * FRAME + k] * gain;
      frame[k] = boosted > INT16_MAX ? INT16_MAX : boosted < INT16_MIN ? INT16_MIN : boosted;
    }
    char coded[MAX_FRAME_BYTES];
    speex_bits_reset(&bits);
    speex_encode_int(enc, frame, &bits);
    const int bytes = speex_bits_write(&bits, coded, sizeof(coded));
    speex_bits_read_from(&bits, coded, bytes);
    total = speex_decode_int(dec, &bits, out + i * FRAME) == 0 ? total + bytes : -1;
  }
  speex_bits_destroy(&bits);
  speex_encoder_destroy(enc);
  speex_decoder_destroy(dec);
  return total;
}

// Decodes one microphone's frames, stored one after another with their lengths, as the app does.
// A length of 0 is a frame that is missing: silence. Returns the frames decoded, or -1.
int lab_decode(const uint8_t *coded, const int32_t *lengths, int frames, int16_t *out) {
  void *dec = speex_decoder_init(&speex_wb_mode);
  int value = 1;
  speex_decoder_ctl(dec, SPEEX_SET_ENH, &value);
  SpeexBits bits;
  speex_bits_init(&bits);
  int decoded = 0;
  for (int i = 0; i < frames && decoded >= 0; i++) {
    if (lengths[i] == 0) {
      memset(out + i * FRAME, 0, FRAME * sizeof(*out));
      continue;
    }
    speex_bits_read_from(&bits, (char *)coded, lengths[i]);
    decoded = speex_decode_int(dec, &bits, out + i * FRAME) == 0 ? decoded + 1 : -1;
    coded += lengths[i];
  }
  speex_bits_destroy(&bits);
  speex_decoder_destroy(dec);
  return decoded;
}
