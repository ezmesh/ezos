#!/usr/bin/env python3
"""Functional interoperability only: vendored libraries vs PyNaCl/libsodium."""
import ctypes as C
import pathlib
import subprocess
import tempfile
from nacl import pwhash, secret
ROOT = pathlib.Path(__file__).resolve().parents[3]
with tempfile.TemporaryDirectory() as d:
    wrapper = pathlib.Path(d) / 'wrapper.c'
    wrapper.write_text('''
#include "monocypher.h"
#include "tweetnacl.h"
#include <stdlib.h>
void randombytes(unsigned char *p, unsigned long long n) { abort(); }
void derive(unsigned char *out, const unsigned char *pass, unsigned n, const unsigned char *salt) {
 void *work = malloc(1024*1024);
 crypto_argon2_config c = {CRYPTO_ARGON2_ID,1024,3,1};
 crypto_argon2_inputs in = {pass,salt,n,16};
 crypto_argon2(out,32,work,c,in,crypto_argon2_no_extras);
 free(work);
}
int seal(unsigned char *out,const unsigned char *in,unsigned long long n,const unsigned char *nonce,const unsigned char *key) {
 return crypto_secretbox(out,in,n,nonce,key);
}
int openbox(unsigned char *out,const unsigned char *in,unsigned long long n,const unsigned char *nonce,const unsigned char *key) {
 return crypto_secretbox_open(out,in,n,nonce,key);
}
''')
    src = ROOT / 'src/util/backup_crypto'
    so = pathlib.Path(d) / 'crypto.so'
    subprocess.run(['cc','-shared','-fPIC','-O2','-I'+str(src),str(wrapper),str(src/'monocypher.c'),str(src/'tweetnacl.c'),'-o',str(so)],check=True)
    lib=C.CDLL(str(so))
    lib.derive.argtypes=[C.c_void_p,C.c_char_p,C.c_uint,C.c_char_p]
    for name in ('seal','openbox'):
        getattr(lib,name).argtypes=[C.c_void_p,C.c_char_p,C.c_ulonglong,C.c_char_p,C.c_char_p]
    salt=bytes(range(16)); nonce=bytes(range(24)); password=b'functional-test-passphrase'
    key=C.create_string_buffer(32)
    lib.derive(key,password,len(password),salt)
    expected=pwhash.argon2id.kdf(32,password,salt,opslimit=3,memlimit=1024*1024)
    assert key.raw==expected
    box=secret.SecretBox(expected)
    for data in (b'',b'backup interoperability',bytes(range(256))*300):
        padded=b'\0'*32+data
        out=C.create_string_buffer(len(padded))
        assert lib.seal(out,padded,len(padded),nonce,key.raw)==0
        wire=out.raw[16:]
        assert wire==box.encrypt(data,nonce).ciphertext
        assert box.decrypt(wire,nonce)==data
        restored=C.create_string_buffer(len(padded))
        assert lib.openbox(restored,b'\0'*16+wire,len(padded),nonce,key.raw)==0
        assert restored.raw[32:]==data
    print('Argon2id v19 and XSalsa20-Poly1305 interoperability: PASS')
