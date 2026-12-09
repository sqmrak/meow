#include "include/brighton_aes.h"

#include <limits.h>
#include <string.h>
#if defined(__APPLE__)
#include <CommonCrypto/CommonCryptor.h>
#elif defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#else
#include <openssl/evp.h>
#endif

brighton_aes_status_t brighton_aes_crypt(const uint8_t *input, size_t length,
    const uint8_t *key, size_t key_length, const uint8_t *iv, size_t iv_length,
    int encrypt, int cbc, uint8_t *output, size_t capacity) {
    if (!key || (key_length != 16 && key_length != 24 && key_length != 32) ||
        (encrypt != 0 && encrypt != 1) || (cbc != 0 && cbc != 1) ||
        (cbc && (!iv || iv_length != 16)) || length % 16 || length > INT_MAX)
        return BRIGHTON_AES_ARGUMENT;
    if (capacity < length) return BRIGHTON_AES_CAPACITY;
    if (!length) return BRIGHTON_AES_OK;
    if (!input || !output) return BRIGHTON_AES_ARGUMENT;

    int succeeded = 0;
#if defined(__APPLE__)
    size_t moved = 0;
    CCCryptorStatus status = CCCrypt(encrypt ? kCCEncrypt : kCCDecrypt,
        kCCAlgorithmAES, cbc ? 0 : kCCOptionECBMode, key, key_length,
        cbc ? iv : NULL, input, length, output, capacity, &moved);
    succeeded = status == kCCSuccess && moved == length;
#elif defined(_WIN32)
    BCRYPT_ALG_HANDLE algorithm = NULL;
    BCRYPT_KEY_HANDLE secret = NULL;
    if (BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_AES_ALGORITHM, NULL, 0) >= 0) {
        WCHAR *mode = cbc ? BCRYPT_CHAIN_MODE_CBC : BCRYPT_CHAIN_MODE_ECB;
        ULONG mode_bytes = cbc ? sizeof(BCRYPT_CHAIN_MODE_CBC) : sizeof(BCRYPT_CHAIN_MODE_ECB);
        if (BCryptSetProperty(algorithm, BCRYPT_CHAINING_MODE, (PUCHAR)mode, mode_bytes, 0) >= 0 &&
            BCryptGenerateSymmetricKey(algorithm, &secret, NULL, 0, (PUCHAR)key, (ULONG)key_length, 0) >= 0) {
            uint8_t iv_copy[16];
            if (cbc) memcpy(iv_copy, iv, sizeof(iv_copy));
            ULONG moved = 0;
            NTSTATUS status = encrypt ?
                BCryptEncrypt(secret, (PUCHAR)input, (ULONG)length, NULL, cbc ? iv_copy : NULL,
                              cbc ? sizeof(iv_copy) : 0, output, (ULONG)length, &moved, 0) :
                BCryptDecrypt(secret, (PUCHAR)input, (ULONG)length, NULL, cbc ? iv_copy : NULL,
                              cbc ? sizeof(iv_copy) : 0, output, (ULONG)length, &moved, 0);
            succeeded = status >= 0 && moved == length;
            BCryptDestroyKey(secret);
        }
        BCryptCloseAlgorithmProvider(algorithm, 0);
    }
#else
    const EVP_CIPHER *cipher;
    if (key_length == 16) cipher = cbc ? EVP_aes_128_cbc() : EVP_aes_128_ecb();
    else if (key_length == 24) cipher = cbc ? EVP_aes_192_cbc() : EVP_aes_192_ecb();
    else cipher = cbc ? EVP_aes_256_cbc() : EVP_aes_256_ecb();
    EVP_CIPHER_CTX *context = EVP_CIPHER_CTX_new();
    if (!context) return BRIGHTON_AES_CRYPTO;
    int moved = 0, final_length = 0;
    /* finalization uses its own buffer, the caller only reserves input length */
    uint8_t final_block[16];
    if (EVP_CipherInit_ex(context, cipher, NULL, key, cbc ? iv : NULL, encrypt) == 1 &&
        EVP_CIPHER_CTX_set_padding(context, 0) == 1 &&
        EVP_CipherUpdate(context, output, &moved, input, (int)length) == 1 &&
        EVP_CipherFinal_ex(context, final_block, &final_length) == 1)
        succeeded = moved == (int)length && final_length == 0;
    EVP_CIPHER_CTX_free(context);
#endif
    if (!succeeded) {
        memset(output, 0, length);
        return BRIGHTON_AES_CRYPTO;
    }
    return BRIGHTON_AES_OK;
}
