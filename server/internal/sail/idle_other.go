//go:build !unix

package sail

// Idle is a container's first process; containers are Linux's.
func Idle() {}
