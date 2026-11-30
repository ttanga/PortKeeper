package portkeeper

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/x509"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"syscall"
	"time"
)

const deviceLimit = 128

type AdminDevice struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	PublicKey string    `json:"public_key"`
	CreatedAt time.Time `json:"created_at"`
	Revoked   bool      `json:"revoked"`
}

type deviceRegistry struct {
	Version  int                    `json:"version"`
	ServerID string                 `json:"server_id"`
	Devices  map[string]AdminDevice `json:"devices"`
}

func parseDeviceKey(encoded string) (*ecdsa.PublicKey, error) {
	if len(encoded) > 256 {
		return nil, errors.New("invalid P-256 public key")
	}
	der, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil {
		return nil, errors.New("invalid P-256 public key")
	}
	raw, err := x509.ParsePKIXPublicKey(der)
	key, ok := raw.(*ecdsa.PublicKey)
	if err != nil || !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("invalid P-256 public key")
	}
	return key, nil
}

func devicePath(state string) string { return state + ".devices-v2.json" }

func readDevices(state string) (deviceRegistry, error) {
	var registry deviceRegistry
	err := readPrivateJSON(devicePath(state), &registry)
	if err == nil && (registry.Version != 1 || !safeID.MatchString(registry.ServerID) || registry.Devices == nil) {
		err = errors.New("invalid admin device registry")
	}
	return registry, err
}

func mutateDevices(state string, mutation func(*deviceRegistry) error) error {
	path := devicePath(state)
	if err := os.MkdirAll(filepath.Dir(path), 0750); err != nil {
		return err
	}
	lock, err := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR, 0660)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}

	registry, err := readDevices(state)
	if os.IsNotExist(err) {
		id, randomErr := randomID(24)
		if randomErr != nil {
			return randomErr
		}
		registry = deviceRegistry{Version: 1, ServerID: id, Devices: make(map[string]AdminDevice)}
	} else if err != nil {
		return err
	}
	if err := mutation(&registry); err != nil {
		return err
	}
	return writePrivateJSON(path, registry)
}

// AddAdminDevice registers a locally supplied public key. No existing keys or
// automation credentials are replaced.
func AddAdminDevice(state, name, encoded string) (AdminDevice, string, error) {
	name, valid := clientName(name)
	if !valid {
		return AdminDevice{}, "", errors.New("invalid device name")
	}
	if _, err := parseDeviceKey(encoded); err != nil {
		return AdminDevice{}, "", err
	}
	id, err := randomID(18)
	if err != nil {
		return AdminDevice{}, "", err
	}
	device := AdminDevice{ID: id, Name: name, PublicKey: encoded, CreatedAt: time.Now().UTC()}
	var identity string
	err = mutateDevices(state, func(registry *deviceRegistry) error {
		if len(registry.Devices) >= deviceLimit {
			return errors.New("device registry is full")
		}
		for _, previous := range registry.Devices {
			if previous.PublicKey == encoded {
				return errors.New("device public key is already registered")
			}
		}
		registry.Devices[id] = device
		identity = registry.ServerID
		return nil
	})
	return device, identity, err
}

func ListAdminDevices(state string) ([]AdminDevice, error) {
	registry, err := readDevices(state)
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	devices := make([]AdminDevice, 0, len(registry.Devices))
	for _, device := range registry.Devices {
		devices = append(devices, device)
	}
	sort.Slice(devices, func(i, j int) bool { return devices[i].ID < devices[j].ID })
	return devices, nil
}

var errDeviceMissing = errors.New("device not found")

func RevokeAdminDevice(state, id string) error {
	return mutateDevices(state, func(registry *deviceRegistry) error {
		device, exists := registry.Devices[id]
		if !exists || device.Revoked {
			return errDeviceMissing
		}
		device.Revoked = true
		registry.Devices[id] = device
		return nil
	})
}

var errInvalidDeviceName = errors.New("invalid device name")

func RenameAdminDevice(state, id, name string) error {
	name, valid := clientName(name)
	if !valid { return errInvalidDeviceName }
	return mutateDevices(state, func(registry *deviceRegistry) error {
		device, exists := registry.Devices[id]
		if !exists || device.Revoked { return errDeviceMissing }
		device.Name = name
		registry.Devices[id] = device
		return nil
	})
}
