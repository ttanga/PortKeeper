package portkeeper

import (
	"testing"
	"time"
)

func TestLoginFailures(t *testing.T) {
	f := newLoginFailures()
	now := time.Now()
	for i := 0; i < 4; i++ { f.record("a", now) }
	if f.remaining("a", now) > 0 { t.Fatal("blocked too early") }
	f.success("a", now)
	for i := 0; i < 4; i++ { f.record("a", now) }
	if f.remaining("a", now) > 0 { t.Fatal("success did not reset") }
	f.record("a", now)
	if f.remaining("a", now) != 10*time.Minute { t.Fatal("expected ten minute ban") }
	if f.remaining("b", now) > 0 { t.Fatal("other IP blocked") }
	if f.success("a", now) != 10*time.Minute { t.Fatal("active ban cleared") }
	f.record("a", now.Add(time.Minute))
	if f.remaining("a", now.Add(time.Minute)) != 9*time.Minute { t.Fatal("ban extended") }
	if f.remaining("a", now.Add(10*time.Minute)) > 0 { t.Fatal("ban did not expire") }
	f.record("a", now.Add(10*time.Minute))
	if f.remaining("a", now.Add(10*time.Minute)) > 0 { t.Fatal("old failures retained") }
	for i := 0; i < 4; i++ { f.record("c", now) }
	f.record("c", now.Add(5*time.Minute))
	if f.remaining("c", now.Add(5*time.Minute)) > 0 { t.Fatal("old failures counted") }
}
