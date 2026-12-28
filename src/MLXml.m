#import "MLXml.h"
#include <expat.h>
#include <string.h>
#include <stdlib.h>

#define MLXML_MAX_DEPTH 64

typedef struct {
    int depth;
    char names[MLXML_MAX_DEPTH][64];
    NSMutableString *texts[MLXML_MAX_DEPTH];
} MLXmlStack;

typedef enum {
    MLXmlModeString = 0,
    MLXmlModeStatus,
    MLXmlModeApps,
} MLXmlMode;

typedef struct {
    MLXmlStack stack;
    MLXmlMode mode;
    const char *target;       // UTF-8 target tag for string mode
    BOOL found;
    NSMutableString *result;  // string mode
    int statusCode;
    NSMutableString *statusMessage;
    NSMutableArray *apps;
    NSMutableDictionary *curApp;
    NSMutableString *curKey;
    NSMutableString *curValue;
} MLXmlCtx;

static NSData *mlxml_stripDeclaration(NSData *data) {
    const uint8_t *p = (const uint8_t *)data.bytes;
    NSUInteger n = data.length;
    NSUInteger i = 0;
    if (n >= 3 && p[0] == 0xEF && p[1] == 0xBB && p[2] == 0xBF) i = 3;
    while (i < n && (p[i] == ' ' || p[i] == '\t' || p[i] == '\r' || p[i] == '\n')) i++;
    if (i + 5 <= n && memcmp(p + i, "<?xml", 5) == 0) {
        for (NSUInteger j = i + 5; j + 1 < n; j++) {
            if (p[j] == '?' && p[j + 1] == '>') {
                return [data subdataWithRange:NSMakeRange(j + 2, n - (j + 2))];
            }
        }
    }
    if (i > 0) return [data subdataWithRange:NSMakeRange(i, n - i)];
    return data;
}

static const char *mlxml_local_name(const char *name) {
    const char *colon = strrchr(name, ':');
    return colon ? colon + 1 : name;
}

static void XMLCALL mlxml_start(void *userData, const XML_Char *name, const XML_Char **atts) {
    MLXmlCtx *ctx = (MLXmlCtx *)userData;
    if (ctx->stack.depth >= MLXML_MAX_DEPTH) return;
    const char *local = mlxml_local_name(name);
    int d = ctx->stack.depth++;
    snprintf(ctx->stack.names[d], sizeof(ctx->stack.names[d]), "%s", local);
    ctx->stack.texts[d] = [[NSMutableString alloc] init];

    if (ctx->mode == MLXmlModeStatus && d == 0 && strcmp(local, "root") == 0) {
        for (int i = 0; atts && atts[i]; i += 2) {
            const char *k = mlxml_local_name(atts[i]);
            if (strcmp(k, "status_code") == 0) {
                ctx->statusCode = (int)strtoul(atts[i + 1], NULL, 10);
            } else if (strcmp(k, "status_message") == 0) {
                [ctx->statusMessage setString:[NSString stringWithUTF8String:atts[i + 1]] ?: @""];
            }
        }
    } else if (ctx->mode == MLXmlModeApps && strcmp(local, "App") == 0) {
        ctx->curApp = [[NSMutableDictionary alloc] init];
    }
}

static void XMLCALL mlxml_text(void *userData, const XML_Char *s, int len) {
    MLXmlCtx *ctx = (MLXmlCtx *)userData;
    if (ctx->stack.depth <= 0 || len <= 0) return;
    NSMutableString *str = ctx->stack.texts[ctx->stack.depth - 1];
    if (!str) return;
    NSString *chunk = [[NSString alloc] initWithBytes:s length:(NSUInteger)len encoding:NSUTF8StringEncoding];
    if (!chunk) chunk = [[NSString alloc] initWithBytes:s length:(NSUInteger)len encoding:NSISOLatin1StringEncoding];
    if (chunk) {
        [str appendString:chunk];
        [chunk release];
    }
}

static NSString *mlxml_trim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static void XMLCALL mlxml_end(void *userData, const XML_Char *name) {
    MLXmlCtx *ctx = (MLXmlCtx *)userData;
    if (ctx->stack.depth <= 0) return;
    const char *local = mlxml_local_name(name);
    int d = ctx->stack.depth - 1;
    NSString *tag = [NSString stringWithUTF8String:ctx->stack.names[d]] ?: @"";
    NSMutableString *text = ctx->stack.texts[d];
    NSString *value = mlxml_trim(text ?: @"");
    // Pop the stack before handing values to the caller.
    ctx->stack.texts[d] = nil;
    ctx->stack.depth = d;

    if (ctx->mode == MLXmlModeString) {
        if (!ctx->found && strcmp(local, ctx->target) == 0) {
            [ctx->result setString:value];
            ctx->found = YES;
        }
    } else if (ctx->mode == MLXmlModeApps) {
        if (ctx->curApp) {
            if ([tag isEqualToString:@"AppTitle"]) {
                ctx->curApp[@"name"] = value;
            } else if ([tag isEqualToString:@"ID"]) {
                ctx->curApp[@"id"] = @([value intValue]);
            } else if ([tag isEqualToString:@"App"]) {
                if (ctx->curApp[@"id"] && ctx->curApp[@"name"]) {
                    [ctx->apps addObject:ctx->curApp];
                }
                [ctx->curApp release];
                ctx->curApp = nil;
            }
        }
    }
    // text is autoreleased-safe? Created via alloc; release it now.
    [text release];
}

static MLXmlCtx *mlxml_parse(NSData *data, MLXmlMode mode, const char *target) {
    if (!data.length) return NULL;
    MLXmlCtx *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    ctx->mode = mode;
    ctx->target = target;
    if (mode == MLXmlModeString) ctx->result = [[NSMutableString alloc] init];
    if (mode == MLXmlModeStatus) ctx->statusMessage = [[NSMutableString alloc] init];
    if (mode == MLXmlModeApps) ctx->apps = [[NSMutableArray alloc] init];

    NSData *clean = mlxml_stripDeclaration(data);
    XML_Parser parser = XML_ParserCreate("UTF-8");
    if (!parser) {
        if (mode == MLXmlModeString) [ctx->result release];
        if (mode == MLXmlModeStatus) [ctx->statusMessage release];
        if (mode == MLXmlModeApps) [ctx->apps release];
        free(ctx);
        return NULL;
    }
    XML_SetUserData(parser, ctx);
    XML_SetElementHandler(parser, mlxml_start, mlxml_end);
    XML_SetCharacterDataHandler(parser, mlxml_text);
    int ok = 0;
    if (clean.length <= (NSUInteger)INT_MAX) {
        ok = XML_Parse(parser, (const char *)clean.bytes, (int)clean.length, 1);
    }
    XML_ParserFree(parser);
    if (!ok) {
        // Release any unbalanced frames and return failure.
        while (ctx->stack.depth > 0) {
            ctx->stack.depth--;
            [ctx->stack.texts[ctx->stack.depth] release];
        }
        if (ctx->curApp) [ctx->curApp release];
        if (mode == MLXmlModeString) [ctx->result release];
        if (mode == MLXmlModeStatus) [ctx->statusMessage release];
        if (mode == MLXmlModeApps) [ctx->apps release];
        free(ctx);
        return NULL;
    }
    return ctx;
}

static void mlxml_free(MLXmlCtx *ctx) {
    if (!ctx) return;
    if (ctx->result) [ctx->result release];
    if (ctx->statusMessage) [ctx->statusMessage release];
    if (ctx->apps) [ctx->apps release];
    if (ctx->curApp) [ctx->curApp release];
    free(ctx);
}

NSString *MLXmlString(NSData *data, NSString *tag) {
    if (!tag.length) return nil;
    MLXmlCtx *ctx = mlxml_parse(data, MLXmlModeString, [tag UTF8String]);
    if (!ctx) return nil;
    NSString *out = ctx->found ? [[ctx->result copy] autorelease] : nil;
    mlxml_free(ctx);
    return out;
}

int MLXmlStatusCode(NSData *data, NSString **outMessage) {
    if (outMessage) *outMessage = nil;
    MLXmlCtx *ctx = mlxml_parse(data, MLXmlModeStatus, NULL);
    if (!ctx) {
        if (outMessage) *outMessage = @"Malformed XML response";
        return -1;
    }
    int status = ctx->statusCode;
    if (outMessage) *outMessage = [[ctx->statusMessage copy] autorelease];
    if (!ctx->statusMessage.length && !status) {
        // If no root attributes were seen, treat as malformed.
        if (outMessage && !*outMessage) *outMessage = @"Missing status_code";
    }
    mlxml_free(ctx);
    return status;
}

NSArray *MLXmlApps(NSData *data) {
    MLXmlCtx *ctx = mlxml_parse(data, MLXmlModeApps, NULL);
    if (!ctx) return nil;
    NSArray *out = [[ctx->apps copy] autorelease];
    mlxml_free(ctx);
    return out;
}
