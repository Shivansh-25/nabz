// The signing side of the updater. scripts/release-key.sh and scripts/sign.sh build this into a temporary
// folder, run it and remove it; it is never shipped. The private key is a key in the keychain that no program is
// trusted to use, so macOS asks the person each time. It is never printed, and leaves the keychain only when
// backed up, encrypted with a passphrase.
//
//   release-tool <keychain> new | public | export <file> | import <file> | sign <dmg> <version> <sig>
//   release-tool - verify <dmg> <version> <sig>
#define __STDC_WANT_LIB_EXT1__ 1 // memset_s
#include <fcntl.h>
#include <pwd.h>
#include <readpassphrase.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>

#include "release.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations" // the file keychain has no newer calls

static NSString *const LABEL = @"Nabz release key";

static _Noreturn void stop(NSString *why) {
    fprintf(stderr, "%s\n", why.UTF8String);
    exit(1);
}
static _Noreturn void stop_status(NSString *doing, OSStatus status) {
    stop([NSString stringWithFormat:@"%@: %@ (%d)", doing, CFBridgingRelease(SecCopyErrorMessageString(status, NULL)), (int)status]);
}

static SecKeychainRef open_keychain(const char *path) {
    SecKeychainRef keychain = NULL;
    SecKeychainStatus state = 0;
    struct stat st;
    if (stat(path, &st) != 0) stop([NSString stringWithFormat:@"No keychain at %s", path]);
    OSStatus s = SecKeychainOpen(path, &keychain);
    if (s == errSecSuccess) s = SecKeychainGetStatus(keychain, &state);
    if (s != errSecSuccess) stop_status(@"Could not open the keychain", s);
#ifdef NABZ_KEY_TEST
    // A test must never put a dialog on somebody's screen, nor touch the login keychain.
    SecKeychainSetUserInteractionAllowed(false);
    const char *home = getpwuid(getuid())->pw_dir;
    char real[PATH_MAX], library[PATH_MAX];
    snprintf(library, sizeof library, "%s/Library/Keychains/", home);
    if (!realpath(path, real) || !strncasecmp(real, library, strlen(library))) stop(@"A test build does not work on a real keychain.");
#endif
    return keychain;
}

// Who may use the key without macOS asking: nobody.
static SecAccessRef nobody(void) {
    NSArray *trusted = @[];
#ifdef NABZ_KEY_TEST
    SecTrustedApplicationRef me = NULL;
    SecTrustedApplicationCreateFromPath(NULL, &me);
    trusted = @[ CFBridgingRelease(me) ];
#endif
    SecAccessRef access = NULL;
    OSStatus s = SecAccessCreate((__bridge CFStringRef)LABEL, (__bridge CFArrayRef)trusted, &access);
    if (s != errSecSuccess) stop_status(@"Could not set up access", s);
    return access;
}

static SecKeyRef find_key(SecKeychainRef keychain) {
    NSDictionary *what = @{ (id)kSecClass: (id)kSecClassKey, (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPrivate, (id)kSecAttrLabel: LABEL,
        (id)kSecMatchSearchList: @[ (__bridge id)keychain ], (id)kSecReturnRef: @YES, (id)kSecMatchLimit: (id)kSecMatchLimitAll };
    CFTypeRef all = NULL;
    OSStatus s = SecItemCopyMatching((__bridge CFDictionaryRef)what, &all);
    if (s == errSecItemNotFound) return NULL;
    if (s != errSecSuccess) stop_status(@"Could not look in the keychain", s);
    if (CFArrayGetCount(all) != 1) stop(@"There is more than one Nabz release key in the keychain. Remove the wrong one in Keychain Access.");
    return (SecKeyRef)CFRetain(CFArrayGetValueAtIndex(all, 0));
}

static NSString *public_half(SecKeyRef key) {
    SecKeyRef public_key = SecKeyCopyPublicKey(key);
    NSData *raw = public_key ? CFBridgingRelease(SecKeyCopyExternalRepresentation(public_key, NULL)) : nil;
    if (raw.length != 65) stop(@"Could not read the public half of the key. macOS asks before showing it: run this again and click Allow.");
    return [raw base64EncodedStringWithOptions:0];
}

// By fingerprint, the SHA-1 of the public half, which the keychain tells without asking. Reading the public half
// itself makes macOS ask, just as for the private one.
static BOOL is_the_compiled_one(SecKeyRef key) {
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:@NABZ_RELEASE_KEY options:0];
    NSDictionary *about = CFBridgingRelease(SecKeyCopyAttributes(key));
    uint8_t print[CC_SHA1_DIGEST_LENGTH];
    if (raw.length != 65) return NO;
    CC_SHA1(raw.bytes, (CC_LONG)raw.length, print);
    return [about[(id)kSecAttrApplicationLabel] isEqual:[NSData dataWithBytes:print length:sizeof print]];
}

static void print_public(SecKeyRef key) {
    printf("Public key, for NABZ_RELEASE_KEY in native/release.h:\n\n#define NABZ_RELEASE_KEY \"%s\"\n\n", public_half(key).UTF8String);
}

static NSString *passphrase(const char *prompt) {
#ifdef NABZ_KEY_TEST
    (void)prompt;
    return @(getenv("NABZ_KEY_PASSPHRASE") ?: "");
#else
    char typed[256];
    if (!readpassphrase(prompt, typed, sizeof typed, RPP_REQUIRE_TTY)) stop(@"A passphrase has to be typed at a terminal.");
    NSString *result = @(typed);
    memset_s(typed, sizeof typed, 0, sizeof typed);
    return result;
#endif
}

static void make(SecKeychainRef keychain) {
    if (find_key(keychain)) stop(@"There is a release key already, and it is not overwritten. `release-key.sh public` prints its public half.\n"
                                 @"Replacing it would leave every copy of Nabz in use unable to update.");
    SecAccessRef access = nobody();
    NSDictionary *how = @{ (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom, (id)kSecAttrKeySizeInBits: @256,
        (id)kSecUseKeychain: (__bridge id)keychain, (id)kSecAttrLabel: LABEL, (id)kSecAttrAccess: (__bridge id)access,
        (id)kSecPrivateKeyAttrs: @{ (id)kSecAttrIsPermanent: @YES, (id)kSecAttrLabel: LABEL },
        (id)kSecPublicKeyAttrs: @{ (id)kSecAttrIsPermanent: @YES, (id)kSecAttrLabel: LABEL } };
    CFErrorRef error = NULL;
    SecKeyRef key = SecKeyCreateRandomKey((__bridge CFDictionaryRef)how, &error);
    if (!key) stop([NSString stringWithFormat:@"Could not make the key: %@", error]);
    printf("The private key is in the keychain as \"%s\". macOS asks before anything uses it.\n", LABEL.UTF8String);
    print_public(key);
}

static void export_key(SecKeyRef key, const char *path) {
    NSString *first = passphrase("Passphrase for the backup (12 characters or more): ");
    if (first.length < 12) stop(@"Too short.");
    if (![passphrase("The same again: ") isEqualToString:first]) stop(@"They differ.");
    SecItemImportExportKeyParameters how = { .version = SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION, .passphrase = (__bridge CFStringRef)first };
    CFDataRef data = NULL;
    OSStatus s = SecItemExport(key, kSecFormatWrappedPKCS8, kSecItemPemArmour, &how, &data);
    if (s != errSecSuccess) stop_status(@"Not exported", s);
    NSData *out = CFBridgingRelease(data);
    // Never over something that is there, and readable by this person alone.
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0 || write(fd, out.bytes, out.length) != (ssize_t)out.length || fsync(fd) != 0 || close(fd) != 0)
        stop([NSString stringWithFormat:@"Could not write %s (it must not exist yet)", path]);
    printf("Encrypted copy of the private key written to %s.\n"
           "Keep it, and its passphrase, somewhere off this Mac. Restore with: scripts/release-key.sh import <file>\n", path);
}

static void import_key(SecKeychainRef keychain, const char *path) {
    if (find_key(keychain)) stop(@"There is a release key in the keychain already. It is not overwritten.");
    NSData *data = [NSData dataWithContentsOfFile:@(path)];
    if (!data.length || data.length > 65536) stop(@"Not a backup file.");
    NSString *phrase = passphrase("Passphrase of the backup: ");
    SecAccessRef access = nobody();
    SecItemImportExportKeyParameters how = { .version = SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION, .passphrase = (__bridge CFStringRef)phrase,
        .accessRef = access, .keyUsage = (__bridge CFArrayRef)@[ (id)kSecAttrCanSign ],
        .keyAttributes = (__bridge CFArrayRef)@[ (id)kSecAttrIsPermanent, (id)kSecAttrIsExtractable ] };
    SecExternalFormat format = kSecFormatWrappedPKCS8;
    SecExternalItemType type = kSecItemTypePrivateKey;
    CFArrayRef items = NULL;
    OSStatus s = SecItemImport((__bridge CFDataRef)data, CFSTR(".pem"), &format, &type, 0, &how, keychain, &items);
    if (s != errSecSuccess || !items || CFArrayGetCount(items) != 1) stop_status(@"Not imported", s);
    SecKeyRef key = (SecKeyRef)CFArrayGetValueAtIndex(items, 0);
    const char *label = LABEL.UTF8String;
    SecKeychainAttribute name = { kSecKeyPrintName, (UInt32)strlen(label), (void *)label };
    SecKeychainAttributeList list = { 1, &name };
    s = SecKeychainItemModifyAttributesAndData((SecKeychainItemRef)key, &list, 0, NULL);
    if (s != errSecSuccess) stop_status(@"Imported, but could not be named", s);
    print_public(key);
}

static NSString *sum_of(const char *dmg, uint64_t *size) {
    int fd = open(dmg, O_RDONLY);
    NSString *sum = fd < 0 ? nil : sha256_of(fd, size);
    if (fd >= 0) close(fd);
    if (!sum || !*size) stop([NSString stringWithFormat:@"Could not read %s (it may be at most %d MB)", dmg, NABZ_DMG_MAX >> 20]);
    return sum;
}

// Exactly what the updater does with the key compiled into it.
static void verify(const char *dmg, NSString *version, const char *sig) {
    NabzRelease *release = release_from([NSData dataWithContentsOfFile:@(sig)], @NABZ_RELEASE_KEY);
    uint64_t size = 0;
    NSString *sum = sum_of(dmg, &size);
    if (!release) stop(@"THE SIGNATURE DOES NOT FIT the public key in native/release.h. No copy of Nabz would accept it.");
    if (![release.version isEqualToString:version] || release.size != size || ![release.sha256 isEqualToString:sum])
        stop(@"THE SIGNATURE IS FOR SOMETHING ELSE: version, size or hash differ.");
}

static void sign(SecKeyRef key, const char *dmg, NSString *version, const char *sig) {
    uint32_t v[4];
    uint64_t size = 0;
    if (!version_of(version, v)) stop(@"Not a version.");
    if (!is_the_compiled_one(key))
        stop(@"The key in the keychain is not the one in native/release.h. `release-key.sh public` prints the one in the keychain.");
    NSString *sum = sum_of(dmg, &size);
    NSData *text = release_text(version, size, sum);
    CFErrorRef error = NULL;
    NSData *signature = CFBridgingRelease(SecKeyCreateSignature(key, kSecKeyAlgorithmECDSASignatureMessageX962SHA256, (__bridge CFDataRef)text, &error));
    if (!signature) stop([NSString stringWithFormat:@"Not signed: %@", CFBridgingRelease(error)]);
    NSMutableData *out = [text mutableCopy];
    [out appendData:[[NSString stringWithFormat:@"signature %@\n", [signature base64EncodedStringWithOptions:0]] dataUsingEncoding:NSASCIIStringEncoding]];
    if (![out writeToFile:@(sig) atomically:YES]) stop(@"Could not write the signature.");
}

int main(int argc, char **argv) {
    @autoreleasepool {
#ifdef NABZ_NONCE
        // Each build is a different program to macOS, so "Always Allow" on the dialog holds for this run only.
        __attribute__((used)) static const char nonce[] = NABZ_NONCE;
#endif
        if (argc == 6 && !strcmp(argv[2], "verify")) {
            verify(argv[3], @(argv[4]), argv[5]);
            return 0;
        }
        if (argc < 3) stop(@"Run scripts/release-key.sh or scripts/sign.sh.");
        SecKeychainRef keychain = open_keychain(argv[1]);
        NSString *command = @(argv[2]);
        if ([command isEqualToString:@"new"] && argc == 3) make(keychain);
        else if ([command isEqualToString:@"import"] && argc == 4) import_key(keychain, argv[3]);
        else {
            SecKeyRef key = find_key(keychain);
            if (!key) stop(@"No release key in the keychain. Make one with scripts/release-key.sh, or restore a backup with `import`.");
            if ([command isEqualToString:@"public"] && argc == 3) print_public(key);
            else if ([command isEqualToString:@"export"] && argc == 4) export_key(key, argv[3]);
            else if ([command isEqualToString:@"sign"] && argc == 6) sign(key, argv[3], @(argv[4]), argv[5]);
            else stop(@"Run scripts/release-key.sh or scripts/sign.sh.");
        }
    }
    return 0;
}
