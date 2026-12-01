package main

import (
	"bufio"
	"crypto/tls"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/user"
	"strconv"
	"strings"
	"syscall"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/ttanga/PortKeeper/internal/portkeeper"
	"gopkg.in/yaml.v3"
)

func main() {
	configPath := flag.String("config", "config.yaml", "path to YAML configuration")
	createAdmin := flag.Bool("admin-create", false, "create or replace the local admin account; read password from stdin")
	adminUser := flag.String("admin-user", "admin", "username for -admin-create")
	bootstrapHost := flag.String("bootstrap-tls-host", "", "provision pinned self-signed TLS for a fresh managed install")
	bootstrapPort := flag.String("bootstrap-admin-port", "8083", "admin listener port for fresh pinned TLS")
	bootstrapInfo := flag.Bool("bootstrap-info", false, "report public HTTPS enrollment metadata")
	deviceWorker := flag.Bool("device-local-worker", false, "internal device registry helper")
	deviceAction := flag.String("device", "", "local admin device action (add, list, revoke)")
	deviceName := flag.String("device-name", "", "administrator device display name")
	deviceKey := flag.String("device-key", "", "base64url P-256 device public key in SPKI format")
	deviceID := flag.String("device-id", "", "administrator device ID")
	managedState := flag.Bool("managed-state-check", false, "confirm the supported managed state layout")
	migrateConfig := flag.Bool("managed-migrate-config", false, "emit a v2 configuration for a supported managed state layout")
	healthSocket := flag.String("health-socket", "", "optional local management health socket")
	updateWrite := flag.Bool("update-write-status", false, "internal privileged updater status writer")
	tlsChange := flag.String("tls-local-change", "", "internal managed TLS transaction action")
	flag.Parse()
	if *tlsChange != "" {
		account, err := user.Lookup("portkeeper")
		if err != nil || os.Geteuid() == 0 || account.Uid != strconv.Itoa(os.Geteuid()) { log.Fatal("TLS helper requires service account") }
		if err := portkeeper.ManagedTLSChange(*tlsChange); err != nil { log.Fatal(err) }
		return
	}
	if *updateWrite {
		if os.Geteuid() != 0 { log.Fatal("updater status writer requires root") }
		if err := portkeeper.WriteUpdateStatus(flag.Args()); err != nil { log.Fatal(err) }
		return
	}

	if *createAdmin {
		fmt.Fprint(os.Stderr, "Enter admin password: ")
		password, err := readPassword()
		if err != nil {
			log.Fatalf("read admin password: %v", err)
		}
		if err := portkeeper.CreateAdminCredentials(*adminUser, password); err != nil {
			log.Fatalf("create admin account: %v", err)
		}
		fmt.Println("Admin account created. Keep the password safe.")
		return
	}

	cfg, ttl, err := portkeeper.LoadConfig(*configPath)
	if err != nil {
		log.Fatalf("configuration error: %v", err)
	}
	if *bootstrapHost != "" {
		if err := configureBootstrap(*configPath, cfg, *bootstrapHost, *bootstrapPort); err != nil {
			log.Fatal(err)
		}
		return
	}
	if *managedState || *migrateConfig {
		if cfg.StateFile != "/var/lib/portkeeper/state.json" {
			log.Fatal("unsupported managed state path")
		}
		if *migrateConfig {
			cfg.Version = 2
			if err := yaml.NewEncoder(os.Stdout).Encode(cfg); err != nil {
				log.Fatal("could not emit managed configuration")
			}
		} else {
			fmt.Println("managed")
		}
		return
	}
	if *bootstrapInfo {
		result := map[string]any{
			"admin_enabled": cfg.Admin.Enabled,
			"direct_https":  cfg.Admin.HTTPS,
			"listen_addr":   cfg.Admin.ListenAddr,
		}
		if cfg.Admin.HTTPS {
			data, err := os.ReadFile(cfg.Admin.TLSCertFile)
			if err != nil {
				log.Fatal("cannot read configured public certificate")
			}
			cert, _ := pem.Decode(data)
			if cert == nil || cert.Type != "CERTIFICATE" {
				log.Fatal("invalid configured public certificate")
			}
			result["certificate_pem"] = string(pem.EncodeToMemory(cert))
		}
		if err := json.NewEncoder(os.Stdout).Encode(result); err != nil {
			log.Fatal("cannot write enrollment metadata")
		}
		return
	}

	if *deviceAction != "" {
		account, err := user.Lookup("portkeeper")
		if err != nil {
			log.Fatal("the PortKeeper service account is required")
		}
		uid, uidErr := strconv.ParseUint(account.Uid, 10, 32)
		gid, gidErr := strconv.ParseUint(account.Gid, 10, 32)
		if uidErr != nil || gidErr != nil || uid == 0 || gid == 0 {
			log.Fatal("invalid PortKeeper service account")
		}
		if !*deviceWorker {
			if os.Geteuid() != 0 {
				log.Fatal("device enrollment and recovery require privileged local access")
			}
			binary, err := os.Executable()
			if err != nil {
				log.Fatal("could not locate local device helper")
			}
			cmd := exec.Command(binary, append(os.Args[1:], "-device-local-worker=true")...)
			cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: uint32(uid), Gid: uint32(gid)}}
			cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
			if err := cmd.Run(); err != nil {
				os.Exit(1)
			}
			return
		}
		if os.Geteuid() != int(uid) {
			log.Fatal("device registry helper requires the service account")
		}
		result, err := deviceCommand(cfg.StateFile, *deviceAction, *deviceName, *deviceKey, *deviceID)
		if err != nil {
			log.Fatal(err)
		}
		if err := json.NewEncoder(os.Stdout).Encode(result); err != nil {
			log.Fatal("could not emit device result")
		}
		return
	}

	var sharedTLS *tls.Config
	if cfg.Admin.HTTPS {
		cert, err := tls.LoadX509KeyPair(cfg.Admin.TLSCertFile, cfg.Admin.TLSKeyFile)
		if err != nil {
			log.Fatalf("load PortKeeper TLS certificate/key: %v", err)
		}
		var active atomic.Pointer[tls.Certificate]
		active.Store(&cert)
		sharedTLS = &tls.Config{MinVersion: tls.VersionTLS12, GetCertificate: func(_ *tls.ClientHelloInfo) (*tls.Certificate, error) {
			return active.Load(), nil
		}}
		go func() {
			ticker := time.NewTicker(10 * time.Second)
			defer ticker.Stop()
			for range ticker.C {
				next, _, err := portkeeper.LoadConfig(*configPath)
				if err != nil || !next.Admin.HTTPS { continue }
				pair, err := tls.LoadX509KeyPair(next.Admin.TLSCertFile, next.Admin.TLSKeyFile)
				if err != nil { continue }
				active.Store(&pair)
			}
		}()
	}
	ports := make([]uint16, 0, len(cfg.Access))
	for _, rule := range cfg.Access {
		ports = append(ports, rule.Port)
	}

	fw := portkeeper.Firewall{}
	if err := fw.EnsureRulesOnInterfaces(cfg.Access, cfg.Firewall.ProtectedInterfaces); err != nil {
		log.Fatalf("firewall initialization failed: %v", err)
	}

	store := portkeeper.StateStore{Path: cfg.StateFile}
	entries, err := store.Load()
	if err != nil {
		log.Fatalf("state loading failed: %v", err)
	}
	configuredPorts := make(map[uint16]struct{}, len(ports))
	for _, port := range ports {
		configuredPorts[port] = struct{}{}
	}
	filtered := make([]portkeeper.AccessState, 0, len(entries))
	for _, entry := range entries {
		if _, ok := configuredPorts[entry.Port]; ok {
			filtered = append(filtered, entry)
		}
	}
	entries, err = portkeeper.RestoreState(fw, filtered)
	if err != nil {
		log.Fatalf("state restoration failed: %v", err)
	}
	if err := store.Save(entries); err != nil {
		log.Fatalf("state initialization failed: %v", err)
	}

	server := portkeeper.NewServer(cfg, ttl, fw, store, entries)
	if cfg.Admin.Enabled {
		adminHandler, err := portkeeper.NewAdminHandler(*configPath, server)
		if err != nil {
			log.Fatalf("admin initialization failed: %v", err)
		}
		listener, err := net.Listen("tcp", cfg.Admin.ListenAddr)
		if err != nil {
			log.Fatalf("admin listener failed on %s: %v", cfg.Admin.ListenAddr, err)
		}
		adminHTTP := &http.Server{Handler: adminHandler, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 20 * time.Second, WriteTimeout: 30 * time.Second, IdleTimeout: 60 * time.Second}
		if cfg.Admin.HTTPS {
			tlsListener := tls.NewListener(listener, sharedTLS.Clone())
			go func() {
				log.Printf("PortKeeper Admin listening with HTTPS on %s", cfg.Admin.ListenAddr)
				if err := adminHTTP.Serve(tlsListener); err != nil && err != http.ErrServerClosed {
					log.Fatalf("admin HTTPS server stopped: %v", err)
				}
			}()
		} else {
			log.Printf("WARNING: PortKeeper Admin is exposed over plain HTTP on %s; credentials and session cookies are not encrypted", cfg.Admin.ListenAddr)
			go func() {
				log.Printf("PortKeeper Admin listening with HTTP on %s", cfg.Admin.ListenAddr)
				if err := adminHTTP.Serve(listener); err != nil && err != http.ErrServerClosed {
					log.Fatalf("admin HTTP server stopped: %v", err)
				}
			}()
		}
	}

	httpServer := &http.Server{
		Handler: server, ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout: 20 * time.Second, WriteTimeout: 30 * time.Second, IdleTimeout: time.Minute,
	}
	publicListener, err := net.Listen("tcp", cfg.ListenAddr)
	if err != nil {
		log.Fatal("could not bind public listener")
	}
	defer publicListener.Close()
	if *healthSocket != "" {
		if err := startHealthSocket(*healthSocket); err != nil {
			log.Fatal("could not start local health listener")
		}
	}
	if sharedTLS != nil {
		httpServer.TLSConfig = sharedTLS.Clone()
		log.Printf("PortKeeper API listening with HTTPS on %s", cfg.ListenAddr)
		err = httpServer.ServeTLS(publicListener, "", "")
	} else {
		log.Printf("PortKeeper API listening with HTTP on %s", cfg.ListenAddr)
		err = httpServer.Serve(publicListener)
	}
	if err != nil && err != http.ErrServerClosed {
		log.Printf("HTTP server stopped: %v", err)
		os.Exit(1)
	}

}

func readPassword() (string, error) {
	fd := uintptr(os.Stdin.Fd())
	var original syscall.Termios
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, uintptr(terminalGet), uintptr(unsafe.Pointer(&original)))
	if errno != 0 {
		// stdin may be a pipe or redirected file; use ordinary line input there.
		return readPasswordFrom(os.Stdin)
	}

	hidden := original
	hidden.Lflag &^= syscall.ECHO
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, uintptr(terminalSet), uintptr(unsafe.Pointer(&hidden))); errno != 0 {
		return "", fmt.Errorf("disable terminal echo: %w", errno)
	}
	defer func() {
		_, _, _ = syscall.Syscall(syscall.SYS_IOCTL, fd, uintptr(terminalSet), uintptr(unsafe.Pointer(&original)))
	}()

	password, err := readPasswordFrom(os.Stdin)
	// Move to the next line while echo is still disabled.
	_, _ = fmt.Fprintln(os.Stderr)
	return password, err
}

func readPasswordFrom(input io.Reader) (string, error) {
	line, err := bufio.NewReader(input).ReadString('\n')
	if err != nil && err != io.EOF {
		return "", err
	}

	password := strings.TrimRight(line, "\r\n")
	if password == "" {
		return "", fmt.Errorf("password cannot be empty")
	}
	return password, nil
}

func deviceCommand(state, action, name, key, id string) (any, error) {
	switch action {
	case "add":
		device, serverID, err := portkeeper.AddAdminDevice(state, name, key)
		return map[string]any{"device": device, "server_id": serverID}, err
	case "list":
		return portkeeper.ListAdminDevices(state)
	case "revoke":
		err := portkeeper.RevokeAdminDevice(state, id)
		return map[string]bool{"revoked": err == nil}, err
	default:
		return nil, fmt.Errorf("invalid device action")
	}
}

func startHealthSocket(path string) error {
	info, err := os.Lstat(path)
	if err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return fmt.Errorf("health path is not a socket")
		}
		if err := os.Remove(path); err != nil {
			return err
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	listener, err := net.Listen("unix", path)
	if err != nil {
		return err
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		_, _ = fmt.Fprintln(w, portkeeper.BuildVersion)
	})
	server := &http.Server{Handler: mux, ReadHeaderTimeout: 2 * time.Second, WriteTimeout: 2 * time.Second}
	go func() {
		if err := server.Serve(listener); err != nil {
			log.Fatal("local health listener failed")
		}
	}()
	return nil
}
