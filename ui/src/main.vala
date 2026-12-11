int main (string[] args) {
    for (int i = 1; i < args.length; i++) {
        if (args[i] == "--mount") {
            string target = (i + 1 < args.length) ? args[i + 1] : "";
            return Walky.VolumeMounter.run_headless_mount (target);
        }
    }
    var app = new Walky.Application ();
    return app.run (args);
}
