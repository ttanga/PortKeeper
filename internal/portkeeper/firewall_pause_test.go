package portkeeper

import (
	"strings"
	"testing"
)

func TestPausedPortReturnsToHostFirewallForIPv4AndIPv6(t *testing.T) {
	var commands []string
	fw := Firewall{runCommand: func(name string, args ...string) error {
		commands = append(commands, name+" "+strings.Join(args, " "))
		return nil
	}}
	rules := []AccessRule{
		{PortID: "shared-port", GUID: "first", Port: 443, AllowedNetworks: []string{"192.0.2.0/24"}, Paused: true},
		{PortID: "shared-port", GUID: "second", Port: 443},
	}
	if err := fw.EnsureRulesWithPausedOnInterfaces(rules, nil, []string{"eth0"}); err != nil {
		t.Fatal(err)
	}

	var v4Return, v6Return bool
	for _, command := range commands {
		if !strings.Contains(command, "-A PORTKEEPER -i eth0 -p tcp --dport 443") {
			continue
		}
		if strings.Contains(command, "-j RETURN") {
			v4Return = v4Return || strings.HasPrefix(command, "iptables ")
			v6Return = v6Return || strings.HasPrefix(command, "ip6tables ")
			continue
		}
		if strings.Contains(command, "-j ACCEPT") || strings.Contains(command, "-j DROP") {
			t.Fatalf("paused port still has PortKeeper filtering rule: %s", command)
		}
	}
	if !v4Return || !v6Return {
		t.Fatalf("missing paused RETURN rules: IPv4=%v IPv6=%v", v4Return, v6Return)
	}
}

func TestActivePortKeepsPortKeeperFilteringRules(t *testing.T) {
	var commands []string
	fw := Firewall{runCommand: func(name string, args ...string) error {
		commands = append(commands, name+" "+strings.Join(args, " "))
		return nil
	}}
	if err := fw.EnsureRulesOnInterfaces([]AccessRule{{PortID: "active", GUID: "client", Port: 8443}}, []string{"eth0"}); err != nil {
		t.Fatal(err)
	}
	var accept, drop bool
	for _, command := range commands {
		if !strings.Contains(command, "--dport 8443") {
			continue
		}
		accept = accept || strings.Contains(command, "-j ACCEPT")
		drop = drop || strings.Contains(command, "-j DROP")
	}
	if !accept || !drop {
		t.Fatalf("active port rules missing: ACCEPT=%v DROP=%v", accept, drop)
	}
}

func TestPausedPortConfigRoundTrip(t *testing.T) {
	cfg, _, err := ParseConfig([]byte(`version: 2
access:
  - port_id: paused-port
    guid: legacy-client
    port: 443
    paused: true
`))
	if err != nil {
		t.Fatal(err)
	}
	if !cfg.Access[0].Paused {
		t.Fatal("paused state was not parsed")
	}
}
