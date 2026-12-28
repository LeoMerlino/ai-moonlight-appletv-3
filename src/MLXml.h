#import <Foundation/Foundation.h>

// Small Expat-based helpers for the GameStream HTTP XML responses. Older GFE
// builds emit an <?xml ... encoding="utf-16"?> declaration on UTF-8 bytes, so
// the declaration is skipped before parsing.
NSString *MLXmlString(NSData *data, NSString *tag);
int MLXmlStatusCode(NSData *data, NSString **outMessage);
NSArray *MLXmlApps(NSData *data); // array of @{@"id": NSNumber, @"name": NSString}
