package portkeeper

import (
 "os"
 "path/filepath"
 "testing"
 "time"

 "gopkg.in/yaml.v3"
)

func TestTLSRotationDeadlineAndJournal(t *testing.T) {
 now := time.Now().UTC()
 tx := tlsTransaction{ID:"test", Deadline:now.Add(tlsConfirmationTimeout), Fingerprint:"fingerprint", Previous:tlsSettings{true,"/old.crt","/old.key"}, Next:tlsSettings{true,"/new.crt","/new.key"}}
 if tlsConfirmationTimeout != 60*time.Second { t.Fatal("confirmation timeout must be 60 seconds") }
 if tx.expired(now.Add(59*time.Second)) || !tx.expired(now.Add(60*time.Second)) { t.Fatal("incorrect expiry boundary") }
 path := filepath.Join(t.TempDir(),"transaction.json")
 if err := writeTLSTransaction(path,tx); err != nil { t.Fatal(err) }
 got,err := readTLSTransaction(path)
 if err != nil || got != tx { t.Fatalf("journal round trip: %+v %v",got,err) }
 info,err := os.Stat(path)
 if err != nil { t.Fatal(err) }
 if info.Mode().Perm()!=0600 { t.Fatalf("journal permissions: %v",info.Mode()) }
}

func TestTLSRotationPreservesOtherSettings(t *testing.T) {
 path := filepath.Join(t.TempDir(),"config.yaml")
 old := tlsSettings{true,"/old.crt","/old.key"}
 next := tlsSettings{true,"/new.crt","/new.key"}
 original := []byte("default_ttl: 24h\nadmin:\n  enabled: true\n  listen_addr: ':8083'\n  https: true\n  tls_cert_file: /old.crt\n  tls_key_file: /old.key\n")
 if err:=os.WriteFile(path,original,0640);err!=nil { t.Fatal(err) }
 check := func(want tlsSettings, ttl string) {
  t.Helper()
  data,err:=os.ReadFile(path);if err!=nil {t.Fatal(err)}
  var cfg Config
  if err:=yaml.Unmarshal(data,&cfg);err!=nil {t.Fatal(err)}
  if captureTLS(cfg.Admin)!=want || cfg.Admin.ListenAddr!=":8083" || !cfg.Admin.Enabled {t.Fatalf("unexpected admin config: %+v",cfg.Admin)}
  var raw map[string]any
  if err:=yaml.Unmarshal(data,&raw);err!=nil {t.Fatal(err)}
  if raw["default_ttl"]!=ttl {t.Fatalf("unrelated TTL changed: %v",raw)}
 }
 if err:=replaceTLSConfig(path,old,next);err!=nil {t.Fatal(err)}
 check(next,"24h")
 if err:=replaceTLSConfig(path,old,next);err!=nil {t.Fatal("apply must be idempotent",err)}
 data,err:=os.ReadFile(path);if err!=nil {t.Fatal(err)}
 var raw map[string]any
 if err:=yaml.Unmarshal(data,&raw);err!=nil {t.Fatal(err)}
 raw["default_ttl"]="48h"
 data,err=yaml.Marshal(raw);if err!=nil {t.Fatal(err)}
 if err:=os.WriteFile(path,data,0640);err!=nil {t.Fatal(err)}
 if err:=replaceTLSConfig(path,next,old);err!=nil {t.Fatal(err)}
 check(old,"48h")
 if err:=replaceTLSConfig(path,next,old);err!=nil {t.Fatal("rollback must be idempotent",err)}
 if err:=replaceTLSConfig(path,next,tlsSettings{true,"/third.crt","/third.key"});err==nil {t.Fatal("unexpected TLS change accepted")}
 check(old,"48h")
}
