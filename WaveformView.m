#import "WaveformView.h"
@import AVFoundation;

@interface WaveformView ()

// internal downsampled amplitudes [0..1] — one value per horizontal sample
@property (nonatomic, strong) NSMutableData *amplitudesData; // floats
@property (nonatomic) NSUInteger amplitudeCount;
@property (nonatomic) CGFloat cachedScale; // for faster redraw decisions

// Realtime circular buffer for display
@property (nonatomic, strong) NSMutableData *realtimeData; // floats
@property (nonatomic) NSUInteger realtimeCount;
@property (nonatomic) NSUInteger realtimeWriteIndex;

// Display link for smooth progress updates (optional)
// High-resolution peaks (max abs per ~48-frame bucket) retained from the
// last static render, so a zoomed window draws real detail.
@property (nonatomic, strong) NSMutableData *peakData; // floats
@property (nonatomic) NSUInteger peakCount;

@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic) CGFloat targetProgress;

@end

@implementation WaveformView

#pragma mark - Defaults

- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) [self commonInit];
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if (self = [super initWithCoder:coder]) [self commonInit];
    return self;
}

- (void)commonInit {
    self.backgroundColor = [UIColor clearColor];
    self.waveColor = [UIColor colorWithRed:0.12 green:0.56 blue:0.95 alpha:1.0]; // blue
    self.secondaryWaveColor = [self.waveColor colorWithAlphaComponent:0.45];
    self.progressColor = [UIColor colorWithRed:1.0 green:0.3 blue:0.2 alpha:1.0]; // orange/red
    self.lineWidth = 1.0;
    self.symmetric = YES;

    self.amplitudeCount = 0;
    self.cachedScale = 0;
    _visibleWindowStart = 0.0;
    _visibleWindowLength = 1.0;

    self.realtimeCount = 256;
    self.realtimeData = [NSMutableData dataWithLength:sizeof(float) * self.realtimeCount];
    self.realtimeWriteIndex = 0;
    self.realtimeCount = self.realtimeCount;
    self.targetProgress = 0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // If width changed enough, rebuild amplitudes slot count
    CGFloat width = CGRectGetWidth(self.bounds);
    if (width <= 0) return;
    if (self.cachedScale != width) {
        self.cachedScale = width;
        // Keep existing amplitudes if any by resampling to new count
        [self resampleAmplitudesToWidth:(NSUInteger)width];
    }
}

#pragma mark - Public APIs

- (void)setVisibleWindowStart:(CGFloat)start length:(CGFloat)length {
    _visibleWindowLength = MAX(0.0001, MIN(1.0, length));
    _visibleWindowStart = MAX(0.0, MIN(start, 1.0 - _visibleWindowLength));
    [self setNeedsDisplay];
}

- (void)clear {
    @synchronized(self) {
        self.amplitudeCount = 0;
        self.amplitudesData = nil;
        self.peakCount = 0;
        self.peakData = nil;
    }
    [self setNeedsDisplay];
}

- (void)updateWithFloatSamples:(const float *)samples count:(NSUInteger)count {
    if (!samples || count == 0) return;

    // compute RMS or peak of the incoming buffer to a single value
    float sumSq = 0.0f;
    float peak = 0.0f;
    for (NSUInteger i = 0; i < count; i++) {
        float v = samples[i];
        sumSq += v * v;
        float av = fabsf(v);
        if (av > peak) peak = av;
    }
    float rms = sqrtf(sumSq / (float)count);
    // prefer RMS but take max with peak so short transients still show
    float value = MAX(rms, peak);
    value = fminf(1.0f, fmaxf(0.0f, value));

    // push into realtime circular buffer
    @synchronized (self) {
        float *buf = (float *)self.realtimeData.mutableBytes;
        buf[self.realtimeWriteIndex] = value;
        self.realtimeWriteIndex = (self.realtimeWriteIndex + 1) % self.realtimeCount;
    }

    // reflect realtime buffer to amplitudes used for drawing (shift left)
    [self mergeRealtimeBufferIntoAmplitudes];

    // redraw on main thread
    dispatch_async(dispatch_get_main_queue(), ^{
        [self setNeedsDisplay];
    });
}

- (void)renderSamples:(const float *)samples count:(NSUInteger)count {
    if (!samples || count == 0) {
        [self clear];
        return;
    }

    NSUInteger targetWidth = MAX(1, (NSUInteger)CGRectGetWidth(self.bounds));
    // downsample into targetWidth buckets using RMS per bucket
    NSMutableData *data = [NSMutableData dataWithLength:sizeof(float) * targetWidth];
    float *out = (float *)data.mutableBytes;

    NSUInteger bucketSize = count / targetWidth;
    if (bucketSize == 0) bucketSize = 1;
    for (NSUInteger i = 0; i < targetWidth; i++) {
        NSUInteger start = i * bucketSize;
        NSUInteger end = MIN(count, start + bucketSize);
        double sumSq = 0.0;
        float peak = 0.0f;
        for (NSUInteger j = start; j < end; j++) {
            float v = samples[j];
            sumSq += v * v;
            float av = fabsf(v);
            if (av > peak) peak = av;
        }
        float rms = sqrtf(sumSq / (double)(end - start));
        float val = MAX(rms, peak);
        out[i] = fminf(1.0f, fmaxf(0.0f, val));
    }

    // Retain fine peaks (~1 bucket per 48 frames, capped) for zoomed drawing.
    NSUInteger bucket = MAX(1, (count + 4000000 - 1) / 4000000);
    bucket = MAX(bucket, MIN((NSUInteger)48, count));
    NSUInteger peaks = (count + bucket - 1) / bucket;
    NSMutableData *peakData = [NSMutableData dataWithLength:sizeof(float) * peaks];
    float *peakOut = (float *)peakData.mutableBytes;
    for (NSUInteger i = 0; i < peaks; i++) {
        NSUInteger start = i * bucket;
        NSUInteger end = MIN(count, start + bucket);
        float peak = 0.0f;
        for (NSUInteger j = start; j < end; j++) {
            float av = fabsf(samples[j]);
            if (av > peak) peak = av;
        }
        peakOut[i] = fminf(1.0f, peak);
    }

    @synchronized(self) {
        self.amplitudesData = data;
        self.amplitudeCount = targetWidth;
        self.peakData = peakData;
        self.peakCount = peaks;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self setNeedsDisplay];
    });
}

- (void)loadAudioFileAtURL:(NSURL *)fileURL completion:(void(^__nullable)(BOOL success, NSError * __nullable error))completion {
    if (!fileURL) {
        if (completion) completion(NO, [NSError errorWithDomain:@"WaveformView" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"No file URL"}]);
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:nil];
        NSArray *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        if (tracks.count == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, [NSError errorWithDomain:@"WaveformView" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"No audio tracks found"}]);
            });
            return;
        }

        NSError *err = nil;
        AVAssetTrack *track = [tracks firstObject];

        // Reader settings: convert to 32-bit float, interleaved
        NSDictionary *outputSettings = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVLinearPCMIsFloatKey: @YES,
            AVLinearPCMBitDepthKey: @32,
            AVLinearPCMIsNonInterleaved: @NO,
            AVLinearPCMIsBigEndianKey: @NO
        };

        AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
        if (!reader || err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, err);
            });
            return;
        }

        AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:outputSettings];
        output.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:output]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, [NSError errorWithDomain:@"WaveformView" code:-3 userInfo:@{NSLocalizedDescriptionKey: @"Can't add reader output"}]);
            });
            return;
        }
        [reader addOutput:output];
        [reader startReading];

        NSMutableData *allSamples = [NSMutableData data];

        while (reader.status == AVAssetReaderStatusReading) {
            CMSampleBufferRef buf = [output copyNextSampleBuffer];
            if (!buf) break;

            CMBlockBufferRef blockBuffer = CMSampleBufferGetDataBuffer(buf);
            size_t length = 0;
            char *dataPtr = NULL;
            if (CMBlockBufferGetDataPointer(blockBuffer, 0, NULL, &length, &dataPtr) == kCMBlockBufferNoErr && length > 0) {
                // The incoming format is float32 interleaved. Append raw bytes.
                [allSamples appendBytes:dataPtr length:length];
            }
            CFRelease(buf);
        }

        if (reader.status == AVAssetReaderStatusCompleted && allSamples.length > 0) {
            // Interpret bytes as float32 interleaved samples (stereo or mono).
            NSUInteger bytesPerSample = sizeof(float);
            NSUInteger totalFloats = allSamples.length / bytesPerSample;
            float *floats = (float *)allSamples.mutableBytes;

            // If stereo, average channels -> mono
            // We need to know number of channels: derive from track.formatDescriptions
            UInt32 channelCount = 1;
            for (id formatDesc in track.formatDescriptions) {
                CMAudioFormatDescriptionRef audioDesc = (__bridge CMAudioFormatDescriptionRef)formatDesc;
                const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioDesc);
                if (asbd) { channelCount = asbd->mChannelsPerFrame; break; }
            }
            NSUInteger frameCount = totalFloats / (channelCount ?: 1);

            // Create a float array of mono samples (averaging channels)
            float *mono = (float *)malloc(sizeof(float) * frameCount);
            if (!mono) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(NO, [NSError errorWithDomain:@"WaveformView" code:-5 userInfo:@{NSLocalizedDescriptionKey: @"Memory allocation failed"}]);
                });
                return;
            }

            if (channelCount <= 1) {
                memcpy(mono, floats, sizeof(float) * frameCount);
            } else {
                for (NSUInteger i = 0; i < frameCount; i++) {
                    double acc = 0.0;
                    for (NSUInteger ch = 0; ch < channelCount; ch++) {
                        acc += floats[i * channelCount + ch];
                    }
                    mono[i] = (float)(acc / (double)channelCount);
                }
            }

            // Downsample & render
            [self renderSamples:mono count:frameCount];

            free(mono);

            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(YES, nil);
            });
            return;
        }

        // error / no data
        NSError *reason = [NSError errorWithDomain:@"WaveformView" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"Failed to read audio or no sample data"}];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(NO, reason);
        });
    });
}

- (void)setProgress:(CGFloat)progress animated:(BOOL)animated {
    progress = fmaxf(0.0f, fminf(1.0f, progress));
    if (animated) {
        // animate via CADisplayLink (smooth)
        self.targetProgress = progress;
        if (!self.displayLink) {
            self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleDisplayLink:)];
            [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        }
    } else {
        // Non-animated sets must land on the drawn value immediately:
        // drawRect reads _progressValue, so storing only the target
        // left the playhead frozen at 0 (invisible) for every caller
        // that updates progress from its own timer.
        self.targetProgress = progress;
        _progressValue = progress;
        [self.displayLink invalidate];
        self.displayLink = nil;
        [self setNeedsDisplay];
    }
}

- (void)handleDisplayLink:(CADisplayLink *)dl {
    // simple easing to target
    CGFloat current = _progressValue;
    CGFloat diff = self.targetProgress - current;
    if (fabs(diff) < 0.001) {
        _progressValue = self.targetProgress;
        [self.displayLink invalidate];
        self.displayLink = nil;
    } else {
        _progressValue = current + diff * 0.2;
    }
    [self setNeedsDisplay];
}

// internal backing for progress property
@synthesize progress = _progressValue;
- (CGFloat)progress { return _progressValue; }
- (void)setProgress:(CGFloat)progress { [self setProgress:progress animated:NO]; }

#pragma mark - Internal helper: downsample/resample

- (void)resampleAmplitudesToWidth:(NSUInteger)width {
    if (width == 0) return;
    @synchronized(self) {
        if (self.amplitudeCount == 0 || !self.amplitudesData) {
            // initialize blank
            self.amplitudeCount = width;
            self.amplitudesData = [NSMutableData dataWithLength:sizeof(float) * width];
            float *out = (float *)self.amplitudesData.mutableBytes;
            for (NSUInteger i = 0; i < width; i++) out[i] = 0.0f;
            return;
        }
        // resample existing amplitudes to new width by simple averaging
        float *old = (float *)self.amplitudesData.mutableBytes;
        NSUInteger oldCount = self.amplitudeCount;
        NSMutableData *newData = [NSMutableData dataWithLength:sizeof(float) * width];
        float *newOut = (float *)newData.mutableBytes;
        for (NSUInteger i = 0; i < width; i++) {
            NSUInteger start = (NSUInteger)((double)i * oldCount / (double)width);
            NSUInteger end = MIN(oldCount, (NSUInteger)((double)(i+1) * oldCount / (double)width));
            if (end <= start) { newOut[i] = old[MIN(start, oldCount-1)]; continue; }
            double sum = 0;
            for (NSUInteger j = start; j < end; j++) sum += old[j];
            newOut[i] = (float)(sum / (double)(end - start));
        }
        self.amplitudesData = newData;
        self.amplitudeCount = width;
    }
}

- (void)mergeRealtimeBufferIntoAmplitudes {
    // copy realtime buffer into rightmost part of amplitudes (simulate scrolling waveform)
    @synchronized(self) {
        if (self.amplitudeCount == 0 || !self.amplitudesData) {
            // initialize amplitude array if missing
            NSUInteger width = MAX(1, (NSUInteger)self.cachedScale);
            self.amplitudeCount = width;
            self.amplitudesData = [NSMutableData dataWithLength:sizeof(float) * width];
            float *out = (float *)self.amplitudesData.mutableBytes;
            for (NSUInteger i = 0; i < width; i++) out[i] = 0.0f;
        }
        float *amp = (float *)self.amplitudesData.mutableBytes;
        float *realtime = (float *)self.realtimeData.mutableBytes;

        // shift left by realtimeCount and append realtime block, but to be efficient we rotate with memmove
        NSUInteger w = self.amplitudeCount;
        NSUInteger block = MIN(self.realtimeCount, w);
        if (block == 0) return;
        memmove(amp, amp + block, sizeof(float) * (w - block));
        // append realtime in chronological order (consider circular index)
        NSUInteger startIndex = (self.realtimeWriteIndex) % self.realtimeCount;
        for (NSUInteger i = 0; i < block; i++) {
            float v = realtime[(startIndex + i) % self.realtimeCount];
            // slightly dampen quick spikes for smoother look
            amp[w - block + i] = v;
        }
    }
}

#pragma mark - Drawing

/// Played-region tint + playhead, mapped through the visible window.
/// The tint spans progressStart..progress so a selection preview
/// doesn't tint audio before its start marker. Drawn even when no
/// peaks have loaded yet, so playback always shows a moving playhead.
- (void)drawPlayheadInContext:(CGContextRef)ctx size:(CGSize)size {
    CGFloat width = size.width;
    CGFloat windowEnd = self.visibleWindowStart + self.visibleWindowLength;
    if (self.progress <= self.visibleWindowStart || self.visibleWindowLength <= 0) return;
    // Clamp so a playhead past the zoom window still tints to the
    // right edge instead of the tint vanishing.
    CGFloat px = MIN(width, width * (self.progress - self.visibleWindowStart) / self.visibleWindowLength);
    CGFloat startFraction = MAX(self.progressStart, self.visibleWindowStart);
    CGFloat sx = width * (startFraction - self.visibleWindowStart) / self.visibleWindowLength;
    if (px > sx) {
        CGContextSetFillColorWithColor(ctx, [self.progressColor colorWithAlphaComponent:0.18].CGColor);
        CGContextFillRect(ctx, CGRectMake(sx, 0, px - sx, size.height));
    }
    // White halo under a bold progress-colored line with caps top and
    // bottom, so it stays unmistakable over the bars and the range
    // selector's dimming. Only inside the window, and never at
    // progress 0: a waveform that has not played yet must not show a
    // stray mark.
    if (self.progress > windowEnd) return;
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.9].CGColor);
    CGContextSetLineWidth(ctx, 5.0);
    CGContextMoveToPoint(ctx, px, 0);
    CGContextAddLineToPoint(ctx, px, size.height);
    CGContextStrokePath(ctx);
    CGContextSetStrokeColorWithColor(ctx, self.progressColor.CGColor);
    CGContextSetLineWidth(ctx, 2.5);
    CGContextMoveToPoint(ctx, px, 0);
    CGContextAddLineToPoint(ctx, px, size.height);
    CGContextStrokePath(ctx);
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.9].CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(px - 5.0, 0, 10.0, 10.0));
    CGContextFillEllipseInRect(ctx, CGRectMake(px - 5.0, size.height - 10.0, 10.0, 10.0));
    CGContextSetFillColorWithColor(ctx, self.progressColor.CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(px - 3.5, 1.5, 7.0, 7.0));
    CGContextFillEllipseInRect(ctx, CGRectMake(px - 3.5, size.height - 8.5, 7.0, 7.0));
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGSize size = rect.size;
    CGFloat midY = size.height / 2.0;
    CGFloat width = size.width;

    // background
    CGContextClearRect(ctx, rect);

    // get amplitudes
    NSUInteger count = 0;
    float *amps = NULL;
    NSData *ampData = nil; // retained past the lock: a background render
                           // replacing peakData must not free it mid-draw
    @synchronized(self) {
        if (self.peakCount > 0 && self.peakData) {
            count = self.peakCount;
            ampData = self.peakData;
        } else {
            count = self.amplitudeCount;
            if (count > 0) ampData = self.amplitudesData;
        }
        amps = (float *)ampData.bytes;
    }

    if (count == 0 || !amps) {
        // draw baseline
        CGContextSetStrokeColorWithColor(ctx, [self.waveColor colorWithAlphaComponent:0.2].CGColor);
        CGContextSetLineWidth(ctx, 1.0);
        CGContextMoveToPoint(ctx, 0, midY);
        CGContextAddLineToPoint(ctx, width, midY);
        CGContextStrokePath(ctx);
        [self drawPlayheadInContext:ctx size:size];
        return;
    }

    // Prepare drawing path (smooth curve)
    UIBezierPath *path = [UIBezierPath bezierPath];
    path.lineWidth = self.lineWidth;
    UIBezierPath *pathLower = [UIBezierPath bezierPath];
    pathLower.lineWidth = self.lineWidth;

    // One column per point across the visible window; each column takes
    // the max peak in its slice of the clip, so zooming reveals finer
    // peaks instead of stretching the full-clip bars.
    NSUInteger columns = MAX(1, (NSUInteger)ceil(width));
    CGFloat xStep = width / (CGFloat)columns;
    float *columnValues = (float *)malloc(sizeof(float) * columns);
    if (!columnValues) return;
    for (NSUInteger c = 0; c < columns; c++) {
        CGFloat f0 = self.visibleWindowStart + self.visibleWindowLength * (CGFloat)c / (CGFloat)columns;
        CGFloat f1 = self.visibleWindowStart + self.visibleWindowLength * (CGFloat)(c + 1) / (CGFloat)columns;
        NSUInteger i0 = MIN(count - 1, (NSUInteger)(f0 * (CGFloat)count));
        NSUInteger i1 = MAX(i0 + 1, MIN(count, (NSUInteger)ceil(f1 * (CGFloat)count)));
        float v = 0.0f;
        for (NSUInteger i = i0; i < i1; i++) if (amps[i] > v) v = amps[i];
        columnValues[c] = v;
    }

    // Build top path (left->right), using amplitude scaled to view height
    BOOL first = YES;
    for (NSUInteger i = 0; i < columns; i++) {
        float v = columnValues[i];
        CGFloat x = i * xStep;
        // Apply an ease curve for amplitude visual (exaggerate quieter signal gently)
        CGFloat scaled = powf(v, 0.7f); // gamma adjust for visual clarity
        CGFloat y = midY - (scaled * (midY - 2.0)); // leave small margin

        if (first) {
            [path moveToPoint:CGPointMake(x, y)];
            first = NO;
        } else {
            [path addLineToPoint:CGPointMake(x, y)];
        }
    }

    // Lower path (mirror) — draw from right->left to form closed shape if symmetric
    if (self.symmetric) {
        for (NSInteger i = (NSInteger)columns - 1; i >= 0; i--) {
            float v = columnValues[i];
            CGFloat x = i * xStep;
            CGFloat scaled = powf(v, 0.7f);
            CGFloat y = midY + (scaled * (midY - 2.0));
            if (i == (NSInteger)columns - 1) {
                [path addLineToPoint:CGPointMake(x, y)];
            } else {
                [path addLineToPoint:CGPointMake(x, y)];
            }
        }
        [path closePath];
        // fill shape
        CGContextSaveGState(ctx);
        CGContextSetFillColorWithColor(ctx, self.secondaryWaveColor.CGColor);
        [path fill];
        CGContextRestoreGState(ctx);

        // stroke centerline using primary color with slight alpha
        CGContextSaveGState(ctx);
        CGContextSetStrokeColorWithColor(ctx, self.waveColor.CGColor);
        CGContextSetLineWidth(ctx, self.lineWidth);
        [path stroke];
        CGContextRestoreGState(ctx);
    } else {
        // single line waveform
        CGContextSaveGState(ctx);
        CGContextSetStrokeColorWithColor(ctx, self.waveColor.CGColor);
        CGContextSetLineWidth(ctx, self.lineWidth);
        [path stroke];
        CGContextRestoreGState(ctx);
    }

    free(columnValues);

    [self drawPlayheadInContext:ctx size:size];
}

@end