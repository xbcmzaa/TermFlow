#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <inttypes.h>

int
xt_bcrypt_pbkdf(const unsigned char *pass, size_t passlen, const uint8_t *salt, size_t saltlen,
                     uint8_t *key, size_t keylen, unsigned int rounds);

void (*xt_crypto_hash_sha512)(unsigned char *out, const unsigned char *pass, unsigned long long passlen);

void xt_set_crypto_hash_sha512(void (*hash_fun)(unsigned char *out, const unsigned char *pass, unsigned long long passlen));
