#include "include/brighton_hash.h"
#include <limits.h>
#include <string.h>
#if defined(__APPLE__)
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>
#elif defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#else
#include <openssl/evp.h>
#include <openssl/hmac.h>
#endif

#ifdef _WIN32
static int sha1(const uint8_t *input, size_t length, const uint8_t *key,
                size_t key_length, uint8_t *output) {
    BCRYPT_ALG_HANDLE algorithm = NULL;
    ULONG flags = key ? BCRYPT_ALG_HANDLE_HMAC_FLAG : 0;
    if (BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA1_ALGORITHM, NULL, flags) < 0) return 0;
    BCRYPT_HASH_HANDLE hash = NULL;
    int succeeded = 0;
    if (BCryptCreateHash(algorithm, &hash, NULL, 0, (PUCHAR)key, (ULONG)key_length, 0) >= 0) {
        succeeded = (!length || BCryptHashData(hash, (PUCHAR)input, (ULONG)length, 0) >= 0) &&
            BCryptFinishHash(hash, output, 20, 0) >= 0;
        BCryptDestroyHash(hash);
    }
    BCryptCloseAlgorithmProvider(algorithm, 0);
    return succeeded;
}
#endif

/* ios 6 code pages and encrypted disk block ivs use sha1 */
int brighton_sha1(const uint8_t *input, size_t length, uint8_t *output, size_t capacity) {
    if ((!input && length) || !output || length > INT_MAX) return -1;
    if (capacity < 20) return -2;
#if defined(__APPLE__)
    if (CC_SHA1(input, (CC_LONG)length, output)) return 0;
#elif defined(_WIN32)
    if (sha1(input, length, NULL, 0, output)) return 0;
#else
    unsigned int moved = 0;
    if (EVP_Digest(input, length, output, &moved, EVP_sha1(), NULL) == 1 && moved == 20) return 0;
#endif
    memset(output, 0, 20);
    return -3;
}

int brighton_hmac_sha1(const uint8_t *input, size_t length, const uint8_t *key,
    size_t key_length, uint8_t *output, size_t capacity) {
    if ((!input && length) || !key || !key_length || key_length > INT_MAX || !output) return -1;
    if (capacity < 20) return -2;
#if defined(__APPLE__)
    CCHmac(kCCHmacAlgSHA1, key, key_length, input, length, output);
    return 0;
#elif defined(_WIN32)
    if (sha1(input, length, key, key_length, output)) return 0;
#else
    unsigned int moved = 0;
    if (HMAC(EVP_sha1(), key, (int)key_length, input, length, output, &moved) && moved == 20) return 0;
#endif
    memset(output, 0, 20);
    return -3;
}
