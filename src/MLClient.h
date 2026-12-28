#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

@class MLClient;

@protocol MLClientDelegate <NSObject>
- (void)client:(MLClient *)client status:(NSString *)text;
- (void)client:(MLClient *)client showPIN:(NSString *)pin;
- (void)clientHidePIN:(MLClient *)client;
- (void)client:(MLClient *)client didUpdateApps:(NSArray *)apps paired:(BOOL)paired;
- (void)clientStreamDidStart:(MLClient *)client;
- (void)client:(MLClient *)client streamDidEnd:(NSString *)reason;
@end

@interface MLClient : NSObject
@property (nonatomic, assign) id<MLClientDelegate> delegate;

- (id)initWithDelegate:(id<MLClientDelegate>)delegate;
- (void)refresh;
- (void)pair;
- (void)cancelPairing;
- (void)launchApp:(NSDictionary *)app;
- (void)stopStreaming;

- (NSString *)host;
- (NSString *)defaultAppName;
- (void)setHost:(NSString *)host;
- (int)videoWidth;
- (int)videoHeight;
- (int)videoFps;
- (int)videoBitrate;
- (void)setVideoWidth:(int)width height:(int)height;
- (void)setVideoFps:(int)fps;
- (void)setVideoBitrate:(int)bitrate;
- (BOOL)isStreaming;
- (void)setVideoParentLayer:(CALayer *)layer bounds:(CGRect)bounds;
- (void)sendKeyCode:(short)vk modifiers:(char)modifiers down:(BOOL)down;
- (void)sendMouseMoveDX:(int)dx dy:(int)dy;
- (void)sendMouseButton:(int)button down:(BOOL)down;
- (void)sendScroll:(int)clicks;
// Generic Bluetooth HID gamepad input captured by the system HID event tap.
- (void)sendGamepadEventType:(int)type buttonMask:(int)buttonMask
                buttonNumber:(int)buttonNumber x:(float)x y:(float)y z:(float)z;
@end
