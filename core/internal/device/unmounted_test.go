package device

import (
	"testing"

	"github.com/godbus/dbus/v5"
)

func TestFindUnmountedVolumesLockedLUKSAndFilters(t *testing.T) {
	usbDrive := dbus.ObjectPath("/org/freedesktop/UDisks2/drives/usb1")
	nvmeDrive := dbus.ObjectPath("/org/freedesktop/UDisks2/drives/nvme0")

	objects := map[dbus.ObjectPath]map[string]map[string]dbus.Variant{
		usbDrive: {
			"org.freedesktop.UDisks2.Drive": {
				"Removable":     dbus.MakeVariant(true),
				"ConnectionBus": dbus.MakeVariant("usb"),
			},
		},
		nvmeDrive: {
			"org.freedesktop.UDisks2.Drive": {
				"Removable":     dbus.MakeVariant(false),
				"ConnectionBus": dbus.MakeVariant(""),
			},
		},
		// Cold-plugged locked LUKS partition on USB (no outer IdLabel).
		"/org/freedesktop/UDisks2/block_devices/sda1": {
			"org.freedesktop.UDisks2.Block": {
				"Device":     dbus.MakeVariant([]byte("/dev/sda1\x00")),
				"Drive":      dbus.MakeVariant(usbDrive),
				"IdUsage":    dbus.MakeVariant("crypto"),
				"IdType":     dbus.MakeVariant("crypto_LUKS"),
				"IdLabel":    dbus.MakeVariant(""),
				"IdUUID":     dbus.MakeVariant("e6599bc2-d5cc-4b4d-ac08-4c138199762f"),
				"Size":       dbus.MakeVariant(uint64(63299387392)),
				"HintIgnore": dbus.MakeVariant(false),
				"HintSystem": dbus.MakeVariant(false),
			},
			"org.freedesktop.UDisks2.Encrypted": {
				"CleartextDevice": dbus.MakeVariant(dbus.ObjectPath("/")),
			},
		},
		// Hidden EFI vfat partition on the same USB stick: must be ignored.
		"/org/freedesktop/UDisks2/block_devices/sda2": {
			"org.freedesktop.UDisks2.Block": {
				"Device":     dbus.MakeVariant([]byte("/dev/sda2\x00")),
				"Drive":      dbus.MakeVariant(usbDrive),
				"IdUsage":    dbus.MakeVariant("filesystem"),
				"IdType":     dbus.MakeVariant("vfat"),
				"IdLabel":    dbus.MakeVariant("VTOYEFI"),
				"HintIgnore": dbus.MakeVariant(true),
				"HintSystem": dbus.MakeVariant(false),
			},
			"org.freedesktop.UDisks2.Filesystem": {
				"MountPoints": dbus.MakeVariant([][]byte{}),
			},
		},
		// Visible vfat partition on USB: still ignored because Walky is ext4-only.
		"/org/freedesktop/UDisks2/block_devices/sdb1": {
			"org.freedesktop.UDisks2.Block": {
				"Device":     dbus.MakeVariant([]byte("/dev/sdb1\x00")),
				"Drive":      dbus.MakeVariant(usbDrive),
				"IdUsage":    dbus.MakeVariant("filesystem"),
				"IdType":     dbus.MakeVariant("vfat"),
				"IdLabel":    dbus.MakeVariant("FATUSB"),
				"HintIgnore": dbus.MakeVariant(false),
				"HintSystem": dbus.MakeVariant(false),
			},
			"org.freedesktop.UDisks2.Filesystem": {
				"MountPoints": dbus.MakeVariant([][]byte{}),
			},
		},
		// Internal NVMe LUKS partition: must never be offered.
		"/org/freedesktop/UDisks2/block_devices/nvme0n1p2": {
			"org.freedesktop.UDisks2.Block": {
				"Device":     dbus.MakeVariant([]byte("/dev/nvme0n1p2\x00")),
				"Drive":      dbus.MakeVariant(nvmeDrive),
				"IdType":     dbus.MakeVariant("crypto_LUKS"),
				"IdUUID":     dbus.MakeVariant("internal-uuid"),
				"HintIgnore": dbus.MakeVariant(false),
				"HintSystem": dbus.MakeVariant(true),
			},
			"org.freedesktop.UDisks2.Encrypted": {
				"CleartextDevice": dbus.MakeVariant(dbus.ObjectPath("/")),
			},
		},
	}

	// First-time cold boot without cached label falls back to Nautilus-style size+Encrypted.
	got := FindUnmountedVolumes(objects, nil)
	if len(got) != 1 {
		t.Fatalf("got %d volumes, want 1: %+v", len(got), got)
	}
	if got[0].Device != "/dev/sda1" || !got[0].Encrypted || got[0].Label != "63 GB Encrypted" || got[0].Known {
		t.Fatalf("first-time volume = %+v", got[0])
	}

	// Once Walky has seen the inner filesystem label, the locked LUKS container
	// is shown under its real label ("ijin_c") and marked Known.
	known := map[string]string{"e6599bc2-d5cc-4b4d-ac08-4c138199762f": "ijin_c"}
	got = FindUnmountedVolumes(objects, known)
	if len(got) != 1 {
		t.Fatalf("got %d volumes, want 1", len(got))
	}
	if got[0].Label != "ijin_c" || !got[0].Known {
		t.Fatalf("known volume = %+v, want label ijin_c (Known=true)", got[0])
	}
}

func TestFindUnmountedVolumesUnlockedCleartextAndMounted(t *testing.T) {
	usbDrive := dbus.ObjectPath("/org/freedesktop/UDisks2/drives/usb1")
	backing := dbus.ObjectPath("/org/freedesktop/UDisks2/block_devices/sda1")
	cleartext := dbus.ObjectPath("/org/freedesktop/UDisks2/block_devices/dm_2d0")

	objects := map[dbus.ObjectPath]map[string]map[string]dbus.Variant{
		usbDrive: {
			"org.freedesktop.UDisks2.Drive": {"Removable": dbus.MakeVariant(true)},
		},
		backing: {
			"org.freedesktop.UDisks2.Block": {
				"Device":     dbus.MakeVariant([]byte("/dev/sda1\x00")),
				"Drive":      dbus.MakeVariant(usbDrive),
				"IdUUID":     dbus.MakeVariant("luks-uuid"),
				"HintIgnore": dbus.MakeVariant(false),
				"HintSystem": dbus.MakeVariant(false),
			},
			"org.freedesktop.UDisks2.Encrypted": {
				"CleartextDevice": dbus.MakeVariant(cleartext),
			},
		},
		// Unlocked LUKS cleartext ext4 (note udisks sets HintSystem=true and Drive="/" on dm-*).
		cleartext: {
			"org.freedesktop.UDisks2.Block": {
				"Device":              dbus.MakeVariant([]byte("/dev/dm-0\x00")),
				"Drive":               dbus.MakeVariant(dbus.ObjectPath("/")),
				"CryptoBackingDevice": dbus.MakeVariant(backing),
				"IdType":              dbus.MakeVariant("ext4"),
				"IdLabel":             dbus.MakeVariant("ijin_c"),
				"IdUUID":              dbus.MakeVariant("ext4-uuid"),
				"HintIgnore":          dbus.MakeVariant(false),
				"HintSystem":          dbus.MakeVariant(true),
			},
			"org.freedesktop.UDisks2.Filesystem": {
				"MountPoints": dbus.MakeVariant([][]byte{}),
			},
		},
	}

	got := FindUnmountedVolumes(objects, nil)
	if len(got) != 1 {
		t.Fatalf("got %d volumes, want 1: %+v", len(got), got)
	}
	if got[0].Device != "/dev/dm-0" || got[0].Label != "ijin_c" || !got[0].Encrypted {
		t.Fatalf("unlocked cleartext volume = %+v", got[0])
	}

	// Once mounted, neither backing nor cleartext is returned, and MountedUUIDLabels
	// learns both UUIDs.
	objects[cleartext]["org.freedesktop.UDisks2.Filesystem"]["MountPoints"] = dbus.MakeVariant(
		[][]byte{[]byte("/run/media/ijin/ijin_c\x00")},
	)
	if none := FindUnmountedVolumes(objects, nil); len(none) != 0 {
		t.Fatalf("mounted drive still listed as unmounted: %+v", none)
	}

	learned := MountedUUIDLabels(objects, "/run/media/ijin/ijin_c", "")
	if learned["luks-uuid"] != "ijin_c" || learned["ext4-uuid"] != "ijin_c" {
		t.Fatalf("learned labels = %+v", learned)
	}
}

func TestSelectUnmountedVolume(t *testing.T) {
	vols := []UnmountedVolume{
		{Device: "/dev/sda1", UUID: "u1", Label: "ijin_c", Encrypted: true, Known: true},
		{Device: "/dev/sdb1", UUID: "u2", Label: "other_usb", Encrypted: false, Known: false},
	}
	// Empty target prefers the single known Walky drive even when another USB stick is present.
	v, err := SelectUnmountedVolume(vols, "")
	if err != nil || v.Device != "/dev/sda1" {
		t.Fatalf("empty target got %+v, err=%v", v, err)
	}
	// Explicit selection by label (case-insensitive), UUID, or device node.
	for _, q := range []string{"other_usb", "OTHER_USB", "u2", "/dev/sdb1"} {
		v, err = SelectUnmountedVolume(vols, q)
		if err != nil || v.Device != "/dev/sdb1" {
			t.Fatalf("SelectUnmountedVolume(%q) = %+v, %v", q, v, err)
		}
	}
	// Two unknown drives with empty target is ambiguous.
	vols[0].Known = false
	if _, err := SelectUnmountedVolume(vols, ""); err == nil {
		t.Fatal("expected ambiguity error when multiple unknown drives exist")
	}
}
