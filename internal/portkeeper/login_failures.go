package portkeeper

import (
	"sync"
	"time"
)

type loginFailureEntry struct {
	attempts []time.Time
	until time.Time
}

type loginFailures struct {
	mu sync.Mutex
	entries map[string]loginFailureEntry
	nextCleanup time.Time
}

func newLoginFailures() *loginFailures {
	return &loginFailures{entries: make(map[string]loginFailureEntry)}
}

func (f *loginFailures) remaining(ip string, now time.Time) time.Duration {
	f.mu.Lock()
	defer f.mu.Unlock()
	if !now.Before(f.nextCleanup) {
		for key, entry := range f.entries {
			if !entry.until.After(now) && (len(entry.attempts) == 0 || !entry.attempts[len(entry.attempts)-1].After(now.Add(-5*time.Minute))) {
				delete(f.entries, key)
			}
		}
		f.nextCleanup = now.Add(time.Minute)
	}
	return f.entries[ip].until.Sub(now)
}

func (f *loginFailures) record(ip string, now time.Time) {
	f.mu.Lock()
	defer f.mu.Unlock()
	entry := f.entries[ip]
	if entry.until.After(now) { return }
	if !entry.until.IsZero() { entry = loginFailureEntry{} }
	keep := entry.attempts[:0]
	for _, t := range entry.attempts {
		if t.After(now.Add(-5*time.Minute)) { keep = append(keep, t) }
	}
	entry.attempts = append(keep, now)
	if len(entry.attempts) >= 5 {
		entry.until = now.Add(10*time.Minute)
		entry.attempts = nil
	}
	f.entries[ip] = entry
}

func (f *loginFailures) success(ip string, now time.Time) time.Duration {
	f.mu.Lock()
	defer f.mu.Unlock()
	if retry := f.entries[ip].until.Sub(now); retry > 0 { return retry }
	delete(f.entries, ip)
	return 0
}
