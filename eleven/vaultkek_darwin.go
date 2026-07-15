//go:build darwin && cgo

package main

// 🤖 The macOS vault KEK (docs/locked-vaults.md): 32 random bytes living in the
// login keychain, released to `eleven vault` only after a LocalAuthentication
// check — Touch ID when the Mac has it, the account password otherwise (that's
// LAPolicyDeviceOwnerAuthentication; a cancelled sheet is a hard failure).
//
// Honest scope: the biometric here is an AUTHENTICATION GATE in this process,
// plus keychain encryption at rest — not a Secure-Enclave-bound key. The
// enclave binding (kSecAccessControlBiometryCurrentSet in the data-protection
// keychain) requires a signed binary carrying an application-identifier
// entitlement, which a plain `go build` doesn't have — and a CLI that only
// works signed would break the anyone-can-build rule. Signed release builds
// can upgrade this to the enclave path (#950's hardening track) without
// changing the wrap format: the KEK is 32 raw bytes either way.

/*
#cgo CFLAGS: -x objective-c -fobjc-arc
#cgo LDFLAGS: -framework Security -framework CoreFoundation -framework LocalAuthentication -framework Foundation
#include <stdlib.h>
#include <string.h>
#include <dispatch/dispatch.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#import <LocalAuthentication/LocalAuthentication.h>

// eleven_authenticate runs one LocalAuthentication ceremony (Touch ID or the
// account password) and blocks until it resolves. 1 = authenticated.
static int eleven_authenticate(const char *reason, char **errOut) {
	LAContext *ctx = [[LAContext alloc] init];
	NSError *canErr = nil;
	if (![ctx canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication error:&canErr]) {
		if (errOut && canErr) *errOut = strdup([[canErr localizedDescription] UTF8String]);
		return 0;
	}
	__block int ok = 0;
	__block char *msg = NULL;
	dispatch_semaphore_t sem = dispatch_semaphore_create(0);
	[ctx evaluatePolicy:LAPolicyDeviceOwnerAuthentication
	    localizedReason:[NSString stringWithUTF8String:reason]
	              reply:^(BOOL success, NSError *error) {
		if (success) {
			ok = 1;
		} else if (error) {
			msg = strdup([[error localizedDescription] UTF8String]);
		}
		dispatch_semaphore_signal(sem);
	}];
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
	if (!ok && errOut) {
		*errOut = msg;
	} else if (msg) {
		free(msg);
	}
	return ok;
}

static CFDictionaryRef eleven_query(const char *service, const char *account, int forAdd, CFDataRef value) {
	CFStringRef svc = CFStringCreateWithCString(NULL, service, kCFStringEncodingUTF8);
	CFStringRef acct = CFStringCreateWithCString(NULL, account, kCFStringEncodingUTF8);
	CFMutableDictionaryRef q = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(q, kSecClass, kSecClassGenericPassword);
	CFDictionarySetValue(q, kSecAttrService, svc);
	CFDictionarySetValue(q, kSecAttrAccount, acct);
	if (forAdd) {
		CFDictionarySetValue(q, kSecValueData, value);
	} else {
		CFDictionarySetValue(q, kSecReturnData, kCFBooleanTrue);
		CFDictionarySetValue(q, kSecMatchLimit, kSecMatchLimitOne);
	}
	CFRelease(svc);
	CFRelease(acct);
	return q;
}

// eleven_keychain_read copies the item's bytes into a malloc'd buffer.
static int eleven_keychain_read(const char *service, const char *account, unsigned char **data, size_t *len) {
	CFDictionaryRef q = eleven_query(service, account, 0, NULL);
	CFTypeRef out = NULL;
	OSStatus st = SecItemCopyMatching(q, &out);
	CFRelease(q);
	if (st != errSecSuccess) {
		return (int)st;
	}
	CFDataRef d = (CFDataRef)out;
	*len = (size_t)CFDataGetLength(d);
	*data = (unsigned char *)malloc(*len);
	memcpy(*data, CFDataGetBytePtr(d), *len);
	CFRelease(out);
	return 0;
}

static int eleven_keychain_add(const char *service, const char *account, const unsigned char *data, size_t len) {
	CFDataRef d = CFDataCreate(NULL, data, (CFIndex)len);
	CFDictionaryRef q = eleven_query(service, account, 1, d);
	OSStatus st = SecItemAdd(q, NULL);
	CFRelease(q);
	CFRelease(d);
	return (int)st;
}
*/
import "C"

import (
	"crypto/rand"
	"fmt"
	"unsafe"
)

// kekService namespaces every vault KEK this CLI keeps in the login keychain;
// the account (host + thread id) picks the vault.
const kekService = "com.elevenmessenger.eleven.vault-kek"

const errSecItemNotFound = -25300

// vaultKEK returns the 32-byte KEK for one vault, behind a fresh
// LocalAuthentication check. With create, a missing key is minted and stored;
// without, missing means this machine was never enrolled.
func vaultKEK(account string, create bool) ([]byte, error) {
	reason := C.CString("unlock the Eleven vault")
	defer C.free(unsafe.Pointer(reason))
	var authErr *C.char
	if C.eleven_authenticate(reason, &authErr) == 0 {
		msg := "authentication failed"
		if authErr != nil {
			msg = C.GoString(authErr)
			C.free(unsafe.Pointer(authErr))
		}
		return nil, fmt.Errorf("vault unlock: %s", msg)
	}

	service := C.CString(kekService)
	acct := C.CString(account)
	defer C.free(unsafe.Pointer(service))
	defer C.free(unsafe.Pointer(acct))

	var data *C.uchar
	var length C.size_t
	switch st := C.eleven_keychain_read(service, acct, &data, &length); st {
	case 0:
		kek := C.GoBytes(unsafe.Pointer(data), C.int(length))
		C.free(unsafe.Pointer(data))
		if len(kek) != 32 {
			return nil, fmt.Errorf("vault key in the keychain is %d bytes, want 32 — it may be corrupt", len(kek))
		}
		return kek, nil
	case errSecItemNotFound:
		if !create {
			return nil, fmt.Errorf("no vault key on this machine yet — `eleven vault enroll` requests access first")
		}
	default:
		return nil, fmt.Errorf("keychain read failed (OSStatus %d)", int(st))
	}

	kek := make([]byte, 32)
	if _, err := rand.Read(kek); err != nil {
		return nil, err
	}
	if st := C.eleven_keychain_add(service, acct, (*C.uchar)(unsafe.Pointer(&kek[0])), C.size_t(len(kek))); st != 0 {
		return nil, fmt.Errorf("keychain store failed (OSStatus %d)", int(st))
	}
	return kek, nil
}
