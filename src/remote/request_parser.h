#pragma once
#include <cstdint>
#include <cstddef>
// Byte framing only: callbacks own allocation, dispatch and errors.
class RequestParser {
public:
    static constexpr size_t PAYLOAD_CAP = 16384;
    static constexpr uint32_t CMD_TIMEOUT_MS = 100;
    void expire(uint32_t now, bool available) {
        if (_state != State::WAIT_CMD && !available &&
            uint32_t(now - _lastByteTime) > CMD_TIMEOUT_MS) _state = State::WAIT_CMD;
    }
    template<class Ensure, class Complete, class Error>
    void feed(uint8_t byte, uint32_t now, uint8_t*& payload,
              Ensure ensurePayload, Complete complete, Error error) {
        _lastByteTime = now;
        switch (_state) {
            case State::WAIT_CMD:
                _cmd = byte;
                _state = State::WAIT_LEN1;
                break;

            case State::WAIT_LEN1:
                _payloadLen = byte;
                _state = State::WAIT_LEN2;
                break;

            case State::WAIT_LEN2:
                _payloadLen |= (uint16_t)byte << 8;
                if (_payloadLen == 0) {
                    // No payload, process command immediately
                    complete(_cmd, nullptr, 0);
                    _state = State::WAIT_CMD;
                } else if (_payloadLen > PAYLOAD_CAP) {
                    // Payload too large: report it, then skip the announced
                    // body so its bytes are not parsed as new commands.
                    error("Payload too large", 17);
                    _payloadPos = 0;
                    _state = State::DRAIN;
                } else if (!ensurePayload()) {
                    // PSRAM alloc failed -- can't accept the payload.
                    error("PSRAM alloc failed", 18);
                    _payloadPos = 0;
                    _state = State::DRAIN;
                } else {
                    _payloadPos = 0;
                    _state = State::WAIT_PAYLOAD;
                }
                break;

            case State::WAIT_PAYLOAD:
                payload[_payloadPos++] = byte;
                if (_payloadPos >= _payloadLen) {
                    complete(_cmd, payload, _payloadLen);
                    _state = State::WAIT_CMD;
                }
                break;

            case State::DRAIN:
                if (++_payloadPos >= _payloadLen) _state = State::WAIT_CMD;
                break;
        }
    }
    // Command byte of the request being parsed (or last parsed).
    uint8_t cmd() const { return _cmd; }
private:
    // Command parsing state machine
    // DRAIN skips the body of a refused request.
    enum class State { WAIT_CMD, WAIT_LEN1, WAIT_LEN2, WAIT_PAYLOAD, DRAIN };
    State _state = State::WAIT_CMD;
    uint8_t _cmd = 0;
    uint16_t _payloadLen = 0;
    uint16_t _payloadPos = 0;
    uint32_t _lastByteTime = 0;
};
