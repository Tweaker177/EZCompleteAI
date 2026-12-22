// BRNitroRallyAudio.m
// EZCompleteUI — Nitro Rally

#import "BRNitroRallyAudio.h"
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

#if 0 // Safari-only helpers (live copies in BRSafariAudio.m); unused here.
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


/// The race-car samples ship as .b64 text like the Penguin/Mandarin scatter
/// stabs (binaries cannot ride the repo's text push). Decode once to caches
/// and build `count` players so successive hits can overlap; each player's
/// rate is set from the pentatonic scale at play time.
static NSArray<AVAudioPlayer *> *LoadRaceCarPlayers(NSString *base, NSInteger count) {
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *b64Path = [bundle pathForResource:base ofType:@"b64" inDirectory:@"sounds"]
        ?: [bundle pathForResource:base ofType:@"b64"];
    NSData *encoded = b64Path ? [NSData dataWithContentsOfFile:b64Path] : nil;
    NSData *mp3 = encoded ? [[NSData alloc] initWithBase64EncodedData:encoded options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
    if (!mp3.length) return nil;
    NSString *cacheDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *outPath = [cacheDir stringByAppendingPathComponent:[base stringByAppendingString:@".mp3"]];
    // Same bytes already cached from an earlier prepare: keep them
    // instead of rewriting on every entry to the machine.
    NSDictionary *cached = [[NSFileManager defaultManager] attributesOfItemAtPath:outPath error:nil];
    // Byte-compare, not size-only: a same-length updated sample in a
    // later app version must replace the stale cached copy.
    BOOL cacheCurrent = [cached[NSFileSize] unsignedLongLongValue] == mp3.length &&
        [[NSData dataWithContentsOfFile:outPath] isEqualToData:mp3];
    if (!cacheCurrent && ![mp3 writeToFile:outPath atomically:YES]) return nil;
    NSURL *url = [NSURL fileURLWithPath:outPath];
    NSMutableArray<AVAudioPlayer *> *players = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    for (NSInteger i = 0; i < count; i++) {
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
        if (!player) return nil;
        player.enableRate = YES;
        [player prepareToPlay];
        [players addObject:player];
    }
    return players;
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

static void AddKick(BRTrack *t, double start, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR), n = (NSInteger)(0.32 * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        double f = 44.0 + 150.0 * exp(-time / 0.028);
        phase += 2.0 * M_PI * f / kSR;
        double env = exp(-time / 0.11) * (i < 24 ? (double)i / 24.0 : 1.0);
        double click = i < 90 ? NoiseNext(&t->noise) * exp(-(double)i / 18.0) * 0.5 : 0.0;
        t->data[s0 + i] += (float)(Clip(sin(phase) * 1.8) * amp * env + click * amp);
    }
}

static void AddSnare(BRTrack *t, double start, double amp, BOOL ghost) {
    NSInteger s0 = (NSInteger)(start * kSR), n = (NSInteger)((ghost ? 0.09 : 0.22) * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double phase = 0, lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        phase += 2.0 * M_PI * (185.0 + 60.0 * exp(-time / 0.02)) / kSR;
        double x = NoiseNext(&t->noise);
        lp += 0.35 * (x - lp);
        double crack = (x - lp) * exp(-time / (ghost ? 0.03 : 0.07));
        double body = sin(phase) * exp(-time / 0.05);
        t->data[s0 + i] += (float)((crack * 0.9 + body * 0.6) * amp * (i < 12 ? (double)i / 12.0 : 1.0));
    }
}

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

/// Octave-bounce bass: a saw through a snappy low-pass, pushed through soft
/// clipping so it still reads on a phone speaker.
static void AddSynthBass(BRTrack *t, double start, double dur, double freq, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR), n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double p1 = 0, p2 = 0, lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        p1 += 2.0 * M_PI * freq / kSR;
        p2 += 2.0 * M_PI * freq * 1.006 / kSR;
        double saw = (fmod(p1 / (2 * M_PI), 1.0) * 2.0 - 1.0) + (fmod(p2 / (2 * M_PI), 1.0) * 2.0 - 1.0);
        lp += (0.05 + 0.22 * exp(-time / 0.07)) * (saw * 0.5 - lp);
        double env = (i < 60 ? (double)i / 60.0 : 1.0) * exp(-time / (dur * 1.6)) * (i > n - 150 ? (double)(n - i) / 150.0 : 1.0);
        t->data[s0 + i] += (float)(Clip((lp * 2.2 + sin(p1) * 0.5) * 1.5) * amp * env);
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

/// Short bright arpeggio note: a saw with a closing filter.
static void AddArpNote(BRTrack *t, double start, double freq, double amp, double decay) {
    NSInteger s0 = (NSInteger)(start * kSR), n = (NSInteger)(decay * 4.0 * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double ph = 0, lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        ph += 2.0 * M_PI * freq / kSR;
        double x = fmod(ph / (2 * M_PI), 1.0) * 2.0 - 1.0;
        lp += (0.04 + 0.4 * exp(-time / (decay * 0.8))) * (x - lp);
        double env = exp(-time / decay) * (i < 30 ? (double)i / 30.0 : 1.0);
        t->data[s0 + i] += (float)(lp * amp * env);
    }
}

/// Singing synth lead: two detuned saws, slow vibrato, a gentle low-pass.
static void AddSynthLead(BRTrack *t, double start, double dur, double freq, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR), n = (NSInteger)(dur * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double p1 = 0, p2 = 0, lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double time = (double)i / kSR;
        double vib = 1.0 + 0.006 * sin(2.0 * M_PI * 5.0 * time) * MIN(1.0, time / 0.2);
        p1 += 2.0 * M_PI * freq * vib * 0.998 / kSR;
        p2 += 2.0 * M_PI * freq * vib * 1.003 / kSR;
        double x = (fmod(p1 / (2 * M_PI), 1.0) * 2.0 - 1.0) + (fmod(p2 / (2 * M_PI), 1.0) * 2.0 - 1.0);
        lp += 0.2 * (x * 0.5 - lp);
        double env = (i < 200 ? (double)i / 200.0 : 1.0) * (i > n - 1200 ? (double)(n - i) / 1200.0 : 1.0);
        t->data[s0 + i] += (float)(lp * amp * env);
    }
}

static void AddCrash(BRTrack *t, double start, double amp) {
    NSInteger s0 = (NSInteger)(start * kSR), n = (NSInteger)(1.4 * kSR);
    if (s0 < 0 || s0 >= t->frames) return;
    if (s0 + n > t->frames) n = t->frames - s0;
    double lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double x = NoiseNext(&t->noise);
        lp += 0.5 * (x - lp);
        t->data[s0 + i] += (float)((x - lp) * amp * exp(-(double)i / (kSR * 0.45)));
    }
}

static AVAudioPCMBuffer *RenderTheme(AVAudioFormat *fmt, BOOL turbo) {
    double bpm = turbo ? 134.0 : 124.0;
    double beat = 60.0 / bpm;
    double step = beat / 4.0;                              // one sixteenth
    const int bars = 8, stepsPerBar = 16;
    NSInteger loopFrames = (NSInteger)(bars * stepsPerBar * step * kSR);
    BRTrack t = TrackMake(bars * stepsPerBar * step + 2.0);
    // F minor: Fm | Db | Bbm | C, played twice.
    static const int bassRoot[4] = { 41, 37, 34, 36 };
    static const int chordA[4][3] = { {65, 68, 72}, {61, 65, 68}, {58, 65, 70}, {60, 64, 67} };
    static const int arpSet[4][4] = { {65, 68, 72, 77}, {61, 65, 68, 73}, {65, 70, 73, 77}, {60, 64, 67, 72} };
    static const int arpPat[16] = { 0, 1, 2, 3, 2, 1, 2, 3, 0, 1, 2, 3, 2, 1, 3, 2 };
    // Lead hook for the second half: {step, midi, length in steps}.
    static const int hook[4][6][3] = {
        { {0,77,3}, {3,80,3}, {6,84,2}, {8,82,4}, {12,80,4}, {0,0,0} },
        { {0,80,3}, {3,77,3}, {6,73,2}, {8,75,4}, {12,77,4}, {0,0,0} },
        { {0,82,3}, {3,80,3}, {6,77,2}, {8,80,3}, {11,82,2}, {13,85,3} },
        { {0,84,4}, {4,79,2}, {6,76,2}, {8,79,4}, {12,84,4}, {0,0,0} } };
    for (int bar = 0; bar < bars; bar++) {
        double b0 = bar * stepsPerBar * step;
        int ch = bar % 4;
        // Four on the floor, claps on 2 and 4, open hats on the off-beats, 16th shakers.
        for (int k = 0; k < 4; k++) AddKick(&t, b0 + k * 4 * step, 1.0);
        AddSnare(&t, b0 + 4 * step, 0.7, NO);
        AddSnare(&t, b0 + 12 * step, 0.75, NO);
        for (int k = 0; k < 16; k++) {
            if (k % 4 == 2) AddHat(&t, b0 + k * step, 0.12, 0.11);
            else AddHat(&t, b0 + k * step, 0.035, 0.025);
        }
        if (bar == 7) for (int k = 0; k < 4; k++) AddSnare(&t, b0 + (12 + k) * step, 0.35 + 0.12 * k, NO);   // fill into the loop
        // Pulsing bass: root on every off-16th with an octave bounce.
        for (int k = 0; k < 16; k++) {
            if (k % 4 == 0) continue;                      // leave room for the kick
            double f = MidiHz(bassRoot[ch]) * ((k % 4 == 3) ? 2.0 : 1.0);
            AddSynthBass(&t, b0 + k * step, step * 0.9, f, 0.42);
        }
        // Pad holds the chord for the whole bar.
        AddPad(&t, b0, stepsPerBar * step, chordA[ch], 3, beat, 0.38);
        // Arpeggio in 16ths, quieter in the first half so the hook stands out.
        for (int k = 0; k < 16; k++) {
            AddArpNote(&t, b0 + k * step, MidiHz(arpSet[ch][arpPat[k]]), bar >= 4 ? 0.16 : 0.22, 0.09);
        }
        // Second half: the lead, with a quiet dotted-eighth echo.
        if (bar >= 4) {
            for (int k = 0; k < 6; k++) {
                if (hook[ch][k][1] == 0) continue;
                double st = b0 + hook[ch][k][0] * step, ln = hook[ch][k][2] * step;
                double f = MidiHz(hook[ch][k][1]);
                AddSynthLead(&t, st, ln, f, 0.2);
                AddSynthLead(&t, st + 3 * step, ln, f, 0.06);
            }
        }
        if (bar % 4 == 0) AddCrash(&t, b0, 0.25);
    }
    FoldTail(&t, loopFrames);
    Normalize(&t, 0.88f);
    return BufferFromTrack(&t, fmt, loopFrames);
}

#pragma mark - Effects

/// Engine rev: a saw tone sweeping up with a throaty noise bed (0.9 s).
static AVAudioPCMBuffer *RenderSpinStart(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.0);
    NSInteger n = (NSInteger)(0.85 * kSR);
    double phase = 0, lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        double f = 55.0 * pow(5.0, u);                                        // 55 -> 275 Hz
        phase += 2 * M_PI * f / kSR;
        lp += 0.08 * ((double)NoiseNext(&t.noise) - lp);
        double env = MIN(1.0, u * 12.0) * (u > .85 ? (1.0 - u) / .15 : 1.0);
        double rumble = 0.55 + 0.45 * sin(2 * M_PI * (14.0 + 20.0 * u) * (double)i / kSR);
        t.data[i] += (float)((SawLike(phase, 8) * 0.5 * rumble + lp * 1.2) * env);
    }
    AddTom(&t, 0, 80, 0.5, 0.18);
    Normalize(&t, 0.8f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// A tyre-and-kerb thump for a reel stopping.
static AVAudioPCMBuffer *RenderReelStop(AVAudioFormat *fmt, int index) {
    BRTrack t = TrackMake(0.25);
    AddTom(&t, 0, 90 + index * 6, 0.9, 0.13);
    AddNoise(&t, 0, 0.05, 0.4, 0.015, 0.3);
    AddWood(&t, 0, 480 + index * 40, 0.5);
    Normalize(&t, 0.75f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// A nitro canister landing: a rising pentatonic zing.
static AVAudioPCMBuffer *RenderNitroNote(AVAudioFormat *fmt, double freq) {
    BRTrack t = TrackMake(2.0);
    AddBell(&t, 0, freq, 0.6, 0.7);
    AddBell(&t, 0, freq * 2.0, 0.2, 0.45);
    AddPluck(&t, 0, freq * 0.5, 0.3, 0.3, 5, 0.6);
    NSInteger n = (NSInteger)(0.3 * kSR);                                     // pssht of gas
    double lp = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        lp += 0.35 * ((double)NoiseNext(&t.noise) - lp);
        t.data[i] += (float)(((double)NoiseNext(&t.noise) - lp) * 0.25 * (1.0 - u) * MIN(1.0, i / 60.0));
    }
    AddEcho(&t, 0.13, 0.22f);
    Normalize(&t, 0.9f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderCrash(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(3.0);
    AddGong(&t, 0, 196, 0.7, 2.0);
    AddNoise(&t, 0, 1.2, 0.5, 0.4, 0.08);
    AddTom(&t, 0, 60, 0.9, 0.4);
    AddEcho(&t, 0.21, 0.25f);
    Normalize(&t, 0.92f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Wild reels dropping in: a falling whoosh, a heavy thud and a flag flutter.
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

/// A flag block locking in: a brief checkered-flag fanfare.
static AVAudioPCMBuffer *RenderFlagFanfare(AVAudioFormat *fmt) {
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

/// All five reels flags: siren, bells and engines (about 5 seconds).
static AVAudioPCMBuffer *RenderJackpot(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(6.2);
    static const int bellMidi[6] = { 84, 88, 91, 93, 96, 100 };
    AddGong(&t, 0, 175, 0.9, 2.6);
    AddSiren(&t, 0.1, 4.4, 0.5);
    BRNoise pick = { 0x9E3779B97F4A7C15ULL };
    int idx = 0;
    for (double when = 0.15; when < 4.5; when += 0.085) {
        uint32_t r = (uint32_t)((NoiseNext(&pick) + 1.0f) * 3.0f);
        idx = (idx + 1 + (int)(r % 2)) % 6;
        AddBell(&t, when, MidiHz(bellMidi[idx]), 0.3, 0.45);
    }
    for (double when = 0.0; when < 4.4; when += 0.25) AddTom(&t, when, 65, 0.55, 0.2);
    for (int k = 0; k < 4; k++) {                                              // revving flybys
        NSInteger s0 = (NSInteger)((0.3 + k * 1.1) * kSR), m = (NSInteger)(0.9 * kSR);
        double phase = 0;
        for (NSInteger i = 0; i < m && s0 + i < t.frames; i++) {
            double u = (double)i / m;
            phase += 2 * M_PI * (90.0 + 380.0 * u * u) / kSR;
            t.data[s0 + i] += (float)(SawLike(phase, 6) * 0.14 * sin(M_PI * u));
        }
    }
    AddGong(&t, 2.2, 196, 0.7, 2.0);
    AddGong(&t, 4.4, 147, 0.85, 2.4);
    AddEcho(&t, 0.23, 0.22f);
    Normalize(&t, 0.92f);
    return BufferFromTrack(&t, fmt, t.frames);
}

static AVAudioPCMBuffer *RenderNearMiss(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.8);
    NSInteger n = (NSInteger)(0.9 * kSR);                                      // engine winding down
    double phase = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        phase += 2 * M_PI * (260.0 * pow(1.0 - u, 1.6) + 50.0) / kSR;
        t.data[i] += (float)(SawLike(phase, 6) * 0.35 * (1.0 - u));
    }
    AddTom(&t, 0.7, 80, 0.4, 0.3);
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

/// Nitro-to-meter whoosh: a swept noise rush with a rising whine. `pitch` 0-4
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

/// Meter full: a rising turbo-whistle charge (1.4 s).
static AVAudioPCMBuffer *RenderMeterCharge(AVAudioFormat *fmt) {
    BRTrack t = TrackMake(1.5);
    NSInteger n = (NSInteger)(1.4 * kSR);
    double phase = 0, phase2 = 0;
    for (NSInteger i = 0; i < n; i++) {
        double u = (double)i / n;
        double f = 120.0 * pow(10.0, u);
        phase += 2 * M_PI * f / kSR;
        phase2 += 2 * M_PI * f * 1.5 / kSR;
        double trem = 0.6 + 0.4 * sin(2 * M_PI * (8.0 + 22.0 * u) * (double)i / kSR);
        t.data[i] += (float)((SawLike(phase, 5) * 0.6 + sin(phase2) * 0.4) * (0.15 + 0.85 * u) * trem * 0.5);
    }
    Normalize(&t, 0.7f);
    return BufferFromTrack(&t, fmt, t.frames);
}

/// Meter payout: a nitro blast, then a glittering bell cascade.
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

#pragma mark - Player

@interface BRNitroRallyAudio ()
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioFormat *format;
@property (nonatomic, strong) NSArray<AVAudioPlayerNode *> *voices;
@property (nonatomic, strong) AVAudioPlayerNode *themeNode;
@property (nonatomic, strong) AVAudioPlayer *revPlayer;   // optional real sample: sounds/engine-rev.caf
@property (nonatomic, strong) NSArray<AVAudioPlayer *> *raceCarHitPlayers;   // sounds/nr-racecar-hit.b64, one per canister step
@property (nonatomic, strong) AVAudioPlayer *raceCarDriveByPlayer;          // sounds/nr-racecar-intro.b64
@property (nonatomic) BOOL inBackground;
@property (nonatomic, strong) NSDictionary<NSString *, AVAudioPCMBuffer *> *buffers;
@property (nonatomic) NSInteger voiceCursor;
@property (nonatomic) BOOL ready, preparing, themeWanted, themeTurbo, ducked, themePausedByBackground;
@property (nonatomic) NSInteger rollLevel;
@end

@implementation BRNitroRallyAudio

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
        NSArray<AVAudioPlayer *> *raceCarHitPlayers = LoadRaceCarPlayers(@"nr-racecar-hit", 5);
        AVAudioPlayer *raceCarDriveByPlayer = LoadRaceCarPlayers(@"nr-racecar-intro", 1).firstObject;
        b[@"theme"] = RenderTheme(fmt, NO);
        b[@"turboTheme"] = RenderTheme(fmt, YES);
        b[@"spin"] = RenderSpinStart(fmt);
        for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"stop%d", i]] = RenderReelStop(fmt, i);
        // The synth zing is only the fallback for a missing sample;
        // rendering it when the race-car players loaded is wasted work.
        if (!raceCarHitPlayers) {
            static const int nitroMidi[5] = { 81, 84, 86, 88, 91 };            // A5 C6 D6 E6 G6
            for (int i = 0; i < 5; i++) b[[NSString stringWithFormat:@"nitro%d", i]] = RenderNitroNote(fmt, MidiHz(nitroMidi[i]));
        }
        b[@"crash"] = RenderCrash(fmt);
        b[@"wildDrop"] = RenderWildDrop(fmt);
        b[@"flagFanfare"] = RenderFlagFanfare(fmt);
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
            self.raceCarHitPlayers = raceCarHitPlayers;
            self.raceCarDriveByPlayer = raceCarDriveByPlayer;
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
/// and the engine-rev sample.
- (void)silenceEffects {
    for (AVAudioPlayerNode *node in self.voices) [node stop];
    [self.revPlayer stop];
    for (AVAudioPlayer *player in self.raceCarHitPlayers) [player stop];
    [self.raceCarDriveByPlayer stop];
}

- (void)shutdown {
    self.preparing = NO; self.ready = NO; self.themeWanted = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.themeNode stop];
    [self silenceEffects];
    self.revPlayer = nil;
    self.raceCarHitPlayers = nil;
    self.raceCarDriveByPlayer = nil;
    [self.engine stop];
    self.engine = nil; self.voices = nil; self.themeNode = nil;
}

- (void)setMuted:(BOOL)muted { _muted = muted; self.engine.mainMixerNode.outputVolume = muted ? 0 : 1; if (muted) { for (AVAudioPlayer *player in self.raceCarHitPlayers) [player stop]; [self.raceCarDriveByPlayer stop]; } }

- (void)br_soundSettingChanged:(NSNotification *)note { BOOL enabled = BRSlotSoundEnabled(); self.muted = !enabled; if (!enabled) { [self stopTheme]; [self stopRev]; } }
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
- (void)playNitroNoteAtIndex:(NSInteger)index {
    index = MAX(0, MIN(4, index));
    if (self.raceCarHitPlayers.count == 5 && BRSlotSoundEnabled() && !self.muted && !self.inBackground) {
        // Same race-car rev burst each canister, pitched up the pentatonic
        // scale by playback rate: +0/+2/+4/+7/+9 semitones. The synth zing
        // below only plays if the sample failed to load.
        static const int semitones[5] = { 0, 2, 4, 7, 9 };
        AVAudioPlayer *player = self.raceCarHitPlayers[(NSUInteger)index];
        [player stop];
        player.currentTime = 0;
        player.rate = powf(2.0f, semitones[index] / 12.0f);
        player.volume = 0.85f;
        [player play];
        return;
    }
    [self playName:[NSString stringWithFormat:@"nitro%ld", (long)index] volume:1.0];
}

/// The longer race-car drive-by that opens and closes the free-spins race.
/// Silent if the sample failed to load; the fanfare/revs still carry it.
- (void)playRaceCarDriveBy {
    if (!self.raceCarDriveByPlayer || !BRSlotSoundEnabled() || self.muted || self.inBackground) return;
    [self.raceCarDriveByPlayer stop];
    self.raceCarDriveByPlayer.currentTime = 0;
    self.raceCarDriveByPlayer.rate = 1.0f;
    self.raceCarDriveByPlayer.volume = 0.85f;
    [self.raceCarDriveByPlayer play];
}

- (void)stopRaceCarDriveBy {
    [self.raceCarDriveByPlayer stop];
    self.raceCarDriveByPlayer.currentTime = 0;
}

/// Engine rev. There is no synthesized fallback (it buzzed): if
/// Resources/sounds/engine-rev.caf isn't in the bundle this is silent.
/// Level 1-3 raises volume and pitch a little.
- (AVAudioPlayer *)loadRevPlayer {
    NSBundle *bundle = [NSBundle mainBundle];
    NSURL *url = [bundle URLForResource:@"engine-rev" withExtension:@"caf" subdirectory:@"sounds"]
              ?: [bundle URLForResource:@"engine-rev" withExtension:@"caf"];
    if (!url) return nil;
    AVAudioPlayer *p = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:nil];
    p.enableRate = YES;
    p.numberOfLoops = 0;   // one rev per call; stopRev cuts it short
    [p prepareToPlay];
    return p;
}

- (void)startRevLevel:(NSInteger)level {
    if (!BRSlotSoundEnabled() || self.muted || self.inBackground) return;
    level = MAX(1, MIN(3, level));
    if (!self.revPlayer) self.revPlayer = [self loadRevPlayer];
    if (!self.revPlayer) return;
    self.rollLevel = level;
    [self.revPlayer stop];
    self.revPlayer.currentTime = 0;
    self.revPlayer.volume = 0.5f + 0.15f * (float)level;
    self.revPlayer.rate = 0.9f + 0.1f * (float)level;
    [self.revPlayer play];
}

- (void)stopRev {
    self.rollLevel = 0;
    if (self.revPlayer.isPlaying) [self.revPlayer setVolume:0 fadeDuration:0.15];
    AVAudioPlayer *p = self.revPlayer;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (p.volume == 0) [p stop]; });
}

- (void)playNitroWhooshAtIndex:(NSInteger)index { [self playName:[NSString stringWithFormat:@"whoosh%d", (int)MAX(0, MIN(4, index))] volume:0.85]; }
- (void)playMeterCharge { [self playName:@"charge" volume:0.9]; }
- (void)playMeterBoom { [self playName:@"boom" volume:1.0]; }
- (void)playCrash { [self playName:@"crash" volume:1.0]; }
- (void)playWildDrop { [self playName:@"wildDrop" volume:1.0]; }
- (void)playFlagFanfare { [self playName:@"flagFanfare" volume:1.0]; }
- (void)playJackpotCelebration { [self playName:@"jackpot" volume:1.0]; }
- (void)playNearMissSigh { [self playName:@"nearMiss" volume:0.7]; }

- (void)playWinForPayoutRatio:(double)ratio {
    if (ratio <= 0) return;
    [self playName:(ratio >= 25 ? @"winBig" : ratio >= 6 ? @"winMedium" : @"winSmall") volume:0.85];
}

@end
