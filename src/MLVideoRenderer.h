#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import "Limelight.h"

// Hardware H.264 decoder/renderer backed by AVSampleBufferDisplayLayer.
@interface MLVideoRenderer : NSObject
- (id)initWithParentLayer:(CALayer *)parentLayer bounds:(CGRect)bounds;
- (void)setParentLayer:(CALayer *)parentLayer bounds:(CGRect)bounds;
- (void)setRefreshRate:(int)fps;
- (void)removeLayer;
+ (void)getCallbacks:(PDECODER_RENDERER_CALLBACKS)callbacks;
@end
