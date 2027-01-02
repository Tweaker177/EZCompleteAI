// BRStarlightOdysseyAudio.m
// EZCompleteUI — Starlight Odyssey slot

#import <UIKit/UIKit.h>
#import "BRStarlightOdysseyAudio.h"
#import <AVFoundation/AVFoundation.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

static const double kSR = 44100.0;
static const int kVoiceCount = 8;
// Mix: music forward, effects underneath it. Reel stops (0.28) and the
// warp-star bell (0.4) sit well below the other effects (0.65 scale).
static const float kStarlightDefaultMusicVolume = 0.80f;
static const float kStarlightDefaultEffectsVolume = 0.65f;
// Ducked music keeps this fraction of the user's music level
// (0.26 at the 0.80 default).
static const float kStarlightMusicDuckFraction = 0.325f;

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

/// Bamboo-flute-like breathy tone with vibrato that blooms after the attack.
#if 0
// AddFlute is part of the shared slot-synth toolkit; Starlight's score
// does not call it (the kFlute table is pad chords, rendered with AddPad).
// Kept, commented out, for future sound passes.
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
#endif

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

/// Analog-style lead: two detuned saws (band-limited, 8 partials) with a short
/// attack and a plucky decay.
static void AddSynth(BRTrack *t, double start, double freq, double amp, double dur, double tau) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    for (int osc = 0; osc < 2; osc++) {
        double detune = osc == 0 ? 0.996 : 1.004;
        for (int h = 1; h <= 8; h++) {
            double f = freq * detune * h;
            if (f > 11000) break;
            double w = 2.0 * M_PI * f / kSR;
            double a = amp * 0.5 / h;
            double decay = exp(-(1.0 + 0.35 * (h - 1)) / (tau * kSR)), level = 1.0;
            for (NSInteger i = 0; i < n; i++) {
                double att = i < 220 ? (double)i / 220.0 : 1.0;
                double rel = (n - i) < 900 ? (double)(n - i) / 900.0 : 1.0;
                t->data[s0 + i] += (float)(sin(w * i) * a * level * att * rel);
                level *= decay;
            }
        }
    }
}

/// Slow, wide pad: three detuned sines per note with a swelling envelope.
static void AddPad(BRTrack *t, double start, double freq, double amp, double dur) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    static const double det[3] = { 0.994, 1.0, 1.006 };
    for (int k = 0; k < 3; k++) {
        double w = 2.0 * M_PI * freq * det[k] / kSR;
        double w2 = 2.0 * M_PI * freq * det[k] * 2.0 / kSR;
        for (NSInteger i = 0; i < n; i++) {
            double time = (double)i / kSR;
            double env = MIN(1.0, time / (dur * 0.35)) * MIN(1.0, (dur - time) / (dur * 0.3));
            t->data[s0 + i] += (float)((sin(w * i) + 0.25 * sin(w2 * i)) * amp * 0.33 * MAX(0.0, env));
        }
    }
}

/// Short square-ish blip (odd harmonics) for UI-style ticks and sparkles.
static void AddBlip(BRTrack *t, double start, double freq, double amp, double dur) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double decay = exp(-4.0 / (dur * kSR)), level = 1.0;
    for (NSInteger i = 0; i < n; i++) {
        double ph = 2.0 * M_PI * freq * i / kSR;
        double v = sin(ph) + sin(3 * ph) / 3.0 + sin(5 * ph) / 5.0;
        t->data[s0 + i] += (float)(v * amp * level * (i < 40 ? (double)i / 40.0 : 1.0));
        level *= decay;
    }
}

/// Laser / engine sweep from `f0` to `f1` Hz.
static void AddLaser(BRTrack *t, double start, double dur, double f0, double f1, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR);
    NSInteger n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        double f = f0 * pow(f1 / f0, u);
        phase += 2.0 * M_PI * f / kSR;
        double env = MIN(1.0, (double)i / 120.0) * (1.0 - u * u);
        t->data[s0 + i] += (float)((sin(phase) + 0.4 * sin(2.0 * phase) + 0.2 * sin(3.0 * phase)) * amp * env);
    }
}

// Starlight Odyssey theme: a driving 8-bar synth arpeggio in A minor pentatonic
// (A C D E G) over a pulsing bass and pad. Positions are in eighth notes.
static const NoteEv kMelody[] = {
    {0,69,1},{1,76,1},{2,72,1},{3,76,1},{4,69,1},{5,76,1},{6,72,1},{7,76,1},
    {8,74,1},{9,81,1},{10,76,1},{11,81,1},{12,74,1},{13,79,1},{14,76,1},{15,74,1},
    {16,72,1},{17,79,1},{18,76,1},{19,79,1},{20,72,1},{21,81,1},{22,79,1},{23,76,1},
    {24,74,2},{26,72,1},{27,69,1},{28,69,4},
    {32,81,2},{34,79,1},{35,76,1},{36,81,2},{38,79,1},{39,76,1},
    {40,79,2},{42,76,1},{43,74,1},{44,79,2},{46,76,1},{47,74,1},
    {48,76,1},{49,79,1},{50,81,1},{51,79,1},{52,76,2},{54,74,1},{55,72,1},
    {56,69,2},{58,64,1},{59,69,1},{60,69,3}
};
static const NoteEv kGrace[] = { {7.7,79,0.3}, {23.7,81,0.3}, {39.7,76,0.3}, {55.7,74,0.3} };
static const NoteEv kFlute[] = { {0,60,8}, {16,64,8}, {32,62,8}, {48,60,8} };   // pad chords
static const int kBassRoot[8] = { 45, 38, 40, 43, 45, 38, 40, 40 };

static AVAudioPCMBuffer *RenderTheme(AVAudioFormat *fmt, BOOL bonus) {
    double bpm = bonus ? 138.0 : 112.0;
    int transpose = bonus ? 5 : 0;
    double eighth = 60.0 / bpm / 2.0;
    NSInteger loopFrames = (NSInteger)(64 * eighth * kSR);
    BRTrack t = TrackMake(64 * eighth + 2.5);

    for (size_t i = 0; i < sizeof(kMelody) / sizeof(kMelody[0]); i++) {
        NoteEv e = kMelody[i];
        double accent = ((int)e.pos % 4 == 0) ? 1.0 : 0.75;
        AddSynth(&t, e.pos * eighth, MidiHz(e.midi + transpose), 0.30 * accent, MAX(0.16, e.dur * eighth * 0.95), bonus ? 0.18 : 0.26);
    }
    for (size_t i = 0; i < sizeof(kGrace) / sizeof(kGrace[0]); i++)
        AddBlip(&t, kGrace[i].pos * eighth, MidiHz(kGrace[i].midi + 12 + transpose), 0.07, 0.12);
    for (size_t i = 0; i < sizeof(kFlute) / sizeof(kFlute[0]); i++)
        AddPad(&t, kFlute[i].pos * eighth, MidiHz(kFlute[i].midi + transpose), 0.22, kFlute[i].dur * eighth);

    for (int bar = 0; bar < 8; bar++) {
        double b0 = bar * 8;
        double root = MidiHz(kBassRoot[bar] + transpose);
        for (int k = 0; k < 8; k++) {                                      // pulsing eighth-note bass
            double accent = (k % 2 == 0) ? 1.0 : 0.6;
            AddSynth(&t, (b0 + k) * eighth, k == 7 ? root * 1.5 : root, 0.34 * accent, eighth * 0.9, 0.12);
        }
        AddTom(&t, b0 * eighth, 62, 0.85, 0.30);                           // kick on 1 and 3
        AddTom(&t, (b0 + 4) * eighth, 62, 0.7, 0.26);
        AddNoise(&t, (b0 + 2) * eighth, 0.10, 0.30, 0.03, 0.18);           // snare-ish on 2 and 4
        AddNoise(&t, (b0 + 6) * eighth, 0.10, 0.30, 0.03, 0.18);
        for (int k = 1; k < 8; k += 2) AddNoise(&t, (b0 + k) * eighth, 0.04, 0.10, 0.010, 0.4);   // hats
        if (bonus) { AddTom(&t, (b0 + 2) * eighth, 80, 0.3, 0.14); AddTom(&t, (b0 + 6) * eighth, 80, 0.3, 0.14); }
        if (bar % 2 == 0) AddBlip(&t, (b0 + 3) * eighth, MidiHz(93 + transpose), 0.05, 0.10);
        if (bar % 4 == 0) AddBell(&t, b0 * eighth, MidiHz(93 + transpose), 0.06, 1.2);
    }
    AddEcho(&t, 0.21, 0.30f);
    FoldTail(&t, loopFrames);
    Normalize(&t, 0.85f);
    return BufferFromTrack(&t, fmt, loopFrames);
}

#pragma mark - Effects

static AVAudioPCMBuffer *RenderSpinStart(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(0.7);
    AddLaser(&t, 0, 0.45, 180, 1400, 0.45);                                    // engine spooling up
    AddWhoosh(&t, 0.02, 0.45, 0.35);
    AddBlip(&t, 0.0, 440, 0.25, 0.08);
    Normalize(&t, 0.8f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderReelStop(AVAudioFormat *fmt, int index) {
    BRTrack t = TrackMake(0.25);
    AddBlip(&t, 0, 520 + index * 60, 0.45, 0.10);
    AddLaser(&t, 0, 0.10, 900, 180, 0.35);
    AddTom(&t, 0, 80, 0.55, 0.12);
    Normalize(&t, 0.75f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderScatterNote(AVAudioFormat *fmt, double freq) {
    BRTrack t = TrackMake(2.2);
    AddBell(&t, 0, freq, 0.7, 0.8);
    AddBell(&t, 0.0, freq * 2.0, 0.22, 0.5);                                   // octave shimmer
    AddSynth(&t, 0, freq * 0.5, 0.3, 0.6, 0.3);                                // warm body
    AddBlip(&t, 0, freq * 4.0, 0.08, 0.10);                                     // sparkle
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
    static const int run[] = { 57, 60, 62, 64, 67, 69, 72, 74, 76, 79 };
    for (int i = 0; i < 10; i++) AddPluck(&t, i * 0.075, MidiHz(run[i]), 0.42, 0.5, 9, 1.0);
    double hit = 0.85;
    for (int n = 0; n < 3; n++) {
        static const int chord[3] = { 69, 72, 76 };
        AddPluck(&t, hit, MidiHz(chord[n]), 0.4, 0.8, 9, 1.8);
        AddBell(&t, hit, MidiHz(chord[n] + 12), 0.25, 1.0);
    }
    AddGong(&t, hit, 220, 0.7, 2.0);
    AddTom(&t, hit, 70, 0.9, 0.4);
    AddEcho(&t, 0.17, 0.26f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderAlarm(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(6.2);
    static const int bellMidi[6] = { 81, 84, 86, 88, 91, 93 };                 // A5 C6 D6 E6 G6 A6
    AddGong(&t, 0, 175, 0.9, 2.6);
    AddSiren(&t, 0.1, 4.4, 0.5);
    BRNoise pick = { 0x9E3779B97F4A7C15ULL };
    int idx = 0;
    for (double when = 0.15; when < 4.5; when += 0.085) {
        uint32_t r = (uint32_t)((NoiseNext(&pick) + 1.0f) * 3.0f);
        idx = (idx + 1 + (int)(r % 2)) % 6;
        AddBell(&t, when, MidiHz(bellMidi[idx]), 0.3, 0.45);
    }
    for (double when = 0.0; when < 4.4; when += 0.3) AddTom(&t, when, 70, 0.55, 0.22);
    AddGong(&t, 2.2, 196, 0.7, 2.0);
    AddGong(&t, 4.4, 147, 0.85, 2.4);
    AddEcho(&t, 0.23, 0.22f);
    Normalize(&t, 0.92f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderNearMiss(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.8);
    static const int notes[3] = { 81, 79, 76 };
    for (int i = 0; i < 3; i++) AddPluck(&t, i * 0.2, MidiHz(notes[i]), 0.38, 0.35, 7, 0.9);
    AddTom(&t, 0.55, 80, 0.4, 0.3);
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Pentatonic arpeggio; `count` plucks climbing G major pentatonic from G5.
static AVAudioPCMBuffer *RenderWin(AVAudioFormat *fmt, int count, BOOL gong) {
    static const int degrees[14] = { 69, 72, 74, 76, 79, 81, 84, 86, 88, 91, 93, 96, 98, 100 };
    BRTrack t = TrackMake(count * 0.075 + 2.4);
    for (int i = 0; i < count && i < 14; i++) {
        AddPluck(&t, i * 0.075, MidiHz(degrees[i] - 12), 0.38, 0.45, 8, 0.9);
        if (i >= count - 3) AddBell(&t, i * 0.075, MidiHz(degrees[i]), 0.16, 0.5);
    }
    if (gong) AddGong(&t, count * 0.075, 233, 0.55, 1.6);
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
    static const int notes[5] = { 81, 84, 88, 91, 93 };
    for (int i = 0; i < bells; i++) AddBell(&t, i * 0.14, MidiHz(notes[i]), 0.55, 0.7);
    if (bells >= 5) {
        AddGong(&t, bells * 0.14, 196, 0.8, 2.0);
        for (int i = 0; i < 8; i++) AddPluck(&t, 0.7 + i * 0.06, MidiHz(74 + (int[]){0,3,5,7,10,12,15,17}[i]), 0.3, 0.5, 8, 0.8);
    }
    AddEcho(&t, 0.16, 0.25f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

#pragma mark - Player

@interface BRStarlightOdysseyAudio () <AVAudioPlayerDelegate>
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioPlayer *shuttlePlayer;
@property (nonatomic, strong) AVAudioPlayer *themePlayer;   // supplied music, loops
@property (nonatomic, strong) AVAudioFormat *format;
@property (nonatomic, strong) NSArray<AVAudioPlayerNode *> *voices;
@property (nonatomic, strong) AVAudioPlayerNode *themeNode, *rollNode;
@property (nonatomic, strong) NSDictionary<NSString *, AVAudioPCMBuffer *> *buffers;
@property (nonatomic, strong) AVAudioPlayer *rocketLaunchPlayer;
@property (nonatomic) BOOL rocketLaunchDucking, rocketLaunchPausedByBackground;
@property (nonatomic) NSUInteger rocketLaunchGeneration;
- (void)applyThemeVolume;
- (AVAudioPlayer *)suppliedPlayerForBaseName:(NSString *)baseName parts:(NSInteger)parts;
- (void)scheduleRocketLaunchEndCheck;
@property (nonatomic) NSInteger voiceCursor;
@property (nonatomic) BOOL ready, preparing, themeWanted, themeBonus, ducked, themePausedByBackground, shuttleDucking, shuttlePausedByBackground;
@property (nonatomic) NSInteger rollLevel;
@property (nonatomic, strong) AVAudioPlayer *moonHitPlayer;
@property (nonatomic) BOOL moonHitDucking, moonHitPausedByBackground;
@property (nonatomic) NSUInteger moonHitGeneration;
- (void)scheduleMoonHitEndCheck;
@property (nonatomic, strong) AVAudioPlayer *moonShortPlayer;
@property (nonatomic) BOOL moonShortDucking, moonShortPausedByBackground;
@property (nonatomic) NSUInteger moonShortGeneration;
- (void)scheduleMoonShortEndCheck;
@property (nonatomic, strong) AVAudioPlayer *satellitePlayer;
@property (nonatomic) BOOL satelliteDucking, satellitePausedByBackground;
@property (nonatomic) NSUInteger satelliteGeneration;
/// How much of the satellite recording this play is trimmed to, in
/// seconds from the top (3, 4 or 5 by the longest satellite line).
@property (nonatomic) NSTimeInterval satellitePlayDuration;
- (void)scheduleSatelliteEndCheck;
- (void)scheduleSatelliteFade;
@end

@implementation BRStarlightOdysseyAudio

- (instancetype)init {
    self = [super init];
    if (self) {
        _musicVolume = kStarlightDefaultMusicVolume;
        _effectsVolume = kStarlightDefaultEffectsVolume;
    }
    return self;
}

- (void)setMusicVolume:(float)musicVolume {
    _musicVolume = MAX(0.0f, MIN(1.0f, musicVolume));
    [self applyThemeVolume];
}

- (void)setEffectsVolume:(float)effectsVolume {
    _effectsVolume = MAX(0.0f, MIN(1.0f, effectsVolume));
    // Live-apply to everything already sounding; new voices read the
    // property when they start. The satellite fade, if mid-flight,
    // keeps its ramp and restores to the new level when it ends.
    self.rollNode.volume = MIN(1.0f, 0.42f + 0.2f * MAX(1, self.rollLevel)) * _effectsVolume;
    for (AVAudioPlayer *player in @[self.shuttlePlayer ?: NSNull.null, self.rocketLaunchPlayer ?: NSNull.null,
                                    self.moonHitPlayer ?: NSNull.null, self.moonShortPlayer ?: NSNull.null,
                                    self.satellitePlayer ?: NSNull.null]) {
        if ([player isKindOfClass:AVAudioPlayer.class] && player.isPlaying) player.volume = _effectsVolume;
    }
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; [self shutdown]; }

- (void)prepare {
    if (self.ready || self.preparing) return;
    self.preparing = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    self.format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kSR channels:1 interleaved:NO];
    AVAudioFormat *fmt = self.format;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *b = [NSMutableDictionary dictionary];
        b[@"theme"] = RenderTheme(fmt, NO);
        b[@"bonusTheme"] = RenderTheme(fmt, YES);
        b[@"spin"] = RenderSpinStart(fmt);
        for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"stop%d", i]] = RenderReelStop(fmt, i);
        static const int scatterMidi[5] = { 81, 84, 86, 88, 91 };              // A5 C6 D6 E6 G6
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
    // the session. Without this the machine inherits the picker's Ambient
    // category and obeys the silent switch, unlike the other five machines.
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
    self.themeNode.volume = self.musicVolume;
    self.rollNode.volume = 0.55f * self.effectsVolume;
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
    [self.shuttlePlayer stop];
    self.shuttlePlayer = nil;
    [self.themePlayer stop];
    self.themePlayer = nil;
    self.shuttleDucking = NO; self.shuttlePausedByBackground = NO;
    [self.themeNode stop]; [self.rollNode stop];
    self.moonHitGeneration++;
    [self.moonHitPlayer stop];
    self.moonHitPlayer = nil;
    self.moonHitDucking = NO; self.moonHitPausedByBackground = NO;
    for (AVAudioPlayerNode *node in self.voices) [node stop];
    [self.engine stop];
    self.engine = nil; self.voices = nil; self.themeNode = nil; self.rollNode = nil;
    self.rocketLaunchGeneration++;
    [self.rocketLaunchPlayer stop];
    self.rocketLaunchPlayer = nil;
    self.rocketLaunchDucking = NO; self.rocketLaunchPausedByBackground = NO;
    self.moonShortGeneration++;
    [self.moonShortPlayer stop];
    self.moonShortPlayer = nil;
    self.moonShortDucking = NO; self.moonShortPausedByBackground = NO;
    self.satelliteGeneration++;
    [self.satellitePlayer stop];
    self.satellitePlayer = nil;
    self.satelliteDucking = NO; self.satellitePausedByBackground = NO;
}

- (void)setMuted:(BOOL)muted {
    _muted = muted;
    self.engine.mainMixerNode.outputVolume = muted ? 0 : 1;
    // The shuttle, rocket, moon and satellite recordings play through
    // their own
    // AVAudioPlayers, outside the engine mixer the mute switch silences,
    // so muting stops them outright rather than letting them ring on (and
    // unmuting never resumes them stale).
    if (muted && self.shuttlePlayer) {
        [self.shuttlePlayer pause];
        self.shuttlePlayer.currentTime = 0;
        self.shuttleDucking = NO; self.shuttlePausedByBackground = NO;
    }
    if (muted && self.moonHitPlayer) {
        self.moonHitGeneration++;
        [self.moonHitPlayer pause];
        self.moonHitPlayer.currentTime = 0;
        self.moonHitDucking = NO; self.moonHitPausedByBackground = NO;
    }
    if (muted && self.rocketLaunchPlayer) {
        self.rocketLaunchGeneration++;
        [self.rocketLaunchPlayer pause];
        self.rocketLaunchPlayer.currentTime = 0;
        self.rocketLaunchDucking = NO; self.rocketLaunchPausedByBackground = NO;
    }
    if (muted && self.moonShortPlayer) {
        self.moonShortGeneration++;
        [self.moonShortPlayer pause];
        self.moonShortPlayer.currentTime = 0;
        self.moonShortDucking = NO; self.moonShortPausedByBackground = NO;
    }
    if (muted && self.satellitePlayer) {
        self.satelliteGeneration++;
        [self.satellitePlayer pause];
        self.satellitePlayer.currentTime = 0;
        self.satellitePlayer.volume = self.effectsVolume;
        self.satelliteDucking = NO; self.satellitePausedByBackground = NO;
    }
    // The supplied music loops through its own AVAudioPlayer, outside
    // the engine mixer, so mute pauses it and unmute resumes it in place.
    if (muted) [self.themePlayer pause];
    else if (self.themeWanted && self.themePlayer && !self.themePausedByBackground) [self.themePlayer play];
    [self applyThemeVolume];
}

/// The theme sits at 0.80, ducked to 0.26 while the drum roll builds or
/// any supplied recording (shuttle, rocket, moon, satellite) plays.
- (void)applyThemeVolume {
    float volume = (self.ducked || self.shuttleDucking || self.rocketLaunchDucking || self.moonHitDucking || self.moonShortDucking || self.satelliteDucking) ? self.musicVolume * kStarlightMusicDuckFraction : self.musicVolume;
    self.themeNode.volume = volume;
    self.themePlayer.volume = volume;
}

- (void)playName:(NSString *)name volume:(float)volume {
    AVAudioPCMBuffer *buffer = self.buffers[name];
    if (!self.ready || !buffer || !self.engine.isRunning || !self.voices.count) return;
    AVAudioPlayerNode *node = self.voices[(NSUInteger)(self.voiceCursor++ % (NSInteger)self.voices.count)];
    node.volume = volume * self.effectsVolume;
    [node scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferInterrupts completionHandler:nil];
    [node play];
}

#pragma mark Music

// The Starlight music is the supplied recording (so_theme.mp3, base64
// parts in Resources/sounds, exactly as sent — untrimmed, original pitch
// and level), looping through its own AVAudioPlayer at the theme volume
// with the same ducking as before. Normal and bonus play the same track,
// so entering the bonus never restarts it. The synthesized loop remains
// only as a fallback if the parts are ever missing or undecodable.
- (AVAudioPlayer *)themePlayerLoaded {
    if (self.themePlayer) return self.themePlayer;
    AVAudioPlayer *player = [self suppliedPlayerForBaseName:@"so_theme.mp3" parts:21];
    if (!player) return nil;
    player.numberOfLoops = -1;
    self.themePlayer = player;
    return player;
}

- (void)startThemeBonus:(BOOL)bonus {
    self.themeWanted = YES; self.themeBonus = bonus;
    if (!self.ready) return;
    AVAudioPlayer *player = [self themePlayerLoaded];
    if (player) {
        [self.themeNode stop];
        [self applyThemeVolume];
        if (!self.muted && !player.isPlaying) [player play];
        return;
    }
    AVAudioPCMBuffer *buffer = self.buffers[bonus ? @"bonusTheme" : @"theme"];
    if (!buffer || !self.engine.isRunning) return;
    [self.themeNode stop];
    [self applyThemeVolume];
    [self.themeNode scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
    [self.themeNode play];
}

- (void)stopTheme { self.themeWanted = NO; [self.themeNode stop]; [self.themePlayer stop]; }
// The app's audio background mode (kept for music) would otherwise keep
// the slot theme looping on the lock screen. Pause the loops when the app
// backgrounds, and resume the theme on return if it is still wanted.
- (void)br_appDidEnterBackground:(NSNotification *)note {
    // The rocket launch pauses with the theme instead of playing on over
    // the lock screen, and picks up where it left off on return.
    self.rocketLaunchPausedByBackground = self.rocketLaunchPlayer.isPlaying;
    if (self.rocketLaunchPausedByBackground) [self.rocketLaunchPlayer pause];
    self.themePausedByBackground = self.themeWanted;
    [self.themeNode pause];
    [self.themePlayer pause];
    [self.rollNode pause];
    // The moon hit pauses with the theme instead of playing on over the
    // lock screen, and picks up where it left off on return.
    self.moonHitPausedByBackground = self.moonHitPlayer.isPlaying;
    if (self.moonHitPausedByBackground) [self.moonHitPlayer pause];
    // The launch pauses with the theme instead of playing on over the lock
    // screen, and picks up where it left off on return.
    self.shuttlePausedByBackground = self.shuttlePlayer.isPlaying;
    if (self.shuttlePausedByBackground) [self.shuttlePlayer pause];
    // The short moon and satellite recordings pause the same way and
    // pick up where they left off on return.
    self.moonShortPausedByBackground = self.moonShortPlayer.isPlaying;
    if (self.moonShortPausedByBackground) [self.moonShortPlayer pause];
    self.satellitePausedByBackground = self.satellitePlayer.isPlaying;
    if (self.satellitePausedByBackground) [self.satellitePlayer pause];
}
- (void)br_appDidBecomeActive:(NSNotification *)note {
    if (self.rocketLaunchPausedByBackground) {
        if (!self.muted && [self.rocketLaunchPlayer play]) {
            [self scheduleRocketLaunchEndCheck];
        } else {
            self.rocketLaunchDucking = NO;
            [self applyThemeVolume];
        }
    }
    self.rocketLaunchPausedByBackground = NO;
    if (self.themePausedByBackground && self.themeWanted && !self.muted) {
        if (self.themePlayer) [self.themePlayer play];
        else [self.themeNode play];
    }
    self.themePausedByBackground = NO;
    if (self.moonHitPausedByBackground) {
        if (!self.muted && [self.moonHitPlayer play]) {
            [self scheduleMoonHitEndCheck];
        } else {
            self.moonHitDucking = NO;
            [self applyThemeVolume];
        }
    }
    self.moonHitPausedByBackground = NO;
    if (self.shuttlePausedByBackground && !self.muted) [self.shuttlePlayer play];
    self.shuttlePausedByBackground = NO;
    if (self.moonShortPausedByBackground) {
        if (!self.muted && [self.moonShortPlayer play]) {
            [self scheduleMoonShortEndCheck];
        } else {
            self.moonShortDucking = NO;
            [self applyThemeVolume];
        }
    }
    self.moonShortPausedByBackground = NO;
    if (self.satellitePausedByBackground) {
        if (!self.muted && [self.satellitePlayer play]) {
            [self scheduleSatelliteFade];
            [self scheduleSatelliteEndCheck];
        } else {
            self.satelliteDucking = NO;
            [self applyThemeVolume];
        }
    }
    self.satellitePausedByBackground = NO;
}

- (void)duckTheme:(BOOL)duck {
    self.ducked = duck;
    [self applyThemeVolume];
}

#pragma mark Effects

- (void)playSpinStart { [self playName:@"spin" volume:0.7]; }
- (void)playReelStop:(NSInteger)reelIndex { [self playName:[NSString stringWithFormat:@"stop%ld", (long)MAX(0, MIN(4, reelIndex))] volume:0.28]; }
- (void)playScatterNoteAtIndex:(NSInteger)index { [self playName:[NSString stringWithFormat:@"scatter%ld", (long)MAX(0, MIN(4, index))] volume:0.4]; }

- (void)startDrumRollLevel:(NSInteger)level {
    level = MAX(1, MIN(3, level));
    AVAudioPCMBuffer *buffer = self.buffers[[NSString stringWithFormat:@"roll%ld", (long)level]];
    if (!self.ready || !buffer || !self.engine.isRunning) return;
    self.rollLevel = level;
    [self duckTheme:YES];
    [self.rollNode stop];
    self.rollNode.volume = MIN(1.0f, 0.42f + 0.2f * level) * self.effectsVolume;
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

/// One loader for every supplied recording: base64 text parts in
/// Resources/sounds (or the bundle root), decoded on first use exactly
/// as supplied, untrimmed and at the original pitch and level, played
/// at the effects level through the caller's own AVAudioPlayer so the shuttle,
/// rocket, moon and satellite recordings coexist and none stops
/// another. Returns nil if any part is missing or undecodable; the
/// caller decides on a fallback (only the shuttle has one).
- (AVAudioPlayer *)suppliedPlayerForBaseName:(NSString *)baseName parts:(NSInteger)parts {
    NSMutableString *b64 = [NSMutableString string];
    for (NSInteger part = 1; part <= parts; part++) {
        NSString *file = [NSString stringWithFormat:@"%@.b64.part%ld", baseName, (long)part];
        NSURL *partURL = [NSBundle.mainBundle URLForResource:file withExtension:nil subdirectory:@"sounds"]
            ?: [NSBundle.mainBundle URLForResource:file withExtension:nil];
        NSString *chunk = partURL ? [NSString stringWithContentsOfURL:partURL
            encoding:NSUTF8StringEncoding error:nil] : nil;
        if (!chunk) return nil;
        [b64 appendString:chunk];
    }
    NSData *data = [[NSData alloc] initWithBase64EncodedString:b64
        options:NSDataBase64DecodingIgnoreUnknownCharacters];
    AVAudioPlayer *player = data ? [[AVAudioPlayer alloc] initWithData:data error:nil] : nil;
    if (!player) return nil;
    player.numberOfLoops = 0;
    player.volume = self.effectsVolume;
    [player prepareToPlay];
    return player;
}

// The supplied shuttle-launch recording has no bundled audio file, so it
// rides as base64 text in two parts (so_shuttle_launch.mp3.b64.part1/2,
// the sample exactly as sent, untrimmed and at its original pitch and
// level) and decodes here on first use, like Diamond Deep's supplied
// samples. It plays through its own AVAudioPlayer, so the mute switch,
// backgrounding and shutdown above all stop it explicitly.
- (AVAudioPlayer *)shuttlePlayerLoaded {
    if (self.shuttlePlayer) return self.shuttlePlayer;
    AVAudioPlayer *player = [self suppliedPlayerForBaseName:@"so_shuttle_launch.mp3" parts:2];
    if (!player) return nil;
    player.delegate = self;
    self.shuttlePlayer = player;
    return player;
}

- (void)playBonusLaunch {
    if (self.muted) return;
    AVAudioPlayer *player = [self shuttlePlayerLoaded];
    if (!player) { [self playBonusFanfare]; return; }
    self.shuttlePausedByBackground = NO;
    self.shuttleDucking = YES;
    [self applyThemeVolume];
    // A retrigger over a launch still playing restarts it from the top
    // instead of layering a second one over itself.
    player.currentTime = 0;
    if (![player play]) {
        self.shuttleDucking = NO;
        [self applyThemeVolume];
        [self playBonusFanfare];
    }
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (player != self.shuttlePlayer) return;
    (void)flag;
    self.shuttleDucking = NO;
    self.shuttlePausedByBackground = NO;
    [self applyThemeVolume];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    if (player != self.shuttlePlayer) return;
    (void)error;
    self.shuttleDucking = NO;
    self.shuttlePausedByBackground = NO;
    [self applyThemeVolume];
}
- (void)playAlarmCelebration { [self playName:@"alarm" volume:1.0]; }
- (void)playNearMissSigh { [self playName:@"nearMiss" volume:0.7]; }

// The supplied rocket-launch recording has no bundled audio file, so it
// rides as base64 text in three parts (so_rocket_launch.mp3.b64.part1/2/3,
// the recording exactly as supplied, untrimmed and at its original pitch
// and level) and decodes here on first use, like Diamond Deep's supplied
// samples. It plays through its own AVAudioPlayer, so the mute switch,
// backgrounding and shutdown above all stop it explicitly. There is no
// synthesized fallback: this layers over the fanfare and win sounds, so
// if it is ever missing those still carry the win on their own.
- (AVAudioPlayer *)rocketLaunchPlayerLoaded {
    if (self.rocketLaunchPlayer) return self.rocketLaunchPlayer;
    AVAudioPlayer *player = [self suppliedPlayerForBaseName:@"so_rocket_launch.mp3" parts:3];
    if (!player) return nil;
    self.rocketLaunchPlayer = player;
    return player;
}

/// The rocket player gets no delegate (the shuttle's delegate methods
/// ignore it): the end of the recording is found by checking back when
/// it should be over. The generation guards the check
/// against a retrigger, a mute or a shutdown landing in between, and a
/// player still playing at check time (paused by an interruption, say)
/// simply checks again instead of unducking early.
- (void)scheduleRocketLaunchEndCheck {
    AVAudioPlayer *player = self.rocketLaunchPlayer;
    if (!player) return;
    NSUInteger generation = self.rocketLaunchGeneration;
    NSTimeInterval remaining = MAX(0.05, player.duration - player.currentTime + 0.05);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || generation != self.rocketLaunchGeneration) return;
        if (self.muted || self.rocketLaunchPausedByBackground) return;
        if (self.rocketLaunchPlayer.isPlaying) { [self scheduleRocketLaunchEndCheck]; return; }
        self.rocketLaunchDucking = NO;
        [self applyThemeVolume];
    });
}

- (void)playRocketLaunch {
    if (self.muted) return;
    AVAudioPlayer *player = [self rocketLaunchPlayerLoaded];
    if (!player) return;
    self.rocketLaunchGeneration++;
    self.rocketLaunchPausedByBackground = NO;
    self.rocketLaunchDucking = YES;
    [self applyThemeVolume];
    // A rocket win over one still playing (the next spin landed rockets
    // on a payline again) restarts it from the top instead of layering a
    // second one over itself. A spin with no rocket win leaves it
    // playing: free spins start themselves a couple of seconds after a
    // win, and cutting the 12-second recording there would truncate it
    // every time.
    player.currentTime = 0;
    if ([player play]) {
        [self scheduleRocketLaunchEndCheck];
    } else {
        self.rocketLaunchDucking = NO;
        [self applyThemeVolume];
    }
}

- (void)playWinForPayoutRatio:(double)ratio {
    if (ratio <= 0) return;
    [self playName:(ratio >= 25 ? @"winBig" : ratio >= 6 ? @"winMedium" : @"winSmall") volume:0.85];
}

// The supplied moon-hit recording has no bundled audio file, so it rides
// as base64 text in three parts (so_moon_hit.mp3.b64.part1/2/3, the
// recording exactly as supplied, untrimmed and at its original pitch and
// level) and decodes here on first use, like Diamond Deep's supplied
// samples. It plays through its own AVAudioPlayer, so the mute switch,
// backgrounding and shutdown above all stop it explicitly. There is no
// synthesized fallback: this layers over the fanfare and win sounds, so
// if it is ever missing those still carry the win on their own.
- (AVAudioPlayer *)moonHitPlayerLoaded {
    if (self.moonHitPlayer) return self.moonHitPlayer;
    AVAudioPlayer *player = [self suppliedPlayerForBaseName:@"so_moon_hit.mp3" parts:3];
    if (!player) return nil;
    self.moonHitPlayer = player;
    return player;
}

/// No AVAudioPlayerDelegate here: the end of the recording is found by
/// checking back when it should be over. The generation guards the check
/// against a retrigger, a mute or a shutdown landing in between, and a
/// player still playing at check time (paused by an interruption, say)
/// simply checks again instead of unducking early.
- (void)scheduleMoonHitEndCheck {
    AVAudioPlayer *player = self.moonHitPlayer;
    if (!player) return;
    NSUInteger generation = self.moonHitGeneration;
    NSTimeInterval remaining = MAX(0.05, player.duration - player.currentTime + 0.05);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || generation != self.moonHitGeneration) return;
        if (self.muted || self.moonHitPausedByBackground) return;
        if (self.moonHitPlayer.isPlaying) { [self scheduleMoonHitEndCheck]; return; }
        self.moonHitDucking = NO;
        [self applyThemeVolume];
    });
}

- (void)playMoonHit {
    if (self.muted) return;
    AVAudioPlayer *player = [self moonHitPlayerLoaded];
    if (!player) return;
    self.moonHitGeneration++;
    self.moonHitPausedByBackground = NO;
    self.moonHitDucking = YES;
    [self applyThemeVolume];
    // A moon hit over one still playing (the next spin landed four or
    // five moons again) restarts it from the top instead of layering a
    // second one over itself. A spin with no moon hit leaves it playing:
    // free spins start themselves a couple of seconds after a win, and
    // cutting the recording there would truncate it every time.
    player.currentTime = 0;
    if ([player play]) {
        [self scheduleMoonHitEndCheck];
    } else {
        self.moonHitDucking = NO;
        [self applyThemeVolume];
    }
}

// The supplied short moon recording ("one small step") rides as base64
// text in one part (so_moon_short.m4a.b64.part1, the AAC recording
// exactly as supplied, untrimmed and at its original pitch and level)
// and decodes on first use through the shared loader above. Its own
// player means it never cuts off the long moon, rocket, shuttle or
// satellite recordings, and none of them cuts it off. No synthesized
// fallback: it layers over the win sounds.
- (AVAudioPlayer *)moonShortPlayerLoaded {
    if (self.moonShortPlayer) return self.moonShortPlayer;
    AVAudioPlayer *player = [self suppliedPlayerForBaseName:@"so_moon_short.m4a" parts:1];
    if (!player) return nil;
    self.moonShortPlayer = player;
    return player;
}

/// End found by checking back when it should be over, like the long
/// moon recording; the generation guards against a retrigger, a mute
/// or a shutdown landing in between.
- (void)scheduleMoonShortEndCheck {
    AVAudioPlayer *player = self.moonShortPlayer;
    if (!player) return;
    NSUInteger generation = self.moonShortGeneration;
    NSTimeInterval remaining = MAX(0.05, player.duration - player.currentTime + 0.05);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || generation != self.moonShortGeneration) return;
        if (self.muted || self.moonShortPausedByBackground) return;
        if (self.moonShortPlayer.isPlaying) { [self scheduleMoonShortEndCheck]; return; }
        self.moonShortDucking = NO;
        [self applyThemeVolume];
    });
}

- (void)playMoonShort {
    if (self.muted) return;
    AVAudioPlayer *player = [self moonShortPlayerLoaded];
    if (!player) return;
    self.moonShortGeneration++;
    self.moonShortPausedByBackground = NO;
    self.moonShortDucking = YES;
    [self applyThemeVolume];
    // A short moon over one still playing restarts it from the top
    // instead of layering a second one over itself. A spin with no
    // moon line leaves it playing, and a five-moon spin plays the long
    // recording over whatever is left of this one.
    player.currentTime = 0;
    if ([player play]) {
        [self scheduleMoonShortEndCheck];
    } else {
        self.moonShortDucking = NO;
        [self applyThemeVolume];
    }
}

// The supplied satellite radio recording rides as base64 text in two
// parts (so_satellite_radio.mp3.b64.part1/2, exactly as supplied,
// untrimmed and at its original pitch and level) and decodes on first
// use through the shared loader above. Its own player means it
// coexists with the rocket, moon and shuttle recordings: none of
// them stops another, only a satellite retrigger restarts this one.
// No synthesized fallback: it layers over the win sounds.
- (AVAudioPlayer *)satellitePlayerLoaded {
    if (self.satellitePlayer) return self.satellitePlayer;
    AVAudioPlayer *player = [self suppliedPlayerForBaseName:@"so_satellite_radio.mp3" parts:2];
    if (!player) return nil;
    self.satellitePlayer = player;
    return player;
}

/// Where this play of the satellite recording stops: the trim for the
/// longest satellite line (3, 4 or 5 seconds), never past the end of
/// the recording itself.
- (NSTimeInterval)satelliteStopTime {
    AVAudioPlayer *player = self.satellitePlayer;
    if (!player) return 0;
    NSTimeInterval stop = self.satellitePlayDuration > 0 ? self.satellitePlayDuration : player.duration;
    return MIN(stop, player.duration);
}

/// Fades the satellite recording out over the last half second before
/// its trim point, so a three-, four- or five-second play ends on a
/// fade instead of a chop. The generation guards against a retrigger,
/// a mute or a shutdown landing in between; a background pause inside
/// the fade window reschedules this on return with whatever fade time
/// is left.
- (void)scheduleSatelliteFade {
    AVAudioPlayer *player = self.satellitePlayer;
    if (!player) return;
    NSUInteger generation = self.satelliteGeneration;
    NSTimeInterval stop = [self satelliteStopTime];
    NSTimeInterval delay = MAX(0, stop - 0.5 - player.currentTime);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || generation != self.satelliteGeneration) return;
        if (self.muted || self.satellitePausedByBackground) return;
        AVAudioPlayer *fading = self.satellitePlayer;
        if (!fading.isPlaying) return;
        NSTimeInterval fade = MIN(0.5, MAX(0.05, [self satelliteStopTime] - fading.currentTime));
        [fading setVolume:0 fadeDuration:fade];
    });
}

/// End found by checking back when the trim should be over; the
/// generation guards against a retrigger, a mute or a shutdown
/// landing in between. Reaching the trim stops the player and
/// restores full volume for the next play.
- (void)scheduleSatelliteEndCheck {
    AVAudioPlayer *player = self.satellitePlayer;
    if (!player) return;
    NSUInteger generation = self.satelliteGeneration;
    NSTimeInterval remaining = MAX(0.05, [self satelliteStopTime] - player.currentTime + 0.05);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || generation != self.satelliteGeneration) return;
        if (self.muted || self.satellitePausedByBackground) return;
        AVAudioPlayer *ending = self.satellitePlayer;
        if (ending.isPlaying && ending.currentTime < [self satelliteStopTime] - 0.05) {
            [self scheduleSatelliteEndCheck];
            return;
        }
        [ending stop];
        ending.currentTime = 0;
        ending.volume = self.effectsVolume;
        self.satelliteDucking = NO;
        [self applyThemeVolume];
    });
}

- (void)playSatelliteRadioForMatches:(NSInteger)matches {
    if (self.muted || matches < 3) return;
    AVAudioPlayer *player = [self satellitePlayerLoaded];
    if (!player) return;
    // Three satellites hear three seconds of the recording, four hear
    // four, and five hear five, each fading out over its last half
    // second. The recording itself is untouched, exactly as supplied.
    self.satellitePlayDuration = (NSTimeInterval)MIN(5, matches);
    self.satelliteGeneration++;
    self.satellitePausedByBackground = NO;
    self.satelliteDucking = YES;
    [self applyThemeVolume];
    // A satellite win over one still playing restarts it from the top
    // instead of layering a second one over itself. A spin with no
    // satellite line leaves it playing.
    player.currentTime = 0;
    player.volume = self.effectsVolume;
    if ([player play]) {
        [self scheduleSatelliteFade];
        [self scheduleSatelliteEndCheck];
    } else {
        self.satelliteDucking = NO;
        [self applyThemeVolume];
    }
}

- (void)playCardFlip { [self playName:@"flip" volume:0.8]; }
- (void)playCardPick { [self playName:@"pick" volume:0.9]; }
- (void)playMultiplierReveal:(NSInteger)multiplier {
    [self playName:(multiplier >= 5 ? @"reveal5" : multiplier == 3 ? @"reveal3" : @"reveal2") volume:1.0];
}

@end
