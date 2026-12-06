// A small C layer over the embedded CPython, so Swift never touches the
// Python C API directly. All functions are thread-safe: each call takes the
// GIL for itself. Call them from background threads only. The Apple WebKit
// JS plugin schedules work on the main run loop and waits for it, so a call
// from the main thread would deadlock.

#ifndef VL_PYTHON_BRIDGE_H
#define VL_PYTHON_BRIDGE_H

#include <stdint.h>

/// Called by Python code through `_vlhost.emit(token, line)`.
/// Return non-zero to ask the running call to cancel.
typedef int (*vl_event_callback)(int64_t token, const char *line);

/// Starts the interpreter once. `home` is the bundled `python` folder,
/// `packages` the folders to add with site.addsitedir (separated by ':'),
/// and `app` the folder holding vl_engine.py.
/// Returns NULL on success, or an error message the caller must free().
char *vl_python_start(const char *home, const char *packages, const char *app,
                      vl_event_callback callback);

/// Calls `module.function(token, argument)`; the function must return a str.
/// On success returns the result and sets *failed to 0. On a Python exception
/// returns the formatted traceback and sets *failed to 1. The caller must
/// free() the returned string.
char *vl_python_call(const char *module, const char *function, int64_t token,
                     const char *argument, int *failed);

#endif
