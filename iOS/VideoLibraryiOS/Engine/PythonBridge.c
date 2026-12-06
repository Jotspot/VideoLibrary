#include "PythonBridge.h"

#include <Python/Python.h>
#include <stdlib.h>
#include <string.h>

static vl_event_callback vl_callback = NULL;
static int vl_started = 0;

// MARK: - _vlhost module (Python → Swift events)

static PyObject *vlhost_emit(PyObject *self, PyObject *args) {
    long long token;
    const char *line;
    if (!PyArg_ParseTuple(args, "Ls", &token, &line)) {
        return NULL;
    }
    int cancel = 0;
    if (vl_callback != NULL) {
        // Copy the line so the GIL can be released while Swift handles it.
        char *copy = strdup(line);
        Py_BEGIN_ALLOW_THREADS
        cancel = vl_callback((int64_t)token, copy);
        Py_END_ALLOW_THREADS
        free(copy);
    }
    return PyBool_FromLong(cancel);
}

static PyMethodDef vlhost_methods[] = {
    {"emit", vlhost_emit, METH_VARARGS,
     "emit(token, line) -> bool: send a line to the app; True means cancel."},
    {NULL, NULL, 0, NULL}
};

static struct PyModuleDef vlhost_module = {
    PyModuleDef_HEAD_INIT, "_vlhost", NULL, -1, vlhost_methods
};

static PyObject *vlhost_init(void) {
    return PyModule_Create(&vlhost_module);
}

// MARK: - Helpers

static char *vl_strdup_status(const char *prefix, PyStatus status) {
    const char *message = status.err_msg ? status.err_msg : "unknown error";
    size_t length = strlen(prefix) + strlen(message) + 3;
    char *result = malloc(length);
    snprintf(result, length, "%s: %s", prefix, message);
    return result;
}

/// Formats the current Python exception (with traceback) and clears it.
static char *vl_format_exception(void) {
    PyObject *exception = PyErr_GetRaisedException();
    if (exception == NULL) {
        return strdup("Unknown Python error");
    }
    char *result = NULL;
    PyObject *traceback_module = PyImport_ImportModule("traceback");
    if (traceback_module != NULL) {
        PyObject *lines = PyObject_CallMethod(traceback_module, "format_exception", "O", exception);
        if (lines != NULL) {
            PyObject *empty = PyUnicode_FromString("");
            PyObject *joined = PyUnicode_Join(empty, lines);
            if (joined != NULL) {
                const char *utf8 = PyUnicode_AsUTF8(joined);
                if (utf8 != NULL) result = strdup(utf8);
                Py_DECREF(joined);
            }
            Py_XDECREF(empty);
            Py_DECREF(lines);
        }
        Py_DECREF(traceback_module);
    }
    if (result == NULL) {
        PyObject *text = PyObject_Str(exception);
        const char *utf8 = text ? PyUnicode_AsUTF8(text) : NULL;
        result = strdup(utf8 ? utf8 : "Unprintable Python error");
        Py_XDECREF(text);
    }
    PyErr_Clear();
    Py_DECREF(exception);
    return result;
}

// MARK: - Public API

char *vl_python_start(const char *home, const char *packages, const char *app,
                      vl_event_callback callback) {
    if (vl_started) return NULL;
    vl_callback = callback;

    if (PyImport_AppendInittab("_vlhost", vlhost_init) == -1) {
        return strdup("Could not register the _vlhost module");
    }

    PyPreConfig preconfig;
    PyPreConfig_InitIsolatedConfig(&preconfig);
    preconfig.utf8_mode = 1;
    PyStatus status = Py_PreInitialize(&preconfig);
    if (PyStatus_Exception(status)) return vl_strdup_status("Pre-initialize", status);

    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.use_system_logger = 1;   // print() goes to the unified log
    config.buffered_stdio = 0;
    config.write_bytecode = 0;      // the app bundle is read-only and signed
    config.install_signal_handlers = 0;

    status = PyConfig_SetBytesString(&config, &config.home, home);
    if (PyStatus_Exception(status)) { PyConfig_Clear(&config); return vl_strdup_status("Set home", status); }
    status = PyConfig_Read(&config);
    if (PyStatus_Exception(status)) { PyConfig_Clear(&config); return vl_strdup_status("Read config", status); }
    status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) return vl_strdup_status("Initialize", status);

    // site.addsitedir for each package folder (runs .pth files, too), then the app folder first.
    char *error = NULL;
    PyObject *site = PyImport_ImportModule("site");
    if (site == NULL) { error = vl_format_exception(); goto done; }
    char *list = strdup(packages);
    for (char *saveptr = NULL, *path = strtok_r(list, ":", &saveptr); path != NULL;
         path = strtok_r(NULL, ":", &saveptr)) {
        PyObject *result = PyObject_CallMethod(site, "addsitedir", "s", path);
        if (result == NULL) { error = vl_format_exception(); break; }
        Py_DECREF(result);
    }
    free(list);
    Py_DECREF(site);
    if (error != NULL) goto done;

    PyObject *sys_path = PySys_GetObject("path");   // borrowed
    PyObject *app_path = PyUnicode_FromString(app);
    if (sys_path == NULL || app_path == NULL || PyList_Insert(sys_path, 0, app_path) != 0) {
        error = vl_format_exception();
    }
    Py_XDECREF(app_path);

done:
    // Release the GIL; every call takes it again with PyGILState_Ensure.
    PyEval_SaveThread();
    if (error == NULL) vl_started = 1;
    return error;
}

char *vl_python_call(const char *module_name, const char *function, int64_t token,
                     const char *argument, int *failed) {
    *failed = 1;
    if (!vl_started) return strdup("Python is not running");

    PyGILState_STATE gil = PyGILState_Ensure();
    char *output = NULL;

    PyObject *module = PyImport_ImportModule(module_name);
    if (module == NULL) { output = vl_format_exception(); goto done; }
    PyObject *result = PyObject_CallMethod(module, function, "Ls", (long long)token, argument);
    Py_DECREF(module);
    if (result == NULL) { output = vl_format_exception(); goto done; }

    const char *utf8 = PyUnicode_Check(result) ? PyUnicode_AsUTF8(result) : NULL;
    if (utf8 != NULL) {
        output = strdup(utf8);
        *failed = 0;
    } else {
        PyErr_Clear();
        output = strdup("Python function did not return a str");
    }
    Py_DECREF(result);

done:
    PyGILState_Release(gil);
    return output;
}
