/*
 * The raw-hash path of the reference argon2.c (argon2_ctx), for Argon2id with
 * one lane. The rest of argon2.c (encoded hashes, verification) isn't needed.
 */
#include "relay_argon2.h"
#include "vendor/core.h"

int relay_argon2id_raw(uint32_t t_cost, uint32_t m_cost_kib,
                       const void *pwd, size_t pwdlen,
                       const void *salt, size_t saltlen,
                       void *out, size_t outlen) {
    argon2_context context;
    argon2_instance_t instance;
    uint32_t memory_blocks, segment_length;
    int result;

    if (pwdlen > ARGON2_MAX_PWD_LENGTH || saltlen > ARGON2_MAX_SALT_LENGTH ||
        outlen > ARGON2_MAX_OUTLEN) {
        return ARGON2_PWD_TOO_LONG;
    }

    context.out = (uint8_t *)out;
    context.outlen = (uint32_t)outlen;
    context.pwd = (uint8_t *)pwd;
    context.pwdlen = (uint32_t)pwdlen;
    context.salt = (uint8_t *)salt;
    context.saltlen = (uint32_t)saltlen;
    context.secret = NULL;
    context.secretlen = 0;
    context.ad = NULL;
    context.adlen = 0;
    context.t_cost = t_cost;
    context.m_cost = m_cost_kib;
    context.lanes = 1;
    context.threads = 1;
    context.allocate_cbk = NULL;
    context.free_cbk = NULL;
    context.flags = ARGON2_DEFAULT_FLAGS;
    context.version = ARGON2_VERSION_NUMBER;

    /* As argon2_ctx: validate, align memory, initialize, fill, finalize. */
    result = validate_inputs(&context);
    if (result != ARGON2_OK) {
        return result;
    }
    memory_blocks = context.m_cost;
    if (memory_blocks < 2 * ARGON2_SYNC_POINTS * context.lanes) {
        memory_blocks = 2 * ARGON2_SYNC_POINTS * context.lanes;
    }
    segment_length = memory_blocks / (context.lanes * ARGON2_SYNC_POINTS);
    memory_blocks = segment_length * (context.lanes * ARGON2_SYNC_POINTS);

    instance.version = context.version;
    instance.memory = NULL;
    instance.passes = context.t_cost;
    instance.memory_blocks = memory_blocks;
    instance.segment_length = segment_length;
    instance.lane_length = segment_length * ARGON2_SYNC_POINTS;
    instance.lanes = context.lanes;
    instance.threads = context.threads;
    instance.type = Argon2_id;

    result = initialize(&instance, &context);
    if (result != ARGON2_OK) {
        return result;
    }
    result = fill_memory_blocks(&instance);
    if (result != ARGON2_OK) {
        return result;
    }
    finalize(&context, &instance);
    return ARGON2_OK;
}
