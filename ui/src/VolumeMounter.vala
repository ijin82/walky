namespace Walky {
    /**
     * Unlocks and mounts removable GIO volumes through Gtk.MountOperation,
     * reusing the desktop's native LUKS passphrase dialog and keyring storage
     * identically to Nautilus.
     */
    public class VolumeMounter : GLib.Object {
        public static async void mount_target (string target, Gtk.Window? parent) throws GLib.Error {
            var monitor = GLib.VolumeMonitor.get();
            var vol = find_volume(monitor, target);
            if (vol == null) {
                throw new GLib.IOError.NOT_FOUND(
                    target != "" ? "Volume %s was not found".printf(target) : "No unmounted volume found");
            }
            if (vol.get_mount() != null) {
                return;
            }
            var op = new Gtk.MountOperation(parent);
            yield vol.mount(GLib.MountMountFlags.NONE, op, null);
        }

        public static GLib.Volume? find_volume (GLib.VolumeMonitor monitor, string target) {
            GLib.Volume? first_unmounted = null;
            uint unmounted_count = 0;
            foreach (var vol in monitor.get_volumes()) {
                if (vol.get_mount() != null) {
                    continue;
                }
                unmounted_count++;
                if (first_unmounted == null) {
                    first_unmounted = vol;
                }
                if (target == "") {
                    continue;
                }
                var dev = vol.get_identifier("unix-device");
                var id_uuid = vol.get_identifier("uuid");
                var vol_uuid = vol.get_uuid();
                if ((dev != null && dev == target) ||
                    (id_uuid != null && id_uuid == target) ||
                    (vol_uuid != null && vol_uuid == target) ||
                    vol.get_name() == target) {
                    return vol;
                }
            }
            if (target == "" && unmounted_count == 1) {
                return first_unmounted;
            }
            return null;
        }

        public static bool is_cancelled (GLib.Error e) {
            return e is GLib.IOError.CANCELLED ||
                   e is GLib.IOError.FAILED_HANDLED;
        }

        public static int run_headless_mount (string target) {
            if (!Gtk.init_check()) {
                GLib.stderr.printf("Graphical display is not available\n");
                return 1;
            }
            var loop = new GLib.MainLoop(null, false);
            int exit_code = 0;
            mount_target.begin(target, null, (obj, res) => {
                try {
                    mount_target.end(res);
                } catch (GLib.Error e) {
                    if (!is_cancelled(e)) {
                        GLib.stderr.printf("%s\n", e.message);
                    } else {
                        GLib.stderr.printf("mount cancelled\n");
                    }
                    exit_code = 1;
                }
                loop.quit();
            });
            loop.run();
            return exit_code;
        }
    }
}
