# Backup crypto dependencies

Unmodified upstream sources:
- Monocypher 4.0.2, `src/monocypher.{c,h}`, BSD-2-Clause OR CC0
  (license included in each source): https://github.com/LoupVaillant/Monocypher/tree/4.0.2
- TweetNaCl 20140427, `tweetnacl.{c,h}`, public domain:
  https://tweetnacl.cr.yp.to/software.html

Only Argon2id and XSalsa20-Poly1305 secretbox are used by backup bindings.
The linker discards unused functions. No cryptographic primitives are modified.
