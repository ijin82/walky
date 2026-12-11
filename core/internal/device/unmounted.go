package device

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"

	"github.com/godbus/dbus/v5"
)

// UnmountedVolume describes a removable LUKS container or ext4 filesystem that
// is present in udisks2 but not currently mounted.
type UnmountedVolume struct {
	ObjectPath dbus.ObjectPath
	Device     string
	UUID       string
	Label      string
	Encrypted  bool
	Size       int64
	Known      bool
}

// ListUnmountedVolumes queries udisks2 on the system bus for removable LUKS
// containers and unmounted removable ext4 filesystems.
func ListUnmountedVolumes(ctx context.Context, knownLabels map[string]string) ([]UnmountedVolume, error) {
	objects, err := listUDisksObjects(ctx)
	if err != nil {
		return nil, err
	}
	return FindUnmountedVolumes(objects, knownLabels), nil
}

// LearnMountedLabels inspects udisks2 for a mounted filesystem and returns
// UUID-to-label entries for both the cleartext filesystem and any underlying
// LUKS container.
func LearnMountedLabels(ctx context.Context, mountPoint, fallbackLabel string) (map[string]string, error) {
	objects, err := listUDisksObjects(ctx)
	if err != nil {
		return nil, err
	}
	return MountedUUIDLabels(objects, mountPoint, fallbackLabel), nil
}

// MountVolume mounts or unlocks-and-mounts an unmounted removable volume
// matching target (device node, UUID, label, or empty when unambiguous). Plain
// ext4 filesystems are mounted directly through udisks2 first; locked LUKS
// containers (or mounts requiring desktop interaction) delegate to
// `walky-ui --mount`, which uses GIO + Gtk.MountOperation just like Nautilus.
func MountVolume(ctx context.Context, target string, knownLabels map[string]string) (string, error) {
	conn, err := dbus.SystemBus()
	if err != nil {
		return "", fmt.Errorf("system bus: %w", err)
	}
	objects, err := listUDisksObjectsWithConn(ctx, conn)
	if err != nil {
		return "", err
	}
	vols := FindUnmountedVolumes(objects, knownLabels)
	chosen, err := SelectUnmountedVolume(vols, target)
	if err != nil {
		return "", err
	}

	if ifaces, ok := objects[chosen.ObjectPath]; ok {
		if _, hasFS := ifaces["org.freedesktop.UDisks2.Filesystem"]; hasFS {
			options := map[string]dbus.Variant{"options": dbus.MakeVariant("noatime")}
			call := conn.Object(udisksName, chosen.ObjectPath).CallWithContext(ctx,
				"org.freedesktop.UDisks2.Filesystem.Mount", 0, options)
			if call.Err == nil {
				return chosen.Label, nil
			}
		}
	}

	uiBin, err := findUIBinary()
	if err != nil {
		return "", fmt.Errorf("mount %s: %w", chosen.Label, err)
	}
	mountArg := chosen.Device
	if mountArg == "" {
		mountArg = chosen.UUID
	}
	var stderr bytes.Buffer
	cmd := exec.CommandContext(ctx, uiBin, "--mount", mountArg)
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg != "" {
			return "", fmt.Errorf("mount %s: %s", chosen.Label, msg)
		}
		return "", fmt.Errorf("mount %s: %w", chosen.Label, err)
	}
	return chosen.Label, nil
}

// SelectUnmountedVolume picks one candidate matching target (by device path,
// UUID or label). When target is empty, a single candidate or a single known
// Walky volume is chosen automatically.
func SelectUnmountedVolume(vols []UnmountedVolume, target string) (UnmountedVolume, error) {
	if len(vols) == 0 {
		return UnmountedVolume{}, errors.New("no unmounted removable drive found")
	}
	target = strings.TrimSpace(target)
	if target == "" {
		if len(vols) == 1 {
			return vols[0], nil
		}
		var known []UnmountedVolume
		for _, v := range vols {
			if v.Known {
				known = append(known, v)
			}
		}
		if len(known) == 1 {
			return known[0], nil
		}
		return UnmountedVolume{}, errors.New("multiple unmounted drives found; choose a specific drive")
	}
	for _, v := range vols {
		if v.Device == target || (v.UUID != "" && v.UUID == target) || v.Label == target {
			return v, nil
		}
	}
	for _, v := range vols {
		if strings.EqualFold(v.Label, target) {
			return v, nil
		}
	}
	return UnmountedVolume{}, fmt.Errorf("unmounted drive %q not found", target)
}

// FindUnmountedVolumes returns removable locked LUKS containers and unmounted
// removable ext4 filesystems from a udisks2 GetManagedObjects snapshot. It is
// pure so it can be unit-tested without udisks2.
func FindUnmountedVolumes(objects map[dbus.ObjectPath]map[string]map[string]dbus.Variant, knownLabels map[string]string) []UnmountedVolume {
	var out []UnmountedVolume
	for path, ifaces := range objects {
		block, ok := ifaces["org.freedesktop.UDisks2.Block"]
		if !ok || boolProp(block, "HintIgnore") {
			continue
		}

		// Case 1: locked LUKS container on a removable drive.
		if enc, isEnc := ifaces["org.freedesktop.UDisks2.Encrypted"]; isEnc {
			cleartext := objectPathProp(enc, "CleartextDevice")
			if cleartext != "" && cleartext != "/" {
				// Already unlocked; its cleartext block object is handled below.
				continue
			}
			if boolProp(block, "HintSystem") {
				continue
			}
			if !isRemovableDrive(objects, blockDrive(objects, ifaces)) {
				continue
			}
			dev := deviceNode(block)
			uuid := stringProp(block, "IdUUID")
			if dev == "" && uuid == "" {
				continue
			}
			size := int64(uint64Prop(block, "Size"))
			label, known := resolveVolumeLabel(objects, ifaces, block, uuid, "", true, size, dev, knownLabels)
			out = append(out, UnmountedVolume{
				ObjectPath: path,
				Device:     dev,
				UUID:       uuid,
				Label:      label,
				Encrypted:  true,
				Size:       size,
				Known:      known,
			})
			continue
		}

		// Case 2: unmounted ext4 filesystem (plain removable drive or an
		// already-unlocked LUKS cleartext block device).
		fs, isFS := ifaces["org.freedesktop.UDisks2.Filesystem"]
		if !isFS || hasMountPoints(fs) {
			continue
		}
		if stringProp(block, "IdType") != "ext4" {
			continue
		}
		backing := encryptedBacking(objects, path)
		encrypted := backing != ""
		var backingUUID string
		if encrypted {
			bBlock, ok := objects[backing]["org.freedesktop.UDisks2.Block"]
			if !ok || boolProp(bBlock, "HintIgnore") || boolProp(bBlock, "HintSystem") {
				continue
			}
			backingUUID = stringProp(bBlock, "IdUUID")
		} else if boolProp(block, "HintSystem") {
			continue
		}
		if !isRemovableDrive(objects, blockDrive(objects, ifaces)) {
			continue
		}
		dev := deviceNode(block)
		uuid := stringProp(block, "IdUUID")
		if dev == "" && uuid == "" {
			continue
		}
		size := int64(uint64Prop(block, "Size"))
		label, known := resolveVolumeLabel(objects, ifaces, block, uuid, backingUUID, encrypted, size, dev, knownLabels)
		out = append(out, UnmountedVolume{
			ObjectPath: path,
			Device:     dev,
			UUID:       uuid,
			Label:      label,
			Encrypted:  encrypted,
			Size:       size,
			Known:      known,
		})
	}

	sort.Slice(out, func(i, j int) bool {
		if out[i].Known != out[j].Known {
			return out[i].Known
		}
		if out[i].Device != out[j].Device {
			return out[i].Device < out[j].Device
		}
		return string(out[i].ObjectPath) < string(out[j].ObjectPath)
	})
	return out
}

// MountedUUIDLabels extracts UUID-to-label mappings for the filesystem mounted
// at mountPoint, including its underlying LUKS backing container when present.
func MountedUUIDLabels(objects map[dbus.ObjectPath]map[string]map[string]dbus.Variant, mountPoint, fallbackLabel string) map[string]string {
	fsPath, _, err := FindMount(objects, mountPoint)
	if err != nil {
		return nil
	}
	ifaces, ok := objects[fsPath]
	if !ok {
		return nil
	}
	block := ifaces["org.freedesktop.UDisks2.Block"]
	label := strings.TrimSpace(stringProp(block, "IdLabel"))
	if label == "" {
		label = strings.TrimSpace(fallbackLabel)
	}
	if label == "" {
		base := filepath.Base(mountPoint)
		if base != "" && base != "." && base != string(filepath.Separator) {
			label = base
		}
	}
	if label == "" {
		return nil
	}
	out := make(map[string]string)
	if fsUUID := strings.TrimSpace(stringProp(block, "IdUUID")); fsUUID != "" {
		out[fsUUID] = label
	}
	if backing := encryptedBacking(objects, fsPath); backing != "" {
		if bBlock, ok := objects[backing]["org.freedesktop.UDisks2.Block"]; ok {
			if bUUID := strings.TrimSpace(stringProp(bBlock, "IdUUID")); bUUID != "" {
				out[bUUID] = label
			}
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func resolveVolumeLabel(
	objects map[dbus.ObjectPath]map[string]map[string]dbus.Variant,
	ifaces map[string]map[string]dbus.Variant,
	block map[string]dbus.Variant,
	uuid, backingUUID string,
	encrypted bool,
	size int64,
	dev string,
	knownLabels map[string]string,
) (string, bool) {
	if idLabel := strings.TrimSpace(stringProp(block, "IdLabel")); idLabel != "" {
		known := (uuid != "" && knownLabels[uuid] != "") || (backingUUID != "" && knownLabels[backingUUID] != "")
		return idLabel, known
	}
	if uuid != "" {
		if l := strings.TrimSpace(knownLabels[uuid]); l != "" {
			return l, true
		}
	}
	if backingUUID != "" {
		if l := strings.TrimSpace(knownLabels[backingUUID]); l != "" {
			return l, true
		}
	}
	if hint := strings.TrimSpace(stringProp(block, "HintName")); hint != "" {
		return hint, false
	}
	if part, ok := ifaces["org.freedesktop.UDisks2.Partition"]; ok {
		if name := strings.TrimSpace(stringProp(part, "Name")); name != "" {
			return name, false
		}
	}
	if drivePath := blockDrive(objects, ifaces); drivePath != "" && drivePath != "/" {
		if dProps, ok := objects[drivePath]["org.freedesktop.UDisks2.Drive"]; ok {
			vendor := strings.TrimSpace(stringProp(dProps, "Vendor"))
			model := strings.TrimSpace(stringProp(dProps, "Model"))
			name := strings.TrimSpace(vendor + " " + model)
			if name != "" {
				return name, false
			}
		}
	}
	if size > 0 {
		if encrypted {
			return fmt.Sprintf("%s Encrypted", formatDecimalSize(size)), false
		}
		return fmt.Sprintf("%s Drive", formatDecimalSize(size)), false
	}
	if encrypted {
		return "Encrypted drive", false
	}
	if dev != "" {
		return filepath.Base(dev), false
	}
	return "Removable drive", false
}

// formatDecimalSize formats bytes using SI units (GB/MB), matching how udisks2
// and Nautilus label unnamed volumes (e.g. "63 GB Encrypted").
func formatDecimalSize(bytes int64) string {
	const (
		mb = 1_000_000
		gb = 1_000_000_000
		tb = 1_000_000_000_000
	)
	switch {
	case bytes >= tb:
		return fmt.Sprintf("%.1f TB", float64(bytes)/float64(tb))
	case bytes >= 10*gb:
		return fmt.Sprintf("%.0f GB", float64(bytes)/float64(gb))
	case bytes >= gb:
		return fmt.Sprintf("%.1f GB", float64(bytes)/float64(gb))
	case bytes >= mb:
		return fmt.Sprintf("%.0f MB", float64(bytes)/float64(mb))
	default:
		return fmt.Sprintf("%d B", bytes)
	}
}

func isRemovableDrive(objects map[dbus.ObjectPath]map[string]map[string]dbus.Variant, drivePath dbus.ObjectPath) bool {
	if drivePath == "" || drivePath == "/" {
		return false
	}
	drive, ok := objects[drivePath]["org.freedesktop.UDisks2.Drive"]
	if !ok {
		return false
	}
	if boolProp(drive, "Removable") || boolProp(drive, "MediaRemovable") ||
		boolProp(drive, "Ejectable") || boolProp(drive, "CanPowerOff") {
		return true
	}
	switch stringProp(drive, "ConnectionBus") {
	case "usb", "sdio", "ieee1394":
		return true
	}
	return false
}

func hasMountPoints(fs map[string]dbus.Variant) bool {
	raw, ok := fs["MountPoints"]
	if !ok {
		return false
	}
	points, ok := raw.Value().([][]byte)
	if !ok {
		return false
	}
	for _, p := range points {
		if strings.TrimRight(string(p), "\x00") != "" {
			return true
		}
	}
	return false
}

func deviceNode(block map[string]dbus.Variant) string {
	for _, key := range []string{"Device", "PreferredDevice"} {
		v, ok := block[key]
		if !ok {
			continue
		}
		if b, ok := v.Value().([]byte); ok {
			if s := strings.TrimRight(string(b), "\x00"); s != "" {
				return s
			}
		}
		if s, ok := v.Value().(string); ok && s != "" {
			return strings.TrimRight(s, "\x00")
		}
	}
	return ""
}

func stringProp(props map[string]dbus.Variant, key string) string {
	if v, ok := props[key]; ok {
		if s, ok := v.Value().(string); ok {
			return s
		}
	}
	return ""
}

func boolProp(props map[string]dbus.Variant, key string) bool {
	if v, ok := props[key]; ok {
		if b, ok := v.Value().(bool); ok {
			return b
		}
	}
	return false
}

func uint64Prop(props map[string]dbus.Variant, key string) uint64 {
	if v, ok := props[key]; ok {
		switch n := v.Value().(type) {
		case uint64:
			return n
		case int64:
			if n > 0 {
				return uint64(n)
			}
		}
	}
	return 0
}

func objectPathProp(props map[string]dbus.Variant, key string) dbus.ObjectPath {
	if v, ok := props[key]; ok {
		if p, ok := v.Value().(dbus.ObjectPath); ok {
			return p
		}
		if s, ok := v.Value().(string); ok {
			return dbus.ObjectPath(s)
		}
	}
	return ""
}

func listUDisksObjects(ctx context.Context) (map[dbus.ObjectPath]map[string]map[string]dbus.Variant, error) {
	conn, err := dbus.SystemBus()
	if err != nil {
		return nil, fmt.Errorf("system bus: %w", err)
	}
	return listUDisksObjectsWithConn(ctx, conn)
}

func listUDisksObjectsWithConn(ctx context.Context, conn *dbus.Conn) (map[dbus.ObjectPath]map[string]map[string]dbus.Variant, error) {
	obj := conn.Object(udisksName, udisksRoot)
	var objects map[dbus.ObjectPath]map[string]map[string]dbus.Variant
	if err := obj.CallWithContext(ctx, "org.freedesktop.DBus.ObjectManager.GetManagedObjects", 0).Store(&objects); err != nil {
		return nil, fmt.Errorf("list udisks objects: %w", err)
	}
	return objects, nil
}

func findUIBinary() (string, error) {
	if exe, err := os.Executable(); err == nil {
		sibling := filepath.Join(filepath.Dir(exe), "walky-ui")
		if _, statErr := os.Stat(sibling); statErr == nil {
			return sibling, nil
		}
	}
	if path, err := exec.LookPath("walky-ui"); err == nil {
		return path, nil
	}
	if home, err := os.UserHomeDir(); err == nil {
		candidate := filepath.Join(home, ".local", "bin", "walky-ui")
		if _, statErr := os.Stat(candidate); statErr == nil {
			return candidate, nil
		}
	}
	return "", errors.New("walky-ui was not found (required for interactive drive unlocking)")
}
