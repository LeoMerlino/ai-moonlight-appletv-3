#import "MLVideoRenderer.h"
#import "MLLog.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/message.h>
#import <stdlib.h>
#import <string.h>

#define FRAME_START_PREFIX_SIZE 4
#define NALU_START_PREFIX_SIZE 3
#define NAL_LENGTH_PREFIX_SIZE 4

static MLVideoRenderer *gVideoRenderer = nil;

static int ml_video_setup(int videoFormat, int width, int height, int redrawRate, void* context, int drFlags);
static void ml_video_start(void);
static void ml_video_stop(void);
static void ml_video_cleanup(void);
static int ml_video_submit(PDECODE_UNIT decodeUnit);

@interface MLVideoRenderer ()
- (void)configureFormat:(int)format redrawRate:(int)rate;
- (void)createLayerOnMain;
- (void)reinitializeOnMain;
- (void)removeLayer;
- (int)submitDecodeUnit:(PDECODE_UNIT)du withPTS:(uint64_t)ptsUs;
@end

@implementation MLVideoRenderer {
    CALayer *_parentLayer;          // not retained by sublayer relationship? retain explicitly
    CGRect _bounds;
    AVSampleBufferDisplayLayer *_displayLayer;
    int _videoFormat;
    int _fps;

    NSData *_spsData;
    NSData *_ppsData;
    NSData *_vpsData;
    BOOL _waitingForSps;
    BOOL _waitingForPps;
    BOOL _waitingForVps;
    CMVideoFormatDescriptionRef _formatDesc;
    volatile BOOL _layerFailed;
    volatile unsigned long _submitted;
    volatile unsigned long _enqueued;
    volatile unsigned long _notReady;
    NSTimer *_statsTimer;
}

- (id)initWithParentLayer:(CALayer *)parentLayer bounds:(CGRect)bounds {
    self = [super init];
    if (!self) return nil;
    _parentLayer = [parentLayer retain];
    _bounds = bounds;
    _fps = 60;
    _waitingForSps = YES;
    _waitingForPps = YES;
    _waitingForVps = YES;
    return self;
}

- (void)dealloc {
    [self removeLayer];
    [_parentLayer release];
    [_spsData release];
    [_ppsData release];
    [_vpsData release];
    if (_formatDesc) CFRelease(_formatDesc);
    [super dealloc];
}

- (void)setParentLayer:(CALayer *)parentLayer bounds:(CGRect)bounds {
    if (_parentLayer != parentLayer) {
        [_parentLayer release];
        _parentLayer = [parentLayer retain];
    }
    _bounds = bounds;
}

- (void)setRefreshRate:(int)fps {
    if (fps > 0) _fps = fps;
}

- (void)removeLayer {
    [_statsTimer invalidate];
    [_statsTimer release];
    _statsTimer = nil;
    if (_displayLayer) {
        [_displayLayer removeFromSuperlayer];
        [_displayLayer release];
        _displayLayer = nil;
    }
    _layerFailed = NO;
}

- (void)logStats:(NSTimer *)timer {
    (void)timer;
    AVSampleBufferDisplayLayer *layer = _displayLayer;
    if (!layer) {
        ml_log(@"video: ERROR - displayLayer is nil");
        return;
    }
    AVQueuedSampleBufferRenderingStatus status = layer.status;
    unsigned long total = 0, dropped = 0, corrupted = 0;
    double delay = 0.0;
    id metrics = nil;
    if ([layer respondsToSelector:NSSelectorFromString(@"videoPerformanceMetrics")]) {
        metrics = [layer performSelector:NSSelectorFromString(@"videoPerformanceMetrics")];
    }
    if (metrics) {
        total = ((unsigned long (*)(id, SEL))objc_msgSend)(metrics, NSSelectorFromString(@"totalNumberOfVideoFrames"));
        dropped = ((unsigned long (*)(id, SEL))objc_msgSend)(metrics, NSSelectorFromString(@"numberOfDroppedVideoFrames"));
        corrupted = ((unsigned long (*)(id, SEL))objc_msgSend)(metrics, NSSelectorFromString(@"numberOfCorruptedVideoFrames"));
        delay = ((double (*)(id, SEL))objc_msgSend)(metrics, NSSelectorFromString(@"totalFrameDelay"));
    }
    ml_log(@"video: stats submitted=%lu enqueued=%lu notReady=%lu status=%ld err=%@ perf total=%lu dropped=%lu corrupted=%lu delay=%.2f",
           _submitted, _enqueued, _notReady, (long)status, layer.error, total, dropped, corrupted, delay);
}

// Must be called on the main thread.
- (void)createLayerOnMain {
    CALayer *old = _displayLayer;
    _displayLayer = [[AVSampleBufferDisplayLayer alloc] init];
    _displayLayer.frame = _bounds;
    _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    _displayLayer.backgroundColor = [UIColor blackColor].CGColor;
        _displayLayer.hidden = NO; // Force visible for video
    if (_parentLayer) {
        if (old) {
            // Replace in place if it was already attached.
            [_parentLayer insertSublayer:_displayLayer atIndex:0];
        } else {
            [_parentLayer insertSublayer:_displayLayer atIndex:0];
        }
    }
    if (old) {
        [old removeFromSuperlayer];
        [old release];
    }
    _layerFailed = NO;
    _submitted = 0;
    _enqueued = 0;
    _notReady = 0;
    [_statsTimer invalidate];
    [_statsTimer release];
    _statsTimer = [[NSTimer scheduledTimerWithTimeInterval:2.0 target:self
                                                 selector:@selector(logStats:)
                                                 userInfo:nil repeats:YES] retain];

    _waitingForVps = YES;
    _waitingForSps = YES;
    _waitingForPps = YES;
    [_vpsData release]; _vpsData = nil;
    [_spsData release]; _spsData = nil;
    [_ppsData release]; _ppsData = nil;
    if (_formatDesc) {
        CFRelease(_formatDesc);
        _formatDesc = NULL;
    }
}

- (void)reinitializeOnMain {
    ml_log(@"video: reinitializing display layer");
    [self createLayerOnMain];
}

- (BOOL)readyForPictureData {
    if (_videoFormat & VIDEO_FORMAT_MASK_H264) {
        return !_waitingForSps && !_waitingForPps;
    }
    return !_waitingForVps && !_waitingForSps && !_waitingForPps;
}

- (BOOL)isIdrNal:(unsigned char)nalByte {
    if (_videoFormat & VIDEO_FORMAT_MASK_H264) {
        return (nalByte & 0x1F) == 0x05;
    }
    // HEVC IRAP NAL types
    unsigned char t = nalByte & 0x7E;
    return t == 0x20 || t == 0x22 || t == 0x24 || t == 0x26 || t == 0x28 || t == 0x2A;
}

// Handle a parameter set entry. Returns YES if format description is ready.
- (void)handleParameterSet:(unsigned char *)data length:(int)length type:(int)bufferType {
    if (length <= FRAME_START_PREFIX_SIZE) return;
    ml_log(@"video: param set type=%d len=%d", bufferType, length - FRAME_START_PREFIX_SIZE);
    NSData *nal = [[NSData alloc] initWithBytes:data + FRAME_START_PREFIX_SIZE
                                         length:(NSUInteger)(length - FRAME_START_PREFIX_SIZE)];
    if (bufferType == BUFFER_TYPE_VPS) {
        ml_log(@"video: got VPS (%d bytes)", length - FRAME_START_PREFIX_SIZE);
        [_vpsData release];
        _vpsData = nal;
        _waitingForVps = NO;
        _waitingForSps = YES;
        [_spsData release]; _spsData = nil;
    } else if (bufferType == BUFFER_TYPE_SPS) {
        ml_log(@"video: got SPS (%d bytes)", length - FRAME_START_PREFIX_SIZE);
        [_spsData release];
        _spsData = nal;
        _waitingForSps = NO;
        _waitingForPps = YES;
        [_ppsData release]; _ppsData = nil;
    } else if (bufferType == BUFFER_TYPE_PPS) {
        ml_log(@"video: got PPS (%d bytes)", length - FRAME_START_PREFIX_SIZE);
        [_ppsData release];
        _ppsData = nal;
        _waitingForPps = NO;
    } else {
        [nal release]; // LOST/RECORD_START etc
        return;
    }

    if (![self readyForPictureData]) return;

    if (_formatDesc) {
        CFRelease(_formatDesc);
        _formatDesc = NULL;
    }
    OSStatus st;
    if (_videoFormat & VIDEO_FORMAT_MASK_H264) {
        const uint8_t *ps[2] = { (const uint8_t *)_spsData.bytes, (const uint8_t *)_ppsData.bytes };
        size_t sizes[2] = { _spsData.length, _ppsData.length };
        st = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, 2, ps, sizes,
                                                                 NAL_LENGTH_PREFIX_SIZE, &_formatDesc);
    } else {
#if defined(__IPHONE_11_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_11_0
        const uint8_t *ps[3] = { (const uint8_t *)_vpsData.bytes, (const uint8_t *)_spsData.bytes,
                                 (const uint8_t *)_ppsData.bytes };
        size_t sizes[3] = { _vpsData.length, _spsData.length, _ppsData.length };
        st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, 3, ps, sizes,
                                                                 NAL_LENGTH_PREFIX_SIZE, NULL, &_formatDesc);
#else
        st = -1;
#endif
    }
    if (st != noErr || !_formatDesc) {
        ml_log(@"video: format description failed: %d", (int)st);
        if (_formatDesc) { CFRelease(_formatDesc); _formatDesc = NULL; }
    } else {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(_formatDesc);
        ml_log(@"video: decoder configured %dx%d %s", dims.width, dims.height,
               (_videoFormat & VIDEO_FORMAT_MASK_H264) ? "H.264" : "HEVC");
    }
}

// Build an AVCC length-prefixed block of all NAL units in concatenated
// Annex-B picture data and enqueue it on the main thread.
- (int)submitPictureData:(unsigned char *)data length:(int)length ptsUs:(uint64_t)ptsUs {
    if (_formatDesc == NULL) {
        ml_log(@"video: picture before parameter sets");
        return DR_NEED_IDR;
    }
    if (_videoFormat & VIDEO_FORMAT_MASK_H264 && length <= FRAME_START_PREFIX_SIZE) {
        return DR_NEED_IDR;
    }

    if (_layerFailed || (_displayLayer && _displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed)) {
        ml_log(@"video: layer failed: %@", _displayLayer ? _displayLayer.error : @"nil");
        dispatch_sync(dispatch_get_main_queue(), ^{
            [self reinitializeOnMain];
        });
        return DR_NEED_IDR;
    }

    BOOL idr = NO;
    if (length > FRAME_START_PREFIX_SIZE) {
        idr = [self isIdrNal:data[FRAME_START_PREFIX_SIZE]];
    }

    // Convert Annex-B to AVCC in a contiguous buffer.
    NSMutableData *avcc = [[NSMutableData alloc] initWithCapacity:(NSUInteger)(length + 64)];
    int lastOffset = -1;
    int nalCount = 0;
    for (int i = 0; i < length - NALU_START_PREFIX_SIZE; i++) {
        if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) {
            if (lastOffset != -1) {
                int nalLen = i - lastOffset;
                int dataLen = nalLen - NALU_START_PREFIX_SIZE;
                if (dataLen > 0) {
                    uint8_t hdr[4] = { (uint8_t)(dataLen >> 24), (uint8_t)(dataLen >> 16),
                                       (uint8_t)(dataLen >> 8), (uint8_t)dataLen };
                    [avcc appendBytes:hdr length:4];
                    [avcc appendBytes:&data[lastOffset + NALU_START_PREFIX_SIZE] length:(NSUInteger)dataLen];
                    nalCount++;
                }
            }
            lastOffset = i;
        }
    }
    if (lastOffset != -1) {
        int nalLen = length - lastOffset;
        int dataLen = nalLen - NALU_START_PREFIX_SIZE;
        if (dataLen > 0) {
            uint8_t hdr[4] = { (uint8_t)(dataLen >> 24), (uint8_t)(dataLen >> 16),
                               (uint8_t)(dataLen >> 8), (uint8_t)dataLen };
            [avcc appendBytes:hdr length:4];
            [avcc appendBytes:&data[lastOffset + NALU_START_PREFIX_SIZE] length:(NSUInteger)dataLen];
            nalCount++;
        }
    }
    if (avcc.length == 0 || nalCount == 0) {
        ml_log(@"video: no NAL units in picture data len=%d", length);
        [avcc release];
        return DR_NEED_IDR;
    }

    size_t len = avcc.length;
    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, len,
                                                     kCFAllocatorDefault, NULL, 0, len, 0, &block);
    if (st != noErr || !block) {
        [avcc release];
        return DR_NEED_IDR;
    }
    st = CMBlockBufferReplaceDataBytes(avcc.bytes, block, 0, len);
    [avcc release];
    if (st != noErr) {
        CFRelease(block);
        return DR_NEED_IDR;
    }

    CMSampleTimingInfo timing;
    timing.duration = CMTimeMake(1, _fps > 0 ? _fps : 60);
    timing.presentationTimeStamp = CMTimeMake((int64_t)ptsUs, 1000000);
    timing.decodeTimeStamp = kCMTimeInvalid;
    CMSampleBufferRef sb = NULL;
    st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, _formatDesc, 1, 1, &timing, 0, NULL, &sb);
    CFRelease(block);
    if (st != noErr || !sb) {
        if (sb) CFRelease(sb);
        ml_log(@"video: CMSampleBufferCreateReady failed: %d", (int)st);
        return DR_NEED_IDR;
    }
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sb, YES);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_IsDependedOnByOthers, kCFBooleanTrue);
        if (!idr) {
            CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
            CFDictionarySetValue(dict, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanTrue);
        } else {
            CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, kCFBooleanFalse);
            CFDictionarySetValue(dict, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanFalse);
        }
    }

    _submitted++;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVSampleBufferDisplayLayer *layer = self->_displayLayer;
        if (layer && layer.status != AVQueuedSampleBufferRenderingStatusFailed) {
            if (!layer.isReadyForMoreMediaData) self->_notReady++;
            [layer enqueueSampleBuffer:sb];
            self->_enqueued++;
            if (idr) layer.hidden = NO;
        }
        CFRelease(sb);
    });
    return DR_OK;
}

- (int)submitDecodeUnit:(PDECODE_UNIT)du withPTS:(uint64_t)ptsUs {
    PLENTRY entry = du->bufferList;
    // First handle any codec configuration NALUs.
    while (entry != NULL) {
        if (entry->bufferType != BUFFER_TYPE_PICDATA) {
            [self handleParameterSet:(unsigned char *)entry->data
                              length:entry->length
                                type:entry->bufferType];
        }
        entry = entry->next;
    }

    // Concatenate picture data entries.
    int total = 0;
    for (entry = du->bufferList; entry != NULL; entry = entry->next) {
        if (entry->bufferType == BUFFER_TYPE_PICDATA && entry->length > 0) {
            if (entry->length > INT_MAX - total) return DR_NEED_IDR;
            total += entry->length;
        }
    }
    if (total <= 0) return DR_OK;
    unsigned char *data = (unsigned char *)malloc((size_t)total);
    if (!data) return DR_NEED_IDR;
    int offset = 0;
    for (entry = du->bufferList; entry != NULL; entry = entry->next) {
        if (entry->bufferType == BUFFER_TYPE_PICDATA && entry->length > 0) {
            memcpy(data + offset, entry->data, (size_t)entry->length);
            offset += entry->length;
        }
    }
    int ret = [self submitPictureData:data length:offset ptsUs:ptsUs];
    free(data);
    return ret;
}

- (void)configureFormat:(int)format redrawRate:(int)rate {
    _videoFormat = format;
    _fps = rate > 0 ? rate : 60;
}

+ (void)setActive:(MLVideoRenderer *)renderer {
    gVideoRenderer = renderer;
}

+ (MLVideoRenderer *)active {
    return gVideoRenderer;
}

+ (void)getCallbacks:(PDECODER_RENDERER_CALLBACKS)callbacks {
    LiInitializeVideoCallbacks(callbacks);
    callbacks->setup = ml_video_setup;
    callbacks->start = ml_video_start;
    callbacks->stop = ml_video_stop;
    callbacks->cleanup = ml_video_cleanup;
    callbacks->submitDecodeUnit = ml_video_submit;
    callbacks->capabilities = CAPABILITY_REFERENCE_FRAME_INVALIDATION_AVC | CAPABILITY_DIRECT_SUBMIT;
}

@end

// ---- C callbacks -----------------------------------------------------------

static int ml_video_setup(int videoFormat, int width, int height, int redrawRate, void* context, int drFlags) {
    MLVideoRenderer *r = (MLVideoRenderer *)context;
    if (!r) return -1;
    gVideoRenderer = r;
    [r configureFormat:videoFormat redrawRate:redrawRate];
    ml_log(@"video: setup format=0x%x %dx%d @%d", videoFormat, width, height, redrawRate);
    dispatch_sync(dispatch_get_main_queue(), ^{
        [r createLayerOnMain];
    });
    return 0;
}

static void ml_video_start(void) {
    ml_log(@"video: start");
}

static void ml_video_stop(void) {
    ml_log(@"video: stop");
}

static void ml_video_cleanup(void) {
    MLVideoRenderer *r = gVideoRenderer;
    if (!r) return;
    ml_log(@"video: cleanup");
    dispatch_sync(dispatch_get_main_queue(), ^{
        [r removeLayer];
    });
    gVideoRenderer = nil;
}

static int ml_video_submit(PDECODE_UNIT decodeUnit) {
    MLVideoRenderer *r = gVideoRenderer;
    if (!r) return DR_NEED_IDR;
    return [r submitDecodeUnit:decodeUnit withPTS:decodeUnit->presentationTimeUs];
}
