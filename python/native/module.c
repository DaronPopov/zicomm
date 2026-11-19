#include <Python.h>
#include <zicomm/zicomm.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#if !defined(Py_TARGET_ABI3T) || Py_TARGET_ABI3T != 0x030f0000
#error "Build against the CPython 3.15 abi3t API"
#endif

enum { max_streams = 65536 };

typedef struct {
    PyObject *session_type, *stream_type;
    PyObject *error, *invalid_state, *capacity, *sequence;
} Module;

typedef struct {
    uint32_t id;
    zicomm_stream key;
} Record;

typedef struct {
    void *in_storage, *out_storage;
    zicomm_ingress *in;
    zicomm_egress *out;
    int committed;
    uint8_t receive[ZICOMM_MAX_PAYLOAD], send[ZICOMM_MAX_FRAME];
} Network;

typedef struct {
    pthread_mutex_t lock;
    int lock_ready;
    void *storage;
    zicomm_session *native;
    Record *records;
    uint32_t capacity;
    uint64_t next_id;
    Network *network;
} Session;

typedef struct {
    PyObject *parent;
    uint32_t index, id;
    zicomm_stream key;
} Stream;

static PyObject *native_error(Module *module, zicomm_status status, const char *operation) {
    PyObject *type = module->error;
    const char *reason;
    switch (status) {
    case ZICOMM_INVALID_ARGUMENT:
        type = PyExc_ValueError; reason = "invalid argument"; break;
    case ZICOMM_FRAME:
        type = PyExc_ValueError; reason = "invalid frame"; break;
    case ZICOMM_CAPACITY:
        type = module->capacity; reason = "insufficient capacity"; break;
    case ZICOMM_SEQUENCE:
        type = module->sequence; reason = "unexpected stream sequence"; break;
    case ZICOMM_EXHAUSTED:
        type = module->sequence; reason = "sequence or handle space exhausted"; break;
    case ZICOMM_INVALID_STATE:
    case ZICOMM_STALE_HANDLE:
    case ZICOMM_FOREIGN_HANDLE:
    case ZICOMM_NOT_FOUND:
    case ZICOMM_CONFLICT:
        type = module->invalid_state; reason = "closed or invalid stream or session"; break;
    case ZICOMM_WOULD_BLOCK: reason = "operation would block"; break;
    case ZICOMM_EOF: reason = "end of input"; break;
    case ZICOMM_UNSUPPORTED: reason = "unsupported operation"; break;
    case ZICOMM_TRANSPORT: reason = "transport failed"; break;
    case ZICOMM_AUTHENTICATION: reason = "authentication failed"; break;
    default: reason = "native operation failed"; break;
    }
    PyErr_Format(type, "%s: %s", operation, reason);
    return NULL;
}

static void *aligned_storage(zicomm_requirements request) {
    void *storage = NULL;
    size_t alignment = request.alignment < sizeof(void *) ? sizeof(void *) : request.alignment;
    if (posix_memalign(&storage, alignment, request.size) != 0)
        return NULL;
    return storage;
}

static zicomm_status retire(zicomm_session *session, const zicomm_stream *key) {
    zicomm_stream_info info;
    zicomm_status status = zicomm_stream_lookup(session, key, &info);
    if (status != ZICOMM_OK) return status;
    if (info.state == ZICOMM_OPEN) {
        status = zicomm_stream_begin_close(session, key);
        if (status != ZICOMM_OK) return status;
        info.state = ZICOMM_CLOSING;
    }
    if (info.state == ZICOMM_CLOSING) {
        status = zicomm_stream_finish_close(session, key);
        if (status != ZICOMM_OK) return status;
    }
    return zicomm_stream_retire(session, key);
}

static void free_network(Network *io) {
    if (!io) return;
    free(io->in_storage);
    free(io->out_storage);
    free(io);
}

/* Caller owns the Session mutex or holds its final strong reference. */
static zicomm_status close_network(Session *self) {
    Network *io = self->network;
    if (!io) return ZICOMM_OK;
    zicomm_status status;
    if (io->committed) {
        status = zicomm_egress_fail(io->out);
        if (status != ZICOMM_OK) return status;
        io->committed = 0;
    }
    if (io->out) {
        status = zicomm_egress_release(io->out);
        if (status != ZICOMM_OK) return status;
        io->out = NULL;
    }
    if (io->in) {
        status = zicomm_ingress_release(io->in);
        if (status != ZICOMM_OK) return status;
        io->in = NULL;
    }
    free_network(io);
    self->network = NULL;
    return ZICOMM_OK;
}

static zicomm_status close_native(Session *self) {
    if (!self->native) return ZICOMM_OK;
    zicomm_status status = close_network(self);
    if (status != ZICOMM_OK) return status;
    for (uint32_t i = 0; i < self->capacity; ++i) {
        Record *record = &self->records[i];
        if (record->id) {
            status = retire(self->native, &record->key);
            if (status != ZICOMM_OK) return status;
            record->id = 0;
        }
    }
    uint32_t state;
    status = zicomm_session_state(self->native, &state);
    if (status != ZICOMM_OK) return status;
    if (state == ZICOMM_OPEN) {
        status = zicomm_session_begin_close(self->native);
        if (status != ZICOMM_OK) return status;
        state = ZICOMM_CLOSING;
    }
    if (state == ZICOMM_CLOSING) {
        status = zicomm_session_finish_close(self->native);
        if (status != ZICOMM_OK) return status;
    }
    status = zicomm_session_release(self->native);
    if (status != ZICOMM_OK) return status;
    self->native = NULL;
    free(self->storage);
    self->storage = NULL;
    free(self->records);
    self->records = NULL;
    return ZICOMM_OK;
}

static void free_instance(PyObject *object, PyTypeObject *type) {
    freefunc dispose = (freefunc)PyType_GetSlot(type, Py_tp_free);
    dispose(object);
    Py_DECREF((PyObject *)type);
}

static void session_dealloc(PyObject *object) {
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    PyObject_GC_UnTrack(object);
    /* The last strong reference excludes both calls and surviving streams. */
    zicomm_status status = close_native(self);
    free_network(self->network);
    free(self->storage);
    free(self->records);
    if (self->lock_ready) pthread_mutex_destroy(&self->lock);
    if (status != ZICOMM_OK) {
        PyObject *saved = PyErr_GetRaisedException();
        PyErr_SetString(PyExc_RuntimeError, "unexpected native Session cleanup failure");
        PyErr_WriteUnraisable(NULL);
        PyErr_SetRaisedException(saved);
    }
    free_instance(object, type);
}

static int session_traverse(PyObject *object, visitproc visit, void *arg) {
    Py_VISIT((PyObject *)Py_TYPE(object));
    return 0;
}

static int uint_arg(PyObject *value, uint64_t *out) {
    unsigned long long n = PyLong_AsUnsignedLongLong(value);
    if (n == (unsigned long long)-1 && PyErr_Occurred()) return 0;
    *out = (uint64_t)n;
    return 1;
}

static PyObject *session_new(PyTypeObject *type, PyObject *args, PyObject *kwargs) {
    static char *const names[] = {"capacity", NULL};
    PyObject *arg = NULL;
    if (!PyArg_ParseTupleAndKeywords(args, kwargs, "|O:Session", names, &arg)) return NULL;
    uint64_t capacity = 8;
    if (arg && !uint_arg(arg, &capacity)) return NULL;
    if (capacity == 0 || capacity > max_streams) {
        PyErr_SetString(PyExc_ValueError, "capacity must be in 1..65536");
        return NULL;
    }

    Module *module = PyType_GetModuleState(type);
    zicomm_requirements req;
    zicomm_status status = zicomm_session_requirements((uint32_t)capacity, &req);
    if (status != ZICOMM_OK) return native_error(module, status, "Session");
    PyObject *object = PyType_GenericAlloc(type, 0);
    if (!object) return NULL;
    Session *self = PyObject_GetTypeData(object, type);
    if (pthread_mutex_init(&self->lock, NULL) != 0) {
        Py_DECREF(object);
        PyErr_SetString(PyExc_RuntimeError, "could not initialize the session mutex");
        return NULL;
    }
    self->lock_ready = 1;
    self->capacity = (uint32_t)capacity;
    self->next_id = 1;
    self->storage = aligned_storage(req);
    self->records = calloc(self->capacity, sizeof *self->records);
    if (!self->storage || !self->records) {
        Py_DECREF(object);
        return PyErr_NoMemory();
    }
    /* A live token keeps this object (and its lifetime identity) alive. */
    uint64_t lifetime = (uint64_t)(uintptr_t)object;
    status = zicomm_session_init(self->storage, req.size, self->capacity, lifetime, &self->native);
    if (status != ZICOMM_OK) {
        Py_DECREF(object);
        return native_error(module, status, "Session");
    }
    return object;
}

static PyObject *session_close(PyObject *object, PyObject *ignored) {
    (void)ignored;
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    pthread_mutex_lock(&self->lock);
    zicomm_status status = close_native(self);
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "Session.close");
    Py_RETURN_NONE;
}

static PyObject *session_open_stream(PyObject *object, PyObject *ignored) {
    (void)ignored;
    PyTypeObject *type = Py_TYPE(object);
    Module *module = PyType_GetModuleState(type);
    Session *self = PyObject_GetTypeData(object, type);
    PyTypeObject *stream_type = (PyTypeObject *)module->stream_type;
    PyObject *result = PyType_GenericAlloc(stream_type, 0);
    if (!result) return NULL;
    Stream *stream = PyObject_GetTypeData(result, stream_type);
    stream->parent = Py_NewRef(object);

    pthread_mutex_lock(&self->lock);
    zicomm_status status = ZICOMM_INVALID_STATE;
    if (self->native) {
        uint32_t i = 0;
        while (i < self->capacity && self->records[i].id) ++i;
        if (i == self->capacity) {
            status = ZICOMM_CAPACITY;
        } else if (self->next_id > UINT32_MAX) {
            status = ZICOMM_EXHAUSTED;
        } else {
            uint32_t id = (uint32_t)self->next_id;
            status = zicomm_stream_open(self->native, id, &stream->key);
            if (status == ZICOMM_OK) {
                stream->id = id;
                stream->index = i;
                self->records[i] = (Record){id, stream->key};
                ++self->next_id;
            }
        }
    }
    pthread_mutex_unlock(&self->lock);

    if (status != ZICOMM_OK) {
        Py_DECREF(result);
        return native_error(module, status, "Session.open_stream");
    }
    return result;
}

static void stream_dealloc(PyObject *object) {
    PyTypeObject *type = Py_TYPE(object);
    Stream *stream = PyObject_GetTypeData(object, type);
    PyObject_GC_UnTrack(object);
    Py_XDECREF(stream->parent);
    free_instance(object, type);
}

static int stream_traverse(PyObject *object, visitproc visit, void *arg) {
    PyTypeObject *type = Py_TYPE(object);
    Stream *stream = PyObject_GetTypeData_DuringGC(object, type);
    Py_VISIT((PyObject *)type);
    Py_VISIT(stream->parent);
    return 0;
}

static PyObject *stream_id(PyObject *object, void *ignored) {
    (void)ignored;
    PyTypeObject *type = Py_TYPE(object);
    Stream *stream = PyObject_GetTypeData(object, type);
    Session *self = PyObject_GetTypeData(stream->parent, Py_TYPE(stream->parent));
    zicomm_stream_info info;
    pthread_mutex_lock(&self->lock);
    zicomm_status status = self->native ?
        zicomm_stream_lookup(self->native, &stream->key, &info) : ZICOMM_INVALID_STATE;
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "Stream.id");
    return PyLong_FromUnsignedLong(info.id);
}

static PyObject *stream_close(PyObject *object, PyObject *ignored) {
    (void)ignored;
    PyTypeObject *type = Py_TYPE(object);
    Stream *stream = PyObject_GetTypeData(object, type);
    Session *self = PyObject_GetTypeData(stream->parent, Py_TYPE(stream->parent));
    zicomm_status status = ZICOMM_OK;
    pthread_mutex_lock(&self->lock);
    if (self->native && self->records[stream->index].id == stream->id) {
        status = retire(self->native, &stream->key);
        if (status == ZICOMM_OK) self->records[stream->index].id = 0;
    }
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "Stream.close");
    Py_RETURN_NONE;
}

static PyObject *frame_value(const zicomm_frame *frame) {
    PyObject *payload = PyBytes_FromStringAndSize((const char *)frame->payload.data,
                                                (Py_ssize_t)frame->payload.len);
    if (!payload) return NULL;
    PyObject *result = Py_BuildValue("{s:I,s:K,s:i,s:i,s:O}", "stream_id", frame->header.stream_id,
                                     "sequence", (unsigned long long)frame->header.sequence,
                                     "kind", (int)frame->header.kind, "flags", (int)frame->header.flags,
                                     "payload", payload);
    Py_DECREF(payload);
    return result;
}

static PyObject *encode(PyObject *module, PyObject *args, PyObject *kwargs) {
    static char *const names[] = {"stream_id", "sequence", "payload", NULL};
    PyObject *id_obj, *seq_obj, *bytes;
    if (!PyArg_ParseTupleAndKeywords(args, kwargs, "OOO:encode", names, &id_obj, &seq_obj, &bytes))
        return NULL;
    uint64_t id, seq;
    if (!uint_arg(id_obj, &id) || !uint_arg(seq_obj, &seq)) return NULL;
    if (id == 0 || id > UINT32_MAX) {
        PyErr_SetString(PyExc_ValueError, "stream_id must be in 1..4294967295");
        return NULL;
    }
    char *payload;
    Py_ssize_t length;
    if (PyBytes_AsStringAndSize(bytes, &payload, &length) < 0) return NULL;
    if (length > ZICOMM_MAX_PAYLOAD)
        return native_error(PyModule_GetState(module), ZICOMM_CAPACITY, "encode");
    size_t size;
    zicomm_status status = zicomm_frame_size((uint32_t)length, &size);
    if (status != ZICOMM_OK) return native_error(PyModule_GetState(module), status, "encode");
    PyObject *result = PyBytes_FromStringAndSize(NULL, (Py_ssize_t)size);
    if (!result) return NULL;
    char *dest = PyBytes_AsString(result);
    if (!dest) {
        Py_DECREF(result);
        return NULL;
    }
    const zicomm_header header = {
        .sequence = seq, .stream_id = (uint32_t)id, .payload_len = (uint32_t)length,
        .version = ZICOMM_WIRE_VERSION, .kind = ZICOMM_KIND_DATA
    };
    size_t written;
    status = zicomm_frame_encode(&header, (const uint8_t *)payload, (size_t)length,
                                 (uint8_t *)dest, size, &written);
    if (status != ZICOMM_OK || written != size) {
        Py_DECREF(result);
        return native_error(PyModule_GetState(module), status == ZICOMM_OK ? ZICOMM_INTERNAL : status, "encode");
    }
    return result;
}

static PyObject *decode(PyObject *module, PyObject *bytes) {
    char *data;
    Py_ssize_t len;
    if (PyBytes_AsStringAndSize(bytes, &data, &len) < 0) return NULL;
    zicomm_frame frame;
    zicomm_status status = zicomm_frame_decode((const uint8_t *)data, (size_t)len, &frame);
    if (status != ZICOMM_OK) return native_error(PyModule_GetState(module), status, "decode");
    return frame_value(&frame);
}

static PyObject *network_start(PyObject *object, PyObject *ignored) {
    (void)ignored;
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    Module *module = PyType_GetModuleState(type);
    zicomm_requirements in, out;
    zicomm_status status = zicomm_ingress_requirements(&in);
    if (status == ZICOMM_OK) status = zicomm_egress_requirements(&out);
    if (status != ZICOMM_OK) return native_error(module, status, "initialize network storage");
    Network *io = calloc(1, sizeof *io);
    if (!io) return PyErr_NoMemory();
    io->in_storage = aligned_storage(in);
    io->out_storage = aligned_storage(out);
    if (!io->in_storage || !io->out_storage) {
        free_network(io);
        return PyErr_NoMemory();
    }
    pthread_mutex_lock(&self->lock);
    status = ZICOMM_INVALID_STATE;
    if (self->native && !self->network) {
        status = zicomm_ingress_init(self->native, io->in_storage, in.size,
                                     io->receive, sizeof io->receive, &io->in);
        if (status == ZICOMM_OK) {
            status = zicomm_egress_init(self->native, io->out_storage, out.size,
                                        io->send, sizeof io->send, &io->out);
            if (status != ZICOMM_OK) (void)zicomm_ingress_release(io->in);
        }
        if (status == ZICOMM_OK) self->network = io;
    }
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) {
        free_network(io);
        return native_error(module, status, "initialize network storage");
    }
    zicomm_requirements session;
    status = zicomm_session_requirements(self->capacity, &session);
    if (status != ZICOMM_OK) return native_error(module, status, "measure network storage");
    return PyLong_FromSize_t(sizeof *io + in.size + out.size + session.size +
                            self->capacity * sizeof(Record) + sizeof(Session));
}

static PyObject *network_send(PyObject *object, PyObject *payload) {
    PyTypeObject *type = Py_TYPE(object);
    Stream *stream = PyObject_GetTypeData(object, type);
    Module *module = PyType_GetModuleState(type);
    Session *self = PyObject_GetTypeData(stream->parent, Py_TYPE(stream->parent));
    char *data;
    Py_ssize_t len;
    if (PyBytes_AsStringAndSize(payload, &data, &len) < 0) return NULL;
    if (len > ZICOMM_MAX_PAYLOAD) return native_error(module, ZICOMM_CAPACITY, "send");
    size_t size;
    zicomm_status status = zicomm_frame_size((uint32_t)len, &size);
    if (status != ZICOMM_OK) return native_error(module, status, "send");
    /* Reserve Python storage before the stream sequence can advance. */
    PyObject *wire = PyBytes_FromStringAndSize(NULL, (Py_ssize_t)size);
    if (!wire) return NULL;
    char *dest = PyBytes_AsString(wire);
    if (!dest) {
        Py_DECREF(wire);
        return NULL;
    }

    pthread_mutex_lock(&self->lock);
    Network *io = self->network;
    status = ZICOMM_INVALID_STATE;
    if (io && !io->committed) {
        status = zicomm_egress_prepare(io->out, &stream->key, ZICOMM_KIND_DATA, 0,
                                       (const uint8_t *)data, (size_t)len);
        if (status == ZICOMM_OK) {
            zicomm_commit committed;
            status = zicomm_egress_commit(io->out, &committed);
            if (status == ZICOMM_OK) {
                io->committed = 1;
                memcpy(dest, committed.bytes.data, committed.bytes.len);
            } else {
                (void)zicomm_egress_cancel(io->out);
            }
        }
    }
    pthread_mutex_unlock(&self->lock);
    if (status == ZICOMM_OK) return wire;
    Py_DECREF(wire);
    return native_error(module, status, "send");
}

static PyObject *network_finish_send(PyObject *object, PyObject *success) {
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    int delivered = PyObject_IsTrue(success);
    if (delivered < 0) return NULL;
    pthread_mutex_lock(&self->lock);
    Network *io = self->network;
    zicomm_status status = ZICOMM_INVALID_STATE;
    if (io && io->committed) {
        status = delivered ? zicomm_egress_settle(io->out) : zicomm_egress_fail(io->out);
        if (status == ZICOMM_OK) io->committed = 0;
    }
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "settle send");
    Py_RETURN_NONE;
}

static PyObject *network_feed(PyObject *object, PyObject *args) {
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    PyObject *payload;
    Py_ssize_t offset, len;
    char *data;
    if (!PyArg_ParseTuple(args, "On:_feed", &payload, &offset)) return NULL;
    if (PyBytes_AsStringAndSize(payload, &data, &len) < 0) return NULL;
    if (offset < 0 || offset > len) {
        PyErr_SetString(PyExc_ValueError, "invalid receive offset");
        return NULL;
    }
    pthread_mutex_lock(&self->lock);
    zicomm_status status = ZICOMM_INVALID_STATE;
    zicomm_header header;
    size_t used = 0;
    uint32_t event = 0;
    if (self->network) {
        status = zicomm_ingress_feed(self->network->in, (const uint8_t *)data + offset,
                                      (size_t)(len - offset), &used, &event);
        if (status == ZICOMM_OK && event == ZICOMM_PENDING)
            status = zicomm_ingress_inspect(self->network->in, &header);
    }
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "receive");
    return Py_BuildValue("(nII)", (Py_ssize_t)used,
                         event == ZICOMM_PENDING ? header.stream_id : 0u,
                         event == ZICOMM_PENDING ? header.payload_len : 0u);
}

static PyObject *network_take(PyObject *object, PyObject *args) {
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    Py_ssize_t len;
    if (!PyArg_ParseTuple(args, "n:_take", &len)) return NULL;
    if (len < 0 || len > ZICOMM_MAX_PAYLOAD) {
        PyErr_SetString(PyExc_ValueError, "invalid pending payload size");
        return NULL;
    }
    PyObject *result = PyBytes_FromStringAndSize(NULL, len);
    if (!result) return NULL;
    char *dest = PyBytes_AsString(result);
    if (!dest) {
        Py_DECREF(result);
        return NULL;
    }
    pthread_mutex_lock(&self->lock);
    zicomm_status status = ZICOMM_INVALID_STATE;
    if (self->network) {
        zicomm_ingress *in = self->network->in;
        zicomm_header header;
        status = zicomm_ingress_inspect(in, &header);
        if (status == ZICOMM_OK && header.payload_len != (size_t)len) status = ZICOMM_INVALID_ARGUMENT;
        if (status == ZICOMM_OK) {
            zicomm_frame frame;
            status = zicomm_ingress_accept(in, &frame);
            if (status == ZICOMM_OK) {
                if (len) memcpy(dest, frame.payload.data, (size_t)len);
                status = zicomm_ingress_settle(in);
            }
        }
    }
    pthread_mutex_unlock(&self->lock);
    if (status == ZICOMM_OK) return result;
    Py_DECREF(result);
    return native_error(PyType_GetModuleState(type), status, "accept frame");
}

static PyObject *network_eof(PyObject *object, PyObject *ignored) {
    (void)ignored;
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    pthread_mutex_lock(&self->lock);
    zicomm_status status = self->network ?
        zicomm_ingress_finish(self->network->in) : ZICOMM_INVALID_STATE;
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "finish receive");
    Py_RETURN_NONE;
}

static PyMethodDef session_methods[] = {
    {"_network_start", network_start, METH_NOARGS, NULL},
    {"_finish_send", network_finish_send, METH_O, NULL},
    {"_feed", network_feed, METH_VARARGS, NULL},
    {"_take", network_take, METH_VARARGS, NULL},
    {"_eof", network_eof, METH_NOARGS, NULL},
    {"open_stream", session_open_stream, METH_NOARGS, "Open the next logical stream."},
    {"close", session_close, METH_NOARGS, "Close all streams and release this session."},
    {NULL}
};
static PyMethodDef stream_methods[] = {
    {"_commit", network_send, METH_O, NULL},
    {"close", stream_close, METH_NOARGS, "Retire this logical stream."},
    {NULL}
};
static PyGetSetDef stream_fields[] = {{"id", stream_id, NULL, "Live wire stream ID.", NULL}, {NULL}};
static PyType_Slot session_slots[] = {
    {Py_tp_new, session_new},
    {Py_tp_dealloc, session_dealloc},
    {Py_tp_traverse, session_traverse},
    {Py_tp_methods, session_methods},
    {0}
};
static PyType_Slot stream_slots[] = {
    {Py_tp_dealloc, stream_dealloc},
    {Py_tp_traverse, stream_traverse},
    {Py_tp_methods, stream_methods},
    {Py_tp_getset, stream_fields},
    {0}
};
static PyType_Spec session_spec = {
    "zicomm.Session", -(int)sizeof(Session), 0,
    Py_TPFLAGS_DEFAULT | Py_TPFLAGS_HAVE_GC | Py_TPFLAGS_IMMUTABLETYPE, session_slots
};
static PyType_Spec stream_spec = {
    "zicomm.Stream", -(int)sizeof(Stream), 0,
    Py_TPFLAGS_DEFAULT | Py_TPFLAGS_HAVE_GC | Py_TPFLAGS_IMMUTABLETYPE | Py_TPFLAGS_DISALLOW_INSTANTIATION,
    stream_slots
};

static int add_exception(PyObject *module, PyObject **slot, const char *name, PyObject *base) {
    *slot = PyErr_NewException(name, base, NULL);
    return *slot ? PyModule_AddObjectRef(module, strrchr(name, '.') + 1, *slot) : -1;
}

static int module_exec(PyObject *module) {
    if (zicomm_abi_version() != ZICOMM_ABI_VERSION) {
        PyErr_SetString(PyExc_ImportError, "Zicomm ABI 1.0.0 is required");
        return -1;
    }
    Module *state = PyModule_GetState(module);
    if (add_exception(module, &state->error, "zicomm.ZicommError", NULL) < 0 ||
        add_exception(module, &state->invalid_state, "zicomm.InvalidStateError", state->error) < 0 ||
        add_exception(module, &state->capacity, "zicomm.CapacityError", state->error) < 0 ||
        add_exception(module, &state->sequence, "zicomm.SequenceError", state->error) < 0) return -1;
    state->session_type = PyType_FromModuleAndSpec(module, &session_spec, NULL);
    if (!state->session_type) return -1;
    state->stream_type = PyType_FromModuleAndSpec(module, &stream_spec, NULL);
    if (!state->stream_type) return -1;
    if (PyModule_AddObjectRef(module, "Session", state->session_type) < 0) return -1;
    return PyModule_AddObjectRef(module, "Stream", state->stream_type);
}

static int module_traverse(PyObject *module, visitproc visit, void *arg) {
    Module *state = PyModule_GetState_DuringGC(module);
    Py_VISIT(state->session_type);
    Py_VISIT(state->stream_type);
    Py_VISIT(state->error);
    Py_VISIT(state->invalid_state);
    Py_VISIT(state->capacity);
    Py_VISIT(state->sequence);
    return 0;
}

static int module_clear(PyObject *module) {
    Module *state = PyModule_GetState(module);
    Py_CLEAR(state->session_type);
    Py_CLEAR(state->stream_type);
    Py_CLEAR(state->error);
    Py_CLEAR(state->invalid_state);
    Py_CLEAR(state->capacity);
    Py_CLEAR(state->sequence);
    return 0;
}

#define KEYWORDS(method) (PyCFunction)(void (*)(void))(method)

#ifdef ZICOMM_TEST_HOOKS
PyObject *zicomm_lifecycle_probe(PyObject *, PyObject *);
#endif

static PyMethodDef methods[] = {
#ifdef ZICOMM_TEST_HOOKS
    {"_lifecycle_probe", zicomm_lifecycle_probe, METH_VARARGS, NULL},
#endif
    {"encode", KEYWORDS(encode), METH_VARARGS | METH_KEYWORDS, "Encode a DATA frame."},
    {"decode", decode, METH_O, "Decode one frame into Python-owned values."},
    {NULL}
};
PyABIInfo_VAR(abi);
static PySlot slots[] = {
    PySlot_DATA(Py_mod_abi, &abi),
    PySlot_DATA(Py_mod_gil, Py_MOD_GIL_NOT_USED),
    PySlot_DATA(Py_mod_multiple_interpreters, Py_MOD_MULTIPLE_INTERPRETERS_NOT_SUPPORTED),
    PySlot_SIZE(Py_mod_state_size, sizeof(Module)),
    PySlot_FUNC(Py_mod_exec, module_exec),
    PySlot_FUNC(Py_mod_state_traverse, module_traverse),
    PySlot_FUNC(Py_mod_state_clear, module_clear),
    PySlot_STATIC_DATA(Py_mod_methods, methods),
    PySlot_END
};

PyMODEXPORT_FUNC PyModExport__native(void) {
    return slots;
}
