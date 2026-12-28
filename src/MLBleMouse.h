// MLBleMouse.h -- Bluetooth device discovery, pairing, and forgetting helpers.
#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, MLBleStatusKind) {
    MLBleStatusInfo = 0,
    MLBleStatusSuccess = 1,
    MLBleStatusError = 2
};

@class MLBlePairingManager;

@protocol MLBlePairingDelegate <NSObject>
@optional
// Array of dictionaries with keys: id, name, rssi, hid, paired.
- (void)blePairingDidUpdateDevices:(NSArray *)devices;
- (void)blePairingStatusText:(NSString *)text kind:(MLBleStatusKind)kind;
@end

@interface MLBlePairingManager : NSObject
@property (nonatomic, assign) id<MLBlePairingDelegate> delegate;

+ (MLBlePairingManager *)shared;
- (BOOL)isBluetoothReady;
- (void)startPairingMode;
- (void)stopPairingMode;
- (void)rescan;
- (void)pairDeviceWithIdentifier:(NSString *)identifier;
- (BOOL)forgetDeviceWithIdentifier:(NSString *)identifier;
@end

// Creates the process-wide CBCentralManager and registers the programmatic
// pairing agent required on Apple TV 3.
void ml_ble_mouse_install(void);
