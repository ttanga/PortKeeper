package portkeeper

import (
	"errors"
	"encoding/base64"
	"encoding/pem"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"time"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
)

const updateRoot = "/var/lib/portkeeper-update"
const managedStatePath = "/var/lib/portkeeper/state.json"

var stableRelease = regexp.MustCompile(`^v[0-9]+\.[0-9]+\.[0-9]+$`)

type updateStatus struct {
	Phase     string `json:"phase"`
	Installed string `json:"installed"`
	Available string `json:"available,omitempty"`
	Message   string `json:"message,omitempty"`
	Notes     string `json:"notes,omitempty"`
	Time      string `json:"time,omitempty"`
	LastChecked string `json:"last_checked,omitempty"`
}

// A persisted phase is not proof of a running worker. Never unlock a live
// transaction, and leave queued requests to the privileged worker.
func reconcileUpdateStatus(root string, status *updateStatus) {
	if _, err := os.Stat(filepath.Join(root, "requests", "request")); err == nil { status.Phase = "queued"; return }
	if status.Phase != "checking" && status.Phase != "installing" && status.Phase != "recovering" && status.Phase != "queued" { return }
	f, err := os.Open(filepath.Join(root, "status", "worker.lock"))
	if err != nil { return }
	defer f.Close()
	if syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil { return }
	defer syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
	// A request may have been submitted while acquiring the lock.
	if _, err := os.Stat(filepath.Join(root, "requests", "request")); err == nil { status.Phase = "queued"; return }
	status.Phase = "failed"
	status.Message = "Previous updater operation was interrupted. Retry is available."
}

func readUpdateStatus(root string) (updateStatus, error) {
	var status updateStatus
	err := readPrivateJSON(filepath.Join(root, "status", "current.json"), &status)
	if err == nil {
		reconcileUpdateStatus(root, &status)
		status.Installed = BuildVersion
	}
	return status, err
}

func updaterAvailable(root string) bool {
	var status updateStatus
	return readPrivateJSON(filepath.Join(root, "status", "current.json"), &status) == nil
}

func (c *adminController) updateHTTP(w http.ResponseWriter, r *http.Request, action string) {
	if c.service.store.Path != managedStatePath {
		v2Error(w, http.StatusServiceUnavailable, "managed_updater_unavailable")
		return
	}
	serveUpdate(w, r, action, updateRoot)
}

func serveUpdate(w http.ResponseWriter, r *http.Request, action, root string) {
	statusPath := filepath.Join(root, "status", "current.json")
	requestPath := filepath.Join(root, "requests", "request")
	var status updateStatus
	err := readPrivateJSON(statusPath, &status)
	if err != nil {
		v2Error(w, http.StatusServiceUnavailable, "managed_updater_unavailable")
		return
	}
	reconcileUpdateStatus(root, &status)
	if r.Method == http.MethodGet {
		switch action {
		case "status":
			if _, err := os.Stat(requestPath); err == nil {
				status.Phase = "queued"
			}
			status.Installed = BuildVersion
			if checked, err := os.ReadFile(filepath.Join(root, "status", "last-successful-check")); err == nil {
				status.LastChecked = strings.TrimSpace(string(checked))
			} else if status.Phase == "current" || status.Phase == "available" || status.Phase == "succeeded" {
				status.LastChecked = status.Time
			}
			writeAdminJSON(w, http.StatusOK, status)
		case "policy":
			raw, err := os.ReadFile(filepath.Join(root, "status", "release-policy.json"))
			if err != nil { v2Error(w, http.StatusServiceUnavailable, "release_policy_unavailable"); return }
			var policy map[string]any
			if json.Unmarshal(raw, &policy) != nil { v2Error(w, http.StatusServiceUnavailable, "release_policy_unavailable"); return }
			writeAdminJSON(w, http.StatusOK, policy)
		case "history":
			var history []updateStatus
			err := readPrivateJSON(filepath.Join(root, "status", "history.json"), &history)
			if err != nil && !os.IsNotExist(err) {
				v2Error(w, http.StatusServiceUnavailable, "update_history_unavailable")
				return
			}
			installed := make([]updateStatus, 0, 10)
			for _, entry := range history {
				if entry.Phase == "succeeded" { installed = append(installed, entry) }
			}
			if len(installed) > 10 { installed = installed[len(installed)-10:] }
			writeAdminJSON(w, http.StatusOK, map[string]any{"entries": installed})
		default:
			v2Error(w, http.StatusNotFound, "unknown_endpoint")
		}
		return
	}
	if r.Method != http.MethodPost || (action != "check" && action != "start" && action != "restart" && action != "policy") {
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 20000))
	if err != nil { v2Error(w, http.StatusBadRequest, "invalid_update_request"); return }
	var options struct { Verify *bool `json:"verify_signature"`; Key string `json:"public_key"` }
	if len(body) != 0 {
		if (action != "start" && action != "policy") || json.Unmarshal(body, &options) != nil || options.Verify == nil || (action == "start" && options.Key != "") {
			v2Error(w, http.StatusBadRequest, "invalid_update_request"); return
		}
	}
	if action == "policy" && options.Verify == nil { v2Error(w, http.StatusBadRequest, "invalid_update_request"); return }
	if options.Key != "" {
		block, rest := pem.Decode([]byte(options.Key))
		if block == nil || block.Type != "PUBLIC KEY" || len(strings.TrimSpace(string(rest))) != 0 { v2Error(w, http.StatusBadRequest, "invalid_public_key"); return }
		if _, err := x509.ParsePKIXPublicKey(block.Bytes); err != nil { v2Error(w, http.StatusBadRequest, "invalid_public_key"); return }
		options.Key = base64.StdEncoding.EncodeToString(pem.EncodeToMemory(block))
	}
	if status.Phase == "queued" || status.Phase == "checking" || status.Phase == "installing" || status.Phase == "recovering" {
		v2Error(w, http.StatusConflict, "update_in_progress")
		return
	}
	intent := "check"
	if action == "policy" { intent = fmt.Sprintf("policy %t %s", *options.Verify, options.Key) }
	if action == "restart" {
		intent = "restart"
	}
	if action == "start" {
		if (status.Phase != "available" && status.Phase != "failed") || !stableRelease.MatchString(status.Available) {
			v2Error(w, http.StatusConflict, "update_not_available")
			return
		}
		intent = "start " + status.Available
		if options.Verify != nil { intent += fmt.Sprintf(" %t", *options.Verify) }
	}
	// The root worker claims a complete request with one rename. A hard link
	// publishes the completed temp file and provides O_EXCL-like semantics.
	temp, err := os.CreateTemp(filepath.Dir(requestPath), ".request-*")
	if err != nil {
		v2Error(w, http.StatusServiceUnavailable, "managed_updater_unavailable")
		return
	}
	defer os.Remove(temp.Name())
	_, err = temp.WriteString(intent + "\n")
	err = errors.Join(err, temp.Close())
	if err == nil {
		err = os.Link(temp.Name(), requestPath)
	}
	switch {
	case err == nil:
		writeAdminJSON(w, http.StatusAccepted, map[string]string{"phase": "queued"})
	case os.IsExist(err):
		v2Error(w, http.StatusConflict, "update_in_progress")
	default:
		v2Error(w, http.StatusServiceUnavailable, "update_request_failed")
	}
}

 // WriteUpdateStatus is used only by the privileged installer and worker,
 // which hold the shared installation lock.
func WriteUpdateStatus(args []string) error {
	return writeUpdateStatusAt(filepath.Join(updateRoot, "status"), args)
}

func writeUpdateStatusAt(root string, args []string) error {
	if len(args) != 5 { return errors.New("expected phase, installed, available, message and notes") }
	entry := updateStatus{Phase: args[0], Installed: args[1], Available: args[2], Message: args[3], Notes: args[4], Time: time.Now().UTC().Format(time.RFC3339)}
	write := func(path string, value any) error {
		f, err := os.CreateTemp(root, ".json-*")
		if err != nil { return err }
		defer os.Remove(f.Name())
		defer f.Close()
		if err := json.NewEncoder(f).Encode(value); err != nil { return err }
		if err := f.Chmod(0644); err != nil { return err }
		if err := f.Sync(); err != nil { return err }
		if err := f.Close(); err != nil { return err }
		return os.Rename(f.Name(), path)
	}
	if entry.Phase == "succeeded" {
		path := filepath.Join(root, "history.json")
		history := []updateStatus{}
		raw, err := os.ReadFile(path)
		if err == nil {
			if err := json.Unmarshal(raw, &history); err != nil {
				backup := filepath.Join(root, fmt.Sprintf("history.invalid.%d", time.Now().UnixNano()))
				if err := os.Link(path, backup); err != nil { return err }
				fmt.Fprintln(os.Stderr, "Invalid update history preserved at", backup)
				history = nil
			}
		} else if !os.IsNotExist(err) { return err }
		if len(history) == 0 || history[len(history)-1].Installed != entry.Installed {
			history = append(history, entry)
		}
		if len(history) > 10 { history = history[len(history)-10:] }
		if err := write(path, history); err != nil { return err }
	}
	return write(filepath.Join(root, "current.json"), entry)
}
