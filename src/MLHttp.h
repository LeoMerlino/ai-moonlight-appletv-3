#import <Foundation/Foundation.h>

@interface MLHttpResponse : NSObject
@property (nonatomic, assign) int statusCode;
@property (nonatomic, retain) NSData *body;
@end

// Minimal HTTP/1.1 client with OpenSSL TLS, mTLS client certs, and exact
// leaf-certificate pinning for Moonlight / Sunshine GameStream hosts.
@interface MLHttp : NSObject
+ (MLHttpResponse *)requestHost:(NSString *)host
                           port:(int)port
                       useHttps:(BOOL)useHttps
                           path:(NSString *)path
                          query:(NSString *)query
                  clientCertPem:(NSString *)certPem
                   clientKeyPem:(NSString *)keyPem
                  pinnedCertPem:(NSString *)pinPem
                      timeoutMs:(int)timeoutMs
                       outError:(NSString **)outError;
@end
