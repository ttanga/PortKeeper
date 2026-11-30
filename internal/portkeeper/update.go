package portkeeper

import (
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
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

func readUpdateStatus(root string) (updateStatus, error) {
	var status updateStatus
	err := readPrivateJSON(filepath.Join(root, "status", "current.json"), &status)
	if err == nil {
		if _, err := os.Stat(filepath.Join(root, "requests", "request")); err == nil { status.Phase = "queued" }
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
	if r.Method != http.MethodPost || (action != "check" && action != "start") {
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1))
	if err != nil || len(body) != 0 {
		v2Error(w, http.StatusBadRequest, "empty_body_required")
		return
	}
	if status.Phase == "checking" || status.Phase == "installing" || status.Phase == "recovering" {
		v2Error(w, http.StatusConflict, "update_in_progress")
		return
	}
	intent := "check"
	if action == "start" {
		if status.Phase != "available" || !stableRelease.MatchString(status.Available) {
			v2Error(w, http.StatusConflict, "update_not_available")
			return
		}
		intent = "start " + status.Available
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
