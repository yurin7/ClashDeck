package main

import (
	"bufio"
	"flag"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/process"
	C "github.com/metacubex/mihomo/constant"
	"golang.org/x/sys/unix"
)

const (
	socketProtectionTimeout  = 3 * time.Second
	processResolutionTimeout = 1 * time.Second
)

// Register before the upstream main package parses flags in init.
var _ = registerClashDeckHooks()

func registerClashDeckHooks() struct{} {
	flag.Func("clashdeck-protect-socket", "Android VPN socket protection endpoint", func(name string) error {
		if name == "" {
			return fmt.Errorf("empty VPN socket protection endpoint")
		}
		dialer.DefaultSocketHook = func(_, address string, raw syscall.RawConn) error {
			host, _, splitErr := net.SplitHostPort(address)
			if splitErr != nil {
				host = address
			}
			if ip := net.ParseIP(host); ip != nil && ip.IsLoopback() {
				return nil
			}
			if host == "localhost" {
				return nil
			}
			var err error
			if controlErr := raw.Control(func(fd uintptr) { err = requestSocketProtection(name, fd) }); controlErr != nil {
				return controlErr
			}
			if err != nil {
				return fmt.Errorf("Android VPN protect socket: %w", err)
			}
			return nil
		}
		return nil
	})

	flag.Func("clashdeck-process-socket", "Android VPN process/package resolver endpoint", func(name string) error {
		if name == "" {
			return fmt.Errorf("empty VPN process resolver endpoint")
		}
		process.DefaultPackageNameResolver = func(metadata *C.Metadata) (string, error) {
			return requestProcessResolution(name, metadata)
		}
		return nil
	})
	return struct{}{}
}

func requestSocketProtection(name string, fd uintptr) error {
	connection, err := net.DialTimeout("unix", "@"+name, socketProtectionTimeout)
	if err != nil {
		return err
	}
	defer connection.Close()
	channel := connection.(*net.UnixConn)
	if err = channel.SetDeadline(time.Now().Add(socketProtectionTimeout)); err != nil {
		return err
	}
	if _, _, err = channel.WriteMsgUnix([]byte{1}, unix.UnixRights(int(fd)), nil); err != nil {
		return err
	}
	var reply [1]byte
	if _, err = io.ReadFull(channel, reply[:]); err != nil {
		return err
	}
	if reply[0] != 1 {
		return fmt.Errorf("VPN service rejected socket protection")
	}
	return nil
}

func extractAddrPort(raw net.Addr, fallbackIP netip.Addr, fallbackPort uint16) (netip.Addr, uint16) {
	if raw != nil {
		switch v := raw.(type) {
		case *net.TCPAddr:
			if v != nil && v.IP != nil && v.Port > 0 && v.Port <= 65535 {
				if addr, ok := netip.AddrFromSlice(v.IP); ok {
					return addr.Unmap(), uint16(v.Port)
				}
			}
		case *net.UDPAddr:
			if v != nil && v.IP != nil && v.Port > 0 && v.Port <= 65535 {
				if addr, ok := netip.AddrFromSlice(v.IP); ok {
					return addr.Unmap(), uint16(v.Port)
				}
			}
		default:
			if ap, err := netip.ParseAddrPort(raw.String()); err == nil && ap.IsValid() && ap.Port() > 0 {
				return ap.Addr().Unmap(), ap.Port()
			}
		}
	}
	return fallbackIP.Unmap(), fallbackPort
}

func requestProcessResolution(name string, metadata *C.Metadata) (string, error) {
	if metadata == nil {
		return "", process.ErrNotFound
	}
	var proto int
	switch metadata.NetWork {
	case C.TCP:
		proto = unix.IPPROTO_TCP
	case C.UDP:
		proto = unix.IPPROTO_UDP
	default:
		return "", process.ErrInvalidNetwork
	}

	srcIP, srcPort := extractAddrPort(metadata.RawSrcAddr, metadata.SrcIP, metadata.SrcPort)
	// RawDstAddr preserves the original socket destination (including Fake-IP) after preHandleMetadata clears DstIP.
	dstIP, dstPort := extractAddrPort(metadata.RawDstAddr, metadata.DstIP, metadata.DstPort)
	if !srcIP.IsValid() || srcPort == 0 || !dstIP.IsValid() || dstPort == 0 {
		return "", process.ErrNotFound
	}

	connection, err := net.DialTimeout("unix", "@"+name, processResolutionTimeout)
	if err != nil {
		return "", err
	}
	defer connection.Close()
	if err = connection.SetDeadline(time.Now().Add(processResolutionTimeout)); err != nil {
		return "", err
	}

	query := fmt.Sprintf("%d %s %d %s %d\n", proto, srcIP.String(), srcPort, dstIP.String(), dstPort)
	if _, err = io.WriteString(connection, query); err != nil {
		return "", err
	}

	line, err := bufio.NewReader(connection).ReadString('\n')
	if err != nil && len(line) == 0 {
		return "", err
	}
	line = strings.TrimRight(line, "\r\n")
	uidText, pkgText, _ := strings.Cut(line, " ")
	if uid, parseErr := strconv.ParseInt(strings.TrimSpace(uidText), 10, 64); parseErr == nil && uid > 0 {
		metadata.Uid = uint32(uid)
	}
	pkg := strings.TrimSpace(pkgText)
	if pkg == "" {
		return "", process.ErrNotFound
	}
	return pkg, nil
}
