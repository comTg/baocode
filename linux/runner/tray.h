#ifndef RUNNER_TRAY_H_
#define RUNNER_TRAY_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Install before the Flutter view connects its delete-event handler. The
// window owns the tray for the lifetime of the Flutter view.
void linux_tray_register(GtkWindow* window, FlBinaryMessenger* messenger,
                         const char* assets_path);

#endif  // RUNNER_TRAY_H_
