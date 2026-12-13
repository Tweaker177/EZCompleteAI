// BRSafariAudio.m
// EZCompleteUI — Safari slot
//
// Music and effects are synthesized in code (no audio files). The animal calls
// are NOT synthesized: they are optional sound files you drop in
// Resources/sounds/ (sf-monkey, sf-elephant, sf-giraffe, sf-leopard, sf-boar).

#import "BRSafariAudio.h"
#import "BRSlotChatBar.h"
#import <AVFoundation/AVFoundation.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

static const double kSR = 44100.0;
static const int kVoiceCount = 8;

#pragma mark - Synthesis primitives (plain C, run on a background queue)

typedef struct { uint64_t s; } BRNoise;
static inline float NoiseNext(BRNoise *n) {
    n->s ^= n->s << 13; n->s ^= n->s >> 7; n->s ^= n->s << 17;
    return (float)((n->s >> 40) & 0xFFFFFF) / 8388607.5f - 1.0f;
}
static inline double MidiHz(double midi) { return 440.0 * pow(2.0, (midi - 69.0) / 12.0); }

typedef struct { float *data; NSInteger frames; BRNoise noise; } BRTrack;

static BRTrack TrackMake(double seconds) {
    BRTrack t; t.frames = (NSInteger)(seconds * kSR);
    t.data = (float *)calloc((size_t)t.frames, sizeof(float));
    t.noise.s = 0x2545F4914F6CDD1DULL;
    return t;
}

/// Plucked string by additive synthesis: exact pitch, brighter attack, upper
/// partials dying faster. `tau` is the fundamental's decay time in seconds.
static void AddPluck(BRTrack *t, double start, double freq, double amp, double tau, int harmonics, double dur) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    for (int h = 1; h <= harmonics; h++) {
        double f = freq * h * (1.0 + 0.0003 * h * h);
        if (f > 12000) break;
        double a = amp / pow(h, 1.15);
        double rate = (1.0 / tau) * (1.0 + 0.9 * (h - 1));
        double w = 2.0 * M_PI * f / kSR;
        double ph = 0.3 * h;
        double decay = exp(-rate / kSR), level = 1.0;
        for (NSInteger i = 0; i < n; i++) {
            double env = level * (i < 90 ? (double)i / 90.0 : 1.0);
            t->data[s0 + i] += (float)(sin(ph + w * i) * a * env);
            level *= decay;
        }
    }
    for (NSInteger i = 0; i < 160 && s0 + i < t->frames; i++)                  // finger click
        t->data[s0 + i] += NoiseNext(&t->noise) * (float)(amp * 0.18 * exp(-(double)i / 40.0));
}

/// Struck bell: inharmonic partials with a slow shimmer.
static void AddBell(BRTrack *t, double start, double freq, double amp, double decay) {
    static const double ratio[5] = { 1.0, 2.756, 5.404, 8.933, 13.34 };
    static const double gain[5]  = { 1.0, 0.55, 0.32, 0.20, 0.10 };
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(decay * 1.6 * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    for (int p = 0; p < 5; p++) {
        double f = freq * ratio[p];
        if (f > 14000) break;
        double w = 2.0 * M_PI * f / kSR;
        double w2 = 2.0 * M_PI * (f + 0.7 + p * 0.4) / kSR;
        double d = decay / (1.0 + p * 0.85);
        double step = exp(-1.0 / (kSR * d)), level = 1.0;
        for (NSInteger i = 0; i < n; i++) {
            double env = level * (i < 40 ? (double)i / 40.0 : 1.0);
            t->data[s0 + i] += (float)((sin(w * i) * 0.65 + sin(w2 * i) * 0.35) * amp * gain[p] * env);
            level *= step;
        }
    }
    for (NSInteger i = 0; i < 300 && s0 + i < t->frames; i++) {               // sparkle on the strike
        double e = exp(-(double)i / 70.0);
        t->data[s0 + i] += NoiseNext(&t->noise) * (float)(amp * 0.22 * e);
    }
}

static void AddGong(BRTrack *t, double start, double freq, double amp, double decay) {
    static const double ratio[6] = { 1.0, 1.47, 2.09, 2.56, 3.34, 4.04 };
    static const double gain[6]  = { 1.0, 0.7, 0.55, 0.5, 0.35, 0.3 };
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(decay * 1.4 * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    for (int p = 0; p < 6; p++) {
        double w = 2.0 * M_PI * freq * ratio[p] / kSR;
        double d = decay / (1.0 + p * 0.35);
        double step = exp(-1.0 / (kSR * d)), level = 1.0;
        for (NSInteger i = 0; i < n; i++) {
            double time = (double)i / kSR;
            double env = level * (i < 600 ? (double)i / 600.0 : 1.0);
            double wobble = 1.0 + 0.0018 * sin(2.0 * M_PI * 2.3 * time + p);
            t->data[s0 + i] += (float)(sin(w * i * wobble) * amp * gain[p] * env * 0.5);
            level *= step;
        }
    }
    double lp = 0;                                                             // crash wash
    for (NSInteger i = 0; i < n / 2 && s0 + i < t->frames; i++) {
        float x = NoiseNext(&t->noise);
        lp += 0.35 * (x - lp);
        t->data[s0 + i] += (float)((x - lp) * amp * 0.28 * exp(-(double)i / (kSR * decay * 0.28)));
    }
}

static void AddTom(BRTrack *t, double start, double freq, double amp, double dur) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        double f = freq * (1.0 + 0.9 * exp(-time / 0.035));
        phase += 2.0 * M_PI * f / kSR;
        double env = exp(-time / (dur * 0.33)) * (i < 30 ? (double)i / 30.0 : 1.0);
        t->data[s0 + i] += (float)(sin(phase) * amp * env);
    }
    for (NSInteger i = 0; i < 140 && s0 + i < t->frames; i++)
        t->data[s0 + i] += NoiseNext(&t->noise) * (float)(amp * 0.3 * exp(-(double)i / 30.0));
}

static void AddWood(BRTrack *t, double start, double freq, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(0.09 * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double w1 = 2.0 * M_PI * freq / kSR, w2 = 2.0 * M_PI * freq * 1.52 / kSR;
    for (NSInteger i = 0; i < n; i++) {
        double env = exp(-(double)i / (kSR * 0.018)) * (i < 20 ? (double)i / 20.0 : 1.0);
        t->data[s0 + i] += (float)((sin(w1 * i) * 0.8 + sin(w2 * i) * 0.3) * amp * env);
        if (i < 110) t->data[s0 + i] += NoiseNext(&t->noise) * (float)(amp * 0.25 * exp(-(double)i / 25.0));
    }
}

/// High-passed noise burst — snare/hi-hat/whoosh building block.
static void AddNoise(BRTrack *t, double start, double dur, double amp, double tau, double hpAlpha) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        float x = NoiseNext(&t->noise);
        lp += hpAlpha * (x - lp);
        double env = exp(-(double)i / (kSR * tau)) * (i < 20 ? (double)i / 20.0 : 1.0);
        t->data[s0 + i] += (float)((x - lp) * amp * env);
    }
}

/// Rising filtered-noise whoosh for the spin start.
static void AddWhoosh(BRTrack *t, double start, double dur, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double p = (double)i / n;
        double a = 0.02 + 0.5 * p * p;                                         // cutoff opens
        lp += a * (NoiseNext(&t->noise) - lp);
        double env = sin(M_PI * MIN(1.0, p * 1.15)) * (1.0 - 0.3 * p);
        t->data[s0 + i] += (float)(lp * amp * env * 3.0);
    }
}

/// Bamboo-flute-like breathy tone with vibrato that blooms after the attack.
static void AddFlute(BRTrack *t, double start, double freq, double amp, double dur) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double phase = 0, breath = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        double vib = 1.0 + 0.0045 * sin(2.0 * M_PI * 5.2 * time) * MIN(1.0, time / 0.25);
        phase += 2.0 * M_PI * freq * vib / kSR;
        double att = MIN(1.0, time / 0.06), rel = MIN(1.0, (dur - time) / 0.14);
        double env = att * MAX(0.0, rel);
        breath += 0.12 * (NoiseNext(&t->noise) - breath);
        double tone = sin(phase) + 0.32 * sin(2 * phase) + 0.09 * sin(3 * phase);
        t->data[s0 + i] += (float)((tone * 0.6 + breath * 0.5) * amp * env);
    }
}

/// Feedback comb for a little room around the music.
static void AddEcho(BRTrack *t, double delaySec, float feedback) {
    NSInteger d = (NSInteger)(delaySec * kSR);
    for (NSInteger i = d; i < t->frames; i++) t->data[i] += feedback * t->data[i - d];
}

static void FoldTail(BRTrack *t, NSInteger loopFrames) {
    for (NSInteger i = 0; i + loopFrames < t->frames && i < loopFrames; i++) t->data[i] += t->data[loopFrames + i];
}

static void Normalize(BRTrack *t, float peak) {
    float m = 0;
    for (NSInteger i = 0; i < t->frames; i++) m = MAX(m, fabsf(t->data[i]));
    if (m < 1e-6f) return;
    float g = peak / m;
    for (NSInteger i = 0; i < t->frames; i++) t->data[i] *= g;
}

static AVAudioPCMBuffer *BufferFromTrack(BRTrack *t, AVAudioFormat *fmt, NSInteger frames) {
    if (frames > t->frames) frames = t->frames;
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:(AVAudioFrameCount)frames];
    buffer.frameLength = (AVAudioFrameCount)frames;
    memcpy(buffer.floatChannelData[0], t->data, (size_t)frames * sizeof(float));
    free(t->data); t->data = NULL;
    return buffer;
}

#pragma mark - Composition

/// Sawtooth-ish engine tone: the first `h` harmonics with 1/k weights.
static inline double SawLike(double phase, int h) {
    double s = 0;
    for (int k = 1; k <= h; k++) s += sin(phase * k) / k;
    return s;
}

#pragma mark - Synthwave theme

// Night-drive electro/synthwave: four-on-the-floor kick, claps, off-beat open
// hats, a pulsing octave-bounce saw bass, a pumping supersaw pad, a 16th-note
// arpeggio and a singing synth lead, in F minor (Fm | Db | Bbm | C). No
// guitars, nothing plucked-and-bell-like, so it sounds nothing like the other slots.

static inline double Clip(double x) { return tanh(x); }

static void AddHat(BRTrack *t, double start, double amp, double dur) {
    NSInteger s0 = (NSInteger)(start * kSR), n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double x = NoiseNext(&t->noise);
        lp += 0.7 * (x - lp);
        t->data[s0 + i] += (float)((x - lp) * amp * exp(-(double)i / (kSR * dur * 0.3)));
    }
}

/// Supersaw pad (a chord of detuned saws) that ducks on every kick.
static void AddPad(BRTrack *t, double start, double dur, const int *midi, int count, double beatSec, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR), n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    static const double det[3] = { 0.994, 1.0, 1.007 };
    double ph[8][3];
    memset(ph, 0, sizeof ph);
    double lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR, x = 0;
        for (int c = 0; c < count && c < 8; c++) {
            double f = MidiHz(midi[c]);
            for (int d = 0; d < 3; d++) {
                ph[c][d] += 2.0 * M_PI * f * det[d] / kSR;
                x += fmod(ph[c][d] / (2 * M_PI), 1.0) * 2.0 - 1.0;
            }
        }
        x /= (double)(count * 3);
        lp += 0.12 * (x - lp);
        double inBeat = fmod(start + time, beatSec);
        double pump = 1.0 - 0.75 * exp(-inBeat / 0.11);
        double env = MIN(1.0, time / 0.12) * (i > n - 2000 ? (double)(n - i) / 2000.0 : 1.0);
        t->data[s0 + i] += (float)(lp * amp * env * pump);
    }
}

static AVAudioPCMBuffer *RenderTheme(AVAudioFormat *fmt, BOOL turbo) {
    // African-flavoured groove in A minor pentatonic: log-drum toms, shakers,
    // a marimba ostinato, a plucked bass and a bamboo-flute melody.
    double bpm = turbo ? 118.0 : 104.0;
    double beat = 60.0 / bpm;
    double step = beat / 4.0;
    const int bars = 8, stepsPerBar = 16;
    NSInteger loopFrames = (NSInteger)(bars * stepsPerBar * step * kSR);
    BRTrack t = TrackMake(bars * stepsPerBar * step + 2.0);
    // Am | F | C | G, played twice.
    static const int bassRoot[4] = { 45, 41, 48, 43 };
    static const int padChord[4][3] = { {57, 60, 64}, {53, 57, 60}, {55, 60, 64}, {55, 59, 62} };
    static const int mar[4][4] = { {69, 72, 76, 81}, {65, 69, 72, 77}, {72, 76, 79, 84}, {67, 71, 74, 79} };
    static const int marPat[16] = { 0, -1, 1, 2, -1, 1, 3, -1, 0, 2, -1, 1, 2, -1, 3, 1 };
    static const int hook[4][6][3] = {
        { {0,76,4}, {4,79,2}, {6,76,2}, {8,72,4}, {12,74,4}, {0,0,0} },
        { {0,72,3}, {3,76,3}, {6,77,2}, {8,76,4}, {12,72,4}, {0,0,0} },
        { {0,79,4}, {4,76,2}, {6,79,2}, {8,84,4}, {12,81,4}, {0,0,0} },
        { {0,79,3}, {3,74,3}, {6,71,2}, {8,74,4}, {12,79,4}, {0,0,0} } };
    for (int bar = 0; bar < bars; bar++) {
        double b0 = bar * stepsPerBar * step;
        int ch = bar % 4;
        // Low log drum on 1 and the "and" of 3, high drum answers, wood clave, shakers.
        AddTom(&t, b0, 98, 0.8, 0.22);
        AddTom(&t, b0 + 10 * step, 98, 0.6, 0.2);
        AddTom(&t, b0 + 6 * step, 150, 0.4, 0.14);
        AddTom(&t, b0 + 14 * step, 170, 0.35, 0.12);
        static const int clave[5] = { 0, 3, 6, 10, 12 };
        for (int k = 0; k < 5; k++) AddWood(&t, b0 + clave[k] * step, 900, 0.22);
        for (int k = 0; k < 16; k++) AddHat(&t, b0 + k * step, (k % 2) ? 0.05 : 0.09, 0.05);
        if (bar == 7) for (int k = 0; k < 4; k++) AddTom(&t, b0 + (12 + k) * step, 130 + k * 14, 0.4 + 0.08 * k, 0.1);   // fill
        // Plucked bass: root, octave, root.
        double rf = MidiHz(bassRoot[ch]);
        AddPluck(&t, b0, rf, 0.55, 0.35, 4, 0.6);
        AddPluck(&t, b0 + 6 * step, rf * 2.0, 0.35, 0.25, 3, 0.4);
        AddPluck(&t, b0 + 8 * step, rf, 0.5, 0.35, 4, 0.6);
        AddPluck(&t, b0 + 14 * step, rf * 1.5, 0.3, 0.25, 3, 0.4);
        // Soft pad.
        AddPad(&t, b0, stepsPerBar * step, padChord[ch], 3, beat, 0.07);
        // Marimba ostinato.
        for (int k = 0; k < 16; k++) {
            if (marPat[k] < 0) continue;
            AddPluck(&t, b0 + k * step, MidiHz(mar[ch][marPat[k]]), bar >= 4 ? 0.16 : 0.24, 0.18, 3, 0.35);
        }
        // Second half: bamboo flute melody.
        if (bar >= 4) {
            for (int k = 0; k < 6; k++) {
                if (hook[ch][k][1] == 0) continue;
                AddFlute(&t, b0 + hook[ch][k][0] * step, MidiHz(hook[ch][k][1]), 0.22, hook[ch][k][2] * step * 0.95);
            }
        }
    }
    AddEcho(&t, step * 3.0, 0.18f);
    FoldTail(&t, loopFrames);
    Normalize(&t, 0.88f);
    return BufferFromTrack(&t, fmt, loopFrames);
}

#pragma mark - Effects

/// Spin start: a rising rush of wind and a rolling drum.
static AVAudioPCMBuffer *RenderSpinStart(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.0);
    AddWhoosh(&t, 0, 0.8, 0.7);
    for (int i = 0; i < 6; i++) AddTom(&t, i * 0.1, 110 + i * 12, 0.35 + 0.06 * i, 0.1);
    AddTom(&t, 0, 80, 0.5, 0.18);
    Normalize(&t, 0.8f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// A wooden log-drum thump for a reel stopping.
static AVAudioPCMBuffer *RenderReelStop(AVAudioFormat *fmt, int index) {
    BRTrack t = TrackMake(0.25);
    AddTom(&t, 0, 120 + index * 9, 0.9, 0.13);
    AddNoise(&t, 0, 0.04, 0.3, 0.012, 0.3);
    AddWood(&t, 0, 620 + index * 50, 0.5);
    Normalize(&t, 0.75f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// A camera landing on the reels: shutter click plus a rising marimba note.
static AVAudioPCMBuffer *RenderShutter(AVAudioFormat *fmt, double freq) {
    BRTrack t = TrackMake(1.8);
    AddNoise(&t, 0.0, 0.03, 0.9, 0.006, 0.55);
    AddWood(&t, 0.0, 1800, 0.5);
    AddNoise(&t, 0.07, 0.04, 0.7, 0.008, 0.5);
    AddWood(&t, 0.07, 1300, 0.4);
    AddPluck(&t, 0.1, freq, 0.55, 0.5, 6, 1.0);
    AddBell(&t, 0.1, freq * 2.0, 0.16, 0.6);
    AddEcho(&t, 0.13, 0.2f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}


/// Wild reels dropping in: a falling whoosh, a heavy thud and a bird flutter.
static AVAudioPCMBuffer *RenderWildDrop(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.8);
    NSInteger n = (NSInteger)(0.4 * kSR);
    double lp = 0, phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        double alpha = 0.5 - 0.44 * u;                                         // filter closes as it falls
        lp += alpha * ((double)NoiseNext(&t.noise) - lp);
        phase += 2 * M_PI * (1400.0 - 1100.0 * u) / kSR;
        t.data[i] += (float)((lp * 1.4 + sin(phase) * 0.12) * sin(M_PI * pow(u, 0.6)));
    }
    AddTom(&t, 0.4, 55, 1.0, 0.35);
    AddNoise(&t, 0.4, 0.25, 0.5, 0.08, 0.15);
    NSInteger s0 = (NSInteger)(0.45 * kSR), m = (NSInteger)(1.2 * kSR);          // flutter
    double lp2 = 0;
    for (NSInteger i = 0; i < m && s0 + i < t.frames; i++) {
        double u = (double)i / m;
        lp2 += 0.25 * ((double)NoiseNext(&t.noise) - lp2);
        double flap = pow(MAX(0.0, sin(2 * M_PI * (11.0 - 4.0 * u) * (double)i / kSR)), 2.0);
        t.data[s0 + i] += (float)(lp2 * 0.9 * flap * (1.0 - u));
    }
    AddBell(&t, 0.42, MidiHz(81), 0.2, 0.8);
    AddEcho(&t, 0.16, 0.2f);
    Normalize(&t, 0.92f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// A sun block locking in: a brief fanfare.
static AVAudioPCMBuffer *RenderSunFanfare(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(2.6);
    static const int run[] = { 69, 72, 76, 81, 84, 88 };
    for (int i = 0; i < 6; i++) AddPluck(&t, i * 0.07, MidiHz(run[i]), 0.4, 0.45, 9, 0.9);
    for (int n = 0; n < 3; n++) {
        static const int chord[3] = { 76, 81, 84 };
        AddPluck(&t, 0.5, MidiHz(chord[n]), 0.4, 0.7, 9, 1.4);
        AddBell(&t, 0.5, MidiHz(chord[n] + 12), 0.2, 0.9);
    }
    AddGong(&t, 0.5, 220, 0.6, 1.6);
    AddTom(&t, 0.5, 65, 0.9, 0.35);
    AddEcho(&t, 0.17, 0.24f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// All five reels suns: gong, drum roll, bells and a rising flute run (about 5 s).
static AVAudioPCMBuffer *RenderJackpot(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(6.2);
    static const int bellMidi[6] = { 84, 88, 91, 93, 96, 100 };
    AddGong(&t, 0, 175, 0.9, 2.6);
    BRNoise pick = { 0x9E3779B97F4A7C15ULL };
    int idx = 0;
    for (double when = 0.15; when < 4.5; when += 0.085) {
        uint32_t r = (uint32_t)((NoiseNext(&pick) + 1.0f) * 3.0f);
        idx = (idx + 1 + (int)(r % 2)) % 6;
        AddBell(&t, when, MidiHz(bellMidi[idx]), 0.3, 0.45);
    }
    for (double when = 0.0; when < 4.4; when += 0.125) AddTom(&t, when, 100 + fmod(when * 40.0, 60.0), 0.45, 0.12);
    static const int run[8] = { 69, 72, 74, 76, 79, 81, 84, 88 };
    for (int i = 0; i < 8; i++) AddFlute(&t, 0.3 + i * 0.5, MidiHz(run[i]), 0.26, 0.6);
    AddGong(&t, 2.2, 196, 0.7, 2.0);
    AddGong(&t, 4.4, 147, 0.85, 2.4);
    AddEcho(&t, 0.23, 0.22f);
    Normalize(&t, 0.92f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderNearMiss(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.8);
    static const int fall[4] = { 79, 76, 72, 69 };
    for (int i = 0; i < 4; i++) AddFlute(&t, i * 0.22, MidiHz(fall[i]), 0.3, 0.3);
    AddTom(&t, 0.8, 90, 0.4, 0.3);
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderWin(AVAudioFormat *fmt, int count, BOOL gong) {
    static const int degrees[14] = { 69, 72, 74, 76, 79, 81, 84, 86, 88, 91, 93, 96, 98, 100 };
    BRTrack t = TrackMake(count * 0.075 + 2.4);
    for (int i = 0; i < count && i < 14; i++) {
        AddPluck(&t, i * 0.075, MidiHz(degrees[i]), 0.38, 0.45, 8, 0.9);
        if (i >= count - 3) AddBell(&t, i * 0.075, MidiHz(degrees[i] + 12), 0.16, 0.5);
    }
    if (gong) AddGong(&t, count * 0.075, 220, 0.55, 1.6);
    AddEcho(&t, 0.15, 0.22f);
    Normalize(&t, 0.85f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Camera-to-meter whoosh: a swept noise rush with a rising whine. `pitch` 0-4
/// nudges each successive canister a little higher.
static AVAudioPCMBuffer *RenderMeterWhoosh(AVAudioFormat *fmt, int pitch) {
    BRTrack t = TrackMake(0.6);
    NSInteger n = (NSInteger)(0.5 * kSR);
    double lp = 0, phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        double env = sin(M_PI * pow(u, 0.7));
        lp += (0.04 + 0.5 * u) * ((double)NoiseNext(&t.noise) - lp);
        phase += 2 * M_PI * (400.0 + 1800.0 * u * u) * (1.0 + 0.06 * pitch) / kSR;
        t.data[i] += (float)((lp * 1.6 + SawLike(phase, 4) * 0.14) * env);
    }
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Film roll full: winding clicks that speed up under a rising whistle (1.4 s).
static AVAudioPCMBuffer *RenderMeterCharge(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.5);
    double when = 0.0, gap = 0.16;
    while (when < 1.3) { AddWood(&t, when, 1500 + when * 800, 0.4); AddNoise(&t, when, 0.02, 0.4, 0.005, 0.5); when += gap; gap = MAX(0.03, gap * 0.86); }
    NSInteger n = (NSInteger)(1.4 * kSR);
    double phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        phase += 2 * M_PI * (300.0 * pow(6.0, u)) / kSR;
        t.data[i] += (float)(sin(phase) * (0.1 + 0.4 * u) * 0.5);
    }
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Meter payout: a big drum blast, then a glittering bell cascade.
static AVAudioPCMBuffer *RenderMeterBoom(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(3.4);
    NSInteger n = (NSInteger)(1.4 * kSR);
    double phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        phase += 2 * M_PI * (140.0 * (1.0 - 0.75 * u)) / kSR;
        t.data[i] += (float)(sin(phase) * pow(1.0 - u, 2.0) * 0.9);
    }
    AddNoise(&t, 0.0, 0.9, 0.9, 0.22, 0.25);
    AddTom(&t, 0.02, 60, 0.9, 0.5);
    static const int notes[8] = { 84, 88, 91, 93, 96, 100, 103, 108 };
    for (int i = 0; i < 8; i++) {
        AddBell(&t, 0.25 + i * 0.11, MidiHz(notes[i]), 0.2, 1.4);
        AddPluck(&t, 0.25 + i * 0.11, MidiHz(notes[i] - 12), 0.18, 0.6, 4, 0.5);
    }
    static const int tail[5] = { 0, 2, 4, 7, 9 };
    for (int i = 0; i < 14; i++) AddBell(&t, 1.2 + i * 0.12, MidiHz(96 + tail[i % 5]), 0.07, 0.8);
    AddEcho(&t, 0.21, 0.28f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// An animal photographed into the journal: shutter, stamp thud and a bright chime.
static AVAudioPCMBuffer *RenderStamp(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.6);
    AddNoise(&t, 0.0, 0.03, 0.8, 0.006, 0.55);
    AddWood(&t, 0.0, 1700, 0.5);
    AddTom(&t, 0.12, 120, 0.9, 0.2);
    AddNoise(&t, 0.12, 0.05, 0.4, 0.012, 0.3);
    AddBell(&t, 0.16, MidiHz(88), 0.4, 0.9);
    AddBell(&t, 0.26, MidiHz(95), 0.3, 0.9);
    AddEcho(&t, 0.12, 0.2f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

#pragma mark - Player

@interface BRSafariAudio ()
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioFormat *format;
@property (nonatomic, strong) NSArray<AVAudioPlayerNode *> *voices;
@property (nonatomic, strong) AVAudioPlayerNode *themeNode;
@property (nonatomic, strong) NSMutableArray<AVAudioPlayer *> *scatterPlayers;  // pitched monkey chirps in flight
@property (nonatomic, strong) NSURL *monkeyURL;
@property (nonatomic, assign) BOOL monkeyURLChecked;
@property (nonatomic, strong) NSMutableDictionary *animalPlayers;   // optional real samples: sounds/sf-*.caf
@property (nonatomic) BOOL inBackground;
@property (nonatomic, strong) NSDictionary<NSString *, AVAudioPCMBuffer *> *buffers;
@property (nonatomic) NSInteger voiceCursor;
@property (nonatomic) BOOL ready, preparing, themeWanted, themeTurbo, ducked, themePausedByBackground;
@end

@implementation BRSafariAudio

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; [self shutdown]; }

- (void)prepare {
    if (self.ready || self.preparing) return;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_soundSettingChanged:) name:BRSlotSoundSettingChangedNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_audioInterrupted:) name:AVAudioSessionInterruptionNotification object:nil];
    self.muted = !BRSlotSoundEnabled();
    self.preparing = YES;
    self.format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kSR channels:1 interleaved:NO];
    AVAudioFormat *fmt = self.format;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *b = [NSMutableDictionary dictionary];
        b[@"theme"] = RenderTheme(fmt, NO);
        b[@"stamp"] = RenderStamp(fmt);
        b[@"turboTheme"] = RenderTheme(fmt, YES);
        b[@"spin"] = RenderSpinStart(fmt);
        for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"stop%d", i]] = RenderReelStop(fmt, i);
        static const int nitroMidi[5] = { 81, 84, 86, 88, 91 };                // A5 C6 D6 E6 G6 (camera shutters)
        for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"shutter%d", i]] = RenderShutter(fmt, MidiHz(nitroMidi[i]));
                b[@"wildDrop"] = RenderWildDrop(fmt);
        b[@"sunFanfare"] = RenderSunFanfare(fmt);
        b[@"jackpot"] = RenderJackpot(fmt);
        b[@"nearMiss"] = RenderNearMiss(fmt);
        b[@"winSmall"] = RenderWin(fmt, 4, NO);
        b[@"winMedium"] = RenderWin(fmt, 8, YES);
        b[@"winBig"] = RenderWin(fmt, 14, YES);
        for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"whoosh%d", i]] = RenderMeterWhoosh(fmt, i);
        b[@"charge"] = RenderMeterCharge(fmt);
        b[@"boom"] = RenderMeterBoom(fmt);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || !self.preparing) return;
            self.buffers = b;
            [self buildEngine];
            self.preparing = NO;
            if (!self.engine) return;
            self.ready = YES;
            if (self.themeWanted) [self startThemeTurbo:self.themeTurbo];
            if (self.onReady) self.onReady();
        });
    });
}

- (void)buildEngine {
    // Playback + MixWithOthers, like the other slots, so the theme layers over
    // music already playing instead of taking over the audio session.
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    AVAudioEngine *engine = [AVAudioEngine new];
    NSMutableArray *voices = [NSMutableArray array];
    for (int i = 0; i < kVoiceCount; i++) {
        AVAudioPlayerNode *node = [AVAudioPlayerNode new];
        [engine attachNode:node];
        [engine connect:node to:engine.mainMixerNode format:self.format];
        [voices addObject:node];
    }
    self.themeNode = [AVAudioPlayerNode new];
    [engine attachNode:self.themeNode];
    [engine connect:self.themeNode to:engine.mainMixerNode format:self.format];
    self.themeNode.volume = 0.3;
    engine.mainMixerNode.outputVolume = self.muted ? 0 : 1;
    self.voices = voices;
    self.engine = engine;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(engineConfigurationChanged:) name:AVAudioEngineConfigurationChangeNotification object:engine];
    [engine prepare];
    NSError *error = nil;
    if (![engine startAndReturnError:&error]) { self.engine = nil; self.voices = nil; }
}

- (void)engineConfigurationChanged:(NSNotification *)note {
    if (!self.engine || self.inBackground) return;
    // A route/config change drops everything the nodes had queued. Clear the
    // sound-effect voices so stale buffers can't replay, then restart the theme.
    [self silenceEffects];
    NSError *error = nil;
    if (!self.engine.isRunning) [self.engine startAndReturnError:&error];
    if (self.engine.isRunning && self.themeWanted) [self startThemeTurbo:self.themeTurbo];
}

- (void)resume {
    if (!self.engine) return;
    self.inBackground = NO;
    [self engineConfigurationChanged:nil];
}

/// Stops every one-shot voice (stop also discards anything scheduled on it)
/// and any animal call.
- (void)silenceEffects {
    for (AVAudioPlayerNode *node in self.voices) [node stop];
    [self stopAnimalCalls];
}

- (void)shutdown {
    self.preparing = NO; self.ready = NO; self.themeWanted = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.themeNode stop];
    [self silenceEffects];
    self.animalPlayers = nil;
    [self.scatterPlayers makeObjectsPerformSelector:@selector(stop)];
    self.scatterPlayers = nil;
    [self.engine stop];
    self.engine = nil; self.voices = nil; self.themeNode = nil;
}

- (void)setMuted:(BOOL)muted { _muted = muted; self.engine.mainMixerNode.outputVolume = muted ? 0 : 1; }

- (void)br_soundSettingChanged:(NSNotification *)note { BOOL enabled = BRSlotSoundEnabled(); self.muted = !enabled; if (!enabled) { [self stopTheme]; [self stopAnimalCalls]; } }
// Going to the background: silence EVERYTHING and stop the engine, so nothing
// queued can replay when the session is re-activated. Theme restarts on return.
- (void)br_appDidEnterBackground:(NSNotification *)note {
    self.inBackground = YES;
    [self.themeNode stop];
    [self silenceEffects];
    [self.engine pause];
}
- (void)br_appDidBecomeActive:(NSNotification *)note {
    if (!self.inBackground) return;
    self.inBackground = NO;
    if (!self.engine) return;
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    NSError *error = nil;
    if (!self.engine.isRunning) [self.engine startAndReturnError:&error];
    if (self.engine.isRunning && self.themeWanted && !self.muted) [self startThemeTurbo:self.themeTurbo];
}
// Calls, Siri, alarms: same treatment as backgrounding.
- (void)br_audioInterrupted:(NSNotification *)note {
    NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) {
        [self.themeNode stop];
        [self silenceEffects];
    } else if (!self.inBackground) {
        [self engineConfigurationChanged:nil];
    }
}
- (void)playName:(NSString *)name volume:(float)volume {
    if (!BRSlotSoundEnabled()) return;
    AVAudioPCMBuffer *buffer = self.buffers[name];
    if (!self.ready || self.inBackground || !buffer || !self.engine.isRunning || !self.voices.count) return;
    AVAudioPlayerNode *node = self.voices[(NSUInteger)(self.voiceCursor++ % (NSInteger)self.voices.count)];
    node.volume = volume;
    [node scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferInterrupts completionHandler:nil];
    [node play];
}

#pragma mark Music

- (void)startThemeTurbo:(BOOL)turbo {
    if (!BRSlotSoundEnabled()) return;
    self.themeWanted = YES; self.themeTurbo = turbo;
    AVAudioPCMBuffer *buffer = self.buffers[turbo ? @"turboTheme" : @"theme"];
    if (!self.ready || self.inBackground || !buffer || !self.engine.isRunning) return;
    [self.themeNode stop];
    self.themeNode.volume = self.ducked ? 0.1 : 0.3;
    [self.themeNode scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
    [self.themeNode play];
}

- (void)stopTheme { self.themeWanted = NO; [self.themeNode stop]; }

- (void)duckTheme:(BOOL)duck {
    self.ducked = duck;
    self.themeNode.volume = duck ? 0.1 : 0.3;
}

#pragma mark Effects

- (void)playSpinStart { [self playName:@"spin" volume:0.7]; }
- (void)playReelStop:(NSInteger)reelIndex { [self playName:[NSString stringWithFormat:@"stop%ld", (long)MAX(0, MIN(4, reelIndex))] volume:0.7]; }
- (void)playShutterAtIndex:(NSInteger)index {
    NSInteger i = MAX(0, MIN(4, index));
    // Scatter cue: the monkey's call, pitched up a pentatonic scale (A C D E G) like the old shutter notes.
    // Falls back to the synthesized shutter if sf-monkey isn't in the bundle.
    if ([self playMonkeyScatterAtIndex:i]) return;
    [self playName:[NSString stringWithFormat:@"shutter%ld", (long)i] volume:1.0];
}

/// YES if the monkey sample exists (even when muted), so the caller skips the synthesized fallback.
- (BOOL)playMonkeyScatterAtIndex:(NSInteger)i {
    NSURL *url = [self monkeySampleURL];
    if (!url) return NO;
    if (!BRSlotSoundEnabled() || self.muted || self.inBackground) return YES;
    AVAudioPlayer *p = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
    if (!p) return NO;
    static const int semis[5] = { 0, 3, 5, 7, 10 };                       // A C D E G
    float rate = (float)pow(2.0, semis[i] / 12.0);
    p.enableRate = YES;
    [p prepareToPlay];
    p.rate = rate;
    p.volume = 1.0f;
    if (!self.scatterPlayers) self.scatterPlayers = [NSMutableArray array];
    for (AVAudioPlayer *old in [self.scatterPlayers copy]) if (!old.isPlaying) [self.scatterPlayers removeObject:old];
    [self.scatterPlayers addObject:p];
    [p play];
    // Keep it a quick chirp: the notes arrive ~0.2s apart and shouldn't smear into each other.
    NSTimeInterval len = MIN(p.duration, 0.85) / rate;
    __weak AVAudioPlayer *weakP = p;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.1, len - 0.12) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AVAudioPlayer *q = weakP; if (q.isPlaying) [q setVolume:0 fadeDuration:0.12];
    });
    return YES;
}

- (NSURL *)monkeySampleURL {
    if (self.monkeyURLChecked) return self.monkeyURL;
    self.monkeyURLChecked = YES;
    NSBundle *bundle = [NSBundle mainBundle];
    for (NSString *ext in @[@"caf", @"mp3", @"m4a", @"wav"]) {
        NSURL *u = [bundle URLForResource:@"sf-monkey" withExtension:ext subdirectory:@"sounds"] ?: [bundle URLForResource:@"sf-monkey" withExtension:ext];
        if (u) { self.monkeyURL = u; break; }
    }
    return self.monkeyURL;
}

/// Optional animal calls: Resources/sounds/sf-<animal>.(caf|mp3|m4a|wav).
/// Silent if the file isn't in the bundle.
- (AVAudioPlayer *)animalPlayerNamed:(NSString *)base {
    if (!base.length) return nil;
    if (!self.animalPlayers) self.animalPlayers = [NSMutableDictionary dictionary];
    id cached = self.animalPlayers[base];
    if (cached) return [cached isKindOfClass:[AVAudioPlayer class]] ? cached : nil;
    NSBundle *bundle = [NSBundle mainBundle];
    AVAudioPlayer *player = nil;
    for (NSString *ext in @[@"caf", @"mp3", @"m4a", @"wav"]) {
        NSURL *url = [bundle URLForResource:base withExtension:ext subdirectory:@"sounds"] ?: [bundle URLForResource:base withExtension:ext];
        if (!url) continue;
        player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
        if (player) { [player prepareToPlay]; break; }
    }
    self.animalPlayers[base] = player ?: (id)[NSNull null];
    return player;
}

- (void)playAnimalCall:(NSString *)animal {
    if (!BRSlotSoundEnabled() || self.muted || self.inBackground) return;
    AVAudioPlayer *p = [self animalPlayerNamed:[@"sf-" stringByAppendingString:animal ?: @""]];
    if (!p) return;
    p.volume = 1.0f;
    p.currentTime = 0;
    [p play];
}

- (void)stopAnimalCalls {
    for (AVAudioPlayer *q in self.scatterPlayers) [q stop];
    for (id p in self.animalPlayers.allValues) if ([p isKindOfClass:[AVAudioPlayer class]]) [(AVAudioPlayer *)p stop];
}

- (void)playFilmWhooshAtIndex:(NSInteger)index { [self playName:[NSString stringWithFormat:@"whoosh%d", (int)MAX(0, MIN(4, index))] volume:0.85]; }
- (void)playMeterCharge { [self playName:@"charge" volume:0.9]; }
- (void)playMeterBoom { [self playName:@"boom" volume:1.0]; }
- (void)playJournalStamp { [self playName:@"stamp" volume:1.0]; }
- (void)playWildDrop { [self playName:@"wildDrop" volume:1.0]; }
- (void)playSunFanfare { [self playName:@"sunFanfare" volume:1.0]; }
- (void)playJackpotCelebration { [self playName:@"jackpot" volume:1.0]; }
- (void)playNearMissSigh { [self playName:@"nearMiss" volume:0.7]; }

- (void)playWinForPayoutRatio:(double)ratio {
    if (ratio <= 0) return;
    [self playName:(ratio >= 25 ? @"winBig" : ratio >= 6 ? @"winMedium" : @"winSmall") volume:0.85];
}

@end
