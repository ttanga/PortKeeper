package portkeeper

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"testing"
	"time"
)

// The simulator uses actual platform keys. This loopback-only test fixture
// registers their public keys, standing in for the privileged SSH enrollment.
func TestFlutterLocalIntegration(t *testing.T) {
	simulator := os.Getenv("PORTKEEPER_TEST_IOS")
	flutter := os.Getenv("PORTKEEPER_TEST_FLUTTER")
	if simulator == "" || flutter == "" {
		t.Skip("set PORTKEEPER_TEST_IOS and PORTKEEPER_TEST_FLUTTER to run the native simulator check")
	}
	a, aCert := flutterFixture(t)
	b, bCert := flutterFixture(t)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	command := exec.CommandContext(ctx, flutter, "test", "--no-pub", "-d", simulator,
		"--dart-define=PK_TEST_FIRST="+a.URL,
		"--dart-define=PK_TEST_FIRST_CERT="+aCert,
		"--dart-define=PK_TEST_SECOND="+b.URL,
		"--dart-define=PK_TEST_SECOND_CERT="+bCert,
		"integration_test/local_test.dart")
	command.Dir = "../../mobile"
	command.WaitDelay = 5 * time.Second
	output, err := command.CombinedOutput()
	t.Log(string(output))
	if err != nil {
		t.Fatal(err)
	}
}

func flutterFixture(t *testing.T) (*httptest.Server, string) {
	t.Helper()
	service, cfg := v2Fixture(t, noFirewall())
	controller := &adminController{service: service}
	mux := http.NewServeMux()
	mux.Handle(adminPrefix, service.signedAdmin(controller.v2Admin))
	mux.HandleFunc("POST /fixture-enroll", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Name      string `json:"name"`
			PublicKey string `json:"public_key"`
		}
		if decodeV2(w, r, &req) != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		device, identity, err := AddAdminDevice(cfg.StateFile, req.Name, req.PublicKey)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		writeAdminJSON(w, http.StatusCreated, map[string]string{"server_id": identity, "device_id": device.ID})
	})

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		t.Fatal(err)
	}
	certificate := &x509.Certificate{
		SerialNumber: serial, NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true, IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	der, err := x509.CreateCertificate(rand.Reader, certificate, certificate, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewUnstartedServer(mux)
	server.Listener = listener
	server.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
	server.StartTLS()
	t.Cleanup(server.Close)
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	return server, base64.StdEncoding.EncodeToString(pemBytes)
}
