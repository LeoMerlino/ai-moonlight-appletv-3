#import "MLHttp.h"
#import "MLLog.h"

#import <sys/types.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <netdb.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <signal.h>
#import <string.h>
#import <poll.h>

#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509.h>
#include <openssl/pem.h>
#include <openssl/bio.h>

@implementation MLHttpResponse
@synthesize statusCode = _statusCode;
@synthesize body = _body;
- (void)dealloc {
    [_body release];
    [super dealloc];
}
@end

typedef struct {
    const unsigned char *der;
    int len;
} MLPinInfo;

static void ml_ssl_error_string(char *buf, size_t bufLen, const char *where) {
    unsigned long err = ERR_get_error();
    if (err != 0) {
        ERR_error_string_n(err, buf, bufLen);
    } else {
        snprintf(buf, bufLen, "%s", where);
    }
    ERR_clear_error();
}

static void ml_set_timeouts(int fd, int timeoutMs) {
    struct timeval tv;
    if (timeoutMs <= 0) timeoutMs = 180000;
    tv.tv_sec = timeoutMs / 1000;
    tv.tv_usec = (timeoutMs % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

static int ml_connect_host(NSString *host, int port, int timeoutMs, NSString **outError) {
    struct addrinfo hints;
    struct addrinfo *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%d", port);
    const char *hostC = [host UTF8String];
    int gai = getaddrinfo(hostC, portStr, &hints, &res);
    if ((gai != 0 || res == NULL) &&
        [host rangeOfString:@"."].location == NSNotFound &&
        [host rangeOfString:@":"].location == NSNotFound &&
        ![[host lowercaseString] hasSuffix:@".local"]) {
        // Apple TV has no default mDNS search domain; retry single-label
        // hostnames as Bonjour .local names.
        NSString *localHost = [host stringByAppendingString:@".local"];
        gai = getaddrinfo([localHost UTF8String], portStr, &hints, &res);
    }
    if (gai != 0 || res == NULL) {
        if (outError) *outError = [NSString stringWithFormat:@"resolve %@ failed: %s", host, gai_strerror(gai)];
        return -1;
    }

    int fd = -1;
    int connectTimeoutMs = timeoutMs > 0 ? timeoutMs : 180000;
    if (connectTimeoutMs > 10000) connectTimeoutMs = 10000;
    for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;

        int one = 1;
#ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

        int r = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (r < 0 && errno != EINPROGRESS) {
            close(fd);
            fd = -1;
            continue;
        }
        if (r < 0) {
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, connectTimeoutMs);
            if (pr <= 0) {
                close(fd);
                fd = -1;
                continue;
            }
            int soerr = 0;
            socklen_t slen = sizeof(soerr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &slen) < 0 || soerr != 0) {
                close(fd);
                fd = -1;
                continue;
            }
        }

        flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
        break;
    }
    freeaddrinfo(res);
    if (fd < 0) {
        if (outError) *outError = [NSString stringWithFormat:@"connect %@:%d failed: %s", host, port, strerror(errno)];
        return -1;
    }
    ml_set_timeouts(fd, timeoutMs);
    return fd;
}

static NSData *ml_pem_cert_to_der(NSString *pem) {
    if (pem.length == 0) return nil;
    const char *pemC = [pem UTF8String];
    BIO *bio = BIO_new_mem_buf(pemC, (int)strlen(pemC));
    if (!bio) return nil;
    X509 *cert = PEM_read_bio_X509(bio, NULL, NULL, NULL);
    BIO_free(bio);
    if (!cert) return nil;
    unsigned char *der = NULL;
    int len = i2d_X509(cert, &der);
    X509_free(cert);
    if (len <= 0 || !der) return nil;
    NSData *data = [NSData dataWithBytes:der length:(NSUInteger)len];
    OPENSSL_free(der);
    return data;
}

static int ml_verify_pinned_cb(int preverifyOk, X509_STORE_CTX *storeCtx) {
    (void)preverifyOk;
    SSL *ssl = (SSL *)X509_STORE_CTX_get_ex_data(storeCtx, SSL_get_ex_data_X509_STORE_CTX_idx());
    if (!ssl) return 0;
    MLPinInfo *pin = (MLPinInfo *)SSL_get_app_data(ssl);
    if (!pin || !pin->der) return 0;

    int depth = X509_STORE_CTX_get_error_depth(storeCtx);
    if (depth != 0) {
        // Intermediates are not needed for the exact leaf pin, but allow them
        // in the chain so self-signed / CA-issued leaf pinning both work.
        return 1;
    }

    X509 *cert = X509_STORE_CTX_get_current_cert(storeCtx);
    if (!cert) return 0;
    unsigned char *der = NULL;
    int len = i2d_X509(cert, &der);
    if (len <= 0 || !der) return 0;
    int match = (len == pin->len && memcmp(der, pin->der, (size_t)len) == 0);
    OPENSSL_free(der);
    return match ? 1 : 0;
}

static BOOL ml_plain_write_all(int fd, const void *data, size_t len, NSString **outError) {
    const uint8_t *p = (const uint8_t *)data;
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, p + off, len - off, 0);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            if (outError) *outError = [NSString stringWithFormat:@"send failed: %s", strerror(errno)];
            return NO;
        }
    }
    return YES;
}

static BOOL ml_ssl_write_all(SSL *ssl, const void *data, size_t len, NSString **outError) {
    const uint8_t *p = (const uint8_t *)data;
    size_t off = 0;
    while (off < len) {
        int n = SSL_write(ssl, p + off, (int)(len - off));
        if (n > 0) {
            off += (size_t)n;
        } else {
            int err = SSL_get_error(ssl, n);
            if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) {
                continue;
            }
            if (outError) {
                char ebuf[256];
                ml_ssl_error_string(ebuf, sizeof(ebuf), "SSL_write");
                *outError = [NSString stringWithFormat:@"TLS write failed: %s", ebuf];
            }
            return NO;
        }
    }
    return YES;
}

static NSRange ml_find_header_end(NSData *raw) {
    const uint8_t *p = (const uint8_t *)raw.bytes;
    NSUInteger n = raw.length;
    if (n < 4) return NSMakeRange(NSNotFound, 0);
    for (NSUInteger i = 0; i + 3 < n; i++) {
        if (p[i] == '\r' && p[i+1] == '\n' && p[i+2] == '\r' && p[i+3] == '\n') {
            return NSMakeRange(i, 4);
        }
    }
    return NSMakeRange(NSNotFound, 0);
}

// Parse status + headers; returns NO if malformed.
static BOOL ml_parse_response_headers(NSData *raw, NSUInteger headerEnd,
                                      int *outStatus, long long *outContentLength,
                                      BOOL *outChunked) {
    const uint8_t *p = (const uint8_t *)raw.bytes;
    NSString *head = [[NSString alloc] initWithBytes:p length:headerEnd encoding:NSISOLatin1StringEncoding];
    if (!head) return NO;
    NSArray *lines = [head componentsSeparatedByString:@"\r\n"];
    [head release];
    if (lines.count == 0) return NO;

    NSString *statusLine = lines[0];
    NSArray *parts = [statusLine componentsSeparatedByString:@" "];
    int status = 0;
    if (parts.count >= 2) status = [parts[1] intValue];
    if (status <= 0) return NO;

    long long contentLength = -1;
    BOOL chunked = NO;
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *line = lines[i];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:colon.location + 1]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([name isEqualToString:@"content-length"]) {
            contentLength = [value longLongValue];
        } else if ([name isEqualToString:@"transfer-encoding"]) {
            if ([[value lowercaseString] rangeOfString:@"chunked"].location != NSNotFound) {
                chunked = YES;
            }
        }
    }
    if (outStatus) *outStatus = status;
    if (outContentLength) *outContentLength = contentLength;
    if (outChunked) *outChunked = chunked;
    return YES;
}

// Returns decoded chunked data; sets complete/invalid.
static NSData *ml_decode_chunked(NSData *rawBody, BOOL *outComplete, BOOL *outInvalid) {
    const uint8_t *p = (const uint8_t *)rawBody.bytes;
    NSUInteger n = rawBody.length;
    NSUInteger pos = 0;
    NSMutableData *decoded = [NSMutableData data];
    *outComplete = NO;
    *outInvalid = NO;

    while (pos < n) {
        NSUInteger lineEnd = NSNotFound;
        for (NSUInteger i = pos; i + 1 < n; i++) {
            if (p[i] == '\r' && p[i+1] == '\n') {
                lineEnd = i;
                break;
            }
        }
        if (lineEnd == NSNotFound) break;

        char lineBuf[64];
        NSUInteger lineLen = lineEnd - pos;
        if (lineLen >= sizeof(lineBuf)) {
            *outInvalid = YES;
            break;
        }
        memcpy(lineBuf, p + pos, lineLen);
        lineBuf[lineLen] = 0;
        char *semi = strchr(lineBuf, ';');
        if (semi) *semi = 0;
        char *endPtr = NULL;
        unsigned long chunkSize = strtoul(lineBuf, &endPtr, 16);
        if (endPtr == lineBuf) {
            *outInvalid = YES;
            break;
        }
        pos = lineEnd + 2;
        if (chunkSize == 0) {
            *outComplete = YES;
            break;
        }
        if (chunkSize > n - pos || (n - pos) - chunkSize < 2) {
            break;
        }
        [decoded appendBytes:p + pos length:chunkSize];
        pos += chunkSize;
        if (p[pos] != '\r' || p[pos+1] != '\n') {
            *outInvalid = YES;
            break;
        }
        pos += 2;
    }
    return decoded;
}

@implementation MLHttp

+ (MLHttpResponse *)requestHost:(NSString *)host
                           port:(int)port
                       useHttps:(BOOL)useHttps
                           path:(NSString *)path
                          query:(NSString *)query
                  clientCertPem:(NSString *)certPem
                   clientKeyPem:(NSString *)keyPem
                  pinnedCertPem:(NSString *)pinPem
                      timeoutMs:(int)timeoutMs
                       outError:(NSString **)outError {
    if (outError) *outError = nil;
    if (host.length == 0 || path.length == 0) {
        if (outError) *outError = @"invalid host/path";
        return nil;
    }

    int effectiveTimeout = timeoutMs > 0 ? timeoutMs : 180000;
    NSString *requestPath = path;
    if (query.length > 0) {
        requestPath = [path stringByAppendingFormat:@"?%@", query];
    }

    NSData *pinDer = nil;
    SSL_CTX *sslCtx = NULL;
    SSL *ssl = NULL;
    MLPinInfo pinInfo = {0};
    int fd = -1;
    MLHttpResponse *result = nil;

    if (useHttps) {
        if (pinPem.length == 0) {
            if (outError) *outError = @"no pinned server certificate";
            return nil;
        }
        pinDer = ml_pem_cert_to_der(pinPem);
        if (!pinDer) {
            if (outError) *outError = @"invalid pinned server certificate PEM";
            return nil;
        }
        if (certPem.length == 0 || keyPem.length == 0) {
            if (outError) *outError = @"missing client key/cert";
            return nil;
        }
    }

    fd = ml_connect_host(host, port, effectiveTimeout, outError);
    if (fd < 0) return nil;

    if (useHttps) {
        sslCtx = SSL_CTX_new(TLS_client_method());
        if (!sslCtx) {
            if (outError) *outError = @"SSL_CTX_new failed";
            goto cleanup;
        }
        SSL_CTX_set_options(sslCtx, SSL_OP_NO_SSLv2 | SSL_OP_NO_SSLv3);
        SSL_CTX_set_mode(sslCtx, SSL_MODE_AUTO_RETRY);
        SSL_CTX_set_security_level(sslCtx, 0);
        SSL_CTX_set_min_proto_version(sslCtx, TLS1_VERSION);
        SSL_CTX_set_verify(sslCtx, SSL_VERIFY_PEER, ml_verify_pinned_cb);

        // Present our client certificate + key (mTLS).
        {
            const char *certC = [certPem UTF8String];
            BIO *cbio = BIO_new_mem_buf(certC, (int)strlen(certC));
            X509 *cert = cbio ? PEM_read_bio_X509(cbio, NULL, NULL, NULL) : NULL;
            if (cbio) BIO_free(cbio);
            const char *keyC = [keyPem UTF8String];
            BIO *kbio = BIO_new_mem_buf(keyC, (int)strlen(keyC));
            EVP_PKEY *pkey = kbio ? PEM_read_bio_PrivateKey(kbio, NULL, NULL, NULL) : NULL;
            if (kbio) BIO_free(kbio);
            if (!cert || !pkey || SSL_CTX_use_certificate(sslCtx, cert) != 1 ||
                SSL_CTX_use_PrivateKey(sslCtx, pkey) != 1) {
                char ebuf[256];
                ml_ssl_error_string(ebuf, sizeof(ebuf), "load client cert/key failed");
                if (outError) *outError = [NSString stringWithFormat:@"client cert/key: %s", ebuf];
                if (cert) X509_free(cert);
                if (pkey) EVP_PKEY_free(pkey);
                goto cleanup;
            }
            X509_free(cert);
            EVP_PKEY_free(pkey);
        }

        ssl = SSL_new(sslCtx);
        if (!ssl) {
            if (outError) *outError = @"SSL_new failed";
            goto cleanup;
        }
        pinInfo.der = (const unsigned char *)pinDer.bytes;
        pinInfo.len = (int)pinDer.length;
        SSL_set_app_data(ssl, &pinInfo);
        SSL_set_fd(ssl, fd);

        // Send SNI only for DNS host names.
        const char *hostC = [host UTF8String];
        BOOL isNumericHost = YES;
        for (const char *c = hostC; *c; c++) {
            if (!((*c >= '0' && *c <= '9') || *c == '.' || *c == ':')) {
                isNumericHost = NO;
                break;
            }
        }
        if (!isNumericHost) {
            SSL_set_tlsext_host_name(ssl, hostC);
        }

        int cr = SSL_connect(ssl);
        if (cr != 1) {
            char ebuf[256];
            ml_ssl_error_string(ebuf, sizeof(ebuf), "SSL_connect failed");
            long verify = SSL_get_verify_result(ssl);
            if (outError) {
                *outError = [NSString stringWithFormat:@"TLS handshake failed: %s (verify=%ld)", ebuf, verify];
            }
            goto cleanup;
        }
    }

    // Build request. Always send Connection: close so servers don't hold the
    // socket open across GameStream HTTP requests.
    NSString *hostHeader = host;
    if ([host rangeOfString:@":"].location != NSNotFound) {
        hostHeader = [NSString stringWithFormat:@"[%@]", host];
    }
    NSMutableString *req = [NSMutableString string];
    [req appendFormat:@"GET %@ HTTP/1.1\r\n", requestPath];
    [req appendFormat:@"Host: %@:%d\r\n", hostHeader, port];
    [req appendString:@"User-Agent: Moonlight/1.0\r\n"];
    [req appendString:@"Accept: */*\r\n"];
    [req appendString:@"Connection: close\r\n"];
    [req appendString:@"\r\n"];
    NSData *reqData = [req dataUsingEncoding:NSUTF8StringEncoding];
    if (!reqData) {
        if (outError) *outError = @"request encoding failed";
        goto cleanup;
    }

    if (useHttps) {
        if (!ml_ssl_write_all(ssl, reqData.bytes, reqData.length, outError)) goto cleanup;
    } else {
        if (!ml_plain_write_all(fd, reqData.bytes, reqData.length, outError)) goto cleanup;
    }

    NSMutableData *raw = [NSMutableData data];
    uint8_t buf[4096];
    BOOL haveHeaders = NO;
    NSUInteger headerEnd = 0;
    int statusCode = 0;
    long long contentLength = -1;
    BOOL chunked = NO;
    BOOL sawEOF = NO;
    const NSUInteger maxResponse = 16 * 1024 * 1024;

    while (raw.length < maxResponse) {
        // Check if we already have a complete response.
        if (!haveHeaders) {
            NSRange her = ml_find_header_end(raw);
            if (her.location != NSNotFound) {
                if (!ml_parse_response_headers(raw, her.location, &statusCode, &contentLength, &chunked)) {
                    if (outError) *outError = @"malformed HTTP response";
                    goto cleanup;
                }
                haveHeaders = YES;
                headerEnd = her.location + her.length;
            }
        }
        if (haveHeaders) {
            NSUInteger bodyLen = raw.length - headerEnd;
            if (!chunked && contentLength >= 0 && (long long)bodyLen >= contentLength) {
                break;
            }
            if (chunked) {
                NSData *bodyRaw = [raw subdataWithRange:NSMakeRange(headerEnd, bodyLen)];
                BOOL complete = NO, invalid = NO;
                ml_decode_chunked(bodyRaw, &complete, &invalid);
                if (invalid) {
                    if (outError) *outError = @"invalid chunked response";
                    goto cleanup;
                }
                if (complete) break;
            }
            if (!chunked && contentLength < 0 &&
                (statusCode == 204 || statusCode == 304)) {
                break;
            }
        }
        if (sawEOF) break;

        if (useHttps) {
            int n = SSL_read(ssl, buf, (int)sizeof(buf));
            if (n > 0) {
                [raw appendBytes:buf length:(NSUInteger)n];
                continue;
            }
            int err = SSL_get_error(ssl, n);
            if (err == SSL_ERROR_ZERO_RETURN) {
                sawEOF = YES;
                break;
            }
            if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) {
                if (outError) *outError = @"TLS read timed out";
                goto cleanup;
            }
            if (err == SSL_ERROR_SYSCALL && errno == 0) {
                sawEOF = YES;
                break;
            }
            if (outError) {
                char ebuf[256];
                ml_ssl_error_string(ebuf, sizeof(ebuf), "SSL_read failed");
                *outError = [NSString stringWithFormat:@"TLS read failed: %s", ebuf];
            }
            goto cleanup;
        } else {
            ssize_t n = recv(fd, buf, sizeof(buf), 0);
            if (n > 0) {
                [raw appendBytes:buf length:(NSUInteger)n];
                continue;
            }
            if (n == 0) {
                sawEOF = YES;
                break;
            }
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                if (outError) *outError = @"HTTP read timed out";
                goto cleanup;
            }
            if (outError) *outError = [NSString stringWithFormat:@"recv failed: %s", strerror(errno)];
            goto cleanup;
        }
    }

    if (!haveHeaders) {
        if (outError) *outError = @"empty HTTP response";
        goto cleanup;
    }

    NSUInteger bodyLen = raw.length - headerEnd;
    if (!chunked && contentLength >= 0 && (long long)bodyLen < contentLength) {
        // Tolerate a short body only if server actually closed; still report it.
        if (outError) *outError = [NSString stringWithFormat:@"truncated HTTP body (%lu < %lld)",
                                   (unsigned long)bodyLen, contentLength];
        goto cleanup;
    }

    NSData *bodyRaw = [raw subdataWithRange:NSMakeRange(headerEnd, bodyLen)];
    NSData *body = bodyRaw;
    if (chunked) {
        BOOL complete = NO, invalid = NO;
        body = ml_decode_chunked(bodyRaw, &complete, &invalid);
        if (invalid || !complete) {
            if (outError) *outError = @"incomplete chunked response";
            goto cleanup;
        }
    } else if (contentLength >= 0 && (long long)bodyRaw.length > contentLength) {
        body = [bodyRaw subdataWithRange:NSMakeRange(0, (NSUInteger)contentLength)];
    }

    result = [[MLHttpResponse alloc] init];
    result.statusCode = statusCode;
    result.body = body;
    [result autorelease];

cleanup:
    if (ssl) {
        SSL_shutdown(ssl);
        SSL_free(ssl);
    }
    if (sslCtx) SSL_CTX_free(sslCtx);
    if (fd >= 0) close(fd);
    return result;
}

@end
