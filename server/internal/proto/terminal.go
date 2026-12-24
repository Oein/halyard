package proto

import (
	"encoding/binary"
	"errors"
)

// Terminal messages are the two that are not JSON, for a connection whose
// handshake agreed on them (Hello.TerminalStream): output as it is rather
// than in base64, which takes half as much again to send once compressed,
// and word of how much of it the app has taken, so that the server sends
// no more than the link and the app keep up with. Their first byte, which
// no JSON starts with, tells them apart.
const (
	// MsgTerminalData (S→C): flags, the id's length, the id, the output.
	MsgTerminalData = 1
	// MsgTerminalAck (C→S): bytes of output taken since the last one, as a
	// big-endian uint32, over all of the connection's terminals.
	MsgTerminalAck = 2

	terminalReset    = 1
	terminalCursor   = 2
	terminalReplay   = 4
	generationLength = 36 // UUID string
)

// EncodeTerminalData is d as a terminal message; d.SessionID is at most
// 255 bytes.
func EncodeTerminalData(d TerminalData) []byte {
	size := 3 + len(d.SessionID) + len(d.Data)
	if len(d.Generation) == generationLength {
		size += generationLength + 8
	}
	b := make([]byte, 0, size)
	flags := byte(0)
	if d.Reset {
		flags = terminalReset
	}
	if d.Replay {
		flags |= terminalReplay
	}
	if len(d.Generation) == generationLength {
		flags |= terminalCursor
	}
	b = append(b, MsgTerminalData, flags, byte(len(d.SessionID)))
	b = append(b, d.SessionID...)
	if flags&terminalCursor != 0 {
		b = append(b, d.Generation...)
		b = binary.BigEndian.AppendUint64(b, uint64(d.Offset))
	}
	return append(b, d.Data...)
}

func DecodeTerminalData(b []byte) (TerminalData, error) {
	if len(b) < 3 || b[0] != MsgTerminalData || len(b) < 3+int(b[2]) {
		return TerminalData{}, errors.New("not a terminal.data message")
	}
	n := 3 + int(b[2])
	d := TerminalData{SessionID: string(b[3:n]), Reset: b[1]&terminalReset != 0, Replay: b[1]&terminalReplay != 0}
	if b[1]&terminalCursor != 0 {
		if len(b) < n+generationLength+8 {
			return TerminalData{}, errors.New("incomplete terminal cursor")
		}
		d.Generation = string(b[n : n+generationLength])
		n += generationLength
		d.Offset = int64(binary.BigEndian.Uint64(b[n:]))
		n += 8
	}
	d.Data = b[n:]
	return d, nil
}

func EncodeTerminalAck(n int) []byte {
	return binary.BigEndian.AppendUint32([]byte{MsgTerminalAck}, uint32(n))
}

// DecodeTerminalAck reports false for any other message.
func DecodeTerminalAck(b []byte) (int, bool) {
	if len(b) != 5 || b[0] != MsgTerminalAck {
		return 0, false
	}
	return int(binary.BigEndian.Uint32(b[1:])), true
}
