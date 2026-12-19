package lan

import (
	"context"
	"net/netip"
	"slices"
	"sync"
	"testing"
	"time"
)

func ips(s ...string) []netip.Addr {
	var out []netip.Addr
	for _, x := range s {
		out = append(out, netip.MustParseAddr(x))
	}
	return out
}

func TestAddressesChoice(t *testing.T) {
	got := Addresses([]Iface{
		{Name: "lo", Up: true, Loopback: true, Addrs: ips("127.0.0.1", "::1")},
		{Name: "eth0", Up: true, Addrs: ips("192.168.0.5", "fe80::1", "2001:db8::5", "169.254.3.3", "8.8.8.8", "fd00::5")},
		{Name: "wlan0", Up: true, Addrs: ips("10.0.0.7", "::ffff:172.16.4.2")},
		{Name: "tailscale0", Up: true, Addrs: ips("100.101.102.103")},
		{Name: "docker0", Up: true, Addrs: ips("172.17.0.1")},
		{Name: "br-1a2b3c", Up: true, Addrs: ips("172.18.0.1")},
		{Name: "veth9", Up: true, Addrs: ips("172.19.0.1")},
		{Name: "virbr0", Up: true, Addrs: ips("192.168.122.1")},
		{Name: "vEthernet (WSL)", Up: true, Addrs: ips("172.20.0.1")},
		{Name: "eth1", Up: false, Addrs: ips("192.168.9.9")},
		{Name: "dup", Up: true, Addrs: ips("192.168.0.5")},
	}, "7878")
	want := []string{"10.0.0.7:7878", "100.101.102.103:7878", "172.16.4.2:7878", "192.168.0.5:7878"}
	if !slices.Equal(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestWatchReportsChangesOnly(t *testing.T) {
	var mu sync.Mutex
	cur := []Iface{{Name: "eth0", Up: true, Addrs: ips("192.168.0.5")}}
	var seen [][]string
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		Watch(ctx, "1", 5*time.Millisecond, func() []Iface {
			mu.Lock()
			defer mu.Unlock()
			return cur
		}, func(a []string) {
			mu.Lock()
			seen = append(seen, a)
			mu.Unlock()
		})
	}()
	time.Sleep(60 * time.Millisecond)
	mu.Lock()
	cur = []Iface{{Name: "eth0", Up: true, Addrs: ips("192.168.1.9")}}
	mu.Unlock()
	time.Sleep(60 * time.Millisecond)
	cancel()
	<-done
	mu.Lock()
	defer mu.Unlock()
	if len(seen) != 2 || seen[0][0] != "192.168.0.5:1" || seen[1][0] != "192.168.1.9:1" {
		t.Fatalf("seen %v", seen)
	}
}
