/*
 * Argon2id for Relay: the reference implementation (vendor/), with every
 * symbol renamed so it can't clash with libsodium's or libtomcrypt's (see
 * vendor/README.md).
 */
#ifndef RELAY_ARGON2_H
#define RELAY_ARGON2_H

#include <stddef.h>
#include <stdint.h>

/* Argon2id v1.3 with one lane: t_cost passes over m_cost_kib KiB. The same
 * output as libsodium's crypto_pwhash(…, ARGON2ID13) with opslimit = t_cost
 * and memlimit = m_cost_kib × 1024. Returns 0 on success. */
int relay_argon2id_raw(uint32_t t_cost, uint32_t m_cost_kib,
                       const void *pwd, size_t pwdlen,
                       const void *salt, size_t saltlen,
                       void *out, size_t outlen);

#endif
