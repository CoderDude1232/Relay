# Argon2 reference implementation (vendored)

Unmodified files from https://github.com/P-H-C/phc-winner-argon2 at tag
`20190702` (CC0 1.0 or Apache 2.0, see `LICENSE`): `argon2.h`, `core.c`,
`core.h`, `ref.c` and `blake2/` (`blake2b.c`, `blake2.h`, `blake2-impl.h`,
`blamka-round-ref.h`). `thread.h` is an empty stand-in (built with
`ARGON2_NO_THREADS`). `argon2.c` (encoded hashes, verification) isn't used;
`../relay_argon2.c` is its raw-hash path.

Why it's here: SQLCipher bundles libtomcrypt, whose `blake2b_init` has the
same name as libsodium's internal one and a different signature, and the
linker binds libsodium's Argon2id to libtomcrypt's, which crashes. Every
global symbol here is renamed with a `relay_argon2_` prefix through defines
in `SecureStorage/Package.swift`, so nothing can clash with either library.

SHA-256 of the files as downloaded:

```
72a93deebc5fd76bec0c6d300a2d92b500fb354b26babbddbc6d8b88681e663d  argon2.c (not vendored)
df20cb726a2fe6bccc736b81ea0d86219766a0d17f1794c19e048a34830ca1cc  argon2.h
8ac91f1f57d94235f8de0069b7809be1deb365c3b37adb8e30423cd364aff09a  blake2/blake2-impl.h
3c2de197dd23179f78c57deac7b73a6049778bf651c5db57e508b2cfce5e7559  blake2/blake2.h
52519ccbc1e48f489ff444091f630d05dadcc8f1ee61c5b7361e3a9618299c9a  blake2/blake2b.c
bcfdcf785218cf897f05b144e80b659e611188fee3887d533bdcb7a6aa4c336b  blake2/blamka-round-ref.h
0f53eb2370f8971f04fcf043b8083bf81d1530c48b2ead71c0b6c4e22a01aeec  core.c
c9665623cb3d306f63b6a3effd87bcfab971c28253c77e111445e42c1523235e  core.h
4ec47b080c22f4ee416b9dbcfae70ee6007fcfba427f870d7b84395846fa1bc7  ref.c
220f8736a89ff51c92ef3d497f413b48e6cf1df3d6278bc909c6308c78e1718e  LICENSE
```
