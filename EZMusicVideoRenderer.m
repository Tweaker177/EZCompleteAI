// EZMusicVideoRenderer.m
// EZCompleteUI
//
// Extracted from EZPhotoGalleryViewController (the gallery's Make Music
// Video flow) so chat can render the same videos.
// AVAssetWriter H.264 at 12 fps on a canvas matching the prevailing
// input aspect (480x854 portrait, 854x480 landscape, 720x720 square),
// Ken Burns stills, GIF/WebP
// frame stepping, video-clip sampling, 0.62s animated transitions, then
// an AVMutableComposition mux of the rendered video with the audio.

#import "EZMusicVideoRenderer.h"
#import "EZImageOrientation.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import "EZAuthManager.h"
#import "EZPhotoGalleryAnalysisService.h"
#import "EZSupabaseConfig.h"
#import "helpers.h"

// Cooperative render cancellation (chat Stop button). One render runs
// at a time in practice; the flag is reset when a render starts, the
// frame loop checks it per frame, and a running export is cancelled
// through the retained session below.
static volatile BOOL EZMusicVideoRenderCancelRequested = NO;
static AVAssetExportSession *EZMusicVideoCurrentExporter = nil;

static NSError *EZMusicVideoError(NSString *message) {
    return [NSError errorWithDomain:@"EZMusicVideoRenderer" code:1 userInfo:@{
        NSLocalizedDescriptionKey: message.length ? message
            : NSLocalizedString(@"EZGallery.PleaseTryADifferentAudioFile", nil),
    }];
}

/// One full loop of an animated GIF/WebP in seconds, from its own
/// frame delays. A scene held for a whole section loops at its
/// natural speed instead of stretching one play across the hold.
/// Returns 0 when the file carries no usable timing.
static Float64 EZMusicVideoAnimatedLoopSeconds(NSString *path) {
    CGImageSourceRef source = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return 0;
    size_t frameCount = CGImageSourceGetCount(source);
    Float64 total = 0;
    for (size_t i = 0; i < frameCount; i++) {
        NSDictionary *props = (__bridge_transfer NSDictionary *)
            CGImageSourceCopyPropertiesAtIndex(source, i, NULL);
        NSDictionary *gif = [props[(id)kCGImagePropertyGIFDictionary]
            isKindOfClass:[NSDictionary class]]
            ? props[(id)kCGImagePropertyGIFDictionary] : nil;
        NSNumber *delay = [gif[(id)kCGImagePropertyGIFUnclampedDelayTime]
            isKindOfClass:[NSNumber class]]
            ? gif[(id)kCGImagePropertyGIFUnclampedDelayTime]
            : ([gif[(id)kCGImagePropertyGIFDelayTime]
                isKindOfClass:[NSNumber class]]
                ? gif[(id)kCGImagePropertyGIFDelayTime] : nil);
        // Browsers clamp sub-20ms delays; a missing delay is the
        // common 100ms default.
        total += delay ? MAX(0.02, delay.doubleValue) : 0.1;
    }
    CFRelease(source);
    return frameCount > 1 && total > 0 ? total : 0;
}

/// Cumulative end time of each animated frame, from its own delay,
/// so a hold frame holds instead of every frame getting an equal
/// share of the loop. Empty when the file carries no timing.
static NSArray<NSNumber *> *EZMusicVideoAnimatedFrameEnds(NSString *path) {
    CGImageSourceRef source = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return @[];
    size_t frameCount = CGImageSourceGetCount(source);
    NSMutableArray<NSNumber *> *ends = [NSMutableArray array];
    Float64 total = 0;
    for (size_t i = 0; i < frameCount; i++) {
        NSDictionary *props = (__bridge_transfer NSDictionary *)
            CGImageSourceCopyPropertiesAtIndex(source, i, NULL);
        NSDictionary *gif = [props[(id)kCGImagePropertyGIFDictionary]
            isKindOfClass:[NSDictionary class]]
            ? props[(id)kCGImagePropertyGIFDictionary] : nil;
        NSNumber *delay = [gif[(id)kCGImagePropertyGIFUnclampedDelayTime]
            isKindOfClass:[NSNumber class]]
            ? gif[(id)kCGImagePropertyGIFUnclampedDelayTime]
            : ([gif[(id)kCGImagePropertyGIFDelayTime]
                isKindOfClass:[NSNumber class]]
                ? gif[(id)kCGImagePropertyGIFDelayTime] : nil);
        total += delay ? MAX(0.02, delay.doubleValue) : 0.1;
        [ends addObject:@(total)];
    }
    CFRelease(source);
    return frameCount > 1 ? ends : @[];
}

static CGRect EZMusicVideoAspectFitRect(CGSize imageSize, CGRect bounds) {
    if (imageSize.width <= 0 || imageSize.height <= 0) return bounds;
    CGFloat scale = MIN(bounds.size.width / imageSize.width, bounds.size.height / imageSize.height);
    CGSize size = CGSizeMake(imageSize.width * scale, imageSize.height * scale);
    return CGRectMake(CGRectGetMidX(bounds) - size.width / 2.0,
                      CGRectGetMidY(bounds) - size.height / 2.0,
                      size.width, size.height);
}

typedef NS_ENUM(NSUInteger, EZMusicVideoTransitionStyle) {
    EZMusicVideoTransitionStyleBlend = 0,
    EZMusicVideoTransitionStyleCube,
    EZMusicVideoTransitionStyleFlip,
    EZMusicVideoTransitionStyleCurlAway,
};

// A subtle, fully-contained Ken Burns move keeps a still from looking like a
// frozen slide. Aspect fit is intentional: a landscape photo in a portrait
// movie (or the reverse) must remain fully visible rather than losing its
// edges. Animated GIFs and video clips deliberately keep their own motion.
static CGRect EZMusicVideoDrawRect(CGSize imageSize, CGRect bounds, BOOL useKenBurns,
                                   CGFloat progress, NSUInteger sourceIndex) {
    CGRect rect = EZMusicVideoAspectFitRect(imageSize, bounds);
    if (!useKenBurns) return rect;

    // Do not use a cosine ease-in here: its zero starting velocity made the
    // first few frames look static. A linear move is visibly underway from
    // frame one, then arrives cleanly at the full fit rect at the end.
    CGFloat travel = MIN(1.0, MAX(0.0, progress));
    BOOL zoomOut = (sourceIndex % 3) == 1;
    // Both endpoints are <= 1.0, guaranteeing that no part of an image is
    // clipped while it moves. It scales from 90% to 100%, or the reverse.
    CGFloat scale = zoomOut ? (1.0 - 0.10 * travel) : (0.90 + 0.10 * travel);
    rect = CGRectMake(CGRectGetMidX(rect) - rect.size.width * scale * 0.5,
                      CGRectGetMidY(rect) - rect.size.height * scale * 0.5,
                      rect.size.width * scale, rect.size.height * scale);

    CGFloat directionX = (sourceIndex % 2) ? -1.0 : 1.0;
    CGFloat directionY = (sourceIndex % 4 < 2) ? -1.0 : 1.0;
    CGFloat pan = zoomOut ? travel : (1.0 - travel);
    CGFloat availableX = MAX(0.0, (bounds.size.width - rect.size.width) * 0.5);
    CGFloat availableY = MAX(0.0, (bounds.size.height - rect.size.height) * 0.5);
    rect.origin.x += directionX * availableX * 0.72 * pan;
    rect.origin.y += directionY * availableY * 0.72 * pan;
    return rect;
}

static void EZDrawMusicVideoImage(CGContextRef context, CGImageRef image, CGRect bounds,
                                  BOOL useKenBurns, CGFloat motionProgress,
                                  NSUInteger sourceIndex, CGFloat alpha) {
    if (!context || !image || alpha <= 0.0) return;
    CGContextSaveGState(context);
    CGContextSetAlpha(context, MIN(1.0, MAX(0.0, alpha)));
    CGSize imageSize = CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image));
    CGContextDrawImage(context,
                       EZMusicVideoDrawRect(imageSize, bounds, useKenBurns,
                                            motionProgress, sourceIndex), image);
    CGContextRestoreGState(context);
}

static void EZDrawMusicVideoImageTransformed(CGContextRef context, CGImageRef image,
                                             CGRect bounds, BOOL useKenBurns,
                                             CGFloat motionProgress, NSUInteger sourceIndex,
                                             CGFloat scaleX, CGFloat scaleY,
                                             CGFloat translationX, CGFloat translationY,
                                             CGFloat alpha) {
    CGContextSaveGState(context);
    CGContextTranslateCTM(context, CGRectGetMidX(bounds) + translationX,
                          CGRectGetMidY(bounds) + translationY);
    CGContextScaleCTM(context, MAX(0.01, scaleX), MAX(0.01, scaleY));
    CGContextTranslateCTM(context, -CGRectGetMidX(bounds), -CGRectGetMidY(bounds));
    EZDrawMusicVideoImage(context, image, bounds, useKenBurns, motionProgress, sourceIndex, alpha);
    CGContextRestoreGState(context);
}

// These transitions are rendered directly into the video frame rather than
// through Core Animation, which keeps export deterministic on-device. Cube,
// flip, and curl-away are intentionally compact, 2D approximations of their
// familiar 3D counterparts so they remain inexpensive at every frame.
static void EZDrawMusicVideoTransition(CGContextRef context, CGImageRef outgoing,
                                       BOOL outgoingKenBurns, CGFloat outgoingProgress,
                                       NSUInteger outgoingIndex, CGImageRef incoming,
                                       BOOL incomingKenBurns, CGFloat incomingProgress,
                                       NSUInteger incomingIndex, CGRect bounds,
                                       EZMusicVideoTransitionStyle style, CGFloat progress) {
    CGFloat p = MIN(1.0, MAX(0.0, progress));
    switch (style) {
        case EZMusicVideoTransitionStyleCube:
            EZDrawMusicVideoImageTransformed(context, outgoing, bounds, outgoingKenBurns,
                outgoingProgress, outgoingIndex, 1.0 - 0.65 * p, 1.0,
                -bounds.size.width * 0.32 * p, 0, 1.0);
            EZDrawMusicVideoImageTransformed(context, incoming, bounds, incomingKenBurns,
                incomingProgress, incomingIndex, 0.35 + 0.65 * p, 1.0,
                bounds.size.width * 0.32 * (1.0 - p), 0, p);
            break;

        case EZMusicVideoTransitionStyleFlip:
            // Keep a faint destination layer underneath so the midpoint never
            // flashes black while the outgoing face is edge-on.
            EZDrawMusicVideoImage(context, incoming, bounds, incomingKenBurns,
                                  incomingProgress, incomingIndex, 0.25 + 0.35 * p);
            if (p < 0.5) {
                EZDrawMusicVideoImageTransformed(context, outgoing, bounds, outgoingKenBurns,
                    outgoingProgress, outgoingIndex, 1.0 - 2.0 * p, 1.0,
                    0, 0, 1.0);
            } else {
                EZDrawMusicVideoImageTransformed(context, incoming, bounds, incomingKenBurns,
                    incomingProgress, incomingIndex, 2.0 * p - 1.0, 1.0,
                    0, 0, 1.0);
            }
            break;

        case EZMusicVideoTransitionStyleCurlAway:
            EZDrawMusicVideoImage(context, incoming, bounds, incomingKenBurns,
                                  incomingProgress, incomingIndex, 1.0);
            EZDrawMusicVideoImageTransformed(context, outgoing, bounds, outgoingKenBurns,
                outgoingProgress, outgoingIndex, 1.0 - 0.22 * p, 1.0 - 0.10 * p,
                bounds.size.width * 0.18 * p, -bounds.size.height * 0.05 * p,
                1.0 - 0.78 * p);
            break;

        case EZMusicVideoTransitionStyleBlend:
        default:
            EZDrawMusicVideoImage(context, outgoing, bounds, outgoingKenBurns,
                                  outgoingProgress, outgoingIndex, 1.0);
            EZDrawMusicVideoImage(context, incoming, bounds, incomingKenBurns,
                                  incomingProgress, incomingIndex, p);
            break;
    }
}

static EZMusicVideoTransitionStyle EZMusicVideoStyleForTransition(EZMusicVideoTransition transition,
                                                                  NSUInteger sourceIndex) {
    switch (transition) {
        case EZMusicVideoTransitionBlend: return EZMusicVideoTransitionStyleBlend;
        case EZMusicVideoTransitionCube:  return EZMusicVideoTransitionStyleCube;
        case EZMusicVideoTransitionFlip:  return EZMusicVideoTransitionStyleFlip;
        case EZMusicVideoTransitionCurl:  return EZMusicVideoTransitionStyleCurlAway;
        case EZMusicVideoTransitionAuto:
        default: return (EZMusicVideoTransitionStyle)(sourceIndex % 4);
    }
}

// EZCompleteAI wordmark watermark, bottom-right on every canvas aspect:
// full strength from the very first frame (so the thumbnail/poster frame
// carries it too) through the opening seconds, fades out, then returns
// for the ending and stays full on the final frame. Short videos carry
// it throughout. Every render path (chat tool, gallery, lyric-synced,
// generated/reference audio) funnels through this one frame loop, so
// drawing it here covers them all.
static CGFloat EZMusicVideoWatermarkAlpha(Float64 timeline, Float64 totalSeconds) {
    const Float64 segment = 4.0, fade = 0.5;
    if (totalSeconds <= segment * 2.0) return 0.95;
    if (timeline < segment) {
        if (timeline > segment - fade) return 0.95 * ((segment - timeline) / fade);
        return 0.95;
    }
    Float64 remaining = totalSeconds - timeline;
    if (remaining < segment) {
        if (remaining > segment - fade) return 0.95 * ((segment - remaining) / fade);
        return 0.95;
    }
    return 0.0;
}

static void EZDrawMusicVideoWatermark(CGContextRef context, CGRect bounds, CGFloat alpha) {
    if (!context || alpha <= 0.01 || bounds.size.width <= 0) return;
    // Scale with the canvas (480 portrait / 720 square / 854 landscape,
    // plus mixed-aspect sizes) so the wordmark reads the same relative
    // size in every orientation instead of shrinking on landscape.
    CGFloat fontSize = MAX(18.0, MIN(38.0, bounds.size.width * 0.046));
    static CTLineRef line = NULL;
    static CGFloat lineWidth = 0, lineAscent = 0, lineDescent = 0, cachedFontSize = 0;
    CTLineRef drawLine = NULL;
    CGFloat drawWidth = 0, drawAscent = 0, drawDescent = 0;
    @synchronized ([EZMusicVideoRenderer class]) {
        if (!line || fabs(cachedFontSize - fontSize) > 0.5) {
            CTFontRef font = CTFontCreateWithName(CFSTR("AvenirNext-DemiBoldItalic"), fontSize, NULL);
            if (!font) font = CTFontCreateWithName(CFSTR("Helvetica-Bold"), fontSize, NULL);
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            CGFloat goldComponents[4] = {1.0, 0.78, 0.20, 1.0};
            CGFloat whiteComponents[4] = {1.0, 1.0, 1.0, 1.0};
            CGColorRef gold = space ? CGColorCreate(space, goldComponents) : NULL;
            CGColorRef white = space ? CGColorCreate(space, whiteComponents) : NULL;
            // A NULL in the attributes literal below would throw inside
            // the render loop; no watermark beats a crashed paid render.
            if (font && space && gold && white) {
                NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
                    initWithString:@"EZCompleteAI"
                        attributes:@{(id)kCTFontAttributeName: (__bridge id)font,
                                     (id)kCTForegroundColorAttributeName: (__bridge id)white}];
                [text addAttribute:(id)kCTForegroundColorAttributeName
                             value:(__bridge id)gold range:NSMakeRange(0, 2)];
                CTLineRef newLine = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
                if (newLine) {
                    if (line) CFRelease(line);
                    line = newLine;
                    CGFloat ascent = 0, descent = 0;
                    lineWidth = (CGFloat)CTLineGetTypographicBounds(line, &ascent, &descent, NULL);
                    lineAscent = ascent;
                    lineDescent = descent;
                    cachedFontSize = fontSize;
                }
            }
            if (gold) CGColorRelease(gold);
            if (white) CGColorRelease(white);
            if (space) CGColorSpaceRelease(space);
            if (font) CFRelease(font);
        }
    // Retain across the draw: a concurrent render at another aspect
    // could swap the cached line out from under this frame.
    drawLine = line ? (CTLineRef)CFRetain(line) : NULL;
    drawWidth = lineWidth; drawAscent = lineAscent; drawDescent = lineDescent;
    }
    if (!drawLine || drawWidth <= 0) {
        if (drawLine) CFRelease(drawLine);
        return;
    }
    CGFloat margin = MAX(12.0, bounds.size.width * 0.03);
    CGFloat padX = fontSize * 0.45;
    CGFloat padY = fontSize * 0.28;
    // Italic glyphs lean past the measured advance; extra right room
    // keeps the "AI" off the edge (same fix as dubbing/win clips).
    CGFloat rightMargin = margin + (drawAscent + drawDescent) * 0.35;
    CGFloat textX = CGRectGetMaxX(bounds) - drawWidth - rightMargin;
    // Bitmap-context origin is bottom-left, so a small y is the bottom.
    CGFloat baselineY = CGRectGetMinY(bounds) + margin * 0.55 + padY + drawDescent;
    CGRect backing = CGRectMake(textX - padX,
                                baselineY - drawDescent - padY,
                                drawWidth + padX * 2.0,
                                drawAscent + drawDescent + padY * 2.0);
    CGContextSaveGState(context);
    // Dark backing pill, matching the dubbed-video watermark: white text
    // alone disappears on bright photos.
    CGContextSetAlpha(context, alpha);
    CGPathRef pill = CGPathCreateWithRoundedRect(backing, fontSize * 0.35, fontSize * 0.35, NULL);
    if (pill) {
        CGContextAddPath(context, pill);
        CGContextSetRGBFillColor(context, 0, 0, 0, 0.38);
        CGContextFillPath(context);
        CGPathRelease(pill);
    }
    CGContextSetShadowWithColor(context, CGSizeMake(0, -1), 3.0,
        [UIColor colorWithWhite:0 alpha:0.65].CGColor);
    CGContextSetTextPosition(context, textX, baselineY);
    CTLineDraw(drawLine, context);
    CFRelease(drawLine);
    CGContextRestoreGState(context);
}


// Lyric captions: the sung line for this moment, bottom-center in a
// translucent pill above the watermark. Caption timing is independent
// of the visual timeline (one visual can span several lyric lines, and
// the first visual may hold through an intro before singing starts),
// so captions carry their own start/end from transcription or from
// timestamped lyrics. Text wraps at full size, never truncates; only
// a very long line steps the font down, and only until it fits.
static NSString *EZMusicVideoCaptionText(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]]) return @"";
    NSString *text = [raw stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // Drop section markers ([Chorus], [Bridge]...) — structure, not sung.
    while ([text hasPrefix:@"["]) {
        NSRange close = [text rangeOfString:@"]"];
        if (close.location == NSNotFound || close.location > 40) break;
        text = [[text substringFromIndex:close.location + 1]
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    return text;
}

/// Normalizes caption segments ({start, end, text}) for display:
/// sorted, deduplicated by start and text, ends clamped to the track
/// and to the next line, malformed ends (missing, zero, or before the
/// start) repaired from the line's own length, and a long
/// instrumental gap after a line never freezes its caption on screen
/// for the whole gap -- the caption holds for about as long as the
/// line takes to sing, then clears.
static NSArray<NSDictionary *> *EZMusicVideoNormalizedCaptions(
        NSArray<NSDictionary *> *rawCaptions, double trackSeconds) {
    NSMutableArray<NSDictionary *> *sorted = [NSMutableArray array];
    for (NSDictionary *caption in rawCaptions) {
        if (![caption isKindOfClass:[NSDictionary class]]) continue;
        NSString *text = EZMusicVideoCaptionText(caption[@"text"]);
        if (!text.length) continue;
        id startValue = caption[@"start"];
        if (![startValue respondsToSelector:@selector(doubleValue)]) continue;
        double start = [startValue doubleValue];
        if (!isfinite(start) || start < 0) continue;
        if (trackSeconds > 0 && start >= trackSeconds) continue;
        id endValue = caption[@"end"];
        double end = [endValue respondsToSelector:@selector(doubleValue)]
            ? [endValue doubleValue] : 0;
        [sorted addObject:@{@"start": @(start), @"end": @(end),
                            @"text": text}];
    }
    [sorted sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double av = [a[@"start"] doubleValue], bv = [b[@"start"] doubleValue];
        if (av != bv) return av < bv ? NSOrderedAscending : NSOrderedDescending;
        // Same start: the fuller line wins the dedupe below.
        NSUInteger al = [a[@"text"] length], bl = [b[@"text"] length];
        return al > bl ? NSOrderedAscending
            : al < bl ? NSOrderedDescending : NSOrderedSame;
    }];
    NSMutableArray<NSDictionary *> *captions = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSUInteger i = 0; i < sorted.count; i++) {
        NSDictionary *caption = sorted[i];
        double start = [caption[@"start"] doubleValue];
        NSString *key = [NSString stringWithFormat:@"%.2f|%@",
            start, [caption[@"text"] lowercaseString]];
        if ([seen containsObject:key]) continue;
        // A second, different line at the exact same start cannot
        // both display; keep the first (fullest) one.
        NSString *startKey = [NSString stringWithFormat:@"%.2f", start];
        if ([seen containsObject:startKey]) continue;
        [seen addObject:key];
        [seen addObject:startKey];
        NSUInteger words = [[caption[@"text"]
            componentsSeparatedByCharactersInSet:
                [NSCharacterSet whitespaceCharacterSet]]
            filteredArrayUsingPredicate:
                [NSPredicate predicateWithFormat:@"length > 0"]].count;
        double sungSeconds = MAX(2.5, MIN(15.0, 2.0 + (double)words * 0.7));
        double end = [caption[@"end"] doubleValue];
        if (!isfinite(end) || end <= start) end = start + sungSeconds;
        double nextStart = i + 1 < sorted.count
            ? [sorted[i + 1][@"start"] doubleValue] : -1;
        // Trust a real timed end (a held line keeps its caption);
        // the sung-length estimate only caps a caption that would
        // otherwise freeze across a long instrumental gap.
        if (end > start + sungSeconds &&
            (nextStart < 0 || nextStart - start > 20.0) &&
            end - start > 20.0) {
            end = start + sungSeconds;
        }
        if (nextStart > start) end = MIN(end, nextStart);
        if (trackSeconds > 0) end = MIN(end, trackSeconds);
        if (end > start) {
            [captions addObject:@{@"start": @(start), @"end": @(end),
                                  @"text": caption[@"text"]}];
        }
    }
    return captions;
}

static CGFloat EZMusicVideoCaptionLineWidth(NSString *line, CTFontRef font) {
    if (!line.length || !font) return 0;
    NSDictionary *attrs = @{(id)kCTFontAttributeName: (__bridge id)font};
    NSAttributedString *text = [[NSAttributedString alloc]
        initWithString:line attributes:attrs];
    CTLineRef ctLine = CTLineCreateWithAttributedString(
        (__bridge CFAttributedStringRef)text);
    if (!ctLine) return 0;
    CGFloat width = (CGFloat)CTLineGetTypographicBounds(ctLine, NULL, NULL, NULL);
    CFRelease(ctLine);
    return width;
}

static NSArray<NSString *> *EZMusicVideoCaptionWrap(NSString *text,
                                                    CGFloat fontSize,
                                                    CGFloat maxWidth) {
    CTFontRef font = CTFontCreateWithName(CFSTR("Helvetica-Bold"), fontSize, NULL);
    if (!font) return @[text];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *current = @"";
    for (NSString *word in [text componentsSeparatedByCharactersInSet:
             [NSCharacterSet whitespaceCharacterSet]]) {
        if (!word.length) continue;
        NSString *piece = word;
        // A single word wider than the pill splits by character rather
        // than truncating.
        while (EZMusicVideoCaptionLineWidth(piece, font) > maxWidth &&
               piece.length > 1) {
            NSUInteger cut = piece.length - 1;
            while (cut > 1 && EZMusicVideoCaptionLineWidth(
                       [piece substringToIndex:cut], font) > maxWidth) cut--;
            // Never split a composed character (emoji, accents) in half.
            cut = [piece rangeOfComposedCharacterSequencesForRange:
                NSMakeRange(0, cut)].length;
            if (cut >= piece.length) {
                // One composed character wider than the pill: emit it
                // whole (over-wide) rather than splitting it in half.
                cut = [piece rangeOfComposedCharacterSequenceAtIndex:0].length;
                if (cut >= piece.length) break;
            }
            if (current.length) { [lines addObject:current]; current = @""; }
            [lines addObject:[piece substringToIndex:cut]];
            piece = [piece substringFromIndex:cut];
        }
        NSString *candidate = current.length
            ? [NSString stringWithFormat:@"%@ %@", current, piece] : piece;
        if (current.length &&
            EZMusicVideoCaptionLineWidth(candidate, font) > maxWidth) {
            [lines addObject:current];
            current = piece;
        } else {
            current = candidate;
        }
    }
    if (current.length) [lines addObject:current];
    CFRelease(font);
    return lines.count ? lines : @[text];
}

static void EZDrawMusicVideoCaption(CGContextRef context, CGRect bounds,
                                    NSString *rawText, CGFloat alpha,
                                    NSMutableDictionary *layoutCache) {
    NSString *text = EZMusicVideoCaptionText(rawText);
    if (!context || !text.length || alpha <= 0.01) return;
    NSString *cacheKey = [NSString stringWithFormat:@"%.0fx%.0f|%@",
        bounds.size.width, bounds.size.height, text];
    NSDictionary *layout = layoutCache[cacheKey];
    if (!layout) {
        CGFloat maxTextWidth = MAX(120.0, bounds.size.width - 76.0);
        CGFloat fontSize = MIN(36.0, MAX(26.0,
            MIN(bounds.size.width, bounds.size.height) * 0.0625));
        NSArray<NSString *> *lines = EZMusicVideoCaptionWrap(text, fontSize, maxTextWidth);
        while (fontSize > 14.0 &&
               (lines.count > 4 ||
                lines.count * fontSize * 1.25 > bounds.size.height * 0.34)) {
            fontSize = MAX(14.0, fontSize - 2.0);
            lines = EZMusicVideoCaptionWrap(text, fontSize, maxTextWidth);
        }
        layout = @{@"lines": lines, @"fontSize": @(fontSize)};
        layoutCache[cacheKey] = layout;
    }
    NSArray<NSString *> *lines = layout[@"lines"];
    CGFloat fontSize = [layout[@"fontSize"] doubleValue];
    CTFontRef font = CTFontCreateWithName(CFSTR("Helvetica-Bold"), fontSize, NULL);
    if (!font) return;
    CGFloat lineHeight = fontSize * 1.25;
    CGFloat textWidth = 0;
    for (NSString *line in lines) {
        textWidth = MAX(textWidth, EZMusicVideoCaptionLineWidth(line, font));
    }
    CGFloat pillWidth = MIN(bounds.size.width - 32.0, textWidth + 36.0);
    CGFloat pillHeight = lines.count * lineHeight + 22.0;
    // Bottom-left origin: sit above the watermark pill, whose top
    // rises with canvas width (a fixed 54 overlapped it on square and
    // landscape canvases).
    CGFloat watermarkFont = MAX(18.0, MIN(38.0, bounds.size.width * 0.046));
    CGFloat watermarkTop = MAX(12.0, bounds.size.width * 0.03) * 0.55 +
        watermarkFont * 1.25 + watermarkFont * 0.56;
    CGRect pill = CGRectMake(CGRectGetMidX(bounds) - pillWidth / 2.0,
                             CGRectGetMinY(bounds) + MAX(54.0, watermarkTop + 10.0),
                             pillWidth, pillHeight);
    CGContextSaveGState(context);
    CGContextSetAlpha(context, MIN(1.0, MAX(0.0, alpha)));
    CGPathRef pillPath = [UIBezierPath bezierPathWithRoundedRect:pill
                                                    cornerRadius:16.0].CGPath;
    CGContextAddPath(context, pillPath);
    CGContextSetRGBFillColor(context, 0.02, 0.02, 0.05, 0.58);
    CGContextFillPath(context);
    CGContextAddPath(context, pillPath);
    CGContextSetRGBStrokeColor(context, 1.0, 0.78, 0.20, 0.35);
    CGContextSetLineWidth(context, 1.0);
    CGContextStrokePath(context);
    CGContextSetShadowWithColor(context, CGSizeMake(0, -1), 3.0,
        [UIColor colorWithWhite:0 alpha:0.8].CGColor);
    CGFloat ascent = CTFontGetAscent(font);
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *line = lines[i];
        NSDictionary *attrs = @{
            (id)kCTFontAttributeName: (__bridge id)font,
            (id)kCTForegroundColorAttributeName: (__bridge id)UIColor.whiteColor.CGColor,
        };
        NSAttributedString *attributed = [[NSAttributedString alloc]
            initWithString:line attributes:attrs];
        CTLineRef ctLine = CTLineCreateWithAttributedString(
            (__bridge CFAttributedStringRef)attributed);
        if (!ctLine) continue;
        CGFloat width = (CGFloat)CTLineGetTypographicBounds(ctLine, NULL, NULL, NULL);
        CGFloat baseline = CGRectGetMaxY(pill) - 11.0 - ascent - i * lineHeight;
        CGContextSetTextPosition(context,
            CGRectGetMidX(pill) - width / 2.0, baseline);
        CTLineDraw(ctLine, context);
        CFRelease(ctLine);
    }
    CGContextRestoreGState(context);
    CFRelease(font);
}


// Song title card: exact title (+ artist when known) centered in the
// upper third on a navy/gold pill, shown with the watermark's timing
// (opening seconds and ending, full on first/last frames) so a viewer
// always knows what song this is -- the watermark alone never said.
// Text wraps at full size via the caption wrapper; never truncates.
static void EZDrawMusicVideoTitleCard(CGContextRef context, CGRect bounds,
                                      NSString *title, NSString *artist,
                                      CGFloat alpha) {
    NSString *cleanTitle = [title isKindOfClass:[NSString class]]
        ? [title stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    NSString *cleanArtist = [artist isKindOfClass:[NSString class]]
        ? [artist stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (!context || alpha <= 0.01 || (!cleanTitle.length && !cleanArtist.length)) return;
    CGFloat maxTextWidth = MAX(120.0, bounds.size.width - 76.0);
    CGFloat titleFontSize = MIN(44.0, MAX(30.0,
        MIN(bounds.size.width, bounds.size.height) * 0.075));
    NSArray<NSString *> *titleLines = cleanTitle.length
        ? EZMusicVideoCaptionWrap(cleanTitle, titleFontSize, maxTextWidth) : @[];
    while (titleFontSize > 18.0 && titleLines.count > 3) {
        titleFontSize = MAX(18.0, titleFontSize - 2.0);
        titleLines = EZMusicVideoCaptionWrap(cleanTitle, titleFontSize, maxTextWidth);
    }
    CGFloat artistFontSize = MAX(18.0, titleFontSize * 0.62);
    NSArray<NSString *> *artistLines = cleanArtist.length
        ? EZMusicVideoCaptionWrap(cleanArtist, artistFontSize, maxTextWidth) : @[];
    CTFontRef titleFont = CTFontCreateWithName(CFSTR("Helvetica-Bold"), titleFontSize, NULL);
    CTFontRef artistFont = CTFontCreateWithName(CFSTR("Helvetica"), artistFontSize, NULL);
    if (!titleFont || !artistFont) {
        if (titleFont) CFRelease(titleFont);
        if (artistFont) CFRelease(artistFont);
        return;
    }
    CGFloat titleLineHeight = titleFontSize * 1.25;
    CGFloat artistLineHeight = artistFontSize * 1.25;
    CGFloat textWidth = 0;
    for (NSString *line in titleLines) {
        textWidth = MAX(textWidth, EZMusicVideoCaptionLineWidth(line, titleFont));
    }
    for (NSString *line in artistLines) {
        textWidth = MAX(textWidth, EZMusicVideoCaptionLineWidth(line, artistFont));
    }
    CGFloat gap = (titleLines.count && artistLines.count) ? 8.0 : 0.0;
    CGFloat pillWidth = MIN(bounds.size.width - 32.0, textWidth + 44.0);
    CGFloat pillHeight = titleLines.count * titleLineHeight +
        artistLines.count * artistLineHeight + gap + 30.0;
    // Upper third, clear of lyric captions and the watermark at bottom.
    CGFloat pillTop = CGRectGetMaxY(bounds) - MAX(36.0, bounds.size.height * 0.10);
    CGRect pill = CGRectMake(CGRectGetMidX(bounds) - pillWidth / 2.0,
                             pillTop - pillHeight, pillWidth, pillHeight);
    CGContextSaveGState(context);
    CGContextSetAlpha(context, MIN(1.0, MAX(0.0, alpha)));
    CGPathRef pillPath = [UIBezierPath bezierPathWithRoundedRect:pill
                                                    cornerRadius:18.0].CGPath;
    CGContextAddPath(context, pillPath);
    CGContextSetRGBFillColor(context, 0.02, 0.02, 0.05, 0.66);
    CGContextFillPath(context);
    CGContextAddPath(context, pillPath);
    CGContextSetRGBStrokeColor(context, 1.0, 0.78, 0.20, 0.55);
    CGContextSetLineWidth(context, 1.5);
    CGContextStrokePath(context);
    CGContextSetShadowWithColor(context, CGSizeMake(0, -1), 3.0,
        [UIColor colorWithWhite:0 alpha:0.8].CGColor);
    CGFloat cursorTop = CGRectGetMaxY(pill) - 15.0;
    for (NSUInteger i = 0; i < titleLines.count; i++) {
        NSString *line = titleLines[i];
        NSDictionary *attrs = @{
            (id)kCTFontAttributeName: (__bridge id)titleFont,
            (id)kCTForegroundColorAttributeName: (__bridge id)UIColor.whiteColor.CGColor,
        };
        NSAttributedString *attributed = [[NSAttributedString alloc]
            initWithString:line attributes:attrs];
        CTLineRef ctLine = CTLineCreateWithAttributedString(
            (__bridge CFAttributedStringRef)attributed);
        if (!ctLine) continue;
        CGFloat width = (CGFloat)CTLineGetTypographicBounds(ctLine, NULL, NULL, NULL);
        CGContextSetTextPosition(context, CGRectGetMidX(pill) - width / 2.0,
            cursorTop - CTFontGetAscent(titleFont) - i * titleLineHeight);
        CTLineDraw(ctLine, context);
        CFRelease(ctLine);
    }
    cursorTop -= titleLines.count * titleLineHeight + gap;
    for (NSUInteger i = 0; i < artistLines.count; i++) {
        NSString *line = artistLines[i];
        NSDictionary *attrs = @{
            (id)kCTFontAttributeName: (__bridge id)artistFont,
            (id)kCTForegroundColorAttributeName:
                (__bridge id)[UIColor colorWithRed:1.0 green:0.78 blue:0.20 alpha:1.0].CGColor,
        };
        NSAttributedString *attributed = [[NSAttributedString alloc]
            initWithString:line attributes:attrs];
        CTLineRef ctLine = CTLineCreateWithAttributedString(
            (__bridge CFAttributedStringRef)attributed);
        if (!ctLine) continue;
        CGFloat width = (CGFloat)CTLineGetTypographicBounds(ctLine, NULL, NULL, NULL);
        CGContextSetTextPosition(context, CGRectGetMidX(pill) - width / 2.0,
            cursorTop - CTFontGetAscent(artistFont) - i * artistLineHeight);
        CTLineDraw(ctLine, context);
        CFRelease(ctLine);
    }
    CGContextRestoreGState(context);
    CFRelease(titleFont);
    CFRelease(artistFont);
}

// Canvas follows the prevailing input aspect: a landscape-majority set
// renders landscape, portrait renders portrait, square renders square.
// Sources are probed UPRIGHT (EXIF/content-corrected image size, video
// natural size with its preferred transform applied) — probing stored
// pixels would miscount exactly the rotated photos this fixes. Majority
// bucket wins; ties break by planned screen time, then median ratio. No
// majority (mixed set) uses the median ratio, clamped 9:16..16:9.
static CGSize EZMusicVideoCanvasSize(NSArray<NSString *> *paths,
                                     NSArray<NSNumber *> *durations,
                                     NSArray *generators) {
    NSUInteger counts[3] = {0, 0, 0};          // portrait, square, landscape
    double screenTime[3] = {0, 0, 0};
    NSMutableArray<NSNumber *> *ratios = [NSMutableArray array];
    for (NSUInteger i = 0; i < paths.count; i++) {
        CGSize size = CGSizeZero;
        id generator = generators[i];
        if (generator != [NSNull null]) {
            AVAssetTrack *track = [[(AVAssetImageGenerator *)generator asset]
                tracksWithMediaType:AVMediaTypeVideo].firstObject;
            if (track) {
                size = CGSizeApplyAffineTransform(track.naturalSize,
                                                  track.preferredTransform);
                size = CGSizeMake(fabs(size.width), fabs(size.height));
            }
        } else {
            CGImageRef probe = [EZImageOrientation
                copyUprightImageAtPath:paths[i] frameIndex:0 maxPixelSize:512];
            if (probe) {
                size = CGSizeMake(CGImageGetWidth(probe), CGImageGetHeight(probe));
                CGImageRelease(probe);
            }
        }
        if (size.width <= 0 || size.height <= 0) continue;
        double ratio = size.width / size.height;
        [ratios addObject:@(ratio)];
        NSUInteger bucket = ratio < 0.9 ? 0 : (ratio > 1.11 ? 2 : 1);
        counts[bucket] += 1;
        screenTime[bucket] += durations[i].doubleValue;
    }
    if (!ratios.count) return CGSizeMake(480, 854);
    NSArray<NSNumber *> *sorted = [ratios sortedArrayUsingSelector:@selector(compare:)];
    double median = sorted[sorted.count / 2].doubleValue;
    if (sorted.count % 2 == 0) {
        median = (sorted[sorted.count / 2 - 1].doubleValue + median) / 2.0;
    }
    NSUInteger winner = 0;
    for (NSUInteger bucket = 1; bucket < 3; bucket++) {
        if (counts[bucket] > counts[winner] ||
            (counts[bucket] == counts[winner] &&
             screenTime[bucket] > screenTime[winner])) {
            winner = bucket;
        }
    }
    if (counts[winner] * 2 > ratios.count) {
        if (winner == 2) return CGSizeMake(854, 480);
        if (winner == 1) return CGSizeMake(720, 720);
        return CGSizeMake(480, 854);
    }
    double ratio = MIN(16.0 / 9.0, MAX(9.0 / 16.0, median));
    NSInteger width, height;
    if (ratio >= 1.0) {
        height = 480;
        width = MIN(854, (NSInteger)lround(480.0 * ratio));
    } else {
        width = 480;
        height = MIN(854, (NSInteger)lround(480.0 / ratio));
    }
    // H.264 needs even dimensions.
    return CGSizeMake(width - (width % 2), height - (height % 2));
}

@implementation EZMusicVideoRenderer

+ (NSURL *)silentWAVURLForSeconds:(NSUInteger)seconds {
    const uint32_t rate = 44100; const uint16_t channels = 2, bits = 16;
    uint32_t frames = (uint32_t)(MAX(10, seconds) * rate), dataBytes = frames * channels * (bits / 8), riffSize = 36 + dataBytes;
    NSMutableData *data = [NSMutableData dataWithLength:44 + dataBytes]; uint8_t *p = data.mutableBytes;
    memcpy(p, "RIFF", 4); memcpy(p + 8, "WAVEfmt ", 8); uint32_t fmt = 16, byteRate = rate * channels * 2; uint16_t pcm = 1, align = channels * 2;
    memcpy(p + 4, &riffSize, 4); memcpy(p + 16, &fmt, 4); memcpy(p + 20, &pcm, 2); memcpy(p + 22, &channels, 2); memcpy(p + 24, &rate, 4); memcpy(p + 28, &byteRate, 4); memcpy(p + 32, &align, 2); memcpy(p + 34, &bits, 2); memcpy(p + 36, "data", 4); memcpy(p + 40, &dataBytes, 4);
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"ez-silent-%@.wav", NSUUID.UUID.UUIDString]]]; [data writeToURL:url atomically:YES]; return url;
}

+ (void)renderWithTimeline:(NSArray<NSDictionary *> *)timeline
                  audioURL:(NSURL *)audioURL
                transition:(EZMusicVideoTransition)transition
        maxDurationSeconds:(double)maxDurationSeconds
           outputDirectory:(NSString *)outputDirectory
                completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    [self renderWithTimeline:timeline audioURL:audioURL transition:transition
        maxDurationSeconds:maxDurationSeconds outputDirectory:outputDirectory
                     title:nil artist:nil completion:completion];
}

+ (void)renderWithTimeline:(NSArray<NSDictionary *> *)timeline
                  audioURL:(NSURL *)audioURL
                transition:(EZMusicVideoTransition)transition
        maxDurationSeconds:(double)maxDurationSeconds
           outputDirectory:(NSString *)outputDirectory
                     title:(NSString *)title
                    artist:(NSString *)artist
                completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    [self renderWithTimeline:timeline audioURL:audioURL transition:transition
        maxDurationSeconds:maxDurationSeconds outputDirectory:outputDirectory
                     title:title artist:artist watermarkEnabled:YES
                completion:completion];
}

+ (void)renderWithTimeline:(NSArray<NSDictionary *> *)timeline
                  audioURL:(NSURL *)audioURL
                transition:(EZMusicVideoTransition)transition
        maxDurationSeconds:(double)maxDurationSeconds
           outputDirectory:(NSString *)outputDirectory
                     title:(NSString *)title
                    artist:(NSString *)artist
          watermarkEnabled:(BOOL)watermarkEnabled
                completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSDictionary *entry in timeline) {
        NSString *path = [entry[@"path"] isKindOfClass:[NSString class]] ? entry[@"path"] : nil;
        if (path.length) [paths addObject:path];
    }
    [self ez_renderWithSourcePaths:paths timeline:timeline audioURL:audioURL
                        transition:transition secondsPerImage:0
                maxDurationSeconds:maxDurationSeconds
                   outputDirectory:outputDirectory title:title artist:artist
                  watermarkEnabled:watermarkEnabled
                        completion:completion];
}

+ (void)renderWithSourcePaths:(NSArray<NSString *> *)paths
                     audioURL:(NSURL *)audioURL
                   transition:(EZMusicVideoTransition)transition
              secondsPerImage:(double)secondsPerImage
           maxDurationSeconds:(double)maxDurationSeconds
              outputDirectory:(NSString *)outputDirectory
                   completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    [self renderWithSourcePaths:paths audioURL:audioURL transition:transition
              secondsPerImage:secondsPerImage maxDurationSeconds:maxDurationSeconds
              outputDirectory:outputDirectory title:nil artist:nil
                   completion:completion];
}

+ (void)renderWithSourcePaths:(NSArray<NSString *> *)paths
                     audioURL:(NSURL *)audioURL
                   transition:(EZMusicVideoTransition)transition
              secondsPerImage:(double)secondsPerImage
           maxDurationSeconds:(double)maxDurationSeconds
              outputDirectory:(NSString *)outputDirectory
                     title:(NSString *)title
                    artist:(NSString *)artist
                completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    [self renderWithSourcePaths:paths audioURL:audioURL transition:transition
              secondsPerImage:secondsPerImage maxDurationSeconds:maxDurationSeconds
              outputDirectory:outputDirectory title:title artist:artist
             watermarkEnabled:YES completion:completion];
}

+ (void)renderWithSourcePaths:(NSArray<NSString *> *)paths
                     audioURL:(NSURL *)audioURL
                   transition:(EZMusicVideoTransition)transition
              secondsPerImage:(double)secondsPerImage
           maxDurationSeconds:(double)maxDurationSeconds
              outputDirectory:(NSString *)outputDirectory
                     title:(NSString *)title
                    artist:(NSString *)artist
          watermarkEnabled:(BOOL)watermarkEnabled
                completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    [self ez_renderWithSourcePaths:paths timeline:nil audioURL:audioURL
                        transition:transition secondsPerImage:secondsPerImage
                maxDurationSeconds:maxDurationSeconds
                   outputDirectory:outputDirectory title:title artist:artist
                  watermarkEnabled:watermarkEnabled
                        completion:completion];
}

+ (void)cancelCurrentRender {
    EZMusicVideoRenderCancelRequested = YES;
    AVAssetExportSession *exporter = EZMusicVideoCurrentExporter;
    if (exporter.status == AVAssetExportSessionStatusExporting ||
        exporter.status == AVAssetExportSessionStatusWaiting) {
        [exporter cancelExport];
    }
}

+ (BOOL)imagePathLikelyHasVisibleText:(NSString *)path {
    if (!path.length) return NO;
    NSString *name = path.lastPathComponent.lowercaseString;
    for (NSString *hint in @[@"album", @"cover-art", @"cover_art", @"poster",
                             @"logo", @"title-card", @"title_card"]) {
        if ([name containsString:hint]) return YES;
    }
    NSDictionary *descriptions = [[EZPhotoGalleryAnalysisService sharedService]
        manifestDescriptionsForPaths:@[path]];
    NSDictionary *entry = [descriptions[path] isKindOfClass:[NSDictionary class]]
        ? descriptions[path] : nil;
    if (!entry) return NO;
    NSMutableString *haystack = [NSMutableString string];
    if ([entry[@"summary"] isKindOfClass:[NSString class]]) {
        [haystack appendFormat:@"%@ ", entry[@"summary"]];
    }
    if ([entry[@"tags"] isKindOfClass:[NSArray class]]) {
        for (id tag in entry[@"tags"]) {
            if ([tag isKindOfClass:[NSString class]]) [haystack appendFormat:@"%@ ", tag];
        }
    }
    NSString *text = haystack.lowercaseString;
    // "no text" / "text-free" describe the absence we want, not a hit.
    for (NSString *negation in @[@"no visible text", @"no text", @"text-free",
                                 @"text free", @"without text"]) {
        text = [text stringByReplacingOccurrencesOfString:negation withString:@" "];
    }
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:
            @"\\b(text|words?|lettering|typography|logo|signage|poster|captions?|watermark|album cover|cover art|album artwork|single artwork|title card|written|sign reading|reads)\b"
        options:0 error:nil];
    return regex && [regex firstMatchInString:text options:0
        range:NSMakeRange(0, text.length)] != nil;
}

+ (void)ez_renderWithSourcePaths:(NSArray<NSString *> *)paths
                        timeline:(NSArray<NSDictionary *> *)timeline
                        audioURL:(NSURL *)audioURL
                      transition:(EZMusicVideoTransition)transition
                 secondsPerImage:(double)secondsPerImage
              maxDurationSeconds:(double)maxDurationSeconds
                 outputDirectory:(NSString *)outputDirectory
                           title:(NSString *)title
                          artist:(NSString *)artist
                watermarkEnabled:(BOOL)watermarkEnabled
                      completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (!completion) return;
    EZMusicVideoRenderCancelRequested = NO;
    if (!audioURL || !paths.count || !outputDirectory.length) {
        completion(nil, EZMusicVideoError(NSLocalizedString(@"EZGallery.CouldNotRenderTheSelectedMedia", nil)));
        return;
    }
    // Hard pacing ceiling: no visual -- still, GIF or video --
    // holds past about four seconds when anything else exists to
    // cut to. Nine seconds of one GIF was the complaint; six was
    // still too long.
    __block double stillSeconds = secondsPerImage > 0 ? MIN(4.0, MAX(1.0, secondsPerImage)) : 3.5;
    // Exactly one completion, whichever path wins; late failures after a
    // success (or a second failure) must not re-enter the caller.
    __block BOOL finished = NO;
    void (^finish)(NSURL *, NSError *) = ^(NSURL *videoURL, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished) return;
            finished = YES;
            completion(videoURL, error);
        });
    };
    void (^fail)(NSString *, NSArray<NSURL *> *) = ^(NSString *message, NSArray<NSURL *> *cleanupURLs) {
        for (NSURL *url in cleanupURLs) {
            if (url) [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        }
        finish(nil, EZMusicVideoError(message));
    };

    AVURLAsset *audioAsset = [AVURLAsset URLAssetWithURL:audioURL options:@{
        AVURLAssetPreferPreciseDurationAndTimingKey: @YES,
    }];

    // File-provider copies sometimes report a duration before their tracks are
    // readable. Load both values first; otherwise the old code could create a
    // perfectly good silent render and then try to export it with no audio.
    [audioAsset loadValuesAsynchronouslyForKeys:@[@"duration", @"tracks"] completionHandler:^{
        NSError *audioError = nil;
        for (NSString *key in @[@"duration", @"tracks"]) {
            if ([audioAsset statusOfValueForKey:key error:&audioError] != AVKeyValueStatusLoaded) {
                fail(
                    audioError.localizedDescription ?: NSLocalizedString(@"EZGallery.TheSelectedFileDoesNotContain", nil)
                                               , @[]);
                return;
            }
        }

        AVAssetTrack *audioTrack = [audioAsset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        Float64 seconds = CMTimeGetSeconds(audioAsset.duration);
        if (maxDurationSeconds > 0 && isfinite(seconds)) seconds = MIN(seconds, maxDurationSeconds);
        if (!audioTrack || !isfinite(seconds) || seconds <= 0) {
            fail(NSLocalizedString(@"EZGallery.TheSelectedFileDoesNotContain", nil)
                                           , @[]);
            return;
        }

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{

            // Render temporary video outside the gallery. Previously this was
            // saved in the gallery directory, so a failed mux left a visible,
            // silent intermediate movie behind.
            NSInteger fps = 12;
            // Normalize to contiguous timed entries. Uniform mode is a
            // timeline of equal stills / natural clip lengths; lyric mode
            // carries explicit starts. Gaps hold the previous source by
            // stretching it to the next start; overlaps trim to it.
            NSMutableArray<NSString *> *entryPaths = [NSMutableArray array];
            NSMutableArray<NSNumber *> *durations = [NSMutableArray array];
            NSMutableArray<NSNumber *> *entryStarts = [NSMutableArray array];
            NSMutableArray<NSNumber *> *entrySourceStarts = [NSMutableArray array];
            // 0 means no explicit end: play to the end of the clip.
            NSMutableArray<NSNumber *> *entrySourceEnds = [NSMutableArray array];
            // Caption segments ride the timeline (planner attaches the
            // full segment list; direct entries may carry one lyric).
            NSMutableArray<NSDictionary *> *captions = [NSMutableArray array];
            if (timeline.count) {
                // Captions are independent of the visual entries: a
                // caption rides its own timing even when the entry
                // carrying it has a missing file or is dropped from
                // the visual timeline below.
                NSMutableArray<NSDictionary *> *rawCaptions = [NSMutableArray array];
                for (NSDictionary *entry in timeline) {
                    if (![entry isKindOfClass:[NSDictionary class]]) continue;
                    NSArray *entryCaptions = [entry[@"captions"]
                        isKindOfClass:[NSArray class]] ? entry[@"captions"] : nil;
                    for (NSDictionary *caption in entryCaptions) {
                        if (![caption isKindOfClass:[NSDictionary class]]) continue;
                        [rawCaptions addObject:@{
                            @"start": caption[@"start_seconds"] ?: caption[@"start"] ?: @0,
                            @"end": caption[@"end_seconds"] ?: caption[@"end"] ?: @0,
                            @"text": [caption[@"text"] isKindOfClass:[NSString class]]
                                ? caption[@"text"] : caption[@"lyric"] ?: @"",
                        }];
                    }
                    if (!entryCaptions.count) {
                        NSString *lyric = EZMusicVideoCaptionText(entry[@"lyric"]);
                        if (lyric.length) {
                            double lyricStart = [entry[@"lyric_start_seconds"]
                                    respondsToSelector:@selector(doubleValue)]
                                ? [entry[@"lyric_start_seconds"] doubleValue]
                                : ([entry[@"start_seconds"]
                                        respondsToSelector:@selector(doubleValue)]
                                    ? [entry[@"start_seconds"] doubleValue] : 0);
                            double lyricEnd = [entry[@"lyric_end_seconds"]
                                    respondsToSelector:@selector(doubleValue)]
                                ? [entry[@"lyric_end_seconds"] doubleValue] : 0;
                            [rawCaptions addObject:@{@"start": @(lyricStart),
                                @"end": @(lyricEnd), @"text": lyric}];
                        }
                    }
                }
                [captions addObjectsFromArray:
                    EZMusicVideoNormalizedCaptions(rawCaptions, seconds)];
                NSMutableArray<NSDictionary *> *sorted = [NSMutableArray array];
                for (NSDictionary *entry in timeline) {
                    NSString *path = [entry[@"path"] isKindOfClass:[NSString class]] ? entry[@"path"] : nil;
                    if (path.length && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
                        [sorted addObject:entry];
                    }
                }
                [sorted sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    double av = [a[@"start_seconds"] respondsToSelector:@selector(doubleValue)] ? [a[@"start_seconds"] doubleValue] : 0;
                    double bv = [b[@"start_seconds"] respondsToSelector:@selector(doubleValue)] ? [b[@"start_seconds"] doubleValue] : 0;
                    return av < bv ? NSOrderedAscending : av > bv ? NSOrderedDescending : NSOrderedSame;
                }];
                // Entries clustered closer than half a second would
                // flash; the later one is dropped here (the planner's
                // repair already merged such clusters keeping the
                // preferred scene) instead of being shifted onto a
                // lyric it does not illustrate.
                NSMutableArray<NSDictionary *> *kept = [NSMutableArray array];
                double lastKeptStart = -1;
                for (NSDictionary *entry in sorted) {
                    double start = [entry[@"start_seconds"]
                            respondsToSelector:@selector(doubleValue)]
                        ? MAX(0.0, [entry[@"start_seconds"] doubleValue]) : 0;
                    if (kept.count && start >= seconds) continue;
                    if (kept.count && start < lastKeptStart + 0.5) continue;
                    [kept addObject:entry];
                    lastKeptStart = start;
                }
                sorted = kept;
                double cursorStart = 0;
                for (NSUInteger i = 0; i < sorted.count; i++) {
                    NSDictionary *entry = sorted[i];
                    double start = [entry[@"start_seconds"] respondsToSelector:@selector(doubleValue)]
                        ? MAX(0.0, [entry[@"start_seconds"] doubleValue]) : cursorStart;
                    if (i == 0) start = 0; // first visual holds from the top
                    double duration = [entry[@"duration_seconds"] respondsToSelector:@selector(doubleValue)]
                        ? [entry[@"duration_seconds"] doubleValue] : stillSeconds;
                    duration = MAX(0.5, duration > 0 ? duration : stillSeconds);
                    if (i + 1 < sorted.count) {
                        double nextStart = [sorted[i + 1][@"start_seconds"] respondsToSelector:@selector(doubleValue)]
                            ? [sorted[i + 1][@"start_seconds"] doubleValue] : start + duration;
                        nextStart = MIN(nextStart, seconds);
                        if (nextStart > start + 0.5) duration = nextStart - start;
                    }
                    duration = MIN(duration, seconds - start);
                    if (i + 1 == sorted.count) duration = seconds - start;
                    [entryPaths addObject:entry[@"path"]];
                    [entryStarts addObject:@(start)];
                    [durations addObject:@(duration)];
                    double sourceStart = [entry[@"source_start_seconds"] respondsToSelector:@selector(doubleValue)]
                        ? MAX(0.0, [entry[@"source_start_seconds"] doubleValue]) : 0;
                    double sourceEnd = [entry[@"source_end_seconds"] respondsToSelector:@selector(doubleValue)]
                        ? MAX(0.0, [entry[@"source_end_seconds"] doubleValue]) : 0;
                    if (sourceEnd > 0 && sourceEnd <= sourceStart) sourceEnd = 0;
                    [entrySourceStarts addObject:@(sourceStart)];
                    [entrySourceEnds addObject:@(sourceEnd)];
                    cursorStart = start;
                }
            }
            if (!entryPaths.count && paths.count) {
                // Uniform mode cycles the set at the pacing ceiling
                // instead of stretching a small set across a long
                // track. Generation and gallery fill normally supply
                // enough distinct visuals that cycling rarely shows;
                // when it does, a returning visual beats a nine-
                // second hold every time.
                double cursorStart = 0;
                NSUInteger cycleIndex = 0;
                // Each return to a video continues where its last
                // scene stopped, so one long source supplies a run
                // of different timestamp ranges instead of replaying
                // its opening seconds on every cut. The offset wraps
                // only once the clip is exhausted and the track
                // still needs visuals.
                NSMutableDictionary<NSString *, NSNumber *> *videoOffsets =
                    [NSMutableDictionary dictionary];
                while (cursorStart < seconds - 0.25) {
                    NSString *path = paths[cycleIndex % paths.count];
                    cycleIndex++;
                    BOOL video = [@[@"mov", @"mp4", @"m4v", @"avi"] containsObject:path.pathExtension.lowercaseString];
                    Float64 duration = stillSeconds;
                    double sourceStart = 0;
                    double sourceEnd = 0;
                    if (video) {
                        AVURLAsset *clip = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
                        Float64 clipSeconds = CMTimeGetSeconds(clip.duration);
                        if (isfinite(clipSeconds) && clipSeconds > 0) {
                            sourceStart = videoOffsets[path].doubleValue;
                            if (sourceStart >= clipSeconds - 0.25) sourceStart = 0;
                            duration = MAX(0.5, MIN(clipSeconds - sourceStart, 4.0));
                            sourceEnd = sourceStart + duration;
                            videoOffsets[path] = @(sourceEnd);
                        } else {
                            duration = stillSeconds;
                        }
                    }
                    duration = MIN(duration, seconds - cursorStart);
                    if (sourceEnd > sourceStart) {
                        sourceEnd = sourceStart + duration;
                    }
                    [entryPaths addObject:path];
                    [entryStarts addObject:@(cursorStart)];
                    [durations addObject:@(duration)];
                    [entrySourceStarts addObject:@(sourceStart)];
                    [entrySourceEnds addObject:@(sourceEnd)];
                    cursorStart += duration;
                    // A lone still or GIF has nothing to cut to; a
                    // lone video keeps slicing into new ranges.
                    if (paths.count == 1 && sourceEnd <= sourceStart) break;
                }
            }
            // Render-time ceiling backstop: whatever the planner,
            // repair or a supplied timeline produced, a hold longer
            // than four seconds is subdivided here with other
            // visuals already in the video (never the same visual
            // back to back), so no path can stretch one GIF or
            // still across a verse. A single-visual video is the
            // only case that still holds, because there is nothing
            // to cut to.
            {
                // A visual is a path plus its timestamp range: the
                // same video at a different range is a real cut, so
                // a timeline built from one long source still gets
                // its holds subdivided instead of stretching.
                NSMutableArray<NSDictionary *> *distinctVisuals =
                    [NSMutableArray array];
                for (NSUInteger i = 0; i < entryPaths.count; i++) {
                    NSDictionary *visual = @{
                        @"path": entryPaths[i],
                        @"source_start": entrySourceStarts[i],
                        @"source_end": entrySourceEnds[i],
                    };
                    if (![distinctVisuals containsObject:visual]) {
                        [distinctVisuals addObject:visual];
                    }
                }
                if (distinctVisuals.count > 1) {
                    NSMutableArray<NSString *> *cappedPaths = [NSMutableArray array];
                    NSMutableArray<NSNumber *> *cappedStarts = [NSMutableArray array];
                    NSMutableArray<NSNumber *> *cappedDurations = [NSMutableArray array];
                    NSMutableArray<NSNumber *> *cappedSourceStarts = [NSMutableArray array];
                    NSMutableArray<NSNumber *> *cappedSourceEnds = [NSMutableArray array];
                    NSUInteger rotation = 0;
                    for (NSUInteger i = 0; i < entryPaths.count; i++) {
                        // Where each visual's range left off within
                        // this hold, keyed by path plus range: a
                        // filler (or the held visual itself) returning
                        // for the next chunk continues its range
                        // instead of restarting it. Scoped to the
                        // hold, so a scene returning later in the
                        // song still starts at its planned slice.
                        NSMutableDictionary<NSString *, NSNumber *> *sourceCursors =
                            [NSMutableDictionary dictionary];
                        double start = entryStarts[i].doubleValue;
                        double remaining = durations[i].doubleValue;
                        double rangeStart = entrySourceStarts[i].doubleValue;
                        double rangeEnd = entrySourceEnds[i].doubleValue;
                        NSString *path = entryPaths[i];
                        while (remaining > 4.0) {
                            double chunk = MIN(3.5, remaining - 2.0);
                            if (chunk < 2.0) chunk = remaining / 2.0;
                            NSString *cursorKey = [NSString stringWithFormat:
                                @"%@|%f|%f", path, rangeStart, rangeEnd];
                            double sourceStart = sourceCursors[cursorKey]
                                ? sourceCursors[cursorKey].doubleValue : rangeStart;
                            [cappedPaths addObject:path];
                            [cappedStarts addObject:@(start)];
                            [cappedDurations addObject:@(chunk)];
                            [cappedSourceStarts addObject:@(sourceStart)];
                            [cappedSourceEnds addObject:@(rangeEnd)];
                            start += chunk;
                            remaining -= chunk;
                            // Advance this visual's cursor by the
                            // chunk just shown, wrapping inside its
                            // range only when the scene outlasts it,
                            // so a start never lands past the end.
                            double nextStart = sourceStart + chunk;
                            if (rangeEnd > rangeStart && nextStart >= rangeEnd) {
                                nextStart = rangeStart + fmod(
                                    nextStart - rangeStart,
                                    rangeEnd - rangeStart);
                            }
                            sourceCursors[cursorKey] = @(nextStart);
                            // The filler keeps its own range; it
                            // never restarts at the top of its file
                            // just because it is filling a hold.
                            NSDictionary *nextVisual = nil;
                            for (NSUInteger tries = 0;
                                 tries < distinctVisuals.count; tries++) {
                                NSDictionary *candidate = distinctVisuals[
                                    rotation % distinctVisuals.count];
                                rotation++;
                                BOOL sameAsCurrent =
                                    [candidate[@"path"] isEqualToString:path] &&
                                    [candidate[@"source_start"] doubleValue] == rangeStart &&
                                    [candidate[@"source_end"] doubleValue] == rangeEnd;
                                BOOL sameAsLast = cappedPaths.count &&
                                    [candidate[@"path"] isEqualToString:cappedPaths.lastObject] &&
                                    [candidate[@"source_start"] doubleValue] ==
                                        cappedSourceStarts.lastObject.doubleValue &&
                                    [candidate[@"source_end"] doubleValue] ==
                                        cappedSourceEnds.lastObject.doubleValue;
                                if (!sameAsCurrent && !sameAsLast) {
                                    nextVisual = candidate;
                                    break;
                                }
                            }
                            if (nextVisual) {
                                path = nextVisual[@"path"];
                                rangeStart = [nextVisual[@"source_start"] doubleValue];
                                rangeEnd = [nextVisual[@"source_end"] doubleValue];
                            }
                            // Nothing else to cut to: the same
                            // visual continues, and its cursor above
                            // already holds where the chunk stopped
                            // (wrapped inside the range, never past
                            // its end).
                        }
                        NSString *finalCursorKey = [NSString stringWithFormat:
                            @"%@|%f|%f", path, rangeStart, rangeEnd];
                        double finalSourceStart = sourceCursors[finalCursorKey]
                            ? sourceCursors[finalCursorKey].doubleValue : rangeStart;
                        [cappedPaths addObject:path];
                        [cappedStarts addObject:@(start)];
                        [cappedDurations addObject:@(MAX(0.5, remaining))];
                        [cappedSourceStarts addObject:@(finalSourceStart)];
                        [cappedSourceEnds addObject:@(rangeEnd)];
                        double finalNext = finalSourceStart + MAX(0.5, remaining);
                        if (rangeEnd > rangeStart && finalNext >= rangeEnd) {
                            finalNext = rangeStart + fmod(
                                finalNext - rangeStart, rangeEnd - rangeStart);
                        }
                        sourceCursors[finalCursorKey] = @(finalNext);
                    }
                    entryPaths = cappedPaths;
                    entryStarts = cappedStarts;
                    durations = cappedDurations;
                    entrySourceStarts = cappedSourceStarts;
                    entrySourceEnds = cappedSourceEnds;
                }
            }
            double cycleDuration = 0;
            for (NSUInteger i = 0; i < entryPaths.count; i++) {
                cycleDuration = MAX(cycleDuration, entryStarts[i].doubleValue + durations[i].doubleValue);
            }
            if (cycleDuration <= 0) cycleDuration = stillSeconds;
            [captions sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                double av = [a[@"start"] doubleValue], bv = [b[@"start"] doubleValue];
                return av < bv ? NSOrderedAscending : av > bv ? NSOrderedDescending : NSOrderedSame;
            }];
            NSMutableDictionary *captionLayoutCache = [NSMutableDictionary dictionary];
            NSMutableArray *generators = [NSMutableArray array];
            NSMutableArray<NSNumber *> *stillImageFlags = [NSMutableArray array];
            NSMutableArray<NSNumber *> *loopSeconds = [NSMutableArray array];
            // One generator and loop length per source path: the
            // same video or GIF returning at many timestamps shares
            // them instead of reopening the file for every entry.
            // Rendering reads frames on one thread, so sharing a
            // generator across entries is safe.
            NSMutableDictionary<NSString *, AVAssetImageGenerator *> *generatorByPath =
                [NSMutableDictionary dictionary];
            NSMutableDictionary<NSString *, NSNumber *> *loopByPath =
                [NSMutableDictionary dictionary];
            for (NSString *path in entryPaths) {
                BOOL video = [@[@"mov", @"mp4", @"m4v", @"avi"] containsObject:path.pathExtension.lowercaseString];
                AVAssetImageGenerator *generator = generatorByPath[path];
                if (video && !generator) {
                    AVURLAsset *clipAsset =
                        [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
                    generator = [[AVAssetImageGenerator alloc] initWithAsset:clipAsset];
                    generator.appliesPreferredTrackTransform = YES;
                    generatorByPath[path] = generator;
                }
                [generators addObject:generator ?: (id)[NSNull null]];
                NSString *extension = path.pathExtension.lowercaseString;
                BOOL stillImage = !video && ![@[@"gif", @"webp"] containsObject:extension];
                [stillImageFlags addObject:@(stillImage)];
                // Motion sources loop at natural speed for however
                // long the entry holds (a chorus scene returning, a
                // section-length hold); stills have no loop.
                NSNumber *cachedLoop = loopByPath[path];
                Float64 loop = cachedLoop ? cachedLoop.doubleValue : 0;
                if (!cachedLoop) {
                    if (video) {
                        Float64 clipSeconds = CMTimeGetSeconds(generator.asset.duration);
                        if (isfinite(clipSeconds) && clipSeconds > 0) loop = clipSeconds;
                    } else if (!stillImage) {
                        loop = EZMusicVideoAnimatedLoopSeconds(path);
                    }
                    loopByPath[path] = @(loop);
                }
                [loopSeconds addObject:@(loop)];
            }

            CGSize canvasSize = EZMusicVideoCanvasSize(entryPaths, durations, generators);
            NSInteger outputWidth = (NSInteger)canvasSize.width;
            NSInteger outputHeight = (NSInteger)canvasSize.height;
            NSURL *tempURL = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                stringByAppendingPathComponent:[NSString stringWithFormat:@"ez-video-render-%@.mp4", NSUUID.UUID.UUIDString]]];
            [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];

            NSError *writerError = nil;
            AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:tempURL
                                                                fileType:AVFileTypeMPEG4
                                                                   error:&writerError];
            if (!writer) {
                fail(writerError.localizedDescription , @[tempURL]);
                return;
            }
            NSDictionary *settings = @{
                AVVideoCodecKey: AVVideoCodecTypeH264,
                AVVideoWidthKey: @(outputWidth), AVVideoHeightKey: @(outputHeight),
                AVVideoCompressionPropertiesKey: @{ AVVideoAverageBitRateKey: @1800000 }
            };
            AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
            input.expectsMediaDataInRealTime = NO;
            NSDictionary *pixelAttrs = @{
                (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                (id)kCVPixelBufferWidthKey: @(outputWidth),
                (id)kCVPixelBufferHeightKey: @(outputHeight),
            };
            AVAssetWriterInputPixelBufferAdaptor *adaptor = [[AVAssetWriterInputPixelBufferAdaptor alloc]
                initWithAssetWriterInput:input sourcePixelBufferAttributes:pixelAttrs];
            if (![writer canAddInput:input]) {
                fail(NSLocalizedString(@"EZGallery.TheVideoEncoderIsUnavailable", nil)
                                               , @[tempURL]);
                return;
            }
            [writer addInput:input];
            if (![writer startWriting]) {
                fail(writer.error.localizedDescription
                                               , @[tempURL]);
                return;
            }
            [writer startSessionAtSourceTime:kCMTimeZero];

            // Stills decode once, upright, and are reused every frame they
            // appear in. The old raw CGImageSourceCreateImageAtIndex decode
            // ignored EXIF orientation, putting portrait photos sideways
            // and EXIF-3 images upside down; EZImageOrientation bakes EXIF
            // in, then applies its cached Vision content check for images
            // whose pixels themselves are rotated. Animated GIF/WebP frames
            // use the same upright decode per frame; the content decision
            // is judged once from the first frame, so all frames turn
            // together.
            // Keyed by path so duplicate entries share one decoded still;
            // each stored pointer owns one retain, released once below.
            NSMutableDictionary<NSString *, NSValue *> *stillCache = [NSMutableDictionary dictionary];
            NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *animatedEndsCache = [NSMutableDictionary dictionary];
            // Decoded-frame cache budgeted by bytes, not by scene or
            // frame count: eviction only costs a re-decode, so no
            // video is ever shortened or simplified to fit the cache.
            // Least-recently-used frames go first; the frame being
            // drawn is always retained by its caller, so evicting the
            // cache's own retain mid-draw is safe.
            NSMutableArray<NSString *> *cacheOrder = [NSMutableArray array];
            NSMutableDictionary<NSString *, NSNumber *> *cacheBytes =
                [NSMutableDictionary dictionary];
            __block NSUInteger cacheTotalBytes = 0;
            const NSUInteger kEZMusicVideoFrameCacheBudget = 96 * 1024 * 1024;
            void (^cacheTouch)(NSString *) = ^(NSString *key) {
                [cacheOrder removeObject:key];
                [cacheOrder addObject:key];
            };
            void (^cacheInsert)(NSString *, CGImageRef) =
                ^(NSString *key, CGImageRef image) {
                NSUInteger bytes = (NSUInteger)CGImageGetBytesPerRow(image) *
                    (NSUInteger)CGImageGetHeight(image);
                NSValue *previous = stillCache[key];
                if (previous) {
                    cacheTotalBytes -= cacheBytes[key].unsignedIntegerValue;
                    CGImageRelease((CGImageRef)[previous pointerValue]);
                }
                stillCache[key] = [NSValue valueWithPointer:(void *)image];
                cacheBytes[key] = @(bytes);
                cacheTotalBytes += bytes;
                cacheTouch(key);
                while (cacheTotalBytes > kEZMusicVideoFrameCacheBudget &&
                       cacheOrder.count > 1) {
                    NSString *victim = cacheOrder.firstObject;
                    if ([victim isEqualToString:key]) break;
                    [cacheOrder removeObjectAtIndex:0];
                    NSValue *victimValue = stillCache[victim];
                    if (victimValue) {
                        CGImageRelease((CGImageRef)[victimValue pointerValue]);
                        [stillCache removeObjectForKey:victim];
                    }
                    cacheTotalBytes -= cacheBytes[victim].unsignedIntegerValue;
                    [cacheBytes removeObjectForKey:victim];
                }
            };
            CGImageRef (^copyFrameForSource)(NSUInteger, Float64) = ^CGImageRef(NSUInteger sourceIndex, Float64 sourceTime) {
                NSString *sourcePath = entryPaths[sourceIndex];
                AVAssetImageGenerator *sourceGenerator = (id)generators[sourceIndex];
                if ((id)sourceGenerator != (id)[NSNull null]) {
                    Float64 loop = loopSeconds[sourceIndex].doubleValue;
                    double rangeStart = entrySourceStarts[sourceIndex].doubleValue;
                    double rangeEnd = entrySourceEnds[sourceIndex].doubleValue;
                    if (loop > 0) {
                        // Wrap both bounds together, preserving the
                        // range's length: a range entirely past the
                        // clip's end lands on the same-length slice
                        // inside it instead of expanding to the end.
                        double rangeLength = rangeEnd - rangeStart;
                        if (rangeStart >= loop) rangeStart = fmod(rangeStart, loop);
                        rangeEnd = rangeLength > 0
                            ? MIN(rangeStart + rangeLength, loop) : loop;
                    }
                    Float64 clipTime;
                    if (rangeEnd > rangeStart) {
                        // Only this scene's slice of the source: a
                        // scene that outlasts its range loops inside
                        // the range instead of playing past its end
                        // or jumping back to the top of the file.
                        clipTime = rangeStart + fmod(
                            MAX(0.0, sourceTime - rangeStart),
                            rangeEnd - rangeStart);
                    } else {
                        clipTime = loop > 0
                            ? fmod(MAX(0.0, sourceTime), loop)
                            : MAX(0.0, sourceTime);
                    }
                    return [sourceGenerator copyCGImageAtTime:CMTimeMakeWithSeconds(clipTime, 600)
                                                     actualTime:nil error:nil];
                }
                if (stillImageFlags[sourceIndex].boolValue) {
                    NSValue *cached = stillCache[sourcePath];
                    if (cached) {
                        cacheTouch(sourcePath);
                        return CGImageRetain((CGImageRef)[cached pointerValue]);
                    }
                    CGImageRef image = [EZImageOrientation
                        copyUprightImageAtPath:sourcePath
                                    frameIndex:0
                                  maxPixelSize:1024];
                    if (image) {
                        cacheInsert(sourcePath, image);
                        return CGImageRetain(image);
                    }
                    return nil;
                }
                NSArray<NSNumber *> *frameEnds = animatedEndsCache[sourcePath];
                if (!frameEnds) {
                    frameEnds = EZMusicVideoAnimatedFrameEnds(sourcePath);
                    animatedEndsCache[sourcePath] = frameEnds;
                }
                size_t frameCount = frameEnds.count;
                if (frameCount == 0) {
                    CGImageSourceRef imageSource = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:sourcePath], NULL);
                    if (!imageSource) return nil;
                    frameCount = CGImageSourceGetCount(imageSource);
                    CFRelease(imageSource);
                    if (frameCount == 0) return nil;
                }
                Float64 loop = loopSeconds[sourceIndex].doubleValue;
                Float64 sourceDuration = MAX(0.01, loop > 0 ? loop
                    : durations[sourceIndex].doubleValue);
                double rangeStart = entrySourceStarts[sourceIndex].doubleValue;
                double rangeEnd = entrySourceEnds[sourceIndex].doubleValue;
                if (loop > 0) {
                    double rangeLength = rangeEnd - rangeStart;
                    if (rangeStart >= loop) rangeStart = fmod(rangeStart, loop);
                    if (rangeLength > 0) {
                        rangeEnd = MIN(rangeStart + rangeLength, loop);
                    }
                }
                Float64 timeInLoop = rangeEnd > rangeStart
                    ? rangeStart + fmod(MAX(0.0, sourceTime - rangeStart),
                                        rangeEnd - rangeStart)
                    : fmod(MAX(0.0, sourceTime), sourceDuration);
                size_t frame = 0;
                if (frameEnds.count > 1 && loop > 0) {
                    frame = frameEnds.count - 1;
                    for (NSUInteger i = 0; i < frameEnds.count; i++) {
                        if (timeInLoop < frameEnds[i].doubleValue) {
                            frame = i;
                            break;
                        }
                    }
                } else if (frameCount > 1) {
                    frame = (size_t)floor(timeInLoop / sourceDuration * frameCount);
                }
                frame = MIN(frame, frameCount - 1);
                // Animated frames decode once and are reused every
                // loop, like stills; re-decoding the same frames on
                // every output frame dominated long renders.
                NSString *cacheKey = [NSString stringWithFormat:
                    @"%@#%lu", sourcePath, (unsigned long)frame];
                NSValue *cachedFrame = stillCache[cacheKey];
                if (cachedFrame) {
                    cacheTouch(cacheKey);
                    return CGImageRetain((CGImageRef)[cachedFrame pointerValue]);
                }
                CGImageRef image = [EZImageOrientation
                    copyUprightImageAtPath:sourcePath
                                frameIndex:frame
                              maxPixelSize:1024];
                if (image) {
                    cacheInsert(cacheKey, image);
                    return CGImageRetain(image);
                }
                return nil;
            };

            CGColorSpaceRef renderColorSpace = CGColorSpaceCreateDeviceRGB();
            NSInteger totalFrames = MAX(1, (NSInteger)ceil(seconds * fps));
            BOOL appendFailed = NO;
            NSUInteger writtenFrames = 0;
            BOOL renderCancelled = NO;
            for (NSInteger frameIndex = 0; frameIndex < totalFrames; frameIndex++) {
                if (EZMusicVideoRenderCancelRequested) {
                    renderCancelled = YES;
                    break;
                }
                Float64 timeline = frameIndex / (Float64)fps;
                // Never cycle: past the planned timeline the last
                // visual holds (its duration was stretched to the
                // track end above; this clamp covers clip timelines).
                Float64 cycleTime = MIN(timeline, MAX(0.0, cycleDuration - 0.001));
                NSUInteger sourceIndex = entryPaths.count - 1;
                for (NSUInteger i = 0; i < entryPaths.count; i++) {
                    if (cycleTime < entryStarts[i].doubleValue + durations[i].doubleValue) {
                        sourceIndex = i;
                        break;
                    }
                }
                Float64 sourceTime = MAX(0.0, cycleTime - entryStarts[sourceIndex].doubleValue)
                    + entrySourceStarts[sourceIndex].doubleValue;
                Float64 sourceDuration = durations[sourceIndex].doubleValue;
                CGImageRef image = copyFrameForSource(sourceIndex, sourceTime);
                CVPixelBufferRef buffer = NULL;
                if (!image || CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess) {
                    if (image) CGImageRelease(image);
                    continue;
                }
                CVPixelBufferLockBaseAddress(buffer, 0);
                CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer), outputWidth, outputHeight,
                    8, CVPixelBufferGetBytesPerRow(buffer), renderColorSpace,
                    kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
                CGContextSetRGBFillColor(context, 0, 0, 0, 1);
                CGContextFillRect(context, CGRectMake(0, 0, outputWidth, outputHeight));
                CGRect canvas = CGRectMake(0, 0, outputWidth, outputHeight);
                CGFloat motionProgress = sourceDuration > 0.0 ? MIN(1.0, MAX(0.0, (sourceTime - entrySourceStarts[sourceIndex].doubleValue) / sourceDuration)) : 0.0;
                BOOL isStillImage = stillImageFlags[sourceIndex].boolValue;
                CGFloat transitionDuration = MIN(0.62, sourceDuration * 0.26);
                Float64 entryTime = sourceTime - entrySourceStarts[sourceIndex].doubleValue;
                BOOL hasTransition = sourceIndex + 1 < entryPaths.count && transitionDuration > 0.0 &&
                    entryTime >= sourceDuration - transitionDuration;
                if (hasTransition) {
                    NSUInteger nextIndex = sourceIndex + 1;
                    CGFloat transitionProgress = (entryTime - (sourceDuration - transitionDuration)) / transitionDuration;
                    CGImageRef nextImage = copyFrameForSource(nextIndex, entrySourceStarts[nextIndex].doubleValue);
                    if (nextImage) {
                        EZDrawMusicVideoTransition(context, image, isStillImage, motionProgress, sourceIndex,
                            nextImage, stillImageFlags[nextIndex].boolValue, 0.0, nextIndex, canvas,
                            EZMusicVideoStyleForTransition(transition, sourceIndex), transitionProgress);
                        CGImageRelease(nextImage);
                    } else {
                        EZDrawMusicVideoImage(context, image, canvas, isStillImage, motionProgress, sourceIndex, 1.0);
                    }
                } else {
                    EZDrawMusicVideoImage(context, image, canvas, isStillImage, motionProgress, sourceIndex, 1.0);
                }
                // Captions follow absolute song time. The latest
                // starting active caption wins: transcription segments
                // can overlap or carry an end far past the next line,
                // and taking the first active one froze the same two
                // sentences on screen for the rest of the song.
                NSDictionary *activeCaption = nil;
                for (NSDictionary *caption in captions) {
                    double captionStart = [caption[@"start"] doubleValue];
                    double captionEnd = MIN([caption[@"end"] doubleValue], seconds);
                    if (timeline < captionStart) break;
                    if (timeline < captionEnd) activeCaption = caption;
                }
                if (activeCaption) {
                    double captionStart = [activeCaption[@"start"] doubleValue];
                    double captionEnd = MIN([activeCaption[@"end"] doubleValue], seconds);
                    double fade = MIN(0.18, (captionEnd - captionStart) / 3.0);
                    double captionAlpha = fade > 0
                        ? MIN(1.0, MIN((timeline - captionStart) / fade,
                                       (captionEnd - timeline) / fade))
                        : 1.0;
                    EZDrawMusicVideoCaption(context, canvas, activeCaption[@"text"],
                        (CGFloat)MAX(0.0, captionAlpha), captionLayoutCache);
                }
                EZDrawMusicVideoTitleCard(context, canvas, title, artist,
                    EZMusicVideoWatermarkAlpha(timeline, seconds));
                if (watermarkEnabled) {
                    EZDrawMusicVideoWatermark(context, canvas,
                        EZMusicVideoWatermarkAlpha(timeline, seconds));
                }
                CGContextRelease(context);
                CVPixelBufferUnlockBaseAddress(buffer, 0);
                CGImageRelease(image);
                NSTimeInterval stallStart = [NSDate date].timeIntervalSince1970;
                while (!input.readyForMoreMediaData && writer.status == AVAssetWriterStatusWriting) {
                    if (EZMusicVideoRenderCancelRequested) {
                        appendFailed = YES;
                        break;
                    }
                    if ([NSDate date].timeIntervalSince1970 - stallStart > 60.0) {
                        appendFailed = YES;
                        break;
                    }
                    [NSThread sleepForTimeInterval:0.002];
                }
                if (appendFailed) {
                    CVPixelBufferRelease(buffer);
                    break;
                }
                if (writer.status != AVAssetWriterStatusWriting ||
                    ![adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(frameIndex, fps)]) {
                    appendFailed = YES;
                    CVPixelBufferRelease(buffer);
                    break;
                }
                writtenFrames += 1;
                CVPixelBufferRelease(buffer);
            }
            CGColorSpaceRelease(renderColorSpace);
            for (NSValue *cached in stillCache.allValues) {
                CGImageRelease((CGImageRef)[cached pointerValue]);
            }
            if (renderCancelled || EZMusicVideoRenderCancelRequested) {
                [writer cancelWriting];
                [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
                finish(nil, [NSError errorWithDomain:@"EZMusicVideoRenderer"
                                                 code:EZMusicVideoRenderCancelledCode
                                             userInfo:@{NSLocalizedDescriptionKey:
                                                 NSLocalizedString(@"EZChat.Stopped", nil)}]);
                return;
            }
            if (appendFailed || writtenFrames == 0) {
                [writer cancelWriting];
                fail(writer.error.localizedDescription ?: NSLocalizedString(@"EZGallery.CouldNotRenderTheSelectedMedia", nil)
                                               , @[tempURL]);
                return;
            }

            [input markAsFinished];
            [writer finishWritingWithCompletionHandler:^{
                if (writer.status != AVAssetWriterStatusCompleted) {
                    fail(writer.error.localizedDescription
                                                   , @[tempURL]);
                    return;
                }

                AVURLAsset *renderedAsset = [AVURLAsset URLAssetWithURL:tempURL options:@{
                    AVURLAssetPreferPreciseDurationAndTimingKey: @YES,
                }];
                [renderedAsset loadValuesAsynchronouslyForKeys:@[@"duration", @"tracks"] completionHandler:^{
                    NSError *renderedError = nil;
                    for (NSString *key in @[@"duration", @"tracks"]) {
                        if ([renderedAsset statusOfValueForKey:key error:&renderedError] != AVKeyValueStatusLoaded) {
                            fail(renderedError.localizedDescription
                                                           , @[tempURL]);
                            return;
                        }
                    }
                    AVAssetTrack *videoTrack = [renderedAsset tracksWithMediaType:AVMediaTypeVideo].firstObject;
                    CMTime audioDuration = audioAsset.duration;
                    CMTime videoDuration = renderedAsset.duration;
                    CMTime mixDuration = CMTimeCompare(audioDuration, videoDuration) <= 0 ? audioDuration : videoDuration;
                    if (!videoTrack || !CMTIME_IS_VALID(mixDuration) || CMTIME_IS_INDEFINITE(mixDuration) ||
                        CMTimeCompare(mixDuration, kCMTimeZero) <= 0) {
                        fail(NSLocalizedString(@"EZGallery.TheRenderedVideoOrAudioTrack", nil)
                                                       , @[tempURL]);
                        return;
                    }

                    AVMutableComposition *mix = [AVMutableComposition composition];
                    NSError *mixError = nil;
                    AVMutableCompositionTrack *mixedVideo = [mix addMutableTrackWithMediaType:AVMediaTypeVideo
                                                                               preferredTrackID:kCMPersistentTrackID_Invalid];
                    if (![mixedVideo insertTimeRange:CMTimeRangeMake(kCMTimeZero, mixDuration)
                                               ofTrack:videoTrack atTime:kCMTimeZero error:&mixError]) {
                        fail(mixError.localizedDescription ?: NSLocalizedString(@"EZGallery.CouldNotAddTheRenderedVideo", nil)
                                                       , @[tempURL]);
                        return;
                    }
                    AVMutableCompositionTrack *mixedAudio = [mix addMutableTrackWithMediaType:AVMediaTypeAudio
                                                                               preferredTrackID:kCMPersistentTrackID_Invalid];
                    if (![mixedAudio insertTimeRange:CMTimeRangeMake(kCMTimeZero, mixDuration)
                                               ofTrack:audioTrack atTime:kCMTimeZero error:&mixError]) {
                        fail(mixError.localizedDescription ?: NSLocalizedString(@"EZGallery.CouldNotAddTheSelectedAudio", nil)
                                                       , @[tempURL]);
                        return;
                    }

                    [[NSFileManager defaultManager] createDirectoryAtPath:outputDirectory
                                              withIntermediateDirectories:YES attributes:nil error:nil];
                    NSString *finalPath = [outputDirectory stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"music-video-%@.mp4", NSUUID.UUID.UUIDString]];
                    NSURL *finalURL = [NSURL fileURLWithPath:finalPath];
                    AVAssetExportSession *exporter = [[AVAssetExportSession alloc]
                        initWithAsset:mix presetName:AVAssetExportPresetHighestQuality];
                    if (!exporter || ![exporter.supportedFileTypes containsObject:AVFileTypeMPEG4]) {
                        fail(NSLocalizedString(@"EZGallery.ThisDeviceCannotExportTheSelected", nil)
                                                       , @[tempURL, finalURL]);
                        return;
                    }
                    EZMusicVideoCurrentExporter = exporter;
                    exporter.outputURL = finalURL;
                    exporter.outputFileType = AVFileTypeMPEG4;
                    exporter.shouldOptimizeForNetworkUse = YES;
                    // Export watchdog: a stalled export fails with an
                    // error the user can act on instead of spinning
                    // forever. The budget scales with the track so a
                    // legitimately slow export is never cut short.
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        (int64_t)((seconds * 4.0 + 180.0) * NSEC_PER_SEC)),
                        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        if (exporter.status == AVAssetExportSessionStatusExporting ||
                            exporter.status == AVAssetExportSessionStatusWaiting) {
                            [exporter cancelExport];
                        }
                    });
                    [exporter exportAsynchronouslyWithCompletionHandler:^{
                        if (EZMusicVideoCurrentExporter == exporter) {
                            EZMusicVideoCurrentExporter = nil;
                        }
                        if (EZMusicVideoRenderCancelRequested &&
                            exporter.status != AVAssetExportSessionStatusCompleted) {
                            [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
                            [[NSFileManager defaultManager] removeItemAtURL:finalURL error:nil];
                            finish(nil, [NSError errorWithDomain:@"EZMusicVideoRenderer"
                                                             code:EZMusicVideoRenderCancelledCode
                                                         userInfo:@{NSLocalizedDescriptionKey:
                                                             NSLocalizedString(@"EZChat.Stopped", nil)}]);
                            return;
                        }
                        if (exporter.status == AVAssetExportSessionStatusCompleted) {
                            [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
                            finish(finalURL, nil);
                        } else {
                            fail(exporter.error.localizedDescription
                                                           , @[tempURL, finalURL]);
                        }
                    }];
                }];
            }];
        });
    }];
}

@end

@interface EZLyricMusicVideoPlanner ()
+ (NSInteger)ez_scoreCandidate:(NSDictionary *)candidate
                   againstText:(NSString *)text;
/// First unused timestamp range of a video candidate, given the
/// ranges the timeline entries already show, or nil when the
/// candidate is not a video or every slice is already used.
+ (NSDictionary *)ez_freshRangeForCandidate:(NSDictionary *)candidate
                               absolutePath:(NSString *)absolutePath
                                    entries:(NSArray<NSDictionary *> *)entries
                                     needed:(double)needed;
+ (NSArray<NSDictionary *> *)ez_candidatesWithPreferred:(NSArray<NSString *> *)preferred
                                           descriptions:(NSDictionary<NSString *, NSString *> *)descriptions
                                          relevanceText:(NSString *)relevanceText
                                              maxCount:(NSUInteger)maxCount
                                            absoluteMap:(NSMutableDictionary<NSString *, NSString *> *)absoluteMap;
@end

@implementation EZLyricMusicVideoPlanner

+ (NSDictionary *)ez_freshRangeForCandidate:(NSDictionary *)candidate
                               absolutePath:(NSString *)absolutePath
                                    entries:(NSArray<NSDictionary *> *)entries
                                     needed:(double)needed {
    if (![candidate[@"kind"] isEqualToString:@"video"]) return nil;
    double clipSeconds = [candidate[@"duration_seconds"]
        respondsToSelector:@selector(doubleValue)]
        ? [candidate[@"duration_seconds"] doubleValue] : 0;
    if (!isfinite(clipSeconds) || clipSeconds <= 0) return nil;
    double want = needed > 0 ? MIN(needed, 4.0) : 3.5;
    NSMutableArray<NSDictionary *> *used = [NSMutableArray array];
    for (NSDictionary *entry in entries) {
        if (![entry[@"path"] isEqualToString:absolutePath]) continue;
        double start = [entry[@"source_start_seconds"]
                respondsToSelector:@selector(doubleValue)]
            ? MAX(0.0, [entry[@"source_start_seconds"] doubleValue]) : 0;
        double end = [entry[@"source_end_seconds"]
                respondsToSelector:@selector(doubleValue)]
            ? [entry[@"source_end_seconds"] doubleValue] : 0;
        if (end <= start) {
            double shown = [entry[@"duration_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                ? [entry[@"duration_seconds"] doubleValue] : want;
            end = start + MAX(0.5, shown);
        }
        [used addObject:@{@"start": @(start),
                          @"end": @(MIN(end, clipSeconds))}];
    }
    [used sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                   NSDictionary *b) {
        return [a[@"start"] compare:b[@"start"]];
    }];
    double cursor = 0;
    for (NSDictionary *range in used) {
        double start = [range[@"start"] doubleValue];
        if (start - cursor >= MIN(want, 2.0)) {
            return @{@"source_start_seconds": @(cursor),
                     @"source_end_seconds": @(MIN(cursor + want, start))};
        }
        cursor = MAX(cursor, [range[@"end"] doubleValue]);
    }
    if (clipSeconds - cursor >= MIN(want, 2.0)) {
        return @{@"source_start_seconds": @(cursor),
                 @"source_end_seconds": @(MIN(cursor + want, clipSeconds))};
    }
    return nil;
}

+ (void)ez_post:(NSString *)function body:(NSDictionary *)body
     completion:(void (^)(NSDictionary * _Nullable, NSString * _Nullable))completion {
    // A stale access token used to fail planning silently and drop
    // the video to uniform cuts; refresh first and report failure.
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *tokenError) {
        if (!token.length) {
            completion(nil, tokenError.localizedDescription ?:
                NSLocalizedString(@"EZGallery.PleaseTryADifferentAudioFile", nil));
            return;
        }
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/functions/v1/%@", EZSupabaseURL, function]];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 180;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                NSDictionary *json = data.length
                    ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                if (![json isKindOfClass:[NSDictionary class]]) json = nil;
                NSInteger status = [(NSHTTPURLResponse *)response statusCode];
                NSString *serverError = [json[@"error"] isKindOfClass:[NSString class]]
                    ? json[@"error"]
                    : ([json[@"message"] isKindOfClass:[NSString class]]
                        ? json[@"message"] : nil);
                if (error || status < 200 || status >= 300 || !json) {
                    completion(nil, serverError.length ? serverError
                        : (error.localizedDescription ?:
                            NSLocalizedString(@"EZGallery.PleaseTryADifferentAudioFile", nil)));
                    return;
                }
                completion(json, nil);
            }] resume];
    }];
}

/// Audio bytes Whisper can actually accept for lyric timing. A song
/// attached as a WAV routinely exceeds Whisper's upload ceiling, and
/// returning no timing for it left the planned timeline empty and the
/// video on uniform cuts with no captions. Oversized or unsupported
/// audio is converted to M4A first; only a conversion failure (or a
/// converted file still over the ceiling) yields nil.
+ (void)ez_whisperAudioForURL:(NSURL *)audioURL
           maxDurationSeconds:(double)maxDurationSeconds
                   completion:(void (^)(NSData * _Nullable, NSString *))completion {
    static NSUInteger const kEZWhisperUploadCeiling = 24 * 1024 * 1024;
    NSSet<NSString *> *accepted = [NSSet setWithArray:@[
        @"flac", @"m4a", @"mp3", @"mp4", @"mpeg",
        @"mpga", @"oga", @"ogg", @"wav", @"webm"]];
    NSNumber *size = nil;
    [audioURL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    // Only the rendered range needs timing: a track longer than the
    // render cap is trimmed to it before upload, so Whisper never
    // times (or charges for) audio the video will not contain, and a
    // long low-bitrate file that fits the byte ceiling is trimmed too.
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:audioURL options:nil];
    Float64 trackSeconds = CMTimeGetSeconds(asset.duration);
    BOOL needsTrim = maxDurationSeconds > 0 && isfinite(trackSeconds) &&
        trackSeconds > maxDurationSeconds;
    if (!needsTrim && size && size.unsignedLongLongValue <= kEZWhisperUploadCeiling &&
        [accepted containsObject:audioURL.pathExtension.lowercaseString]) {
        NSData *data = [NSData dataWithContentsOfURL:audioURL];
        completion(data.length ? data : nil,
                   audioURL.lastPathComponent ?: @"track.m4a");
        return;
    }
    AVAssetExportSession *export = [[AVAssetExportSession alloc]
        initWithAsset:asset
           presetName:AVAssetExportPresetAppleM4A];
    if (!export) { completion(nil, @"track.m4a"); return; }
    NSString *name = [NSString stringWithFormat:@"ez-whisper-timing-%@.m4a",
        NSUUID.UUID.UUIDString];
    NSURL *outURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    export.outputURL = outURL;
    export.outputFileType = AVFileTypeAppleM4A;
    if (needsTrim) {
        export.timeRange = CMTimeRangeMake(kCMTimeZero,
            CMTimeMakeWithSeconds(maxDurationSeconds, 600));
    }
    [export exportAsynchronouslyWithCompletionHandler:^{
        NSData *data = export.status == AVAssetExportSessionStatusCompleted
            ? [NSData dataWithContentsOfURL:outURL] : nil;
        [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
        completion(data.length && data.length <= kEZWhisperUploadCeiling
                       ? data : nil,
                   name);
    }];
}

/// The sung lines of supplied lyrics, in order, with any leading
/// timestamp removed. LRC metadata ([ti:...], [ar:...], [offset:...])
/// and section headers ([Chorus]) are structure, not sung lines, and
/// never reach captions or scene prompts.
+ (NSArray<NSString *> *)ez_suppliedLyricLines:(NSString *)lyrics {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSRegularExpression *stamp = [NSRegularExpression
        regularExpressionWithPattern:@"^\\[[0-9]{1,3}:[0-9]{2}(?:\\.[0-9]{1,3})?\\]\\s*"
        options:0 error:nil];
    NSRegularExpression *metadata = [NSRegularExpression
        regularExpressionWithPattern:@"^\\[[A-Za-z#]+\\s*:[^\\]]*\\]\\s*$"
        options:0 error:nil];
    for (NSString *rawLine in [lyrics componentsSeparatedByCharactersInSet:
             [NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (!line.length) continue;
        if ([metadata firstMatchInString:line options:0
                range:NSMakeRange(0, line.length)]) continue;
        line = [stamp stringByReplacingMatchesInString:line options:0
            range:NSMakeRange(0, line.length) withTemplate:@""];
        line = [line stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (!line.length) continue;
        if ([line hasPrefix:@"["] && [line hasSuffix:@"]"] &&
            [line rangeOfString:@":"].location == NSNotFound) continue;
        [lines addObject:line];
    }
    return lines;
}

/// Timestamped supplied lyrics as segments. Partly timestamped
/// lyrics keep every line: untimestamped lines between stamped
/// neighbours are spaced between them in song order, leading lines
/// space from the top to the first stamp, and trailing lines space
/// toward the track end -- no line is dropped and no time is
/// invented past the end of the audio. Returns empty when no line
/// carries a timestamp (Whisper then supplies timing only).
+ (NSArray<NSDictionary *> *)ez_segmentsFromLyrics:(NSString *)lyrics
                                          duration:(double)duration {
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"\\[(\\d{1,3}):(\\d{2})(?:\\.(\\d{1,3}))?\\]\\s*(.+)"
        options:0 error:nil];
    NSRegularExpression *metadata = [NSRegularExpression
        regularExpressionWithPattern:@"^\\[[A-Za-z#]+\\s*:[^\\]]*\\]\\s*$"
        options:0 error:nil];
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    NSMutableArray<NSNumber *> *starts = [NSMutableArray array];
    BOOL anyStamp = NO;
    for (NSString *rawLine in [lyrics componentsSeparatedByCharactersInSet:
             [NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (!line.length) continue;
        if ([metadata firstMatchInString:line options:0
                range:NSMakeRange(0, line.length)]) continue;
        NSTextCheckingResult *match = [regex firstMatchInString:line options:0
            range:NSMakeRange(0, line.length)];
        NSString *text = match
            ? [[line substringWithRange:[match rangeAtIndex:4]]
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceCharacterSet]]
            : line;
        if (!text.length) continue;
        if ([text hasPrefix:@"["] && [text hasSuffix:@"]"] &&
            [text rangeOfString:@":"].location == NSNotFound) continue;
        double start = -1;
        if (match) {
            anyStamp = YES;
            start = [line substringWithRange:[match rangeAtIndex:1]].doubleValue * 60
                + [line substringWithRange:[match rangeAtIndex:2]].doubleValue;
            if ([match rangeAtIndex:3].location != NSNotFound) {
                NSString *frac = [line substringWithRange:[match rangeAtIndex:3]];
                start += frac.doubleValue / pow(10.0, (double)frac.length);
            }
        }
        [texts addObject:text];
        [starts addObject:@(start)];
    }
    if (!anyStamp || !texts.count) return @[];
    double trackEnd = duration > 0 ? duration : 0;
    for (NSNumber *start in starts) {
        if (start.doubleValue >= 0) {
            trackEnd = MAX(trackEnd, start.doubleValue + 1.0);
        }
    }
    if (duration > 0) trackEnd = duration;
    // Fill untimestamped runs by spacing between their stamped
    // neighbours (or the track bounds), keeping song order.
    NSUInteger i = 0;
    while (i < texts.count) {
        if (starts[i].doubleValue >= 0) { i++; continue; }
        NSUInteger runStart = i;
        while (i < texts.count && starts[i].doubleValue < 0) i++;
        NSUInteger runCount = i - runStart;
        double from = runStart > 0 ? starts[runStart - 1].doubleValue : 0;
        double to = i < texts.count ? starts[i].doubleValue : trackEnd;
        if (to <= from) to = from + (double)(runCount + 1);
        for (NSUInteger k = 0; k < runCount; k++) {
            double fraction = (double)(k + 1) / (double)(runCount + 1);
            starts[runStart + k] = @(from + (to - from) * fraction);
        }
    }
    NSMutableArray<NSDictionary *> *segments = [NSMutableArray array];
    double previous = -1;
    for (NSUInteger li = 0; li < texts.count; li++) {
        double start = starts[li].doubleValue;
        if (duration > 0 && start >= duration) continue;
        if (previous >= 0 && start <= previous) start = previous + 0.05;
        if (duration > 0) start = MIN(start, MAX(0.0, duration - 0.05));
        double end = li + 1 < texts.count
            ? starts[li + 1].doubleValue
            : (duration > 0 ? duration : start + 4);
        if (duration > 0) end = MIN(end, duration);
        [segments addObject:@{@"start": @(MAX(0.0, start)),
                              @"end": @(MAX(end, start + 0.05)),
                              @"text": texts[li]}];
        previous = start;
    }
    return segments;
}

/// Root-relative identity for a candidate visual: the path below
/// Documents (EZPhotoGallery/..., EZAttachments/subfolder/...) so
/// two files sharing a basename in different folders never collide
/// or silently replace each other. Files outside Documents keep
/// their parent folder plus name.
+ (NSString *)ez_relativeIdentityForPath:(NSString *)path {
    NSString *standard = path.stringByStandardizingPath ?: @"";
    NSRange documents = [standard rangeOfString:@"/Documents/"
        options:NSBackwardsSearch];
    if (documents.location != NSNotFound) {
        return [standard substringFromIndex:
            documents.location + documents.length];
    }
    NSString *parent = standard.stringByDeletingLastPathComponent
        .lastPathComponent;
    return parent.length
        ? [NSString stringWithFormat:@"%@/%@", parent,
              standard.lastPathComponent]
        : standard.lastPathComponent ?: @"";
}

+ (NSArray<NSDictionary *> *)ez_candidatesWithPreferred:(NSArray<NSString *> *)preferred
                                           descriptions:(NSDictionary<NSString *, NSString *> *)descriptions
                                          relevanceText:(NSString *)relevanceText
                                              maxCount:(NSUInteger)maxCount
                                            absoluteMap:(NSMutableDictionary<NSString *, NSString *> *)absoluteMap {
    NSSet *visual = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png", @"heic", @"gif",
        @"webp", @"tiff", @"bmp", @"mp4", @"mov", @"m4v"]];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *path in preferred) {
        if (path.length && [[NSFileManager defaultManager] fileExistsAtPath:path] &&
            [visual containsObject:path.pathExtension.lowercaseString] &&
            ![paths containsObject:path]) [paths addObject:path];
    }
    NSString *gallery = EZPhotoGalleryDirectory();
    NSArray<NSString *> *names = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:gallery error:nil] ?: @[];
    // Analyzed gallery media first: the model can only match what it can read.
    NSMutableArray<NSString *> *galleryPaths = [NSMutableArray array];
    for (NSString *name in names) {
        NSString *path = [gallery stringByAppendingPathComponent:name];
        if ([visual containsObject:path.pathExtension.lowercaseString] &&
            ![paths containsObject:path]) [galleryPaths addObject:path];
    }
    NSDictionary *byPath = [[EZPhotoGalleryAnalysisService sharedService]
        manifestDescriptionsForPaths:galleryPaths];
    [galleryPaths sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        BOOL aKnown = byPath[a] != nil, bKnown = byPath[b] != nil;
        if (aKnown != bKnown) return aKnown ? NSOrderedAscending : NSOrderedDescending;
        return [b compare:a];
    }];
    // Rank the gallery by relevance to these lyrics BEFORE the pool
    // is truncated. Truncating by recency first kept recent
    // unrelated pictures and dropped older ones that actually
    // illustrated a line, which is how gap fill ended up with
    // nothing relevant to cut to and holds survived whole.
    if (relevanceText.length) {
        NSMutableDictionary<NSString *, NSNumber *> *relevance =
            [NSMutableDictionary dictionary];
        for (NSString *path in galleryPaths) {
            NSDictionary *entry = [byPath[path]
                isKindOfClass:[NSDictionary class]] ? byPath[path] : nil;
            NSMutableArray<NSString *> *tags = [NSMutableArray array];
            if ([entry[@"tags"] isKindOfClass:[NSArray class]]) {
                for (id tag in entry[@"tags"]) {
                    if ([tag isKindOfClass:[NSString class]]) {
                        [tags addObject:tag];
                    }
                }
            }
            NSDictionary *probe = @{
                @"summary": [entry[@"summary"]
                    isKindOfClass:[NSString class]]
                    ? entry[@"summary"] : @"",
                @"tags": tags,
                @"path": path.lastPathComponent ?: @"",
            };
            relevance[path] = @([self ez_scoreCandidate:probe
                                            againstText:relevanceText]);
        }
        [galleryPaths sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            NSInteger av = relevance[a].integerValue;
            NSInteger bv = relevance[b].integerValue;
            if (av != bv) {
                return av > bv ? NSOrderedAscending : NSOrderedDescending;
            }
            BOOL aKnown = byPath[a] != nil, bKnown = byPath[b] != nil;
            if (aKnown != bKnown) {
                return aKnown ? NSOrderedAscending : NSOrderedDescending;
            }
            return [b compare:a];
        }];
    }
    // Stills fill between scenes, so the candidate set must actually
    // contain stills: analyzed stills and motion interleave (still
    // first) instead of every GIF/video crowding the stills out.
    NSSet *motionExtensions = [NSSet setWithArray:
        @[@"gif", @"webp", @"mp4", @"mov", @"m4v"]];
    NSMutableArray<NSString *> *galleryStills = [NSMutableArray array];
    NSMutableArray<NSString *> *galleryMotion = [NSMutableArray array];
    for (NSString *path in galleryPaths) {
        if ([motionExtensions containsObject:
                path.pathExtension.lowercaseString]) {
            [galleryMotion addObject:path];
        } else {
            [galleryStills addObject:path];
        }
    }
    NSMutableArray<NSString *> *galleryFill = [NSMutableArray array];
    NSUInteger fillIndex = 0;
    while (fillIndex < galleryStills.count ||
           fillIndex < galleryMotion.count) {
        if (fillIndex < galleryStills.count) {
            [galleryFill addObject:galleryStills[fillIndex]];
        }
        if (fillIndex < galleryMotion.count) {
            [galleryFill addObject:galleryMotion[fillIndex]];
        }
        fillIndex++;
    }
    for (NSString *path in galleryFill) {
        if (paths.count >= maxCount) break;
        // Gallery fill must never carry visible text / album artwork;
        // preferred (user- or model-picked) paths were filtered by the
        // caller, and user-selected gallery sources stay as chosen.
        if ([EZMusicVideoRenderer imagePathLikelyHasVisibleText:path]) continue;
        [paths addObject:path];
    }
    NSDictionary *allDescriptions = [[EZPhotoGalleryAnalysisService sharedService]
        manifestDescriptionsForPaths:paths];
    NSMutableArray *candidates = [NSMutableArray array];
    for (NSString *path in paths) {
        NSString *relative = [self ez_relativeIdentityForPath:path];
        if ([absoluteMap[relative] isEqualToString:path]) continue;
        if (absoluteMap[relative]) {
            // Same root-relative identity, different file: keep both
            // under a suffixed identity instead of dropping one.
            NSUInteger suffix = 2;
            NSString *unique = nil;
            do {
                unique = [NSString stringWithFormat:@"%@ (%lu)",
                    relative, (unsigned long)suffix++];
            } while (absoluteMap[unique] &&
                     ![absoluteMap[unique] isEqualToString:path]);
            relative = unique;
            if ([absoluteMap[relative] isEqualToString:path]) continue;
        }
        absoluteMap[relative] = path;
        NSMutableDictionary *candidate = [NSMutableDictionary dictionaryWithDictionary:
            @{@"path": relative, @"kind": [@[@"mp4", @"mov", @"m4v"]
                containsObject:path.pathExtension.lowercaseString] ? @"video"
                : [@[@"gif", @"webp"]
                    containsObject:path.pathExtension.lowercaseString]
                    ? @"gif" : @"image"}];
        NSDictionary *entry = [allDescriptions[path] isKindOfClass:[NSDictionary class]]
            ? allDescriptions[path] : nil;
        // The caller's description (a generated scene's exact lyric
        // prompt) wins over gallery analysis, and an empty summary
        // is a missing summary -- an empty string from analysis used
        // to erase the scene description the planner matches on.
        NSString *callerSummary = [descriptions[path] isKindOfClass:[NSString class]]
            ? [descriptions[path] stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
        NSString *gallerySummary = [entry[@"summary"] isKindOfClass:[NSString class]]
            ? [entry[@"summary"] stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
        if (callerSummary.length) candidate[@"summary"] = callerSummary;
        else if (gallerySummary.length) candidate[@"summary"] = gallerySummary;
        if ([entry[@"tags"] isKindOfClass:[NSArray class]]) {
            NSMutableArray<NSString *> *tags = [NSMutableArray array];
            for (id tag in entry[@"tags"]) {
                if ([tag isKindOfClass:[NSString class]]) [tags addObject:tag];
            }
            candidate[@"tags"] = tags;
        }
        if ([candidate[@"kind"] isEqualToString:@"video"]) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
            Float64 seconds = CMTimeGetSeconds(asset.duration);
            if (isfinite(seconds) && seconds > 0) candidate[@"duration_seconds"] = @(seconds);
            AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
            CGSize size = track
                ? CGSizeApplyAffineTransform(track.naturalSize,
                                             track.preferredTransform)
                : CGSizeZero;
            size = CGSizeMake(fabs(size.width), fabs(size.height));
            if (size.width > 0) candidate[@"dimensions"] = [NSString stringWithFormat:@"%dx%d",
                (int)size.width, (int)size.height];
        } else {
            CGImageSourceRef source = CGImageSourceCreateWithURL(
                (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
            if (source) {
                NSDictionary *props = (__bridge_transfer NSDictionary *)
                    CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
                NSNumber *width = props[(id)kCGImagePropertyPixelWidth];
                NSNumber *height = props[(id)kCGImagePropertyPixelHeight];
                if (width && height) candidate[@"dimensions"] =
                    [NSString stringWithFormat:@"%@x%@", width, height];
                CFRelease(source);
            }
        }
        [candidates addObject:candidate];
    }
    return candidates;
}

+ (NSArray<NSDictionary *> *)ez_captionsFromSegments:(NSArray<NSDictionary *> *)segments {
    NSMutableArray<NSDictionary *> *raw = [NSMutableArray array];
    for (NSDictionary *segment in segments) {
        if (![segment isKindOfClass:[NSDictionary class]]) continue;
        [raw addObject:@{
            @"start": segment[@"start"] ?: @0,
            @"end": segment[@"end"] ?: @0,
            @"text": [segment[@"text"] isKindOfClass:[NSString class]]
                ? segment[@"text"] : @"",
        }];
    }
    NSMutableArray<NSDictionary *> *captions = [NSMutableArray array];
    for (NSDictionary *caption in EZMusicVideoNormalizedCaptions(raw, 0)) {
        [captions addObject:@{@"start_seconds": caption[@"start"],
                              @"end_seconds": caption[@"end"],
                              @"text": caption[@"text"]}];
    }
    return captions;
}

+ (NSString *)ez_normalizedLyric:(NSString *)lyric {
    if (![lyric isKindOfClass:[NSString class]]) return @"";
    NSMutableString *clean = [NSMutableString string];
    for (NSString *word in [lyric.lowercaseString componentsSeparatedByCharactersInSet:
             [NSCharacterSet alphanumericCharacterSet].invertedSet]) {
        if (word.length) [clean appendFormat:@"%@ ", word];
    }
    return [clean stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
}

+ (NSInteger)ez_scoreCandidate:(NSDictionary *)candidate againstText:(NSString *)text {
    NSMutableArray<NSString *> *tags = [NSMutableArray array];
    if ([candidate[@"tags"] isKindOfClass:[NSArray class]]) {
        for (id tag in candidate[@"tags"]) {
            if ([tag isKindOfClass:[NSString class]]) [tags addObject:tag];
        }
    }
    NSString *haystack = [[NSString stringWithFormat:@"%@ %@ %@",
        [candidate[@"summary"] isKindOfClass:[NSString class]] ? candidate[@"summary"] : @"",
        [tags componentsJoinedByString:@" "],
        [candidate[@"path"] isKindOfClass:[NSString class]] ? candidate[@"path"] : @""]
        lowercaseString];
    NSInteger score = 0;
    for (NSString *word in [text.lowercaseString componentsSeparatedByCharactersInSet:
             [NSCharacterSet alphanumericCharacterSet].invertedSet]) {
        if (word.length > 3 && [haystack containsString:word]) score += 2;
    }
    return score;
}

/// Supplied lyrics win over transcription text. Whisper is used for
/// timing only: its word sequence is aligned to the supplied lyric
/// words in order, and each supplied line takes the start time of
/// its first aligned word. Captions and scene prompts therefore
/// carry the real lyric line, never a mishearing, while every
/// timestamp still comes from the audio. Returns nil when alignment
/// is impossible -- supplied lyrics never fall back to Whisper's
/// words, and the caller surfaces the failure instead.
+ (NSArray<NSDictionary *> *)ez_alignSuppliedLyrics:(NSString *)lyrics
                                  toTimedSegments:(NSArray<NSDictionary *> *)timed
                                         duration:(double)duration {
    NSArray<NSString *> *lines = [self ez_suppliedLyricLines:lyrics];
    if (!lines.count || !timed.count) return nil;
    // Timed words: Whisper segment times interpolated across the
    // words inside each segment.
    NSMutableArray<NSString *> *timedWords = [NSMutableArray array];
    NSMutableArray<NSNumber *> *timedTimes = [NSMutableArray array];
    double lastEnd = 0;
    for (NSDictionary *segment in timed) {
        double start = [segment[@"start"] respondsToSelector:@selector(doubleValue)]
            ? [segment[@"start"] doubleValue] : 0;
        double end = [segment[@"end"] respondsToSelector:@selector(doubleValue)]
            ? [segment[@"end"] doubleValue] : start;
        if (end <= start) end = start + 1;
        lastEnd = MAX(lastEnd, end);
        NSArray<NSString *> *words = [[self ez_normalizedLyric:segment[@"text"]]
            componentsSeparatedByString:@" "];
        for (NSUInteger i = 0; i < words.count; i++) {
            if (!words[i].length) continue;
            [timedWords addObject:words[i]];
            [timedTimes addObject:@(start + (end - start) *
                (double)i / (double)MAX(words.count, 1))];
        }
    }
    if (duration > 0) lastEnd = MIN(lastEnd, duration);
    NSMutableArray<NSString *> *suppliedWords = [NSMutableArray array];
    NSMutableArray<NSNumber *> *suppliedLine = [NSMutableArray array];
    for (NSUInteger li = 0; li < lines.count; li++) {
        for (NSString *word in [[self ez_normalizedLyric:lines[li]]
                 componentsSeparatedByString:@" "]) {
            if (!word.length) continue;
            [suppliedWords addObject:word];
            [suppliedLine addObject:@(li)];
        }
    }
    NSUInteger n = suppliedWords.count, m = timedWords.count;
    if (!n || !m) return nil;
    NSMutableArray<NSNumber *> *lineStarts = [NSMutableArray array];
    for (NSUInteger li = 0; li < lines.count; li++) {
        [lineStarts addObject:@(-1)];
    }
    // The word-level DP table grows with both word counts; past the
    // point where it would be a memory risk, align line by line
    // against the timed words instead (same supplied words, same
    // timing source, coarser matching) rather than giving up.
    const NSUInteger kEZAlignWordTableLimit = 4000;
    if (n > kEZAlignWordTableLimit || m > kEZAlignWordTableLimit) {
        NSUInteger cursor = 0;
        for (NSUInteger li = 0; li < lines.count; li++) {
            NSArray<NSString *> *lineWords =
                [[self ez_normalizedLyric:lines[li]]
                    componentsSeparatedByString:@" "];
            NSString *firstWord = nil;
            for (NSString *word in lineWords) {
                if (word.length) { firstWord = word; break; }
            }
            if (!firstWord) continue;
            for (NSUInteger j = cursor; j < m; j++) {
                if ([timedWords[j] isEqualToString:firstWord]) {
                    lineStarts[li] = timedTimes[j];
                    cursor = j + 1;
                    break;
                }
            }
        }
    } else {
        // Sequence alignment: exact word match rewards, a substituted
        // (misheard) word costs less than skipping either side, so
        // the two word streams stay in lockstep through repeats.
        NSUInteger width = m + 1;
        int *score = calloc((n + 1) * width, sizeof(int));
        char *choice = calloc((n + 1) * width, sizeof(char));
        if (!score || !choice) { free(score); free(choice); return nil; }
        for (NSUInteger i = 1; i <= n; i++) {
            score[i * width] = score[(i - 1) * width] - 2;
            choice[i * width] = 'U';
        }
        for (NSUInteger j = 1; j <= m; j++) {
            score[j] = score[j - 1] - 1;
            choice[j] = 'L';
        }
        for (NSUInteger i = 1; i <= n; i++) {
            for (NSUInteger j = 1; j <= m; j++) {
                BOOL equal = [suppliedWords[i - 1] isEqualToString:timedWords[j - 1]];
                int diag = score[(i - 1) * width + (j - 1)] + (equal ? 3 : -2);
                int up = score[(i - 1) * width + j] - 2;
                int left = score[i * width + (j - 1)] - 1;
                if (diag >= up && diag >= left) {
                    score[i * width + j] = diag; choice[i * width + j] = 'D';
                } else if (up >= left) {
                    score[i * width + j] = up; choice[i * width + j] = 'U';
                } else {
                    score[i * width + j] = left; choice[i * width + j] = 'L';
                }
            }
        }
        NSUInteger i = n, j = m;
        while (i > 0 && j > 0) {
            char step = choice[i * width + j];
            if (step == 'D') {
                NSUInteger li = suppliedLine[i - 1].unsignedIntegerValue;
                // Backtracking walks backwards, so the last write
                // for a line is its first aligned word.
                lineStarts[li] = timedTimes[j - 1];
                i--; j--;
            } else if (step == 'U') {
                i--;
            } else {
                j--;
            }
        }
        free(score); free(choice);
    }
    // Lines with no aligned word interpolate between their timed
    // neighbours; starts stay monotonic in song order and inside
    // the track -- trailing lines space toward the track end
    // instead of marching past it.
    double trackEnd = duration > 0 ? duration : lastEnd;
    double previous = -1;
    BOOL anyTimed = NO;
    for (NSNumber *start in lineStarts) {
        if (start.doubleValue >= 0) anyTimed = YES;
    }
    if (!anyTimed) return nil;
    for (NSUInteger li = 0; li < lines.count; li++) {
        double start = lineStarts[li].doubleValue;
        if (start < 0) {
            double next = -1;
            NSUInteger nextIndex = li;
            for (NSUInteger k = li + 1; k < lines.count; k++) {
                if (lineStarts[k].doubleValue >= 0) {
                    next = lineStarts[k].doubleValue; nextIndex = k; break;
                }
            }
            if (previous >= 0 && next >= 0 && nextIndex > li) {
                start = previous + (next - previous) /
                    (double)(nextIndex - (li - 1));
            } else if (next >= 0) {
                start = MAX(0.0, next - 3.0 * (double)(nextIndex - li));
            } else if (previous >= 0) {
                NSUInteger remaining = lines.count - li;
                double span = MAX(0.0, trackEnd - previous);
                start = previous + span / (double)(remaining + 1);
            } else {
                return nil;
            }
            lineStarts[li] = @(start);
        }
        if (previous >= 0 && start <= previous) {
            start = previous + 0.05;
            lineStarts[li] = @(start);
        }
        if (trackEnd > 0 && start > trackEnd - 0.05) {
            // Never march past the end of the track: trailing
            // lines share the final moment instead of each being
            // forced 0.05s beyond its predecessor and the audio.
            start = MAX(0.0, trackEnd - 0.05);
            lineStarts[li] = @(start);
        }
        previous = start;
    }
    NSMutableArray<NSDictionary *> *aligned = [NSMutableArray array];
    for (NSUInteger li = 0; li < lines.count; li++) {
        double start = lineStarts[li].doubleValue;
        double end = li + 1 < lines.count
            ? lineStarts[li + 1].doubleValue
            : MAX(lastEnd, start + 1);
        if (trackEnd > 0) end = MIN(end, trackEnd);
        double alignedEnd = MAX(end, start + 0.05);
        if (trackEnd > 0) alignedEnd = MIN(alignedEnd, trackEnd);
        [aligned addObject:@{@"start": @(start),
                             @"end": @(alignedEnd),
                             @"text": lines[li]}];
    }
    return aligned.count ? aligned : nil;
}

/// Whole-video shot slots: cuts about every 3.5 seconds, never
/// over four, snapped to a lyric line start when one lands in the
/// window so cuts fall on lines instead of mid-word where the
/// timing allows. Every slot knows the line sung in it (empty in a
/// pre-vocal intro or post-vocal outro).
+ (NSArray<NSDictionary *> *)ez_slotsForSegments:(NSArray<NSDictionary *> *)segments
                                        duration:(double)duration {
    double targetEnd = duration;
    if (targetEnd <= 0) {
        for (NSDictionary *segment in segments) {
            double end = [segment[@"end"]
                    respondsToSelector:@selector(doubleValue)]
                ? [segment[@"end"] doubleValue] : 0;
            targetEnd = MAX(targetEnd, end);
        }
    }
    NSMutableArray<NSDictionary *> *slots = [NSMutableArray array];
    if (targetEnd <= 0) return slots;
    double cursor = 0;
    while (cursor < targetEnd - 0.25) {
        double end;
        if (targetEnd - cursor <= 4.0) {
            end = targetEnd;
        } else {
            double desired = cursor + 3.5;
            double bestStart = -1;
            double bestDistance = DBL_MAX;
            for (NSDictionary *segment in segments) {
                double start = [segment[@"start"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : -1;
                if (start < cursor + 2.0 || start > cursor + 4.0) {
                    continue;
                }
                if (fabs(start - desired) < bestDistance) {
                    bestDistance = fabs(start - desired);
                    bestStart = start;
                }
            }
            end = bestStart > 0 ? bestStart : desired;
        }
        NSString *lyric = @"";
        for (NSDictionary *segment in segments) {
            double start = [segment[@"start"]
                    respondsToSelector:@selector(doubleValue)]
                ? [segment[@"start"] doubleValue] : 0;
            double segEnd = [segment[@"end"]
                    respondsToSelector:@selector(doubleValue)]
                ? [segment[@"end"] doubleValue] : start;
            if (cursor >= start && cursor < segEnd &&
                [segment[@"text"] isKindOfClass:[NSString class]]) {
                lyric = segment[@"text"];
                break;
            }
        }
        [slots addObject:@{
            @"start_seconds": @(cursor),
            @"end_seconds": @(end),
            @"lyric": lyric,
        }];
        cursor = end;
    }
    return slots;
}

+ (NSDictionary *)shotPlanForSegments:(NSArray<NSDictionary *> *)segments
                             duration:(double)duration
                       preferredPaths:(NSArray<NSString *> *)preferredPaths
                         descriptions:(NSDictionary<NSString *, NSString *> *)descriptions
                     suppliedTimeline:(NSArray<NSDictionary *> *)suppliedTimeline
                     generationBudget:(NSInteger)generationBudget {
    NSArray<NSDictionary *> *slots =
        [self ez_slotsForSegments:segments duration:duration];
    NSMutableString *relevanceText = [NSMutableString string];
    for (NSDictionary *segment in segments) {
        if ([segment[@"text"] isKindOfClass:[NSString class]]) {
            [relevanceText appendFormat:@" %@", segment[@"text"]];
        }
    }
    NSMutableDictionary<NSString *, NSString *> *absoluteMap =
        [NSMutableDictionary dictionary];
    NSUInteger maxCandidates = (NSUInteger)preferredPaths.count +
        MAX(slots.count, (NSUInteger)12) + 12;
    NSArray<NSDictionary *> *candidates =
        [self ez_candidatesWithPreferred:preferredPaths
                            descriptions:descriptions
                           relevanceText:relevanceText
                                maxCount:maxCandidates
                             absoluteMap:absoluteMap];
    NSMutableSet<NSString *> *preferredRelative = [NSMutableSet set];
    for (NSString *path in preferredPaths) {
        for (NSString *identity in absoluteMap) {
            if ([absoluteMap[identity] isEqualToString:path]) {
                [preferredRelative addObject:identity];
                break;
            }
        }
    }
    // Assign existing visuals to slots globally, best match first,
    // so an early slot cannot steal the only visual that
    // illustrates a later line. Picked/generated visuals carry a
    // bonus and always land somewhere; a gallery visual only
    // covers a slot it actually matches.
    NSMutableArray<NSDictionary *> *pairs = [NSMutableArray array];
    for (NSUInteger si = 0; si < slots.count; si++) {
        NSString *lyric = slots[si][@"lyric"] ?: @"";
        for (NSUInteger ci = 0; ci < candidates.count; ci++) {
            NSDictionary *candidate = candidates[ci];
            BOOL preferred = [preferredRelative
                containsObject:candidate[@"path"] ?: @""];
            NSInteger score = lyric.length
                ? [self ez_scoreCandidate:candidate againstText:lyric]
                : 0;
            if (!preferred && score <= 0) continue;
            NSInteger rank = score + (preferred ? 6 : 0) +
                ([candidate[@"kind"] isEqualToString:@"image"] ? 0 : 1);
            [pairs addObject:@{@"slot": @(si), @"candidate": @(ci),
                               @"score": @(score), @"rank": @(rank)}];
        }
    }
    [pairs sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger av = [a[@"rank"] integerValue];
        NSInteger bv = [b[@"rank"] integerValue];
        if (av != bv) return av > bv ? NSOrderedAscending : NSOrderedDescending;
        NSUInteger as = [a[@"slot"] unsignedIntegerValue];
        NSUInteger bs = [b[@"slot"] unsignedIntegerValue];
        return as < bs ? NSOrderedAscending
            : as > bs ? NSOrderedDescending : NSOrderedSame;
    }];
    NSMutableDictionary<NSNumber *, NSDictionary *> *assignment =
        [NSMutableDictionary dictionary];
    NSMutableIndexSet *usedCandidates = [NSMutableIndexSet indexSet];
    for (NSDictionary *pair in pairs) {
        NSNumber *slotIndex = pair[@"slot"];
        NSUInteger candidateIndex =
            [pair[@"candidate"] unsignedIntegerValue];
        if (assignment[slotIndex] ||
            [usedCandidates containsIndex:candidateIndex]) continue;
        assignment[slotIndex] = pair;
        [usedCandidates addIndex:candidateIndex];
    }
    // Second pass: a video longer than one slot is several scenes,
    // not one. Slots still uncovered after every candidate had its
    // first turn take a fresh timestamp range of a video that
    // matches their line, so a long source covers the song with
    // different moments instead of leaving slots to generation.
    // Ranges are handed out in slot order below; here only the
    // total seconds claimed per video are tracked.
    NSMutableDictionary<NSNumber *, NSNumber *> *claimedSeconds =
        [NSMutableDictionary dictionary];
    for (NSNumber *slotIndex in assignment) {
        NSDictionary *pair = assignment[slotIndex];
        NSUInteger candidateIndex =
            [pair[@"candidate"] unsignedIntegerValue];
        NSDictionary *slot = slots[slotIndex.unsignedIntegerValue];
        double slotSeconds = [slot[@"end_seconds"] doubleValue] -
            [slot[@"start_seconds"] doubleValue];
        NSNumber *key = @(candidateIndex);
        claimedSeconds[key] = @(claimedSeconds[key].doubleValue +
                                MAX(0.5, slotSeconds));
    }
    for (NSDictionary *pair in pairs) {
        NSNumber *slotIndex = pair[@"slot"];
        if (assignment[slotIndex]) continue;
        NSUInteger candidateIndex =
            [pair[@"candidate"] unsignedIntegerValue];
        NSDictionary *candidate = candidates[candidateIndex];
        if (![candidate[@"kind"] isEqualToString:@"video"]) continue;
        double clipSeconds = [candidate[@"duration_seconds"]
                respondsToSelector:@selector(doubleValue)]
            ? [candidate[@"duration_seconds"] doubleValue] : 0;
        NSDictionary *slot = slots[slotIndex.unsignedIntegerValue];
        double slotSeconds = MAX(0.5, [slot[@"end_seconds"] doubleValue] -
            [slot[@"start_seconds"] doubleValue]);
        NSNumber *key = @(candidateIndex);
        if (clipSeconds <= 0 ||
            claimedSeconds[key].doubleValue + slotSeconds >
                clipSeconds + 0.01) {
            continue;
        }
        assignment[slotIndex] = pair;
        claimedSeconds[key] = @(claimedSeconds[key].doubleValue +
                                slotSeconds);
    }
    // A supplied timeline already paces the slots inside its
    // four-second-or-shorter holds; only slots stranded in a
    // longer hold need a visual found or generated.
    NSMutableArray<NSNumber *> *timelineCuts = [NSMutableArray array];
    for (NSDictionary *entry in suppliedTimeline) {
        if ([entry[@"start_seconds"]
                respondsToSelector:@selector(doubleValue)]) {
            [timelineCuts addObject:
                @([entry[@"start_seconds"] doubleValue])];
        }
    }
    [timelineCuts sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [a compare:b];
    }];
    NSMutableArray<NSDictionary *> *plannedSlots = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *uncovered = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSNumber *> *rangeOffsets =
        [NSMutableDictionary dictionary];
    for (NSUInteger si = 0; si < slots.count; si++) {
        NSMutableDictionary *slot =
            [NSMutableDictionary dictionaryWithDictionary:slots[si]];
        NSDictionary *pair = assignment[@(si)];
        BOOL covered = NO;
        if (pair) {
            NSUInteger candidateIndex =
                [pair[@"candidate"] unsignedIntegerValue];
            NSDictionary *candidate = candidates[candidateIndex];
            slot[@"path"] = candidate[@"path"] ?: @"";
            slot[@"kind"] = candidate[@"kind"] ?: @"";
            slot[@"score"] = pair[@"score"] ?: @0;
            if ([candidate[@"kind"] isEqualToString:@"video"]) {
                double clipSeconds = [candidate[@"duration_seconds"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [candidate[@"duration_seconds"] doubleValue] : 0;
                double slotSeconds = MAX(0.5,
                    [slot[@"end_seconds"] doubleValue] -
                    [slot[@"start_seconds"] doubleValue]);
                NSNumber *key = @(candidateIndex);
                double offset = rangeOffsets[key].doubleValue;
                if (clipSeconds > 0 && offset < clipSeconds) {
                    slot[@"source_start_seconds"] = @(offset);
                    slot[@"source_end_seconds"] =
                        @(MIN(offset + slotSeconds, clipSeconds));
                    rangeOffsets[key] = @(offset + slotSeconds);
                }
            }
            covered = YES;
        }
        if (!covered && timelineCuts.count) {
            double slotStart = [slot[@"start_seconds"] doubleValue];
            double lastCut = 0;
            double nextCut = duration > 0 ? duration : slotStart + 4.0;
            for (NSNumber *cut in timelineCuts) {
                if (cut.doubleValue <= slotStart) {
                    lastCut = MAX(lastCut, cut.doubleValue);
                } else {
                    nextCut = MIN(nextCut, cut.doubleValue);
                }
            }
            if (nextCut - lastCut <= 4.01) covered = YES;
        }
        slot[@"covered"] = @(covered);
        [plannedSlots addObject:slot];
        if (!covered) [uncovered addObject:slot];
    }
    // Generation covers uncovered lyric moments, spread across the
    // song instead of spending the whole budget on the first verse.
    // A repeated uncovered line is one scene, reused on its return.
    NSMutableArray<NSDictionary *> *uniqueUncovered = [NSMutableArray array];
    NSMutableSet<NSString *> *seenLyrics = [NSMutableSet set];
    for (NSDictionary *slot in uncovered) {
        NSString *lyric = [slot[@"lyric"]
            isKindOfClass:[NSString class]] ? slot[@"lyric"] : @"";
        NSString *key = [self ez_normalizedLyric:lyric];
        if (!key.length || [seenLyrics containsObject:key]) continue;
        [seenLyrics addObject:key];
        [uniqueUncovered addObject:slot];
    }
    NSMutableArray<NSString *> *prompts = [NSMutableArray array];
    NSMutableArray<NSString *> *promptLyrics = [NSMutableArray array];
    NSInteger budget = MAX(0, generationBudget);
    NSInteger promptCount = MIN(budget,
        (NSInteger)uniqueUncovered.count);
    for (NSInteger i = 0; i < promptCount; i++) {
        NSInteger index = promptCount == 1
            ? (NSInteger)uniqueUncovered.count / 2
            : (NSInteger)llround((double)i *
                (uniqueUncovered.count - 1) / (promptCount - 1));
        NSString *lyric = uniqueUncovered[index][@"lyric"] ?: @"";
        [prompts addObject:[NSString stringWithFormat:
            @"The exact moment in these lyrics: \"%@\"", lyric]];
        [promptLyrics addObject:lyric];
    }
    return @{
        @"slots": plannedSlots,
        @"generation_prompts": prompts,
        @"generation_lyrics": promptLyrics,
        @"needed_cuts": @(slots.count),
        @"covered_cuts": @(slots.count - uncovered.count),
        @"uncovered_cuts": @(uncovered.count),
    };
}

/// Deterministic repair of a planned timeline. The planner model is
/// asked to cover the song and use the picked/generated visuals, but
/// nothing enforced either: a plan could place every scene in the
/// first half minute, leave the last GIF looping for the remaining
/// two minutes, and drop the gallery pictures the user asked for.
/// This snaps entries to the lyric segment they name, inserts any
/// preferred visual the plan omitted at the lyric line it matches,
/// fills long holds with gallery stills matched to the line sung at
/// the cut, and stamps durations/captions from the segments
/// themselves. A scene is never moved to a line it does not
/// illustrate just to fill time.
+ (NSArray<NSDictionary *> *)ez_repairTimeline:(NSArray<NSDictionary *> *)timeline
                                      segments:(NSArray<NSDictionary *> *)segments
                                    candidates:(NSArray<NSDictionary *> *)candidates
                                   absoluteMap:(NSDictionary<NSString *, NSString *> *)absoluteMap
                                preferredPaths:(NSSet<NSString *> *)preferredPaths
                                      duration:(double)duration {
    if (!timeline.count) return timeline;
    NSMutableArray<NSMutableDictionary *> *entries = [NSMutableArray array];
    for (NSDictionary *entry in timeline) {
        if ([entry isKindOfClass:[NSDictionary class]] &&
            [entry[@"path"] isKindOfClass:[NSString class]]) {
            [entries addObject:[entry mutableCopy]];
        }
    }
    if (!entries.count) return timeline;
    double lastSegmentEnd = 0;
    for (NSDictionary *segment in segments) {
        double end = [segment[@"end"] respondsToSelector:@selector(doubleValue)]
            ? [segment[@"end"] doubleValue] : 0;
        lastSegmentEnd = MAX(lastSegmentEnd, end);
    }
    // The rendered track is the bound: segment times past it never
    // stretch the plan beyond the audio the video contains.
    double targetEnd = duration > 0 ? duration : lastSegmentEnd;
    // Snap an entry to the segment its lyric names (closest match when
    // the line repeats), so a scene generated for a later line is not
    // shown over an earlier one. A near-miss lyric (a dropped word, a
    // paraphrase) snaps by token overlap when most of the line's
    // words are in the segment; below that, the entry keeps its own
    // start rather than being moved onto a line it may not illustrate.
    for (NSMutableDictionary *entry in entries) {
        NSString *key = [self ez_normalizedLyric:entry[@"lyric"]];
        if (!key.length) continue;
        double entryStart = [entry[@"start_seconds"] respondsToSelector:@selector(doubleValue)]
            ? [entry[@"start_seconds"] doubleValue] : 0;
        NSDictionary *best = nil;
        double bestDistance = DBL_MAX;
        for (NSDictionary *segment in segments) {
            if (![[self ez_normalizedLyric:segment[@"text"]] isEqualToString:key]) continue;
            double start = [segment[@"start"] respondsToSelector:@selector(doubleValue)]
                ? [segment[@"start"] doubleValue] : 0;
            if (fabs(start - entryStart) < bestDistance) {
                bestDistance = fabs(start - entryStart);
                best = segment;
            }
        }
        if (!best) {
            NSSet<NSString *> *keyWords = [NSSet setWithArray:
                [key componentsSeparatedByString:@" "]];
            double bestOverlap = 0;
            for (NSDictionary *segment in segments) {
                NSSet<NSString *> *segmentWords = [NSSet setWithArray:
                    [[self ez_normalizedLyric:segment[@"text"]]
                        componentsSeparatedByString:@" "]];
                if (!segmentWords.count) continue;
                NSMutableSet<NSString *> *shared = [keyWords mutableCopy];
                [shared intersectSet:segmentWords];
                double overlap = (double)shared.count /
                    (double)MAX(keyWords.count, segmentWords.count);
                double start = [segment[@"start"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : 0;
                if (overlap > bestOverlap ||
                    (overlap == bestOverlap && best &&
                     fabs(start - entryStart) < bestDistance)) {
                    bestOverlap = overlap;
                    bestDistance = fabs(start - entryStart);
                    best = segment;
                }
            }
            if (bestOverlap < 0.6) best = nil;
        }
        if (best) entry[@"start_seconds"] = best[@"start"] ?: @0;
    }
    // Insert preferred visuals the plan omitted: pictures the user
    // asked for and scenes already paid for must appear, not sit in
    // the candidate list while generated stand-ins carry the video.
    NSMutableSet<NSString *> *usedPaths = [NSMutableSet set];
    for (NSDictionary *entry in entries) [usedPaths addObject:entry[@"path"]];
    NSMutableArray<NSDictionary *> *missing = [NSMutableArray array];
    for (NSDictionary *candidate in candidates) {
        NSString *relative = [candidate[@"path"] isKindOfClass:[NSString class]]
            ? candidate[@"path"] : nil;
        NSString *absolute = relative ? absoluteMap[relative] : nil;
        if (relative && absolute && [preferredPaths containsObject:relative] &&
            ![usedPaths containsObject:absolute]) {
            [missing addObject:candidate];
        }
    }
    for (NSUInteger m = 0; m < missing.count; m++) {
        NSDictionary *candidate = missing[m];
        // Rank the lines this visual illustrates, best first, and
        // take the best one that is actually free: inserting onto
        // an occupied start flashes one of the two visuals for half
        // a second, and crowding a neighbour does the same. A line
        // with no visual within a real hold is free; a long matched
        // line can split at its midpoint; only a visual with no
        // lyric match at all takes the earliest open line.
        NSMutableArray<NSDictionary *> *ranked = [NSMutableArray array];
        for (NSDictionary *segment in segments) {
            NSInteger score = [self ez_scoreCandidate:candidate
                                          againstText:segment[@"text"] ?: @""];
            if (score > 0) {
                [ranked addObject:@{@"segment": segment,
                                    @"score": @(score)}];
            }
        }
        [ranked sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger av = [a[@"score"] integerValue];
            NSInteger bv = [b[@"score"] integerValue];
            if (av != bv) return av > bv ? NSOrderedAscending : NSOrderedDescending;
            double as = [a[@"segment"][@"start"] doubleValue];
            double bs = [b[@"segment"][@"start"] doubleValue];
            return as < bs ? NSOrderedAscending
                : as > bs ? NSOrderedDescending : NSOrderedSame;
        }];
        NSMutableArray<NSNumber *> *takenStarts = [NSMutableArray array];
        for (NSDictionary *entry in entries) {
            double taken = [entry[@"start_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                ? [entry[@"start_seconds"] doubleValue] : 0;
            [takenStarts addObject:@(taken)];
        }
        BOOL (^spotIsFree)(double) = ^BOOL(double spot) {
            for (NSNumber *taken in takenStarts) {
                if (fabs(taken.doubleValue - spot) < 2.0) return NO;
            }
            return YES;
        };
        NSDictionary *bestSegment = nil;
        double start = -1;
        for (NSDictionary *rankedSegment in ranked) {
            NSDictionary *segment = rankedSegment[@"segment"];
            double segmentStart = [segment[@"start"]
                    respondsToSelector:@selector(doubleValue)]
                ? [segment[@"start"] doubleValue] : 0;
            if (spotIsFree(segmentStart)) {
                bestSegment = segment;
                start = segmentStart;
                break;
            }
        }
        if (start < 0) {
            // Every matched line is taken: split the longest matched
            // line at its midpoint when both halves keep a real hold.
            for (NSDictionary *rankedSegment in ranked) {
                NSDictionary *segment = rankedSegment[@"segment"];
                double segmentStart = [segment[@"start"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : 0;
                double segmentEnd = [segment[@"end"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"end"] doubleValue] : segmentStart;
                double midpoint = (segmentStart + segmentEnd) / 2.0;
                if (segmentEnd - segmentStart >= 6.0 && spotIsFree(midpoint)) {
                    bestSegment = segment;
                    start = midpoint;
                    break;
                }
            }
        }
        if (start < 0 && !ranked.count) {
            // No lyric match (a picture of the user, say): place it
            // on the earliest lyric line that has no visual yet, in
            // song order, so it appears on a real line instead of
            // being spread by the clock or stacked at the top.
            for (NSDictionary *segment in segments) {
                double segmentStart = [segment[@"start"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : 0;
                if (spotIsFree(segmentStart)) {
                    bestSegment = segment;
                    start = segmentStart;
                    break;
                }
            }
        }
        if (start < 0) {
            // No free spot on a line it illustrates and no open line:
            // the widest existing hold splits at its midpoint lyric
            // segment, so the paid/picked visual still appears with
            // a real hold instead of flashing at an occupied start.
            NSMutableArray<NSDictionary *> *byStart = [entries mutableCopy];
            [byStart sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                double av = [a[@"start_seconds"] doubleValue];
                double bv = [b[@"start_seconds"] doubleValue];
                return av < bv ? NSOrderedAscending
                    : av > bv ? NSOrderedDescending : NSOrderedSame;
            }];
            double widest = 0;
            for (NSUInteger i = 0; i < byStart.count; i++) {
                double holdStart = [byStart[i][@"start_seconds"] doubleValue];
                double holdEnd = i + 1 < byStart.count
                    ? [byStart[i + 1][@"start_seconds"] doubleValue]
                    : targetEnd;
                if (holdEnd - holdStart <= widest) continue;
                double midpoint = (holdStart + holdEnd) / 2.0;
                if (!spotIsFree(midpoint)) continue;
                widest = holdEnd - holdStart;
                start = midpoint;
                bestSegment = nil;
                for (NSDictionary *segment in segments) {
                    double segmentStart = [segment[@"start"]
                            respondsToSelector:@selector(doubleValue)]
                        ? [segment[@"start"] doubleValue] : 0;
                    double segmentEnd = [segment[@"end"]
                            respondsToSelector:@selector(doubleValue)]
                        ? [segment[@"end"] doubleValue] : segmentStart;
                    if (midpoint >= segmentStart && midpoint < segmentEnd) {
                        bestSegment = segment;
                        break;
                    }
                }
            }
        }
        if (start < 0) continue;
        [entries addObject:[NSMutableDictionary dictionaryWithDictionary:@{
            @"path": absoluteMap[candidate[@"path"]],
            @"start_seconds": @(MAX(0.0, start)),
            @"duration_seconds": @3,
            @"lyric": [bestSegment[@"text"] isKindOfClass:[NSString class]]
                ? bestSegment[@"text"] : @"",
        }]];
    }
    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double av = [a[@"start_seconds"] respondsToSelector:@selector(doubleValue)]
            ? [a[@"start_seconds"] doubleValue] : 0;
        double bv = [b[@"start_seconds"] respondsToSelector:@selector(doubleValue)]
            ? [b[@"start_seconds"] doubleValue] : 0;
        return av < bv ? NSOrderedAscending : av > bv ? NSOrderedDescending : NSOrderedSame;
    }];
    // Intro fill first: a first scene planned for the first sung
    // line must not be dragged to t=0 over the intro it does not
    // illustrate. An unused visual (picked/generated, still first)
    // holds the intro; with none unused, a visual that is not the
    // first scene returns there instead.
    if (entries.count) {
        double firstStart = [entries.firstObject[@"start_seconds"]
                respondsToSelector:@selector(doubleValue)]
            ? [entries.firstObject[@"start_seconds"] doubleValue] : 0;
        if (firstStart > 2.0) {
            NSMutableSet<NSString *> *shownPaths = [NSMutableSet set];
            for (NSDictionary *entry in entries) {
                if ([entry[@"path"] isKindOfClass:[NSString class]]) {
                    [shownPaths addObject:entry[@"path"]];
                }
            }
            NSDictionary *introCandidate = nil;
            NSDictionary *introRange = nil;
            NSInteger introRank = -1;
            for (NSDictionary *candidate in candidates) {
                NSString *relative = [candidate[@"path"]
                    isKindOfClass:[NSString class]] ? candidate[@"path"] : nil;
                NSString *absolute = relative ? absoluteMap[relative] : nil;
                if (!absolute) continue;
                // The first scene's own file may still hold the
                // intro at a different timestamp range; the same
                // range back to back may not.
                NSDictionary *range = [self
                    ez_freshRangeForCandidate:candidate
                                 absolutePath:absolute
                                      entries:entries
                                       needed:firstStart];
                if ([absolute isEqualToString:entries.firstObject[@"path"]] &&
                    !range) {
                    continue;
                }
                NSInteger rank = 0;
                if (![shownPaths containsObject:absolute] || range) rank += 4;
                if ([preferredPaths containsObject:relative]) rank += 2;
                if ([candidate[@"kind"] isEqualToString:@"image"]) rank += 1;
                if (rank > introRank) {
                    introRank = rank;
                    introCandidate = candidate;
                    introRange = range;
                }
            }
            if (introCandidate) {
                NSMutableDictionary *introEntry =
                    [NSMutableDictionary dictionaryWithDictionary:@{
                        @"path": absoluteMap[introCandidate[@"path"]],
                        @"start_seconds": @0,
                        @"duration_seconds": @(firstStart),
                        @"lyric": @"",
                    }];
                if (introRange) [introEntry addEntriesFromDictionary:introRange];
                [entries insertObject:introEntry atIndex:0];
            }
        }
    }
    // Gap fill with a hard ceiling: no visual -- still, GIF or
    // video -- holds past four seconds while any other visual
    // exists to cut to. Fill preference is relevance first: an
    // unused visual matching the line at the cut, then a relevant
    // visual returning (never back to back), then an unused
    // visual, then any returning visual. The old fill refused
    // zero-score pictures and left the hold whole, which is how
    // one GIF looped for forty-four seconds; generation now
    // covers the truly uncovered moments before this runs, so a
    // returning relevant scene is the honest last resort, not a
    // stretch.
    {
        NSMutableSet<NSString *> *shownPaths = [NSMutableSet set];
        for (NSDictionary *entry in entries) {
            if ([entry[@"path"] isKindOfClass:[NSString class]]) {
                [shownPaths addObject:entry[@"path"]];
            }
        }
        NSMutableArray<NSDictionary *> *unused = [NSMutableArray array];
        for (NSDictionary *candidate in candidates) {
            NSString *relative = [candidate[@"path"] isKindOfClass:[NSString class]]
                ? candidate[@"path"] : nil;
            NSString *absolute = relative ? absoluteMap[relative] : nil;
            if (absolute && ![shownPaths containsObject:absolute]) {
                [unused addObject:candidate];
            }
        }
        NSUInteger fillIterations = 0;
        while (entries.count && targetEnd > 0 &&
               fillIterations++ < 10000) {
            NSUInteger gapIndex = NSNotFound;
            double gapStart = 0, gapEnd = 0, widestExcess = 0;
            for (NSUInteger i = 0; i < entries.count; i++) {
                double start = [entries[i][@"start_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                    ? [entries[i][@"start_seconds"] doubleValue] : 0;
                // The first visual renders from the top, so its
                // hold starts at zero even when planned later.
                double effectiveStart = i == 0 ? MIN(start, 0.0) : start;
                double end = targetEnd;
                if (i + 1 < entries.count) {
                    end = [entries[i + 1][@"start_seconds"]
                        respondsToSelector:@selector(doubleValue)]
                        ? [entries[i + 1][@"start_seconds"] doubleValue] : end;
                }
                double excess = (end - effectiveStart) - 4.0;
                if (excess > widestExcess) {
                    widestExcess = excess;
                    gapIndex = i;
                    gapStart = effectiveStart;
                    gapEnd = end;
                }
            }
            if (gapIndex == NSNotFound) break;
            // Cut about 3.5 seconds in, on a lyric line start when
            // one lands in the window; a long aligned line or an
            // instrumental stretch cuts inside the line being sung
            // there instead of surviving whole.
            double desired = gapStart + 3.5;
            double cut = desired;
            double nearestDistance = DBL_MAX;
            for (NSDictionary *segment in segments) {
                double segmentStart = [segment[@"start"]
                    respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : -1;
                if (segmentStart < gapStart + 2.0 ||
                    segmentStart > MIN(gapStart + 4.0, gapEnd - 1.0)) {
                    continue;
                }
                if (fabs(segmentStart - desired) < nearestDistance) {
                    nearestDistance = fabs(segmentStart - desired);
                    cut = segmentStart;
                }
            }
            if (cut >= gapEnd - 0.5) cut = (gapStart + gapEnd) / 2.0;
            if (cut <= gapStart + 0.5) break;
            NSDictionary *cutSegment = nil;
            double segmentDistance = DBL_MAX;
            for (NSDictionary *segment in segments) {
                double segmentStart = [segment[@"start"]
                    respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : 0;
                double segmentEnd = [segment[@"end"]
                    respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"end"] doubleValue] : segmentStart;
                if (cut >= segmentStart && cut < segmentEnd) {
                    cutSegment = segment;
                    break;
                }
                double distance = cut < segmentStart
                    ? segmentStart - cut : cut - segmentEnd;
                if (distance < segmentDistance) {
                    segmentDistance = distance;
                    cutSegment = segment;
                }
            }
            NSString *cutText = [cutSegment[@"text"]
                isKindOfClass:[NSString class]] ? cutSegment[@"text"] : @"";
            NSString *adjacentBefore = entries[gapIndex][@"path"];
            NSString *adjacentAfter = gapIndex + 1 < entries.count
                ? entries[gapIndex + 1][@"path"] : nil;
            NSDictionary *best = nil;
            NSDictionary *bestRange = nil;
            NSInteger bestRank = -1;
            BOOL bestIsUnused = NO;
            for (NSDictionary *candidate in candidates) {
                NSString *relative = [candidate[@"path"]
                    isKindOfClass:[NSString class]] ? candidate[@"path"] : nil;
                NSString *absolute = relative ? absoluteMap[relative] : nil;
                if (!absolute) continue;
                // A video already on screen returns at a timestamp
                // range nothing has shown yet, including next to
                // itself: a different moment of the same source is
                // a cut, not a repeat. Without a fresh range the
                // old adjacency rule stands.
                NSDictionary *range = [self
                    ez_freshRangeForCandidate:candidate
                                 absolutePath:absolute
                                      entries:entries
                                       needed:gapEnd - cut];
                if (!range &&
                    ([absolute isEqualToString:adjacentBefore] ||
                     [absolute isEqualToString:adjacentAfter])) {
                    continue;
                }
                BOOL isUnused = [unused containsObject:candidate] ||
                    range != nil;
                NSInteger score = cutText.length
                    ? [self ez_scoreCandidate:candidate
                                  againstText:cutText] : 0;
                NSInteger tier;
                if (isUnused && score > 0) tier = 4;
                else if (!isUnused && score > 0) tier = 3;
                else if (isUnused) tier = 2;
                else tier = 1;
                NSInteger rank = tier * 1000 + score;
                if ([candidate[@"kind"] isEqualToString:@"image"]) {
                    rank += 3;
                }
                if ([preferredPaths containsObject:relative]) rank += 2;
                if (!isUnused) {
                    // A returning visual that has been off screen
                    // longest reads as a return, not a repeat.
                    NSInteger lastShown = -1;
                    for (NSInteger e = (NSInteger)entries.count - 1;
                         e >= 0; e--) {
                        if ([entries[e][@"path"]
                                isEqualToString:absolute]) {
                            lastShown = e;
                            break;
                        }
                    }
                    rank += MAX(0, 20 - (NSInteger)entries.count +
                                lastShown);
                }
                if (rank > bestRank) {
                    bestRank = rank;
                    best = candidate;
                    bestRange = range;
                    bestIsUnused = isUnused;
                }
            }
            if (!best) break;
            if (bestIsUnused) [unused removeObject:best];
            NSMutableDictionary *fillEntry =
                [NSMutableDictionary dictionaryWithDictionary:@{
                    @"path": absoluteMap[best[@"path"]],
                    @"start_seconds": @(cut),
                    @"duration_seconds": @3,
                    @"lyric": cutText,
                }];
            if (bestRange) [fillEntry addEntriesFromDictionary:bestRange];
            [entries insertObject:fillEntry atIndex:gapIndex + 1];
        }
    }
    // Clustered starts flash: entries closer than a real hold merge
    // to one visual, keeping a preferred (picked/generated) scene
    // over a gallery fill and otherwise the earlier entry.
    {
        NSMutableSet<NSString *> *preferredAbsolute = [NSMutableSet set];
        for (NSString *relative in preferredPaths) {
            if (absoluteMap[relative]) {
                [preferredAbsolute addObject:absoluteMap[relative]];
            }
        }
        NSMutableArray<NSMutableDictionary *> *spaced = [NSMutableArray array];
        for (NSMutableDictionary *entry in entries) {
            double start = [entry[@"start_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                ? [entry[@"start_seconds"] doubleValue] : 0;
            NSMutableDictionary *previous = spaced.lastObject;
            double previousStart = previous
                ? [previous[@"start_seconds"] doubleValue] : -100;
            if (previous && start - previousStart < 1.0) {
                BOOL entryPreferred = [preferredAbsolute
                    containsObject:entry[@"path"] ?: @""];
                BOOL previousPreferred = [preferredAbsolute
                    containsObject:previous[@"path"] ?: @""];
                if (entryPreferred && !previousPreferred) {
                    [spaced replaceObjectAtIndex:spaced.count - 1
                                      withObject:entry];
                }
                continue;
            }
            [spaced addObject:entry];
        }
        entries = spaced;
    }
    // Durations run to the next cut; lyric stamps and the full caption
    // list come from the segments, never the model's guess.
    NSArray *captions = [self ez_captionsFromSegments:segments];
    for (NSUInteger i = 0; i < entries.count; i++) {
        NSMutableDictionary *entry = entries[i];
        double start = [entry[@"start_seconds"] respondsToSelector:@selector(doubleValue)]
            ? MAX(0.0, [entry[@"start_seconds"] doubleValue]) : 0;
        entry[@"start_seconds"] = @(start);
        double end;
        if (i + 1 < entries.count) {
            double nextStart = [entries[i + 1][@"start_seconds"]
                respondsToSelector:@selector(doubleValue)]
                ? [entries[i + 1][@"start_seconds"] doubleValue] : start + 3;
            end = MAX(nextStart, start + 0.5);
        } else {
            end = targetEnd > start ? targetEnd : start + 3;
        }
        entry[@"duration_seconds"] = @(end - start);
        for (NSDictionary *segment in segments) {
            double segmentStart = [segment[@"start"] respondsToSelector:@selector(doubleValue)]
                ? [segment[@"start"] doubleValue] : 0;
            double segmentEnd = [segment[@"end"] respondsToSelector:@selector(doubleValue)]
                ? [segment[@"end"] doubleValue] : segmentStart;
            if (start >= segmentStart && start < segmentEnd) {
                if ([segment[@"text"] isKindOfClass:[NSString class]]) {
                    entry[@"lyric"] = segment[@"text"];
                }
                entry[@"lyric_start_seconds"] = @(segmentStart);
                entry[@"lyric_end_seconds"] = @(segmentEnd);
                break;
            }
        }
        [entry removeObjectForKey:@"captions"];
        if (i == 0 && captions.count) entry[@"captions"] = captions;
    }
    return entries;
}

+ (NSArray<NSDictionary *> *)ez_fallbackTimeline:(NSArray<NSDictionary *> *)segments
                                      candidates:(NSArray<NSDictionary *> *)candidates
                                     absoluteMap:(NSDictionary<NSString *, NSString *> *)absoluteMap
                                  preferredPaths:(NSSet<NSString *> *)preferredPaths {
    if (!segments.count || !candidates.count) return nil;
    // Slot-based fallback: the same whole-video shot plan the
    // generation decision used. Each ~3.5-second slot takes the
    // most relevant unused visual; a slot nothing unused matches
    // takes a relevant visual returning (never back to back), then
    // an unused visual, then any returning visual. Grouping lyric
    // segments under a few visuals stretched holds across verses,
    // which is the failure this replaces.
    NSArray<NSDictionary *> *slots =
        [self ez_slotsForSegments:segments duration:0];
    if (!slots.count) return nil;
    NSMutableArray *timeline = [NSMutableArray array];
    NSMutableIndexSet *used = [NSMutableIndexSet indexSet];
    NSString *previousPath = nil;
    NSMutableDictionary<NSNumber *, NSNumber *> *rangeOffsets =
        [NSMutableDictionary dictionary];
    for (NSDictionary *slot in slots) {
        NSString *lyric = [slot[@"lyric"] isKindOfClass:[NSString class]]
            ? slot[@"lyric"] : @"";
        NSDictionary *best = nil;
        NSUInteger bestIndex = NSNotFound;
        NSInteger bestRank = -1;
        for (NSUInteger i = 0; i < candidates.count; i++) {
            if (![candidates[i] isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *candidate = candidates[i];
            NSString *relative = [candidate[@"path"]
                isKindOfClass:[NSString class]] ? candidate[@"path"] : nil;
            NSString *absolute = relative ? absoluteMap[relative] : nil;
            if (!absolute) continue;
            // A video with unshown seconds left is a new scene at
            // its next range, even directly after itself; anything
            // else still may not repeat back to back.
            double clipSeconds = [candidate[@"kind"] isEqualToString:@"video"] &&
                    [candidate[@"duration_seconds"]
                        respondsToSelector:@selector(doubleValue)]
                ? [candidate[@"duration_seconds"] doubleValue] : 0;
            double slotSeconds = MAX(0.5,
                [slot[@"end_seconds"] doubleValue] -
                [slot[@"start_seconds"] doubleValue]);
            BOOL hasFreshRange = clipSeconds > 0 &&
                rangeOffsets[@(i)].doubleValue + slotSeconds <=
                    clipSeconds + 0.01;
            if ([absolute isEqualToString:previousPath] && !hasFreshRange) {
                continue;
            }
            BOOL isUnused = ![used containsIndex:i] || hasFreshRange;
            BOOL preferred = [preferredPaths containsObject:relative ?: @""];
            NSInteger score = lyric.length
                ? [self ez_scoreCandidate:candidate againstText:lyric] : 0;
            NSInteger tier;
            if (isUnused && (score > 0 || preferred)) tier = 4;
            else if (!isUnused && score > 0) tier = 3;
            else if (isUnused) tier = 2;
            else tier = 1;
            NSInteger rank = tier * 1000 + score +
                (preferred ? 6 : 0) +
                ([candidate[@"kind"] isEqualToString:@"image"] ? 3 : 1);
            if (rank > bestRank) {
                bestRank = rank;
                best = candidate;
                bestIndex = i;
            }
        }
        if (!best) continue;
        [used addIndex:bestIndex];
        NSString *path = absoluteMap[best[@"path"]];
        double start = [slot[@"start_seconds"] doubleValue];
        double end = [slot[@"end_seconds"] doubleValue];
        NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:
            @{@"path": path, @"start_seconds": @(start),
              @"duration_seconds": @(MAX(0.5, end - start)),
              @"lyric": lyric,
              @"lyric_start_seconds": @(start),
              @"lyric_end_seconds": @(MAX(end, start + 0.5))}];
        if ([best[@"kind"] isEqualToString:@"video"]) {
            double clipSeconds = [best[@"duration_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                ? [best[@"duration_seconds"] doubleValue] : 0;
            NSNumber *key = @(bestIndex);
            double offset = rangeOffsets[key].doubleValue;
            if (clipSeconds > 0 && offset < clipSeconds) {
                entry[@"source_start_seconds"] = @(offset);
                entry[@"source_end_seconds"] =
                    @(MIN(offset + MAX(0.5, end - start), clipSeconds));
                rangeOffsets[key] = @(offset + MAX(0.5, end - start));
            }
        }
        if (!timeline.count) {
            entry[@"captions"] = [self ez_captionsFromSegments:segments];
        }
        [timeline addObject:entry];
        previousPath = path;
    }
    return timeline.count ? timeline : nil;
}

+ (void)ez_planWithSegments:(NSArray<NSDictionary *> *)segments
                 candidates:(NSArray<NSDictionary *> *)candidates
                absoluteMap:(NSDictionary<NSString *, NSString *> *)absoluteMap
             preferredPaths:(NSSet<NSString *> *)preferredPaths
                   duration:(double)duration
                 completion:(void (^)(NSArray<NSDictionary *> * _Nullable,
                                      NSString * _Nullable))completion {
    if (!segments.count || !candidates.count) {
        completion(nil, NSLocalizedString(
            @"EZGallery.PleaseTryADifferentAudioFile", nil));
        return;
    }
    NSMutableArray *payloadCandidates = [NSMutableArray array];
    for (NSDictionary *candidate in candidates) {
        NSMutableDictionary *copy = [candidate mutableCopy];
        if ([preferredPaths containsObject:candidate[@"path"] ?: @""]) {
            copy[@"preferred"] = @YES;
        }
        [payloadCandidates addObject:copy];
    }
    NSDictionary *payload = @{@"lyric_segments": segments,
        @"candidates": payloadCandidates,
        @"track_duration_seconds": @(duration)};
    NSData *payloadData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSString *payloadText = payloadData
        ? [[NSString alloc] initWithData:payloadData encoding:NSUTF8StringEncoding] : @"";
    NSString *prompt = [NSString stringWithFormat:
        @"Plan a lyric-synced music video from the lyric segments and visual candidates below. "
        @"Call create_music_video once with lyric_sync false, audio_source attached, "
        @"image_paths containing the candidate paths you use, and a timeline placing each "
        @"visual at the lyric moment it illustrates. "
        @"The exact lyric moment comes first: match what the line itself says. Theme or vibe "
        @"is background continuity only, never a reason to pick an unrelated visual. "
        @"Place each gif/video scene on the specific lyric line it was generated for "
        @"or illustrates, at that line's segment start; never move a scene to a line "
        @"it does not illustrate just to fill time. Fill the lines between scenes "
        @"with gallery stills, GIFs and video snippets matched to the lyric being "
        @"sung on those lines, so no single visual holds for a long stretch of "
        @"the song: plan the WHOLE track as shots of about 3.5 seconds, no "
        @"visual -- still, GIF or video -- ever holds past four seconds, and "
        @"use as many distinct candidates as that pacing takes (about "
        @"track_duration_seconds / 3.5 shots) instead of stretching a few. "
        @"A visual returns where its "
        @"lyric line repeats (the chorus coming back reuses its scene), and never back to "
        @"back. A video candidate is several scenes, not one: its "
        @"duration_seconds is the whole source, and the same video path may appear in "
        @"several timeline entries at different timestamps. Give each such entry "
        @"source_start_seconds and source_end_seconds naming the slice of the source "
        @"that illustrates that entry's lyric line, inside duration_seconds and about "
        @"as long as the entry's duration_seconds; different lines take different, "
        @"non-overlapping slices, and only a repeated lyric line reuses the same slice. "
        @"Prefer gif/video candidates where the line has motion in it. "
        @"Cover the whole track (track_duration_seconds) from 0 seconds with no gaps, "
        @"start_seconds on segment starts, duration_seconds until the next cut; the last "
        @"visual must not start in the first stretch and hold for the rest of the song. "
        @"Candidates marked preferred were picked or generated for this video: use every "
        @"preferred candidate at least once. "
        @"NEVER use a candidate whose summary/tags mention visible text, words, lettering, "
        @"a logo, signage, a poster, or album/cover artwork. "
        @"Only use candidate paths exactly as given. "
        @"Set each entry's lyric to the exact segment text sung at its start.\n%@",
        payloadText];
    NSDictionary *body = @{
        @"model": @"gpt-6-luna",
        @"messages": @[@{@"role": @"user", @"content": prompt}],
        @"estimated_tokens": @(prompt.length / 4 + 1200),
        @"max_tokens": @8000,
        @"music_video_tools": @YES,
        @"music_video_gif_scenes": @YES,
        @"prompt_preview": @"Lyric-synced music video plan",
    };
    [self ez_post:@"ez-chat" body:body
        completion:^(NSDictionary *json, NSString *postError) {
        NSDictionary *request = [json[@"music_video_request"] isKindOfClass:[NSDictionary class]]
            ? json[@"music_video_request"] : nil;
        NSArray *rawTimeline = [request[@"timeline"] isKindOfClass:[NSArray class]]
            ? request[@"timeline"] : nil;
        NSMutableArray *timeline = [NSMutableArray array];
        for (id entryValue in rawTimeline) {
            if (![entryValue isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *entry = entryValue;
            NSString *relative = [entry[@"path"] isKindOfClass:[NSString class]] ? entry[@"path"] : nil;
            NSString *path = relative ? absoluteMap[relative] : nil;
            if (!path) continue;
            NSMutableDictionary *clean = [NSMutableDictionary dictionaryWithDictionary:@{
                @"path": path,
                @"start_seconds": [entry[@"start_seconds"] isKindOfClass:[NSNumber class]]
                    ? entry[@"start_seconds"] : @0,
                @"duration_seconds": [entry[@"duration_seconds"] isKindOfClass:[NSNumber class]]
                    ? entry[@"duration_seconds"] : @3,
            }];
            if ([entry[@"lyric"] isKindOfClass:[NSString class]]) clean[@"lyric"] = entry[@"lyric"];
            double sourceStart = [entry[@"source_start_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                ? MAX(0.0, [entry[@"source_start_seconds"] doubleValue]) : 0;
            double sourceEnd = [entry[@"source_end_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                ? MAX(0.0, [entry[@"source_end_seconds"] doubleValue]) : 0;
            // Clamp the slice to the source the candidate actually
            // is; a range past its end names moments that do not
            // exist. An end at or before the start is dropped and
            // the entry plays from its start to the clip's end.
            for (NSDictionary *candidate in candidates) {
                if (![candidate[@"path"] isEqualToString:relative]) continue;
                double clipSeconds = [candidate[@"duration_seconds"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [candidate[@"duration_seconds"] doubleValue] : 0;
                if (clipSeconds > 0) {
                    sourceStart = MIN(sourceStart, MAX(0.0, clipSeconds - 0.5));
                    if (sourceEnd > 0) sourceEnd = MIN(sourceEnd, clipSeconds);
                }
                break;
            }
            // A start sent as a string parses the same as a number;
            // write it whenever either bound was given, so a kept
            // end never plays from the top of the file.
            if ([entry[@"source_start_seconds"] respondsToSelector:@selector(doubleValue)] ||
                sourceEnd > sourceStart) {
                clean[@"source_start_seconds"] = @(sourceStart);
            }
            if (sourceEnd > sourceStart) {
                clean[@"source_end_seconds"] = @(sourceEnd);
            }
            // Deterministic no-repeat guard (the prompt asks, this
            // enforces): a visual returns only where its exact lyric
            // line repeats an earlier line it illustrated -- except
            // a video at a different, non-overlapping timestamp
            // range, which is a different moment and may illustrate
            // a different line. Dropped entries leave the previous
            // visual holding longer.
            NSString *lyricKey = [[clean[@"lyric"] isKindOfClass:[NSString class]]
                ? clean[@"lyric"] : @""
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
            BOOL repeatAllowed = NO;
            BOOL seenBefore = NO;
            double cleanStart = [clean[@"source_start_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                ? [clean[@"source_start_seconds"] doubleValue] : 0;
            double cleanEnd = [clean[@"source_end_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                ? [clean[@"source_end_seconds"] doubleValue] : 0;
            if (cleanEnd <= cleanStart) {
                cleanEnd = cleanStart + MAX(0.5,
                    [clean[@"duration_seconds"] doubleValue]);
            }
            for (NSDictionary *prior in timeline) {
                if (![prior[@"path"] isEqualToString:path]) continue;
                double priorStart = [prior[@"source_start_seconds"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [prior[@"source_start_seconds"] doubleValue] : 0;
                double priorEnd = [prior[@"source_end_seconds"]
                        respondsToSelector:@selector(doubleValue)]
                    ? [prior[@"source_end_seconds"] doubleValue] : 0;
                if (priorEnd <= priorStart) {
                    priorEnd = priorStart + MAX(0.5,
                        [prior[@"duration_seconds"] doubleValue]);
                }
                // A non-overlapping slice of the same source is a
                // new scene, not a repeat of the earlier one.
                if (cleanStart >= priorEnd || priorStart >= cleanEnd) {
                    continue;
                }
                seenBefore = YES;
                NSString *priorKey = [[prior[@"lyric"] isKindOfClass:[NSString class]]
                    ? prior[@"lyric"] : @""
                    stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
                if (lyricKey.length && [lyricKey isEqualToString:priorKey]) {
                    repeatAllowed = YES;
                }
            }
            if (seenBefore && !repeatAllowed) continue;
            if ([timeline.lastObject[@"path"] isEqualToString:path] &&
                seenBefore) {
                continue;
            }
            [timeline addObject:clean];
        }
        if (timeline.count >= 2) {
            completion([self ez_repairTimeline:timeline segments:segments
                                    candidates:candidates absoluteMap:absoluteMap
                                preferredPaths:preferredPaths duration:duration],
                       nil);
            return;
        }
        // The planner model failed or returned no usable timeline:
        // the deterministic lyric-grouped fallback still syncs
        // visuals to the lines they match, so the video is not
        // silently degraded to uniform cuts. Only when even the
        // fallback has nothing does the error surface.
        NSArray *fallback = [self ez_fallbackTimeline:segments
                                           candidates:candidates
                                          absoluteMap:absoluteMap
                                       preferredPaths:preferredPaths];
        NSArray *repaired = fallback.count
            ? [self ez_repairTimeline:fallback segments:segments
                           candidates:candidates absoluteMap:absoluteMap
                       preferredPaths:preferredPaths duration:duration]
            : nil;
        completion(repaired.count ? repaired : nil,
                   repaired.count ? nil
                       : (postError ?: NSLocalizedString(
                           @"EZGallery.PleaseTryADifferentAudioFile", nil)));
    }];
}

/// Track length for planning, loaded asynchronously: a synchronous
/// duration read can report zero/indefinite for a file whose tracks
/// are not loaded yet, and planning against zero clustered every
/// scene at the top. Capped at the rendered range when one is set.
+ (void)ez_trackDurationForAudioURL:(NSURL *)audioURL
                maxDurationSeconds:(double)maxDurationSeconds
                        completion:(void (^)(double))completion {
    if (!audioURL) { completion(0); return; }
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:audioURL options:@{
        AVURLAssetPreferPreciseDurationAndTimingKey: @YES,
    }];
    [asset loadValuesAsynchronouslyForKeys:@[@"duration"]
                         completionHandler:^{
        Float64 seconds = CMTimeGetSeconds(asset.duration);
        double duration = isfinite(seconds) && seconds > 0 ? seconds : 0;
        if (maxDurationSeconds > 0 && duration > 0) {
            duration = MIN(duration, maxDurationSeconds);
        }
        completion(duration);
    }];
}

+ (void)prepareLyricSegmentsForAudioURL:(NSURL *)audioURL
                                 lyrics:(NSString *)lyrics
                     maxDurationSeconds:(double)maxDurationSeconds
                             completion:(void (^)(NSArray<NSDictionary *> * _Nullable,
                                                  NSError * _Nullable))completion {
    void (^finish)(NSArray<NSDictionary *> *, NSString *) =
        ^(NSArray<NSDictionary *> *segments, NSString *errorText) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(segments.count ? segments : nil,
                       segments.count ? nil : EZMusicVideoError(errorText));
        });
    };
    if (!audioURL && !lyrics.length) {
        finish(nil, NSLocalizedString(
            @"EZGallery.PleaseTryADifferentAudioFile", nil));
        return;
    }
    [self ez_trackDurationForAudioURL:audioURL
                   maxDurationSeconds:maxDurationSeconds
                           completion:^(double duration) {
        // Timestamped (or partly timestamped) supplied lyrics carry
        // their own timing; no transcription is needed or wanted.
        NSArray *stamped = lyrics.length
            ? [self ez_segmentsFromLyrics:lyrics duration:duration] : @[];
        if (stamped.count) { finish(stamped, nil); return; }
        if (!audioURL) {
            finish(nil, NSLocalizedString(
                @"EZGallery.PleaseTryADifferentAudioFile", nil));
            return;
        }
        [self ez_whisperAudioForURL:audioURL
                 maxDurationSeconds:maxDurationSeconds
                         completion:^(NSData *audioData, NSString *filename) {
            if (!audioData.length) {
                finish(nil, NSLocalizedString(
                    @"EZGallery.PleaseTryADifferentAudioFile", nil));
                return;
            }
            NSDictionary *body = @{
                @"audio_b64": [audioData base64EncodedStringWithOptions:0],
                @"filename": filename ?: @"track.m4a",
                @"timestamps": @YES,
            };
            [self ez_post:@"ez-whisper" body:body
                completion:^(NSDictionary *json, NSString *postError) {
                NSArray *raw = [json[@"segments"] isKindOfClass:[NSArray class]]
                    ? json[@"segments"] : nil;
                NSMutableArray *timed = [NSMutableArray array];
                for (id segmentValue in raw) {
                    if (![segmentValue isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *segment = segmentValue;
                    if (![segment[@"text"] isKindOfClass:[NSString class]]) continue;
                    NSString *text = [segment[@"text"]
                        stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (!text.length) continue;
                    double start = [segment[@"start"] isKindOfClass:[NSNumber class]]
                        ? [segment[@"start"] doubleValue] : 0;
                    double end = [segment[@"end"] isKindOfClass:[NSNumber class]]
                        ? [segment[@"end"] doubleValue] : start;
                    if (duration > 0 && start >= duration) continue;
                    if (duration > 0) end = MIN(end, duration);
                    [timed addObject:@{@"start": @(MAX(0.0, start)),
                                       @"end": @(MAX(end, start)),
                                       @"text": text}];
                }
                if (!timed.count) {
                    finish(nil, postError ?: NSLocalizedString(
                        @"EZGallery.PleaseTryADifferentAudioFile", nil));
                    return;
                }
                // Known lyrics are never re-transcribed for their
                // words: Whisper supplied timing only, aligned onto
                // the supplied lines. Alignment failure surfaces;
                // it never substitutes transcription words. Without
                // supplied lyrics, the transcription text is all
                // there is.
                NSArray *segments = lyrics.length
                    ? [self ez_alignSuppliedLyrics:lyrics
                                 toTimedSegments:timed
                                        duration:duration]
                    : timed;
                finish(segments, NSLocalizedString(
                    @"EZGallery.PleaseTryADifferentAudioFile", nil));
            }];
        }];
    }];
}

+ (void)planTimelineForAudioURL:(NSURL *)audioURL
                 preferredPaths:(NSArray<NSString *> *)preferredPaths
                   descriptions:(NSDictionary<NSString *, NSString *> *)descriptions
                         lyrics:(NSString *)lyrics
               preparedSegments:(NSArray<NSDictionary *> *)preparedSegments
               suppliedTimeline:(NSArray<NSDictionary *> *)suppliedTimeline
             maxDurationSeconds:(double)maxDurationSeconds
                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable,
                                          NSError * _Nullable))completion {
    void (^finish)(NSArray<NSDictionary *> *, NSString *) =
        ^(NSArray<NSDictionary *> *timeline, NSString *errorText) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(timeline.count ? timeline : nil,
                       timeline.count ? nil : EZMusicVideoError(errorText));
        });
    };
    NSMutableDictionary *absoluteMap = [NSMutableDictionary dictionary];
    // Everything preferred (picked/generated scenes) plus enough
    // gallery stills to pace the song between them. A fixed dozen
    // fill pictures capped a 170-second song at nineteen
    // candidates total, so even perfect planning averaged nine
    // seconds a visual before any hold stretched. Size the pool
    // to the lyric lines that need cuts (prepared segments when
    // preflight ran, supplied lyric lines otherwise), bounded so
    // the planner payload stays readable.
    NSUInteger pacingLines = preparedSegments.count;
    double segmentEnd = 0;
    NSMutableString *relevanceText = [NSMutableString string];
    for (NSDictionary *segment in preparedSegments) {
        if (![segment isKindOfClass:[NSDictionary class]]) continue;
        double end = [segment[@"end"]
                respondsToSelector:@selector(doubleValue)]
            ? [segment[@"end"] doubleValue] : 0;
        segmentEnd = MAX(segmentEnd, end);
        if ([segment[@"text"] isKindOfClass:[NSString class]]) {
            [relevanceText appendFormat:@" %@", segment[@"text"]];
        }
    }
    if (!pacingLines && lyrics.length) {
        for (NSString *line in
                 [lyrics componentsSeparatedByString:@"\n"]) {
            if ([line stringByTrimmingCharactersInSet:
                    [NSCharacterSet
                        whitespaceAndNewlineCharacterSet]].length) {
                pacingLines++;
            }
        }
    }
    if (!relevanceText.length && lyrics.length) {
        [relevanceText appendString:lyrics];
    }
    // Enough distinct visuals to cut every 3.5 seconds for the
    // whole track, plus a margin so the planner has a relevant
    // choice per slot instead of whatever survived truncation.
    NSUInteger neededCuts = segmentEnd > 0
        ? (NSUInteger)ceil(segmentEnd / 3.5) : pacingLines;
    NSUInteger maxCandidates = (NSUInteger)preferredPaths.count +
        MAX(neededCuts, (NSUInteger)12) + 12;
    NSArray *candidates = [self ez_candidatesWithPreferred:preferredPaths
                                              descriptions:descriptions
                                             relevanceText:relevanceText
                                                  maxCount:maxCandidates
                                               absoluteMap:absoluteMap];
    if (!candidates.count) {
        finish(nil, NSLocalizedString(@"EZMusicVideo.NoImages", nil));
        return;
    }
    // Preferred identities resolve through the candidate map so a
    // collision-suffixed identity still marks its own file.
    NSMutableSet<NSString *> *preferredRelative = [NSMutableSet set];
    for (NSString *path in preferredPaths) {
        if (!path.length) continue;
        NSString *identity = nil;
        for (NSString *candidateIdentity in absoluteMap) {
            if ([absoluteMap[candidateIdentity] isEqualToString:path]) {
                identity = candidateIdentity;
                break;
            }
        }
        [preferredRelative addObject:identity ?:
            [self ez_relativeIdentityForPath:path]];
    }
    void (^planWithSegments)(NSArray<NSDictionary *> *) =
        ^(NSArray<NSDictionary *> *segments) {
        [self ez_trackDurationForAudioURL:audioURL
                       maxDurationSeconds:maxDurationSeconds
                               completion:^(double duration) {
            if (duration <= 0) {
                for (NSDictionary *segment in segments) {
                    double end = [segment[@"end"]
                            respondsToSelector:@selector(doubleValue)]
                        ? [segment[@"end"] doubleValue] : 0;
                    duration = MAX(duration, end);
                }
            }
            if (suppliedTimeline.count) {
                // A model-supplied timeline with lyric sync goes
                // through the same lyric alignment and repair as a
                // planned one: scenes snap to the lines they name,
                // omitted preferred visuals insert on free lines,
                // and captions come from the segments.
                NSArray *repaired = [self ez_repairTimeline:suppliedTimeline
                                                   segments:segments
                                                 candidates:candidates
                                                absoluteMap:absoluteMap
                                             preferredPaths:preferredRelative
                                                   duration:duration];
                finish(repaired, NSLocalizedString(
                    @"EZGallery.PleaseTryADifferentAudioFile", nil));
                return;
            }
            [self ez_planWithSegments:segments candidates:candidates
                          absoluteMap:absoluteMap
                       preferredPaths:preferredRelative
                             duration:duration
                           completion:^(NSArray<NSDictionary *> *timeline,
                                        NSString *errorText) {
                finish(timeline, errorText);
            }];
        }];
    };
    if (preparedSegments.count) {
        planWithSegments(preparedSegments);
        return;
    }
    [self prepareLyricSegmentsForAudioURL:audioURL lyrics:lyrics
                       maxDurationSeconds:maxDurationSeconds
                               completion:^(NSArray<NSDictionary *> *segments,
                                            NSError *error) {
        if (!segments.count) {
            finish(nil, error.localizedDescription);
            return;
        }
        planWithSegments(segments);
    }];
}

+ (void)planTimelineForAudioURL:(NSURL *)audioURL
                 preferredPaths:(NSArray<NSString *> *)preferredPaths
                         lyrics:(NSString *)lyrics
                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable))completion {
    [self planTimelineForAudioURL:audioURL preferredPaths:preferredPaths
                     descriptions:nil lyrics:lyrics completion:completion];
}

+ (void)planTimelineForAudioURL:(NSURL *)audioURL
                 preferredPaths:(NSArray<NSString *> *)preferredPaths
                   descriptions:(NSDictionary<NSString *, NSString *> *)descriptions
                         lyrics:(NSString *)lyrics
                     completion:(void (^)(NSArray<NSDictionary *> * _Nullable))completion {
    // Legacy nil-on-failure form for callers that did not ask for
    // lyric sync as a hard requirement.
    [self planTimelineForAudioURL:audioURL
                   preferredPaths:preferredPaths
                     descriptions:descriptions
                           lyrics:lyrics
                 preparedSegments:nil
                 suppliedTimeline:nil
               maxDurationSeconds:0
                       completion:^(NSArray<NSDictionary *> *timeline,
                                    NSError *error) {
        completion(timeline);
    }];
}

@end
