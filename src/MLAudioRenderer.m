#import "MLAudioRenderer.h"
#import "MLLog.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <opus/opus_multistream.h>
#include <stdlib.h>
#include <string.h>

#define CIRCULAR_BUFFER_SIZE 128
#define AUDIO_QUEUE_BUFFERS 4
#define AUDIO_FRAMES_PER_BUFFER 4
#define AUDIO_PREBUFFER_FRAMES 12

static OpusMSDecoder *gOpusDecoder = NULL;
static AudioQueueRef gAudioQueue = NULL;
static AudioQueueBufferRef gAudioBuffers[AUDIO_QUEUE_BUFFERS];
static short *gCircularBuffer = NULL;
static int gWriteIndex = 0;
static int gReadIndex = 0;
static int gStride = 0;
static int gSamplesPerFrame = 0;
static int gFramesPerBuffer = 1;
static volatile int gAudioPriming = 0;
static volatile unsigned long gAudioDecoded = 0;
static volatile unsigned long gAudioDecodeErrors = 0;
static volatile unsigned long gAudioFullDrops = 0;
static volatile unsigned long gAudioUnderruns = 0;
static volatile unsigned long gAudioFillCalls = 0;

static void ml_ar_fill_buffer(void *aqData, AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
    (void)aqData;
    if (!inBuffer) return;
    gAudioFillCalls++;
    size_t totalBytes = (size_t)gStride * (size_t)gFramesPerBuffer * sizeof(short);
    inBuffer->mAudioDataByteSize = (UInt32)totalBytes;
    short *out = (short *)inBuffer->mAudioData;
    int copied = 0;
    if (gCircularBuffer) {
        __sync_synchronize();
        int writeIdx = gWriteIndex;
        int readIdx = gReadIndex;
        int available = writeIdx - readIdx;
        if (available < 0) available += CIRCULAR_BUFFER_SIZE;
        int want = gFramesPerBuffer;
        if (gAudioPriming) {
            if (available >= AUDIO_PREBUFFER_FRAMES) {
                gAudioPriming = 0;
                ml_log(@"audio: playback primed with %d frames buffered", available);
            } else {
                want = 0; // output silence while building jitter headroom
            }
        }
        if (want > 0) {
            if (available < want) {
                if (!gAudioPriming) gAudioUnderruns++;
                want = available;
            }
            for (int i = 0; i < want; i++) {
                memcpy(out + (size_t)i * (size_t)gStride,
                       &gCircularBuffer[((readIdx + i) % CIRCULAR_BUFFER_SIZE) * gStride],
                       (size_t)gStride * sizeof(short));
            }
            copied = want;
            if (copied > 0) {
                __sync_synchronize();
                gReadIndex = (readIdx + copied) % CIRCULAR_BUFFER_SIZE;
            }
        }
    }
    if (copied < gFramesPerBuffer) {
        memset(out + (size_t)copied * (size_t)gStride, 0,
               (size_t)(gFramesPerBuffer - copied) * (size_t)gStride * sizeof(short));
    }
    if (inAQ) AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
}

static int ml_ar_init(int audioConfiguration, const POPUS_MULTISTREAM_CONFIGURATION opusConfig,
                      void *context, int flags) {
    (void)audioConfiguration;
    (void)context;
    (void)flags;
    if (!opusConfig || opusConfig->samplesPerFrame <= 0 || opusConfig->channelCount <= 0 ||
        opusConfig->channelCount > AUDIO_CONFIGURATION_MAX_CHANNEL_COUNT) {
        ml_log(@"audio: invalid opus config");
        return -1;
    }

    ml_log(@"audio: init rate=%d channels=%d streams=%d coupled=%d spf=%d",
           opusConfig->sampleRate, opusConfig->channelCount, opusConfig->streams,
           opusConfig->coupledStreams, opusConfig->samplesPerFrame);

    gWriteIndex = 0;
    gReadIndex = 0;
    gAudioDecoded = 0;
    gAudioDecodeErrors = 0;
    gAudioFullDrops = 0;
    gAudioUnderruns = 0;
    gAudioFillCalls = 0;
    gAudioPriming = 1;
    gSamplesPerFrame = opusConfig->samplesPerFrame;
    gFramesPerBuffer = AUDIO_FRAMES_PER_BUFFER;
    if (gFramesPerBuffer < 1) gFramesPerBuffer = 1;
    gStride = opusConfig->channelCount * opusConfig->samplesPerFrame;
    gCircularBuffer = (short *)malloc((size_t)CIRCULAR_BUFFER_SIZE * (size_t)gStride * sizeof(short));
    if (!gCircularBuffer) {
        ml_log(@"audio: circular buffer allocation failed");
        return -1;
    }
    memset(gCircularBuffer, 0, (size_t)CIRCULAR_BUFFER_SIZE * (size_t)gStride * sizeof(short));

    int opusErr = 0;
    gOpusDecoder = opus_multistream_decoder_create(opusConfig->sampleRate,
                                                    opusConfig->channelCount,
                                                    opusConfig->streams,
                                                    opusConfig->coupledStreams,
                                                    opusConfig->mapping,
                                                    &opusErr);
    if (!gOpusDecoder || opusErr != OPUS_OK) {
        ml_log(@"audio: opus decoder create failed: %d", opusErr);
        free(gCircularBuffer);
        gCircularBuffer = NULL;
        return -1;
    }

    NSError *sessionError = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setPreferredSampleRate:(double)opusConfig->sampleRate error:&sessionError];
    [session setCategory:AVAudioSessionCategoryPlayback error:&sessionError];
    [session setPreferredIOBufferDuration:0.005 error:&sessionError];
    if (![session setActive:YES error:&sessionError]) {
        ml_log(@"audio: AVAudioSession activate failed: %@", sessionError);
    }

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = opusConfig->sampleRate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBitsPerChannel = 16;
    fmt.mChannelsPerFrame = (UInt32)opusConfig->channelCount;
    fmt.mBytesPerFrame = fmt.mChannelsPerFrame * (fmt.mBitsPerChannel / 8);
    fmt.mBytesPerPacket = fmt.mBytesPerFrame;
    fmt.mFramesPerPacket = 1;
    fmt.mReserved = 0;

    OSStatus st = AudioQueueNewOutput(&fmt, ml_ar_fill_buffer, NULL, NULL, NULL, 0, &gAudioQueue);
    if (st != noErr || !gAudioQueue) {
        ml_log(@"audio: AudioQueueNewOutput failed: %d", (int)st);
        opus_multistream_decoder_destroy(gOpusDecoder);
        gOpusDecoder = NULL;
        free(gCircularBuffer);
        gCircularBuffer = NULL;
        return -1;
    }

    if (opusConfig->channelCount > 2) {
        AudioChannelLayout layout;
        memset(&layout, 0, sizeof(layout));
        if (opusConfig->channelCount == 6) {
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A;
        } else if (opusConfig->channelCount == 8) {
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_7_1_A;
        }
        if (layout.mChannelLayoutTag) {
            AudioQueueSetProperty(gAudioQueue, kAudioQueueProperty_ChannelLayout, &layout, sizeof(layout));
        }
    }

    UInt32 bufferBytes = fmt.mBytesPerFrame * (UInt32)(opusConfig->samplesPerFrame * gFramesPerBuffer);
    for (int i = 0; i < AUDIO_QUEUE_BUFFERS; i++) {
        st = AudioQueueAllocateBuffer(gAudioQueue, bufferBytes, &gAudioBuffers[i]);
        if (st != noErr) {
            ml_log(@"audio: AudioQueueAllocateBuffer failed: %d", (int)st);
            goto fail;
        }
        ml_ar_fill_buffer(NULL, gAudioQueue, gAudioBuffers[i]);
    }

    st = AudioQueueStart(gAudioQueue, NULL);
    if (st != noErr) {
        ml_log(@"audio: AudioQueueStart failed: %d", (int)st);
        goto fail;
    }
    return 0;

fail:
    if (gOpusDecoder) {
        opus_multistream_decoder_destroy(gOpusDecoder);
        gOpusDecoder = NULL;
    }
    if (gAudioQueue) {
        AudioQueueDispose(gAudioQueue, true);
        gAudioQueue = NULL;
    }
    if (gCircularBuffer) {
        free(gCircularBuffer);
        gCircularBuffer = NULL;
    }
    [[AVAudioSession sharedInstance] setActive:NO error:NULL];
    return -1;
}

static void ml_ar_start(void) {
    ml_log(@"audio: start");
}

static void ml_ar_stop(void) {
    ml_log(@"audio: stop");
}

static void ml_ar_cleanup(void) {
    ml_log(@"audio: cleanup");
    if (gOpusDecoder) {
        opus_multistream_decoder_destroy(gOpusDecoder);
        gOpusDecoder = NULL;
    }
    if (gAudioQueue) {
        AudioQueueStop(gAudioQueue, true);
        AudioQueueDispose(gAudioQueue, true);
        gAudioQueue = NULL;
    }
    gAudioPriming = 0;
    if (gCircularBuffer) {
        free(gCircularBuffer);
        gCircularBuffer = NULL;
    }
    [[AVAudioSession sharedInstance] setActive:NO error:NULL];
}

static void ml_ar_decode(char *sampleData, int sampleLength) {
    if (!gOpusDecoder || !gCircularBuffer) return;
    if (((gWriteIndex + 1) % CIRCULAR_BUFFER_SIZE) == gReadIndex) {
        // Output queue is full; drop this frame.
        gAudioFullDrops++;
        return;
    }
    int decodeLen = opus_multistream_decode(gOpusDecoder,
                                            (const unsigned char *)sampleData,
                                            sampleLength,
                                            (short *)&gCircularBuffer[gWriteIndex * gStride],
                                            gSamplesPerFrame, 0);
    if (decodeLen > 0) {
        __sync_synchronize();
        gWriteIndex = (gWriteIndex + 1) % CIRCULAR_BUFFER_SIZE;
        gAudioDecoded++;
        if ((gAudioDecoded % 500) == 0) {
            AudioQueueRef q = gAudioQueue;
            UInt32 running = 0, runningSize = sizeof(running);
            if (q) AudioQueueGetProperty(q, kAudioQueueProperty_IsRunning, &running, &runningSize);
            ml_log(@"audio: stats decoded=%lu errors=%lu fullDrops=%lu underruns=%lu fills=%lu running=%u",
                   gAudioDecoded, gAudioDecodeErrors, gAudioFullDrops, gAudioUnderruns,
                   gAudioFillCalls, (unsigned)running);
        }
    } else {
        gAudioDecodeErrors++;
    }
}

void MLAudioRendererGetCallbacks(PAUDIO_RENDERER_CALLBACKS callbacks) {
    LiInitializeAudioCallbacks(callbacks);
    callbacks->init = ml_ar_init;
    callbacks->start = ml_ar_start;
    callbacks->stop = ml_ar_stop;
    callbacks->cleanup = ml_ar_cleanup;
    callbacks->decodeAndPlaySample = ml_ar_decode;
    callbacks->capabilities = CAPABILITY_DIRECT_SUBMIT;
}
