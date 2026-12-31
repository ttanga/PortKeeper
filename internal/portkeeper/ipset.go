package portkeeper

import (
	"fmt"
	"net"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

type Firewall struct{ runCommand func(string, ...string) error }

func (f Firewall) run(name string, args ...string) error {
	if f.runCommand != nil {
		return f.runCommand(name, args...)
	}
	cmd := exec.Command(name, args...)
	output, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return nil
}

func setName(port uint16, ip net.IP) string {
	family := "v4"
	if ip.To4() == nil {
		family = "v6"
	}
	return fmt.Sprintf("pk_%d_%s", port, family)
}

// Ensure retains the original temporary-only firewall behavior for legacy callers.
func (f Firewall) Ensure(ports []uint16) error {
	return f.ensure(ports, nil, nil, nil)
}

// EnsureRules installs permanent CIDR allowances ahead of temporary ipset
// allowances and the final DROP. Multiple GUID rules for one port are merged.
func (f Firewall) EnsureRules(rules []AccessRule) error {
	return f.EnsureRulesOnInterfaces(rules, nil)
}

func (f Firewall) EnsureRulesOnInterfaces(rules []AccessRule, interfaces []string) error {
	return f.EnsureRulesWithPausedOnInterfaces(rules, nil, interfaces)
}

// EnsureRulesWithPausedOnInterfaces leaves paused ports to the host firewall.
// RETURN is intentional: it resumes traversal in INPUT (for example, UFW)
// instead of accepting traffic and bypassing the host firewall.
func (f Firewall) EnsureRulesWithPausedOnInterfaces(rules []AccessRule, pausedPorts map[uint16]bool, interfaces []string) error {
	ports := make([]uint16, 0, len(rules))
	seenPorts := make(map[uint16]bool)
	permanent := make(map[uint16][]string)
	seenNetworks := make(map[uint16]map[string]bool)
	for _, rule := range rules {
		if rule.Paused {
			pausedPorts = clonePausedPorts(pausedPorts)
			pausedPorts[rule.Port] = true
		}
		if !seenPorts[rule.Port] {
			ports = append(ports, rule.Port)
			seenPorts[rule.Port] = true
		}
		if seenNetworks[rule.Port] == nil {
			seenNetworks[rule.Port] = make(map[string]bool)
		}
		for _, cidr := range rule.AllowedNetworks {
			if !seenNetworks[rule.Port][cidr] {
				permanent[rule.Port] = append(permanent[rule.Port], cidr)
				seenNetworks[rule.Port][cidr] = true
			}
		}
	}
	return f.ensure(ports, permanent, pausedPorts, interfaces)
}

func clonePausedPorts(source map[uint16]bool) map[uint16]bool {
	result := make(map[uint16]bool, len(source))
	for port, paused := range source {
		result[port] = paused
	}
	return result
}

func (f Firewall) ensure(ports []uint16, permanent map[uint16][]string, pausedPorts map[uint16]bool, interfaces []string) error {
	for _, port := range ports {
		for _, family := range []string{"inet", "inet6"} {
			name := fmt.Sprintf("pk_%d_%s", port, map[string]string{"inet": "v4", "inet6": "v6"}[family])
			if err := f.run("ipset", "create", name, "hash:ip", "family", family, "timeout", "86400", "-exist"); err != nil {
				return err
			}
		}
	}

	if err := f.run("iptables", "-N", "PORTKEEPER"); err != nil && !strings.Contains(err.Error(), "Chain already exists") {
		return err
	}
	if err := f.run("ip6tables", "-N", "PORTKEEPER"); err != nil && !strings.Contains(err.Error(), "Chain already exists") {
		return err
	}
	if err := f.run("iptables", "-F", "PORTKEEPER"); err != nil {
		return err
	}
	if err := f.run("ip6tables", "-F", "PORTKEEPER"); err != nil {
		return err
	}

	// Loopback traffic must reach the host's ordinary firewall rules (UFW).
	// PortKeeper runs before UFW in INPUT; without RETURN, per-port DROP
	// rules also block connections to 127.0.0.1 and ::1 from this host.
	for _, command := range []string{"iptables", "ip6tables"} {
		if err := f.run(command, "-A", "PORTKEEPER", "-i", "lo", "-j", "RETURN"); err != nil {
			return err
		}
	}

	// Scope every policy rule, leaving the existing INPUT jump as a dispatcher.
	// Unmatched interfaces return to INPUT and continue through the host firewall.
	if len(interfaces) == 0 {
		interfaces = []string{""}
	}
	for _, iface := range interfaces {
		appendRule := func(command string, args ...string) error {
			prefix := []string{"-A", "PORTKEEPER"}
			if iface != "" {
				prefix = append(prefix, "-i", iface)
			}
			return f.run(command, append(prefix, args...)...)
		}
		for _, port := range ports {
			p := strconv.Itoa(int(port))
			if pausedPorts[port] {
				for _, command := range []string{"iptables", "ip6tables"} {
					if err := appendRule(command, "-p", "tcp", "--dport", p, "-j", "RETURN"); err != nil {
						return err
					}
				}
				continue
			}
			for _, cidr := range permanent[port] {
				ip, _, err := net.ParseCIDR(cidr)
				if err != nil {
					return fmt.Errorf("invalid permanent CIDR %q for port %d: %w", cidr, port, err)
				}
				command := "iptables"
				if ip.To4() == nil {
					command = "ip6tables"
				}
				if err := appendRule(command, "-p", "tcp", "--dport", p,
					"-s", cidr, "-j", "ACCEPT"); err != nil {
					return err
				}
			}
			if err := appendRule("iptables", "-p", "tcp", "--dport", p, "-m", "set", "--match-set", fmt.Sprintf("pk_%d_v4", port), "src", "-j", "ACCEPT"); err != nil {
				return err
			}
			if err := appendRule("iptables", "-p", "tcp", "--dport", p, "-j", "DROP"); err != nil {
				return err
			}
			if err := appendRule("ip6tables", "-p", "tcp", "--dport", p, "-m", "set", "--match-set", fmt.Sprintf("pk_%d_v6", port), "src", "-j", "ACCEPT"); err != nil {
				return err
			}
			if err := appendRule("ip6tables", "-p", "tcp", "--dport", p, "-j", "DROP"); err != nil {
				return err
			}
		}
	}

	if err := f.ensureJump("iptables"); err != nil {
		return err
	}
	return f.ensureJump("ip6tables")
}

func (f Firewall) ensureJump(command string) error {
	if err := f.run(command, "-C", "INPUT", "-j", "PORTKEEPER"); err == nil {
		return nil
	}
	return f.run(command, "-I", "INPUT", "1", "-j", "PORTKEEPER")
}

func (f Firewall) Refresh(port uint16, ip net.IP, ttl time.Duration) error {
	name := setName(port, ip)
	address := ip.String()
	seconds := int64(1)
	if ttl > 0 {
		seconds = int64((ttl-1)/time.Second) + 1
	}
	return f.run("ipset", "add", name, address, "timeout", strconv.FormatInt(seconds, 10), "-exist")
}

func (f Firewall) FlushPort(port uint16) error {
	for _, family := range []string{"v4", "v6"} {
		name := fmt.Sprintf("pk_%d_%s", port, family)
		if err := f.run("ipset", "flush", name); err != nil {
			return err
		}
	}
	return nil
}
