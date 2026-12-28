// MLBleMouse.m -- CoreBluetooth central support and programmatic pairing
// agent for BLE HID mice on Apple TV 3 (iOS 8.4).
#import <Foundation/Foundation.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import "MLBleMouse.h"
#import "MLClassicBt.h"
#import "MLLog.h"

// Private CoreBluetooth pairing API (iOS 8). The Apple TV app process carries
// com.apple.BTServer.programmaticPairing, which lets it register a pairing agent.
@interface CBPairingAgent : NSObject
- (void)setDelegate:(id)delegate;
- (void)pairPeer:(id)peer;
- (BOOL)isPeerPaired:(id)peer;
- (void)respondToPairingRequest:(id)peer type:(int)type accept:(BOOL)accept data:(id)data;
- (void)unpairPeer:(id)peer;
@end

@interface CBCentralManager (MLPrivatePairing)
- (CBPairingAgent *)sharedPairingAgent;
@end

@interface MLBlePairingManager () <CBCentralManagerDelegate, CBPeripheralDelegate, MLClassicBtDelegate>
@end

// Which classic (BR/EDR) devices belong in a mouse pairing overlay.
static BOOL ml_bt_keep_classic(NSDictionary *d) {
    int major = [d[@"major"] intValue];
    unsigned minor = [d[@"minor"] unsignedIntValue];
    NSString *nm = [[d[@"name"] lowercaseString] copy];
    BOOL namedHID = [nm rangeOfString:@"mouse"].location != NSNotFound ||
                    [nm rangeOfString:@"trackpad"].location != NSNotFound ||
                    [nm rangeOfString:@"keyboard"].location != NSNotFound ||
                    [nm rangeOfString:@"pointing"].location != NSNotFound ||
                    [nm rangeOfString:@"xbox"].location != NSNotFound ||
                    [nm rangeOfString:@"controller"].location != NSNotFound ||
                    [nm rangeOfString:@"gamepad"].location != NSNotFound ||
                    [nm rangeOfString:@"joystick"].location != NSNotFound ||
                    [nm rangeOfString:@"dualshock"].location != NSNotFound ||
                    [nm rangeOfString:@"playstation"].location != NSNotFound;
    [nm release];
    // CoD major 5 is peripheral; the top two minor-class bits identify
    // keyboard/pointing devices (keyboard 0x40, pointing 0x80, combo 0xc0).
    BOOL peripheralHID = (major == 5 && (minor & 0xc0) != 0);
    BOOL peripheralGamepad = (major == 5 && (minor & 0x30) == 0x20);
    return namedHID || peripheralHID || peripheralGamepad;
}

@implementation MLBlePairingManager {
    CBCentralManager *_central;
    CBPairingAgent *_pairingAgent;
    NSMutableDictionary *_devices;   // id -> {peripheral, name, rssi, hid, paired}
    NSMutableDictionary *_logged;    // id -> last logged name/hid key
    CBPeripheral *_target;
    NSString *_targetID;
    NSString *_targetName;
    BOOL _pairingMode;
    BOOL _scanning;
    BOOL _connecting;
    BOOL _pairingStarted;
    BOOL _pairDone;
    BOOL _refreshScheduled;
    BOOL _loggedIgnoredUnnamed;
    NSTimer *_timeoutTimer;
    int _sessionGen;
    // Classic pairing target ("classic:aa:bb:..." id, its name, in progress).
    BOOL _classicTargeting;
}

@synthesize delegate = _delegate;

+ (MLBlePairingManager *)shared {
    static MLBlePairingManager *sManager = nil;
    if (!sManager) sManager = [[MLBlePairingManager alloc] init];
    return sManager;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _devices = [[NSMutableDictionary alloc] init];
    _logged = [[NSMutableDictionary alloc] init];
    _central = [[CBCentralManager alloc] initWithDelegate:self
                                                   queue:dispatch_get_main_queue()
                                                 options:nil];
    ml_log(@"ble: central created %p initial state=%d", _central, (int)[_central state]);
    // Classic (BR/EDR) side: attach early so the BluetoothManager's BTServer
    // XPC link is already up by the time the overlay opens.
    [[MLClassicBt shared] attach];
    [[MLClassicBt shared] setDelegate:self];
    return self;
}

- (BOOL)isBluetoothReady {
    return _central && [_central state] == CBCentralManagerStatePoweredOn;
}

static NSString *ml_ble_uuid(CBCharacteristic *ch) {
    return [[ch UUID] UUIDString];
}

static const char *ml_ble_state_name(CBCentralManagerState st) {
    switch (st) {
        case CBCentralManagerStateUnknown: return "unknown";
        case CBCentralManagerStateResetting: return "resetting";
        case CBCentralManagerStateUnsupported: return "unsupported";
        case CBCentralManagerStateUnauthorized: return "unauthorized";
        case CBCentralManagerStatePoweredOff: return "poweredoff";
        case CBCentralManagerStatePoweredOn: return "poweredon";
        default: return "?";
    }
}

static NSString *ml_hex(NSData *data) {
    if (!data) return @"(nil)";
    const uint8_t *b = [data bytes];
    NSUInteger n = [data length];
    if (n > 64) n = 64;
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2 + 4];
    for (NSUInteger i = 0; i < n; i++) [s appendFormat:@"%02x", b[i]];
    if ([data length] > 64) [s appendString:@"..."];
    return s;
}

static BOOL ml_uuid_is_hid(CBUUID *uuid) {
    NSString *s = [[uuid UUIDString] uppercaseString];
    return [s isEqualToString:@"1812"] ||
           [s isEqualToString:@"00001812-0000-1000-8000-00805F9B34FB"];
}

- (void)notifyStatus:(NSString *)text kind:(MLBleStatusKind)kind {
    id<MLBlePairingDelegate> d = _delegate;
    if (d && [d respondsToSelector:@selector(blePairingStatusText:kind:)]) {
        [d blePairingStatusText:text kind:kind];
    }
}

- (void)cancelTimeout {
    if (_timeoutTimer) {
        [_timeoutTimer invalidate];
        [_timeoutTimer release];
        _timeoutTimer = nil;
    }
}

- (void)scheduleTimeout:(NSTimeInterval)seconds {
    [self cancelTimeout];
    _timeoutTimer = [[NSTimer scheduledTimerWithTimeInterval:seconds
                                                       target:self
                                                     selector:@selector(pairingTimeout:)
                                                     userInfo:nil
                                                      repeats:NO] retain];
}

- (void)stopScan {
    if (_central && [_central state] == CBCentralManagerStatePoweredOn) {
        [_central stopScan];
    }
    _scanning = NO;
}

- (void)startScan {
    if (!_pairingMode || _connecting || _pairDone) return;
    if (!_central || [_central state] != CBCentralManagerStatePoweredOn) return;
    [self stopScan];
    NSDictionary *opts = @{ CBCentralManagerScanOptionAllowDuplicatesKey: @YES };
    [_central scanForPeripheralsWithServices:nil options:opts];
    _scanning = YES;
    ml_log(@"ble: scan started (pairing mode)");
}

- (void)clearTarget {
    if (_classicTargeting) {
        [[MLClassicBt shared] cancelPairing];
        _classicTargeting = NO;
    }
    if (_target) {
        CBPeripheral *p = _target;
        [p setDelegate:nil];
        if (_central && [_central state] == CBCentralManagerStatePoweredOn) {
            [_central cancelPeripheralConnection:p];
        }
        [_target release];
        _target = nil;
    }
    [_targetID release];
    _targetID = nil;
    [_targetName release];
    _targetName = nil;
    _connecting = NO;
    _pairingStarted = NO;
}

- (void)setupPairingAgentIfNeeded {
    if (_pairingAgent || !_central || [_central state] != CBCentralManagerStatePoweredOn) return;
    CBPairingAgent *agent = [_central sharedPairingAgent];
    if (!agent) {
        ml_log(@"ble: sharedPairingAgent unavailable");
        return;
    }
    _pairingAgent = [agent retain];
    [_pairingAgent setDelegate:self];
    ml_log(@"ble: pairing agent=%@ delegate set", _pairingAgent);
}

- (NSArray *)sortedDeviceList {
    NSArray *all = [_devices allValues];
    return [all sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        NSDictionary *da = (NSDictionary *)a;
        NSDictionary *db = (NSDictionary *)b;
        int ha = [da[@"hid"] boolValue] ? 0 : 1;
        int hb = [db[@"hid"] boolValue] ? 0 : 1;
        if (ha != hb) return ha < hb ? NSOrderedAscending : NSOrderedDescending;
        int pa = [da[@"paired"] boolValue] ? 0 : 1;
        int pb = [db[@"paired"] boolValue] ? 0 : 1;
        if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult r = [da[@"name"] caseInsensitiveCompare:db[@"name"]];
        if (r != NSOrderedSame) return r;
        return [da[@"id"] compare:db[@"id"]];
    }];
}

- (void)publishDevices {
    _refreshScheduled = NO;
    if (!_pairingMode) return;
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in [self sortedDeviceList]) {
        [out addObject:@{
            @"id": d[@"id"] ?: @"",
            @"name": d[@"name"] ?: @"(unknown)",
            @"rssi": d[@"rssi"] ?: @127,
            @"hid": d[@"hid"] ?: @NO,
            @"paired": d[@"paired"] ?: @NO,
            @"connected": d[@"connected"] ?: @NO,
            @"classic": d[@"classic"] ?: @NO
        }];
    }
    id<MLBlePairingDelegate> d = _delegate;
    if (d && [d respondsToSelector:@selector(blePairingDidUpdateDevices:)]) {
        [d blePairingDidUpdateDevices:[[out copy] autorelease]];
    }
}

- (void)schedulePublishDevices {
    if (_refreshScheduled) return;
    _refreshScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self publishDevices];
    });
}

// Seed the row list with devices that do not advertise: bonded classic
// devices (BluetoothManager "pairedDevices") and BLE peripherals currently
// connected to the system (e.g. the bonded Razer, whose LE HID link is owned
// by BTLEServer, not our core).
- (void)seedKnownDevices {
    MLClassicBt *bt = [MLClassicBt shared];
    [bt attach];
    NSArray *pd = [bt pairedDevicesInfo];
    for (NSDictionary *d in pd) {
        if (ml_bt_keep_classic(d)) [self mergeClassicDevice:d];
    }
    ml_log(@"seed: paired devices=%lu", (unsigned long)pd.count);
    if ([_central state] == CBCentralManagerStatePoweredOn) {
        ml_log(@"seed: conns check start");
        id conns = nil;
        // Ask CoreBluetooth for peripherals connected to the system's HID
        // service. An empty array returns no matches on this iOS runtime.
        NSArray *hidServices = @[[CBUUID UUIDWithString:@"1812"]];
        if ([_central respondsToSelector:@selector(retrieveConnectedPeripheralsWithServices:)]) {
            ml_log(@"seed: retrieving system-connected HID peripherals");
            conns = [_central performSelector:@selector(retrieveConnectedPeripheralsWithServices:)
                                    withObject:hidServices];
        } else {
            ml_log(@"seed: retrieveConnectedPeripheralsWithServices: missing");
        }
        ml_log(@"seed: conns=%@", conns);
        if (![conns isKindOfClass:[NSArray class]]) conns = nil;
        for (CBPeripheral *p in (conns ?: [NSArray array])) {
            if (![p isKindOfClass:[CBPeripheral class]]) continue;
            NSString *ident = [[p identifier] UUIDString];
            if ([_devices objectForKey:ident]) continue;
            NSString *nm = [p name];
            NSString *tail = [ident length] >= 4
                    ? [ident substringFromIndex:[ident length] - 4]
                    : ident;
            NSString *disp = nm.length ? nm : [NSString stringWithFormat:@"BLE %@", tail];
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            d[@"id"] = ident;
            d[@"peripheral"] = p;
            d[@"name"] = disp;
            d[@"hid"] = @YES;
            d[@"paired"] = @YES;
            d[@"bound"] = @YES;
            d[@"rssi"] = @127;
            [_devices setObject:d forKey:ident];
            ml_log(@"ble: seeded connected BLE peripheral %s", [disp UTF8String]);
        }
    }
    ml_log(@"seed: done, devices=%lu", (unsigned long)[_devices count]);
    [self schedulePublishDevices];
}

// Merge a classic device info dict (MLClassicBt) into the row list.
- (void)mergeClassicDevice:(NSDictionary *)info {
    NSString *addr = [info objectForKey:@"address"];
    if (!addr.length) return;
    NSString *key = [NSString stringWithFormat:@"classic:%@", addr];
    NSMutableDictionary *row = [_devices objectForKey:key];
    BOOL isNew = (row == nil);
    if (!row) {
        row = [NSMutableDictionary dictionary];
        row[@"id"] = key;
        row[@"classic"] = @YES;
        [_devices setObject:row forKey:key];
    }
    NSString *nm = [info objectForKey:@"name"];
    if (nm.length == 0) {
        nm = [NSString stringWithFormat:@"BT %@",
              [addr length] >= 5
              ? [addr substringFromIndex:[addr length] - 5] : addr];
    }
    row[@"address"] = addr;
    row[@"name"] = nm;
    row[@"hid"] = @YES;
    row[@"rssi"] = @127;
    row[@"paired"] = [info objectForKey:@"paired"] ?: @NO;
    row[@"connected"] = [info objectForKey:@"connected"] ?: @NO;
    if (isNew) {
        ml_log(@"bt: row added %s name='%s' paired=%d",
               [key UTF8String], [nm UTF8String],
               (int)[[info objectForKey:@"paired"] boolValue]);
    }
    [self schedulePublishDevices];
}

- (void)startPairingMode {
    int gen = ++_sessionGen;
    (void)gen;
    [self cancelTimeout];
    [self stopScan];
    [self clearTarget];
    _pairingMode = YES;
    _pairDone = NO;
    [_devices removeAllObjects];
    [_logged removeAllObjects];
    _loggedIgnoredUnnamed = NO;
    [self publishDevices];

    MLClassicBt *bt = [MLClassicBt shared];
    [bt attach];
    ml_log(@"ui: startPairingMode bt attached");
    [bt startScan];
    ml_log(@"ui: startPairingMode bt scan started");
    [self seedKnownDevices];
    ml_log(@"ui: startPairingMode seed done");

    if (![self isBluetoothReady]) {
        [self notifyStatus:@"Waiting for Bluetooth (LE)" kind:MLBleStatusInfo];
        return;
    }
    [self notifyStatus:@"Scanning for Bluetooth devices...\nPut your mouse or gamepad in pairing mode."
                   kind:MLBleStatusInfo];
    [self startScan];
}

- (void)stopPairingMode {
    _sessionGen++;
    [self cancelTimeout];
    [self stopScan];
    [self clearTarget];
    [[MLClassicBt shared] stopScan];
    _pairingMode = NO;
    _pairDone = NO;
    [_devices removeAllObjects];
    [_logged removeAllObjects];
    _refreshScheduled = NO;
}

- (void)rescan {
    if (!_pairingMode) return;
    _sessionGen++;
    [self cancelTimeout];
    [self stopScan];
    [self clearTarget];
    _pairDone = NO;
    [_devices removeAllObjects];
    [_logged removeAllObjects];
    _loggedIgnoredUnnamed = NO;
    [self publishDevices];
    MLClassicBt *bt = [MLClassicBt shared];
    [bt attach];
    [bt startScan];
    [self seedKnownDevices];
    if (![self isBluetoothReady]) {
        [self notifyStatus:@"Waiting for Bluetooth (LE)" kind:MLBleStatusInfo];
        return;
    }
    [self notifyStatus:@"Scanning for Bluetooth devices...\nPut your mouse or gamepad in pairing mode."
                   kind:MLBleStatusInfo];
    [self startScan];
}

- (void)pairDeviceWithIdentifier:(NSString *)identifier {
    if (!_pairingMode || !identifier) return;
    if (_connecting || _pairingStarted) {
        ml_log(@"ble: pair ignored, already busy (connecting=%d pairing=%d)",
               (int)_connecting, (int)_pairingStarted);
        return;
    }
    NSDictionary *dev = [_devices objectForKey:identifier];
    if (!dev) {
        ml_log(@"ble: pair requested for unknown id=%@", identifier);
        return;
    }

    // Seeded row: bonded and connected at system level, not advertising.
    // The HID link already exists (BTServer/BTLEServer owns it).
    if ([dev objectForKey:@"bound"]) {
        _sessionGen++;
        [self cancelTimeout];
        [self stopScan];
        [self clearTarget];
        [_targetID release];
        _targetID = [identifier copy];
        [_targetName release];
        _targetName = [dev[@"name"] copy];
        [self markTargetPaired:YES];
        ml_log(@"bt: '%s' already bound and connected",
               [(_targetName ?: @"Device") UTF8String]);
        [self notifyStatus:[NSString stringWithFormat:@"%@ is already paired and connected.",
                                     _targetName ?: @"Device"]
                        kind:MLBleStatusSuccess];
        return;
    }

    // Classic (BR/EDR) row. Already bonded and linked? Nothing to do.
    if ([identifier hasPrefix:@"classic:"] &&
        [dev[@"paired"] boolValue] && [dev[@"connected"] boolValue]) {
        _sessionGen++;
        [self cancelTimeout];
        [self stopScan];
        [self clearTarget];
        [_targetID release];
        _targetID = [identifier copy];
        [_targetName release];
        _targetName = [dev[@"name"] copy];
        [self markTargetPaired:YES];
        ml_log(@"bt: %s already paired and linked", [identifier UTF8String]);
        [self notifyStatus:[NSString stringWithFormat:@"%@ is already paired and connected.",
                                     (_targetName ?: @"Device")]
                        kind:MLBleStatusSuccess];
        return;
    }
    if ([identifier hasPrefix:@"classic:"]) {
        _sessionGen++;
        [self cancelTimeout];
        [self stopScan];
        [self clearTarget];
        _classicTargeting = YES;
        [_targetID release];
        _targetID = [identifier copy];
        [_targetName release];
        _targetName = [dev[@"name"] copy];
        _pairingStarted = YES;
        [self scheduleTimeout:30.0];
        NSString *cn2 = dev[@"name"];
        ml_log(@"bt: pairing classic %s ('%s')", [identifier UTF8String],
               [(cn2 ?: @"(unnamed)") UTF8String]);
        [self notifyStatus:[NSString stringWithFormat:@"Pairing with %@...\nIf it asks for a PIN, 0000 is sent automatically.",
                                     _targetName]
                        kind:MLBleStatusInfo];
        [[MLClassicBt shared] startPairingDevice:dev];
        return;
    }

    CBPeripheral *peripheral = dev[@"peripheral"];
    if (!peripheral) {
        ml_log(@"ble: pair requested for unknown id=%@", identifier);
        return;
    }
    _sessionGen++;
    [self cancelTimeout];
    [self stopScan];
    [self clearTarget];

    _target = [peripheral retain];
    _targetID = [identifier copy];
    _targetName = [(dev[@"name"] ?: @"mouse") copy];
    [_target setDelegate:self];
    _connecting = YES;
    _pairDone = NO;
    [self scheduleTimeout:20.0];
    [self notifyStatus:[NSString stringWithFormat:@"Connecting to %@...", _targetName]
                   kind:MLBleStatusInfo];
    ml_log(@"ble: connecting to %@ id=%@ name='%@'", _targetName, _targetID,
           [_target name] ?: @"");
    [_central connectPeripheral:_target options:nil];
}

- (BOOL)forgetDeviceWithIdentifier:(NSString *)identifier {
    if (!_pairingMode || !identifier.length) return NO;
    NSMutableDictionary *dev = [_devices objectForKey:identifier];
    if (!dev || ![dev[@"paired"] boolValue]) {
        [self notifyStatus:@"This device is not paired." kind:MLBleStatusError];
        return NO;
    }

    NSString *name = dev[@"name"] ?: @"device";
    BOOL requested = NO;
    if ([identifier hasPrefix:@"classic:"]) {
        NSString *address = dev[@"address"];
        requested = [[MLClassicBt shared] unpairDeviceWithAddress:address];
    } else {
        id peer = dev[@"peripheral"];
        if (peer && [_pairingAgent respondsToSelector:@selector(unpairPeer:)]) {
            [_pairingAgent unpairPeer:peer];
            requested = YES;
            ml_log(@"ble: requested unpair for %@", identifier);
        }
    }

    if (!requested) {
        ml_log(@"bt: forget request failed for %@", identifier);
        [self notifyStatus:[NSString stringWithFormat:@"Could not forget %@.", name]
                       kind:MLBleStatusError];
        return NO;
    }

    dev[@"paired"] = @NO;
    [self schedulePublishDevices];
    [self notifyStatus:[NSString stringWithFormat:@"Forgot %@.", name]
                   kind:MLBleStatusInfo];
    return YES;
}

- (void)pairingTimeout:(NSTimer *)timer {
    (void)timer;
    [_timeoutTimer release];
    _timeoutTimer = nil;
    if (!_pairingMode || _pairDone) return;
    NSString *msg = _pairingStarted
        ? [NSString stringWithFormat:@"Pairing with %@ timed out", _targetName ?: @"mouse"]
        : [NSString stringWithFormat:@"Could not reach %@", _targetName ?: @"mouse"];
    [self failTargetWithMessage:msg];
}

- (void)failTargetWithMessage:(NSString *)message {
    ml_log(@"ble: %@", message);
    [self cancelTimeout];
    [self clearTarget];
    if (!_pairingMode) return;
    [self notifyStatus:message kind:MLBleStatusError];
    int gen = _sessionGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!self->_pairingMode || self->_sessionGen != gen) return;
        if (self->_connecting || self->_pairingStarted || self->_pairDone) return;
        [self startScan];
    });
}

- (BOOL)isTargetPeer:(id)peer {
    if (!_target || !peer) return NO;
    if (peer == _target) return YES;
    if ([peer respondsToSelector:@selector(identifier)]) {
        id uuid = [peer identifier];
        if ([uuid respondsToSelector:@selector(UUIDString)]) {
            return [[uuid UUIDString] isEqualToString:_targetID];
        }
    }
    return NO;
}

- (void)markTargetPaired:(BOOL)paired {
    if (!_targetID) return;
    NSMutableDictionary *d = [_devices objectForKey:_targetID];
    if (!d) return;
    BOOL old = [d[@"paired"] boolValue];
    d[@"paired"] = @(paired);
    if (old != paired) [self schedulePublishDevices];
}

// ---- CBCentralManagerDelegate -------------------------------------------------

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    CBCentralManagerState st = [central state];
    ml_log(@"ble: central state=%d (%s)", (int)st, ml_ble_state_name(st));
    if (st == CBCentralManagerStatePoweredOn) {
        [self setupPairingAgentIfNeeded];
        if (_pairingMode) {
            if (!_connecting && !_pairDone) {
                if (!_scanning) {
                    [self notifyStatus:@"Scanning for Bluetooth devices... Put your mouse or gamepad in pairing mode."
                                   kind:MLBleStatusInfo];
                }
                [self startScan];
            }
        }
    } else if (st == CBCentralManagerStatePoweredOff || st == CBCentralManagerStateResetting) {
        _scanning = NO;
        [self cancelTimeout];
        [self clearTarget];
        if (_pairingMode) {
            [self notifyStatus:@"Bluetooth is unavailable" kind:MLBleStatusError];
        }
    }
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary *)advertisementData RSSI:(NSNumber *)RSSI {
    if (!_pairingMode || _connecting || _pairingStarted) return;
    NSNumber *connectable = [advertisementData objectForKey:CBAdvertisementDataIsConnectable];
    if (connectable && ![connectable boolValue]) return;

    NSString *ident = [[peripheral identifier] UUIDString] ?: @"?";
    NSString *advName = [advertisementData objectForKey:CBAdvertisementDataLocalNameKey];
    NSString *pname = [peripheral name];
    NSString *rawName = (advName.length ? advName : pname) ?: @"";

    BOOL hid = NO;
    NSArray *svcs = [advertisementData objectForKey:CBAdvertisementDataServiceUUIDsKey];
    for (CBUUID *u in svcs) {
        if (ml_uuid_is_hid(u)) { hid = YES; break; }
    }
    if (!hid) {
        NSArray *overflow = [advertisementData objectForKey:CBAdvertisementDataOverflowServiceUUIDsKey];
        for (CBUUID *u in overflow) {
            if (ml_uuid_is_hid(u)) { hid = YES; break; }
        }
    }

    if (!hid && rawName.length == 0) {
        if (!_loggedIgnoredUnnamed) {
            _loggedIgnoredUnnamed = YES;
            ml_log(@"ble: scan active, ignoring unnamed non-HID peripheral id=%@ rssi=%@",
                   ident, RSSI);
        }
        return;
    }

    NSMutableDictionary *d = [_devices objectForKey:ident];
    BOOL isNew = (d == nil);
    if (!d) {
        d = [NSMutableDictionary dictionary];
        d[@"id"] = ident;
        d[@"peripheral"] = peripheral;
        [_devices setObject:d forKey:ident];
    } else {
        d[@"peripheral"] = peripheral;
    }

    NSString *oldRaw = d[@"rawName"];
    if (rawName.length > 0) d[@"rawName"] = rawName;
    else rawName = oldRaw ?: @"";

    NSString *displayName = rawName;
    if (displayName.length == 0) {
        // Unnamed HID peripheral: give it a stable short label.
        NSString *tail = [ident length] >= 4 ? [ident substringFromIndex:[ident length] - 4] : ident;
        displayName = [NSString stringWithFormat:@"HID Device %@", tail];
    }
    d[@"name"] = displayName;
    d[@"hid"] = @(hid);
    d[@"rssi"] = (RSSI ?: @127);

    BOOL paired = NO;
    if (_pairingAgent) paired = [_pairingAgent isPeerPaired:peripheral];
    d[@"paired"] = @(paired);

    NSString *logKey = [NSString stringWithFormat:@"%@|%d|%d", displayName, (int)hid, (int)paired];
    if (isNew || ![logKey isEqualToString:_logged[ident] ?: @""]) {
        _logged[ident] = logKey;
        ml_log(@"ble: found id=%@ name='%@' rssi=%@ hid=%d paired=%d svcs=%@ adv=%@",
               ident, displayName, RSSI, (int)hid, (int)paired,
               [advertisementData objectForKey:CBAdvertisementDataServiceUUIDsKey],
               advertisementData);
    }
    [self schedulePublishDevices];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    if (peripheral != _target) {
        ml_log(@"ble: connected unexpected peer %@", [[peripheral identifier] UUIDString]);
        [central cancelPeripheralConnection:peripheral];
        return;
    }
    _connecting = NO;
    ml_log(@"ble: connected %@ name='%@'", [[peripheral identifier] UUIDString],
           [peripheral name] ?: @"");

    BOOL alreadyPaired = _pairingAgent ? [_pairingAgent isPeerPaired:peripheral] : NO;
    if (_pairingAgent && !alreadyPaired) {
        _pairingStarted = YES;
        [self scheduleTimeout:20.0];
        [self notifyStatus:[NSString stringWithFormat:@"Pairing with %@...", _targetName]
                       kind:MLBleStatusInfo];
        ml_log(@"ble: initiating programmatic pairing");
        [_pairingAgent pairPeer:peripheral];
    } else if (alreadyPaired) {
        _pairDone = YES;
        _pairingStarted = NO;
        [self cancelTimeout];
        [self markTargetPaired:YES];
        ml_log(@"ble: peer already paired=1");
        [self notifyStatus:[NSString stringWithFormat:@"%@ is already paired.", _targetName]
                       kind:MLBleStatusSuccess];
        int gen = ++_sessionGen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self->_sessionGen != gen) return;
            ml_log(@"ble: releasing app connection after paired check");
            [self clearTarget];
        });
    } else {
        // Pairing agent unavailable: just leave the connection up and report.
        ml_log(@"ble: pairing agent unavailable");
        [self notifyStatus:@"Bluetooth pairing agent unavailable"
                       kind:MLBleStatusError];
    }
    [peripheral discoverServices:nil];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    if (peripheral != _target) return;
    ml_log(@"ble: connect failed %@ err=%@", [[peripheral identifier] UUIDString], error);
    NSString *msg = [NSString stringWithFormat:@"Could not connect to %@", _targetName ?: @"mouse"];
    [self failTargetWithMessage:msg];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    if (peripheral != _target) return;
    ml_log(@"ble: disconnected %@ err=%@", [[peripheral identifier] UUIDString], error);
    if (_pairDone) {
        // Successful pairing already reported; just drop our app-side handle.
        [self clearTarget];
        return;
    }
    if (_pairingStarted || _connecting) {
        NSString *msg = [NSString stringWithFormat:@"%@ disconnected during pairing", _targetName ?: @"mouse"];
        [self failTargetWithMessage:msg];
    } else {
        [self clearTarget];
    }
}

// ---- CBPairingAgent delegate callbacks ---------------------------------------

- (void)pairingAgent:(id)agent peerDidRequestPairing:(id)peer type:(int)type passkey:(id)passkey {
    ml_log(@"ble: pairing request type=%d passkey=%@ peer=%@", type, passkey ?: @"(none)", peer);
    if (!_pairingMode) {
        ml_log(@"ble: declining pairing request outside pairing mode");
        [agent respondToPairingRequest:peer type:type accept:NO data:@{}];
        return;
    }
    NSDictionary *data = passkey ? @{ @"kCBMsgArgPairingPasskey": passkey } : @{};
    [agent respondToPairingRequest:peer type:type accept:YES data:data];
    ml_log(@"ble: pairing request accepted");
    if (_pairingMode) {
        [self notifyStatus:[NSString stringWithFormat:@"Pairing with %@...", _targetName ?: @"mouse"]
                       kind:MLBleStatusInfo];
    }
}

- (void)pairingAgent:(id)agent peerDidCompletePairing:(id)peer {
    ml_log(@"ble: pairing completed peer=%@", peer);
    if (!_pairingMode) return;
    if (![self isTargetPeer:peer]) {
        // Could be a stale callback from a cancelled attempt; ignore.
        ml_log(@"ble: ignoring pairing completion for non-target peer");
        return;
    }
    _pairDone = YES;
    _connecting = NO;
    _pairingStarted = NO;
    [self cancelTimeout];
    [self markTargetPaired:YES];
    [self notifyStatus:[NSString stringWithFormat:@"Paired with %@! You can use the mouse now.",
                                                   _targetName ?: @"mouse"]
                   kind:MLBleStatusSuccess];
    int gen = ++_sessionGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self->_sessionGen != gen) return;
        ml_log(@"ble: releasing app connection after pairing");
        [self clearTarget];
    });
}

- (void)pairingAgent:(id)agent peerDidFailToCompletePairing:(id)peer error:(id)error {
    ml_log(@"ble: pairing failed peer=%@ error=%@", peer, error);
    if (!_pairingMode) return;
    if (![self isTargetPeer:peer]) return;
    _pairingStarted = NO;
    NSString *msg = [NSString stringWithFormat:@"Pairing with %@ failed", _targetName ?: @"mouse"];
    [self failTargetWithMessage:msg];
}

- (void)pairingAgent:(id)agent peerDidUnpair:(id)peer {
    ml_log(@"ble: peer unpaired %@", peer);
    if (!_pairingMode) return;
    NSString *ident = nil;
    if ([peer respondsToSelector:@selector(identifier)]) {
        id uuid = [peer identifier];
        if ([uuid respondsToSelector:@selector(UUIDString)]) {
            ident = [uuid UUIDString];
        }
    }
    if (ident.length) {
        NSMutableDictionary *d = [_devices objectForKey:ident];
        if (d) {
            d[@"paired"] = @NO;
            [self schedulePublishDevices];
        }
    }
}

// ---- MLClassicBtDelegate -------------------------------------------------------

- (void)classicBtStatus:(NSString *)text {
    ml_log(@"bt: %@", text);
}

- (void)classicBtDiscoveredDevice:(NSDictionary *)info {
    if (!_pairingMode) return;
    NSString *addr = [info objectForKey:@"address"] ?: @"";
    NSString *cnm = [info objectForKey:@"name"];
    if (!ml_bt_keep_classic(info)) {
        NSString *key = [NSString stringWithFormat:@"blk:%@", addr];
        if (![_logged objectForKey:key]) {
            [_logged setObject:@YES forKey:key];
            ml_log(@"bt: ignoring classic device '%s' mm=%d major=%d type=%d cod=0x%x",
                   [(cnm ?: @"") UTF8String],
                   (int)[[info objectForKey:@"mm"] intValue],
                   (int)[[info objectForKey:@"major"] intValue],
                   (int)[[info objectForKey:@"type"] intValue],
                   (unsigned)[[info objectForKey:@"cod"] unsignedLongValue]);
        }
        return;
    }
    [self mergeClassicDevice:info];
}

- (void)classicBtDeviceUpdated:(NSDictionary *)info {
    if (!_pairingMode) return;
    if (![self->_devices objectForKey:
          [NSString stringWithFormat:@"classic:%@", [info objectForKey:@"address"] ?: @""]]) {
        if (!ml_bt_keep_classic(info)) return;
    }
    [self mergeClassicDevice:info];
}

- (void)classicBtPinText:(NSString *)pin {
    if (!_pairingMode || !_classicTargeting) return;
    ml_log(@"bt: pin text received: %@", pin);
    [self notifyStatus:[NSString stringWithFormat:@"PIN to display/type: %@   (confirm on the device)", pin]
                   kind:MLBleStatusInfo];
}

- (void)classicBtPairingPINRequest:(NSDictionary *)info {
    if (!_pairingMode || !_classicTargeting) return;
    [self notifyStatus:@"PIN requested. Trying 0000 automatically.\nIf it fails, read the code on the mouse and retry."
                       kind:MLBleStatusInfo];
    int gen = _sessionGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!self->_pairingMode || self->_sessionGen != gen) return;
        if (!self->_classicTargeting) return;
        [[MLClassicBt shared] submitPIN:@"0000"];
    });
}

- (void)classicBtPassKeyDisplay:(NSDictionary *)info {
    if (!_pairingMode || !_classicTargeting) return;
    [self notifyStatus:@"Pairing: the device may display a code - confirm it there."
                       kind:MLBleStatusInfo];
}

- (void)classicBtSSPNumericCompare:(NSDictionary *)info {
    if (!_classicTargeting) return;
    [self notifyStatus:@"Approving pairing (numeric comparison)..." kind:MLBleStatusInfo];
    [[MLClassicBt shared] acceptSSP:nil];
}

- (void)classicBtSSPUserConfirmation:(NSDictionary *)info {
    if (!_classicTargeting) return;
    [self notifyStatus:@"Approving pairing..." kind:MLBleStatusInfo];
    [[MLClassicBt shared] acceptSSP:nil];
}

- (void)classicBtPairingSucceeded:(NSDictionary *)info {
    if (!_pairingMode) return;
    [self cancelTimeout];
    _pairingStarted = NO;
    NSString *addr = [info objectForKey:@"address"] ?: @"";
    BOOL isTarget = (addr.length > 0 && [_targetID hasPrefix:@"classic:"] &&
                     [[_targetID substringFromIndex:8] isEqualToString:addr]);
    [self mergeClassicDevice:info];
    NSString *nm = [info objectForKey:@"name"];
    if (!nm.length) nm = _targetName;
    _classicTargeting = NO;
    ml_log(@"bt: pairing succeeded '%s' (target=%d)", [(nm ?: @"") UTF8String], (int)isTarget);
    [self startScan]; // resume the LE part of the list; classic scan stays on
    if (isTarget) {
        [self notifyStatus:[NSString stringWithFormat:@"Paired with %@.", nm]
                        kind:MLBleStatusSuccess];
    } else {
        [self notifyStatus:[NSString stringWithFormat:@"%@ paired on its own (unrequested).", nm]
                        kind:MLBleStatusInfo];
    }
    [self clearTarget];
}

- (void)classicBtPairingFailed:(NSDictionary *)info {
    if (!_pairingMode || !_classicTargeting) return;
    [self failTargetWithMessage:
         [NSString stringWithFormat:@"Pairing with %@ failed. Re-enter pairing mode on the mouse and retry.",
                                       _targetName ?: @"mouse"]];
}

- (void)classicBtConnectionFailed:(NSDictionary *)info {
    if (!_pairingMode || !_classicTargeting) return;
    [self failTargetWithMessage:
         [NSString stringWithFormat:@"Could not reach %@. Put it in pairing mode and retry.",
                                       _targetName ?: @"mouse"]];
}

- (void)classicBtConnected:(NSDictionary *)info {
    if (!_pairingMode) return;
    ml_log(@"bt: classic linked %s", [[info objectForKey:@"address"] UTF8String] ?: "?");
    [self mergeClassicDevice:info];
    // Already-bonded target: no pairing exchange happens, linking IS success.
    if (_classicTargeting && [_targetID hasPrefix:@"classic:"]) {
        NSString *addr = [info objectForKey:@"address"] ?: @"";
        if ([_targetID isEqualToString:[NSString stringWithFormat:@"classic:%@", addr]] &&
            [[info objectForKey:@"paired"] boolValue]) {
            [self classicBtPairingSucceeded:info];
        }
    }
}

- (void)classicBtDeviceRemoved:(NSDictionary *)info {
    if (!_pairingMode) return;
    NSString *key = [NSString stringWithFormat:@"classic:%@",
                     [info objectForKey:@"address"] ?: @""];
    NSMutableDictionary *row = [_devices objectForKey:key];
    if (row) {
        ml_log(@"bt: device %@ removed", [info objectForKey:@"address"]);
        row[@"paired"] = @NO;
        row[@"connected"] = @NO;
        [self schedulePublishDevices];
    }
}

// ---- CBPeripheralDelegate ----------------------------------------------------

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (peripheral != _target) return;
    ml_log(@"ble: services error=%@ count=%d", error, (int)[[peripheral services] count]);
    for (CBService *svc in [peripheral services]) {
        ml_log(@"ble: service %@", [[svc UUID] UUIDString]);
        [peripheral discoverCharacteristics:nil forService:svc];
        [peripheral discoverIncludedServices:nil forService:svc];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    if (peripheral != _target) return;
    ml_log(@"ble: chars svc=%@ error=%@ count=%d",
           [[service UUID] UUIDString], error, (int)[[service characteristics] count]);
    for (CBCharacteristic *ch in [service characteristics]) {
        CBCharacteristicProperties p = [ch properties];
        ml_log(@"ble: char svc=%@ uuid=%@ props=0x%x val=%@",
               [[service UUID] UUIDString], ml_ble_uuid(ch), (unsigned)p, ml_hex([ch value]));
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (peripheral != _target) return;
    ml_log(@"ble: value %@ len=%d hex=%@ err=%@",
           ml_ble_uuid(characteristic), (int)[[characteristic value] length],
           ml_hex([characteristic value]), error);
}

- (void)peripheral:(CBPeripheral *)peripheral didWriteValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (peripheral != _target) return;
    ml_log(@"ble: wrote %@ err=%@", ml_ble_uuid(characteristic), error);
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateNotificationStateForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (peripheral != _target) return;
    ml_log(@"ble: notify %@ enabled=%d err=%@", ml_ble_uuid(characteristic),
           (int)[characteristic isNotifying], error);
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverDescriptorsForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (peripheral != _target) return;
    ml_log(@"ble: descriptors %@ count=%d err=%@", ml_ble_uuid(characteristic),
           (int)[[characteristic descriptors] count], error);
}

@end

void ml_ble_mouse_install(void) {
    [MLBlePairingManager shared];
}
