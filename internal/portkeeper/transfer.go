package portkeeper

import (
	"net/http"
)

type configTransfer struct {
	Revision string `json:"revision"`
	Config   Config `json:"config"`
}

func (c *adminController) transferHTTP(w http.ResponseWriter, r *http.Request) {
	c.mu.Lock()
	defer c.mu.Unlock()
	current, _, err := LoadConfig(c.configPath)
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "config_unavailable")
		return
	}
	revision := configRevision(current)
	switch r.Method {
	case http.MethodGet:
		for i := range current.Access {
			current.Access[i].GUID = ""
		}
		if current.Access == nil {
			current.Access = []AccessRule{}
		}
		current.Admin.TLSCertFile, current.Admin.TLSKeyFile = "", ""
		writeAdminJSON(w, http.StatusOK, configTransfer{Revision: revision, Config: current})
	case http.MethodPut:
		var change configTransfer
		if decodeV2(w, r, &change) != nil || change.Config.Access == nil {
			v2Error(w, http.StatusBadRequest, "invalid_transfer")
			return
		}
		if change.Revision != revision {
			v2Error(w, http.StatusConflict, "revision_conflict")
			return
		}
		next := change.Config
		next.Version = 2
		next.ListenAddr, next.StateFile, next.Admin = current.ListenAddr, current.StateFile, current.Admin
		old := make(map[uint16][]AccessRule)
		identities := make(map[uint16]string)
		for _, rule := range current.Access {
			old[rule.Port] = append(old[rule.Port], rule)
			identities[rule.Port] = rule.PortID
		}
		for i := range next.Access {
			rule := &next.Access[i]
			if rule.GUID != "" {
				v2Error(w, http.StatusBadRequest, "invalid_transfer")
				return
			}
			id := identities[rule.Port]
			if id == "" {
				id, err = randomID(18)
				if err != nil {
					v2Error(w, http.StatusInternalServerError, "random_unavailable")
					return
				}
				identities[rule.Port] = id
			}
			rule.PortID = id
			aliases := old[rule.Port]
			if len(aliases) > 0 {
				rule.GUID = aliases[0].GUID
				if rule.LegacyMode == "" {
					rule.LegacyMode = aliases[0].LegacyMode
				}
				old[rule.Port] = aliases[1:]
			}
			if rule.GUID == "" && (rule.LegacyMode == "optional" || rule.LegacyMode == "required") {
				rule.GUID, err = randomID(24)
				if err != nil {
					v2Error(w, http.StatusInternalServerError, "random_unavailable")
					return
				}
			}
		}
		next, ttl, err := ValidateConfig(next)
		if err != nil {
			v2Error(w, http.StatusBadRequest, "invalid_transfer")
			return
		}
		if err := c.persistConfig(next, ttl, true); err != nil {
			v2Error(w, http.StatusInternalServerError, "config_apply_failed")
			return
		}
		writeAdminJSON(w, http.StatusOK, map[string]any{"saved": true, "revision": configRevision(next)})
	default:
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
	}
}
