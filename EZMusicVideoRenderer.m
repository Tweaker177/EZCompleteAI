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
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSDictionary *entry in timeline) {
        NSString *path = [entry[@"path"] isKindOfClass:[NSString class]] ? entry[@"path"] : nil;
        if (path.length) [paths addObject:path];
    }
    [self ez_renderWithSourcePaths:paths timeline:timeline audioURL:audioURL
                        transition:transition secondsPerImage:0
                maxDurationSeconds:maxDurationSeconds
                   outputDirectory:outputDirectory title:title artist:artist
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
    [self ez_renderWithSourcePaths:paths timeline:nil audioURL:audioURL
                        transition:transition secondsPerImage:secondsPerImage
                maxDurationSeconds:maxDurationSeconds
                   outputDirectory:outputDirectory title:title artist:artist
                        completion:completion];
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
                      completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (!completion) return;
    if (!audioURL || !paths.count || !outputDirectory.length) {
        completion(nil, EZMusicVideoError(NSLocalizedString(@"EZGallery.CouldNotRenderTheSelectedMedia", nil)));
        return;
    }
    __block double stillSeconds = secondsPerImage > 0 ? MIN(6.0, MAX(1.0, secondsPerImage)) : 3.0;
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
            // Caption segments ride the timeline (planner attaches the
            // full segment list; direct entries may carry one lyric).
            NSMutableArray<NSDictionary *> *captions = [NSMutableArray array];
            if (timeline.count) {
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
                double cursorStart = 0;
                for (NSUInteger i = 0; i < sorted.count; i++) {
                    NSDictionary *entry = sorted[i];
                    double start = [entry[@"start_seconds"] respondsToSelector:@selector(doubleValue)]
                        ? MAX(0.0, [entry[@"start_seconds"] doubleValue]) : cursorStart;
                    if (i == 0) start = 0; // first visual holds from the top
                    else start = MAX(start, cursorStart + 0.5);
                    // A hallucinated start at/past the end of the song ends
                    // the timeline instead of stretching past the audio.
                    if (i > 0 && start >= seconds) break;
                    double duration = [entry[@"duration_seconds"] respondsToSelector:@selector(doubleValue)]
                        ? [entry[@"duration_seconds"] doubleValue] : stillSeconds;
                    duration = MAX(0.5, MIN(duration > 0 ? duration : stillSeconds, 30.0));
                    if (i + 1 < sorted.count) {
                        double nextStart = [sorted[i + 1][@"start_seconds"] respondsToSelector:@selector(doubleValue)]
                            ? [sorted[i + 1][@"start_seconds"] doubleValue] : start + duration;
                        nextStart = MIN(nextStart, seconds);
                        if (nextStart > start + 0.5) duration = nextStart - start;
                    }
                    duration = MIN(duration, seconds - start);
                    // Last visual holds to the end of the track: a
                    // timeline shorter than the audio stretches, it
                    // never cycles back and repeats artwork.
                    if (i + 1 == sorted.count) duration = seconds - start;
                    [entryPaths addObject:entry[@"path"]];
                    [entryStarts addObject:@(start)];
                    [durations addObject:@(duration)];
                    double sourceStart = [entry[@"source_start_seconds"] respondsToSelector:@selector(doubleValue)]
                        ? MAX(0.0, [entry[@"source_start_seconds"] doubleValue]) : 0;
                    [entrySourceStarts addObject:@(sourceStart)];
                    NSArray *entryCaptions = [entry[@"captions"] isKindOfClass:[NSArray class]]
                        ? entry[@"captions"] : nil;
                    for (NSDictionary *caption in entryCaptions) {
                        if (![caption isKindOfClass:[NSDictionary class]]) continue;
                        NSString *captionText = EZMusicVideoCaptionText(
                            [caption[@"text"] isKindOfClass:[NSString class]]
                                ? caption[@"text"] : caption[@"lyric"]);
                        if (!captionText.length) continue;
                        id startValue = caption[@"start_seconds"] ?: caption[@"start"];
                        id endValue = caption[@"end_seconds"] ?: caption[@"end"];
                        double captionStart = [startValue respondsToSelector:@selector(doubleValue)]
                            ? MAX(0.0, [startValue doubleValue]) : start;
                        double captionEnd = [endValue respondsToSelector:@selector(doubleValue)]
                            ? [endValue doubleValue] : captionStart + duration;
                        if (captionEnd > captionStart) {
                            [captions addObject:@{@"start": @(captionStart),
                                @"end": @(captionEnd), @"text": captionText}];
                        }
                    }
                    if (!entryCaptions.count) {
                        NSString *lyric = EZMusicVideoCaptionText(entry[@"lyric"]);
                        if (lyric.length) {
                            double lyricStart = [entry[@"lyric_start_seconds"]
                                    respondsToSelector:@selector(doubleValue)]
                                ? MAX(0.0, [entry[@"lyric_start_seconds"] doubleValue]) : start;
                            double lyricEnd = [entry[@"lyric_end_seconds"]
                                    respondsToSelector:@selector(doubleValue)]
                                ? [entry[@"lyric_end_seconds"] doubleValue]
                                : lyricStart + duration;
                            if (lyricEnd > lyricStart) {
                                [captions addObject:@{@"start": @(lyricStart),
                                    @"end": @(lyricEnd), @"text": lyric}];
                            }
                        }
                    }
                    cursorStart = start;
                }
            }
            if (!entryPaths.count) {
                // Stretch stills rather than looping a small set over
                // a long track: repeating artwork reads as filler.
                // No ceiling -- a short set holds longer per image
                // (generation normally fills the shortfall first).
                if (paths.count && stillSeconds * paths.count < seconds) {
                    stillSeconds = seconds / paths.count;
                }
                double cursorStart = 0;
                for (NSString *path in paths) {
                    BOOL video = [@[@"mov", @"mp4", @"m4v", @"avi"] containsObject:path.pathExtension.lowercaseString];
                    Float64 duration = stillSeconds;
                    if (video) {
                        AVURLAsset *clip = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
                        duration = MAX(0.5, MIN(CMTimeGetSeconds(clip.duration), 12.0));
                        if (!isfinite(duration)) duration = stillSeconds;
                    }
                    [entryPaths addObject:path];
                    [entryStarts addObject:@(cursorStart)];
                    [durations addObject:@(duration)];
                    [entrySourceStarts addObject:@0];
                    cursorStart += duration;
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
            for (NSString *path in entryPaths) {
                BOOL video = [@[@"mov", @"mp4", @"m4v", @"avi"] containsObject:path.pathExtension.lowercaseString];
                AVURLAsset *clipAsset = video
                    ? [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil]
                    : nil;
                AVAssetImageGenerator *generator = video
                    ? [[AVAssetImageGenerator alloc] initWithAsset:clipAsset]
                    : nil;
                generator.appliesPreferredTrackTransform = YES;
                [generators addObject:generator ?: (id)[NSNull null]];
                NSString *extension = path.pathExtension.lowercaseString;
                BOOL stillImage = !video && ![@[@"gif", @"webp"] containsObject:extension];
                [stillImageFlags addObject:@(stillImage)];
                // Motion sources loop at natural speed for however
                // long the entry holds (a chorus scene returning, a
                // section-length hold); stills have no loop.
                Float64 loop = 0;
                if (video) {
                    Float64 clipSeconds = CMTimeGetSeconds(clipAsset.duration);
                    if (isfinite(clipSeconds) && clipSeconds > 0) loop = clipSeconds;
                } else if (!stillImage) {
                    loop = EZMusicVideoAnimatedLoopSeconds(path);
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
            CGImageRef (^copyFrameForSource)(NSUInteger, Float64) = ^CGImageRef(NSUInteger sourceIndex, Float64 sourceTime) {
                NSString *sourcePath = entryPaths[sourceIndex];
                AVAssetImageGenerator *sourceGenerator = (id)generators[sourceIndex];
                if ((id)sourceGenerator != (id)[NSNull null]) {
                    Float64 loop = loopSeconds[sourceIndex].doubleValue;
                    Float64 clipTime = loop > 0
                        ? fmod(MAX(0.0, sourceTime), loop)
                        : MAX(0.0, sourceTime);
                    return [sourceGenerator copyCGImageAtTime:CMTimeMakeWithSeconds(clipTime, 600)
                                                     actualTime:nil error:nil];
                }
                if (stillImageFlags[sourceIndex].boolValue) {
                    NSValue *cached = stillCache[sourcePath];
                    if (cached) {
                        return CGImageRetain((CGImageRef)[cached pointerValue]);
                    }
                    CGImageRef image = [EZImageOrientation
                        copyUprightImageAtPath:sourcePath
                                    frameIndex:0
                                  maxPixelSize:1024];
                    if (image) {
                        stillCache[sourcePath] =
                            [NSValue valueWithPointer:(void *)image];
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
                Float64 timeInLoop = fmod(MAX(0.0, sourceTime), sourceDuration);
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
                    return CGImageRetain((CGImageRef)[cachedFrame pointerValue]);
                }
                CGImageRef image = [EZImageOrientation
                    copyUprightImageAtPath:sourcePath
                                frameIndex:frame
                              maxPixelSize:1024];
                if (image) {
                    stillCache[cacheKey] =
                        [NSValue valueWithPointer:(void *)image];
                    return CGImageRetain(image);
                }
                return nil;
            };

            CGColorSpaceRef renderColorSpace = CGColorSpaceCreateDeviceRGB();
            NSInteger totalFrames = MAX(1, (NSInteger)ceil(seconds * fps));
            BOOL appendFailed = NO;
            NSUInteger writtenFrames = 0;
            for (NSInteger frameIndex = 0; frameIndex < totalFrames; frameIndex++) {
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
                EZDrawMusicVideoWatermark(context, canvas,
                    EZMusicVideoWatermarkAlpha(timeline, seconds));
                CGContextRelease(context);
                CVPixelBufferUnlockBaseAddress(buffer, 0);
                CGImageRelease(image);
                while (!input.readyForMoreMediaData && writer.status == AVAssetWriterStatusWriting) {
                    [NSThread sleepForTimeInterval:0.002];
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
                    exporter.outputURL = finalURL;
                    exporter.outputFileType = AVFileTypeMPEG4;
                    exporter.shouldOptimizeForNetworkUse = YES;
                    [exporter exportAsynchronouslyWithCompletionHandler:^{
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

@implementation EZLyricMusicVideoPlanner

+ (void)ez_post:(NSString *)function body:(NSDictionary *)body
     completion:(void (^)(NSDictionary * _Nullable))completion {
    NSString *token = [EZAuthManager shared].accessToken;
    if (!token.length) { completion(nil); return; }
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
            completion([json isKindOfClass:[NSDictionary class]] ? json : nil);
        }] resume];
}

/// Audio bytes Whisper can actually accept for lyric timing. A song
/// attached as a WAV routinely exceeds Whisper's upload ceiling, and
/// returning no timing for it left the planned timeline empty and the
/// video on uniform cuts with no captions. Oversized or unsupported
/// audio is converted to M4A first; only a conversion failure (or a
/// converted file still over the ceiling) yields nil.
+ (void)ez_whisperAudioForURL:(NSURL *)audioURL
                   completion:(void (^)(NSData * _Nullable, NSString *))completion {
    static NSUInteger const kEZWhisperUploadCeiling = 24 * 1024 * 1024;
    NSSet<NSString *> *accepted = [NSSet setWithArray:@[
        @"flac", @"m4a", @"mp3", @"mp4", @"mpeg",
        @"mpga", @"oga", @"ogg", @"wav", @"webm"]];
    NSNumber *size = nil;
    [audioURL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    if (size && size.unsignedLongLongValue <= kEZWhisperUploadCeiling &&
        [accepted containsObject:audioURL.pathExtension.lowercaseString]) {
        NSData *data = [NSData dataWithContentsOfURL:audioURL];
        completion(data.length ? data : nil,
                   audioURL.lastPathComponent ?: @"track.m4a");
        return;
    }
    AVAssetExportSession *export = [[AVAssetExportSession alloc]
        initWithAsset:[AVAsset assetWithURL:audioURL]
           presetName:AVAssetExportPresetAppleM4A];
    if (!export) { completion(nil, @"track.m4a"); return; }
    NSString *name = [NSString stringWithFormat:@"ez-whisper-timing-%@.m4a",
        NSUUID.UUID.UUIDString];
    NSURL *outURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    export.outputURL = outURL;
    export.outputFileType = AVFileTypeAppleM4A;
    [export exportAsynchronouslyWithCompletionHandler:^{
        NSData *data = export.status == AVAssetExportSessionStatusCompleted
            ? [NSData dataWithContentsOfURL:outURL] : nil;
        [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
        completion(data.length && data.length <= kEZWhisperUploadCeiling
                       ? data : nil,
                   name);
    }];
}

+ (NSArray<NSDictionary *> *)ez_segmentsFromLyrics:(NSString *)lyrics {
    NSMutableArray *segments = [NSMutableArray array];
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"\\[(\\d{1,2}):(\\d{2})(?:\\.(\\d{1,3}))?\\]\\s*(.+)"
        options:0 error:nil];
    for (NSString *line in [lyrics componentsSeparatedByCharactersInSet:
             [NSCharacterSet newlineCharacterSet]]) {
        NSTextCheckingResult *match = [regex firstMatchInString:line options:0
            range:NSMakeRange(0, line.length)];
        if (!match) continue;
        double start = [line substringWithRange:[match rangeAtIndex:1]].doubleValue * 60
            + [line substringWithRange:[match rangeAtIndex:2]].doubleValue;
        if ([match rangeAtIndex:3].location != NSNotFound) {
            NSString *frac = [line substringWithRange:[match rangeAtIndex:3]];
            start += frac.doubleValue / pow(10.0, (double)frac.length);
        }
        NSString *text = [[line substringWithRange:[match rangeAtIndex:4]]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (text.length) [segments addObject:@{@"start": @(start), @"text": text}];
    }
    for (NSUInteger i = 0; i < segments.count; i++) {
        double start = [segments[i][@"start"] doubleValue];
        double end = i + 1 < segments.count ? [segments[i + 1][@"start"] doubleValue] : start + 4;
        segments[i] = @{@"start": @(start), @"end": @(MAX(end, start + 0.5)),
                        @"text": segments[i][@"text"]};
    }
    return segments;
}

+ (NSArray<NSDictionary *> *)ez_candidatesWithPreferred:(NSArray<NSString *> *)preferred
                                           descriptions:(NSDictionary<NSString *, NSString *> *)descriptions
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
        // Existing motion carries a music video better than a still:
        // gallery GIFs and videos come before stills at equal knowledge.
        NSSet *motion = [NSSet setWithArray:@[@"gif", @"webp", @"mp4", @"mov", @"m4v"]];
        BOOL aMotion = [motion containsObject:a.pathExtension.lowercaseString];
        BOOL bMotion = [motion containsObject:b.pathExtension.lowercaseString];
        if (aMotion != bMotion) return aMotion ? NSOrderedAscending : NSOrderedDescending;
        return [b compare:a];
    }];
    for (NSString *path in galleryPaths) {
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
        NSString *relative = [path hasPrefix:gallery]
            ? [@"EZPhotoGallery/" stringByAppendingString:path.lastPathComponent]
            : [@"EZAttachments/" stringByAppendingString:path.lastPathComponent];
        if (absoluteMap[relative]) continue;
        absoluteMap[relative] = path;
        NSMutableDictionary *candidate = [NSMutableDictionary dictionaryWithDictionary:
            @{@"path": relative, @"kind": [@[@"mp4", @"mov", @"m4v"]
                containsObject:path.pathExtension.lowercaseString] ? @"video"
                : [@[@"gif", @"webp"]
                    containsObject:path.pathExtension.lowercaseString]
                    ? @"gif" : @"image"}];
        NSDictionary *entry = [allDescriptions[path] isKindOfClass:[NSDictionary class]]
            ? allDescriptions[path] : nil;
        if ([entry[@"summary"] isKindOfClass:[NSString class]]) candidate[@"summary"] = entry[@"summary"];
        // Caller-known description (a generated image's prompt) when
        // gallery analysis has not seen the file yet.
        if (!candidate[@"summary"] && [descriptions[path] isKindOfClass:[NSString class]]) {
            candidate[@"summary"] = descriptions[path];
        }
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
            if (isfinite(seconds) && seconds > 0) candidate[@"duration_seconds"] = @(llround(seconds));
            CGSize size = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject.naturalSize;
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
    NSMutableArray<NSDictionary *> *sorted = [NSMutableArray array];
    for (NSDictionary *segment in segments) {
        if ([segment isKindOfClass:[NSDictionary class]]) [sorted addObject:segment];
    }
    [sorted sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double av = [a[@"start"] respondsToSelector:@selector(doubleValue)]
            ? [a[@"start"] doubleValue] : 0;
        double bv = [b[@"start"] respondsToSelector:@selector(doubleValue)]
            ? [b[@"start"] doubleValue] : 0;
        return av < bv ? NSOrderedAscending : av > bv ? NSOrderedDescending : NSOrderedSame;
    }];
    NSMutableArray *captions = [NSMutableArray array];
    for (NSUInteger i = 0; i < sorted.count; i++) {
        NSDictionary *segment = sorted[i];
        NSString *text = EZMusicVideoCaptionText(segment[@"text"]);
        double start = [segment[@"start"] respondsToSelector:@selector(doubleValue)]
            ? MAX(0.0, [segment[@"start"] doubleValue]) : 0;
        double end = [segment[@"end"] respondsToSelector:@selector(doubleValue)]
            ? [segment[@"end"] doubleValue] : start + 4;
        // A segment whose end runs past the next line must not cover
        // it: the next sung line replaces this caption at its start.
        if (i + 1 < sorted.count) {
            double nextStart = [sorted[i + 1][@"start"] respondsToSelector:@selector(doubleValue)]
                ? [sorted[i + 1][@"start"] doubleValue] : 0;
            if (nextStart > start) end = MIN(end, nextStart);
        }
        if (text.length && end > start) {
            [captions addObject:@{@"start_seconds": @(start),
                @"end_seconds": @(end), @"text": text}];
        }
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
/// timestamp still comes from the audio.
+ (NSArray<NSDictionary *> *)ez_alignSuppliedLyrics:(NSString *)lyrics
                                  toTimedSegments:(NSArray<NSDictionary *> *)timed {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *rawLine in [lyrics componentsSeparatedByCharactersInSet:
             [NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (!line.length) continue;
        // Section headers are not sung lines.
        if ([line hasPrefix:@"["] && [line hasSuffix:@"]"] &&
            [line rangeOfString:@":"].location == NSNotFound) continue;
        [lines addObject:line];
    }
    if (!lines.count || !timed.count) return timed;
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
    if (!n || !m || n > 4000 || m > 4000) return timed;
    // Sequence alignment: exact word match rewards, a substituted
    // (misheard) word costs less than skipping either side, so the
    // two word streams stay in lockstep through repeats.
    NSUInteger width = m + 1;
    int *score = calloc((n + 1) * width, sizeof(int));
    char *choice = calloc((n + 1) * width, sizeof(char));
    if (!score || !choice) { free(score); free(choice); return timed; }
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
    NSMutableArray<NSNumber *> *lineStarts = [NSMutableArray array];
    for (NSUInteger li = 0; li < lines.count; li++) {
        [lineStarts addObject:@(-1)];
    }
    NSUInteger i = n, j = m;
    while (i > 0 && j > 0) {
        char step = choice[i * width + j];
        if (step == 'D') {
            NSUInteger li = suppliedLine[i - 1].unsignedIntegerValue;
            // Backtracking walks backwards, so the last write for a
            // line is its first aligned word.
            lineStarts[li] = timedTimes[j - 1];
            i--; j--;
        } else if (step == 'U') {
            i--;
        } else {
            j--;
        }
    }
    free(score); free(choice);
    // Lines with no aligned word interpolate between their timed
    // neighbours; starts stay monotonic in song order.
    double previous = -1;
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
                start = previous + 3.0;
            } else {
                return timed;
            }
            lineStarts[li] = @(start);
        }
        if (previous >= 0 && start <= previous) {
            start = previous + 0.05;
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
        [aligned addObject:@{@"start": @(start),
                             @"end": @(MAX(end, start + 0.5)),
                             @"text": lines[li]}];
    }
    return aligned.count ? aligned : timed;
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
    double targetEnd = MAX(duration, lastSegmentEnd);
    // Snap an entry to the segment its lyric names (closest match when
    // the line repeats), so a scene generated for a later line is not
    // shown over an earlier one.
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
        NSDictionary *bestSegment = nil;
        NSInteger bestScore = 0;
        for (NSDictionary *segment in segments) {
            NSInteger score = [self ez_scoreCandidate:candidate
                                          againstText:segment[@"text"] ?: @""];
            if (score > bestScore) { bestScore = score; bestSegment = segment; }
        }
        double start;
        if (bestSegment) {
            start = [bestSegment[@"start"] respondsToSelector:@selector(doubleValue)]
                ? [bestSegment[@"start"] doubleValue] : 0;
        } else {
            // No lyric match (a picture of the user, say): place it
            // on the earliest lyric line that has no visual yet, in
            // song order, so it appears on a real line instead of
            // being spread by the clock or stacked at the top.
            NSMutableSet<NSNumber *> *takenStarts = [NSMutableSet set];
            for (NSDictionary *entry in entries) {
                double taken = [entry[@"start_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                    ? [entry[@"start_seconds"] doubleValue] : 0;
                [takenStarts addObject:@(llround(taken * 10))];
            }
            NSDictionary *openSegment = nil;
            for (NSDictionary *segment in segments) {
                double segmentStart = [segment[@"start"]
                    respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : 0;
                if (![takenStarts containsObject:@(llround(segmentStart * 10))]) {
                    openSegment = segment;
                    break;
                }
            }
            if (!openSegment) openSegment = segments.firstObject;
            start = [openSegment[@"start"] respondsToSelector:@selector(doubleValue)]
                ? [openSegment[@"start"] doubleValue] : 0;
            bestSegment = openSegment;
        }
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
    // Gap fill: a handful of generated GIF scenes cannot carry a
    // whole song by holding. Wherever one visual would sit on screen
    // for a long stretch, cut in an unused candidate — gallery
    // stills first, matched to the lyric sung at the cut — so the
    // scenes spread across the track with pictures between them
    // instead of one GIF looping for minutes.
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
        while (unused.count && entries.count && targetEnd > 0) {
            NSUInteger gapIndex = NSNotFound;
            double gapStart = 0, gapEnd = 0, widest = 15.0;
            for (NSUInteger i = 0; i < entries.count; i++) {
                double start = [entries[i][@"start_seconds"]
                    respondsToSelector:@selector(doubleValue)]
                    ? [entries[i][@"start_seconds"] doubleValue] : 0;
                double end = targetEnd;
                if (i + 1 < entries.count) {
                    end = [entries[i + 1][@"start_seconds"]
                        respondsToSelector:@selector(doubleValue)]
                        ? [entries[i + 1][@"start_seconds"] doubleValue] : end;
                }
                if (end - start > widest) {
                    widest = end - start;
                    gapIndex = i;
                    gapStart = start;
                    gapEnd = end;
                }
            }
            if (gapIndex == NSNotFound) break;
            // Cut on the lyric line nearest the gap's midpoint,
            // keeping a real hold on both sides of the cut. No line
            // starts inside the gap (an instrumental stretch), so
            // there is no lyric to sync a cut to: leave the hold.
            double midpoint = (gapStart + gapEnd) / 2.0;
            double cut = midpoint;
            NSDictionary *cutSegment = nil;
            double nearestDistance = DBL_MAX;
            for (NSDictionary *segment in segments) {
                double segmentStart = [segment[@"start"]
                    respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : 0;
                if (segmentStart < gapStart + 3.0 ||
                    segmentStart > gapEnd - 3.0) continue;
                if (fabs(segmentStart - midpoint) < nearestDistance) {
                    nearestDistance = fabs(segmentStart - midpoint);
                    cut = segmentStart;
                    cutSegment = segment;
                }
            }
            if (!cutSegment) break;
            NSString *cutText = [cutSegment[@"text"] isKindOfClass:[NSString class]]
                ? cutSegment[@"text"] : @"";
            NSDictionary *best = nil;
            NSInteger bestScore = NSIntegerMin;
            for (NSDictionary *candidate in unused) {
                NSInteger score = [self ez_scoreCandidate:candidate
                                              againstText:cutText];
                // Stills fill between scenes; another GIF only when
                // no still is left or it matches the line far better.
                if ([candidate[@"kind"] isEqualToString:@"image"]) score += 3;
                if (score > bestScore) { bestScore = score; best = candidate; }
            }
            if (!best) break;
            [unused removeObject:best];
            [entries insertObject:[NSMutableDictionary dictionaryWithDictionary:@{
                @"path": absoluteMap[best[@"path"]],
                @"start_seconds": @(cut),
                @"duration_seconds": @3,
                @"lyric": cutText,
            }] atIndex:gapIndex + 1];
        }
    }
    // Durations run to the next cut; lyric stamps and the full caption
    // list come from the segments, never the model's guess.
    NSArray *captions = [self ez_captionsFromSegments:segments];
    for (NSUInteger i = 0; i < entries.count; i++) {
        NSMutableDictionary *entry = entries[i];
        double start = [entry[@"start_seconds"] respondsToSelector:@selector(doubleValue)]
            ? MAX(0.0, [entry[@"start_seconds"] doubleValue]) : 0;
        if (i == 0) start = 0;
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
                                     absoluteMap:(NSDictionary<NSString *, NSString *> *)absoluteMap {
    if (!segments.count || !candidates.count) return nil;
    // No repeating artwork: each candidate is used at most once. When
    // there are fewer candidates than lyric segments, consecutive
    // segments are grouped under one visual (it holds longer) instead
    // of cycling back through images already shown.
    NSUInteger entryCount = MIN(candidates.count, segments.count);
    NSMutableArray *timeline = [NSMutableArray array];
    NSMutableIndexSet *used = [NSMutableIndexSet indexSet];
    for (NSUInteger group = 0; group < entryCount; group++) {
        NSUInteger firstSegment = group * segments.count / entryCount;
        NSUInteger nextFirst = (group + 1) * segments.count / entryCount;
        if (nextFirst <= firstSegment) nextFirst = firstSegment + 1;
        NSMutableString *groupText = [NSMutableString string];
        for (NSUInteger si = firstSegment; si < MIN(nextFirst, segments.count); si++) {
            id seg = segments[si];
            if ([seg isKindOfClass:[NSDictionary class]] &&
                [seg[@"text"] isKindOfClass:[NSString class]]) {
                [groupText appendFormat:@" %@",
                    [seg[@"text"] lowercaseString]];
            }
        }
        NSInteger bestScore = -1;
        NSUInteger bestIndex = NSNotFound;
        for (NSUInteger i = 0; i < candidates.count; i++) {
            if ([used containsIndex:i]) continue;
            if (![candidates[i] isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *candidate = candidates[i];
            NSMutableArray<NSString *> *tags = [NSMutableArray array];
            if ([candidate[@"tags"] isKindOfClass:[NSArray class]]) {
                for (id tag in candidate[@"tags"]) {
                    if ([tag isKindOfClass:[NSString class]]) [tags addObject:tag];
                }
            }
            NSString *haystack = [[NSString stringWithFormat:@"%@ %@ %@",
                [candidate[@"summary"] isKindOfClass:[NSString class]] ? candidate[@"summary"] : @"",
                [tags componentsJoinedByString:@" "],
                [candidate[@"path"] isKindOfClass:[NSString class]] ? candidate[@"path"] : @""] lowercaseString];
            NSInteger score = 0;
            for (NSString *word in [groupText componentsSeparatedByCharactersInSet:
                     [NSCharacterSet alphanumericCharacterSet].invertedSet]) {
                if (word.length > 3 && [haystack containsString:word]) score += 2;
            }
            // Prefer earlier candidates on ties (preferred/generated
            // order is the song order the caller chose).
            if (score > bestScore) { bestScore = score; bestIndex = i; }
        }
        if (bestIndex == NSNotFound) break;
        [used addIndex:bestIndex];
        NSDictionary *segment = [segments[firstSegment] isKindOfClass:[NSDictionary class]]
            ? segments[firstSegment] : @{};
        double start = [segment[@"start"] isKindOfClass:[NSNumber class]]
            ? [segment[@"start"] doubleValue] : 0;
        double end = start;
        if (nextFirst < segments.count &&
            [segments[nextFirst] isKindOfClass:[NSDictionary class]] &&
            [segments[nextFirst][@"start"] isKindOfClass:[NSNumber class]]) {
            end = [segments[nextFirst][@"start"] doubleValue];
        } else {
            NSDictionary *last = [segments.lastObject isKindOfClass:[NSDictionary class]]
                ? segments.lastObject : @{};
            end = [last[@"end"] isKindOfClass:[NSNumber class]]
                ? [last[@"end"] doubleValue] : start + 4;
        }
        id bestPath = [candidates[bestIndex] isKindOfClass:[NSDictionary class]]
            ? candidates[bestIndex][@"path"] : nil;
        NSString *path = [bestPath isKindOfClass:[NSString class]] ? absoluteMap[bestPath] : nil;
        if (path) {
            NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:
                @{@"path": path, @"start_seconds": @(start),
                  @"duration_seconds": @(MAX(0.5, end - start)),
                  @"lyric": [segment[@"text"] isKindOfClass:[NSString class]] ? segment[@"text"] : @"",
                  @"lyric_start_seconds": @(start),
                  @"lyric_end_seconds": @(MAX(end, start + 0.5))}];
            if (!timeline.count) {
                entry[@"captions"] = [self ez_captionsFromSegments:segments];
            }
            [timeline addObject:entry];
        }
    }
    return timeline.count ? timeline : nil;
}

+ (void)ez_planWithSegments:(NSArray<NSDictionary *> *)segments
                 candidates:(NSArray<NSDictionary *> *)candidates
                absoluteMap:(NSDictionary<NSString *, NSString *> *)absoluteMap
             preferredPaths:(NSSet<NSString *> *)preferredPaths
                   duration:(double)duration
                 completion:(void (^)(NSArray<NSDictionary *> * _Nullable))completion {
    if (!segments.count || !candidates.count) { completion(nil); return; }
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
        @"with gallery stills matched to the lyric being sung on those lines, so no "
        @"single visual holds for a long stretch of the song. "
        @"A visual returns where its "
        @"lyric line repeats (the chorus coming back reuses its scene), and never back to "
        @"back. Prefer gif/video candidates where the line has motion in it. "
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
        @"max_tokens": @4000,
        @"music_video_tools": @YES,
        @"music_video_gif_scenes": @YES,
        @"prompt_preview": @"Lyric-synced music video plan",
    };
    [self ez_post:@"ez-chat" body:body completion:^(NSDictionary *json) {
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
            // Caption timing comes from the segments themselves, never
            // from the model's guess: attach every segment once, and
            // stamp the entry with the line sung at its start.
            if (!timeline.count) clean[@"captions"] = [self ez_captionsFromSegments:segments];
            double entryStart = [clean[@"start_seconds"] respondsToSelector:@selector(doubleValue)]
                ? [clean[@"start_seconds"] doubleValue] : 0;
            for (NSDictionary *segment in segments) {
                double segmentStart = [segment[@"start"] respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"start"] doubleValue] : 0;
                double segmentEnd = [segment[@"end"] respondsToSelector:@selector(doubleValue)]
                    ? [segment[@"end"] doubleValue] : segmentStart;
                if (entryStart >= segmentStart && entryStart < segmentEnd) {
                    if (![clean[@"lyric"] isKindOfClass:[NSString class]] ||
                        ![clean[@"lyric"] length]) {
                        clean[@"lyric"] = segment[@"text"] ?: @"";
                    }
                    clean[@"lyric_start_seconds"] = @(segmentStart);
                    clean[@"lyric_end_seconds"] = @(segmentEnd);
                    break;
                }
            }
            if ([entry[@"source_start_seconds"] isKindOfClass:[NSNumber class]]) {
                clean[@"source_start_seconds"] = entry[@"source_start_seconds"];
            }
            // Deterministic no-repeat guard (the prompt asks, this
            // enforces): a visual returns only where its exact lyric
            // line repeats an earlier line it illustrated. Dropped
            // entries leave the previous visual holding longer.
            NSString *lyricKey = [[clean[@"lyric"] isKindOfClass:[NSString class]]
                ? clean[@"lyric"] : @""
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
            BOOL repeatAllowed = NO;
            BOOL seenBefore = NO;
            for (NSDictionary *prior in timeline) {
                if (![prior[@"path"] isEqualToString:path]) continue;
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
            if ([timeline.lastObject[@"path"] isEqualToString:path]) continue;
            [timeline addObject:clean];
        }
        if (timeline.count >= 2) {
            completion([self ez_repairTimeline:timeline segments:segments
                                    candidates:candidates absoluteMap:absoluteMap
                                preferredPaths:preferredPaths duration:duration]);
            return;
        }
        NSArray *fallback = [self ez_fallbackTimeline:segments
                                           candidates:candidates
                                          absoluteMap:absoluteMap];
        completion([self ez_repairTimeline:fallback segments:segments
                                candidates:candidates absoluteMap:absoluteMap
                            preferredPaths:preferredPaths duration:duration]);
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
    // ez_post completes on a URLSession background queue while the early
    // nil paths fire inline; callers touch UIKit, so every completion
    // hops to the main queue exactly once through this wrapper.
    void (^mainCompletion)(NSArray<NSDictionary *> * _Nullable) =
        ^(NSArray<NSDictionary *> * _Nullable timeline) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(timeline); });
        };
    NSMutableDictionary *absoluteMap = [NSMutableDictionary dictionary];
    // Everything preferred (picked/generated scenes) plus gallery
    // stills to fill between them: eight GIF scenes alone cannot
    // carry a three-minute song without long stuck holds, so the
    // candidate set always carries a dozen gallery pictures beyond
    // the preferred scenes for the planner and the gap fill.
    NSUInteger maxCandidates = (NSUInteger)preferredPaths.count + 12;
    NSArray *candidates = [self ez_candidatesWithPreferred:preferredPaths
                                              descriptions:descriptions
                                                  maxCount:maxCandidates
                                               absoluteMap:absoluteMap];
    if (!candidates.count) { mainCompletion(nil); return; }
    // The planner must know the track length: lyric segments can end
    // long before the audio does, and a plan covering only the
    // segments leaves the last visual holding for the remainder.
    double duration = 0;
    if (audioURL) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:audioURL options:nil];
        Float64 seconds = CMTimeGetSeconds(asset.duration);
        if (isfinite(seconds) && seconds > 0) duration = seconds;
    }
    NSString *gallery = EZPhotoGalleryDirectory();
    NSMutableSet<NSString *> *preferredRelative = [NSMutableSet set];
    for (NSString *path in preferredPaths) {
        if (!path.length) continue;
        [preferredRelative addObject:[path hasPrefix:gallery]
            ? [@"EZPhotoGallery/" stringByAppendingString:path.lastPathComponent]
            : [@"EZAttachments/" stringByAppendingString:path.lastPathComponent]];
    }
    NSArray *segments = lyrics.length ? [self ez_segmentsFromLyrics:lyrics] : @[];
    if (segments.count) {
        [self ez_planWithSegments:segments candidates:candidates
                      absoluteMap:absoluteMap preferredPaths:preferredRelative
                         duration:duration completion:mainCompletion];
        return;
    }
    if (!audioURL) { mainCompletion(nil); return; }
    [self ez_whisperAudioForURL:audioURL
                     completion:^(NSData *audioData, NSString *filename) {
        if (!audioData.length) { mainCompletion(nil); return; }
        NSDictionary *body = @{
            @"audio_b64": [audioData base64EncodedStringWithOptions:0],
            @"filename": filename ?: @"track.m4a",
            @"timestamps": @YES,
        };
        [self ez_post:@"ez-whisper" body:body completion:^(NSDictionary *json) {
        NSArray *raw = [json[@"segments"] isKindOfClass:[NSArray class]] ? json[@"segments"] : nil;
        NSMutableArray *timed = [NSMutableArray array];
        for (id segmentValue in raw) {
            if (![segmentValue isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *segment = segmentValue;
            if (![segment[@"text"] isKindOfClass:[NSString class]]) continue;
            NSString *text = [segment[@"text"] stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!text.length) continue;
            [timed addObject:@{@"start": [segment[@"start"] isKindOfClass:[NSNumber class]]
                                   ? segment[@"start"] : @0,
                               @"end": [segment[@"end"] isKindOfClass:[NSNumber class]]
                                   ? segment[@"end"] : @0, @"text": text}];
        }
        if (!timed.count) { mainCompletion(nil); return; }
        // Known lyrics are never re-transcribed for their words:
        // Whisper supplied timing only, aligned onto the supplied
        // lines. Without supplied lyrics, the transcription text
        // is all there is.
        NSArray *segments = lyrics.length
            ? [self ez_alignSuppliedLyrics:lyrics toTimedSegments:timed]
            : timed;
        [self ez_planWithSegments:segments candidates:candidates
                      absoluteMap:absoluteMap preferredPaths:preferredRelative
                         duration:duration completion:mainCompletion];
        }];
    }];
}

@end
