// Remote control over WiFi (issue #320). Listener, handshake, pairing and
// the sealed record transport; the wire format is in wifi_proto.h. The
// decrypted byte stream feeds RemoteControl's normal request parser, and
// responses come back through queueResponse(), so the command set is the
// same as over USB.
//
// Policy:
// - Off at boot. Only Lua on the device turns it on (Settings > Remote
//   control); the Lua bindings refuse while a WiFi command is running.
// - Turns itself off after the idle time (no authenticated record), when
//   WiFi disconnects or joins another network, and on reboot.
// - Accepts IPv4 clients from private / link-local ranges only, one at a
//   time. Unknown keys, bad records and handshake timeouts close the
//   socket without a reply; 5 failures lock out new connections for 60 s.
// - Everything runs on the loop task: no extra task, so a command never
//   overlaps with a USB command or Lua.
#pragma once

#include <cstddef>
#include <cstdint>

#include "wifi_proto.h"

class WifiRemote {
public:
    static WifiRemote& instance();

    // --- device-side control (Lua bindings) ---
    // Starts the listener. err gets a short ASCII reason on failure.
    bool enable(uint32_t idleMinutes, const char** err);
    void disable(const char* reason);
    bool enabled() const { return _listenFd >= 0; }
    bool clientConnected() const { return _state != State::None; }
    bool sessionActive() const { return _state == State::Session; }
    uint32_t idleMinutes() const { return _idleMs / 60000; }
    // Milliseconds until the idle auto-off; 0 when disabled.
    uint32_t idleLeftMs() const;
    // Peer address of the connected client (dotted quad) or "".
    const char* clientIp() const { return _clientIp; }

    // Pairing window: a client in pair mode is only answered while open.
    void openPairWindow(uint32_t ms);
    void closePairWindow();
    bool pairWindowOpen() const;
    // True while a pair request waits for the user; code = 6-digit code.
    bool pairPending(uint32_t& code) const;
    void pairDecide(bool accept);

    // Loads the NVS list on first use, so Settings shows it before the
    // listener was ever started.
    const ezremote::HostList& hosts() { loadHosts(); return _hosts; }
    bool forgetHost(size_t index);

    // --- RemoteControl side ---
    // Accept, handshake, receive and send. Call every loop pass.
    void service();
    // Next decrypted request byte, if any. Returns false when no byte is
    // ready or a response is still being sent.
    bool nextByte(uint8_t& b);
    // Queues one [STATUS:1][LEN:4][DATA] response for the session.
    void queueResponse(uint8_t status, const uint8_t* data, uint32_t len);
    // True while work is pending (bytes to send or to process).
    bool busy() const;
    // Changes every time a new session authenticates.
    uint32_t sessionId() const { return _sessionId; }

private:
    WifiRemote() = default;
    enum class State { None, WaitHello, WaitAuth, Session, PairWait, PairPending, Closing };

    void loadHosts();
    bool saveHosts();
    void acceptClient();
    void closeClient(bool failure);
    bool readSocket();
    bool sendRaw();
    bool sendRecord(const uint8_t* plain, size_t len);
    void handleRecord();
    void checkPolicy();
    void postChanged(const char* reason);
    void fail();

    int _listenFd = -1;
    int _fd = -1;
    State _state = State::None;
    uint32_t _stateSince = 0;
    char _clientIp[16] = {0};

    uint32_t _idleMs = 30 * 60000;
    uint32_t _lastActivity = 0;
    char _ssid[33] = {0};
    uint32_t _localIp = 0;

    uint32_t _pairUntil = 0;
    uint32_t _pairCode = 0;
    bool _pairDecided = false;
    bool _pairAccepted = false;

    uint32_t _sessionId = 0;
    uint8_t _failures = 0;
    uint32_t _lockoutUntil = 0;

    ezremote::HostList _hosts;
    bool _hostsLoaded = false;
    uint8_t _hostPub[32] = {};
    uint8_t _clientNonce[ezremote::kNonceLen] = {};
    uint8_t _serverNonce[ezremote::kNonceLen] = {};
    ezremote::Channel _rxCh;
    ezremote::Channel _txCh;
    ezremote::RecordReader* _reader = nullptr;

    // Socket receive staging.
    uint8_t _rx[1460];
    size_t _rxLen = 0;
    size_t _rxPos = 0;
    // Decrypted request bytes not yet handed to the parser.
    uint8_t* _plain = nullptr;
    size_t _plainLen = 0;
    size_t _plainPos = 0;
    // Plaintext response stream waiting to be sealed (PSRAM).
    uint8_t* _out = nullptr;
    size_t _outLen = 0;
    size_t _outPos = 0;
    // One sealed record being written to the socket.
    uint8_t* _rec = nullptr;
    size_t _recLen = 0;
    size_t _recPos = 0;
};
