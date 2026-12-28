#import <UIKit/UIKit.h>

@interface MLRootView : UIView
- (void)didAppear;
- (void)willDisappear;
- (void)refresh;
// Returns YES if the action was consumed by the client UI. Menu returns NO
// when not streaming so the appliance controller can exit the app.
- (BOOL)handleRemoteAction:(int)action value:(int)value;
- (BOOL)isStreaming;
- (void)disconnectStream;
- (void)showBlePairing;
- (void)closeBlePairing;
- (UIImage *)snapshotImage;
@end
