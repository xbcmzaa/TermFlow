#ifndef TERMFLOW_CBCRYPT_H
#define TERMFLOW_CBCRYPT_H

#include <stddef.h>
#include <stdint.h>

/// OpenSSH bcrypt_pbkdf（口令派生，供加密私钥解密）
/// 返回 0 = 成功
int tf_bcrypt_pbkdf_shim(const unsigned char *pass, size_t passlen,
                         const uint8_t *salt, size_t saltlen,
                         uint8_t *key, size_t keylen, unsigned int rounds);

#endif
