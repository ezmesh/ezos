#include "wifi_remote.h"

#include <Arduino.h>
#include <Preferences.h>
#include <WiFi.h>
#include <Crypto.h>  // clean(): wipe that the compiler cannot elide
#include <esp_heap_caps.h>
#include <esp_random.h>
#include <lwip/sockets.h>

#include <cerrno>
#include <cstring>
#include <new>

#include "../lua/bindings/bus_bindings.h"
#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "../util/log.h"

extern MeshCore* mesh;  // defined in main.cpp

namespace {

constexpr const char* kNs = "ezremote";
constexpr const char* kHostsKey = "hosts";
constexpr uint32_t kHelloTimeoutMs = 5000;
constexpr uint32_t kAuthTimeoutMs = 10000;
constexpr uint32_t kPairDecisionMs = 90000;
constexpr uint8_t kMaxFailures = 5;
constexpr uint32_t kLockoutMs = 60000;
constexpr size_t kSendBudget = 32 * 1024;

bool sha256(const uint8_t* d, size_t n, uint8_t out[32]) { return ezcrypto::sha256(d, n, out); }
bool gcmEnc(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad, size_t aadLen,
            const uint8_t* pt, size_t ptLen, uint8_t* out) {
    return ezcrypto::aesGcmEncrypt(key, 16, nonce, 12, aad, aadLen, pt, ptLen, out);
}
bool gcmDec(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad, size_t aadLen,
            const uint8_t* ct, size_t ctLen, uint8_t* out) {
    return ezcrypto::aesGcmDecrypt(key, 16, nonce, 12, aad, aadLen, ct, ctLen, out);
}
const ezremote::Crypto kCrypto = {sha256, gcmEnc, gcmDec};

void* psAlloc(size_t n) {
    void* p = heap_caps_malloc(n, MALLOC_CAP_SPIRAM);
    return p ? p : malloc(n);
}

}  // namespace

WifiRemote& WifiRemote::instance() {
    static WifiRemote inst;
    return inst;
}

void WifiRemote::loadHosts() {
    if (_hostsLoaded) return;
    _hostsLoaded = true;
    Preferences prefs;
    if (!prefs.begin(kNs, true)) return;
    uint8_t blob[ezremote::kHostBlobLen];
    size_t n = prefs.getBytesLength(kHostsKey);
    if (n > 0 && n <= sizeof(blob)) {
        prefs.getBytes(kHostsKey, blob, n);
        if (!_hosts.deserialize(blob, n)) LOG("WifiRemote", "paired host list corrupt");
    }
    prefs.end();
}

bool WifiRemote::saveHosts() {
    uint8_t blob[ezremote::kHostBlobLen];
    size_t n = _hosts.serialize(blob);
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return false;
    bool ok = prefs.putBytes(kHostsKey, blob, n) == n;
    prefs.end();
    return ok;
}

bool WifiRemote::forgetHost(size_t index) {
    loadHosts();
    if (!_hosts.remove(index)) return false;
    // A connected session may belong to the removed host: end it.
    if (_fd >= 0) closeClient(false);
    return saveHosts();
}

bool WifiRemote::enable(uint32_t idleMinutes, const char** err) {
    loadHosts();
    if (idleMinutes < 1) idleMinutes = 1;
    if (idleMinutes > 24 * 60) idleMinutes = 24 * 60;
    _idleMs = idleMinutes * 60000;
    _lastActivity = millis();
    if (enabled()) return true;
    if (WiFi.status() != WL_CONNECTED) { *err = "WiFi not connected"; return false; }
    if (!mesh || mesh->getIdentity().isLocked()) { *err = "Identity locked"; return false; }
    if (!_reader) {
        void* mem = psAlloc(sizeof(ezremote::RecordReader));
        _plain = (uint8_t*)psAlloc(ezremote::kMaxPlain);
        _rec = (uint8_t*)psAlloc(ezremote::kMaxRecord + 2);
        if (!mem || !_plain || !_rec) {
            free(mem); free(_plain); free(_rec);
            _plain = _rec = nullptr;
            *err = "Out of memory";
            return false;
        }
        _reader = new (mem) ezremote::RecordReader();
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { *err = "socket failed"; return false; }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(ezremote::kPort);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, (sockaddr*)&addr, sizeof(addr)) < 0 || listen(fd, 1) < 0) {
        close(fd);
        *err = "bind failed";
        return false;
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    _listenFd = fd;
    strlcpy(_ssid, WiFi.SSID().c_str(), sizeof(_ssid));
    _localIp = (uint32_t)WiFi.localIP();
    _failures = 0;
    _lockoutUntil = 0;
    LOG("WifiRemote", "listening on %s:%u", WiFi.localIP().toString().c_str(),
        (unsigned)ezremote::kPort);
    postChanged("enabled");
    return true;
}

void WifiRemote::disable(const char* reason) {
    if (_fd >= 0) closeClient(false);
    closePairWindow();
    if (_listenFd >= 0) {
        close(_listenFd);
        _listenFd = -1;
        LOG("WifiRemote", "off (%s)", reason);
        postChanged(reason);
    }
}

uint32_t WifiRemote::idleLeftMs() const {
    if (!enabled()) return 0;
    uint32_t used = millis() - _lastActivity;
    return used >= _idleMs ? 0 : _idleMs - used;
}

void WifiRemote::openPairWindow(uint32_t ms) { _pairUntil = millis() + ms; if (!_pairUntil) _pairUntil = 1; }

void WifiRemote::closePairWindow() {
    _pairUntil = 0;
    if (_state == State::PairPending || _state == State::PairWait) {
        _pairDecided = true;
        _pairAccepted = false;
    }
}

bool WifiRemote::pairWindowOpen() const {
    return _pairUntil != 0 && (int32_t)(_pairUntil - millis()) > 0;
}

bool WifiRemote::pairPending(uint32_t& code) const {
    if (_state != State::PairPending || _pairDecided) return false;
    code = _pairCode;
    return true;
}

void WifiRemote::pairDecide(bool accept) {
    if (_state != State::PairPending) return;
    _pairDecided = true;
    _pairAccepted = accept;
}

void WifiRemote::postChanged(const char* reason) {
    bool on = enabled();
    bool client = sessionActive();
    std::string r = reason ? reason : "";
    MessageBus::instance().postTable("remote/changed", [on, client, r](lua_State* L) {
        lua_newtable(L);
        lua_pushboolean(L, on);
        lua_setfield(L, -2, "enabled");
        lua_pushboolean(L, client);
        lua_setfield(L, -2, "client");
        lua_pushstring(L, r.c_str());
        lua_setfield(L, -2, "reason");
    });
}

void WifiRemote::fail() {
    if (++_failures >= kMaxFailures) {
        _failures = 0;
        _lockoutUntil = millis() + kLockoutMs;
        if (!_lockoutUntil) _lockoutUntil = 1;
        LOG("WifiRemote", "too many failures; ignoring clients for 60 s");
    }
}

void WifiRemote::closeClient(bool failure) {
    bool wasSession = _state == State::Session;
    if (_fd >= 0) close(_fd);
    _fd = -1;
    _state = State::None;
    _rxCh.wipe();
    _txCh.wipe();
    if (_reader) _reader->reset();
    _rxLen = _rxPos = 0;
    _plainLen = _plainPos = 0;
    free(_out);
    _out = nullptr;
    _outLen = _outPos = 0;
    _recLen = _recPos = 0;
    _clientIp[0] = 0;
    _pairDecided = false;
    clean(_hostPub, sizeof(_hostPub));
    if (failure) fail();
    if (wasSession) postChanged("disconnected");
}

void WifiRemote::acceptClient() {
    sockaddr_in addr = {};
    socklen_t alen = sizeof(addr);
    int fd = accept(_listenFd, (sockaddr*)&addr, &alen);
    if (fd < 0) return;
    uint32_t peer = ntohl(addr.sin_addr.s_addr);
    bool locked = _lockoutUntil != 0 && (int32_t)(_lockoutUntil - millis()) > 0;
    if (!locked) _lockoutUntil = 0;
    // A host that runs one command per process reconnects right after
    // closing; its FIN may not have been read yet. Drop the old socket if
    // the peer is gone so the new connection is not refused.
    if (_fd >= 0) {
        uint8_t b;
        if (recv(_fd, &b, 1, MSG_PEEK | MSG_DONTWAIT) == 0) closeClient(false);
    }
    if (_fd >= 0 || locked || addr.sin_family != AF_INET || !ezremote::isLanAddress(peer)) {
        close(fd);
        return;
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    _fd = fd;
    _state = State::WaitHello;
    _stateSince = millis();
    snprintf(_clientIp, sizeof(_clientIp), "%u.%u.%u.%u", (unsigned)(peer >> 24),
             (unsigned)((peer >> 16) & 0xFF), (unsigned)((peer >> 8) & 0xFF),
             (unsigned)(peer & 0xFF));
}

bool WifiRemote::readSocket() {
    if (_fd < 0) return false;
    if (_reader->ready()) return true;
    for (;;) {
        if (_rxPos == _rxLen) {
            int n = recv(_fd, _rx, sizeof(_rx), MSG_DONTWAIT);
            if (n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK)) {
                closeClient(_state != State::Session && _state != State::Closing);
                return false;
            }
            if (n < 0) return false;
            _rxLen = n;
            _rxPos = 0;
        }
        _rxPos += _reader->feed(_rx + _rxPos, _rxLen - _rxPos);
        if (_reader->error()) {
            closeClient(true);
            return false;
        }
        if (_reader->ready()) return true;
    }
}

bool WifiRemote::sendRaw() {
    size_t budget = kSendBudget;
    while (_fd >= 0 && budget > 0) {
        if (_recPos < _recLen) {
            int n = send(_fd, _rec + _recPos, _recLen - _recPos, MSG_DONTWAIT);
            if (n > 0) {
                _recPos += n;
                budget = budget > (size_t)n ? budget - n : 0;
                continue;
            }
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return true;
            closeClient(false);
            return false;
        }
        if (_out && _outPos < _outLen) {
            size_t chunk = _outLen - _outPos;
            if (chunk > ezremote::kMaxPlain) chunk = ezremote::kMaxPlain;
            _recLen = _txCh.seal(_out + _outPos, chunk, _rec, ezremote::kMaxRecord + 2);
            _recPos = 0;
            if (_recLen == 0) { closeClient(false); return false; }
            _outPos += chunk;
            if (_outPos == _outLen) {
                free(_out);
                _out = nullptr;
                _outLen = _outPos = 0;
            }
            continue;
        }
        break;
    }
    return true;
}

bool WifiRemote::sendRecord(const uint8_t* plain, size_t len) {
    if (_recPos < _recLen) return false;
    _recLen = _txCh.seal(plain, len, _rec, ezremote::kMaxRecord + 2);
    _recPos = 0;
    return _recLen != 0;
}

void WifiRemote::handleRecord() {
    const uint8_t* body = _reader->body();
    size_t len = _reader->bodyLen();
    switch (_state) {
        case State::WaitHello: {
            ezremote::HelloC h;
            bool ok = ezremote::parseHelloC(body, len, h);
            _reader->next();
            if (ok && h.mode == ezremote::kModeSession) ok = _hosts.contains(h.hostPub);
            if (ok && h.mode == ezremote::kModePair) ok = pairWindowOpen();
            uint8_t shared[32];
            if (ok) ok = mesh && mesh->getIdentity().calcSharedSecret(h.hostPub, shared);
            if (!ok) {
                closeClient(true);
                return;
            }
            memcpy(_hostPub, h.hostPub, 32);
            memcpy(_clientNonce, h.nonce, ezremote::kNonceLen);
            esp_fill_random(_serverNonce, sizeof(_serverNonce));
            const uint8_t* devPub = mesh->getIdentity().getPublicKey();
            ezremote::SessionKeys keys;
            ok = ezremote::deriveKeys(kCrypto, shared, _hostPub, devPub, _clientNonce,
                                      _serverNonce, keys);
            clean(shared, sizeof(shared));
            if (!ok) { closeClient(false); return; }
            _rxCh.init(&kCrypto, keys.c2s, true);
            _txCh.init(&kCrypto, keys.s2c, false);
            clean(&keys, sizeof(keys));
            size_t n = ezremote::buildHelloS(devPub, _serverNonce, _rec + 2,
                                             ezremote::kMaxRecord);
            _rec[0] = (uint8_t)n;
            _rec[1] = (uint8_t)(n >> 8);
            _recLen = n + 2;
            _recPos = 0;
            _state = h.mode == ezremote::kModePair ? State::PairWait : State::WaitAuth;
            _stateSince = millis();
            return;
        }
        case State::WaitAuth:
        case State::Session: {
            size_t plainLen = 0;
            bool ok = _rxCh.open(body, len, _plain, plainLen);
            _reader->next();
            if (!ok) {
                closeClient(true);
                return;
            }
            _plainLen = plainLen;
            _plainPos = 0;
            _lastActivity = millis();
            if (_state == State::WaitAuth) {
                _state = State::Session;
                _sessionId++;
                _failures = 0;
                LOG("WifiRemote", "session from %s", _clientIp);
                postChanged("connected");
            }
            return;
        }
        case State::PairWait: {
            // "PAIR" || reveal: the reveal must open the commitment the
            // host sent as its HELLO nonce.
            uint8_t plain[4 + ezremote::kNonceLen + 8];
            size_t plainLen = 0;
            bool ok = len <= sizeof(plain) + ezremote::kTagLen &&
                      _rxCh.open(body, len, plain, plainLen);
            _reader->next();
            uint8_t commit[ezremote::kNonceLen];
            ok = ok && plainLen == 4 + ezremote::kNonceLen && memcmp(plain, "PAIR", 4) == 0 &&
                 ezremote::pairCommit(kCrypto, plain + 4, commit) &&
                 memcmp(commit, _clientNonce, ezremote::kNonceLen) == 0;
            if (!ok) {
                closeClient(true);
                return;
            }
            _pairCode = ezremote::confirmCode(kCrypto, mesh->getIdentity().getPublicKey(),
                                              _hostPub, _serverNonce, plain + 4);
            _pairDecided = false;
            _state = State::PairPending;
            _stateSince = millis();
            uint32_t code = _pairCode;
            MessageBus::instance().postTable("remote/pair_request", [code](lua_State* L) {
                char buf[8];
                snprintf(buf, sizeof(buf), "%06u", (unsigned)code);
                lua_newtable(L);
                lua_pushstring(L, buf);
                lua_setfield(L, -2, "code");
            });
            return;
        }
        default:
            // PairPending / Closing: the host has nothing to say here.
            _reader->next();
            return;
    }
}

void WifiRemote::checkPolicy() {
    static uint32_t lastCheck = 0;
    uint32_t now = millis();
    if (now - _lastActivity >= _idleMs) {
        disable("idle");
        return;
    }
    if (now - lastCheck < 1000) return;
    lastCheck = now;
    if (WiFi.status() != WL_CONNECTED) {
        disable("wifi");
        return;
    }
    if ((uint32_t)WiFi.localIP() != _localIp || strcmp(WiFi.SSID().c_str(), _ssid) != 0) {
        disable("network");
    }
}

void WifiRemote::service() {
    if (!enabled()) return;
    checkPolicy();
    if (!enabled()) return;
    acceptClient();
    if (_fd < 0) return;

    uint32_t age = millis() - _stateSince;
    switch (_state) {
        case State::WaitHello:
            if (age > kHelloTimeoutMs) { closeClient(true); return; }
            if (readSocket()) handleRecord();
            break;
        case State::WaitAuth:
            if (age > kAuthTimeoutMs) { closeClient(true); return; }
            if (readSocket()) handleRecord();
            break;
        case State::PairWait:
            if (age > kAuthTimeoutMs) { closeClient(true); return; }
            if (readSocket()) handleRecord();
            break;
        case State::PairPending:
            if (!_pairDecided && (age > kPairDecisionMs || !pairWindowOpen())) {
                _pairDecided = true;
                _pairAccepted = false;
            }
            if (_pairDecided && _recPos == _recLen) {
                bool stored = _pairAccepted && _hosts.add(_hostPub) && saveHosts();
                if (stored) {
                    LOG("WifiRemote", "paired a new host");
                    _pairUntil = 0;
                }
                sendRecord((const uint8_t*)(stored ? "OK" : "NO"), 2);
                _state = State::Closing;
                _stateSince = millis();
                postChanged(stored ? "paired" : "pair_rejected");
            } else if (readSocket()) {
                handleRecord();
            }
            break;
        case State::Closing:
            if (_recPos == _recLen || age > kHelloTimeoutMs) { closeClient(false); return; }
            break;
        case State::Session:
        case State::None:
            break;
    }
    if (_fd >= 0) sendRaw();
}

bool WifiRemote::nextByte(uint8_t& b) {
    if (_state != State::Session) return false;
    if (_plainPos >= _plainLen) {
        // One response at a time: wait until the last one is on the wire.
        if (_out || _recPos < _recLen) return false;
        if (!readSocket()) return false;
        handleRecord();
        if (_state != State::Session || _plainPos >= _plainLen) return false;
    }
    b = _plain[_plainPos++];
    return true;
}

void WifiRemote::queueResponse(uint8_t status, const uint8_t* data, uint32_t len) {
    if (_state != State::Session) return;
    size_t keep = _outLen - _outPos;
    size_t total = keep + 5 + len;
    uint8_t* buf = (uint8_t*)psAlloc(total);
    if (!buf) {
        LOG("WifiRemote", "response dropped: out of memory");
        closeClient(false);
        return;
    }
    if (keep) memcpy(buf, _out + _outPos, keep);
    uint8_t* p = buf + keep;
    p[0] = status;
    p[1] = (uint8_t)len;
    p[2] = (uint8_t)(len >> 8);
    p[3] = (uint8_t)(len >> 16);
    p[4] = (uint8_t)(len >> 24);
    if (len && data) memcpy(p + 5, data, len);
    free(_out);
    _out = buf;
    _outLen = total;
    _outPos = 0;
    _lastActivity = millis();
}

bool WifiRemote::busy() const {
    return _fd >= 0 && (_out != nullptr || _recPos < _recLen || _plainPos < _plainLen);
}
