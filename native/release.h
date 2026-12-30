// What a release says about itself, in Nabz-<v>.dmg.sig, and the version numbers in it. Shared by the updater
// (update.m), the tool that signs (release_tool.m) and the tests, so the two sides cannot read it differently.
//
//   Nabz update 1
//   version 0.4.0
//   size 2841230
//   sha256 <64 hex digits of the DMG>
//   signature <base64: ECDSA P-256, SHA-256, X9.62, over the four lines above with their newlines>
#pragma once
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <CommonCrypto/CommonDigest.h>
#include <string.h>
#include <unistd.h>

// The public half of the release key, as scripts/release-key.sh prints it. With anything that is not a key here,
// no update is ever downloaded or installed.
#ifndef NABZ_RELEASE_KEY
#define NABZ_RELEASE_KEY "BCEpUsqkDsg3cNwp3Dc2ZA+raP+JrJ0X5BopReVxxOX1yo/TH/55dFg/QS+DW0eud6o+2SreVdwLYy+4Se/vxZs="
#endif

enum { NABZ_SIG_MAX = 4096, NABZ_DMG_MAX = 64 << 20, NABZ_VERSION_MAX = 31 };

// Up to four numbers of up to six digits, and nothing else.
static inline BOOL version_of(id text, uint32_t out[4]) {
    if (![text isKindOfClass:NSString.class] || [text length] < 1 || [text length] > NABZ_VERSION_MAX - 4) return NO;
    const char *s = [text UTF8String];
    if (!s || strlen(s) != [text length]) return NO; // a NUL, or anything not ASCII
    memset(out, 0, 4 * sizeof *out);
    for (int i = 0;; i++, s++) {
        int digits = 0;
        for (; *s >= '0' && *s <= '9' && digits < 7; s++, digits++) out[i] = out[i] * 10 + (uint32_t)(*s - '0');
        if (digits < 1 || digits > 6) return NO;
        if (*s != '.') break;
        if (i == 3) return NO;
    }
    return !*s;
}

// As numbers, so 0.10 is newer than 0.9. A part left out is 0.
static inline int compare_versions(const uint32_t a[4], const uint32_t b[4]) {
    for (int i = 0; i < 4; i++)
        if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
    return 0;
}

static inline BOOL newer(NSString *than_this, NSString *this) {
    uint32_t a[4], b[4];
    return version_of(than_this, a) && version_of(this, b) && compare_versions(a, b) > 0;
}

@interface NabzRelease : NSObject
@property(copy) NSString *version, *sha256;
@property uint64_t size;
@end
@implementation NabzRelease
@end

static inline NSData *release_text(NSString *version, uint64_t size, NSString *sha256) {
    return [[NSString stringWithFormat:@"Nabz update 1\nversion %@\nsize %llu\nsha256 %@\n", version, size, sha256] dataUsingEncoding:NSUTF8StringEncoding];
}

static inline SecKeyRef release_key(NSString *base64) CF_RETURNS_RETAINED {
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    if (raw.length != 65 || *(const uint8_t *)raw.bytes != 4) return NULL; // an uncompressed point
    NSDictionary *about = @{ (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom, (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPublic };
    return SecKeyCreateWithData((__bridge CFDataRef)raw, (__bridge CFDictionaryRef)about, NULL);
}

// The text comes from the network. Nothing in it is believed, or even read as a number, before the signature
// over it has been checked. nil unless it is exactly five lines, signed by the holder of `key`.
static inline NabzRelease *release_from(NSData *sig, NSString *key) {
    if (!sig.length || sig.length > NABZ_SIG_MAX) return nil;
    const uint8_t *bytes = sig.bytes;
    for (NSUInteger i = 0; i < sig.length; i++)
        if (bytes[i] != '\n' && (bytes[i] < 0x20 || bytes[i] > 0x7e)) return nil;
    NSString *all = [[NSString alloc] initWithData:sig encoding:NSASCIIStringEncoding];
    NSArray<NSString *> *lines = [all componentsSeparatedByString:@"\n"];
    if (lines.count != 6 || lines[5].length || ![lines[4] hasPrefix:@"signature "]) return nil;
    NSUInteger signed_length = sig.length - lines[4].length - 1;
    NSData *signature = [[NSData alloc] initWithBase64EncodedString:[lines[4] substringFromIndex:10] options:0];
    SecKeyRef public_key = release_key(key);
    if (!public_key) return nil;
    BOOL good = signature.length && SecKeyVerifySignature(public_key, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
        (__bridge CFDataRef)[sig subdataWithRange:NSMakeRange(0, signed_length)], (__bridge CFDataRef)signature, NULL);
    CFRelease(public_key);
    if (!good) return nil;

    if (![lines[1] hasPrefix:@"version "] || ![lines[2] hasPrefix:@"size "] || ![lines[3] hasPrefix:@"sha256 "]) return nil;
    NabzRelease *release = [NabzRelease new];
    release.version = [lines[1] substringFromIndex:8];
    release.sha256 = [lines[3] substringFromIndex:7];
    NSString *size = [lines[2] substringFromIndex:5];
    uint32_t v[4];
    if (!version_of(release.version, v) || release.sha256.length != 64) return nil;
    if ([release.sha256 rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet].location != NSNotFound) return nil;
    if (size.length < 1 || size.length > 9 || [size hasPrefix:@"0"]
        || [size rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location != NSNotFound) return nil;
    release.size = (uint64_t)size.longLongValue;
    if (release.size > NABZ_DMG_MAX) return nil;
    // And the whole of it must be what we would have written ourselves.
    return [release_text(release.version, release.size, release.sha256) isEqualToData:[sig subdataWithRange:NSMakeRange(0, signed_length)]] ? release : nil;
}

static inline NSString *hex_of(NSData *data) {
    NSMutableString *out = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) [out appendFormat:@"%02x", ((const uint8_t *)data.bytes)[i]];
    return out;
}

// SHA-256 and size of what is open on fd. nil when it cannot be read, or is larger than a release may be.
static inline NSString *sha256_of(int fd, uint64_t *size) {
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    uint8_t part[1 << 16];
    uint64_t total = 0;
    ssize_t got;
    while ((got = pread(fd, part, sizeof part, (off_t)total)) > 0) {
        total += (uint64_t)got;
        if (total > NABZ_DMG_MAX) return nil;
        CC_SHA256_Update(&hash, part, (CC_LONG)got);
    }
    if (got < 0) return nil;
    uint8_t out[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(out, &hash);
    if (size) *size = total;
    return hex_of([NSData dataWithBytes:out length:sizeof out]);
}
