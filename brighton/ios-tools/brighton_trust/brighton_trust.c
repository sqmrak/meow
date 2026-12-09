#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>
#include "certificate.h"

/* ios 6 exports these trust-store APIs without public sdk declarations */
typedef const struct __SecTrustStore *TrustStore;
typedef TrustStore (*StoreForDomain)(uint32_t);
typedef Boolean (*StoreContains)(TrustStore, SecCertificateRef);
typedef OSStatus (*StoreSet)(TrustStore, SecCertificateRef, CFTypeRef);

int main(void) {
    if (getuid() != 0) { fprintf(stderr, "brighton_trust: root is required\n"); return 1; }
    StoreForDomain domain = (StoreForDomain)dlsym(RTLD_DEFAULT, "SecTrustStoreForDomain");
    StoreContains contains = (StoreContains)dlsym(RTLD_DEFAULT, "SecTrustStoreContains");
    StoreSet set = (StoreSet)dlsym(RTLD_DEFAULT, "SecTrustStoreSetTrustSettings");
    if (!domain || !contains || !set) {
        fprintf(stderr, "brighton_trust: trust-store API is unavailable\n");
        return 1;
    }
    TrustStore store = domain(2);
    if (!store) { fprintf(stderr, "brighton_trust: trust store is unavailable\n"); return 1; }
    size_t installed = 0, present = 0, failed = 0;
    for (size_t index = 0; index < sizeof certificates / sizeof certificates[0]; index++) {
        CFDataRef data = CFDataCreate(kCFAllocatorDefault, certificates[index].bytes, certificates[index].length);
        if (!data) { fprintf(stderr, "brighton_trust: allocation failed\n"); return 1; }
        SecCertificateRef certificate = SecCertificateCreateWithData(kCFAllocatorDefault, data);
        CFRelease(data);
        if (!certificate) {
            fprintf(stderr, "brighton_trust: %s is not a certificate ios 6 reads\n", certificates[index].name);
            failed++;
            continue;
        }
        Boolean known = contains(store, certificate);
        OSStatus status = known ? 0 : set(store, certificate, NULL);
        if (status == 0 && !contains(store, certificate)) status = errSecNotAvailable;
        CFRelease(certificate);
        if (status != 0) {
            fprintf(stderr, "brighton_trust: %s installation failed: %d\n", certificates[index].name, (int)status);
            failed++;
        } else if (known) present++;
        else installed++;
    }
    printf("brighton_trust: %zu installed, %zu already trusted, %zu failed of %zu roots\n", installed, present, failed,
           sizeof certificates / sizeof certificates[0]);
    return failed ? 1 : 0;
}
