// TermFlow: 为 vendored bcrypt_pbkdf 注入 SHA512（CommonCrypto），并暴露给 Swift
#include "TermFlowCBcrypt.h"
#include "bcrypt-kdf.h"
#include <CommonCrypto/CommonDigest.h>

static void xt_sha512(unsigned char *out, const unsigned char *pass, unsigned long long passlen) {
    CC_SHA512(pass, (CC_LONG)passlen, out);
}

int tf_bcrypt_pbkdf_shim(const unsigned char *pass, size_t passlen,
                         const uint8_t *salt, size_t saltlen,
                         uint8_t *key, size_t keylen, unsigned int rounds) {
    xt_set_crypto_hash_sha512(xt_sha512);
    return xt_bcrypt_pbkdf(pass, passlen, salt, saltlen, key, keylen, rounds);
}
