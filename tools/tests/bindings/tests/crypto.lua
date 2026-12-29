-- ez.crypto (src/lua/bindings/crypto_bindings.cpp).
--
-- The primitives are OpenSSL here and PSA on the device, so the
-- known-answer values (FIPS, RFC and independently computed vectors) check
-- that the binding passes the right bytes, lengths and argument order, and
-- returns the result in the documented form.

local c = ez.crypto
local hex, unhex = t.hex, t.unhex

t.test("sha256 known answers", function()
    t.eq(hex(c.sha256("abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    t.eq(hex(c.sha256("")), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    t.eq(#c.sha256("a\0b"), 32)
    t.ok(c.sha256("a\0b") ~= c.sha256("a"), "bytes after a NUL are hashed")
    t.raises(function() c.sha256() end, "Expected 1 arguments")
end)

t.test("sha512 known answer", function()
    t.eq(hex(c.sha512("abc")),
        "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a" ..
        "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")
end)

t.test("hmac_sha256 takes (key, data): RFC 4231 test case 2", function()
    t.eq(hex(c.hmac_sha256("Jefe", "what do ya want for nothing?")),
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
    t.raises(function() c.hmac_sha256("key") end, "Expected 2 arguments")
end)

t.test("aes128_ecb known answer: FIPS-197 appendix C.1", function()
    local key = unhex("000102030405060708090a0b0c0d0e0f")
    local pt = unhex("00112233445566778899aabbccddeeff")
    local ct = c.aes128_ecb_encrypt(key, pt)
    t.eq(hex(ct), "69c4e0d86a7b0430d8cdb78070b4c55a")
    t.eq(c.aes128_ecb_decrypt(key, ct), pt)
end)

t.test("aes128_ecb_encrypt zero-pads to whole blocks", function()
    local key = unhex("000102030405060708090a0b0c0d0e0f")
    local ct = c.aes128_ecb_encrypt(key, "hello")
    t.eq(hex(ct), "a3a5fcf64804dbb99b2781aebfe338c9")
    t.eq(c.aes128_ecb_decrypt(key, ct), "hello" .. string.rep("\0", 11), "decrypt keeps the padding")
    t.eq(#c.aes128_ecb_encrypt(key, string.rep("x", 16)), 16, "a whole block gets no extra block")
    t.eq(#c.aes128_ecb_encrypt(key, string.rep("x", 17)), 32)
    t.eq(#c.aes128_ecb_encrypt(key, ""), 16, "empty input encrypts one zero block")
end)

t.test("aes128_ecb argument errors return nil and a message", function()
    local key = string.rep("k", 16)
    t.eq({ c.aes128_ecb_encrypt("short", "data") }, { nil, "Key must be 16 bytes" })
    t.eq({ c.aes128_ecb_decrypt(string.rep("k", 17), string.rep("x", 16)) }, { nil, "Key must be 16 bytes" })
    local res, err = c.aes128_ecb_decrypt(key, string.rep("x", 15))
    t.eq(res, nil)
    t.eq(type(err), "string")
    res, err = c.aes128_ecb_decrypt(key, "")
    t.eq(res, nil)
    t.eq(type(err), "string")
end)

t.test("aes_gcm_encrypt known answers", function()
    local key = unhex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
    local nonce = unhex("000102030405060708090a0b")
    t.eq(hex(c.aes_gcm_encrypt(key, nonce, "attack at dawn", "hdr")),
        "2676a27aa68ee27af961f3eac687" .. "702dd9ec9b76edbd8d031030cfcde84f")
    -- NIST GCM test case 1: zero key and nonce, empty message, tag only.
    t.eq(hex(c.aes_gcm_encrypt(string.rep("\0", 16), string.rep("\0", 12), "")),
        "58e2fccefa7e3061367f1d57a4e7455a")
end)

t.test("aes_gcm round trip and authentication", function()
    local key, nonce = string.rep("K", 32), string.rep("N", 12)
    local sealed = c.aes_gcm_encrypt(key, nonce, "secret message", "aad")
    t.eq(#sealed, #"secret message" + 16)
    t.eq(c.aes_gcm_decrypt(key, nonce, sealed, "aad"), "secret message")
    t.eq(c.aes_gcm_decrypt(key, nonce, sealed, "other aad"), nil, "wrong aad")
    t.eq(c.aes_gcm_decrypt(key, nonce, sealed), nil, "missing aad")
    t.eq(c.aes_gcm_decrypt(string.rep("X", 32), nonce, sealed, "aad"), nil, "wrong key")
    t.eq(c.aes_gcm_decrypt(key, string.rep("M", 12), sealed, "aad"), nil, "wrong nonce")
    local flipped = sealed:sub(1, 3) .. string.char(sealed:byte(4) ~ 1) .. sealed:sub(5)
    t.eq(c.aes_gcm_decrypt(key, nonce, flipped, "aad"), nil, "one flipped ciphertext bit")
    t.eq(c.aes_gcm_decrypt(key, nonce, sealed:sub(1, -2), "aad"), nil, "truncated tag")
    -- No aad and an explicit nil aad are the same thing.
    local plain = c.aes_gcm_encrypt(key, nonce, "x")
    t.eq(c.aes_gcm_encrypt(key, nonce, "x", nil), plain)
    t.eq(c.aes_gcm_decrypt(key, nonce, plain, nil), "x")
end)

t.test("aes_gcm rejects bad key, nonce and ciphertext sizes", function()
    local nonce = string.rep("N", 12)
    for _, n in ipairs({ 0, 15, 17, 31, 33 }) do
        local res, err = c.aes_gcm_encrypt(string.rep("K", n), nonce, "x")
        t.eq(res, nil, "key of " .. n .. " bytes")
        t.eq(type(err), "string")
        t.eq(c.aes_gcm_decrypt(string.rep("K", n), nonce, string.rep("c", 32)), nil)
    end
    for _, n in ipairs({ 16, 24, 32 }) do
        t.eq(#c.aes_gcm_encrypt(string.rep("K", n), nonce, "x"), 17)
    end
    for _, n in ipairs({ 0, 17 }) do
        t.eq(c.aes_gcm_encrypt(string.rep("K", 16), string.rep("N", n), "x"), nil, "nonce of " .. n)
        t.eq(c.aes_gcm_decrypt(string.rep("K", 16), string.rep("N", n), string.rep("c", 32)), nil)
    end
    t.eq(c.aes_gcm_decrypt(string.rep("K", 16), nonce, string.rep("c", 15)), nil, "shorter than a tag")
    t.eq(c.aes_gcm_encrypt(string.rep("K", 16), nonce), nil, "two arguments")
    t.eq(c.aes_gcm_decrypt(string.rep("K", 16), nonce), nil, "two arguments")
end)

t.test("pbkdf2_sha256 known answers", function()
    t.eq(hex(c.pbkdf2_sha256("password", "salt", 2, 32)),
        "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43")
    t.eq(hex(c.pbkdf2_sha256("password", "salt", 4096, 20)), "c5e478d59288c841aa530db6845c4c8d962893a0")
    t.eq(#c.pbkdf2_sha256("p", "s", 1, 512), 512)
end)

t.test("pbkdf2_sha256 argument limits", function()
    t.eq({ c.pbkdf2_sha256("p", "s", 0, 32) }, { nil, "iterations must be >= 1" })
    t.eq({ c.pbkdf2_sha256("p", "s", 1, 0) }, { nil, "length must be 1..512" })
    t.eq({ c.pbkdf2_sha256("p", "s", 1, 513) }, { nil, "length must be 1..512" })
    t.eq({ c.pbkdf2_sha256("p", "", 1, 32) }, { nil, "salt must be non-empty" })
end)

t.test("ed25519_verify takes (pubkey, message, signature): RFC 8032 test 2", function()
    local pub = unhex("3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c")
    local sig = unhex("92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da" ..
                      "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00")
    t.eq(c.ed25519_verify(pub, "\x72", sig), true)
    t.eq(c.ed25519_verify(pub, "\x73", sig), false, "another message")
    t.eq(c.ed25519_verify(pub, "", sig), false)
    local bad_sig = sig:sub(1, 10) .. string.char(sig:byte(11) ~ 0x80) .. sig:sub(12)
    t.eq(c.ed25519_verify(pub, "\x72", bad_sig), false, "one flipped signature bit")
    t.eq(c.ed25519_verify(string.rep("\0", 32), "\x72", sig), false, "another key")
    t.eq(c.ed25519_verify(pub:sub(1, 31), "\x72", sig), false, "short key")
    t.eq(c.ed25519_verify(pub, "\x72", sig .. "\0"), false, "long signature")
    t.eq(c.ed25519_verify(pub, "\x72", sig:sub(1, 63)), false, "short signature")
    t.raises(function() c.ed25519_verify(pub, "\x72") end, "string expected")
end)

t.test("channel keys", function()
    t.eq(hex(c.public_channel_key()), "8b3387e9c5cdea6ac9e5edbaa115cd72")
    -- First 16 bytes of SHA-256 of the name.
    t.eq(hex(c.derive_channel_key("#test")), "9cd8fcf22a47333b591d96a2b848b73f")
    -- First byte of SHA-256 of the key.
    t.eq(c.channel_hash(c.public_channel_key()), 0x11)
    t.eq(math.type(c.channel_hash("anything")), "integer")
end)

t.test("bytes_to_hex and hex_to_bytes", function()
    t.eq(c.bytes_to_hex("\0\1\127\128\255"), "00017f80ff")
    t.eq(c.bytes_to_hex(""), "")
    t.eq(c.hex_to_bytes("00017f80ff"), "\0\1\127\128\255")
    t.eq(c.hex_to_bytes("DeadBEEF"), "\xde\xad\xbe\xef", "either case")
    t.eq(c.hex_to_bytes(""), "")
    t.eq({ c.hex_to_bytes("abc") }, { nil, "Hex string must have even length" })
    t.eq({ c.hex_to_bytes("zz") }, { nil, "Invalid hex character" })
    t.eq({ c.hex_to_bytes("0g") }, { nil, "Invalid hex character" })
    t.eq({ c.hex_to_bytes("0 ") }, { nil, "Invalid hex character" })
    local all = {}
    for i = 0, 255 do all[#all + 1] = string.char(i) end
    all = table.concat(all)
    t.eq(c.hex_to_bytes(c.bytes_to_hex(all)), all)
end)

t.test("base64 known answers (RFC 4648) and round trip", function()
    local vectors = { [""] = "", f = "Zg==", fo = "Zm8=", foo = "Zm9v", foob = "Zm9vYg==",
                      fooba = "Zm9vYmE=", foobar = "Zm9vYmFy" }
    for plain, encoded in pairs(vectors) do
        t.eq(c.base64_encode(plain), encoded)
        t.eq(c.base64_decode(encoded), plain)
    end
    t.eq(c.base64_encode("\0\255\254"), "AP/+")
    local all = {}
    for i = 0, 255 do all[#all + 1] = string.char(i) end
    all = table.concat(all)
    t.eq(c.base64_decode(c.base64_encode(all)), all)
end)

t.test("base64_decode rejects characters outside the alphabet", function()
    -- Only invalid characters are checked: how incomplete padding is
    -- treated is decided by mbedTLS on the device and by a shim here.
    for _, bad in ipairs({ "Zm9v!", "@@@@", "Zm9v\1Zm9v", "Zm9v-_" }) do
        local res, err = c.base64_decode(bad)
        t.eq(res, nil, bad)
        t.eq(err, "Base64 decode failed")
    end
end)

t.test("random_bytes returns the requested count", function()
    for _, n in ipairs({ 1, 16, 255, 256 }) do
        t.eq(#c.random_bytes(n), n)
    end
    t.ok(c.random_bytes(32) ~= c.random_bytes(32), "two draws differ")
    t.eq({ c.random_bytes(0) }, { nil, "Count must be 1-256" })
    t.eq({ c.random_bytes(257) }, { nil, "Count must be 1-256" })
    t.eq({ c.random_bytes(-1) }, { nil, "Count must be 1-256" })
end)

t.test("random_int stays inside the inclusive range and reaches both ends", function()
    local seen = {}
    for _ = 1, 400 do
        local v = c.random_int(3, 6)
        t.eq(math.type(v), "integer")
        t.ok(v >= 3 and v <= 6, "value " .. v .. " outside 3..6")
        seen[v] = true
    end
    t.ok(seen[3] and seen[4] and seen[5] and seen[6], "every value of a small range turns up")
    t.eq(c.random_int(9, 9), 9)
    t.eq(c.random_int(0, 0), 0)
    for _ = 1, 50 do
        local v = c.random_int(0, math.maxinteger)
        t.ok(v >= 0, "the full non-negative range never goes negative")
    end
    t.eq({ c.random_int(5, 4) }, { nil, "min must be >= 0 and <= max" })
    t.eq({ c.random_int(-1, 4) }, { nil, "min must be >= 0 and <= max" })
    t.raises(function() c.random_int(1) end, "Expected 2 arguments")
end)

t.test("store_pubkey returns the embedded store key and the dev-build flag", function()
    local pub, dev = c.store_pubkey()
    t.eq(c.bytes_to_hex(pub):lower(),
        "36b05e452ce80ce8bea5f61c4e3ed0e495fe04ea2e91d6cf4f685a2b6a0ef61b")
    t.eq(dev, false)
end)
