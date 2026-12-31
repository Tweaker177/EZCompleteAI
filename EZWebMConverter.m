#import "EZWebMConverter.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>

NSString * const EZWebMConverterErrorDomain = @"EZWebMConverter";
NSString * const EZWebMConverterCodecIDKey = @"EZWebMConverterCodecID";
NSString * const EZWebMConverterDiagnosticKey = @"EZWebMConverterDiagnostic";

#pragma mark - EBML primitives

// Element IDs this demuxer understands. IDs keep their length-marker
// bits, as EBML defines them.
enum {
    EZEBMLID = 0x1A45DFA3,
    EZEBMLDocType = 0x4282,
    EZSegment = 0x18538067,
    EZSeekHead = 0x114D9B74,
    EZInfo = 0x1549A966,
    EZTracks = 0x1654AE6B,
    EZTrackEntry = 0xAE,
    EZTrackNumber = 0xD7,
    EZTrackType = 0x83,
    EZCodecID = 0x86,
    EZCodecPrivate = 0x63A2,
    EZCodecDelay = 0x56AA,
    EZAudio = 0xE1,
    EZSamplingFrequency = 0xB5,
    EZChannels = 0x9F,
    EZCluster = 0x1F43B675,
    EZSimpleBlock = 0xA3,
    EZBlockGroup = 0xA0,
    EZBlock = 0xA1,
    EZDiscardPadding = 0x75A2,
    EZCues = 0x1C53BB6B,
    EZTags = 0x1254C367,
    EZChapters = 0x1043A770,
    EZAttachments = 0x1941A469,
};

typedef struct {
    const uint8_t *bytes;
    uint64_t length;
} EZEBMLReader;

// Reads an element ID at pos. Returns NO when the bytes cannot be an
// ID (zero first byte, truncated, or wider than four bytes).
static BOOL EZEBMLReadID(EZEBMLReader reader, uint64_t pos, uint64_t end,
                         uint32_t *outID, uint64_t *outNext) {
    if (pos >= end || pos >= reader.length) return NO;
    uint8_t first = reader.bytes[pos];
    if (first == 0) return NO;
    int width = 1;
    while (width <= 4 && !(first & (0x80 >> (width - 1)))) width++;
    if (width > 4 || pos + (uint64_t)width > end || pos + (uint64_t)width > reader.length) return NO;
    uint32_t value = 0;
    for (int i = 0; i < width; i++) value = (value << 8) | reader.bytes[pos + i];
    *outID = value;
    *outNext = pos + (uint64_t)width;
    return YES;
}

// Reads an element data size. Unknown size (all data bits set, legal
// for Segment and Cluster in streamed files) reports *outUnknown.
static BOOL EZEBMLReadSize(EZEBMLReader reader, uint64_t pos, uint64_t end,
                           uint64_t *outSize, BOOL *outUnknown, uint64_t *outNext) {
    if (pos >= end || pos >= reader.length) return NO;
    uint8_t first = reader.bytes[pos];
    if (first == 0) return NO;
    int width = 1;
    while (width <= 8 && !(first & (0x80 >> (width - 1)))) width++;
    if (width > 8 || pos + (uint64_t)width > end || pos + (uint64_t)width > reader.length) return NO;
    uint64_t value = first & (0xFF >> width);
    for (int i = 1; i < width; i++) value = (value << 8) | reader.bytes[pos + i];
    uint64_t unknownValue = (width == 8) ? UINT64_MAX : ((1ULL << (7 * width)) - 1);
    *outUnknown = (value == unknownValue);
    *outSize = value;
    *outNext = pos + (uint64_t)width;
    return YES;
}

static uint64_t EZEBMLReadUInt(EZEBMLReader reader, uint64_t pos, uint64_t size) {
    uint64_t value = 0;
    for (uint64_t i = 0; i < size && pos + i < reader.length; i++) {
        value = (value << 8) | reader.bytes[pos + i];
    }
    return value;
}

static double EZEBMLReadFloat(EZEBMLReader reader, uint64_t pos, uint64_t size) {
    if (size == 4 && pos + 4 <= reader.length) {
        uint32_t bits = (uint32_t)EZEBMLReadUInt(reader, pos, 4);
        float value;
        memcpy(&value, &bits, sizeof(value));
        return value;
    }
    if (size == 8 && pos + 8 <= reader.length) {
        uint64_t bits = EZEBMLReadUInt(reader, pos, 8);
        double value;
        memcpy(&value, &bits, sizeof(value));
        return value;
    }
    return 0;
}

static NSString *EZEBMLReadString(EZEBMLReader reader, uint64_t pos, uint64_t size) {
    if (pos + size > reader.length) return @"";
    NSData *data = [NSData dataWithBytes:reader.bytes + pos length:(NSUInteger)size];
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return string ?: @"";
}

#pragma mark - Demux state

typedef struct {
    uint64_t offset;
    uint32_t size;
    uint64_t trackNumber;
    int64_t discardPaddingNanoseconds;
} EZWebMPacket;

typedef struct {
    EZEBMLReader reader;
    // Unretained: the caller owns the tracks array, and the track
    // being parsed is held by a strong local until it is added.
    __unsafe_unretained NSMutableArray<NSMutableDictionary *> *tracks;
    __unsafe_unretained NSMutableDictionary *currentTrack;
    EZWebMPacket *packets;
    NSUInteger packetCount;
    NSUInteger packetCapacity;
    // BlockGroup bookkeeping: DiscardPadding may precede or follow
    // its Block inside the group, so remember both sides.
    NSUInteger groupFirstPacket;
    BOOL groupHasBlock;
    int64_t groupDiscardPadding;
    BOOL groupHasDiscardPadding;
    // Set when the packet array cannot grow or a packet exceeds
    // the record's uint32 size: conversion must fail rather than
    // silently drop or truncate packets and report success.
    BOOL appendFailed;
    BOOL sawEBMLHeader;
    char docType[16];
} EZWebMDemux;

static void EZWebMAppendPacket(EZWebMDemux *demux, uint64_t offset,
                               uint64_t size, uint64_t trackNumber) {
    // A single block/frame over 4 GiB cannot fit the packet
    // record; fail cleanly instead of wrapping the cast at the
    // call sites into a truncated packet. This covers the
    // non-laced path and the final laced frame, whose sizes are
    // derived from the block end rather than read capped.
    if (size > UINT32_MAX) {
        demux->appendFailed = YES;
        return;
    }
    if (demux->packetCount == demux->packetCapacity) {
        NSUInteger capacity = demux->packetCapacity ? demux->packetCapacity * 2 : 1024;
        if (capacity < demux->packetCapacity ||
            capacity > SIZE_MAX / sizeof(EZWebMPacket)) {
            demux->appendFailed = YES;
            return;
        }
        EZWebMPacket *grown = realloc(demux->packets, capacity * sizeof(EZWebMPacket));
        if (!grown) {
            demux->appendFailed = YES;
            return;
        }
        demux->packets = grown;
        demux->packetCapacity = capacity;
    }
    EZWebMPacket *packet = &demux->packets[demux->packetCount++];
    packet->offset = offset;
    packet->size = (uint32_t)size;
    packet->trackNumber = trackNumber;
    packet->discardPaddingNanoseconds = 0;
}

// Splits one Block/SimpleBlock payload into its laced frames and
// records each frame's byte range. Frame data is never copied here;
// ranges point into the memory-mapped source.
static void EZWebMParseBlock(EZWebMDemux *demux, uint64_t pos, uint64_t end) {
    if (demux->appendFailed) return;
    EZEBMLReader reader = demux->reader;
    uint64_t trackNumber = 0;
    BOOL unknown = NO;
    uint64_t cursor = 0;
    // Track number is a vint with the marker bit stripped, the same
    // encoding as an element size.
    if (!EZEBMLReadSize(reader, pos, end, &trackNumber, &unknown, &cursor)) return;
    if (unknown || cursor + 3 > end) return;
    cursor += 2; // int16 timecode, not needed: packets play in order
    uint8_t flags = reader.bytes[cursor++];
    int lacing = (flags >> 1) & 0x3;
    if (lacing == 0) {
        if (end > cursor) {
            EZWebMAppendPacket(demux, cursor, end - cursor, trackNumber);
        }
        return;
    }
    if (cursor >= end) return;
    NSUInteger frameCount = (NSUInteger)reader.bytes[cursor++] + 1;
    uint64_t sizes[256];
    if (frameCount > 256) return;
    uint64_t knownTotal = 0;
    // Every laced size is capped against the bytes actually left
    // in the block as it is read. Without the cap, crafted EBML
    // deltas accumulate knownTotal past 2^64, the wrap defeats
    // the cursor + knownTotal > end check below, and the packet
    // ranges handed to the decoder point outside the file. The
    // cap also keeps each size inside the packet record's uint32.
    if (lacing == 1) { // Xiph lacing
        for (NSUInteger i = 0; i + 1 < frameCount; i++) {
            uint64_t size = 0;
            uint8_t byte = 255;
            while (byte == 255) {
                if (cursor >= end) return;
                byte = reader.bytes[cursor++];
                size += byte;
                if (knownTotal > end - cursor ||
                    size > (end - cursor) - knownTotal ||
                    size > UINT32_MAX) return;
            }
            sizes[i] = size;
            knownTotal += size;
        }
    } else if (lacing == 2) { // fixed-size lacing
        if (end <= cursor) return;
        uint64_t each = (end - cursor) / frameCount;
        if (each > UINT32_MAX) return;
        for (NSUInteger i = 0; i < frameCount; i++) sizes[i] = each;
        knownTotal = each * (frameCount - 1);
    } else { // EBML lacing: first size unsigned, the rest signed deltas
        uint64_t size = 0;
        BOOL sizeUnknown = NO;
        if (!EZEBMLReadSize(reader, cursor, end, &size, &sizeUnknown, &cursor) || sizeUnknown) return;
        if (size > end - cursor || size > UINT32_MAX) return;
        sizes[0] = size;
        knownTotal = size;
        for (NSUInteger i = 1; i + 1 < frameCount; i++) {
            if (cursor >= end) return;
            uint8_t first = reader.bytes[cursor];
            if (first == 0) return;
            int width = 1;
            while (width <= 8 && !(first & (0x80 >> (width - 1)))) width++;
            if (width > 8 || cursor + (uint64_t)width > end) return;
            uint64_t raw = first & (0xFF >> width);
            for (int j = 1; j < width; j++) raw = (raw << 8) | reader.bytes[cursor + j];
            cursor += (uint64_t)width;
            int64_t bias = (1LL << (7 * width - 1)) - 1;
            int64_t delta = (int64_t)raw - bias;
            int64_t next = (int64_t)sizes[i - 1] + delta;
            if (next < 0) return;
            if (knownTotal > end - cursor ||
                (uint64_t)next > (end - cursor) - knownTotal ||
                (uint64_t)next > UINT32_MAX) return;
            sizes[i] = (uint64_t)next;
            knownTotal += sizes[i];
        }
    }
    if (knownTotal > end - cursor) return;
    sizes[frameCount - 1] = end - cursor - knownTotal;
    for (NSUInteger i = 0; i < frameCount; i++) {
        if (sizes[i] > 0) {
            EZWebMAppendPacket(demux, cursor, sizes[i], trackNumber);
        }
        cursor += sizes[i];
    }
}

static BOOL EZWebMIsSegmentLevel(uint32_t elementID) {
    switch (elementID) {
        case EZSeekHead: case EZInfo: case EZTracks: case EZCluster:
        case EZCues: case EZTags: case EZChapters: case EZAttachments:
            return YES;
        default:
            return NO;
    }
}

// Recursive element walk. Unknown-size master elements (Segment,
// Cluster) run to the end of their parent or to the next
// segment-level element, whichever comes first. Depth is bounded
// by the container structure, not by file size.
static void EZWebMParseRange(EZWebMDemux *demux, uint64_t start, uint64_t end, int depth) {
    if (depth > 8) return;
    EZEBMLReader reader = demux->reader;
    uint64_t pos = start;
    while (pos < end && !demux->appendFailed) {
        uint32_t elementID = 0;
        uint64_t afterID = 0;
        if (!EZEBMLReadID(reader, pos, end, &elementID, &afterID)) return;
        uint64_t size = 0;
        BOOL unknownSize = NO;
        uint64_t payload = 0;
        if (!EZEBMLReadSize(reader, afterID, end, &size, &unknownSize, &payload)) return;
        uint64_t elementEnd = unknownSize ? end : payload + size;
        if (elementEnd > end) elementEnd = end;
        if (elementEnd < payload) return;

        switch (elementID) {
            case EZEBMLID:
                demux->sawEBMLHeader = YES;
                EZWebMParseRange(demux, payload, elementEnd, depth + 1);
                break;
            case EZEBMLDocType: {
                NSString *docTypeString = EZEBMLReadString(reader, payload, elementEnd - payload);
                strncpy(demux->docType, docTypeString.UTF8String ?: "", sizeof(demux->docType) - 1);
                break;
            }
            case EZSegment:
            case EZTracks:
            case EZAudio:
            case EZInfo:
                EZWebMParseRange(demux, payload, elementEnd, depth + 1);
                break;
            case EZTrackEntry: {
                NSMutableDictionary *track = [NSMutableDictionary dictionary];
                demux->currentTrack = track;
                EZWebMParseRange(demux, payload, elementEnd, depth + 1);
                [demux->tracks addObject:track];
                demux->currentTrack = nil;
                break;
            }
            case EZTrackNumber:
                demux->currentTrack[@"number"] = @(EZEBMLReadUInt(reader, payload, elementEnd - payload));
                break;
            case EZTrackType:
                demux->currentTrack[@"type"] = @(EZEBMLReadUInt(reader, payload, elementEnd - payload));
                break;
            case EZCodecID:
                demux->currentTrack[@"codec"] = EZEBMLReadString(reader, payload, elementEnd - payload);
                break;
            case EZCodecPrivate:
                if (elementEnd > payload) {
                    demux->currentTrack[@"codecPrivate"] =
                        [NSData dataWithBytes:reader.bytes + payload
                                       length:(NSUInteger)(elementEnd - payload)];
                }
                break;
            case EZCodecDelay:
                demux->currentTrack[@"codecDelay"] = @(EZEBMLReadUInt(reader, payload, elementEnd - payload));
                break;
            case EZChannels:
                demux->currentTrack[@"channels"] = @(EZEBMLReadUInt(reader, payload, elementEnd - payload));
                break;
            case EZSamplingFrequency:
                demux->currentTrack[@"sampleRate"] = @(EZEBMLReadFloat(reader, payload, elementEnd - payload));
                break;
            case EZCluster: {
                // An unknown-size cluster ends where the next
                // segment-level element begins; scan its children
                // with that rule instead of a fixed end.
                uint64_t child = payload;
                while (child < elementEnd && !demux->appendFailed) {
                    uint32_t childID = 0;
                    uint64_t childAfterID = 0;
                    if (!EZEBMLReadID(reader, child, elementEnd, &childID, &childAfterID)) break;
                    if (unknownSize && EZWebMIsSegmentLevel(childID)) break;
                    uint64_t childSize = 0;
                    BOOL childUnknown = NO;
                    uint64_t childPayload = 0;
                    if (!EZEBMLReadSize(reader, childAfterID, elementEnd,
                                        &childSize, &childUnknown, &childPayload)) break;
                    uint64_t childEnd = childUnknown ? elementEnd : childPayload + childSize;
                    if (childEnd > elementEnd) childEnd = elementEnd;
                    if (childID == EZSimpleBlock) {
                        EZWebMParseBlock(demux, childPayload, childEnd);
                    } else if (childID == EZBlockGroup) {
                        demux->groupFirstPacket = demux->packetCount;
                        demux->groupHasBlock = NO;
                        demux->groupHasDiscardPadding = NO;
                        demux->groupDiscardPadding = 0;
                        EZWebMParseRange(demux, childPayload, childEnd, depth + 1);
                        if (demux->groupHasBlock && demux->groupHasDiscardPadding &&
                            demux->packetCount > demux->groupFirstPacket) {
                            demux->packets[demux->packetCount - 1].discardPaddingNanoseconds =
                                demux->groupDiscardPadding;
                        }
                    }
                    if (childEnd <= child) break;
                    child = childEnd;
                }
                // On append failure skip to the cluster end so
                // the outer walk terminates instead of resuming
                // at the next child of this cluster.
                pos = demux->appendFailed ? elementEnd : child;
                continue;
            }
            case EZBlock:
                demux->groupFirstPacket = demux->packetCount;
                EZWebMParseBlock(demux, payload, elementEnd);
                demux->groupHasBlock = demux->packetCount > demux->groupFirstPacket;
                break;
            case EZDiscardPadding: {
                uint64_t raw = EZEBMLReadUInt(reader, payload, elementEnd - payload);
                demux->groupDiscardPadding = (int64_t)raw;
                demux->groupHasDiscardPadding = YES;
                break;
            }
            case EZSimpleBlock:
                EZWebMParseBlock(demux, payload, elementEnd);
                break;
            default:
                break;
        }
        if (elementEnd <= pos) return;
        pos = elementEnd;
    }
}

#pragma mark - Opus packet framing

// Samples (at 48 kHz) one Opus packet decodes to, from its TOC byte:
// configuration picks the frame duration, the code picks how many
// frames are packed in. Returns 0 for a packet that cannot be valid.
static uint32_t EZOpusPacketFrames(const uint8_t *packet, uint32_t size) {
    if (!size) return 0;
    uint8_t toc = packet[0];
    int config = toc >> 3;
    int code = toc & 0x3;
    // Frame duration in 48 kHz samples per configuration (RFC 6716):
    // SILK 10/20/40/60 ms, hybrid 10/20 ms, CELT 2.5/5/10/20 ms.
    static const uint16_t durations[32] = {
        480, 960, 1920, 2880, 480, 960, 1920, 2880,
        480, 960, 1920, 2880, 480, 960, 480, 960,
        120, 240, 480, 960, 120, 240, 480, 960,
        120, 240, 480, 960, 120, 240, 480, 960,
    };
    uint32_t framesPerFrame = durations[config];
    uint32_t frameCount = 1;
    if (code == 1 || code == 2) {
        frameCount = 2;
    } else if (code == 3) {
        if (size < 2) return 0;
        frameCount = packet[1] & 0x3F;
        if (!frameCount) return 0;
    }
    uint32_t total = framesPerFrame * frameCount;
    // An Opus packet never carries more than 120 ms.
    if (total > 5760) return 0;
    return total;
}

#pragma mark - Decode + encode

typedef struct {
    const uint8_t *packet;
    uint32_t packetSize;
    uint32_t packetFrames;
    uint32_t channels;
    BOOL supplied;
    AudioStreamPacketDescription description;
} EZOpusInputContext;

// Human-readable OSStatus: printable four-character codes stay
// readable ('fmt?', 'wht?'), everything else is the number.
static NSString *EZWebMOSStatusDescription(OSStatus status) {
    uint32_t value = (uint32_t)status;
    char chars[5] = {
        (char)(value >> 24), (char)(value >> 16),
        (char)(value >> 8), (char)value, 0,
    };
    BOOL printable = YES;
    for (int i = 0; i < 4; i++) {
        if (chars[i] < 0x20 || chars[i] > 0x7E) printable = NO;
    }
    if (printable && status != 0) {
        return [NSString stringWithFormat:@"%d ('%s')", (int)status, chars];
    }
    return [NSString stringWithFormat:@"%d", (int)status];
}

static OSStatus EZOpusInputCallback(AudioConverterRef converter,
                                    UInt32 *ioNumberDataPackets,
                                    AudioBufferList *ioData,
                                    AudioStreamPacketDescription **outPacketDescriptions,
                                    void *inUserData) {
    EZOpusInputContext *context = (EZOpusInputContext *)inUserData;
    if (context->supplied || !context->packet) {
        *ioNumberDataPackets = 0;
        return noErr;
    }
    context->supplied = YES;
    *ioNumberDataPackets = 1;
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = context->channels;
    ioData->mBuffers[0].mDataByteSize = context->packetSize;
    ioData->mBuffers[0].mData = (void *)context->packet;
    context->description.mStartOffset = 0;
    // The converter is created with this packet's exact frame
    // count as mFramesPerPacket, so the packet is not variable
    // relative to the stream description: 0 means "as described".
    context->description.mVariableFramesInPacket = 0;
    context->description.mDataByteSize = context->packetSize;
    if (outPacketDescriptions) *outPacketDescriptions = &context->description;
    return noErr;
}

@implementation EZWebMConverter

+ (NSError *)converterError:(EZWebMConverterError)code
                    message:(NSString *)message
                      codec:(NSString *)codec {
    return [self converterError:code message:message codec:codec diagnostic:nil];
}

+ (NSError *)converterError:(EZWebMConverterError)code
                    message:(NSString *)message
                      codec:(NSString *)codec
                 diagnostic:(NSString *)diagnostic {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[NSLocalizedDescriptionKey] = diagnostic.length
        ? [NSString stringWithFormat:@"%@ (%@)", message, diagnostic]
        : message;
    if (codec.length) info[EZWebMConverterCodecIDKey] = codec;
    if (diagnostic.length) info[EZWebMConverterDiagnosticKey] = diagnostic;
    return [NSError errorWithDomain:EZWebMConverterErrorDomain code:code userInfo:info];
}

+ (BOOL)convertWebMAtURL:(NSURL *)sourceURL
              toM4AAtURL:(NSURL *)outputURL
                progress:(void (^)(double))progress
            shouldCancel:(BOOL (^)(void))shouldCancel
                   error:(NSError **)error {
    NSError *failure = nil;
    BOOL ok = [self runConversionFrom:sourceURL to:outputURL
                             progress:progress shouldCancel:shouldCancel
                                error:&failure];
    if (!ok) {
        [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
        if (error) *error = failure;
    }
    return ok;
}

+ (BOOL)runConversionFrom:(NSURL *)sourceURL
                       to:(NSURL *)outputURL
                 progress:(void (^)(double))progress
             shouldCancel:(BOOL (^)(void))shouldCancel
                    error:(NSError **)error {
    // Memory-mapped: a multi-gigabyte WebM costs page cache, not RAM,
    // and there is no size cap to hit.
    NSError *readError = nil;
    NSData *data = [NSData dataWithContentsOfURL:sourceURL
                                         options:NSDataReadingMappedIfSafe
                                           error:&readError];
    if (!data.length) {
        *error = [self converterError:EZWebMConverterErrorNotWebM
                              message:@"That file could not be read." codec:nil];
        return NO;
    }

    EZWebMDemux demux;
    memset(&demux, 0, sizeof(demux));
    demux.reader.bytes = data.bytes;
    demux.reader.length = data.length;
    NSMutableArray<NSMutableDictionary *> *tracks = [NSMutableArray array];
    demux.tracks = tracks;
    EZWebMParseRange(&demux, 0, data.length, 0);
    if (demux.appendFailed) {
        free(demux.packets);
        *error = [self converterError:EZWebMConverterErrorDecodeFailed
                              message:@"That WebM file is too large to convert on this device."
                                codec:nil];
        return NO;
    }

    BOOL isWebM = demux.sawEBMLHeader &&
        (strcmp(demux.docType, "webm") == 0 ||
         strcmp(demux.docType, "matroska") == 0);
    if (!isWebM) {
        free(demux.packets);
        *error = [self converterError:EZWebMConverterErrorNotWebM
            message:@"That file is not a WebM file." codec:nil
            diagnostic:[NSString stringWithFormat:
                @"container, EBML header %@, DocType '%s', %lu bytes",
                demux.sawEBMLHeader ? @"present" : @"missing",
                demux.docType, (unsigned long)data.length]];
        return NO;
    }

    // First Opus audio track wins; remember the first other audio
    // codec so the failure can name it exactly.
    NSDictionary *opusTrack = nil;
    NSString *otherAudioCodec = nil;
    for (NSDictionary *track in demux.tracks) {
        if ([track[@"type"] unsignedLongLongValue] != 2) continue;
        NSString *codec = [track[@"codec"] isKindOfClass:NSString.class] ? track[@"codec"] : @"";
        if ([codec isEqualToString:@"A_OPUS"]) { opusTrack = track; break; }
        if (!otherAudioCodec) otherAudioCodec = codec;
    }
    if (!opusTrack) {
        free(demux.packets);
        if (otherAudioCodec.length) {
            *error = [self converterError:EZWebMConverterErrorUnsupportedCodec
                message:[NSString stringWithFormat:
                    @"This WebM file's audio is %@, which iOS cannot decode. Only Opus audio can be converted on this device.",
                    otherAudioCodec]
                codec:otherAudioCodec
                diagnostic:[NSString stringWithFormat:
                    @"audio codec %@", otherAudioCodec]];
        } else {
            *error = [self converterError:EZWebMConverterErrorNoAudioTrack
                message:@"That WebM file has no audio track." codec:nil
                diagnostic:[NSString stringWithFormat:
                    @"%lu track(s), none audio",
                    (unsigned long)demux.tracks.count]];
        }
        return NO;
    }

    uint64_t trackNumber = [opusTrack[@"number"] unsignedLongLongValue];
    NSData *codecPrivate = [opusTrack[@"codecPrivate"] isKindOfClass:NSData.class]
        ? opusTrack[@"codecPrivate"] : nil;
    // OpusHead: magic(8) version(1) channels(1) pre-skip(2, LE)
    // input rate(4) output gain(2, LE, Q7.8 dB) mapping family(1).
    NSUInteger channels = [opusTrack[@"channels"] unsignedIntegerValue];
    uint32_t preSkip = 0;
    double gain = 1.0;
    if (codecPrivate.length >= 19 &&
        memcmp(codecPrivate.bytes, "OpusHead", 8) == 0) {
        const uint8_t *head = codecPrivate.bytes;
        // OpusHead's output channel count is authoritative; the
        // Matroska Channels element disagrees in some muxers, and
        // a converter created for the wrong count rejects every
        // packet.
        if (head[9]) channels = head[9];
        preSkip = (uint32_t)head[10] | ((uint32_t)head[11] << 8);
        int16_t gainQ78 = (int16_t)((uint16_t)head[16] | ((uint16_t)head[17] << 8));
        // The Q7.8 field spans about -128...+128 dB; the top of
        // that range is a multiplier in the millions and would
        // overflow the float PCM. Clamp to a sane playback range.
        double gainDecibels = gainQ78 / 256.0;
        if (gainDecibels < -60.0) gainDecibels = -60.0;
        if (gainDecibels > 24.0) gainDecibels = 24.0;
        gain = pow(10.0, gainDecibels / 20.0);
    }
    if (!channels) channels = 1;
    uint64_t codecDelay = [opusTrack[@"codecDelay"] unsignedLongLongValue];
    if (codecDelay) {
        // CodecDelay is nanoseconds of encoder delay to trim.
        // Clamp in double first: a crafted delay near 2^64 ns
        // would wrap the uint32 frame count to a small value.
        double delayFrames = (double)codecDelay * 48000.0 / 1.0e9;
        if (delayFrames > (double)UINT32_MAX) delayFrames = (double)UINT32_MAX;
        preSkip = (uint32_t)llround(delayFrames);
    }
    if (channels > 2) {
        free(demux.packets);
        *error = [self converterError:EZWebMConverterErrorUnsupportedCodec
            message:@"This WebM file's Opus audio has more than two channels, which the system Opus decoder cannot decode."
            codec:@"A_OPUS"];
        return NO;
    }

    // Count this track's packets and the end padding to trim.
    NSUInteger trackPackets = 0;
    int64_t discardNanoseconds = 0;
    for (NSUInteger i = 0; i < demux.packetCount; i++) {
        if (demux.packets[i].trackNumber != trackNumber) continue;
        trackPackets++;
        discardNanoseconds = demux.packets[i].discardPaddingNanoseconds;
    }
    if (!trackPackets) {
        free(demux.packets);
        *error = [self converterError:EZWebMConverterErrorNoAudioTrack
                              message:@"That WebM file has no audio data." codec:nil];
        return NO;
    }
    // Same clamp as CodecDelay: DiscardPadding is file-controlled
    // and its frame count must not wrap the uint32 cast.
    double discardFrameCount = discardNanoseconds > 0
        ? (double)discardNanoseconds * 48000.0 / 1.0e9 : 0;
    if (discardFrameCount > (double)UINT32_MAX) {
        discardFrameCount = (double)UINT32_MAX;
    }
    uint32_t discardFrames = (uint32_t)llround(discardFrameCount);

    // The system Opus decoder is configured for one packet
    // duration: CoreAudio does not accept a stream whose
    // frames-per-packet changes under a fixed description, so
    // the description must carry the packets' real frame count
    // (480/960/1920/2880 for 10/20/40/60 ms), not an assumed
    // 960. Find the first valid packet's count; the decode loop
    // recreates the converter if a later packet changes it.
    uint32_t firstPacketFrames = 960;
    for (NSUInteger i = 0; i < demux.packetCount; i++) {
        EZWebMPacket *packet = &demux.packets[i];
        if (packet->trackNumber != trackNumber) continue;
        if (packet->offset > demux.reader.length ||
            packet->size > demux.reader.length - packet->offset) continue;
        uint32_t frames = EZOpusPacketFrames(
            demux.reader.bytes + packet->offset, packet->size);
        if (frames) { firstPacketFrames = frames; break; }
    }

    // Decompression magic cookie: the OpusHead from CodecPrivate,
    // synthesized when the track carries none. CoreAudio's Opus
    // decoder takes its channel/pre-skip configuration from this
    // cookie; without it packet decode can fail outright.
    NSData *opusCookie = nil;
    if (codecPrivate.length >= 19 &&
        memcmp(codecPrivate.bytes, "OpusHead", 8) == 0) {
        opusCookie = codecPrivate;
    } else {
        uint8_t head[19] = {0};
        memcpy(head, "OpusHead", 8);
        head[8] = 1;
        head[9] = (uint8_t)channels;
        uint32_t cookiePreSkip = MIN(preSkip, 0xFFFF);
        head[10] = (uint8_t)(cookiePreSkip & 0xFF);
        head[11] = (uint8_t)(cookiePreSkip >> 8);
        head[12] = 0x80; head[13] = 0xBB; // 48000 little-endian
        opusCookie = [NSData dataWithBytes:head length:sizeof(head)];
    }

    // System Opus decoder: raw packets in, interleaved float PCM
    // out at the Opus native 48 kHz.
    AudioStreamBasicDescription pcmFormat;
    memset(&pcmFormat, 0, sizeof(pcmFormat));
    pcmFormat.mSampleRate = 48000;
    pcmFormat.mFormatID = kAudioFormatLinearPCM;
    pcmFormat.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    pcmFormat.mBytesPerPacket = (UInt32)(sizeof(float) * channels);
    pcmFormat.mFramesPerPacket = 1;
    pcmFormat.mBytesPerFrame = (UInt32)(sizeof(float) * channels);
    pcmFormat.mChannelsPerFrame = (UInt32)channels;
    pcmFormat.mBitsPerChannel = 32;
    __block OSStatus cookieStatus = noErr;
    AudioConverterRef (^makeConverter)(uint32_t) =
        ^AudioConverterRef(uint32_t framesPerPacket) {
        AudioStreamBasicDescription inputFormat;
        memset(&inputFormat, 0, sizeof(inputFormat));
        inputFormat.mSampleRate = 48000;
        inputFormat.mFormatID = kAudioFormatOpus;
        inputFormat.mChannelsPerFrame = (UInt32)channels;
        inputFormat.mFramesPerPacket = framesPerPacket;
        AudioConverterRef created = NULL;
        OSStatus createdStatus =
            AudioConverterNew(&inputFormat, &pcmFormat, &created);
        if (createdStatus != noErr || !created) return NULL;
        OSStatus setStatus = AudioConverterSetProperty(
            created, kAudioConverterDecompressionMagicCookie,
            (UInt32)opusCookie.length, opusCookie.bytes);
        if (setStatus != noErr) {
            // A rejected cookie must not strand the conversion:
            // fall back to a cookie-less converter and remember
            // the status for the diagnostic if decode then fails.
            cookieStatus = setStatus;
            AudioConverterDispose(created);
            created = NULL;
            if (AudioConverterNew(&inputFormat, &pcmFormat, &created) != noErr) {
                return NULL;
            }
        }
        return created;
    };
    uint32_t converterFrames = firstPacketFrames;
    AudioConverterRef converter = makeConverter(converterFrames);
    OSStatus status = converter ? noErr : kAudioConverterErr_FormatNotSupported;
    if (!converter) {
        free(demux.packets);
        *error = [self converterError:EZWebMConverterErrorDecodeFailed
            message:@"The system Opus decoder could not be created."
            codec:@"A_OPUS"
            diagnostic:[NSString stringWithFormat:
                @"decoder create, %lu channel(s), %u frames/packet, OSStatus %@",
                (unsigned long)channels, converterFrames,
                EZWebMOSStatusDescription(status)]];
        return NO;
    }

    [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
    NSError *writerError = nil;
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:outputURL
                                                      fileType:AVFileTypeAppleM4A
                                                         error:&writerError];
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVSampleRateKey: @48000,
        AVNumberOfChannelsKey: @(channels),
        AVEncoderBitRateKey: channels == 2 ? @192000 : @128000,
    };
    AVAssetWriterInput *writerInput =
        [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                           outputSettings:settings];
    writerInput.expectsMediaDataInRealTime = NO;
    if (!writer || ![writer canAddInput:writerInput]) {
        AudioConverterDispose(converter);
        free(demux.packets);
        *error = [self converterError:EZWebMConverterErrorWriteFailed
            message:writerError.localizedDescription ?: @"The M4A writer could not be created."
            codec:nil];
        return NO;
    }
    [writer addInput:writerInput];
    if (![writer startWriting]) {
        AudioConverterDispose(converter);
        free(demux.packets);
        *error = [self converterError:EZWebMConverterErrorWriteFailed
            message:writer.error.localizedDescription ?: @"The M4A writer could not start."
            codec:nil];
        return NO;
    }
    [writer startSessionAtSourceTime:kCMTimeZero];

    CMAudioFormatDescriptionRef formatDescription = NULL;
    OSStatus formatStatus = CMAudioFormatDescriptionCreate(
        kCFAllocatorDefault, &pcmFormat, 0, NULL, 0, NULL, NULL,
        &formatDescription);
    if (formatStatus != noErr || !formatDescription) {
        [writer cancelWriting];
        AudioConverterDispose(converter);
        free(demux.packets);
        *error = [self converterError:EZWebMConverterErrorWriteFailed
            message:@"The M4A writer could not be configured."
            codec:nil
            diagnostic:[NSString stringWithFormat:
                @"format description, %lu channel(s), OSStatus %@",
                (unsigned long)channels,
                EZWebMOSStatusDescription(formatStatus)]];
        return NO;
    }

    // PCM delay line: hold back one second so the end-padding trim
    // (known only from the last block) can still cut the tail, and
    // trim the encoder pre-skip off the head as it streams.
    NSMutableData *delayLine = [NSMutableData data];
    // Read offset into delayLine: flushed frames are skipped by
    // advancing the offset instead of memmoving the whole
    // one-second buffer on every packet. The buffer is compacted
    // only once the offset passes half its length, so the copy
    // cost stays proportional to the audio written. The delay
    // and end-trim semantics are unchanged: the live region is
    // always delayLine[delayOffset...].
    __block NSUInteger delayOffset = 0;
    const NSUInteger delayCapacityFrames = 48000;
    __block uint64_t framesWritten = 0;
    __block uint32_t skipRemaining = preSkip;
    __block BOOL writeFailed = NO;
    __block BOOL cancelled = NO;

    BOOL (^appendPCM)(const float *, uint32_t) = ^BOOL(const float *samples, uint32_t frames) {
        if (!frames) return YES;
        if (skipRemaining) {
            uint32_t skip = MIN(skipRemaining, frames);
            skipRemaining -= skip;
            samples += skip * channels;
            frames -= skip;
            if (!frames) return YES;
        }
        NSUInteger byteCount = (NSUInteger)frames * channels * sizeof(float);
        if (gain != 1.0) {
            float *scaled = malloc(byteCount);
            if (!scaled) return NO;
            for (NSUInteger i = 0; i < (NSUInteger)frames * channels; i++) {
                scaled[i] = (float)(samples[i] * gain);
            }
            [delayLine appendBytes:scaled length:byteCount];
            free(scaled);
        } else {
            [delayLine appendBytes:samples length:byteCount];
        }
        NSUInteger frameBytes = channels * sizeof(float);
        NSUInteger bufferedFrames = (delayLine.length - delayOffset) / frameBytes;
        if (bufferedFrames <= delayCapacityFrames) return YES;
        NSUInteger flushFrames = bufferedFrames - delayCapacityFrames;
        NSData *chunk = [delayLine subdataWithRange:
            NSMakeRange(delayOffset, flushFrames * frameBytes)];
        delayOffset += flushFrames * frameBytes;
        if (delayOffset * 2 >= delayLine.length) {
            if (delayOffset == delayLine.length) {
                delayLine.length = 0;
            } else {
                [delayLine replaceBytesInRange:NSMakeRange(0, delayOffset)
                                     withBytes:NULL length:0];
            }
            delayOffset = 0;
        }
        return [self writePCMChunk:chunk frames:flushFrames channels:channels
                formatDescription:formatDescription writer:writer
                       writerInput:writerInput framesWritten:&framesWritten
                      shouldCancel:shouldCancel cancelled:&cancelled];
    };

    EZOpusInputContext context;
    memset(&context, 0, sizeof(context));
    context.channels = (uint32_t)channels;
    float *pcmBuffer = malloc(5760 * channels * sizeof(float));
    BOOL decodeOK = pcmBuffer != NULL;
    double lastProgress = -1;
    NSUInteger packetsDone = 0;
    NSUInteger skippedPackets = 0;
    uint64_t framesDecoded = 0;
    OSStatus firstDecodeStatus = noErr;
    NSUInteger firstFailedPacket = 0;
    for (NSUInteger i = 0; decodeOK && i < demux.packetCount; i++) {
        EZWebMPacket *packet = &demux.packets[i];
        if (packet->trackNumber != trackNumber) continue;
        packetsDone++;
        if (shouldCancel && shouldCancel()) { cancelled = YES; break; }
        // Bounds first: EZOpusPacketFrames dereferences the
        // packet's first bytes, so an out-of-range packet must
        // be rejected before it is ever pointed at.
        if (packet->offset > demux.reader.length ||
            packet->size > demux.reader.length - packet->offset) {
            skippedPackets++;
            if (!firstFailedPacket) firstFailedPacket = packetsDone;
            continue;
        }
        const uint8_t *packetBytes = demux.reader.bytes + packet->offset;
        uint32_t packetFrames = EZOpusPacketFrames(packetBytes, packet->size);
        if (!packetFrames) {
            // One corrupt packet must not kill a whole file:
            // skip it and keep the audio around it. If nothing
            // ever decodes, the final diagnostic says so.
            skippedPackets++;
            if (!firstFailedPacket) firstFailedPacket = packetsDone;
            continue;
        }
        if (packetFrames != converterFrames) {
            // Packet duration changed mid-stream, which a fixed
            // CoreAudio description cannot follow: recreate the
            // decoder for the new duration instead of failing.
            AudioConverterDispose(converter);
            converterFrames = packetFrames;
            converter = makeConverter(converterFrames);
            if (!converter) {
                if (firstDecodeStatus == noErr) {
                    firstDecodeStatus = kAudioConverterErr_FormatNotSupported;
                    firstFailedPacket = packetsDone;
                }
                decodeOK = NO;
                break;
            }
        }
        context.packet = packetBytes;
        context.packetSize = packet->size;
        context.packetFrames = packetFrames;
        context.supplied = NO;
        // One packet in, its frames out; loop because the decoder
        // may hold priming samples back on the first packets.
        for (;;) {
            UInt32 outputFrames = packetFrames;
            AudioBufferList buffers;
            buffers.mNumberBuffers = 1;
            buffers.mBuffers[0].mNumberChannels = (UInt32)channels;
            buffers.mBuffers[0].mDataByteSize =
                (UInt32)(outputFrames * channels * sizeof(float));
            buffers.mBuffers[0].mData = pcmBuffer;
            status = AudioConverterFillComplexBuffer(converter, EZOpusInputCallback,
                                                     &context, &outputFrames,
                                                     &buffers, NULL);
            if (status != noErr) {
                if (firstDecodeStatus == noErr) {
                    firstDecodeStatus = status;
                    firstFailedPacket = packetsDone;
                }
                skippedPackets++;
                AudioConverterReset(converter);
                // A decoder that rejects the opening packets is
                // misconfigured for this stream, not meeting
                // corruption: fail with the OSStatus instead of
                // skipping the whole file. Later isolated
                // failures are skipped like corrupt packets,
                // bounded so a mostly-broken stream still fails.
                if ((framesDecoded == 0 && skippedPackets >= 8) ||
                    skippedPackets > 100 + trackPackets / 10) {
                    decodeOK = NO;
                }
                break;
            }
            if (outputFrames) framesDecoded += outputFrames;
            if (outputFrames && !appendPCM(pcmBuffer, outputFrames)) {
                writeFailed = !cancelled;
                decodeOK = NO;
                break;
            }
            if (context.supplied && outputFrames < packetFrames) break;
            if (!outputFrames) break;
        }
        if (progress) {
            double fraction = (double)packet->offset / (double)demux.reader.length;
            if (fraction - lastProgress > 0.01) {
                lastProgress = fraction;
                progress(MIN(1.0, fraction));
            }
        }
    }
    // Flush decoder priming so the tail is not lost.
    while (decodeOK && !cancelled) {
        context.packet = NULL;
        context.supplied = YES;
        UInt32 outputFrames = converterFrames;
        AudioBufferList buffers;
        buffers.mNumberBuffers = 1;
        buffers.mBuffers[0].mNumberChannels = (UInt32)channels;
        buffers.mBuffers[0].mDataByteSize =
            (UInt32)(outputFrames * channels * sizeof(float));
        buffers.mBuffers[0].mData = pcmBuffer;
        status = AudioConverterFillComplexBuffer(converter, EZOpusInputCallback,
                                                 &context, &outputFrames,
                                                 &buffers, NULL);
        if (status != noErr || !outputFrames) break;
        if (!appendPCM(pcmBuffer, outputFrames)) {
            writeFailed = !cancelled;
            decodeOK = NO;
            break;
        }
    }
    free(pcmBuffer);
    if (converter) AudioConverterDispose(converter);
    free(demux.packets);

    if (decodeOK && !cancelled) {
        // Trim end padding from the delay line, then write the rest.
        NSUInteger frameBytes = channels * sizeof(float);
        NSUInteger bufferedFrames = (delayLine.length - delayOffset) / frameBytes;
        NSUInteger trim = MIN((NSUInteger)discardFrames, bufferedFrames);
        NSUInteger finalFrames = bufferedFrames - trim;
        if (finalFrames) {
            NSData *chunk = [delayLine subdataWithRange:
                NSMakeRange(delayOffset, finalFrames * frameBytes)];
            if (![self writePCMChunk:chunk frames:finalFrames channels:channels
                  formatDescription:formatDescription writer:writer
                         writerInput:writerInput framesWritten:&framesWritten
                        shouldCancel:shouldCancel cancelled:&cancelled]) {
                writeFailed = !cancelled;
                decodeOK = NO;
            }
        }
    }
    if (formatDescription) CFRelease(formatDescription);

    if (cancelled) {
        [writer cancelWriting];
        *error = [self converterError:EZWebMConverterErrorCancelled
                              message:@"Conversion cancelled." codec:nil];
        return NO;
    }
    if (!decodeOK || framesWritten == 0) {
        NSString *diagnostic = writeFailed
            ? [NSString stringWithFormat:
                @"write, writer status %ld%@, %llu frames written, "
                @"%lu channel(s)",
                (long)writer.status,
                writer.error.localizedDescription
                    ? [NSString stringWithFormat:@", %@",
                        writer.error.localizedDescription] : @"",
                framesWritten, (unsigned long)channels]
            : [NSString stringWithFormat:
                @"decode, Opus %lu channel(s), %u frames/packet, "
                @"packet %lu of %lu%@, %lu skipped, %llu frames "
                @"decoded, pre-skip %u%@",
                (unsigned long)channels, converterFrames,
                (unsigned long)firstFailedPacket,
                (unsigned long)trackPackets,
                firstDecodeStatus != noErr
                    ? [NSString stringWithFormat:@", OSStatus %@",
                        EZWebMOSStatusDescription(firstDecodeStatus)] : @"",
                (unsigned long)skippedPackets, framesDecoded, preSkip,
                cookieStatus != noErr
                    ? [NSString stringWithFormat:@", cookie OSStatus %@",
                        EZWebMOSStatusDescription(cookieStatus)] : @""];
        [writer cancelWriting];
        *error = [self converterError:writeFailed
                    ? EZWebMConverterErrorWriteFailed
                    : EZWebMConverterErrorDecodeFailed
            message:writeFailed ? @"The M4A file could not be written."
                                : @"The Opus audio in that WebM file could not be decoded."
            codec:writeFailed ? nil : @"A_OPUS"
            diagnostic:diagnostic];
        return NO;
    }
    [writerInput markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (writer.status != AVAssetWriterStatusCompleted) {
        *error = [self converterError:EZWebMConverterErrorWriteFailed
            message:writer.error.localizedDescription ?: @"The M4A file could not be finished."
            codec:nil
            diagnostic:[NSString stringWithFormat:
                @"finish, writer status %ld, %llu frames written",
                (long)writer.status, framesWritten]];
        return NO;
    }
    if (progress) progress(1.0);
    return YES;
}

// Appends one interleaved float PCM chunk to the writer, waiting
// for readiness with cancellation. framesWritten is the running
// presentation-time frame count.
+ (BOOL)writePCMChunk:(NSData *)chunk
               frames:(NSUInteger)frames
             channels:(NSUInteger)channels
    formatDescription:(CMAudioFormatDescriptionRef)formatDescription
               writer:(AVAssetWriter *)writer
          writerInput:(AVAssetWriterInput *)writerInput
        framesWritten:(uint64_t *)framesWritten
         shouldCancel:(BOOL (^)(void))shouldCancel
            cancelled:(BOOL *)cancelled {
    while (!writerInput.isReadyForMoreMediaData) {
        if (writer.status != AVAssetWriterStatusWriting) return NO;
        if (shouldCancel && shouldCancel()) {
            *cancelled = YES;
            return NO;
        }
        [NSThread sleepForTimeInterval:0.005];
    }
    CMBlockBufferRef blockBuffer = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, NULL, chunk.length, kCFAllocatorDefault,
        NULL, 0, chunk.length, 0, &blockBuffer);
    if (status != noErr || !blockBuffer) return NO;
    status = CMBlockBufferReplaceDataBytes(chunk.bytes, blockBuffer, 0, chunk.length);
    CMSampleBufferRef sampleBuffer = NULL;
    if (status == noErr) {
        CMSampleTimingInfo timing;
        timing.duration = CMTimeMake(1, 48000);
        timing.presentationTimeStamp = CMTimeMake((int64_t)*framesWritten, 48000);
        timing.decodeTimeStamp = kCMTimeInvalid;
        status = CMSampleBufferCreate(kCFAllocatorDefault, blockBuffer, YES,
                                      NULL, NULL, formatDescription,
                                      (CMItemCount)frames, 1, &timing,
                                      0, NULL, &sampleBuffer);
    }
    CFRelease(blockBuffer);
    if (status != noErr || !sampleBuffer) return NO;
    BOOL appended = [writerInput appendSampleBuffer:sampleBuffer];
    CFRelease(sampleBuffer);
    if (appended) *framesWritten += frames;
    (void)channels;
    return appended;
}

@end
