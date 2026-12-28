// BRPenguinParadeAudio.m
// EZCompleteUI — Penguin Parade 

#import "BRPenguinParadeAudio.h"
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

/// The scatter stab ships as .b64 text like the Safari animal calls
/// (binaries cannot ride the repo's text push). Decode it once to caches
/// and build one player per scatter step so successive hits can overlap;
/// each player's rate is set from the pentatonic scale at play time.
static NSArray<AVAudioPlayer *> *LoadScatterStabPlayers(NSString *base) {
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *b64Path = [bundle pathForResource:base ofType:@"b64" inDirectory:@"sounds"]
        ?: [bundle pathForResource:base ofType:@"b64"];
    NSData *encoded = b64Path ? [NSData dataWithContentsOfFile:b64Path] : nil;
    NSData *mp3 = encoded ? [[NSData alloc] initWithBase64EncodedData:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
    if (!mp3.length) return nil;
    NSString *cacheDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *outPath = [cacheDir stringByAppendingPathComponent:[base stringByAppendingString:@".mp3"]];
    if (![mp3 writeToFile:outPath atomically:YES]) return nil;
    NSURL *url = [NSURL fileURLWithPath:outPath];
    NSMutableArray<AVAudioPlayer *> *players = [NSMutableArray arrayWithCapacity:5];
    for (int i = 0; i < 5; i++) {
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
        if (!player) return nil;
        player.enableRate = YES;
        [player prepareToPlay];
        [players addObject:player];
    }
    return players;
}

#pragma mark - Composition

typedef struct { double pos; int midi; double dur; } NoteEv;

// Bouncy 8-bar waddle in C major pentatonic (C D E G A). Positions are eighth notes.
static const NoteEv kMelody[] = {
    {0,72,1},{1,76,1},{2,79,1},{3,76,1},{4,72,2},{6,74,1},{7,76,1},
    {8,79,1},{9,81,1},{10,79,1},{11,76,1},{12,74,2},{14,72,1},{15,74,1},
    {16,76,1},{17,79,1},{18,84,2},{20,81,1},{21,79,1},{22,76,2},
    {24,74,1},{25,76,1},{26,74,1},{27,72,1},{28,67,4},
    {32,72,1},{33,76,1},{34,79,1},{35,76,1},{36,72,2},{38,74,1},{39,76,1},
    {40,81,1},{41,84,1},{42,81,1},{43,79,1},{44,76,2},{46,79,1},{47,81,1},
    {48,84,2},{50,81,1},{51,79,1},{52,76,2},{54,74,1},{55,72,1},
    {56,67,2},{58,69,1},{59,71,1},{60,72,3}
};
static const NoteEv kGrace[] = { {1.7,74,0.3}, {17.7,81,0.3}, {33.7,74,0.3}, {49.7,79,0.3} };
static const NoteEv kFlute[] = { {28,79,4}, {44,84,2}, {60,76,3} };
static const int kBassRoot[8] = { 36, 36, 43, 41, 36, 45, 43, 36 };

static AVAudioPCMBuffer *RenderTheme(AVAudioFormat *fmt, BOOL bonus) {
    double bpm = bonus ? 142.0 : 108.0;
    int transpose = bonus ? 2 : 0;
    double eighth = 60.0 / bpm / 2.0;
    NSInteger loopFrames = (NSInteger)(64 * eighth * kSR);
    BRTrack t = TrackMake(64 * eighth + 2.5);

    for (size_t i = 0; i < sizeof(kMelody) / sizeof(kMelody[0]); i++) {
        NoteEv e = kMelody[i];
        double accent = ((int)e.pos % 4 == 0) ? 1.0 : 0.8;
        double f = MidiHz(e.midi + transpose);
        AddBell(&t, e.pos * eighth, f, 0.16 * accent, 0.55);         // music-box sparkle
        AddPluck(&t, e.pos * eighth, f, 0.22 * accent, 0.3, 5, 0.6);
    }
    for (size_t i = 0; i < sizeof(kGrace) / sizeof(kGrace[0]); i++)
        AddPluck(&t, kGrace[i].pos * eighth, MidiHz(kGrace[i].midi + transpose), 0.14, 0.18, 4, 0.2);
    for (size_t i = 0; i < sizeof(kFlute) / sizeof(kFlute[0]); i++)
        AddFlute(&t, kFlute[i].pos * eighth, MidiHz(kFlute[i].midi + transpose), 0.1, kFlute[i].dur * eighth);

    for (int bar = 0; bar < 8; bar++) {
        double b0 = bar * 8;
        double root = MidiHz(kBassRoot[bar] + transpose);
        // Waddling bass: low, high, low, high.
        for (int k = 0; k < 4; k++)
            AddPluck(&t, (b0 + k * 2) * eighth, (k % 2) ? root * 1.5 : root, (k % 2) ? 0.26 : 0.5, 0.28, 3, 0.5);
        AddTom(&t, b0 * eighth, 70, 0.55, 0.2);
        AddTom(&t, (b0 + 4) * eighth, 70, 0.45, 0.18);
        AddWood(&t, (b0 + 2) * eighth, 1200, 0.22);
        AddWood(&t, (b0 + 6) * eighth, 1500, 0.2);
        if (bonus) for (int k = 1; k < 8; k += 2) AddNoise(&t, (b0 + k) * eighth, 0.04, 0.07, 0.01, 0.3);
        if (bar % 4 == 0) AddBell(&t, b0 * eighth, MidiHz(96 + transpose), 0.06, 1.2);
    }
    AddEcho(&t, 0.17, 0.2f);
    FoldTail(&t, loopFrames);
    Normalize(&t, 0.85f);
    return BufferFromTrack(&t, fmt, loopFrames);
}

// A separate minor-key loop with a low motor pulse, hammer strikes, and steam.
static AVAudioPCMBuffer *RenderFoundryTheme(AVAudioFormat *fmt, BOOL bonus) {
    double beat = 60.0 / (bonus ? 132.0 : 98.0);
    double length = 16.0 * beat;
    NSInteger frames = (NSInteger)(length * kSR);
    BRTrack t = TrackMake(length + 1.8);
    static const int roots[] = { 38, 38, 34, 36 };
    static const int riff[] = { 0, 7, 3, 10, 7, 3, 12, 10 };
    for (int i = 0; i < 16; i++) {
        double at = i * beat;
        int root = roots[i / 4];
        AddPluck(&t, at, MidiHz(root), 0.44, 0.27, 7, 0.55);
        AddTom(&t, at, (i % 2) ? 58 : 47, i % 2 ? 0.32 : 0.56, 0.23);
        AddBell(&t, at + beat * 0.5, MidiHz(root + 24 + riff[i % 8]), 0.17, 0.24);
        if (i % 2) {
            AddWood(&t, at, 970, 0.29);
            AddNoise(&t, at, 0.13, 0.24, 0.036, 0.34);
        }
        if (bonus) AddPluck(&t, at + beat * 0.75, MidiHz(root + 12 + riff[i % 8]), 0.25, 0.16, 8, 0.28);
        if (i % 4 == 3) AddWhoosh(&t, at + beat * 0.55, beat * 0.42, 0.12);
    }
    AddEcho(&t, beat * 0.75, 0.17f);
    FoldTail(&t, frames);
    Normalize(&t, 0.80f);
    return BufferFromTrack(&t, fmt, frames);
}

// Dry iron strikes: clamp, press, spark, and short steam release.
static AVAudioPCMBuffer *RenderFoundryImpact(AVAudioFormat *fmt, double hz, double body, double steam) {
    BRTrack t = TrackMake(MAX(0.4, steam + 0.15));
    AddTom(&t, 0, hz * 0.42, 0.55, 0.16);
    AddWood(&t, 0, hz * 4.1, 0.37);
    AddBell(&t, 0.018, hz, 0.55, body);
    AddNoise(&t, 0, 0.11, 0.32, 0.018, 0.26);
    if (steam > 0) AddWhoosh(&t, 0.038, steam, 0.28);
    Normalize(&t, 0.78f);
    return BufferFromTrack(&t, fmt, t.frames);
}

#pragma mark - Effects

static AVAudioPCMBuffer *RenderSpinStart(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(0.6);
    AddWhoosh(&t, 0, 0.5, 0.55);
    AddTom(&t, 0, 88, 0.6, 0.22);
    AddWood(&t, 0.02, 1200, 0.3);
    Normalize(&t, 0.8f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderReelStop(AVAudioFormat *fmt, int index) {
    BRTrack t = TrackMake(0.25);
    AddWood(&t, 0, 620 + index * 45, 0.8);
    AddTom(&t, 0, 95, 0.7, 0.14);
    Normalize(&t, 0.75f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderScatterNote(AVAudioFormat *fmt, double freq) {
    BRTrack t = TrackMake(2.2);
    AddBell(&t, 0, freq, 0.7, 0.8);
    AddBell(&t, 0.0, freq * 2.0, 0.22, 0.5);                                   // octave shimmer
    AddPluck(&t, 0, freq * 0.5, 0.3, 0.3, 5, 0.6);                             // warm body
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
    static const int run[] = { 62, 64, 66, 69, 71, 74, 76, 78, 81, 83 };
    for (int i = 0; i < 10; i++) AddPluck(&t, i * 0.075, MidiHz(run[i]), 0.42, 0.5, 9, 1.0);
    double hit = 0.85;
    for (int n = 0; n < 3; n++) {
        static const int chord[3] = { 74, 78, 81 };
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
    static const int bellMidi[6] = { 84, 86, 88, 91, 93, 96 };                 // C6 D6 E6 G6 A6 C7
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
    static const int notes[3] = { 81, 78, 74 };
    for (int i = 0; i < 3; i++) AddPluck(&t, i * 0.2, MidiHz(notes[i]), 0.38, 0.35, 7, 0.9);
    AddTom(&t, 0.55, 80, 0.4, 0.3);
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Pentatonic arpeggio; `count` plucks climbing a major pentatonic scale.
static AVAudioPCMBuffer *RenderWin(AVAudioFormat *fmt, int count, BOOL gong) {
    static const int degrees[14] = { 74, 76, 78, 81, 83, 86, 88, 90, 93, 95, 98, 100, 102, 105 };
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

/// A comic penguin honk: two quick reedy blasts with a downward slide.
static AVAudioPCMBuffer *RenderHonk(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(0.7);
    for (int h = 0; h < 2; h++) {
        double start = h * 0.2, dur = 0.16, f0 = 420.0 - h * 40.0, phase = 0, lp = 0;
        for (NSInteger i = 0; i < (NSInteger)(dur * kSR); i++) {
            double u = (double)i / (dur * kSR);
            double f = f0 * (1.0 - 0.25 * u);
            phase += 2 * M_PI * f / kSR;
            double env = (u < 0.08 ? u / 0.08 : 1.0 - (u - 0.08) / 0.92);
            double v = sin(phase) + 0.6 * sin(2 * phase) + 0.45 * sin(3 * phase) + 0.3 * sin(5 * phase);
            lp += 0.45 * (v - lp);
            NSInteger idx = (NSInteger)(start * kSR) + i;
            if (idx < t.frames) t.data[idx] += (float)(lp * env * 0.4);
        }
    }
    Normalize(&t, 0.75f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Egg wobbling: soft knocks that speed up.
static AVAudioPCMBuffer *RenderEggWobble(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(0.9);
    double times[5] = { 0, 0.22, 0.4, 0.54, 0.65 };
    for (int i = 0; i < 5; i++) { AddWood(&t, times[i], 520 + i * 40, 0.5); AddTom(&t, times[i], 150, 0.25, 0.08); }
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Shell cracking: tiny noise ticks and a glassy click.
static AVAudioPCMBuffer *RenderEggCrack(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(0.7);
    for (int i = 0; i < 6; i++) AddNoise(&t, i * 0.045, 0.02, 0.5, 0.006, 0.7);
    AddWood(&t, 0.02, 2100, 0.4);
    AddBell(&t, 0.28, MidiHz(100), 0.15, 0.3);
    Normalize(&t, 0.75f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Hatchling chirp: two rising squeaks, then a sparkle.
static AVAudioPCMBuffer *RenderChirp(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.0);
    for (int h = 0; h < 2; h++) {
        double start = 0.05 + h * 0.17, dur = 0.12, phase = 0;
        for (NSInteger i = 0; i < (NSInteger)(dur * kSR); i++) {
            double u = (double)i / (dur * kSR);
            phase += 2 * M_PI * (1500.0 + 900.0 * u + h * 250.0) / kSR;
            double env = sin(M_PI * u);
            NSInteger idx = (NSInteger)(start * kSR) + i;
            if (idx < t.frames) t.data[idx] += (float)((sin(phase) + 0.3 * sin(2 * phase)) * env * 0.4);
        }
    }
    AddBell(&t, 0.4, MidiHz(96), 0.3, 0.5);
    AddBell(&t, 0.5, MidiHz(103), 0.22, 0.5);
    Normalize(&t, 0.75f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Egg-to-meter whoosh: a swept noise rush with a rising whistle. `pitch` 0-4
/// nudges each successive egg a little higher.
static AVAudioPCMBuffer *RenderMeterWhoosh(AVAudioFormat *fmt, int pitch) {
    BRTrack t = TrackMake(0.6);
    NSInteger n = (NSInteger)(0.5 * kSR);
    double lp = 0, phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        double env = sin(M_PI * pow(u, 0.7));
        double alpha = 0.04 + 0.5 * u;                       // filter opens as it flies
        lp += alpha * ((double)NoiseNext(&t.noise) - lp);
        phase += 2 * M_PI * (500.0 + 1500.0 * u * u) * (1.0 + 0.06 * pitch) / kSR;
        t.data[i] += (float)((lp * 1.6 + sin(phase) * 0.18) * env);
    }
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Meter full: a rising, pulsing charge-up (1.4 s).
static AVAudioPCMBuffer *RenderMeterCharge(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.5);
    NSInteger n = (NSInteger)(1.4 * kSR);
    double phase = 0, phase2 = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        double f = 180.0 * pow(8.0, u);                      // 180 Hz -> ~1.4 kHz
        phase += 2 * M_PI * f / kSR;
        phase2 += 2 * M_PI * f * 1.5 / kSR;
        double trem = 0.6 + 0.4 * sin(2 * M_PI * (6.0 + 18.0 * u) * (double)i / kSR);
        t.data[i] += (float)((sin(phase) + 0.5 * sin(phase2)) * (0.15 + 0.85 * u) * trem * 0.5);
    }
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Meter explosion: sub drop, noise burst, then a glittering bell cascade.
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
    for (int i = 0; i < 14; i++) AddBell(&t, 1.2 + i * 0.12, MidiHz(96 + (int[]){0,2,4,7,9}[i % 5]), 0.07, 0.8);
    AddEcho(&t, 0.21, 0.28f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderReveal(AVAudioFormat *fmt, int bells) {
    BRTrack t = TrackMake(bells * 0.14 + 2.6);
    static const int notes[5] = { 84, 88, 91, 93, 96 };
    for (int i = 0; i < bells; i++) AddBell(&t, i * 0.14, MidiHz(notes[i]), 0.55, 0.7);
    if (bells >= 5) {
        AddGong(&t, bells * 0.14, 196, 0.8, 2.0);
        for (int i = 0; i < 8; i++) AddPluck(&t, 0.7 + i * 0.06, MidiHz(72 + (int[]){0,2,4,7,9,12,14,16}[i]), 0.3, 0.5, 8, 0.8);
    }
    AddEcho(&t, 0.16, 0.25f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

#pragma mark - Player

@interface BRPenguinParadeAudio () <AVAudioPlayerDelegate>
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioFormat *format;
@property (nonatomic, strong) NSArray<AVAudioPlayerNode *> *voices;
@property (nonatomic, strong) AVAudioPlayerNode *themeNode, *rollNode;
@property (nonatomic, strong) NSDictionary<NSString *, AVAudioPCMBuffer *> *buffers;
@property (nonatomic, strong) NSArray<AVAudioPlayer *> *scatterPlayers;
/// One slot per theme track: an AVAudioPlayer once that track is
/// cached and loaded, NSNull until then.
@property (nonatomic, strong) NSMutableArray *themeTrackPlayers;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *themeTrackLoadingIndexes;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSURLSessionDownloadTask *> *themeTrackTasks;
/// The track this entry started on (or switched to at a loop end);
/// -1 until the entry choice is made.
@property (nonatomic) NSInteger themeTrackIndex;
@property (nonatomic) BOOL themeTrackChosen;
@property (nonatomic) NSInteger voiceCursor;
@property (nonatomic) BOOL ready, preparing, themeWanted, themeBonus, ducked, themePausedByBackground;
@property (nonatomic) NSInteger rollLevel;
@property (nonatomic) BOOL foundrySound;
@end

@implementation BRPenguinParadeAudio

- (instancetype)init {
    self = [super init];
    if (self) {
        _musicEnabled = YES;
        _soundEffectsEnabled = YES;
        _themeTrackIndex = -1;
    }
    return self;
}

- (instancetype)initForMidnightFoundry {
    self = [self init];
    if (self) _foundrySound = YES;
    return self;
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; [self shutdown]; }

- (void)prepare {
    if (self.ready || self.preparing) return;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_soundSettingChanged:) name:BRSlotSoundSettingChangedNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_appDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    self.muted = !BRSlotSoundEnabled();
    // The recorded theme can start playing before buildEngine runs;
    // set the session category first so it never plays under the
    // SoloAmbient default (silent switch / interrupting other audio).
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    [self prepareThemeTracksIfNeeded];
    self.preparing = YES;
    self.format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kSR channels:1 interleaved:NO];
    AVAudioFormat *fmt = self.format;
    BOOL foundry = self.foundrySound;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *b = [NSMutableDictionary dictionary];
        NSArray<AVAudioPlayer *> *scatterPlayers = foundry ? nil : LoadScatterStabPlayers(@"pg-scatter-stab");
        b[@"theme"] = foundry ? RenderFoundryTheme(fmt, NO) : RenderTheme(fmt, NO);
        b[@"bonusTheme"] = foundry ? RenderFoundryTheme(fmt, YES) : RenderTheme(fmt, YES);
        b[@"spin"] = foundry ? RenderFoundryImpact(fmt, 172, 0.19, 0.46) : RenderSpinStart(fmt);
        for (int i = 0; i < 5; i++) {
            b[[NSString stringWithFormat:@"stop%d", i]] = foundry ? RenderFoundryImpact(fmt, 148 + 16 * i, 0.13, 0) : RenderReelStop(fmt, i);
        }
        static const int scatterMidi[5] = { 84, 86, 88, 91, 93 };
        static const int foundryMidi[5] = { 62, 65, 67, 69, 72 };
        for (int i = 0; i < 5; i++) {
            b[[NSString stringWithFormat:@"scatter%d", i]] = foundry
                ? RenderFoundryImpact(fmt, MidiHz(foundryMidi[i]), 0.34, 0.10)
                : RenderScatterNote(fmt, MidiHz(scatterMidi[i]));
        }
        static const int rolls[3] = { 14, 20, 28 };
        for (int i = 0; i < 3; i++) b[[NSString stringWithFormat:@"roll%d", i + 1]] = RenderDrumRoll(fmt, rolls[i]);
        b[@"crash"] = RenderCrash(fmt);
        b[@"fanfare"] = RenderFanfare(fmt);
        b[@"alarm"] = RenderAlarm(fmt);
        b[@"nearMiss"] = RenderNearMiss(fmt);
        b[@"winSmall"] = RenderWin(fmt, 4, NO);
        b[@"winMedium"] = RenderWin(fmt, 8, YES);
        b[@"winBig"] = RenderWin(fmt, 14, YES);
        for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"whoosh%d", i]] = RenderMeterWhoosh(fmt, i);
        b[@"charge"] = RenderMeterCharge(fmt);
        b[@"boom"] = RenderMeterBoom(fmt);
        b[@"honk"] = foundry ? RenderFoundryImpact(fmt, 230, 0.14, 0.12) : RenderHonk(fmt);
        b[@"wobble"] = foundry ? RenderFoundryImpact(fmt, 128, 0.24, 0.34) : RenderEggWobble(fmt);
        b[@"crack"] = foundry ? RenderFoundryImpact(fmt, 510, 0.11, 0.15) : RenderEggCrack(fmt);
        b[@"chirp"] = foundry ? RenderFoundryImpact(fmt, 680, 0.38, 0.10) : RenderChirp(fmt);
        b[@"reveal2"] = RenderReveal(fmt, 2);
        b[@"reveal3"] = RenderReveal(fmt, 3);
        b[@"reveal5"] = RenderReveal(fmt, 5);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || !self.preparing) return;
            self.buffers = b;
            self.scatterPlayers = scatterPlayers;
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
    // the session. PG never set a category, so on a fresh launch it ran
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
    for (NSURLSessionDownloadTask *task in self.themeTrackTasks.allValues) [task cancel];
    self.themeTrackTasks = nil; self.themeTrackLoadingIndexes = nil;
    [self.themeNode stop]; [self.rollNode stop];
    for (id player in self.themeTrackPlayers) if ([player isKindOfClass:AVAudioPlayer.class]) [player stop];
    for (AVAudioPlayer *player in self.scatterPlayers) [player stop];
    for (AVAudioPlayerNode *node in self.voices) [node stop];
    [self.engine stop];
    self.engine = nil; self.voices = nil; self.themeNode = nil; self.rollNode = nil; self.scatterPlayers = nil; self.themeTrackPlayers = nil;
    // The next prepare is a new entry, so it picks the other track.
    self.themeTrackChosen = NO; self.themeTrackIndex = -1;
}

- (void)setMuted:(BOOL)muted {
    _muted = muted;
    self.engine.mainMixerNode.outputVolume = muted ? 0 : 1;
    if (muted) {
        for (AVAudioPlayer *player in self.scatterPlayers) [player stop];
        [[self currentThemeTrackPlayer] pause];
    } else if (self.musicEnabled && self.themeWanted && !self.themePausedByBackground &&
               [self currentThemeTrackPlayer] && ![self currentThemeTrackPlayer].isPlaying) {
        // Unmuting must resume the recorded theme; pausing it on mute
        // otherwise silences it until the next startThemeBonus:.
        [[self currentThemeTrackPlayer] play];
    }
}

- (void)setMusicEnabled:(BOOL)musicEnabled {
    if (_musicEnabled == musicEnabled) return;
    _musicEnabled = musicEnabled;
    if (!musicEnabled) {
        // Pause, don't stop: themeWanted survives, so turning music
        // back on resumes the track (or the synthesized theme) in place.
        [[self currentThemeTrackPlayer] pause];
        [self.themeNode pause];
    } else if (self.themeWanted && !self.themePausedByBackground) {
        [self startThemeBonus:self.themeBonus];
    }
}

- (void)setSoundEffectsEnabled:(BOOL)soundEffectsEnabled {
    if (_soundEffectsEnabled == soundEffectsEnabled) return;
    _soundEffectsEnabled = soundEffectsEnabled;
    if (!soundEffectsEnabled) {
        for (AVAudioPlayer *player in self.scatterPlayers) [player stop];
        for (AVAudioPlayerNode *node in self.voices) [node stop];
        [self stopDrumRoll];
    }
}

- (void)br_soundSettingChanged:(NSNotification *)note {
    BOOL enabled = BRSlotSoundEnabled();
    self.muted = !enabled;
    if (!enabled) {
        // Pause, don't stopTheme: themeWanted must survive so turning
        // sound back on resumes the theme where it left off.
        [self.themeNode pause];
        [[self currentThemeTrackPlayer] pause];
        [self stopDrumRoll];
    } else {
        [self prepareThemeTracksIfNeeded];
        if (self.musicEnabled && self.themeWanted && !self.themePausedByBackground) {
            AVAudioPlayer *player = [self currentThemeTrackPlayer];
            if (player) { if (!player.isPlaying) [player play]; }
            else [self.themeNode play];
        }
    }
}
// The app's audio background mode (kept for music) would otherwise keep
// the slot theme looping on the lock screen. Pause the loops when the app
// backgrounds, and resume the theme on return if it is still wanted.
- (void)br_appDidEnterBackground:(NSNotification *)note {
    self.themePausedByBackground = self.themeWanted;
    [self.themeNode pause];
    [[self currentThemeTrackPlayer] pause];
    [self.rollNode pause];
    for (AVAudioPlayer *player in self.scatterPlayers) [player stop];
}
- (void)br_appDidBecomeActive:(NSNotification *)note {
    BOOL wasPausedByBackground = self.themePausedByBackground;
    self.themePausedByBackground = NO;
    if (self.themeWanted && !self.muted && self.musicEnabled) {
        AVAudioPlayer *player = [self currentThemeTrackPlayer];
        if (player) { if (!player.isPlaying) [player play]; }
        // startThemeBonus: (not a bare node play) so a theme gated in
        // the background actually schedules its buffer now; a synth
        // theme already playing in the foreground is left alone.
        else if (wasPausedByBackground || !self.themeNode.isPlaying)
            [self startThemeBonus:self.themeBonus];
    }
}
- (void)playName:(NSString *)name volume:(float)volume {
    if (!self.soundEffectsEnabled || self.muted || !BRSlotSoundEnabled()) return;
    AVAudioPCMBuffer *buffer = self.buffers[name];
    if (!self.ready || !buffer || !self.engine.isRunning || !self.voices.count) return;
    AVAudioPlayerNode *node = self.voices[(NSUInteger)(self.voiceCursor++ % (NSInteger)self.voices.count)];
    node.volume = volume;
    [node scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferInterrupts completionHandler:nil];
    [node play];
}

#pragma mark Music

// Penguin Parade has two theme songs and Midnight Foundry has one in
// the public shared-game-assets storage bucket. They download once
// into Caches and play from disk after that; until the chosen track
// lands (or if its download fails) the synthesized theme plays
// instead, then hands over when the track is ready. Penguin entries
// alternate tracks — the last-played index persists, so the next
// entry starts the other one — and when a track ends the other takes
// over instead of looping the same song. The single Foundry track
// restarts itself at the end. Either way the recorded theme keeps
// playing through the bonus; the bonus synth only covers until the
// track lands.
static NSArray<NSString *> *BRThemeTrackURLs(BOOL foundry) {
    if (foundry) return @[@"https://spuoimtqofhbdzosrbng.supabase.co/storage/v1/object/public/shared-game-assets/midnight-foundry-theme.m4a"];
    return @[@"https://spuoimtqofhbdzosrbng.supabase.co/storage/v1/object/public/shared-game-assets/penguin-parade-theme.m4a",
             @"https://spuoimtqofhbdzosrbng.supabase.co/storage/v1/object/public/shared-game-assets/penguin-parade-theme-2.m4a"];
}
static NSString *const kBRPenguinThemeTrackIndexKey = @"BRPenguinParadeThemeTrackIndex";

/// Picks this entry's track: the one that did not play last. Runs once
/// per entry; bonus transitions and resumes keep the same track.
- (void)chooseEntryThemeTrackIfNeeded {
    if (self.themeTrackChosen) return;
    self.themeTrackChosen = YES;
    if (self.foundrySound) { self.themeTrackIndex = 0; return; }
    NSNumber *last = [NSUserDefaults.standardUserDefaults objectForKey:kBRPenguinThemeTrackIndexKey];
    self.themeTrackIndex = last ? (MAX(0, last.integerValue) + 1) % 2 : 0;
}

/// Persisting the last-played index only matters for the alternating
/// Penguin tracks; the Foundry track is always index 0.
- (void)rememberThemeTrackIndex:(NSInteger)index {
    if (!self.foundrySound)
        [NSUserDefaults.standardUserDefaults setInteger:index forKey:kBRPenguinThemeTrackIndexKey];
}

- (AVAudioPlayer *)themeTrackPlayerAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.themeTrackPlayers.count) return nil;
    id player = self.themeTrackPlayers[(NSUInteger)index];
    return [player isKindOfClass:AVAudioPlayer.class] ? player : nil;
}

- (AVAudioPlayer *)currentThemeTrackPlayer {
    return [self themeTrackPlayerAtIndex:self.themeTrackIndex];
}

/// Every gate on the theme in one place: wanted, music toggle on,
/// global sound on and not muted, app in front.
- (BOOL)canPlayTheme {
    return self.themeWanted && self.musicEnabled && !self.muted && !self.themePausedByBackground &&
        BRSlotSoundEnabled() &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

- (NSURL *)themeTrackCacheURLAtIndex:(NSInteger)index {
    NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:BRThemeTrackURLs(self.foundrySound)[(NSUInteger)index].lastPathComponent];
}

- (BOOL)loadThemeTrackAtIndex:(NSInteger)index fromURL:(NSURL *)url {
    NSError *error = nil;
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&error];
    if (!player || player.duration <= 0) return NO;
    player.numberOfLoops = 0;   // the delegate switches or restarts at the end
    player.delegate = self;
    player.volume = self.ducked ? 0.15f : 0.45f;
    [player prepareToPlay];
    if (!self.themeTrackPlayers) {
        self.themeTrackPlayers = [NSMutableArray array];
        for (NSUInteger i = 0; i < BRThemeTrackURLs(self.foundrySound).count; i++)
            [self.themeTrackPlayers addObject:NSNull.null];
    }
    self.themeTrackPlayers[(NSUInteger)index] = player;
    // Never start playback from a download that finished while the app
    // is backgrounded; br_appDidBecomeActive: resumes it on return.
    if (index == self.themeTrackIndex && [self canPlayTheme] && [player play]) {
        [self rememberThemeTrackIndex:index];
        [self.themeNode stop];
    }
    return YES;
}

- (void)prepareThemeTracksIfNeeded {
    if (!self.musicEnabled) return; // startThemeBonus: retries when music is on; don't consume the alternation choice
    if (!BRSlotSoundEnabled()) return; // startThemeBonus: retries when sound is on
    [self chooseEntryThemeTrackIfNeeded];
    NSInteger count = (NSInteger)BRThemeTrackURLs(self.foundrySound).count;
    for (NSInteger index = 0; index < count; index++) [self prepareThemeTrackAtIndex:index];
}

- (void)prepareThemeTrackAtIndex:(NSInteger)index {
    if ([self themeTrackPlayerAtIndex:index]) return;
    if (!self.themeTrackLoadingIndexes) self.themeTrackLoadingIndexes = [NSMutableSet set];
    if ([self.themeTrackLoadingIndexes containsObject:@(index)]) return;
    NSURL *cacheURL = [self themeTrackCacheURLAtIndex:index];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:cacheURL.path error:nil];
    if ([attrs[NSFileSize] unsignedLongLongValue] > 100000) {
        if ([self loadThemeTrackAtIndex:index fromURL:cacheURL]) return;
        [[NSFileManager defaultManager] removeItemAtURL:cacheURL error:nil];
    }
    [self.themeTrackLoadingIndexes addObject:@(index)];
    __weak typeof(self) weakSelf = self;
    NSURLSessionDownloadTask *task = [[NSURLSession sharedSession] downloadTaskWithURL:[NSURL URLWithString:BRThemeTrackURLs(self.foundrySound)[(NSUInteger)index]]
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            BOOL moved = NO;
            if (!error && location && (!http || http.statusCode == 200)) {
                [[NSFileManager defaultManager] removeItemAtURL:cacheURL error:nil];
                moved = [[NSFileManager defaultManager] moveItemAtURL:location toURL:cacheURL error:nil];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.themeTrackLoadingIndexes removeObject:@(index)];
                [self.themeTrackTasks removeObjectForKey:@(index)];
                // A bad download must not stay cached: delete it so the
                // next entry retries instead of looping on a corrupt file.
                if (moved && [self loadThemeTrackAtIndex:index fromURL:cacheURL]) return;
                if (moved) [[NSFileManager defaultManager] removeItemAtURL:cacheURL error:nil];
                // The chosen track could not land. If the other one is
                // already here, play it rather than staying on the
                // synthesized theme; the next entry retries this one.
                if (index == self.themeTrackIndex && BRThemeTrackURLs(self.foundrySound).count > 1) {
                    NSInteger other = 1 - index;
                    AVAudioPlayer *player = [self themeTrackPlayerAtIndex:other];
                    if (player) {
                        self.themeTrackIndex = other;
                        if ([self canPlayTheme] && [player play]) {
                            [self rememberThemeTrackIndex:other];
                            [self.themeNode stop];
                        }
                    }
                }
            });
        }];
    if (!self.themeTrackTasks) self.themeTrackTasks = [NSMutableDictionary dictionary];
    self.themeTrackTasks[@(index)] = task;
    [task resume];
}

/// A track ended: hand over to the other Penguin track, or restart
/// the single Foundry track. If the other track has not landed yet
/// the synthesized theme covers until its download finishes (the
/// load hands over), and if that download fails the track that just
/// ended plays again instead of going silent.
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    // A failed finish (flag NO) falls through too: advance and cover
    // with the next track or the synth theme instead of going dead.
    NSInteger finished = -1;
    NSInteger count = (NSInteger)BRThemeTrackURLs(self.foundrySound).count;
    for (NSInteger index = 0; index < count; index++) {
        if ([self themeTrackPlayerAtIndex:index] == player) finished = index;
    }
    if (finished < 0 || finished != self.themeTrackIndex) return;
    player.currentTime = 0;
    NSInteger next = count > 1 ? 1 - finished : finished;
    self.themeTrackIndex = next;
    [self prepareThemeTrackAtIndex:next];
    if (![self canPlayTheme]) return;
    AVAudioPlayer *nextPlayer = [self themeTrackPlayerAtIndex:next];
    if (nextPlayer) {
        nextPlayer.currentTime = 0;
        nextPlayer.volume = self.ducked ? 0.15f : 0.45f;
        if ([nextPlayer play]) {
            [self rememberThemeTrackIndex:next];
            [self.themeNode stop];
            return;
        }
    }
    [self startSynthTheme];
}

- (void)startSynthTheme {
    if (!self.musicEnabled || self.muted || !BRSlotSoundEnabled()) return;
    if (self.themePausedByBackground ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    AVAudioPCMBuffer *buffer = self.buffers[self.themeBonus ? @"bonusTheme" : @"theme"];
    if (!self.ready || !buffer || !self.engine.isRunning) return;
    [self.themeNode stop];
    self.themeNode.volume = self.ducked ? 0.1 : 0.3;
    [self.themeNode scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
    [self.themeNode play];
}

- (void)startThemeBonus:(BOOL)bonus {
    self.themeWanted = YES; self.themeBonus = bonus;
    [self prepareThemeTracksIfNeeded];
    if (!self.musicEnabled || self.muted || !BRSlotSoundEnabled()) return;
    // Never start the theme on the lock screen (prepare/engine-change
    // completions can land in the background); resume paths re-call.
    if (self.themePausedByBackground ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    AVAudioPlayer *player = [self currentThemeTrackPlayer];
    if (player) {
        // The recorded theme keeps playing through the bonus; never restart it.
        player.volume = self.ducked ? 0.15f : 0.45f;
        if (player.isPlaying || [player play]) {
            [self rememberThemeTrackIndex:self.themeTrackIndex];
            [self.themeNode stop];
            return;
        }
        // Playback refused (interrupted/inactive session): fall through
        // to the synthesized theme instead of going silent.
    }
    [self startSynthTheme];
}

- (void)stopTheme { self.themeWanted = NO; [self.themeNode stop]; [[self currentThemeTrackPlayer] pause]; }

- (void)duckTheme:(BOOL)duck {
    self.ducked = duck;
    self.themeNode.volume = duck ? 0.1 : 0.3;
    [self currentThemeTrackPlayer].volume = duck ? 0.15f : 0.45f;
}

#pragma mark Effects

- (void)playSpinStart { [self playName:@"spin" volume:0.7]; }
- (void)playReelStop:(NSInteger)reelIndex { [self playName:[NSString stringWithFormat:@"stop%ld", (long)MAX(0, MIN(4, reelIndex))] volume:0.7]; }
- (void)playScatterNoteAtIndex:(NSInteger)index {
    index = MAX(0, MIN(4, index));
    if (!self.foundrySound && self.scatterPlayers.count == 5 && self.soundEffectsEnabled && BRSlotSoundEnabled() && !self.muted) {
        // Same bass stab each egg, pitched up the C-major pentatonic scale
        // (C D E G A) by playback rate: +0/+2/+4/+7/+9 semitones.
        static const int semitones[5] = { 0, 2, 4, 7, 9 };
        AVAudioPlayer *player = self.scatterPlayers[(NSUInteger)index];
        [player stop];
        player.currentTime = 0;
        player.rate = powf(2.0f, semitones[index] / 12.0f);
        player.volume = 0.8f;
        [player play];
        return;
    }
    [self playName:[NSString stringWithFormat:@"scatter%ld", (long)index] volume:1.0];
}

- (void)startDrumRollLevel:(NSInteger)level {
    if (!self.soundEffectsEnabled || self.muted || !BRSlotSoundEnabled()) return;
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

- (void)playEggWhooshAtIndex:(NSInteger)index { [self playName:[NSString stringWithFormat:@"whoosh%d", (int)MAX(0, MIN(4, index))] volume:0.85]; }
- (void)playMeterCharge { [self playName:@"charge" volume:0.9]; }
- (void)playMeterBoom { [self playName:@"boom" volume:1.0]; }
- (void)playCrash { [self playName:@"crash" volume:1.0]; }
- (void)playBonusFanfare { [self playName:@"fanfare" volume:1.0]; }
- (void)playAlarmCelebration { [self playName:@"alarm" volume:1.0]; }
- (void)playNearMissSigh { [self playName:@"nearMiss" volume:0.7]; }

- (void)playWinForPayoutRatio:(double)ratio {
    if (ratio <= 0) return;
    [self playName:(ratio >= 25 ? @"winBig" : ratio >= 6 ? @"winMedium" : @"winSmall") volume:0.85];
}

- (void)playPenguinHonk { [self playName:@"honk" volume:0.8]; }
- (void)playEggWobble { [self playName:@"wobble" volume:0.8]; }
- (void)playEggCrack { [self playName:@"crack" volume:0.9]; }
- (void)playHatchlingChirp { [self playName:@"chirp" volume:0.9]; }
- (void)playMultiplierReveal:(NSInteger)multiplier {
    [self playName:(multiplier >= 5 ? @"reveal5" : multiplier == 3 ? @"reveal3" : @"reveal2") volume:1.0];
}

@end
