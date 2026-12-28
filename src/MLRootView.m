// MLRootView.m -- Moonlight client UI: host status, app list, pairing PIN
// overlay, and remote-to-keyboard input while streaming. Video/audio output
// lives in MLVideoRenderer / MLAudioRenderer; network logic in MLClient.
#import "MLRootView.h"
#import "MLLog.h"
#import "MLClient.h"
#import "MLInput.h"
#import "MLBleMouse.h"
#import "Limelight.h"
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <math.h>

#define ML_ACTION_UP       3
#define ML_ACTION_DOWN     4
#define ML_ACTION_LEFT     6
#define ML_ACTION_RIGHT    7
#define ML_ACTION_SELECT   5
#define ML_ACTION_PLAY     16
#define ML_ACTION_MENU     1
#define ML_ACTION_MENU_HOLD 2
#define ML_ACTION_SELECT_HOLD 22
#define ML_ACTION_FORWARD  18
#define ML_ACTION_REWIND   19
#define ML_ACTION_UP_ALT   65676
#define ML_ACTION_DOWN_ALT 65677
#define ML_ACTION_LEFT_ALT 65675
#define ML_ACTION_RIGHT_ALT 65674
#define ML_ACTION_SELECT_ALT 65673
#define ML_ACTION_PLAY_ALT 786608
#define ML_ACTION_MENU_ALT 65670
#define ML_ACTION_MENU_HOLD_ALT 786496
#define ML_ACTION_SELECT_HOLD_ALT 65668
#define ML_ACTION_FORWARD_ALT 786611
#define ML_ACTION_REWIND_ALT 786612

// HID usage values from the remote action codes above (for convenient decoding).
#define ML_ACTION_SELECT_EXTRA 10
#define ML_ACTION_SELECT_EXTRA2 786637
#define ML_ACTION_PLAY_EXTRA 15
#define ML_ACTION_FORWARD_EXTRA 9
#define ML_ACTION_REWIND_EXTRA 8
#define ML_ACTION_SELECT_HOLD_EXTRA1 23
#define ML_ACTION_SELECT_HOLD_EXTRA2 24

#define VK_LEFT    0x25
#define VK_UP      0x26
#define VK_RIGHT   0x27
#define VK_DOWN    0x28
#define VK_RETURN  0x0D
#define VK_SPACE   0x20
#define VK_PRIOR   0x21
#define VK_NEXT    0x22

@interface MLRootView () <MLClientDelegate, MLBlePairingDelegate>
- (void)buildUI;
- (void)updateMenu;
- (void)showPINOverlay:(NSString *)pin;
- (void)hidePINOverlay;
- (void)streamDidStart;
- (void)streamDidEndWithReason:(NSString *)reason;
- (void)sendRemoteKey:(short)vk modifiers:(char)mods pressed:(BOOL)pressed;
- (NSInteger)tileCount;
- (NSInteger)itemCount;
- (void)showHostEditor;
- (void)closeHostEditor;
- (void)updateHostEditor;
- (void)activateHostKey:(NSInteger)idx;
- (void)showSettings;
- (void)closeSettings;
- (void)updateSettings;
- (void)adjustSettingsRow:(NSInteger)row direction:(NSInteger)dir;
- (void)showBlePairing;
- (void)closeBlePairing;
- (void)updateBlePairing;
- (void)cancelBleForgetConfirmation;
- (void)updateMouseTimer;
- (void)mouseTick:(NSTimer *)timer;
- (void)showStreamHint:(NSString *)text seconds:(double)sec;
- (void)toggleMouseMode;
- (void)selectHoldTimerFired:(NSTimer *)timer;
- (void)cancelSelectHoldTimer;
- (void)handleSelectPress;
- (void)handleSelectRelease;
- (void)cancelExitChord;
- (void)handleStreamRemoteAction:(int)action;
- (void)exitHoldTimerFired:(NSTimer *)timer;
@end

static BOOL ml_action_is_menu(int action) {
    return action == ML_ACTION_MENU || action == ML_ACTION_MENU_ALT;
}
static BOOL ml_action_is_menu_hold(int action) {
    return action == ML_ACTION_MENU_HOLD || action == ML_ACTION_MENU_HOLD_ALT;
}
static BOOL ml_action_is_play(int action) {
    // 10 is the physical remote's Play/Pause action on Apple TV 3.
    return action == ML_ACTION_PLAY || action == ML_ACTION_PLAY_ALT ||
           action == ML_ACTION_PLAY_EXTRA || action == 10;
}

@implementation MLRootView {
    MLClient *_client;
    UIView *_menuView;
    UILabel *_header;
    UILabel *_statusLabel;
    UILabel *_hintLabel;
    NSMutableArray *_tiles;     // grid tile container views
    UIView *_emptyTile;        // shown when no apps / not paired
    UIView *_pinView;
    UILabel *_pinLabel;
    UILabel *_streamHint;

    // Host editor overlay (on-screen keyboard, remote-navigable).
    UIView *_hostView;
    UILabel *_hostFieldLabel;
    UILabel *_hostHintLabel;
    NSArray *_hostKeys;
    NSMutableArray *_kbLabels;
    NSMutableString *_hostInput;
    NSInteger _hostSelectedKey;
    BOOL _hostEditing;

    // Settings overlay (host, resolution, frame rate, bitrate).
    UIView *_settingsView;
    NSMutableArray *_settingsRows;
    UILabel *_settingsHintLabel;
    NSInteger _settingsSelected;
    BOOL _settingsEditing;

    // Bluetooth device pairing/management overlay.
    UIView *_bleView;
    UILabel *_bleStatusLabel;
    NSMutableArray *_bleRows;
    NSMutableArray *_bleNameLabels;
    NSMutableArray *_bleDetailLabels;
    UILabel *_bleHintLabel;
    NSArray *_bleDevices;
    NSInteger _bleSelected;
    BOOL _bleOpen;
    int _bleCloseGen;
    NSString *_bleForgetConfirmID;
    int _bleForgetConfirmGen;

    // Streaming input modes.
    BOOL _mouseMode;
    BOOL _selectDown;
    NSInteger _holdDx;
    NSInteger _holdDy;
    NSTimer *_mouseTimer;
    NSTimer *_selectHoldTimer;
    BOOL _selectHoldHandled;
    int _streamHintGen;

    // Remote exit gesture: hold Menu for 3 seconds while streaming.
    NSTimer *_exitHoldTimer;
    NSTimeInterval _exitMenuAt;

    NSArray *_apps;          // retained copy of app dictionaries
    BOOL _paired;
    BOOL _streaming;
    BOOL _pinVisible;
    NSInteger _selected;
    NSInteger _gridColumns;
    NSInteger _gridRows;
    NSInteger _firstVisibleIndex;
}

static UIFont *ml_font(CGFloat size, BOOL bold) {
    UIFont *f = [UIFont fontWithName:(bold ? @"HelveticaNeue-Bold" : @"HelveticaNeue") size:size];
    if (!f) f = [UIFont fontWithName:@"AvenirNext-Regular" size:size];
    if (!f) f = [UIFont systemFontOfSize:size];
    return f;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    if (NSClassFromString(@"BRWindow")) self.layer.geometryFlipped = YES;
    self.backgroundColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:1];
    self.clipsToBounds = YES;
    _apps = [[NSArray alloc] init];
    _selected = 0;
    _gridColumns = 4;
    _gridRows = 3;
    _firstVisibleIndex = 0;

    [self buildUI];

    _client = [[MLClient alloc] initWithDelegate:self];
    [_client setVideoParentLayer:self.layer bounds:self.bounds];
    [self updateMenu];
    ml_log(@"MLRootView init bounds=%@", NSStringFromCGRect(frame));
    return self;
}

- (void)dealloc {
    [_mouseTimer invalidate];
    [_mouseTimer release];
    _mouseTimer = nil;
    [_selectHoldTimer invalidate];
    [_selectHoldTimer release];
    _selectHoldTimer = nil;
    [_exitHoldTimer invalidate];
    [_exitHoldTimer release];
    _exitHoldTimer = nil;
    if (_client.delegate == self) _client.delegate = nil;
    [_client stopStreaming];
    [_client release];
    [_apps release];
    [_tiles release];
    [_emptyTile release];
    [_hostKeys release];
    [_kbLabels release];
    [_hostInput release];
    [_settingsRows release];
    [_bleRows release];
    [_bleNameLabels release];
    [_bleDetailLabels release];
    [_bleDevices release];
    [_bleForgetConfirmID release];
    if ([MLBlePairingManager shared].delegate == self) {
        [MLBlePairingManager shared].delegate = nil;
    }
    [super dealloc];
}

- (void)buildUI {
    CGRect b = self.bounds;
    CGFloat w = b.size.width;
    CGFloat h = b.size.height;
    CGFloat s = h / 720.0;
    if (s <= 0) s = 1.0;

    _menuView = [[UIView alloc] initWithFrame:b];
    _menuView.backgroundColor = [UIColor clearColor];
    [self addSubview:_menuView];

    _header = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, w, 64 * s)];
    _header.backgroundColor = [UIColor colorWithRed:0.07 green:0.22 blue:0.50 alpha:1];
    _header.text = @"MOONLIGHT";
    _header.textColor = [UIColor whiteColor];
    _header.font = ml_font(30 * s, YES);
    _header.textAlignment = NSTextAlignmentCenter;
    [_menuView addSubview:_header];

    _statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 64 * s, w, 40 * s)];
    _statusLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    _statusLabel.text = @"Starting...";
    _statusLabel.textColor = [UIColor colorWithRed:0.85 green:0.92 blue:1.0 alpha:1];
    _statusLabel.font = ml_font(19 * s, NO);
    _statusLabel.textAlignment = NSTextAlignmentCenter;
    _statusLabel.numberOfLines = 2;
    [_menuView addSubview:_statusLabel];

    CGFloat hintH = 50 * s;
    CGFloat gridTop = 120 * s;
    CGFloat gridBottomMargin = hintH + 18 * s;
    CGFloat gridW = w - 120 * s;
    CGFloat gridH = h - gridTop - gridBottomMargin;

    NSInteger cols = _gridColumns;
    NSInteger rows = _gridRows;
    CGFloat gapX = 24 * s;
    CGFloat gapY = 26 * s;
    CGFloat tileW = (gridW - gapX * (cols - 1)) / cols;
    CGFloat tileH = (gridH - gapY * (rows - 1)) / rows;
    CGFloat iconH = tileH - 46 * s;
    if (iconH < tileH * 0.5) iconH = tileH * 0.5;

    _tiles = [[NSMutableArray alloc] initWithCapacity:(NSUInteger)(cols * rows)];
    for (NSInteger r = 0; r < rows; r++) {
        for (NSInteger c = 0; c < cols; c++) {
            CGFloat x = 60 * s + c * (tileW + gapX);
            CGFloat y = gridTop + r * (tileH + gapY);

            UIView *tile = [[UIView alloc] initWithFrame:CGRectMake(x, y, tileW, tileH)];
            tile.hidden = YES;

            // Icon box: a rounded square with a letter (first char of name).
            UILabel *icon = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, tileW, iconH)];
            icon.font = ml_font(46 * s, YES);
            icon.textColor = [UIColor whiteColor];
            icon.textAlignment = NSTextAlignmentCenter;
            icon.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
            icon.layer.cornerRadius = 10 * s;
            icon.clipsToBounds = YES;
            [tile addSubview:icon];
            [icon release];

            // Name label below the icon.
            UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(0, iconH + 8 * s, tileW, 38 * s)];
            name.font = ml_font(19 * s, NO);
            name.textColor = [UIColor whiteColor];
            name.textAlignment = NSTextAlignmentCenter;
            name.backgroundColor = [UIColor clearColor];
            name.numberOfLines = 2;
            [tile addSubview:name];
            [name release];

            [_menuView addSubview:tile];
            [_tiles addObject:tile];
            [tile release];
        }
    }

    // Placeholder tile used when there is nothing to show.
    _emptyTile = [[UIView alloc] initWithFrame:CGRectMake(60 * s, gridTop, w - 120 * s, tileH)];
    _emptyTile.hidden = YES;
    UILabel *emptyIcon = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, _emptyTile.bounds.size.width, iconH)];
    emptyIcon.font = ml_font(46 * s, YES);
    emptyIcon.textColor = [UIColor colorWithWhite:0.65 alpha:1];
    emptyIcon.textAlignment = NSTextAlignmentCenter;
    emptyIcon.backgroundColor = [UIColor colorWithWhite:1 alpha:0.04];
    emptyIcon.layer.cornerRadius = 10 * s;
    emptyIcon.clipsToBounds = YES;
    emptyIcon.text = @"i";
    [_emptyTile addSubview:emptyIcon];
    [emptyIcon release];
    UILabel *emptyName = [[UILabel alloc] initWithFrame:CGRectMake(0, iconH + 8 * s, _emptyTile.bounds.size.width, 38 * s)];
    emptyName.font = ml_font(19 * s, NO);
    emptyName.textColor = [UIColor colorWithWhite:0.65 alpha:1];
    emptyName.textAlignment = NSTextAlignmentCenter;
    emptyName.backgroundColor = [UIColor clearColor];
    emptyName.text = @"Loading...";
    [_emptyTile addSubview:emptyName];
    [emptyName release];
    [_menuView addSubview:_emptyTile];

    _hintLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, h - hintH, w, hintH)];
    _hintLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    _hintLabel.textColor = [UIColor colorWithRed:0.78 green:0.84 blue:0.92 alpha:1];
    _hintLabel.font = ml_font(17 * s, NO);
    _hintLabel.textAlignment = NSTextAlignmentCenter;
    [_menuView addSubview:_hintLabel];

    // Small transient hint shown over the video while streaming.
    _streamHint = [[UILabel alloc] initWithFrame:CGRectMake(20 * s, 18 * s, w - 40 * s, 34 * s)];
    _streamHint.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    _streamHint.text = @"Streaming";
    _streamHint.textAlignment = NSTextAlignmentCenter;
    _streamHint.textColor = [UIColor whiteColor];
    _streamHint.font = ml_font(16 * s, NO);
    _streamHint.hidden = YES;
    [self addSubview:_streamHint];

    // Pairing PIN overlay covers the whole view.
    _pinView = [[UIView alloc] initWithFrame:b];
    _pinView.backgroundColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:0.98];
    _pinView.hidden = YES;

    UILabel *pinTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, h * 0.16, w, 44 * s)];
    pinTitle.backgroundColor = [UIColor clearColor];
    pinTitle.text = @"PAIRING WITH HOST";
    pinTitle.textColor = [UIColor colorWithRed:0.65 green:0.80 blue:1.0 alpha:1];
    pinTitle.font = ml_font(24 * s, YES);
    pinTitle.textAlignment = NSTextAlignmentCenter;
    [_pinView addSubview:pinTitle];
    [pinTitle release];

    _pinLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, h * 0.25, w, 130 * s)];
    _pinLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
    _pinLabel.text = @"----";
    _pinLabel.textColor = [UIColor whiteColor];
    _pinLabel.font = ml_font(92 * s, YES);
    _pinLabel.textAlignment = NSTextAlignmentCenter;
    [_pinView addSubview:_pinLabel];

    UILabel *pinInstr = [[UILabel alloc] initWithFrame:CGRectMake(60 * s, h * 0.48, w - 120 * s, 90 * s)];
    pinInstr.backgroundColor = [UIColor clearColor];
    pinInstr.text = @"Enter this PIN on your PC in the GameStream pairing dialog,\nor approve it in the Sunshine web interface.";
    pinInstr.textColor = [UIColor colorWithWhite:0.9 alpha:1];
    pinInstr.font = ml_font(21 * s, NO);
    pinInstr.textAlignment = NSTextAlignmentCenter;
    pinInstr.numberOfLines = 2;
    [_pinView addSubview:pinInstr];
    [pinInstr release];

    UILabel *pinWait = [[UILabel alloc] initWithFrame:CGRectMake(0, h * 0.62, w, 40 * s)];
    pinWait.backgroundColor = [UIColor clearColor];
    pinWait.text = @"Waiting for the host to accept the PIN...";
    pinWait.textColor = [UIColor colorWithWhite:0.65 alpha:1];
    pinWait.font = ml_font(18 * s, NO);
    pinWait.textAlignment = NSTextAlignmentCenter;
    [_pinView addSubview:pinWait];
    [pinWait release];

    [self addSubview:_pinView];

    // Settings overlay: list of adjustable values.
    _settingsView = [[UIView alloc] initWithFrame:b];
    _settingsView.backgroundColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:0.99];
    _settingsView.hidden = YES;

    UILabel *settingsTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, 16 * s, w, 50 * s)];
    settingsTitle.backgroundColor = [UIColor clearColor];
    settingsTitle.text = @"SETTINGS";
    settingsTitle.textColor = [UIColor colorWithRed:0.65 green:0.80 blue:1.0 alpha:1];
    settingsTitle.font = ml_font(28 * s, YES);
    settingsTitle.textAlignment = NSTextAlignmentCenter;
    [_settingsView addSubview:settingsTitle];
    [settingsTitle release];

    NSArray *rowNames = @[ @"Host", @"Resolution", @"Frame Rate", @"Bitrate", @"Done" ];
    _settingsRows = [[NSMutableArray alloc] initWithCapacity:rowNames.count];
    CGFloat rowX = 110 * s;
    CGFloat rowW = w - 220 * s;
    CGFloat rowH = 76 * s;
    CGFloat rowGap = 14 * s;
    CGFloat rowTop = 96 * s;
    for (NSUInteger i = 0; i < rowNames.count; i++) {
        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(rowX, rowTop + i * (rowH + rowGap), rowW, rowH)];
        row.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
        row.layer.cornerRadius = 8 * s;
        row.clipsToBounds = YES;

        UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(24 * s, 0, rowW * 0.42f, rowH)];
        name.backgroundColor = [UIColor clearColor];
        name.text = rowNames[i];
        name.textColor = [UIColor whiteColor];
        name.font = ml_font(24 * s, NO);
        name.textAlignment = NSTextAlignmentLeft;
        [row addSubview:name];
        [name release];

        UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(rowW * 0.42f, 0, rowW * 0.58f - 24 * s, rowH)];
        value.backgroundColor = [UIColor clearColor];
        value.text = @"";
        value.textColor = [UIColor colorWithRed:0.85 green:0.92 blue:1.0 alpha:1];
        value.font = ml_font(24 * s, NO);
        value.textAlignment = NSTextAlignmentRight;
        value.tag = 2;
        [row addSubview:value];
        [value release];

        [_settingsView addSubview:row];
        [_settingsRows addObject:row];
        [row release];
    }

    _settingsHintLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, h - 52 * s, w, 52 * s)];
    _settingsHintLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    _settingsHintLabel.text = @"Up/Down: choose   -   Left/Right: change   -   Select: edit   -   Menu: back";
    _settingsHintLabel.textColor = [UIColor colorWithRed:0.78 green:0.84 blue:0.92 alpha:1];
    _settingsHintLabel.font = ml_font(17 * s, NO);
    _settingsHintLabel.textAlignment = NSTextAlignmentCenter;
    [_settingsView addSubview:_settingsHintLabel];

    [self addSubview:_settingsView];

    // Bluetooth device pairing/management overlay.
    _bleView = [[UIView alloc] initWithFrame:b];
    _bleView.backgroundColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:0.99];
    _bleView.hidden = YES;

    UILabel *bleTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, 16 * s, w, 50 * s)];
    bleTitle.backgroundColor = [UIColor clearColor];
    bleTitle.text = @"BLUETOOTH DEVICES";
    bleTitle.textColor = [UIColor colorWithRed:0.65 green:0.80 blue:1.0 alpha:1];
    bleTitle.font = ml_font(28 * s, YES);
    bleTitle.textAlignment = NSTextAlignmentCenter;
    [_bleView addSubview:bleTitle];
    [bleTitle release];

    _bleStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(80 * s, 76 * s, w - 160 * s, 62 * s)];
    _bleStatusLabel.backgroundColor = [UIColor colorWithWhite:1 alpha:0.06];
    _bleStatusLabel.layer.cornerRadius = 8 * s;
    _bleStatusLabel.clipsToBounds = YES;
    _bleStatusLabel.text = @"Put a Bluetooth device in pairing mode...";
    _bleStatusLabel.textColor = [UIColor whiteColor];
    _bleStatusLabel.font = ml_font(21 * s, NO);
    _bleStatusLabel.textAlignment = NSTextAlignmentCenter;
    _bleStatusLabel.numberOfLines = 2;
    [_bleView addSubview:_bleStatusLabel];

    _bleRows = [[NSMutableArray alloc] initWithCapacity:6];
    _bleNameLabels = [[NSMutableArray alloc] initWithCapacity:6];
    _bleDetailLabels = [[NSMutableArray alloc] initWithCapacity:6];
    CGFloat bleX = 100 * s;
    CGFloat bleW = w - 200 * s;
    CGFloat bleRowH = 70 * s;
    CGFloat bleGap = 10 * s;
    CGFloat bleTop = 152 * s;
    for (NSInteger i = 0; i < 6; i++) {
        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(bleX, bleTop + i * (bleRowH + bleGap), bleW, bleRowH)];
        row.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
        row.layer.cornerRadius = 8 * s;
        row.clipsToBounds = YES;

        UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(22 * s, 0, bleW * 0.58f, bleRowH)];
        name.backgroundColor = [UIColor clearColor];
        name.textColor = [UIColor whiteColor];
        name.font = ml_font(23 * s, NO);
        name.textAlignment = NSTextAlignmentLeft;
        name.lineBreakMode = NSLineBreakByTruncatingTail;
        [row addSubview:name];
        [name release];

        UILabel *detail = [[UILabel alloc] initWithFrame:CGRectMake(bleW * 0.58f, 0, bleW * 0.42f - 22 * s, bleRowH)];
        detail.backgroundColor = [UIColor clearColor];
        detail.textColor = [UIColor colorWithRed:0.78 green:0.86 blue:0.98 alpha:1];
        detail.font = ml_font(18 * s, NO);
        detail.textAlignment = NSTextAlignmentRight;
        detail.lineBreakMode = NSLineBreakByTruncatingTail;
        [row addSubview:detail];
        [detail release];

        [_bleView addSubview:row];
        [_bleRows addObject:row];
        [_bleNameLabels addObject:name];
        [_bleDetailLabels addObject:detail];
        [row release];
    }

    _bleHintLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, h - 52 * s, w, 52 * s)];
    _bleHintLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    _bleHintLabel.text = @"Up/Down: choose   -   Select: pair/connect   -   Left: forget   -   Play: rescan   -   Menu: back";
    _bleHintLabel.textColor = [UIColor colorWithRed:0.78 green:0.84 blue:0.92 alpha:1];
    _bleHintLabel.font = ml_font(17 * s, NO);
    _bleHintLabel.textAlignment = NSTextAlignmentCenter;
    [_bleView addSubview:_bleHintLabel];

    [self addSubview:_bleView];

    // Host editor overlay: text field + remote-navigable on-screen keyboard.
    _hostKeys = [@[ @"1",@"2",@"3",@"4",@"5",@"6",@"7",
                    @"8",@"9",@"0",@".",@"-",@"a",@"b",
                    @"c",@"d",@"e",@"f",@"g",@"h",@"i",
                    @"j",@"k",@"l",@"m",@"n",@"o",@"p",
                    @"q",@"r",@"s",@"t",@"u",@"v",@"w",
                    @"x",@"y",@"z",@"Del",@"Clear",@"Cancel",@"Save" ] retain];
    _hostInput = [[NSMutableString alloc] init];
    _hostSelectedKey = 39; // start on Clear

    _hostView = [[UIView alloc] initWithFrame:b];
    _hostView.backgroundColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:0.99];
    _hostView.hidden = YES;

    UILabel *hostTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, 18 * s, w, 48 * s)];
    hostTitle.backgroundColor = [UIColor clearColor];
    hostTitle.text = @"HOST / SERVER ADDRESS";
    hostTitle.textColor = [UIColor colorWithRed:0.65 green:0.80 blue:1.0 alpha:1];
    hostTitle.font = ml_font(26 * s, YES);
    hostTitle.textAlignment = NSTextAlignmentCenter;
    [_hostView addSubview:hostTitle];
    [hostTitle release];

    _hostFieldLabel = [[UILabel alloc] initWithFrame:CGRectMake(60 * s, 76 * s, w - 120 * s, 64 * s)];
    _hostFieldLabel.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    _hostFieldLabel.textColor = [UIColor whiteColor];
    _hostFieldLabel.font = ml_font(30 * s, NO);
    _hostFieldLabel.textAlignment = NSTextAlignmentCenter;
    _hostFieldLabel.layer.cornerRadius = 8 * s;
    _hostFieldLabel.clipsToBounds = YES;
    [_hostView addSubview:_hostFieldLabel];

    _hostHintLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 142 * s, w, 30 * s)];
    _hostHintLabel.backgroundColor = [UIColor clearColor];
    _hostHintLabel.text = @"Arrows: move   -   Select: type   -   Menu: cancel";
    _hostHintLabel.textColor = [UIColor colorWithWhite:0.75 alpha:1];
    _hostHintLabel.font = ml_font(16 * s, NO);
    _hostHintLabel.textAlignment = NSTextAlignmentCenter;
    [_hostView addSubview:_hostHintLabel];

    NSInteger kcols = 7;
    NSInteger krows = (NSInteger)(_hostKeys.count / (NSUInteger)kcols);
    CGFloat kbX = 50 * s;
    CGFloat kbW = w - 100 * s;
    CGFloat kbTop = 182 * s;
    CGFloat kbH = h - kbTop - 36 * s;
    CGFloat kgX = 10 * s;
    CGFloat kgY = 10 * s;
    CGFloat keyW = (kbW - kgX * (kcols - 1)) / kcols;
    CGFloat keyH = (kbH - kgY * (krows - 1)) / krows;
    _kbLabels = [[NSMutableArray alloc] initWithCapacity:_hostKeys.count];
    for (NSInteger i = 0; i < (NSInteger)_hostKeys.count; i++) {
        NSInteger r = i / kcols;
        NSInteger c = i % kcols;
        UILabel *key = [[UILabel alloc] initWithFrame:CGRectMake(kbX + c * (keyW + kgX),
                                                                 kbTop + r * (keyH + kgY),
                                                                 keyW, keyH)];
        key.font = ml_font(22 * s, NO);
        key.textColor = [UIColor whiteColor];
        key.textAlignment = NSTextAlignmentCenter;
        key.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
        key.layer.cornerRadius = 6 * s;
        key.clipsToBounds = YES;
        key.text = _hostKeys[(NSUInteger)i];
        [_hostView addSubview:key];
        [_kbLabels addObject:key];
        [key release];
    }

    [self addSubview:_hostView];
}

- (NSInteger)tileCount {
    NSInteger n = _gridColumns * _gridRows;
    return n > 0 ? n : 1;
}

// Scroll the grid so that the selected tile is visible.
- (void)ensureSelectedVisible {
    NSInteger tilesPerPage = [self tileCount];
    if (tilesPerPage <= 0) return;
    NSInteger page = _selected / tilesPerPage;
    _firstVisibleIndex = page * tilesPerPage;
}

- (NSInteger)itemCount {
    NSInteger appCount = _paired ? (NSInteger)_apps.count : 0;
    // When paired: apps + Host + Bluetooth Devices + Settings.
    // When unpaired: Pair host + Host + Bluetooth Devices + Settings.
    return appCount + (_paired ? 3 : 4);
}

- (void)updateMenu {
    NSInteger appCount = _paired ? (NSInteger)_apps.count : 0;
    NSInteger hostIdx = _paired ? appCount : 1;
    NSInteger btIdx = hostIdx + 1;
    NSInteger settingsIdx = hostIdx + 2;
    NSInteger count = [self itemCount];
    NSInteger tiles = [self tileCount];

    if (_selected < 0) _selected = 0;
    if (_selected >= count) _selected = count - 1;
    if (_selected < 0) _selected = 0;
    [self ensureSelectedVisible];
    _emptyTile.hidden = YES;

    for (NSInteger i = 0; i < tiles; i++) {
        UIView *tile = _tiles[(NSUInteger)i];
        UILabel *icon = (UILabel *)[tile.subviews objectAtIndex:0];
        UILabel *name = (UILabel *)[tile.subviews objectAtIndex:1];
        NSInteger idx = _firstVisibleIndex + i;
        if (idx < count) {
            NSString *tileName = @"";
            NSString *tileIcon = @"";
            if (_paired && idx < appCount) {
                NSDictionary *app = _apps[(NSUInteger)idx];
                tileName = app[@"name"] ?: @"(unnamed)";
                tileIcon = tileName.length ? [tileName substringToIndex:1] : @"?";
            } else if (!_paired && idx == 0) {
                tileName = @"Pair with host";
                tileIcon = @"P";
            } else if (idx == hostIdx) {
                tileName = @"Change Host";
                tileIcon = @"H";
            } else if (idx == btIdx) {
                tileName = @"Bluetooth Devices";
                tileIcon = @"B";
            } else {
                tileName = @"Settings";
                tileIcon = @"S";
            }
            BOOL sel = (idx == _selected);
            tile.hidden = NO;
            name.text = tileName;
            icon.text = tileIcon;
            icon.backgroundColor = sel ? [UIColor colorWithRed:0.12 green:0.45 blue:0.92 alpha:0.95]
                                       : [UIColor colorWithWhite:1 alpha:0.10];
            icon.textColor = [UIColor whiteColor];
        } else {
            tile.hidden = YES;
        }
    }

    if (!_paired) {
        if (_selected == hostIdx) _hintLabel.text = @"Arrows: move   -   Select: change host   -   Menu: exit";
        else if (_selected == btIdx) _hintLabel.text = @"Arrows: move   -   Select: pair Bluetooth device   -   Menu: exit";
        else if (_selected == settingsIdx) _hintLabel.text = @"Arrows: move   -   Select: open settings   -   Menu: exit";
        else _hintLabel.text = @"Arrows: move   -   Select: pair with host   -   Menu: exit";
    } else if (appCount == 0) {
        _hintLabel.text = @"Arrows: move   -   Select: open   -   Play: refresh   -   Menu: exit";
    } else if (_selected == hostIdx) {
        _hintLabel.text = @"Arrows: move   -   Select: change host   -   Play: refresh   -   Menu: exit";
    } else if (_selected == btIdx) {
        _hintLabel.text = @"Arrows: move   -   Select: pair Bluetooth device   -   Play: refresh   -   Menu: exit";
    } else if (_selected == settingsIdx) {
        _hintLabel.text = @"Arrows: move   -   Select: open settings   -   Play: refresh   -   Menu: exit";
    } else {
        _hintLabel.text = [NSString stringWithFormat:@"Arrows: move   -   Select: launch   -   Play: refresh   -   Menu: exit   (%ld/%ld)",
                           (long)(_selected + 1), (long)appCount];
    }
    NSString *h = _client.host;
    _header.text = h.length ? [NSString stringWithFormat:@"MOONLIGHT  -  %@", h] : @"MOONLIGHT";
}

// ---- Settings --------------------------------------------------------------

- (void)showSettings {
    _settingsEditing = YES;
    _settingsSelected = 0;
    _settingsView.hidden = NO;
    _settingsHintLabel.text = @"Up/Down: choose   -   Left/Right: change   -   Select: edit   -   Menu: back";
    [self updateSettings];
    ml_log(@"ui: settings opened");
}

- (void)closeSettings {
    _settingsEditing = NO;
    _settingsView.hidden = YES;
    ml_log(@"ui: settings closed");
}

- (void)updateSettings {
    if (_settingsRows.count < 5) return;
    NSString *host = _client.host;
    int w = _client.videoWidth, h = _client.videoHeight;
    int fps = _client.videoFps;
    int kbps = _client.videoBitrate;
    NSString *bitrateText = (kbps % 1000 == 0)
        ? [NSString stringWithFormat:@"%d Mbps", kbps / 1000]
        : [NSString stringWithFormat:@"%.1f Mbps", kbps / 1000.0];
    NSString *fpsText = (w >= 1920)
        ? [NSString stringWithFormat:@"%d fps (max)", fps]
        : [NSString stringWithFormat:@"%d fps", fps];

    NSArray *values = @[
        host.length ? host : @"(not set)",
        [NSString stringWithFormat:@"%dx%d", w, h],
        fpsText,
        bitrateText,
        @""
    ];
    for (NSUInteger i = 0; i < _settingsRows.count; i++) {
        UIView *row = _settingsRows[i];
        UILabel *value = (UILabel *)[row viewWithTag:2];
        value.text = (i < values.count) ? values[i] : @"";
        BOOL sel = ((NSInteger)i == _settingsSelected);
        row.backgroundColor = sel ? [UIColor colorWithRed:0.12 green:0.45 blue:0.92 alpha:0.95]
                                  : [UIColor colorWithWhite:1 alpha:0.08];
    }
}

- (void)adjustSettingsRow:(NSInteger)row direction:(NSInteger)dir {
    if (row == 1) {
        // Resolution: 720p <-> 1080p (1080p forces 30 fps in MLClient).
        int w = _client.videoWidth;
        if (dir > 0 && w < 1920) {
            [_client setVideoWidth:1920 height:1080];
        } else if (dir < 0 && w >= 1920) {
            [_client setVideoWidth:1280 height:720];
        }
    } else if (row == 2) {
        // Frame rate: 30 <-> 60, limited to 30 at 1080p.
        if (_client.videoWidth >= 1920) {
            _settingsHintLabel.text = @"1080p is limited to 30 fps on Apple TV 3";
            [self updateSettings];
            return;
        }
        int fps = _client.videoFps;
        if (dir > 0 && fps < 60) [_client setVideoFps:60];
        else if (dir < 0 && fps > 30) [_client setVideoFps:30];
    } else if (row == 3) {
        // Bitrate presets.
        const int presets[] = { 5000, 10000, 15000, 20000 };
        int count = 4;
        int cur = _client.videoBitrate;
        int best = 0;
        for (int i = 1; i < count; i++) {
            int d1 = abs(cur - presets[i]);
            int d0 = abs(cur - presets[best]);
            if (d1 < d0) best = i;
        }
        int next = best + (dir >= 0 ? 1 : -1);
        if (next < 0) next = 0;
        if (next >= count) next = count - 1;
        if (next != best || cur != presets[best]) {
            [_client setVideoBitrate:presets[next]];
        }
    }
    _settingsHintLabel.text = @"Up/Down: choose   -   Left/Right: change   -   Select: edit   -   Menu: back";
    [self updateSettings];
}

// ---- Host editor -----------------------------------------------------------

- (void)showHostEditor {
    _hostEditing = YES;
    NSString *current = _client.host ?: @"";
    [_hostInput setString:current];
    _hostSelectedKey = 39; // Clear (convenient when replacing host)
    _hostView.hidden = NO;
    _hostHintLabel.text = @"Arrows: move   -   Select: type   -   Menu: cancel";
    [self updateHostEditor];
    ml_log(@"ui: host editor opened current='%@'", current);
}

- (void)closeHostEditor {
    _hostEditing = NO;
    _hostView.hidden = YES;
    if (_settingsEditing) [self updateSettings];
    ml_log(@"ui: host editor closed");
}

- (void)updateHostEditor {
    _hostFieldLabel.text = _hostInput.length ? _hostInput : @"(enter host IP or name)";
    for (NSUInteger i = 0; i < _kbLabels.count; i++) {
        UILabel *key = _kbLabels[i];
        BOOL sel = ((NSInteger)i == _hostSelectedKey);
        key.backgroundColor = sel ? [UIColor colorWithRed:0.12 green:0.45 blue:0.92 alpha:0.95]
                                  : [UIColor colorWithWhite:1 alpha:0.10];
        key.textColor = [UIColor whiteColor];
    }
}

- (void)activateHostKey:(NSInteger)idx {
    if (idx < 0 || idx >= (NSInteger)_hostKeys.count) return;
    NSString *k = _hostKeys[(NSUInteger)idx];
    if ([k isEqualToString:@"Cancel"]) {
        [self closeHostEditor];
        return;
    }
    if ([k isEqualToString:@"Save"]) {
        NSString *h = [_hostInput stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (h.length == 0) {
            _hostHintLabel.text = @"Host cannot be empty";
            return;
        }
        ml_log(@"ui: saving host '%@'", h);
        [self closeHostEditor];
        _selected = 0;
        [_client setHost:h];
        _statusLabel.text = [NSString stringWithFormat:@"Connecting to %@...", h];
        return;
    }
    if ([k isEqualToString:@"Del"]) {
        if (_hostInput.length > 0) {
            [_hostInput deleteCharactersInRange:NSMakeRange(_hostInput.length - 1, 1)];
        }
    } else if ([k isEqualToString:@"Clear"]) {
        [_hostInput setString:@""];
    } else if (_hostInput.length < 128) {
        [_hostInput appendString:k];
    }
    [self updateHostEditor];
}

// ---- Bluetooth mouse pairing ------------------------------------------------

- (void)showBlePairing {
    _bleOpen = YES;
    _bleSelected = 0;
    [self cancelBleForgetConfirmation];
    _bleCloseGen++;
    [_bleDevices release];
    _bleDevices = nil;
    _bleView.hidden = NO;
    _bleStatusLabel.text = @"Starting Bluetooth scan...";
    _bleStatusLabel.textColor = [UIColor whiteColor];
    _bleHintLabel.text = @"Up/Down: choose   -   Select: pair/connect   -   Left: forget   -   Play: rescan   -   Menu: back";
    [self updateBlePairing];
    MLBlePairingManager *mgr = [MLBlePairingManager shared];
    mgr.delegate = self;
    [mgr startPairingMode];
    ml_log(@"ui: bluetooth pairing opened");
}

- (void)cancelBleForgetConfirmation {
    _bleForgetConfirmGen++;
    [_bleForgetConfirmID release];
    _bleForgetConfirmID = nil;
}

- (void)closeBlePairing {
    BOOL wasOpen = _bleOpen;
    [self cancelBleForgetConfirmation];
    _bleOpen = NO;
    _bleCloseGen++;
    _bleView.hidden = YES;
    MLBlePairingManager *mgr = [MLBlePairingManager shared];
    if (mgr.delegate == self) mgr.delegate = nil;
    [mgr stopPairingMode];
    [_bleDevices release];
    _bleDevices = nil;
    if (wasOpen) ml_log(@"ui: bluetooth pairing closed");
}

- (void)updateBlePairing {
    NSInteger count = (NSInteger)_bleDevices.count;
    if (count <= 0) {
        _bleSelected = 0;
    } else {
        if (_bleSelected < 0) _bleSelected = 0;
        if (_bleSelected >= count) _bleSelected = count - 1;
    }
    NSInteger rowsPerPage = (NSInteger)_bleRows.count;
    NSInteger first = 0;
    if (count > 0 && _bleSelected >= rowsPerPage) {
        first = (_bleSelected / rowsPerPage) * rowsPerPage;
        if (first + rowsPerPage > count) first = count - rowsPerPage;
        if (first < 0) first = 0;
    }
    for (NSInteger i = 0; i < rowsPerPage; i++) {
        UIView *row = _bleRows[(NSUInteger)i];
        UILabel *name = _bleNameLabels[(NSUInteger)i];
        UILabel *detail = _bleDetailLabels[(NSUInteger)i];
        NSInteger idx = first + i;
        if (idx < 0 || idx >= count) {
            row.hidden = YES;
            continue;
        }
        NSDictionary *d = _bleDevices[(NSUInteger)idx];
        row.hidden = NO;
        name.text = d[@"name"] ?: @"(unknown)";
        NSMutableArray *parts = [NSMutableArray array];
        if ([d[@"classic"] boolValue]) [parts addObject:@"Classic"];
        if ([d[@"paired"] boolValue]) [parts addObject:(NSString *)([d[@"connected"] boolValue] ? @"Linked" : @"Paired")];
        if ([d[@"hid"] boolValue]) [parts addObject:@"HID"];
        int rssi = [d[@"rssi"] intValue];
        if (rssi < 0 && rssi > -127) {
            [parts addObject:[NSString stringWithFormat:@"%d dBm", rssi]];
        }
        detail.text = [parts componentsJoinedByString:@"  -  "];
        BOOL sel = (idx == _bleSelected);
        row.backgroundColor = sel ? [UIColor colorWithRed:0.12 green:0.45 blue:0.92 alpha:0.95]
                                  : [UIColor colorWithWhite:1 alpha:0.08];
    }
}

- (void)blePairingDidUpdateDevices:(NSArray *)devices {
    if (!_bleOpen) return;
    [_bleDevices release];
    _bleDevices = devices ? [devices copy] : [[NSArray alloc] init];
    [self updateBlePairing];
}

- (void)blePairingStatusText:(NSString *)text kind:(MLBleStatusKind)kind {
    if (!_bleOpen) return;
    _bleStatusLabel.text = text ?: @"";
    if (kind == MLBleStatusSuccess) {
        _bleStatusLabel.textColor = [UIColor colorWithRed:0.55 green:1.0 blue:0.65 alpha:1];
        int gen = ++_bleCloseGen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!self->_bleOpen || self->_bleCloseGen != gen) return;
            [self closeBlePairing];
        });
    } else if (kind == MLBleStatusError) {
        _bleStatusLabel.textColor = [UIColor colorWithRed:1.0 green:0.55 blue:0.55 alpha:1];
    } else {
        _bleStatusLabel.textColor = [UIColor whiteColor];
    }
}

// ---- MLClientDelegate ------------------------------------------------------

- (void)client:(MLClient *)client status:(NSString *)text {
    (void)client;
    _statusLabel.text = text ?: @"";
    ml_log(@"ui status: %@", text ?: @"");
}

- (void)client:(MLClient *)client showPIN:(NSString *)pin {
    (void)client;
    [self showPINOverlay:pin];
}

- (void)clientHidePIN:(MLClient *)client {
    (void)client;
    [self hidePINOverlay];
}

- (void)client:(MLClient *)client didUpdateApps:(NSArray *)apps paired:(BOOL)paired {
    (void)client;
    [_apps release];
    _apps = apps ? [apps copy] : [[NSArray alloc] init];
    _paired = paired;
    NSInteger items = paired ? (NSInteger)_apps.count + 3 : 4;
    if (_selected >= items) _selected = items - 1;
    if (_selected < 0) _selected = 0;
    ml_log(@"ui apps updated: count=%lu paired=%d", (unsigned long)_apps.count, paired);
    [self updateMenu];
}

- (void)clientStreamDidStart:(MLClient *)client {
    (void)client;
    [self hidePINOverlay];
    [self streamDidStart];
}

- (void)client:(MLClient *)client streamDidEnd:(NSString *)reason {
    (void)client;
    [self streamDidEndWithReason:reason];
}

- (void)showPINOverlay:(NSString *)pin {
    _pinVisible = YES;
    _pinLabel.text = pin.length ? pin : @"----";
    _pinView.hidden = NO;
    _streamHint.hidden = YES;
    ml_log(@"ui showing pairing PIN %@", _pinLabel.text);
}

- (void)hidePINOverlay {
    if (!_pinVisible && _pinView.hidden) return;
    _pinVisible = NO;
    _pinView.hidden = YES;
}

- (void)showStreamHint:(NSString *)text seconds:(double)sec {
    _streamHint.text = text;
    _streamHint.hidden = NO;
    int gen = ++_streamHintGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_streamHintGen == gen && self->_streaming) self->_streamHint.hidden = YES;
    });
}

- (void)updateMouseTimer {
    BOOL need = _streaming && _mouseMode && (_holdDx != 0 || _holdDy != 0);
    if (need && !_mouseTimer) {
        _mouseTimer = [[NSTimer scheduledTimerWithTimeInterval:0.03
                                                       target:self
                                                     selector:@selector(mouseTick:)
                                                     userInfo:nil
                                                      repeats:YES] retain];
    } else if (!need && _mouseTimer) {
        [_mouseTimer invalidate];
        [_mouseTimer release];
        _mouseTimer = nil;
    }
}

- (void)mouseTick:(NSTimer *)timer {
    (void)timer;
    if (!_streaming || !_mouseMode) {
        [self updateMouseTimer];
        return;
    }
    if (_holdDx || _holdDy) {
        [_client sendMouseMoveDX:(int)(_holdDx * 20) dy:(int)(_holdDy * 20)];
    }
}

- (void)cancelSelectHoldTimer {
    if (_selectHoldTimer) {
        [_selectHoldTimer invalidate];
        [_selectHoldTimer release];
        _selectHoldTimer = nil;
    }
}

- (void)selectHoldTimerFired:(NSTimer *)timer {
    (void)timer;
    [_selectHoldTimer release];
    _selectHoldTimer = nil;
    if (_selectDown) {
        _selectDown = NO;
        _selectHoldHandled = YES;
        ml_log(@"ui: select held, toggling input mode");
        [self toggleMouseMode];
    }
}

- (void)handleSelectPress {
    if (_selectDown) return; // ignore repeats
    _selectDown = YES;
    _selectHoldHandled = NO;
    [self cancelSelectHoldTimer];
    _selectHoldTimer = [[NSTimer scheduledTimerWithTimeInterval:0.65
                                                        target:self
                                                      selector:@selector(selectHoldTimerFired:)
                                                      userInfo:nil
                                                       repeats:NO] retain];
}

- (void)handleSelectRelease {
    BOOL wasDown = _selectDown;
    BOOL handled = _selectHoldHandled;
    _selectDown = NO;
    _selectHoldHandled = NO;
    [self cancelSelectHoldTimer];
    if (!wasDown || handled) return;
    if (_mouseMode) {
        [_client sendMouseButton:BUTTON_LEFT down:YES];
        [_client sendMouseButton:BUTTON_LEFT down:NO];
    } else {
        [self sendRemoteKey:VK_RETURN modifiers:0 pressed:YES];
        [self sendRemoteKey:VK_RETURN modifiers:0 pressed:NO];
    }
}

- (void)toggleMouseMode {
    _mouseMode = !_mouseMode;
    _selectDown = NO;
    _selectHoldHandled = NO;
    [self cancelSelectHoldTimer];
    _holdDx = 0;
    _holdDy = 0;
    [self updateMouseTimer];
    ml_log(@"ui: input mode = %s", _mouseMode ? "mouse" : "keyboard");
    if (_mouseMode) {
        [self showStreamHint:@"Mouse mode  -  arrows move  -  Select left-click  -  Play right-click  -  hold Select for keys"
                     seconds:4.0];
    } else {
        [self showStreamHint:@"Keyboard mode  -  hold Select for mouse mode  -  hold Menu 3s: disconnect"
                     seconds:4.0];
    }
}

- (void)cancelExitChord {
    if (_exitHoldTimer) {
        [_exitHoldTimer invalidate];
        [_exitHoldTimer release];
        _exitHoldTimer = nil;
    }
    _exitMenuAt = 0;
}

- (void)scheduleExitTimer:(NSTimeInterval)delay {
    if (_exitHoldTimer) {
        [_exitHoldTimer invalidate];
        [_exitHoldTimer release];
        _exitHoldTimer = nil;
    }
    if (delay < 0.2) delay = 0.2;
    _exitHoldTimer = [[NSTimer scheduledTimerWithTimeInterval:delay
                                                       target:self
                                                     selector:@selector(exitHoldTimerFired:)
                                                     userInfo:nil
                                                      repeats:NO] retain];
}

- (void)handleStreamRemoteAction:(int)action {
    // Ignore keyboard Escape if it gets translated into a Menu action by the
    // system; Escape belongs to the remote host while streaming.
    if (MLInputIsEscapeDown()) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (ml_action_is_menu(action)) {
        _exitMenuAt = now;
        [self scheduleExitTimer:3.0];
        ml_log(@"ui: menu press timer armed (hold Menu 3s to disconnect)");
    } else if (ml_action_is_menu_hold(action)) {
        if (_exitHoldTimer && _exitMenuAt > 0) {
            // Menu press was already seen; count the full 3s from the press.
            NSTimeInterval elapsed = now - _exitMenuAt;
            [self scheduleExitTimer:3.0 - elapsed];
            ml_log(@"ui: menu hold confirmed (elapsed=%.2f)", elapsed);
        } else if (!_exitHoldTimer) {
            // Some Menu holds only report the hold action. Start a 2.2s
            // timer (the hold action arrives ~0.8s into the press).
            [self scheduleExitTimer:2.2];
            ml_log(@"ui: menu hold timer armed (hold Menu 3s to disconnect)");
        }
    }
}

- (void)exitHoldTimerFired:(NSTimer *)timer {
    (void)timer;
    [_exitHoldTimer release];
    _exitHoldTimer = nil;
    ml_log(@"ui: menu hold timer fired (streaming=%d)", _streaming ? 1 : 0);
    BOOL shouldExit = _streaming;
    _exitMenuAt = 0;
    if (shouldExit) {
        ml_log(@"ui: hold Menu exit triggered, disconnecting");
        [_client stopStreaming];
    }
}

- (void)streamDidStart {
    _streaming = YES;
    _mouseMode = NO;
    _selectDown = NO;
    _selectHoldHandled = NO;
    [self cancelSelectHoldTimer];
    [self cancelExitChord];
    _holdDx = 0;
    _holdDy = 0;
    _menuView.hidden = YES;
    _pinView.hidden = YES;
    [self updateMouseTimer];
    ml_log(@"ui streaming started");
    [self showStreamHint:@"Keyboard & mouse active  -  Ctrl+Alt+Q or hold Menu 3s: disconnect" seconds:4.0];
}

- (BOOL)isStreaming {
    return _streaming;
}

- (void)disconnectStream {
    [_client stopStreaming];
}

- (void)streamDidEndWithReason:(NSString *)reason {
    _streaming = NO;
    _mouseMode = NO;
    _selectDown = NO;
    _selectHoldHandled = NO;
    [self cancelSelectHoldTimer];
    [self cancelExitChord];
    _holdDx = 0;
    _holdDy = 0;
    [self updateMouseTimer];
    _streamHintGen++;
    _streamHint.hidden = YES;
    _menuView.hidden = NO;
    _statusLabel.text = reason.length ? reason : @"Stream ended";
    [self updateMenu];
    ml_log(@"ui streaming ended: %@", reason ?: @"");
}

// ---- Remote input ----------------------------------------------------------

- (void)sendRemoteKey:(short)vk modifiers:(char)mods pressed:(BOOL)pressed {
    [_client sendKeyCode:vk modifiers:mods down:pressed];
}

- (BOOL)handleRemoteAction:(int)action value:(int)value {
    if (value != 0 && value != 1) return YES;
    if (_streaming) {
        // Streaming uses Bluetooth HID keyboard/mouse input only. Ignore
        // all Apple TV remote actions (the system also translates some
        // keyboard keys into remote actions, which must not interfere),
        // except the explicit exit gesture: hold Menu for 3s.
        if (value == 1) [self handleStreamRemoteAction:action];
        return YES;
    }
    BOOL pressed = (value == 1);

    BOOL isMenu = (ml_action_is_menu(action) || ml_action_is_menu_hold(action));
    BOOL isMenuHold = ml_action_is_menu_hold(action);
    (void)isMenuHold;
    BOOL isUp = (action == ML_ACTION_UP || action == ML_ACTION_UP_ALT);
    BOOL isDown = (action == ML_ACTION_DOWN || action == ML_ACTION_DOWN_ALT);
    BOOL isLeft = (action == ML_ACTION_LEFT || action == ML_ACTION_LEFT_ALT);
    BOOL isRight = (action == ML_ACTION_RIGHT || action == ML_ACTION_RIGHT_ALT);
    BOOL isSelect = (action == ML_ACTION_SELECT || action == ML_ACTION_SELECT_ALT ||
                     action == ML_ACTION_SELECT_EXTRA2);
    BOOL isSelectHold = (action == ML_ACTION_SELECT_HOLD || action == ML_ACTION_SELECT_HOLD_ALT ||
                         action == ML_ACTION_SELECT_HOLD_EXTRA1 || action == ML_ACTION_SELECT_HOLD_EXTRA2);
    BOOL isPlay = ml_action_is_play(action);
    BOOL isForward = (action == ML_ACTION_FORWARD || action == ML_ACTION_FORWARD_ALT || action == ML_ACTION_FORWARD_EXTRA);
    BOOL isRewind = (action == ML_ACTION_REWIND || action == ML_ACTION_REWIND_ALT || action == ML_ACTION_REWIND_EXTRA);

    if (_bleOpen) {
        if (!pressed) return YES;
        if (isMenu) {
            [self closeBlePairing];
            return YES;
        }
        NSInteger count = (NSInteger)_bleDevices.count;
        if (isUp) {
            [self cancelBleForgetConfirmation];
            if (_bleSelected > 0) {
                _bleSelected--;
                [self updateBlePairing];
            }
        } else if (isDown) {
            [self cancelBleForgetConfirmation];
            if (_bleSelected + 1 < count) {
                _bleSelected++;
                [self updateBlePairing];
            }
        } else if (isLeft) {
            if (count > 0 && _bleSelected < count) {
                NSDictionary *d = _bleDevices[(NSUInteger)_bleSelected];
                NSString *ident = d[@"id"] ?: @"";
                NSString *name = d[@"name"] ?: @"device";
                if (![d[@"paired"] boolValue]) {
                    [self cancelBleForgetConfirmation];
                    [self blePairingStatusText:@"This device is not paired; Select to pair/connect."
                                          kind:MLBleStatusInfo];
                } else if ([_bleForgetConfirmID isEqualToString:ident]) {
                    ml_log(@"ui: forgetting paired device '%@' id=%@", name, ident);
                    [self cancelBleForgetConfirmation];
                    [[MLBlePairingManager shared] forgetDeviceWithIdentifier:ident];
                } else {
                    [self cancelBleForgetConfirmation];
                    _bleForgetConfirmID = [ident copy];
                    int gen = ++_bleForgetConfirmGen;
                    [self blePairingStatusText:[NSString stringWithFormat:
                        @"Press Left again within 5 seconds to forget:\n%@", name]
                        kind:MLBleStatusInfo];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        if (!self->_bleOpen || self->_bleForgetConfirmGen != gen) return;
                        [self cancelBleForgetConfirmation];
                        self->_bleStatusLabel.text = @"Forget cancelled. Select a device to pair/connect.";
                    });
                }
            }
        } else if (isRight) {
            [self cancelBleForgetConfirmation];
        } else if (isSelect) {
            [self cancelBleForgetConfirmation];
            if (count > 0 && _bleSelected < count) {
                NSDictionary *d = _bleDevices[(NSUInteger)_bleSelected];
                ml_log(@"ui: pair/connect selected '%@' id=%@", d[@"name"], d[@"id"]);
                [[MLBlePairingManager shared] pairDeviceWithIdentifier:d[@"id"]];
            }
        } else if (isPlay) {
            [self cancelBleForgetConfirmation];
            ml_log(@"ui: bluetooth pairing rescan");
            _bleSelected = 0;
            [[MLBlePairingManager shared] rescan];
        }
        return YES;
    }

    if (_hostEditing) {
        if (!pressed) return YES;
        if (isMenu) {
            [self closeHostEditor];
            return YES;
        }
        if (isUp) {
            if (_hostSelectedKey >= 7) _hostSelectedKey -= 7;
            [self updateHostEditor];
        } else if (isDown) {
            if (_hostSelectedKey + 7 < (NSInteger)_hostKeys.count) _hostSelectedKey += 7;
            [self updateHostEditor];
        } else if (isLeft) {
            if (_hostSelectedKey % 7 > 0) _hostSelectedKey--;
            [self updateHostEditor];
        } else if (isRight) {
            if (_hostSelectedKey % 7 < 6 && _hostSelectedKey + 1 < (NSInteger)_hostKeys.count) _hostSelectedKey++;
            [self updateHostEditor];
        } else if (isSelect) {
            [self activateHostKey:_hostSelectedKey];
        }
        return YES;
    }

    if (_settingsEditing) {
        if (!pressed) return YES;
        if (isMenu) {
            [self closeSettings];
            return YES;
        }
        NSInteger rows = (NSInteger)_settingsRows.count;
        if (isUp) {
            if (_settingsSelected > 0) {
                _settingsSelected--;
                [self updateSettings];
            }
        } else if (isDown) {
            if (_settingsSelected + 1 < rows) {
                _settingsSelected++;
                [self updateSettings];
            }
        } else if (isLeft) {
            [self adjustSettingsRow:_settingsSelected direction:-1];
        } else if (isRight) {
            [self adjustSettingsRow:_settingsSelected direction:1];
        } else if (isSelect) {
            if (_settingsSelected == 0) {
                [self showHostEditor];
            } else if (_settingsSelected == rows - 1) {
                [self closeSettings];
            } else {
                [self adjustSettingsRow:_settingsSelected direction:1];
            }
        }
        return YES;
    }

    if (isMenu) {
        if (!pressed) return YES;
        if (_pinVisible) {
            ml_log(@"ui: menu pressed during pairing, cancelling");
            [_client cancelPairing];
            [self hidePINOverlay];
            _statusLabel.text = @"Pairing cancelled";
            return YES;
        }
        if (_streaming) {
            ml_log(@"ui: menu pressed during stream, disconnecting");
            [_client stopStreaming];
            return YES;
        }
        // Not streaming: let MLAppliance exit the app.
        return NO;
    }

    if (_pinVisible) {
        return YES;
    }

    if (_streaming) {
        // Long-press Select toggles between keyboard and mouse mode. A normal
        // Select tap is deferred to release so the hold doesn't click/enter.
        if (isSelectHold) {
            if (pressed) {
                ml_log(@"ui: select-hold event, toggling input mode");
                [self toggleMouseMode];
            }
            return YES;
        }
        if (_mouseMode) {
            if (isUp || isDown || isLeft || isRight) {
                if (pressed) {
                    _holdDx = isLeft ? -1 : (isRight ? 1 : 0);
                    _holdDy = isUp ? -1 : (isDown ? 1 : 0);
                    [_client sendMouseMoveDX:(int)(_holdDx * 20) dy:(int)(_holdDy * 20)];
                } else {
                    if ((isLeft && _holdDx < 0) || (isRight && _holdDx > 0)) _holdDx = 0;
                    if ((isUp && _holdDy < 0) || (isDown && _holdDy > 0)) _holdDy = 0;
                }
                [self updateMouseTimer];
            } else if (isSelect) {
                if (pressed) [self handleSelectPress];
                else [self handleSelectRelease];
            } else if (isPlay) {
                [_client sendMouseButton:BUTTON_RIGHT down:pressed];
            } else if (isForward) {
                if (pressed) [_client sendScroll:1];
            } else if (isRewind) {
                if (pressed) [_client sendScroll:-1];
            }
            return YES;
        }
        // Keyboard mode.
        if (isSelect) {
            if (pressed) [self handleSelectPress];
            else [self handleSelectRelease];
            return YES;
        }
        short vk = 0;
        char mods = 0;
        if (isUp) { vk = VK_UP; mods = MODIFIER_EXTENDED; }
        else if (isDown) { vk = VK_DOWN; mods = MODIFIER_EXTENDED; }
        else if (isLeft) { vk = VK_LEFT; mods = MODIFIER_EXTENDED; }
        else if (isRight) { vk = VK_RIGHT; mods = MODIFIER_EXTENDED; }
        else if (isPlay) { vk = VK_SPACE; mods = 0; }
        else if (isForward) { vk = VK_NEXT; mods = MODIFIER_EXTENDED; }
        else if (isRewind) { vk = VK_PRIOR; mods = MODIFIER_EXTENDED; }
        if (vk != 0) {
            [self sendRemoteKey:vk modifiers:mods pressed:pressed];
        }
        return YES;
    }

    // Menu (non-streaming): grid navigation.
    if (pressed) {
        NSInteger appCount = _paired ? (NSInteger)_apps.count : 0;
        NSInteger items = [self itemCount];
        if (isUp) {
            if (_selected >= _gridColumns) {
                _selected -= _gridColumns;
                [self updateMenu];
            }
        } else if (isDown) {
            if (_selected + _gridColumns < items) {
                _selected += _gridColumns;
                [self updateMenu];
            }
        } else if (isLeft) {
            if (_selected % _gridColumns > 0) {
                _selected--;
                [self updateMenu];
            }
        } else if (isRight) {
            if (_selected + 1 < items && (_selected % _gridColumns) < (_gridColumns - 1)) {
                _selected++;
                [self updateMenu];
            }
        } else if (isSelect) {
            NSInteger hostIdx = _paired ? appCount : 1;
            NSInteger btIdx = hostIdx + 1;
            if (!_paired && _selected == 0) {
                ml_log(@"ui: pair requested");
                [_client pair];
            } else if (_paired && _selected < appCount) {
                ml_log(@"ui: launch selected app '%@'", _apps[(NSUInteger)_selected][@"name"]);
                [_client launchApp:_apps[(NSUInteger)_selected]];
            } else if (_selected == hostIdx) {
                [self showHostEditor];
            } else if (_selected == btIdx) {
                [self showBlePairing];
            } else {
                [self showSettings];
            }
        } else if (isPlay) {
            if (_paired && _selected < appCount) {
                ml_log(@"ui: play selected app '%@'", _apps[(NSUInteger)_selected][@"name"]);
                [_client launchApp:_apps[(NSUInteger)_selected]];
            } else {
                [_client refresh];
            }
        }
    }
    return YES;
}

// ---- Lifecycle / dev hooks -------------------------------------------------

- (void)didAppear {
    ml_log(@"didAppear bounds=%@", NSStringFromCGRect(self.bounds));
    [self refresh];
}

- (void)willDisappear {
    ml_log(@"willDisappear");
    if (_bleOpen) [self closeBlePairing];
    [self hidePINOverlay];
    [_client stopStreaming];
}

- (void)refresh {
    [_client refresh];
}

- (UIImage *)snapshotImage {
    UIGraphicsBeginImageContextWithOptions(self.bounds.size, YES, 1);
    [self.layer renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

@end
