namespace Walky {
    public struct UnmountedDriveInfo {
        public string device;
        public string uuid;
        public string label;
        public bool encrypted;
        public int64 size;
    }

    /**
     * Main window: device state, progress and recent activity. The daemon owns
     * all synchronization; this window only observes and sends commands.
     */
    public class Window : Adw.ApplicationWindow {
        private Api api;
        private Adw.WindowTitle title_widget;
        private Adw.Banner banner;
        private Adw.ActionRow device_row;
        private Adw.ActionRow folder_row;
        private Gtk.Button change_folder_button;
        private Adw.ActionRow generation_row;
        private Gtk.Button history_button;
        private Adw.ActionRow last_sync_row;
        private Adw.ActionRow free_row;
        private Gtk.ProgressBar progress;
        private Gtk.Label progress_label;
        private Gtk.ListBox events_list;
        private Gtk.Button pause_button;
        private Gtk.Button mount_button;
        private Gtk.Button eject_button;
        private GLib.Menu mount_menu_section;
        private GLib.SimpleAction eject_action;
        private SettingsWindow? settings_window;
        private InitWindow? init_window;
        private RecoveryWindow? recovery_window;
        private Gtk.Button recovery_button;
        private Adw.ToastOverlay toast_overlay;
        private Adw.Toast? active_toast = null;
        private string last_state = "";
        private int64 last_generation = -1;
        private bool manual_sync_pending = false;
        private bool manual_sync_done = false;
        private int64 manual_sync_gen = -1;
        private bool has_attached_drive = false;
        private bool is_syncing = false;
        private bool mount_in_progress = false;
        private string last_mount_menu_sig = "";
        private UnmountedDriveInfo[] unmounted_drives = {};

        public Window (Gtk.Application app, Api api) {
            Object (
                application: app,
                title: "Walky",
                default_width: 560,
                default_height: 740
            );
            this.api = api;
            build_ui();
            close_request.connect(() => {
                hide();
                return true;
            });

            api.status_updated.connect(on_status);
            api.events_updated.connect(on_events);
            api.unmounted_drives_updated.connect(on_unmounted_drives);
            api.mount_finished.connect(on_mount_finished);
            api.mount_failed.connect(on_mount_failed);
            api.unavailable.connect(on_unavailable);
            api.verify_finished.connect(on_verify_finished);
            api.verify_failed.connect(on_verify_failed);
            api.repo_path_changed.connect(on_repo_path_changed);
            api.repo_path_failed.connect(on_repo_path_failed);
            api.sync_finished.connect(on_sync_finished);
            api.sync_failed.connect(on_sync_failed);

            GLib.Timeout.add_seconds(1, () => {
                api.refresh();
                return true;
            });
            api.refresh();
        }

        private void build_ui () {
            title_widget = new Adw.WindowTitle("Walky", "Connecting…");

            var header = new Adw.HeaderBar();
            header.set_title_widget(title_widget);
            header.pack_end(build_menu_button());

            banner = new Adw.Banner("Daemon unavailable");
            banner.button_label = "Start";
            banner.revealed = false;
            banner.button_clicked.connect(() => api.start_daemon());

            var content = new Gtk.Box(Gtk.Orientation.VERTICAL, 18);
            content.margin_top = 18;
            content.margin_bottom = 18;
            content.margin_start = 18;
            content.margin_end = 18;
            content.append(banner);
            content.append(build_status_group());
            content.append(build_progress());
            content.append(build_actions());
            content.append(build_events_group());

            var scroll = new Gtk.ScrolledWindow();
            scroll.set_child(content);
            scroll.vexpand = true;

            toast_overlay = new Adw.ToastOverlay();
            toast_overlay.set_child(scroll);

            var view = new Adw.ToolbarView();
            view.add_top_bar(header);
            view.set_content(toast_overlay);
            set_content(view);
        }

        private Gtk.Widget build_menu_button () {
            var menu = new GLib.Menu();
            menu.append("Sync now", "win.sync");
            menu.append("Pause / resume", "win.pause");
            mount_menu_section = new GLib.Menu();
            menu.append_section(null, mount_menu_section);
            menu.append("Eject drive", "win.eject");
            menu.append("Set up a drive…", "win.setup");
            menu.append("Recover drive…", "win.recover");
            menu.append("Settings…", "win.settings");
            menu.append("Quit", "app.quit");

            var button = new Gtk.MenuButton();
            button.icon_name = "open-menu-symbolic";
            button.menu_model = menu;
            button.tooltip_text = "Main menu";

            var actions = new GLib.SimpleActionGroup();

            var sync_action = new GLib.SimpleAction("sync", null);
            sync_action.activate.connect(() => api.sync_now());
            actions.add_action(sync_action);

            var pause_action = new GLib.SimpleAction("pause", null);
            pause_action.activate.connect(toggle_pause);
            actions.add_action(pause_action);

            var verify_action = new GLib.SimpleAction("verify", null);
            verify_action.activate.connect(run_verify);
            actions.add_action(verify_action);

            var mount_action = new GLib.SimpleAction("mount", GLib.VariantType.STRING);
            mount_action.activate.connect((param) => {
                var target = param != null ? param.get_string() : "";
                trigger_mount.begin(target);
            });
            actions.add_action(mount_action);

            eject_action = new GLib.SimpleAction("eject", null);
            eject_action.set_enabled(false);
            eject_action.activate.connect(() => api.eject());
            actions.add_action(eject_action);

            var settings_action = new GLib.SimpleAction("settings", null);
            settings_action.activate.connect(open_settings);
            actions.add_action(settings_action);

            var setup_action = new GLib.SimpleAction("setup", null);
            setup_action.activate.connect(open_setup);
            actions.add_action(setup_action);

            var recover_action = new GLib.SimpleAction("recover", null);
            recover_action.activate.connect(open_recovery);
            actions.add_action(recover_action);

            insert_action_group("win", actions);
            return button;
        }

        private Adw.PreferencesGroup build_status_group () {
            var group = new Adw.PreferencesGroup();
            group.title = "Status";

            device_row = new Adw.ActionRow();
            device_row.title = "Device";
            device_row.subtitle = "No drive";
            group.add(device_row);

            folder_row = new Adw.ActionRow();
            folder_row.title = "Folder";
            folder_row.subtitle = "Not configured";
            change_folder_button = new Gtk.Button.with_label("Change…");
            change_folder_button.valign = Gtk.Align.CENTER;
            change_folder_button.tooltip_text = "Choose a different local folder to synchronize with the drive";
            change_folder_button.clicked.connect(() => choose_sync_folder.begin());
            folder_row.add_suffix(change_folder_button);
            group.add(folder_row);

            generation_row = new Adw.ActionRow();
            generation_row.title = "Generation";
            generation_row.subtitle = "—";
            history_button = new Gtk.Button.with_label("History…");
            history_button.valign = Gtk.Align.CENTER;
            history_button.tooltip_text = "Browse past snapshots and restore individual files";
            history_button.sensitive = false;
            history_button.clicked.connect(open_history);
            generation_row.add_suffix(history_button);
            group.add(generation_row);

            last_sync_row = new Adw.ActionRow();
            last_sync_row.title = "Last sync";
            last_sync_row.subtitle = "never";
            group.add(last_sync_row);

            free_row = new Adw.ActionRow();
            free_row.title = "Free space";
            free_row.subtitle = "—";
            group.add(free_row);
            return group;
        }

        private Gtk.Widget build_progress () {
            var box = new Gtk.Box(Gtk.Orientation.VERTICAL, 6);
            progress = new Gtk.ProgressBar();
            progress.visible = false;
            progress.hexpand = true;
            progress_label = new Gtk.Label("");
            progress_label.halign = Gtk.Align.START;
            progress_label.add_css_class("dim-label");
            box.append(progress);
            box.append(progress_label);
            return box;
        }

        private Adw.PreferencesGroup build_events_group () {
            var group = new Adw.PreferencesGroup();
            group.title = "Recent files";

            events_list = new Gtk.ListBox();
            events_list.add_css_class("boxed-list");
            events_list.selection_mode = Gtk.SelectionMode.NONE;
            group.add(events_list);
            return group;
        }

        private Gtk.Widget build_actions () {
            var box = new Gtk.Box(Gtk.Orientation.HORIZONTAL, 12);
            box.halign = Gtk.Align.CENTER;
            box.margin_top = 6;

            var sync_button = new Gtk.Button.with_label("Sync now");
            sync_button.add_css_class("suggested-action");
            sync_button.tooltip_text = "Check the sync folder and drive for changes right now";
            sync_button.clicked.connect(trigger_sync);
            box.append(sync_button);

            pause_button = new Gtk.Button.with_label("Pause");
            pause_button.tooltip_text = "Pause or resume automatic background synchronization";
            pause_button.clicked.connect(toggle_pause);
            box.append(pause_button);

            mount_button = new Gtk.Button.with_label("Mount");
            mount_button.tooltip_text = "Unlock and mount the connected removable drive";
            mount_button.visible = false;
            mount_button.clicked.connect(() => {
                if (unmounted_drives.length > 0) {
                    var u = unmounted_drives[0];
                    trigger_mount.begin(u.device != "" ? u.device : u.uuid);
                }
            });
            box.append(mount_button);

            eject_button = new Gtk.Button.with_label("Eject");
            eject_button.tooltip_text = "Finish any active sync, safely unmount and power off the drive";
            eject_button.sensitive = false;
            eject_button.clicked.connect(() => api.eject());
            box.append(eject_button);

            var setup_button = new Gtk.Button.with_label("Set up a drive");
            setup_button.tooltip_text = "Initialize a new Walky drive or connect an existing one";
            setup_button.clicked.connect(open_setup);
            box.append(setup_button);

            recovery_button = new Gtk.Button.with_label("Recover drive…");
            recovery_button.add_css_class("destructive-action");
            recovery_button.tooltip_text = "Merge local files with a different Walky store without deletions";
            recovery_button.visible = false;
            recovery_button.clicked.connect(open_recovery);
            box.append(recovery_button);
            return box;
        }

        private void open_setup () {
            if (init_window == null) {
                init_window = new InitWindow(application as Gtk.Application, api);
            }
            init_window.present();
        }

        private void run_verify () {
            toast_overlay.add_toast(new Adw.Toast("Checking the store integrity…"));
            api.verify();
        }

        private void on_verify_finished (string summary) {
            toast_overlay.add_toast(new Adw.Toast("Integrity OK: " + summary));
            send_notification("Integrity check passed", summary);
        }

        private void on_verify_failed (string message) {
            toast_overlay.add_toast(new Adw.Toast("Integrity check failed: " + message));
            send_notification("Integrity check failed", message);
        }

        private async void choose_sync_folder () {
            var dialog = new Gtk.FileDialog();
            dialog.title = "Choose sync folder";
            try {
                var file = yield dialog.select_folder(this, null);
                var chosen = file.get_path();
                if (chosen == null || chosen == "") {
                    return;
                }
                if (chosen == folder_row.subtitle) {
                    return;
                }
                confirm_change_folder(chosen);
            } catch (Error e) {
                // Cancelled by the user.
            }
        }

        private void confirm_change_folder (string new_path) {
            var alert = new Adw.AlertDialog(
                "Change sync folder?",
                "Walky will start synchronizing with:\n%s\n\nFiles in the previous folder will not be deleted.".printf(new_path)
            );
            alert.add_response("cancel", "Cancel");
            alert.add_response("change", "Change folder");
            alert.set_response_appearance("change", Adw.ResponseAppearance.SUGGESTED);
            alert.default_response = "cancel";
            alert.close_response = "cancel";
            alert.response.connect((response) => {
                if (response == "change") {
                    api.set_repo_path(new_path);
                }
            });
            alert.present(this);
        }

        private void on_repo_path_changed (string repo_path) {
            folder_row.subtitle = repo_path;
            toast_overlay.add_toast(new Adw.Toast("Sync folder changed"));
        }

        private void show_toast (string text) {
            if (active_toast != null) {
                active_toast.dismiss();
            }
            active_toast = new Adw.Toast(text);
            active_toast.timeout = 3;
            toast_overlay.add_toast(active_toast);
        }

        private void trigger_sync () {
            manual_sync_pending = true;
            manual_sync_done = false;
            manual_sync_gen = last_generation;
            title_widget.subtitle = "Checking for changes…";
            show_toast("Checking for changes…");
            api.sync_now();
        }

        private void on_sync_finished () {
            manual_sync_done = true;
        }

        private void on_sync_failed (string message) {
            manual_sync_pending = false;
            manual_sync_done = false;
            show_toast("Sync failed: " + message);
        }

        private void on_repo_path_failed (string message) {
            toast_overlay.add_toast(new Adw.Toast("Cannot change folder: " + message));
        }

        private void open_recovery () {
            recovery_window = new RecoveryWindow(application as Gtk.Application, api);
            recovery_window.present();
        }

        private void open_history () {
            var win = new HistoryWindow(application as Gtk.Application, api);
            win.present();
        }

        private void open_settings () {
            if (settings_window == null) {
                settings_window = new SettingsWindow(application as Gtk.Application, api);
            } else {
                api.fetch_settings();
            }
            settings_window.present();
        }

        private void toggle_pause () {
            bool paused = pause_button.label == "Resume";
            api.pause(!paused);
        }

        private void on_status (GLib.Variant status) {
            var state = string_value(status, "state");
            title_widget.subtitle = state_text(state);

            var device = string_value(status, "device");
            var root = string_value(status, "store_root");
            has_attached_drive = root != "";
            if (root != "") {
                var text = device != "" ? "%s · %s".printf(device, root) : root;
                if (bool_value(status, "encryption_known")) {
                    text += bool_value(status, "encrypted") ? " · LUKS" : " · unencrypted";
                }
                device_row.subtitle = text;
            } else {
                update_unmounted_subtitle();
            }

            var repo_path = string_value(status, "repo_path");
            folder_row.subtitle = repo_path != "" ? repo_path : "Not configured";

            int64 generation = int_value(status, "generation");
            generation_row.subtitle = generation > 0 ? generation.to_string() : "—";
            history_button.sensitive = root != "" && generation > 0;

            int64 last_sync = int_value(status, "last_sync");
            last_sync_row.subtitle = last_sync > 0
                ? new GLib.DateTime.from_unix_local(last_sync).format("%Y-%m-%d %H:%M:%S")
                : "never";

            free_row.subtitle = human_bytes(int_value(status, "free_bytes"));

            uint32 done = uint_value(status, "progress_done");
            uint32 total = uint_value(status, "progress_total");
            bool syncing = state == "syncing";
            is_syncing = syncing;
            update_mount_ui();
            change_folder_button.sensitive = !syncing;
            progress.visible = syncing || total > 0;
            progress.fraction = total > 0 ? (double) done / (double) total : 0.0;
            progress_label.label = total > 0
                ? "%u / %u files".printf(done, total)
                : (syncing ? "Scanning…" : "");

            bool paused = bool_value(status, "paused");
            pause_button.label = paused ? "Resume" : "Pause";

            var error = string_value(status, "last_error");
            banner.revealed = error != "" && state != "needs_recovery";
            if (error != "" && state != "needs_recovery") {
                banner.title = error;
            }
            recovery_button.visible = state == "needs_recovery";

            if (state == "idle" && last_state == "syncing") {
                // Polling syncs with no changes must not spam notifications;
                // sync-finished notifications are also opt-in via notify_on_sync.
                if (generation != last_generation && bool_value(status, "notify_on_sync")) {
                    send_notification("Sync finished", "Generation %s".printf(generation.to_string()));
                }
            } else if (state == "error" && last_state != "error") {
                send_notification("Sync failed", error);
            }
            if (manual_sync_pending && manual_sync_done && state != "syncing") {
                manual_sync_pending = false;
                manual_sync_done = false;
                if (state == "error") {
                    show_toast("Sync failed: " + error);
                } else if (generation == manual_sync_gen) {
                    show_toast("Already up to date — nothing to sync");
                } else {
                    show_toast("Synced (generation %s)".printf(generation.to_string()));
                }
            }
            last_state = state;
            last_generation = generation;
        }

        private void on_events (GLib.Variant events) {
            Gtk.Widget? child = events_list.get_first_child();
            while (child != null) {
                events_list.remove(child);
                child = events_list.get_first_child();
            }

            string[] seen = {};
            uint shown = 0;
            uint count = (uint) events.n_children();
            for (uint i = 0; i < count && shown < 50; i++) {
                var item = events.get_child_value(i);
                var path = item.get_child_value(0).get_string();
                var op = item.get_child_value(1).get_string();
                var result = item.get_child_value(2).get_string();
                // Only file activity belongs under "Recent files"; attach,
                // sync and recovery events made the list look repetitive.
                if (op != "push" && op != "pull" && op != "delete" && op != "conflict") {
                    continue;
                }
                bool duplicate = false;
                foreach (var existing in seen) {
                    if (existing == path) {
                        duplicate = true;
                        break;
                    }
                }
                if (duplicate) {
                    continue;
                }
                seen += path;

                int64 size = item.get_child_value(3).get_int64();
                int64 ts = item.get_child_value(4).get_int64();
                var time = ts > 0
                    ? new GLib.DateTime.from_unix_local(ts).format("%Y-%m-%d %H:%M:%S")
                    : "";
                var row = new Adw.ActionRow();
                row.title = GLib.Markup.escape_text(path);
                if (size > 0) {
                    row.subtitle = "%s · %s · %s".printf(op_text(op), human_bytes(size), time);
                } else {
                    row.subtitle = "%s · %s".printf(op_text(op), time);
                }
                if (result != "ok" && result != "") {
                    row.subtitle += " · " + result;
                }
                events_list.append(row);
                shown++;
            }
            if (shown == 0) {
                var empty = new Adw.ActionRow();
                empty.title = "No file changes yet";
                events_list.append(empty);
            }
        }

        private void on_unavailable (string message) {
            has_attached_drive = false;
            is_syncing = false;
            unmounted_drives = {};
            update_mount_ui();
            if (last_state == "offline") {
                return;
            }
            last_state = "offline";
            title_widget.subtitle = "Daemon is not running";
            banner.title = message;
            banner.revealed = true;
            device_row.subtitle = "No drive";
            progress.visible = false;
        }

        private void on_unmounted_drives (GLib.Variant value) {
            UnmountedDriveInfo[] list = {};
            uint count = (uint) value.n_children();
            for (uint i = 0; i < count; i++) {
                var item = value.get_child_value(i);
                var info = UnmountedDriveInfo();
                info.device = item.get_child_value(0).get_string();
                info.uuid = item.get_child_value(1).get_string();
                info.label = item.get_child_value(2).get_string();
                info.encrypted = item.get_child_value(3).get_boolean();
                info.size = item.get_child_value(4).get_int64();
                list += info;
            }
            unmounted_drives = list;
            if (!has_attached_drive) {
                update_unmounted_subtitle();
            }
            update_mount_ui();
        }

        private void update_unmounted_subtitle () {
            if (unmounted_drives.length > 0) {
                var u = unmounted_drives[0];
                device_row.subtitle = u.encrypted
                    ? "%s · LUKS (not mounted)".printf(u.label)
                    : "%s · not mounted".printf(u.label);
            } else {
                device_row.subtitle = "No drive";
            }
        }

        private void update_mount_ui () {
            bool can_eject = has_attached_drive && !is_syncing;
            eject_button.sensitive = can_eject;
            eject_action.set_enabled(can_eject);

            if (!has_attached_drive && unmounted_drives.length > 0) {
                mount_button.label = "Mount " + unmounted_drives[0].label;
                mount_button.visible = true;
                mount_button.sensitive = !mount_in_progress;
            } else {
                mount_button.visible = false;
            }

            var sig = new GLib.StringBuilder();
            if (has_attached_drive) {
                sig.append("attached");
            } else {
                foreach (var u in unmounted_drives) {
                    var target = u.device != "" ? u.device : u.uuid;
                    sig.append(target);
                    sig.append_c(':');
                    sig.append(u.label);
                    sig.append_c(';');
                }
            }
            if (sig.str == last_mount_menu_sig) {
                return;
            }
            last_mount_menu_sig = sig.str;
            mount_menu_section.remove_all();
            if (!has_attached_drive) {
                foreach (var u in unmounted_drives) {
                    var target = u.device != "" ? u.device : u.uuid;
                    var item = new GLib.MenuItem("Mount " + u.label, null);
                    item.set_action_and_target_value("win.mount", new GLib.Variant.string(target));
                    mount_menu_section.append_item(item);
                }
            }
        }

        private async void trigger_mount (string target) {
            if (mount_in_progress) {
                return;
            }
            mount_in_progress = true;
            update_mount_ui();
            try {
                yield VolumeMounter.mount_target(target, this);
                mount_in_progress = false;
                update_mount_ui();
                api.refresh();
            } catch (GLib.Error e) {
                if (e is GLib.IOError.NOT_FOUND) {
                    api.mount_drive(target);
                    return;
                }
                mount_in_progress = false;
                update_mount_ui();
                if (!VolumeMounter.is_cancelled(e)) {
                    show_toast("Mount failed: " + e.message);
                }
            }
        }

        private void on_mount_finished () {
            mount_in_progress = false;
            update_mount_ui();
            api.refresh();
        }

        private void on_mount_failed (string message) {
            mount_in_progress = false;
            update_mount_ui();
            if (!message.contains("mount cancelled")) {
                show_toast("Mount failed: " + message);
            }
        }

        private void send_notification (string heading, string body) {
            var notification = new GLib.Notification(heading);
            notification.set_body(body);
            var app = application as Gtk.Application;
            if (app != null) {
                app.send_notification(null, notification);
            }
        }

        private static string state_text (string state) {
            switch (state) {
                case "idle": return "Up to date";
                case "syncing": return "Syncing…";
                case "paused": return "Paused";
                case "error": return "Error";
                case "no_device": return "No drive";
                case "needs_recovery": return "Recovery required";
                default: return state;
            }
        }

        private static string op_text (string op) {
            switch (op) {
                case "push": return "Uploaded";
                case "pull": return "Downloaded";
                case "delete": return "Deleted";
                case "conflict": return "Conflict";
                case "attach": return "Attached";
                case "detach": return "Detached";
                case "sync": return "Sync";
                case "recovery": return "Recovery";
                case "recover": return "Recovery";
                default: return op;
            }
        }

        private static string string_value (GLib.Variant dict, string key) {
            var value = dict.lookup_value(key, new GLib.VariantType("s"));
            return value != null ? value.get_string() : "";
        }

        private static int64 int_value (GLib.Variant dict, string key) {
            var value = dict.lookup_value(key, new GLib.VariantType("x"));
            return value != null ? value.get_int64() : 0;
        }

        private static uint32 uint_value (GLib.Variant dict, string key) {
            var value = dict.lookup_value(key, new GLib.VariantType("u"));
            return value != null ? value.get_uint32() : 0;
        }

        private static bool bool_value (GLib.Variant dict, string key) {
            var value = dict.lookup_value(key, new GLib.VariantType("b"));
            return value != null ? value.get_boolean() : false;
        }

        private static string human_bytes (int64 bytes) {
            if (bytes <= 0) {
                return "—";
            }
            string[] units = { "B", "KiB", "MiB", "GiB", "TiB" };
            double value = bytes;
            int unit = 0;
            while (value >= 1024 && unit < units.length - 1) {
                value /= 1024;
                unit++;
            }
            return "%.1f %s".printf(value, units[unit]);
        }
    }
}
