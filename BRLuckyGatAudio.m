// BRLuckyGatAudio.m
// EZCompleteUI — Lucky Gat (행운의 갓) slot

#import "BRLuckyGatAudio.h"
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

/// High-passed noise burst — snare/hat/whoosh building block.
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

/// Gayageum: a plucked silk-string tone with the pitch "bend" (sigimsae) that gives
/// Korean string music its voice. `bend` is in semitones, starting off-pitch and settling
/// (positive = begin sharp and sag, negative = scoop up from below). `vib` is the
/// depth of a slow vibrato (nonghyeon) that blooms after the pluck.
static void AddGayageum(BRTrack *t, double start, double freq, double amp, double tau, int harmonics, double dur, double bend, double vib) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double *ph = (double *)malloc((size_t)n * sizeof(double));
    if (!ph) return;
    double phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        double f = freq * pow(2.0, bend * exp(-time / 0.07) / 12.0) * (1.0 + vib * sin(2.0 * M_PI * 5.4 * time) * MIN(1.0, time / 0.35));
        phase += 2.0 * M_PI * f / kSR;
        ph[i] = phase;
    }
    for (int h = 1; h <= harmonics; h++) {
        if (freq * h > 12000) break;
        double a = amp / pow(h, 1.1);
        double rate = (1.0 / tau) * (1.0 + 0.8 * (h - 1));
        double decay = exp(-rate / kSR), level = 1.0;
        for (NSInteger i = 0; i < n; i++) {
            double env = level * (i < 80 ? (double)i / 80.0 : 1.0);
            t->data[s0 + i] += (float)(sin(h * ph[i] + 0.3 * h) * a * env);
            level *= decay;
        }
    }
    free(ph);
    for (NSInteger i = 0; i < 180 && s0 + i < t->frames; i++)                  // nail click
        t->data[s0 + i] += NoiseNext(&t->noise) * (float)(amp * 0.2 * exp(-(double)i / 36.0));
}

/// Kkwaenggwari: the small, bright hand gong of farmers' music (a short metallic clang).
static void AddKkwaenggwari(BRTrack *t, double start, double freq, double amp) {
    static const double ratio[6] = { 1.0, 1.59, 2.14, 2.65, 3.7, 4.9 };
    static const double gain[6]  = { 1.0, 0.8, 0.6, 0.5, 0.35, 0.25 };
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(0.5 * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    for (int p = 0; p < 6; p++) {
        double f = freq * ratio[p];
        if (f > 15000) break;
        double w = 2.0 * M_PI * f / kSR;
        double d = 0.2 / (1.0 + p * 0.55);
        double step = exp(-1.0 / (kSR * d)), level = 1.0;
        for (NSInteger i = 0; i < n; i++) {
            double env = level * (i < 24 ? (double)i / 24.0 : 1.0);
            t->data[s0 + i] += (float)(sin(w * i + p) * amp * gain[p] * env * 0.5);
            level *= step;
        }
    }
    for (NSInteger i = 0; i < 260 && s0 + i < t->frames; i++)
        t->data[s0 + i] += NoiseNext(&t->noise) * (float)(amp * 0.3 * exp(-(double)i / 55.0));
}

/// Janggu strokes. 0 = gung (left head, deep), 1 = deok (right head, crisp rim crack), 2 = dung (both).
static void AddJanggu(BRTrack *t, double start, int kind, double amp) {
    if (kind == 0 || kind == 2) {
        AddTom(t, start, 82, amp * 0.9, 0.34);
        AddNoise(t, start, 0.05, amp * 0.1, 0.01, 0.06);
    }
    if (kind == 1 || kind == 2) {
        NSInteger s0 = (NSInteger)(start * kSR);
        NSInteger n = (NSInteger)(0.11 * kSR);
        if (s0 >= 0 && s0 < t->frames) {
            if (s0 + n > t->frames) n = t->frames - s0;
            double w = 2.0 * M_PI * 330.0 / kSR, w2 = 2.0 * M_PI * 510.0 / kSR;
            for (NSInteger i = 0; i < n; i++) {
                double env = exp(-(double)i / (kSR * 0.026)) * (i < 12 ? (double)i / 12.0 : 1.0);
                t->data[s0 + i] += (float)((sin(w * i) * 0.6 + sin(w2 * i) * 0.25) * amp * 0.55 * env);
            }
        }
        AddNoise(t, start, 0.07, amp * (kind == 2 ? 0.35 : 0.55), 0.014, 0.3);
    }
}

/// Daegeum: the big bamboo transverse flute. Breathy, a little reedy (the thin membrane
/// over its buzz hole), sliding into each note.
static void AddFlute(BRTrack *t, double start, double freq, double amp, double dur) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double phase = 0, breath = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        double slide = pow(2.0, -1.4 * exp(-time / 0.09) / 12.0);
        double vib = 1.0 + 0.0055 * sin(2.0 * M_PI * 5.6 * time) * MIN(1.0, time / 0.3);
        phase += 2.0 * M_PI * freq * slide * vib / kSR;
        double att = MIN(1.0, time / 0.07), rel = MIN(1.0, (dur - time) / 0.16);
        double env = att * MAX(0.0, rel);
        breath += 0.14 * (NoiseNext(&t->noise) - breath);
        double tone = sin(phase) + 0.5 * sin(2 * phase) + 0.3 * sin(3 * phase) + 0.18 * sin(4 * phase);
        double buzz = 0.16 * sin(7 * phase) * (0.6 + 0.4 * breath);
        t->data[s0 + i] += (float)((tone * 0.5 + buzz + breath * 0.62) * amp * env);
    }
}

/// Taepyeongso: the shrill, nasal double-reed horn that leads processions and farmers' bands.
static void AddTaepyeongso(BRTrack *t, double start, double freq, double amp, double dur) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double phase = 0;
    double gain[12];
    for (int h = 1; h <= 12; h++) {
        double f = freq * h;
        gain[h - 1] = f > 9000 ? 0 : (1.0 / pow(h, 0.7)) * (1.0 + 1.6 * exp(-pow((f - 1700.0) / 750.0, 2.0)));
    }
    double lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        double slide = pow(2.0, -0.9 * exp(-time / 0.05) / 12.0);
        double vib = 1.0 + 0.008 * sin(2.0 * M_PI * 6.0 * time) * MIN(1.0, time / 0.18);
        phase += 2.0 * M_PI * freq * slide * vib / kSR;
        double att = MIN(1.0, time / 0.025), rel = MIN(1.0, (dur - time) / 0.1);
        double env = att * MAX(0.0, rel);
        double tone = 0;
        for (int h = 1; h <= 12; h++) tone += sin(h * phase) * gain[h - 1];
        lp += 0.4 * (NoiseNext(&t->noise) - lp);
        t->data[s0 + i] += (float)((tone * 0.22 + (NoiseNext(&t->noise) - lp) * 0.05) * amp * env);
    }
}

/// Two-tone electronic alarm, gated like a bank alarm.
static void AddSiren(BRTrack *t, double start, double dur, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        int hi = ((int)(time / 0.16)) % 2 == 0;
        double f = hi ? 1046.5 : 784.0;
        phase += 2.0 * M_PI * f / kSR;
        double tone = sin(phase) + 0.33 * sin(3 * phase) + 0.2 * sin(5 * phase);
        double gate = fmod(time, 0.16) / 0.16;
        double env = MIN(1.0, gate * 14.0) * MIN(1.0, (1.0 - gate) * 10.0 + 0.35);
        double fade = MIN(1.0, time / 0.05) * MIN(1.0, (dur - time) / 0.4);
        t->data[s0 + i] += (float)(tone * amp * env * fade * 0.55);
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

typedef struct { double pos; int midi; double dur; } NoteEv;

// An 8-bar Gyeonggi-minyo style tune in 12/8 (the lilting jungmori feel). The mode is
// the folk pentatonic sol-la-do-re-mi (G A C D E). Positions are in triplet eighths:
// 12 per bar, 96 in the loop.
static const NoteEv kMelody[] = {
    {0,67,2},{2,72,1},{3,74,3},{6,72,2},{8,69,1},{9,67,3},
    {12,69,2},{14,72,1},{15,69,3},{18,67,3},{21,64,3},
    {24,67,2},{26,69,1},{27,72,3},{30,74,2},{32,76,1},{33,79,3},
    {36,76,2},{38,74,1},{39,72,3},{42,74,3},{45,72,3},
    {48,74,2},{50,76,1},{51,79,3},{54,76,2},{56,74,1},{57,72,3},
    {60,74,2},{62,72,1},{63,69,3},{66,72,3},{69,69,3},
    {72,67,2},{74,69,1},{75,72,3},{78,69,2},{80,67,1},{81,64,3},
    {84,67,6},{90,64,3},{93,67,3}
};
static const NoteEv kFlute[] = { {42,74,6}, {66,72,5}, {84,67,9} };
static const int kBassRoot[8] = { 43, 43, 48, 43, 43, 38, 48, 43 };
// Janggu stroke per triplet-eighth in a bar: -1 rest, 0 gung, 1 deok, 2 dung.
static const int kJanggu[12] = { 2, -1, 1, 0, -1, 1, 1, -1, 1, 0, 1, -1 };

static AVAudioPCMBuffer *RenderTheme(AVAudioFormat *fmt, BOOL bonus) {
    double bpm = bonus ? 112.0 : 84.0;                                          // dotted quarter
    int transpose = bonus ? 5 : 0;
    double unit = 60.0 / bpm / 3.0;
    NSInteger loopFrames = (NSInteger)(96 * unit * kSR);
    BRTrack t = TrackMake(96 * unit + 2.5);

    for (size_t i = 0; i < sizeof(kMelody) / sizeof(kMelody[0]); i++) {
        NoteEv e = kMelody[i];
        BOOL strong = ((int)e.pos % 3 == 0);
        double bend = strong ? -1.2 : 0.0;                                      // scoop up into beats
        double vib = e.dur >= 3 ? 0.0045 : 0.0;                                 // nonghyeon on long notes
        AddGayageum(&t, e.pos * unit, MidiHz(e.midi + transpose), strong ? 0.36 : 0.28, bonus ? 0.42 : 0.58, 9, 1.5, bend, vib);
    }
    for (size_t i = 0; i < sizeof(kFlute) / sizeof(kFlute[0]); i++)
        AddFlute(&t, kFlute[i].pos * unit, MidiHz(kFlute[i].midi + 12 + transpose), 0.2, kFlute[i].dur * unit);

    for (int bar = 0; bar < 8; bar++) {
        double b0 = bar * 12;
        double root = MidiHz(kBassRoot[bar] + transpose);
        AddGayageum(&t, b0 * unit, root, 0.5, 0.55, 4, 1.0, 0.0, 0.0);
        AddGayageum(&t, (b0 + 6) * unit, root * 1.5, 0.3, 0.4, 3, 0.7, 0.0, 0.0);
        for (int k = 0; k < 12; k++) if (kJanggu[k] >= 0) AddJanggu(&t, (b0 + k) * unit, kJanggu[k], k == 0 ? 0.8 : 0.5);
        AddKkwaenggwari(&t, (b0 + 3) * unit, 1040, 0.2);
        AddKkwaenggwari(&t, (b0 + 9) * unit, 1040, 0.17);
        if (bonus) { AddKkwaenggwari(&t, (b0 + 6) * unit, 1240, 0.16); AddKkwaenggwari(&t, (b0 + 11) * unit, 1240, 0.13); }
        if (bonus) for (int k = 1; k < 12; k += 3) AddNoise(&t, (b0 + k) * unit, 0.05, 0.09, 0.012, 0.25);
        if (bar % 4 == 0) AddBell(&t, b0 * unit, MidiHz(91 + transpose), 0.06, 1.2);
    }
    AddEcho(&t, 0.19, 0.22f);
    FoldTail(&t, loopFrames);
    Normalize(&t, 0.85f);
    return BufferFromTrack(&t, fmt, loopFrames);
}

#pragma mark - Effects

static AVAudioPCMBuffer *RenderSpinStart(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(0.6);
    AddWhoosh(&t, 0, 0.5, 0.55);
    AddJanggu(&t, 0, 2, 0.7);
    AddKkwaenggwari(&t, 0.03, 1300, 0.2);
    Normalize(&t, 0.8f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderReelStop(AVAudioFormat *fmt, int index) {
    BRTrack t = TrackMake(0.25);
    AddWood(&t, 0, 620 + index * 45, 0.7);
    AddJanggu(&t, 0, index % 2 ? 1 : 2, 0.6);
    Normalize(&t, 0.75f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderScatterNote(AVAudioFormat *fmt, double freq) {
    BRTrack t = TrackMake(2.2);
    AddBell(&t, 0, freq, 0.7, 0.8);
    AddBell(&t, 0.0, freq * 2.0, 0.22, 0.5);                                   // octave shimmer
    AddGayageum(&t, 0, freq * 0.5, 0.3, 0.3, 5, 0.6, 0.0, 0.0);                // warm body
    AddNoise(&t, 0, 0.12, 0.2, 0.025, 0.12);
    AddEcho(&t, 0.14, 0.22f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderDrumRoll(AVAudioFormat *fmt, int hitsPerSecond) {
    double loopSec = 0.5;
    BRTrack t = TrackMake(loopSec + 0.2);
    int hits = (int)round(hitsPerSecond * loopSec);
    for (int i = 0; i < hits; i++) {
        double when = (double)i / hits * loopSec;
        double accent = (i % 4 == 0) ? 1.0 : (i % 2 == 0 ? 0.8 : 0.65);
        AddNoise(&t, when, 0.06, 0.55 * accent, 0.02, 0.28);
        AddTom(&t, when, 150, 0.42 * accent, 0.09);
    }
    NSInteger loopFrames = (NSInteger)(loopSec * kSR);
    FoldTail(&t, loopFrames);
    Normalize(&t, 0.8f);
    return BufferFromTrack(&t, fmt, loopFrames);
}

static AVAudioPCMBuffer *RenderCrash(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(3.4);
    AddGong(&t, 0, 196, 0.8, 2.2);
    AddNoise(&t, 0, 1.4, 0.4, 0.5, 0.08);
    AddTom(&t, 0, 60, 0.8, 0.4);
    AddEcho(&t, 0.21, 0.25f);
    Normalize(&t, 0.92f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderFanfare(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(3.6);
    static const int run[] = { 55, 57, 60, 62, 64, 67, 69, 72, 74, 76 };
    for (int i = 0; i < 10; i++) AddGayageum(&t, i * 0.075, MidiHz(run[i]), 0.42, 0.5, 9, 1.0, i == 9 ? 0.0 : -0.6, 0.0);
    double hit = 0.85;
    for (int n = 0; n < 3; n++) {
        static const int chord[3] = { 67, 72, 74 };
        AddGayageum(&t, hit, MidiHz(chord[n]), 0.4, 0.8, 9, 1.8, 0.0, 0.004);
        AddBell(&t, hit, MidiHz(chord[n] + 12), 0.25, 1.0);
    }
    AddGong(&t, hit, 220, 0.7, 2.0);
    AddJanggu(&t, hit, 2, 1.0);
    AddTaepyeongso(&t, hit, MidiHz(79), 0.28, 1.4);
    AddEcho(&t, 0.17, 0.26f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderAlarm(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(6.2);
    static const int bellMidi[6] = { 79, 81, 84, 86, 91, 93 };                 // G5 A5 C6 D6 G6 A6
    AddGong(&t, 0, 175, 0.9, 2.6);
    AddSiren(&t, 0.1, 4.4, 0.5);
    BRNoise pick = { 0x9E3779B97F4A7C15ULL };
    int idx = 0;
    for (double when = 0.15; when < 4.5; when += 0.085) {
        uint32_t r = (uint32_t)((NoiseNext(&pick) + 1.0f) * 3.0f);
        idx = (idx + 1 + (int)(r % 2)) % 6;
        AddBell(&t, when, MidiHz(bellMidi[idx]), 0.3, 0.45);
    }
    for (double when = 0.0; when < 4.4; when += 0.3) AddJanggu(&t, when, ((int)(when / 0.3)) % 2 ? 1 : 0, 0.6);
    for (double when = 0.15; when < 4.4; when += 0.3) AddKkwaenggwari(&t, when, 1100, 0.22);
    AddTaepyeongso(&t, 0.3, MidiHz(79), 0.22, 1.2);
    AddTaepyeongso(&t, 2.4, MidiHz(84), 0.22, 1.6);
    AddGong(&t, 2.2, 196, 0.7, 2.0);
    AddGong(&t, 4.4, 147, 0.85, 2.4);
    AddEcho(&t, 0.23, 0.22f);
    Normalize(&t, 0.92f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderNearMiss(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.8);
    static const int notes[3] = { 76, 72, 67 };
    for (int i = 0; i < 3; i++) AddGayageum(&t, i * 0.2, MidiHz(notes[i]), 0.38, 0.35, 7, 0.9, 0.0, i == 2 ? 0.008 : 0.0);
    AddJanggu(&t, 0.55, 0, 0.5);
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Pentatonic arpeggio; `count` plucks climbing D major pentatonic from D5.
static AVAudioPCMBuffer *RenderWin(AVAudioFormat *fmt, int count, BOOL gong) {
    static const int degrees[14] = { 79, 81, 84, 86, 88, 91, 93, 96, 98, 100, 103, 105, 108, 110 };
    BRTrack t = TrackMake(count * 0.075 + 2.4);
    for (int i = 0; i < count && i < 14; i++) {
        AddGayageum(&t, i * 0.075, MidiHz(degrees[i] - 12), 0.38, 0.45, 8, 0.9, i == 0 ? -0.8 : 0.0, 0.0);
        if (i >= count - 3) AddBell(&t, i * 0.075, MidiHz(degrees[i]), 0.16, 0.5);
    }
    if (gong) { AddGong(&t, count * 0.075, 233, 0.55, 1.6); AddKkwaenggwari(&t, count * 0.075, 1180, 0.3); }
    AddEcho(&t, 0.15, 0.22f);
    Normalize(&t, 0.85f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderCardFlip(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(0.3);
    AddNoise(&t, 0, 0.12, 0.35, 0.04, 0.2);
    AddWood(&t, 0.05, 1500, 0.45);
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderCardPick(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.2);
    AddBell(&t, 0, MidiHz(88), 0.6, 0.5);
    AddWood(&t, 0, 900, 0.5);
    Normalize(&t, 0.8f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderReveal(AVAudioFormat *fmt, int bells) {
    BRTrack t = TrackMake(bells * 0.14 + 2.6);
    static const int notes[5] = { 84, 86, 88, 91, 93 };
    for (int i = 0; i < bells; i++) AddBell(&t, i * 0.14, MidiHz(notes[i]), 0.55, 0.7);
    if (bells >= 5) {
        AddGong(&t, bells * 0.14, 196, 0.8, 2.0);
        AddJanggu(&t, bells * 0.14, 2, 0.9);
        for (int i = 0; i < 8; i++) AddGayageum(&t, 0.7 + i * 0.06, MidiHz(67 + (int[]){0,2,5,7,9,12,14,17}[i]), 0.3, 0.5, 8, 0.8, 0.0, 0.0);
    }
    AddEcho(&t, 0.16, 0.25f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

#pragma mark - Player

@interface BRLuckyGatAudio ()
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioFormat *format;
@property (nonatomic, strong) NSArray<AVAudioPlayerNode *> *voices;
@property (nonatomic, strong) AVAudioPlayerNode *themeNode, *rollNode;
@property (nonatomic, strong) NSDictionary<NSString *, AVAudioPCMBuffer *> *buffers;
@property (nonatomic) NSInteger voiceCursor;
@property (nonatomic) BOOL ready, preparing, themeWanted, themeBonus, ducked, themePausedByBackground;
@property (nonatomic) NSInteger rollLevel;
@end

@implementation BRLuckyGatAudio

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; [self shutdown]; }

- (void)prepare {
    if (self.ready || self.preparing) return;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_soundSettingChanged:) name:BRSlotSoundSettingChangedNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    self.muted = !BRSlotSoundEnabled();
    self.preparing = YES;
    self.format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kSR channels:1 interleaved:NO];
    AVAudioFormat *fmt = self.format;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *b = [NSMutableDictionary dictionary];
        b[@"theme"] = RenderTheme(fmt, NO);
        b[@"bonusTheme"] = RenderTheme(fmt, YES);
        b[@"spin"] = RenderSpinStart(fmt);
        for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"stop%d", i]] = RenderReelStop(fmt, i);
        static const int scatterMidi[5] = { 79, 81, 84, 86, 88 };              // G5 A5 C6 D6 E6
        for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"scatter%d", i]] = RenderScatterNote(fmt, MidiHz(scatterMidi[i]));
        static const int rolls[3] = { 14, 20, 28 };
        for (int i = 0; i < 3; i++) b[[NSString stringWithFormat:@"roll%d", i + 1]] = RenderDrumRoll(fmt, rolls[i]);
        b[@"crash"] = RenderCrash(fmt);
        b[@"fanfare"] = RenderFanfare(fmt);
        b[@"alarm"] = RenderAlarm(fmt);
        b[@"nearMiss"] = RenderNearMiss(fmt);
        b[@"winSmall"] = RenderWin(fmt, 4, NO);
        b[@"winMedium"] = RenderWin(fmt, 8, YES);
        b[@"winBig"] = RenderWin(fmt, 14, YES);
        b[@"flip"] = RenderCardFlip(fmt);
        b[@"pick"] = RenderCardPick(fmt);
        b[@"reveal2"] = RenderReveal(fmt, 2);
        b[@"reveal3"] = RenderReveal(fmt, 3);
        b[@"reveal5"] = RenderReveal(fmt, 5);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || !self.preparing) return;
            self.buffers = b;
            [self buildEngine];
            self.preparing = NO;
            if (!self.engine) return;
            self.ready = YES;
            if (self.themeWanted) [self startThemeBonus:self.themeBonus];
            if (self.onReady) self.onReady();
        });
    });
}

- (void)buildEngine {
    // Match the other slot machines (PR #114): Playback + MixWithOthers so
    // the theme layers over music already playing instead of taking over
    // the session. GM never set a category, so on a fresh launch it ran
    // under the SoloAmbient default and silenced other audio.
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
    self.rollNode = [AVAudioPlayerNode new];
    for (AVAudioPlayerNode *node in @[self.themeNode, self.rollNode]) {
        [engine attachNode:node];
        [engine connect:node to:engine.mainMixerNode format:self.format];
    }
    self.themeNode.volume = 0.3;
    self.rollNode.volume = 0.55;
    engine.mainMixerNode.outputVolume = self.muted ? 0 : 1;
    self.voices = voices;
    self.engine = engine;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(engineConfigurationChanged:) name:AVAudioEngineConfigurationChangeNotification object:engine];
    [engine prepare];
    NSError *error = nil;
    if (![engine startAndReturnError:&error]) { self.engine = nil; self.voices = nil; }
}

- (void)engineConfigurationChanged:(NSNotification *)note {
    if (!self.engine) return;
    NSError *error = nil;
    if (!self.engine.isRunning) [self.engine startAndReturnError:&error];
    if (self.engine.isRunning && self.themeWanted) [self startThemeBonus:self.themeBonus];
}

- (void)resume { [self engineConfigurationChanged:nil]; }

- (void)shutdown {
    self.preparing = NO; self.ready = NO; self.themeWanted = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.themeNode stop]; [self.rollNode stop];
    for (AVAudioPlayerNode *node in self.voices) [node stop];
    [self.engine stop];
    self.engine = nil; self.voices = nil; self.themeNode = nil; self.rollNode = nil; self.buffers = nil;
}

- (void)setMuted:(BOOL)muted { _muted = muted; self.engine.mainMixerNode.outputVolume = muted ? 0 : 1; }

- (void)br_soundSettingChanged:(NSNotification *)note { BOOL enabled = BRSlotSoundEnabled(); self.muted = !enabled; if (!enabled) { [self stopTheme]; [self stopDrumRoll]; } }
// The app's audio background mode (kept for music) would otherwise keep
// the slot theme looping on the lock screen. Pause the loops when the app
// backgrounds, and resume the theme on return if it is still wanted.
- (void)br_appDidEnterBackground:(NSNotification *)note {
    self.themePausedByBackground = self.themeWanted;
    [self.themeNode pause];
    [self.rollNode pause];
}
- (void)br_appDidBecomeActive:(NSNotification *)note {
    if (self.themePausedByBackground && self.themeWanted && !self.muted) [self.themeNode play];
    self.themePausedByBackground = NO;
}
- (void)playName:(NSString *)name volume:(float)volume {
    if (!BRSlotSoundEnabled()) return;
    AVAudioPCMBuffer *buffer = self.buffers[name];
    if (!self.ready || !buffer || !self.engine.isRunning || !self.voices.count) return;
    AVAudioPlayerNode *node = self.voices[(NSUInteger)(self.voiceCursor++ % (NSInteger)self.voices.count)];
    node.volume = volume;
    [node scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferInterrupts completionHandler:nil];
    [node play];
}

#pragma mark Music

- (void)startThemeBonus:(BOOL)bonus {
    if (!BRSlotSoundEnabled()) return;
    self.themeWanted = YES; self.themeBonus = bonus;
    AVAudioPCMBuffer *buffer = self.buffers[bonus ? @"bonusTheme" : @"theme"];
    if (!self.ready || !buffer || !self.engine.isRunning) return;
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
- (void)playScatterNoteAtIndex:(NSInteger)index { [self playName:[NSString stringWithFormat:@"scatter%ld", (long)MAX(0, MIN(4, index))] volume:1.0]; }

- (void)startDrumRollLevel:(NSInteger)level {
    if (!BRSlotSoundEnabled()) return;
    level = MAX(1, MIN(3, level));
    AVAudioPCMBuffer *buffer = self.buffers[[NSString stringWithFormat:@"roll%ld", (long)level]];
    if (!self.ready || !buffer || !self.engine.isRunning) return;
    self.rollLevel = level;
    [self duckTheme:YES];
    [self.rollNode stop];
    self.rollNode.volume = 0.42 + 0.2 * level;
    [self.rollNode scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
    [self.rollNode play];
}

- (void)stopDrumRoll {
    self.rollLevel = 0;
    [self.rollNode stop];
    [self duckTheme:NO];
}

- (void)playCrash { [self playName:@"crash" volume:1.0]; }
- (void)playBonusFanfare { [self playName:@"fanfare" volume:1.0]; }
- (void)playAlarmCelebration { [self playName:@"alarm" volume:1.0]; }
- (void)playNearMissSigh { [self playName:@"nearMiss" volume:0.7]; }

- (void)playWinForPayoutRatio:(double)ratio {
    if (ratio <= 0) return;
    [self playName:(ratio >= 25 ? @"winBig" : ratio >= 6 ? @"winMedium" : @"winSmall") volume:0.85];
}

- (void)playCardFlip { [self playName:@"flip" volume:0.8]; }
- (void)playCardPick { [self playName:@"pick" volume:0.9]; }
- (void)playMultiplierReveal:(NSInteger)multiplier {
    [self playName:(multiplier >= 5 ? @"reveal5" : multiplier == 3 ? @"reveal3" : @"reveal2") volume:1.0];
}

@end
