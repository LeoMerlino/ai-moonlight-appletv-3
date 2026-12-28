// MLClassicBt.h -- BR/EDR (classic Bluetooth) discovery and pairing on
// Apple TV 3 (iOS 8.4), using the private BluetoothManager framework.
//
// Everything goes through the ObjC runtime (no SDK linkage): AppleTV.app is
// already linked against the framework and carries the BT Server
// entitlements, so the shared BluetoothManager instance attaches to BTServer
// even from this appliance process (same trick SettingsBluetoothController
// uses for the system Bluetooth settings screen).

#import <Foundation/Foundation.h>

@class MLClassicBt;

// Device dictionaries (all values NSString) carry:
//   address   "aa:bb:cc:dd:ee:ff" (lowercase)
//   name      discovered/SDP name, may be empty
//   major     CoD major class 0..31 (6 = limited rate, 7 = computer...)
//   minor     4-bit CoD minor class
//   mm        6-bit CoD class of major (2 = mouse pointing)
//   type      framework "type" property (phone devices were 12 in tests)
//   paired    "0"/"1"
//   connected "0"/"1"
@protocol MLClassicBtDelegate <NSObject>
@optional
- (void)classicBtStatus:(NSString *)text;
- (void)classicBtDiscoveredDevice:(NSDictionary *)device;
- (void)classicBtDeviceUpdated:(NSDictionary *)device;
// A numeric PIN found in the pairing notification body (display-PIN flow).
- (void)classicBtPinText:(NSString *)pin;
- (void)classicBtPairingPINRequest:(NSDictionary *)device;
- (void)classicBtPassKeyDisplay:(NSDictionary *)device;
- (void)classicBtSSPNumericCompare:(NSDictionary *)device;
- (void)classicBtSSPUserConfirmation:(NSDictionary *)device;
- (void)classicBtPairingSucceeded:(NSDictionary *)device;
- (void)classicBtPairingFailed:(NSDictionary *)device;
- (void)classicBtConnected:(NSDictionary *)device;
- (void)classicBtConnectionFailed:(NSDictionary *)device;
- (void)classicBtDeviceRemoved:(NSDictionary *)device;
@end

@interface MLClassicBt : NSObject
@property (nonatomic, assign) id<MLClassicBtDelegate> delegate;

+ (MLClassicBt *)shared;
// dlopen + sharedInstance + observers. Idempotent, safe at launch.
- (BOOL)attach;
- (BOOL)isAttached;
// Scan for connectable classic devices (finds mice held in pairing mode).
- (void)startScan;
- (void)stopScan;
// Pair + connect the given device dict (needs "address").
- (void)startPairingDevice:(NSDictionary *)device;
- (void)cancelPairing;
// Submit a numeric PIN for the pairing that is currently in progress.
- (void)submitPIN:(NSString *)pin;
// Approve an SSP (numeric comparison / user confirmation) request.
- (void)acceptSSP:(NSString *)addr;
// Currently bonded (paired) classic devices, as dicts (may be nil if
// the framework is not attached yet).
- (NSArray *)pairedDevicesInfo;
// Remove the saved bond for a classic device.
- (BOOL)unpairDeviceWithAddress:(NSString *)address;
@end