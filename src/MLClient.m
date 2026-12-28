#import "MLClient.h"
#import "MLHttp.h"
#import "MLXml.h"
#import "MLVideoRenderer.h"
#import "MLAudioRenderer.h"
#import "MLLog.h"
#import "Limelight.h"
#import "MLInput.h"

#include <openssl/rand.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <unistd.h>
#include <sys/stat.h>
#include <limits.h>

#define ML_UNIQUE_ID @"0123456789ABCDEF"
#define ML_HTTP_PORT 47989
#define ML_DEFAULT_HTTPS_PORT 47984
#define ML_BASE_DIR @"/var/mobile/Media/moonlight"
#define ML_CONFIG_PATH @"/var/mobile/Media/moonlight/config.txt"
#define ML_CLIENT_CERT_PATH @"/var/mobile/Media/moonlight/client_cert.pem"
#define ML_CLIENT_KEY_PATH @"/var/mobile/Media/moonlight/client_key.pem"
#define ML_SERVER_CERT_PATH @"/var/mobile/Media/moonlight/server_cert.pem"

static MLClient *gActiveClient = nil;

@interface MLClient ()
- (BOOL)tokenValid:(int)token;
- (void)postStatus:(NSString *)text;
- (void)postApps:(NSArray *)apps paired:(BOOL)paired;
- (void)runRefreshWithToken:(int)token;
- (void)runPairWithPin:(NSString *)pin token:(int)token;
- (void)runLaunchApp:(NSDictionary *)app token:(int)token;
- (void)performStopCleanupWithReason:(NSString *)reason notify:(BOOL)notify;
- (void)handleConnectionTerminated:(int)errorCode;
- (BOOL)discoverWithToken:(int)token error:(NSString **)outError unauthorized:(BOOL *)outUnauthorized;
- (NSArray *)fetchAppsWithToken:(int)token error:(NSString **)outError unauthorized:(BOOL *)outUnauthorized;
- (void)cancelHostApp;
@end

static NSString *ml_trim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

// Apple TV's resolver often lacks an mDNS search domain, so a bare hostname
// like "desktop" fails while "desktop.local" resolves via Bonjour. Append
// .local automatically for single-label hostnames (not IPv4/IPv6 literals).
static NSString *ml_normalize_host(NSString *host) {
    NSString *h = ml_trim(host ?: @"");
    if (h.length == 0) return h;
    if ([h rangeOfString:@"."].location == NSNotFound &&
        [h rangeOfString:@":"].location == NSNotFound) {
        return [h stringByAppendingString:@".local"];
    }
    return h;
}

static NSString *ml_hex_bytes(const uint8_t *bytes, size_t len) {
    static const char digits[] = "0123456789abcdef";
    char *buf = (char *)malloc(len * 2 + 1);
    if (!buf) return @"";
    for (size_t i = 0; i < len; i++) {
        buf[i * 2] = digits[bytes[i] >> 4];
        buf[i * 2 + 1] = digits[bytes[i] & 0x0f];
    }
    buf[len * 2] = 0;
    NSString *s = [[NSString alloc] initWithUTF8String:buf];
    free(buf);
    return [s autorelease];
}

static NSString *ml_uuid_hex(void) {
    uint8_t b[16];
    if (RAND_bytes(b, sizeof(b)) != 1) {
        arc4random_buf(b, sizeof(b));
    }
    b[6] = (uint8_t)((b[6] & 0x0F) | 0x40);
    b[8] = (uint8_t)((b[8] & 0x3F) | 0x80);
    return ml_hex_bytes(b, sizeof(b));
}

static NSString *ml_base_query(void) {
    return [NSString stringWithFormat:@"uniqueid=%@&uuid=%@", ML_UNIQUE_ID, ml_uuid_hex()];
}

static NSString *ml_pair_error_string(int status) {
    switch (status) {
        case LI_PS_FAILED: return @"Pairing failed";
        case LI_PS_INCORRECT_PIN: return @"Incorrect PIN";
        case LI_PS_CRYPTO_ERROR: return @"Pairing crypto error";
        case LI_PS_INVALID_RESP: return @"Invalid pairing response";
        case LI_PS_MISSING_RESP: return @"No response from host";
        case LI_PS_ALREADY_IN_PROGRESS: return @"Pairing already in progress on host";
        case LI_PS_SERVER_ERROR: return @"Host rejected pairing";
        case LI_PS_SERVER_ID_MISMATCH: return @"Server certificate mismatch";
        default: return [NSString stringWithFormat:@"Pairing failed (%d)", status];
    }
}

static NSString *ml_termination_reason(int errorCode) {
    switch (errorCode) {
        case ML_ERROR_GRACEFUL_TERMINATION: return @"Stream ended by host";
        case ML_ERROR_NO_VIDEO_TRAFFIC: return @"No video traffic received";
        case ML_ERROR_NO_VIDEO_FRAME: return @"No video frames received (network too slow?)";
        case ML_ERROR_UNEXPECTED_EARLY_TERMINATION: return @"Stream terminated early by host";
        case ML_ERROR_PROTECTED_CONTENT: return @"Protected content cannot be streamed";
        case ML_ERROR_FRAME_CONVERSION: return @"Host frame conversion error";
        default: return [NSString stringWithFormat:@"Connection lost (%d)", errorCode];
    }
}

// ---- Limelight logging / connection callbacks ------------------------------

static void ml_mcc_log(const char *format, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, format);
    vsnprintf(buf, sizeof(buf), format, ap);
    va_end(ap);
    size_t n = strlen(buf);
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = 0;
    if (n > 0) ml_log(@"[mcc] %s", buf);
}

static void ml_cl_stage_starting(int stage) {
    MLClient *c = gActiveClient;
    const char *name = LiGetStageName(stage);
    ml_log(@"conn: stage start %s", name);
    if (c) {
        [c postStatus:[NSString stringWithFormat:@"Connecting: %s...", name]];
    }
}

static void ml_cl_stage_complete(int stage) {
    ml_log(@"conn: stage complete %s", LiGetStageName(stage));
}

static void ml_cl_stage_failed(int stage, int errorCode) {
    ml_log(@"conn: stage failed %s (%d)", LiGetStageName(stage), errorCode);
}

static void ml_cl_started(void) {
    ml_log(@"conn: connectionStarted callback");
}

static void ml_cl_terminated(int errorCode) {
    ml_log(@"conn: connectionTerminated callback %d", errorCode);
    MLClient *c = gActiveClient;
    if (!c) return;
    [c handleConnectionTerminated:errorCode];
}

static void ml_cl_rumble(unsigned short controllerNumber, unsigned short lowFreqMotor,
                         unsigned short highFreqMotor) {
    (void)controllerNumber; (void)lowFreqMotor; (void)highFreqMotor;
}
static void ml_cl_status_update(int status) {
    ml_log(@"conn: status update %d", status);
}
static void ml_cl_set_hdr(bool enabled) { (void)enabled; }
static void ml_cl_rumble_triggers(uint16_t controllerNumber, uint16_t leftTriggerMotor,
                                  uint16_t rightTriggerMotor) {
    (void)controllerNumber; (void)leftTriggerMotor; (void)rightTriggerMotor;
}
static void ml_cl_set_motion(uint16_t controllerNumber, uint8_t motionType, uint16_t reportRateHz) {
    (void)controllerNumber; (void)motionType; (void)reportRateHz;
}
static void ml_cl_set_led(uint16_t controllerNumber, uint8_t r, uint8_t g, uint8_t b) {
    (void)controllerNumber; (void)r; (void)g; (void)b;
}
static void ml_cl_set_adaptive(uint16_t controllerNumber, uint8_t eventFlags, uint8_t typeLeft,
                               uint8_t typeRight, uint8_t *left, uint8_t *right) {
    (void)controllerNumber; (void)eventFlags; (void)typeLeft; (void)typeRight;
    (void)left; (void)right;
}

static void ml_hid_key_cb(short vk, BOOL down, char modifiers) {
    MLClient *c = gActiveClient;
    if (!c) return;
    // Ctrl/Cmd + Alt + Q disconnects locally (remote input is disabled while
    // streaming, so the keyboard needs an escape hatch).
    if (down && vk == 0x51 && [c isStreaming] &&
        (modifiers & (MODIFIER_CTRL | MODIFIER_META)) &&
        (modifiers & MODIFIER_ALT)) {
        ml_log(@"input: keyboard disconnect hotkey");
        [c stopStreaming];
        return;
    }
    [c sendKeyCode:vk modifiers:modifiers down:down];
}
static void ml_hid_move_cb(int dx, int dy) {
    MLClient *c = gActiveClient;
    if (c) [c sendMouseMoveDX:dx dy:dy];
}
static void ml_hid_button_cb(int button, BOOL down) {
    MLClient *c = gActiveClient;
    if (c) [c sendMouseButton:button down:down];
}
static void ml_hid_scroll_cb(int clicks) {
    MLClient *c = gActiveClient;
    if (c) [c sendScroll:clicks];
}
static void ml_hid_gamepad_cb(int type, int buttonMask, int buttonNumber,
                              float x, float y, float z) {
    MLClient *c = gActiveClient;
    if (c) [c sendGamepadEventType:type buttonMask:buttonMask
                      buttonNumber:buttonNumber x:x y:y z:z];
}

static short ml_gamepad_axis(float value) {
    float n = value;
    if (fabsf(n) > 1.5f) {
        if (n >= 0.0f && n <= 255.0f) n = (n - 127.5f) / 127.5f;
        else if (fabsf(n) > 4096.0f) n /= 65536.0f;
        else n /= 32767.0f;
    }
    if (n > 1.0f) n = 1.0f;
    if (n < -1.0f) n = -1.0f;
    if (fabsf(n) < 0.08f) n = 0.0f;
    return (short)(n * 32767.0f);
}

static int ml_gamepad_flags_from_mask(int mask) {
    static const int buttonFlags[16] = {
        A_FLAG, B_FLAG, X_FLAG, Y_FLAG, LB_FLAG, RB_FLAG, 0, 0,
        BACK_FLAG, PLAY_FLAG, LS_CLK_FLAG, RS_CLK_FLAG,
        UP_FLAG, DOWN_FLAG, LEFT_FLAG, RIGHT_FLAG
    };
    int flags = 0;
    for (int bit = 0; bit < 16; bit++) {
        if (mask & (1 << bit)) flags |= buttonFlags[bit];
    }
    return flags;
}

@implementation MLClient {
    NSString *_host;
    int _width, _height, _fps, _bitrate;
    NSString *_defaultAppName;
    NSString *_identityError;

    NSString *_clientCertPem;
    NSString *_clientKeyPem;
    NSString *_serverCertPem;
    NSString *_pendingServerCertPem;

    int _httpsPort;
    NSString *_appVersion;
    NSString *_gfeVersion;
    NSString *_hostName;
    int _serverCodecModeSupport;
    int _pairStatus;
    int _currentGameId;
    NSArray *_lastApps;   // retained copy of the most recent app list

    dispatch_queue_t _workerQueue;
    int _token;
    BOOL _connecting;
    BOOL _streamingActive;
    BOOL _needsStop;
    BOOL _stopRequested;

    MLVideoRenderer *_videoRenderer;

    int _gamepadButtons;
    unsigned char _gamepadLeftTrigger;
    unsigned char _gamepadRightTrigger;
    short _gamepadAxes[4];
    BOOL _gamepadRegistered;
}

@synthesize delegate = _delegate;

- (id)initWithDelegate:(id<MLClientDelegate>)delegate {
    self = [super init];
    if (!self) return nil;
    _delegate = delegate;
    _host = [@"" retain];
    _defaultAppName = [@"" retain];
    _width = 1280;
    _height = 720;
    _fps = 60;
    _bitrate = 15000;
    _httpsPort = ML_DEFAULT_HTTPS_PORT;
    _serverCodecModeSupport = SCM_H264;
    _workerQueue = dispatch_queue_create("moonlight.worker", NULL);
    gActiveClient = self;

    LiSetLoggingCallback(ml_mcc_log);
    MLInputStart(ml_hid_key_cb, ml_hid_move_cb, ml_hid_button_cb, ml_hid_scroll_cb,
                 ml_hid_gamepad_cb);
    [self loadConfig];
    [self loadOrCreateIdentity];
    ml_log(@"client init: host='%@' %dx%d@%d bitrate=%d certs=%s httpsPort=%d",
           _host, _width, _height, _fps, _bitrate,
           (_clientCertPem.length && _clientKeyPem.length) ? "ok" : "missing", _httpsPort);
    return self;
}

- (void)dealloc {
    if (gActiveClient == self) gActiveClient = nil;
    [_host release];
    [_defaultAppName release];
    [_identityError release];
    [_clientCertPem release];
    [_clientKeyPem release];
    [_serverCertPem release];
    [_pendingServerCertPem release];
    [_appVersion release];
    [_gfeVersion release];
    [_hostName release];
    [_lastApps release];
    [_videoRenderer release];
    [super dealloc];
}

- (NSString *)host {
    return _host;
}

- (NSString *)defaultAppName {
    return _defaultAppName;
}

- (void)setVideoParentLayer:(CALayer *)layer bounds:(CGRect)bounds {
    if (!_videoRenderer) {
        _videoRenderer = [[MLVideoRenderer alloc] initWithParentLayer:layer bounds:bounds];
    } else {
        [_videoRenderer setParentLayer:layer bounds:bounds];
    }
}

- (int)nextToken {
    @synchronized(self) {
        return ++_token;
    }
}

- (BOOL)tokenValid:(int)token {
    @synchronized(self) {
        return _token == token;
    }
}

- (BOOL)isStreaming {
    @synchronized(self) {
        return _streamingActive;
    }
}

- (void)postStatus:(NSString *)text {
    if (!text) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.delegate) [self.delegate client:self status:text];
    });
}

- (void)postApps:(NSArray *)apps paired:(BOOL)paired {
    [_lastApps release];
    _lastApps = apps ? [apps copy] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.delegate) [self.delegate client:self didUpdateApps:apps paired:paired];
    });
}

// ---- Configuration / identity ---------------------------------------------

- (void)writeDefaultConfigIfNeeded {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:ML_BASE_DIR]) {
        [fm createDirectoryAtPath:ML_BASE_DIR withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    if (![fm fileExistsAtPath:ML_CONFIG_PATH]) {
        NSString *tmpl =
            @"# Moonlight ATV3 configuration\n"
            @"# Host PC running GeForce Experience or Sunshine:\n"
            @"host=\n"
            @"# Video mode: 1280x720@60 or 1920x1080@30\n"
            @"width=1280\n"
            @"height=720\n"
            @"fps=60\n"
            @"bitrate=15000\n"
            @"# Optional default app name\n"
            @"app=\n";
        [tmpl writeToFile:ML_CONFIG_PATH atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

- (void)loadConfig {
    [self writeDefaultConfigIfNeeded];
    NSString *text = [NSString stringWithContentsOfFile:ML_CONFIG_PATH encoding:NSUTF8StringEncoding error:NULL];
    if (!text) return;
    for (NSString *rawLine in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = ml_trim([rawLine stringByReplacingOccurrencesOfString:@"\r" withString:@""]);
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = ml_trim([[line substringToIndex:eq.location] lowercaseString]);
        NSString *val = ml_trim([line substringFromIndex:eq.location + 1]);
        if ([key isEqualToString:@"host"]) {
            [_host release];
            _host = [ml_normalize_host(val) copy];
        } else if ([key isEqualToString:@"width"]) {
            int v = [val intValue]; if (v > 0) _width = v;
        } else if ([key isEqualToString:@"height"]) {
            int v = [val intValue]; if (v > 0) _height = v;
        } else if ([key isEqualToString:@"fps"]) {
            int v = [val intValue]; if (v > 0) _fps = v;
        } else if ([key isEqualToString:@"bitrate"]) {
            int v = [val intValue]; if (v > 0) _bitrate = v;
        } else if ([key isEqualToString:@"app"]) {
            [_defaultAppName release];
            _defaultAppName = [val copy];
        }
    }
}

- (void)saveConfig {
    NSMutableString *text = [NSMutableString string];
    [text appendString:@"# Moonlight ATV3 configuration\n"];
    [text appendFormat:@"host=%@\n", _host ?: @""];
    [text appendFormat:@"width=%d\n", _width];
    [text appendFormat:@"height=%d\n", _height];
    [text appendFormat:@"fps=%d\n", _fps];
    [text appendFormat:@"bitrate=%d\n", _bitrate];
    [text appendFormat:@"app=%@\n", _defaultAppName ?: @""];
    NSError *err = nil;
    if (![text writeToFile:ML_CONFIG_PATH atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        ml_log(@"config write failed: %@", err);
    }
}

- (void)setHost:(NSString *)host {
    NSString *h = ml_normalize_host(host);
    BOOL changed = NO;
    @synchronized(self) {
        changed = !(_host && [(_host ?: @"") isEqualToString:h]);
        [_host release];
        _host = [h copy];
    }
    if (changed) {
        // Invalidate any in-flight refresh/pairing for the old host.
        @synchronized(self) {
            _token++;
        }
        // The pinned server certificate belongs to the previous host.
        [_serverCertPem release];
        _serverCertPem = nil;
        [_pendingServerCertPem release];
        _pendingServerCertPem = nil;
        [_appVersion release];
        _appVersion = nil;
        [_gfeVersion release];
        _gfeVersion = nil;
        [_hostName release];
        _hostName = nil;
        _httpsPort = ML_DEFAULT_HTTPS_PORT;
        _pairStatus = 0;
        _currentGameId = 0;
        _serverCodecModeSupport = SCM_H264;
        [[NSFileManager defaultManager] removeItemAtPath:ML_SERVER_CERT_PATH error:NULL];
        [self postApps:@[] paired:NO];
    }
    [self saveConfig];
    ml_log(@"host set to '%@' (changed=%d)", h, changed);
    if (h.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refresh];
        });
    }
}

- (int)videoWidth { return _width; }
- (int)videoHeight { return _height; }
- (int)videoFps { return _fps; }
- (int)videoBitrate { return _bitrate; }

- (void)setVideoWidth:(int)width height:(int)height {
    if (width <= 0 || height <= 0) return;
    _width = width;
    _height = height;
    // A5 hardware H.264 decoder tops out at level 4.1 (~1080p30).
    if (width >= 1920 && _fps > 30) _fps = 30;
    [self saveConfig];
    ml_log(@"settings: video mode %dx%d@%d", _width, _height, _fps);
}

- (void)setVideoFps:(int)fps {
    if (fps <= 0) return;
    if (_width >= 1920 && fps > 30) fps = 30;
    _fps = fps;
    [self saveConfig];
    ml_log(@"settings: fps %d", _fps);
}

- (void)setVideoBitrate:(int)bitrate {
    if (bitrate < 1000) return;
    _bitrate = bitrate;
    [self saveConfig];
    ml_log(@"settings: bitrate %d", _bitrate);
}

- (void)loadOrCreateIdentity {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:ML_BASE_DIR]) {
        [fm createDirectoryAtPath:ML_BASE_DIR withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    NSString *cert = [NSString stringWithContentsOfFile:ML_CLIENT_CERT_PATH encoding:NSUTF8StringEncoding error:NULL];
    NSString *key = [NSString stringWithContentsOfFile:ML_CLIENT_KEY_PATH encoding:NSUTF8StringEncoding error:NULL];
    if (cert.length > 0 && key.length > 0) {
        _clientCertPem = [cert copy];
        _clientKeyPem = [key copy];
    } else {
        ml_log(@"generating RSA-2048 client certificate (first run)...");
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        CLIENT_KEYPAIR_CONFIG kc;
        memset(&kc, 0, sizeof(kc));
        kc.algorithm = "RSA";
        kc.parameter = "2048";
        kc.commonName = "Moonlight ATV3";
        kc.validityDays = 7300;
        PCLIENT_KEYPAIR kp = LiGenerateClientKeyPair(&kc);
        if (!kp) {
            _identityError = [@"Failed to generate client certificate" retain];
            ml_log(@"client key generation failed");
            return;
        }
        _clientCertPem = [[NSString alloc] initWithUTF8String:kp->clientCertPem];
        _clientKeyPem = [[NSString alloc] initWithUTF8String:kp->clientKeyPem];
        LiFreeClientKeyPair(kp);
        BOOL ok1 = [[_clientCertPem dataUsingEncoding:NSUTF8StringEncoding] writeToFile:ML_CLIENT_CERT_PATH atomically:YES];
        BOOL ok2 = [[_clientKeyPem dataUsingEncoding:NSUTF8StringEncoding] writeToFile:ML_CLIENT_KEY_PATH atomically:YES];
        chmod([ML_CLIENT_CERT_PATH fileSystemRepresentation], 0600);
        chmod([ML_CLIENT_KEY_PATH fileSystemRepresentation], 0600);
        ml_log(@"generated client cert in %.2fs (cert=%d key=%d)",
               CFAbsoluteTimeGetCurrent() - t0, ok1, ok2);
    }

    NSString *server = [NSString stringWithContentsOfFile:ML_SERVER_CERT_PATH encoding:NSUTF8StringEncoding error:NULL];
    if (server.length > 0) {
        _serverCertPem = [server copy];
        ml_log(@"loaded pinned server cert (%lu bytes)", (unsigned long)_serverCertPem.length);
    }
}

// ---- XML / HTTP helpers ----------------------------------------------------

- (BOOL)parseServerInfoBody:(NSData *)body error:(NSString **)outError {
    NSString *statusMsg = nil;
    int status = MLXmlStatusCode(body, &statusMsg);
    if (status != 200) {
        if (outError) {
            *outError = statusMsg.length ? [NSString stringWithFormat:@"Host error: %@ (%d)", statusMsg, status]
                                         : [NSString stringWithFormat:@"Host returned status %d", status];
        }
        return NO;
    }

    NSString *v = MLXmlString(body, @"appversion");
    if (v.length) { [_appVersion release]; _appVersion = [v copy]; }
    v = MLXmlString(body, @"GfeVersion");
    if (v.length) { [_gfeVersion release]; _gfeVersion = [v copy]; }
    v = MLXmlString(body, @"hostname");
    if (v.length) { [_hostName release]; _hostName = [v copy]; }
    v = MLXmlString(body, @"HttpsPort");
    if (v.length && [v intValue] > 0) _httpsPort = [v intValue];
    v = MLXmlString(body, @"ServerCodecModeSupport");
    if (v.length) _serverCodecModeSupport = [v intValue];
    if (_serverCodecModeSupport == 0) _serverCodecModeSupport = SCM_H264;
    v = MLXmlString(body, @"PairStatus");
    _pairStatus = v.length ? [v intValue] : 0;

    NSString *state = MLXmlString(body, @"state");
    NSString *cur = MLXmlString(body, @"currentgame");
    if (state.length && [state hasSuffix:@"_SERVER_BUSY"]) {
        _currentGameId = cur.length ? [cur intValue] : 0;
    } else {
        _currentGameId = 0;
    }
    ml_log(@"serverinfo: host=%@ appVersion=%@ gfe=%@ httpsPort=%d codec=0x%x pair=%d current=%d state=%@",
           _hostName ?: @"?", _appVersion ?: @"?", _gfeVersion ?: @"?", _httpsPort,
           _serverCodecModeSupport, _pairStatus, _currentGameId, state ?: @"?");
    return YES;
}

- (MLHttpResponse *)httpsPath:(NSString *)path query:(NSString *)query timeoutMs:(int)timeoutMs
                    pinnedPem:(NSString *)pinPem error:(NSString **)outError {
    int port = _httpsPort > 0 ? _httpsPort : ML_DEFAULT_HTTPS_PORT;
    return [MLHttp requestHost:_host port:port useHttps:YES path:path query:query
                 clientCertPem:_clientCertPem clientKeyPem:_clientKeyPem
                 pinnedCertPem:(pinPem ?: _serverCertPem) timeoutMs:timeoutMs outError:outError];
}

- (BOOL)discoverWithToken:(int)token error:(NSString **)outError unauthorized:(BOOL *)outUnauthorized {
    (void)token;
    if (outError) *outError = nil;
    if (outUnauthorized) *outUnauthorized = NO;
    if (_host.length == 0) {
        if (outError) *outError = @"No host configured. Set host= in moonlight/config.txt";
        return NO;
    }
    NSString *query = ml_base_query();
    BOOL triedHttps = NO;

    // Prefer pinned HTTPS once we have a server certificate and client identity.
    if (_serverCertPem.length && _clientCertPem.length && _clientKeyPem.length) {
        triedHttps = YES;
        NSString *err = nil;
        MLHttpResponse *r = [self httpsPath:@"/serverinfo" query:query timeoutMs:8000
                                  pinnedPem:_serverCertPem error:&err];
        if (r) {
            if (r.statusCode == 200) {
                NSString *xmlErr = nil;
                int xs = MLXmlStatusCode(r.body, &xmlErr);
                if (xs == 200) {
                    if ([self parseServerInfoBody:r.body error:&xmlErr]) return YES;
                    ml_log(@"serverinfo HTTPS parse failed: %@", xmlErr);
                } else if (xs == 401) {
                    if (outUnauthorized) *outUnauthorized = YES;
                    ml_log(@"serverinfo HTTPS unauthorized");
                } else {
                    ml_log(@"serverinfo HTTPS host error: %d %@", xs, xmlErr);
                }
            } else {
                if (r.statusCode == 401 && outUnauthorized) *outUnauthorized = YES;
                ml_log(@"serverinfo HTTPS HTTP %d", r.statusCode);
            }
        } else {
            ml_log(@"serverinfo HTTPS failed: %@", err);
        }
    }

    // Fallback to HTTP (also used before pairing to discover appversion/HttpsPort).
    NSString *httpErr = nil;
    MLHttpResponse *r = [MLHttp requestHost:_host port:ML_HTTP_PORT useHttps:NO
                                       path:@"/serverinfo" query:query
                              clientCertPem:nil clientKeyPem:nil pinnedCertPem:nil
                                  timeoutMs:8000 outError:&httpErr];
    if (!r) {
        if (outError) *outError = httpErr.length ? httpErr : @"Unable to connect to host";
        return NO;
    }
    if (r.statusCode != 200) {
        if (outError) *outError = [NSString stringWithFormat:@"Host HTTP error %d", r.statusCode];
        return NO;
    }
    NSString *xmlErr = nil;
    if (![self parseServerInfoBody:r.body error:&xmlErr]) {
        if (outError) *outError = xmlErr;
        return NO;
    }
    if (outUnauthorized) *outUnauthorized = NO;

    // If we have a pinned cert but hadn't tried HTTPS yet (e.g. port was just
    // learned), try once now. Ignore failure and keep the HTTP information.
    if (!triedHttps && _serverCertPem.length && _clientCertPem.length && _clientKeyPem.length) {
        NSString *err = nil;
        MLHttpResponse *hr = [self httpsPath:@"/serverinfo" query:ml_base_query() timeoutMs:8000
                                   pinnedPem:_serverCertPem error:&err];
        if (hr && hr.statusCode == 200) {
            NSString *xerr = nil;
            int xs = MLXmlStatusCode(hr.body, &xerr);
            if (xs == 200) {
                [self parseServerInfoBody:hr.body error:&xerr];
                return YES;
            }
        }
        ml_log(@"serverinfo HTTPS retry failed (using HTTP): %@ %d", err, hr ? hr.statusCode : -1);
    }
    return YES;
}

- (NSArray *)fetchAppsWithToken:(int)token error:(NSString **)outError unauthorized:(BOOL *)outUnauthorized {
    (void)token;
    if (outError) *outError = nil;
    if (outUnauthorized) *outUnauthorized = NO;
    if (_serverCertPem.length == 0 || _clientCertPem.length == 0 || _clientKeyPem.length == 0) {
        if (outError) *outError = @"Not paired with host";
        return nil;
    }
    NSString *httpErr = nil;
    MLHttpResponse *r = [self httpsPath:@"/applist" query:ml_base_query() timeoutMs:8000
                              pinnedPem:_serverCertPem error:&httpErr];
    if (!r) {
        if (outError) *outError = httpErr.length ? httpErr : @"Unable to fetch app list";
        return nil;
    }
    if (r.statusCode == 401) {
        if (outUnauthorized) *outUnauthorized = YES;
        if (outError) *outError = @"Host reports we are not paired (HTTP 401)";
        return nil;
    }
    if (r.statusCode != 200) {
        if (outError) *outError = [NSString stringWithFormat:@"App list HTTP error %d", r.statusCode];
        return nil;
    }
    NSString *xmlErr = nil;
    int xs = MLXmlStatusCode(r.body, &xmlErr);
    if (xs == 401) {
        if (outUnauthorized) *outUnauthorized = YES;
        if (outError) *outError = @"Host reports we are not paired";
        return nil;
    }
    if (xs != 200) {
        if (outError) *outError = xmlErr.length ? [NSString stringWithFormat:@"Host error: %@ (%d)", xmlErr, xs]
                                                : [NSString stringWithFormat:@"Host status %d", xs];
        return nil;
    }
    NSArray *apps = MLXmlApps(r.body);
    if (!apps) {
        if (outError) *outError = @"Invalid app list XML";
        return nil;
    }
    ml_log(@"applist: %lu apps", (unsigned long)apps.count);
    return apps;
}

// ---- Refresh ---------------------------------------------------------------

- (void)refresh {
    int token = [self nextToken];
    [self postStatus:@"Connecting to host..."];
    dispatch_async(_workerQueue, ^{
        @autoreleasepool {
            [self runRefreshWithToken:token];
        }
    });
}

- (void)runRefreshWithToken:(int)token {
    if (![self tokenValid:token]) return;
    if (_identityError.length) {
        [self postApps:@[] paired:NO];
        [self postStatus:_identityError];
        return;
    }
    NSString *err = nil;
    BOOL unauth = NO;
    if (![self discoverWithToken:token error:&err unauthorized:&unauth]) {
        if (![self tokenValid:token]) return;
        [self postApps:@[] paired:NO];
        [self postStatus:err];
        return;
    }
    if (![self tokenValid:token]) return;
    if (_serverCertPem.length == 0) {
        [self postApps:@[] paired:NO];
        [self postStatus:@"Not paired. Press Select to pair with the host."];
        return;
    }
    NSString *appErr = nil;
    BOOL appUnauth = NO;
    NSArray *apps = [self fetchAppsWithToken:token error:&appErr unauthorized:&appUnauth];
    if (![self tokenValid:token]) return;
    if (!apps) {
        [self postApps:@[] paired:NO];
        if (appUnauth) {
            [self postStatus:[NSString stringWithFormat:@"%@. Press Select to pair again.", appErr]];
        } else {
            [self postStatus:appErr];
        }
        return;
    }
    [self postApps:apps paired:YES];
    [self postStatus:@"Select an app to stream."];
}

// ---- Pairing ---------------------------------------------------------------

- (void)pair {
    if (_identityError.length) {
        [self postStatus:_identityError];
        return;
    }
    if (_host.length == 0) {
        [self postStatus:@"No host configured. Set host= in config.txt"];
        return;
    }
    if (_clientCertPem.length == 0 || _clientKeyPem.length == 0) {
        [self postStatus:@"Client certificate unavailable"];
        return;
    }
    int token = [self nextToken];
    char *pinC = LiGeneratePairingPin();
    if (!pinC) {
        [self postStatus:@"Unable to generate PIN"];
        return;
    }
    NSString *pin = [[NSString alloc] initWithUTF8String:pinC];
    LiFreePairingPin(pinC);
    ml_log(@"pairing: generated PIN %@", pin);
    if ([NSThread isMainThread]) {
        if (_delegate) [_delegate client:self showPIN:pin];
    } else {
        NSString *pinCopy = [pin retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.delegate) [self.delegate client:self showPIN:pinCopy];
            [pinCopy release];
        });
    }
    [self postStatus:@"Pairing with host..."];
    @synchronized(self) {
        _stopRequested = NO;
    }
    dispatch_async(_workerQueue, ^{
        @autoreleasepool {
            [self runPairWithPin:pin token:token];
        }
    });
    [pin release]; // the dispatched block retains its captured copy
}

- (void)cancelPairing {
    @synchronized(self) {
        _token++;
    }
    ml_log(@"pairing: cancelled by user");
}

- (void)runPairWithPin:(NSString *)pin token:(int)token {
    NSString *err = nil;
    BOOL unauth = NO;
    if (![self tokenValid:token]) return;
    if (![self discoverWithToken:token error:&err unauthorized:&unauth]) {
        if (![self tokenValid:token]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.delegate) [self.delegate clientHidePIN:self];
        });
        [self postStatus:err ?: @"Unable to connect to host for pairing"];
        return;
    }
    if (![self tokenValid:token]) return;

    PAIRING_CONFIG cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.pin = [pin UTF8String];
    cfg.clientCertPem = [_clientCertPem UTF8String];
    cfg.clientKeyPem = [_clientKeyPem UTF8String];
    cfg.uniqueId = [ML_UNIQUE_ID UTF8String];
    cfg.clientDeviceName = "AppleTV3";
    cfg.appVersion = _appVersion.length ? [_appVersion UTF8String] : NULL;
    cfg.serverAddress = [_host UTF8String];
    cfg.httpsPort = (uint16_t)(_httpsPort > 0 ? _httpsPort : ML_DEFAULT_HTTPS_PORT);

    PPAIRING_CONTEXT ctx = LiAllocatePairingContext(&cfg);
    if (!ctx) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.delegate) [self.delegate clientHidePIN:self];
        });
        [self postStatus:@"Failed to initialize pairing"];
        return;
    }

    PHTTP_REQUEST_DATA req = NULL;
    int step = LiNextPairingStep(ctx, &req, NULL, 0);
    NSString *transportErr = nil;
    BOOL cancelled = NO;
    while (step == LI_PS_SEND_REQ) {
        if (![self tokenValid:token]) {
            cancelled = YES;
            if (req) { LiFreeHttpRequestData(req); req = NULL; }
            break;
        }
        if (!req) {
            transportErr = @"Pairing request was null";
            break;
        }
        NSString *path = req->path ? [NSString stringWithUTF8String:req->path] : @"/pair";
        NSString *query = req->query ? [NSString stringWithUTF8String:req->query] : @"";
        BOOL useHttps = req->useHttps;
        NSString *unverified = req->unverifiedCertPem ? [NSString stringWithUTF8String:req->unverifiedCertPem] : nil;
        if (useHttps && unverified.length) {
            [_pendingServerCertPem release];
            _pendingServerCertPem = [unverified copy];
        }
        int timeout = req->timeoutMs == 0 ? 60000 : (int)req->timeoutMs;
        int port = useHttps ? (_httpsPort > 0 ? _httpsPort : ML_DEFAULT_HTTPS_PORT) : ML_HTTP_PORT;
        NSString *pinPem = nil;
        if (useHttps) pinPem = unverified.length ? unverified : _serverCertPem;
        ml_log(@"pair: %@ %@ (query %lu bytes, timeout %dms)",
               useHttps ? @"HTTPS" : @"HTTP", path, (unsigned long)query.length, timeout);
        NSString *httpErr = nil;
        MLHttpResponse *resp = [MLHttp requestHost:_host port:port useHttps:useHttps path:path query:query
                                     clientCertPem:_clientCertPem clientKeyPem:_clientKeyPem
                                     pinnedCertPem:pinPem timeoutMs:timeout outError:&httpErr];
        if (resp) {
            ml_log(@"pair: response HTTP %d body %lu bytes", resp.statusCode, (unsigned long)resp.body.length);
        } else if (![self tokenValid:token]) {
            // Cancelled while the request was in flight.
        } else {
            ml_log(@"pair: transport error: %@", httpErr);
            transportErr = httpErr;
        }
        LiFreeHttpRequestData(req);
        req = NULL;
        if (![self tokenValid:token]) {
            cancelled = YES;
            break;
        }

        const uint8_t *body = NULL;
        size_t bodyLen = 0;
        if (resp && resp.body.length > 0) {
            body = (const uint8_t *)resp.body.bytes;
            bodyLen = resp.body.length;
        }
        step = LiNextPairingStep(ctx, &req, body, bodyLen);
    }
    if (req) {
        LiFreeHttpRequestData(req);
        req = NULL;
    }
    if (cancelled) step = LI_PS_FAILED;

    BOOL success = (!cancelled && step == LI_PS_OK);
    if (success) {
        if (_pendingServerCertPem.length) {
            BOOL wrote = [[_pendingServerCertPem dataUsingEncoding:NSUTF8StringEncoding]
                          writeToFile:ML_SERVER_CERT_PATH atomically:YES];
            chmod([ML_SERVER_CERT_PATH fileSystemRepresentation], 0600);
            ml_log(@"pairing succeeded; pinned server cert (%lu bytes, saved=%d)",
                   (unsigned long)_pendingServerCertPem.length, wrote);
            [_serverCertPem release];
            _serverCertPem = [_pendingServerCertPem copy];
        } else {
            ml_log(@"pairing succeeded but no server certificate was pinned");
        }
    } else {
        NSString *msg = ml_pair_error_string(step);
        if (transportErr.length) {
            msg = [NSString stringWithFormat:@"%@ (%@)", msg, transportErr];
        }
        ml_log(@"pairing failed: %d (%@)", step, msg);
        err = [msg retain];
    }
    [_pendingServerCertPem release];
    _pendingServerCertPem = nil;
    LiFreePairingContext(ctx);

    if (cancelled) {
        ml_log(@"pairing: worker finished after cancel");
        [err release];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.delegate) [self.delegate clientHidePIN:self];
        if (success) {
            [self refresh];
        } else if (self.delegate) {
            [self.delegate client:self status:err ?: @"Pairing failed"];
        }
    });
    [err release];
}

// ---- Launch / streaming ----------------------------------------------------

- (void)cancelHostApp {
    if (_serverCertPem.length == 0 || _clientCertPem.length == 0 || _clientKeyPem.length == 0) return;
    NSString *httpErr = nil;
    NSString *query = ml_base_query();
    MLHttpResponse *r = [self httpsPath:@"/cancel" query:query timeoutMs:5000 pinnedPem:_serverCertPem error:&httpErr];
    ml_log(@"cancel host app: %@ %d", r ? @"HTTP" : httpErr, r ? r.statusCode : -1);
}

- (void)launchApp:(NSDictionary *)app {
    NSNumber *appIdNum = app[@"id"];
    NSString *appName = app[@"name"];
    int appId = [appIdNum intValue];
    if (appId <= 0) {
        [self postStatus:@"Invalid app ID"];
        return;
    }
    int token = [self nextToken];
    @synchronized(self) {
        _stopRequested = NO;
    }
    NSString *nameCopy = [appName copy];
    dispatch_async(_workerQueue, ^{
        @autoreleasepool {
            @synchronized(self) {
                if (self->_streamingActive || self->_connecting) {
                    // Only one connection at a time.
                }
            }
            [self runLaunchApp:app token:token];
        }
    });
    [nameCopy release];
}

- (void)runLaunchApp:(NSDictionary *)app token:(int)token {
    int appId = [app[@"id"] intValue];
    NSString *appName = app[@"name"] ?: @"app";
    [self postStatus:[NSString stringWithFormat:@"Launching %@...", appName]];

    NSString *err = nil;
    BOOL unauth = NO;
    if (![self discoverWithToken:token error:&err unauthorized:&unauth]) {
        [self finishLaunchFailure:(err ?: @"Unable to connect to host") token:token];
        return;
    }
    if (![self tokenValid:token]) return;
    if (!_serverCertPem.length || !_clientCertPem.length || !_clientKeyPem.length) {
        [self finishLaunchFailure:@"Not paired with host" token:token];
        return;
    }
    if (_currentGameId != 0 && _currentGameId != appId) {
        // The host is running a different app. Ask it to quit that app, then
        // wait for it to report free before launching the new selection.
        NSString *otherName = @"app";
        for (NSDictionary *a in _lastApps) {
            if ([a[@"id"] intValue] == _currentGameId) { otherName = a[@"name"] ?: otherName; break; }
        }
        [self postStatus:[NSString stringWithFormat:@"Quitting %@ on host...", otherName]];
        [self cancelHostApp];
        BOOL hostFree = NO;
        for (int i = 0; i < 10; i++) {
            if (![self tokenValid:token]) return;
            usleep(1000000); // give the host a second between polls
            NSString *pollErr = nil;
            BOOL unauth2 = NO;
            if (![self discoverWithToken:token error:&pollErr unauthorized:&unauth2]) break;
            if (_currentGameId == 0 || _currentGameId == appId) { hostFree = YES; break; }
        }
        if (!hostFree) {
            [self finishLaunchFailure:@"Host is still busy; try again shortly" token:token];
            return;
        }
    }
    if (_appVersion.length == 0) {
        [self finishLaunchFailure:@"Host did not report appversion" token:token];
        return;
    }
    BOOL resume = (_currentGameId == appId && appId != 0);

    uint8_t riKey[16];
    uint32_t riKeyId = 0;
    if (RAND_bytes(riKey, sizeof(riKey)) != 1) arc4random_buf(riKey, sizeof(riKey));
    if (RAND_bytes((unsigned char *)&riKeyId, sizeof(riKeyId)) != 1) arc4random_buf(&riKeyId, sizeof(riKeyId));
    NSString *riKeyHex = ml_hex_bytes(riKey, sizeof(riKey));
    int surroundInfo = SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(AUDIO_CONFIGURATION_STEREO);

    NSString *query = [NSString stringWithFormat:
        @"uniqueid=%@&uuid=%@&appid=%d&mode=%dx%dx%d&additionalStates=1&sops=0"
         "&rikey=%@&rikeyid=%u&localAudioPlayMode=0&surroundAudioInfo=%d"
         "&remoteControllersBitmap=1&gcmap=1&gcpersist=0%s",
        ML_UNIQUE_ID, ml_uuid_hex(), appId, _width, _height, _fps,
        riKeyHex, (unsigned)riKeyId, surroundInfo, LiGetLaunchUrlQueryParameters()];

    NSString *verb = resume ? @"/resume" : @"/launch";
    ml_log(@"stream: %@ appid=%d '%@' mode=%dx%dx%d bitrate=%d resume=%d",
           verb, appId, appName, _width, _height, _fps, _bitrate, resume);
    NSString *httpErr = nil;
    MLHttpResponse *resp = [self httpsPath:verb query:query timeoutMs:60000 pinnedPem:_serverCertPem error:&httpErr];
    if (![self tokenValid:token]) {
        if (resp && resp.statusCode == 200) {
            // App launched just as the user cancelled; clean up host.
            [self cancelHostApp];
        }
        return;
    }
    if (!resp) {
        [self finishLaunchFailure:(httpErr ?: @"Launch request failed") token:token];
        return;
    }
    if (resp.statusCode != 200) {
        NSString *msg = nil;
        NSString *xmlErr = nil;
        int xs = MLXmlStatusCode(resp.body, &xmlErr);
        if (xs != 200 && xmlErr.length) {
            msg = [NSString stringWithFormat:@"Host error: %@ (%d)", xmlErr, xs];
        } else {
            msg = [NSString stringWithFormat:@"Launch HTTP error %d", resp.statusCode];
        }
        if (resp.statusCode != 401 && xs != 401) {
            // Leave host state alone if unauthorized.
        }
        [self finishLaunchFailure:msg token:token];
        return;
    }
    NSString *xmlErr = nil;
    int xs = MLXmlStatusCode(resp.body, &xmlErr);
    if (xs != 200) {
        NSString *msg = xmlErr.length ? [NSString stringWithFormat:@"Host error: %@ (%d)", xmlErr, xs]
                                      : [NSString stringWithFormat:@"Host returned status %d", xs];
        [self finishLaunchFailure:msg token:token];
        return;
    }
    NSString *sessionUrl = MLXmlString(resp.body, @"sessionUrl0");
    ml_log(@"stream: launch response ok, sessionUrl=%@", sessionUrl ?: @"(none)");

    if (!_videoRenderer) {
        [self finishLaunchFailure:@"Video renderer not initialized" token:token];
        return;
    }

    char *addr = strdup([_host UTF8String]);
    char *appVer = strdup([_appVersion UTF8String]);
    char *gfeVer = _gfeVersion.length ? strdup([_gfeVersion UTF8String]) : NULL;
    char *rtspUrl = sessionUrl.length ? strdup([sessionUrl UTF8String]) : NULL;

    SERVER_INFORMATION si;
    LiInitializeServerInformation(&si);
    si.address = addr;
    si.serverInfoAppVersion = appVer;
    si.serverInfoGfeVersion = gfeVer;
    si.rtspSessionUrl = rtspUrl;
    si.serverCodecModeSupport = _serverCodecModeSupport ? _serverCodecModeSupport : SCM_H264;

    STREAM_CONFIGURATION sc;
    LiInitializeStreamConfiguration(&sc);
    sc.width = _width;
    sc.height = _height;
    sc.fps = _fps;
    sc.bitrate = _bitrate;
    sc.packetSize = 1392;
    sc.streamingRemotely = STREAM_CFG_AUTO;
    sc.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    sc.supportedVideoFormats = VIDEO_FORMAT_H264;
    sc.clientRefreshRateX100 = _fps * 100;
    sc.colorSpace = 0;
    sc.colorRange = 0;
    sc.encryptionFlags = ENCFLG_NONE;
    memcpy(sc.remoteInputAesKey, riKey, 16);
    memset(sc.remoteInputAesIv, 0, 16);
    sc.remoteInputAesIv[0] = (char)((riKeyId >> 24) & 0xff);
    sc.remoteInputAesIv[1] = (char)((riKeyId >> 16) & 0xff);
    sc.remoteInputAesIv[2] = (char)((riKeyId >> 8) & 0xff);
    sc.remoteInputAesIv[3] = (char)(riKeyId & 0xff);

    DECODER_RENDERER_CALLBACKS dr;
    [MLVideoRenderer getCallbacks:&dr];
    AUDIO_RENDERER_CALLBACKS ar;
    MLAudioRendererGetCallbacks(&ar);
    CONNECTION_LISTENER_CALLBACKS cl;
    LiInitializeConnectionCallbacks(&cl);
    cl.stageStarting = ml_cl_stage_starting;
    cl.stageComplete = ml_cl_stage_complete;
    cl.stageFailed = ml_cl_stage_failed;
    cl.connectionStarted = ml_cl_started;
    cl.connectionTerminated = ml_cl_terminated;
    cl.rumble = ml_cl_rumble;
    cl.connectionStatusUpdate = ml_cl_status_update;
    cl.setHdrMode = ml_cl_set_hdr;
    cl.rumbleTriggers = ml_cl_rumble_triggers;
    cl.setMotionEventState = ml_cl_set_motion;
    cl.setControllerLED = ml_cl_set_led;
    cl.setAdaptiveTriggers = ml_cl_set_adaptive;

    ml_log(@"stream: starting connection to %@ (%s)", _host, sc.supportedVideoFormats & VIDEO_FORMAT_H264 ? "H264" : "?");
    @synchronized(self) {
        _connecting = YES;
        _needsStop = NO;
        _streamingActive = NO;
    }
    int connErr = LiStartConnection(&si, &sc, &cl, &dr, &ar, _videoRenderer, 0, NULL, 0);
    ml_log(@"stream: LiStartConnection returned %d (tokenValid=%d)", connErr, [self tokenValid:token]);
    @synchronized(self) {
        _connecting = NO;
    }
    free(addr);
    free(appVer);
    if (gfeVer) free(gfeVer);
    if (rtspUrl) free(rtspUrl);

    if (connErr != 0) {
        @synchronized(self) {
            _needsStop = NO;
            _streamingActive = NO;
        }
        if (!resume) [self cancelHostApp];
        if (![self tokenValid:token]) return;
        [self finishLaunchFailure:[NSString stringWithFormat:@"Connection failed (%d)", connErr] token:token];
        return;
    }

    @synchronized(self) {
        _needsStop = YES;
        _streamingActive = YES;
    }
    if (![self tokenValid:token]) {
        // User pressed stop during the handshake. The queued stop cleanup will
        // call LiStopConnection and notify the UI.
        return;
    }
    ml_log(@"stream: connected");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.delegate) [self.delegate clientStreamDidStart:self];
    });
}

- (void)finishLaunchFailure:(NSString *)reason token:(int)token {
    if (![self tokenValid:token]) return;
    @synchronized(self) {
        _stopRequested = NO;
        _connecting = NO;
        _streamingActive = NO;
        _needsStop = NO;
    }
    NSString *msg = [reason copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.delegate) [self.delegate client:self streamDidEnd:msg];
    });
    [msg release];
}

- (void)stopStreaming {
    BOOL shouldInterrupt = NO;
    @synchronized(self) {
        _stopRequested = YES;
        _token++;
        shouldInterrupt = (_connecting || _streamingActive || _needsStop);
    }
    ml_log(@"stream: stop requested (interrupt=%d)", shouldInterrupt);
    if (shouldInterrupt) {
        LiInterruptConnection();
    }
    NSString *reason = [@"Disconnected" retain];
    dispatch_async(_workerQueue, ^{
        @autoreleasepool {
            [self performStopCleanupWithReason:reason notify:YES];
        }
        [reason release];
    });
}

- (void)handleConnectionTerminated:(int)errorCode {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL shouldHandle = NO;
        @synchronized(self) {
            if (_streamingActive || _needsStop) {
                if (!_stopRequested) {
                    _stopRequested = YES;
                    _token++;
                    shouldHandle = YES;
                }
            }
        }
        if (!shouldHandle) return;
        NSString *reason = [ml_termination_reason(errorCode) retain];
        dispatch_async(_workerQueue, ^{
            @autoreleasepool {
                [self performStopCleanupWithReason:reason notify:YES];
            }
            [reason release];
        });
    });
}

- (void)performStopCleanupWithReason:(NSString *)reason notify:(BOOL)notify {
    BOOL doStop = NO;
    BOOL removeGamepad = NO;
    @synchronized(self) {
        doStop = _needsStop;
        removeGamepad = _gamepadRegistered;
        _gamepadRegistered = NO;
        _gamepadButtons = 0;
        _gamepadLeftTrigger = _gamepadRightTrigger = 0;
        memset(_gamepadAxes, 0, sizeof(_gamepadAxes));
        _needsStop = NO;
        _streamingActive = NO;
        _connecting = NO;
        _stopRequested = NO;
    }
    if (doStop) {
        if (removeGamepad) {
            ml_log(@"input: removing Bluetooth HID gamepad");
            LiSendMultiControllerEvent(0, 0, 0, 0, 0, 0, 0, 0, 0);
        }
        ml_log(@"stream: calling LiStopConnection");
        LiStopConnection();
        ml_log(@"stream: LiStopConnection complete");
    }
    if (notify) {
        NSString *msg = [reason copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.delegate) [self.delegate client:self streamDidEnd:msg];
        });
        [msg release];
    }
}

- (void)sendKeyCode:(short)vk modifiers:(char)modifiers down:(BOOL)down {
    BOOL active;
    @synchronized(self) {
        active = _streamingActive;
    }
    if (!active) return;
    int err = LiSendKeyboardEvent(vk, down ? KEY_ACTION_DOWN : KEY_ACTION_UP, modifiers);
    if (err != 0) {
        ml_log(@"input: LiSendKeyboardEvent(0x%x,%d) failed: %d", (unsigned short)vk, down, err);
    }
}

- (void)sendMouseMoveDX:(int)dx dy:(int)dy {
    BOOL active;
    @synchronized(self) {
        active = _streamingActive;
    }
    if (!active || (dx == 0 && dy == 0)) return;
    if (dx > 32767) dx = 32767; else if (dx < -32767) dx = -32767;
    if (dy > 32767) dy = 32767; else if (dy < -32767) dy = -32767;
    static int moveLogs = 0;
    if (moveLogs < 10) {
        moveLogs++;
        ml_log(@"input: mouse move dx=%d dy=%d", dx, dy);
    }
    int err = LiSendMouseMoveEvent((short)dx, (short)dy);
    if (err != 0) {
        ml_log(@"input: LiSendMouseMoveEvent(%d,%d) failed: %d", dx, dy, err);
    }
}

- (void)sendMouseButton:(int)button down:(BOOL)down {
    BOOL active;
    @synchronized(self) {
        active = _streamingActive;
    }
    if (!active) return;
    char action = down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE;
    int err = LiSendMouseButtonEvent(action, button);
    if (err != 0) {
        ml_log(@"input: LiSendMouseButtonEvent(%d,%d) failed: %d", button, down, err);
    }
}

- (void)sendScroll:(int)clicks {
    BOOL active;
    @synchronized(self) {
        active = _streamingActive;
    }
    if (!active || clicks == 0) return;
    if (clicks > 127) clicks = 127; else if (clicks < -127) clicks = -127;
    int err = LiSendScrollEvent((signed char)clicks);
    if (err != 0) {
        ml_log(@"input: LiSendScrollEvent(%d) failed: %d", clicks, err);
    }
}

- (void)sendGamepadEventType:(int)type buttonMask:(int)buttonMask
                buttonNumber:(int)buttonNumber x:(float)x y:(float)y z:(float)z {
    (void)z;
    int buttons = 0;
    unsigned char leftTrigger = 0, rightTrigger = 0;
    short leftX = 0, leftY = 0, rightX = 0, rightY = 0;
    BOOL shouldSend = NO;
    @synchronized(self) {
        if (!_streamingActive) return;
        if (!_gamepadRegistered) {
            uint32_t supported = A_FLAG | B_FLAG | X_FLAG | Y_FLAG |
                                 UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG |
                                 LB_FLAG | RB_FLAG | PLAY_FLAG | BACK_FLAG |
                                 LS_CLK_FLAG | RS_CLK_FLAG;
            int err = LiSendControllerArrivalEvent(0, 0x0001, LI_CTYPE_XBOX,
                                                   supported, LI_CCAP_ANALOG_TRIGGERS);
            if (err != 0) {
                ml_log(@"input: controller arrival failed: %d", err);
                return;
            }
            _gamepadRegistered = YES;
            ml_log(@"input: Bluetooth HID gamepad arrived (controller 0)");
        }

        if (type == ML_INPUT_GAMEPAD_BUTTON) {
            _gamepadButtons = ml_gamepad_flags_from_mask(buttonMask);
            _gamepadLeftTrigger = (buttonMask & (1 << 6)) ? 255 : 0;
            _gamepadRightTrigger = (buttonMask & (1 << 7)) ? 255 : 0;
        } else if (type == ML_INPUT_GAMEPAD_TRANSLATION) {
            _gamepadAxes[0] = ml_gamepad_axis(x);
            _gamepadAxes[1] = ml_gamepad_axis(-y);
        } else if (type == ML_INPUT_GAMEPAD_ROTATION) {
            _gamepadAxes[2] = ml_gamepad_axis(x);
            _gamepadAxes[3] = ml_gamepad_axis(-y);
        } else {
            return;
        }
        buttons = _gamepadButtons;
        leftTrigger = _gamepadLeftTrigger;
        rightTrigger = _gamepadRightTrigger;
        leftX = _gamepadAxes[0]; leftY = _gamepadAxes[1];
        rightX = _gamepadAxes[2]; rightY = _gamepadAxes[3];
        shouldSend = YES;
    }
    if (!shouldSend) return;
    int err = LiSendControllerEvent(buttons, leftTrigger, rightTrigger,
                                   leftX, leftY, rightX, rightY);
    if (err != 0) {
        ml_log(@"input: LiSendControllerEvent(type=%d button=%d mask=0x%x) failed: %d",
               type, buttonNumber, buttonMask, err);
    }
}

@end
