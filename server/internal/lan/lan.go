// Package lan finds the addresses other devices on this computer's networks
// reach it at, for the owner's apps to try before the tunnel.
package lan

import (
	"context"
	"net"
	"net/netip"
	"slices"
	"strings"
	"time"
)

// Iface is a network interface and its addresses, as Interfaces reads them.
type Iface struct {
	Name     string
	Up       bool
	Loopback bool
	Addrs    []netip.Addr
}

// virtual names the interfaces of containers, virtual machines and bridges
// by their name's start: their addresses mean something to this computer
// only. Tailscale's (tailscale0, utun) are left out of this list on
// purpose.
var virtual = []string{
	"docker", "br-", "veth", "virbr", "cni", "flannel", "cali", "podman", "lxcbr", "lxdbr",
	"vboxnet", "vmnet", "vethernet", "isatap", "teredo", "6to4", "awdl", "llw", "bridge",
}

var cgnat = netip.MustParsePrefix("100.64.0.0/10")

// Addresses are the "host:port" pairs the interfaces in ifaces can be
// reached at: private IPv4 addresses (RFC 1918) and Tailscale's 100.64/10,
// not those of virtual interfaces. IPv6 is left out: a global address
// would offer the server to the internet wherever there is no firewall,
// and a link-local one needs a zone the other device cannot know.
func Addresses(ifaces []Iface, port string) []string {
	var out []string
	for _, ifc := range ifaces {
		if !ifc.Up || ifc.Loopback || isVirtual(ifc.Name) {
			continue
		}
		for _, a := range ifc.Addrs {
			a = a.Unmap()
			if !a.Is4() || a.IsLoopback() || a.IsLinkLocalUnicast() || !(a.IsPrivate() || cgnat.Contains(a)) {
				continue
			}
			out = append(out, net.JoinHostPort(a.String(), port))
		}
	}
	slices.Sort(out)
	return slices.Compact(out)
}

func isVirtual(name string) bool {
	name = strings.ToLower(name)
	for _, p := range virtual {
		if strings.HasPrefix(name, p) {
			return true
		}
	}
	return false
}

// Interfaces reads this computer's interfaces.
func Interfaces() []Iface {
	nis, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var out []Iface
	for _, ni := range nis {
		ifc := Iface{Name: ni.Name, Up: ni.Flags&net.FlagUp != 0, Loopback: ni.Flags&net.FlagLoopback != 0}
		addrs, _ := ni.Addrs()
		for _, a := range addrs {
			var ip net.IP
			switch v := a.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}
			if addr, ok := netip.AddrFromSlice(ip); ok {
				ifc.Addrs = append(ifc.Addrs, addr)
			}
		}
		out = append(out, ifc)
	}
	return out
}

// Watch calls onChange with the addresses now and again whenever they
// change, until ctx ends. Interfaces are polled: a change notification
// differs on every system, and the app only needs the new address by the
// time it next connects.
func Watch(ctx context.Context, port string, every time.Duration, read func() []Iface, onChange func([]string)) {
	var last []string
	first := true
	for {
		cur := Addresses(read(), port)
		if first || !slices.Equal(cur, last) {
			first, last = false, cur
			onChange(cur)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(every):
		}
	}
}
