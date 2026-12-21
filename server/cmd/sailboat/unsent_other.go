//go:build !linux && !darwin

package main

import "net"

func limitUnsent(net.Conn) {}
