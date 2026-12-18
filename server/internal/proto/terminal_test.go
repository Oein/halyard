package proto

import "testing"

func TestTerminalMessages(t *testing.T) {
	for _, d := range []TerminalData{
		{SessionID: "shell:1f", Data: []byte("\x1b[1mhi\xff\x00"), Reset: true},
		{SessionID: "s", Data: nil},
	} {
		got, err := DecodeTerminalData(EncodeTerminalData(d))
		if err != nil || got.SessionID != d.SessionID || string(got.Data) != string(d.Data) || got.Reset != d.Reset {
			t.Errorf("%+v came back as %+v, %v", d, got, err)
		}
	}
	for _, b := range []string{"", "\x01\x00", "\x01\x00\x05abc", `{"event":"terminal.data"}`} {
		if d, err := DecodeTerminalData([]byte(b)); err == nil {
			t.Errorf("%q read as %+v", b, d)
		}
	}
	if n, ok := DecodeTerminalAck(EncodeTerminalAck(70000)); !ok || n != 70000 {
		t.Errorf("ack %d %v", n, ok)
	}
	if _, ok := DecodeTerminalAck([]byte(`{"id":1}`)); ok {
		t.Error("a request read as an ack")
	}
}
