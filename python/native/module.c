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
    PyObject *error, *invalid_state, *capacity, *sequence, *authorization;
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
    size_t staged_size;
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
    case ZICOMM_MISSING_POLICY: reason = "missing_policy"; break;
    case ZICOMM_TRANSPORT_NOT_AUTHENTICATED: reason = "transport_not_authenticated"; break;
    case ZICOMM_IDENTITY_UNAVAILABLE: reason = "identity_unavailable"; break;
    case ZICOMM_IDENTITY_INVALID: reason = "identity_invalid"; break;
    case ZICOMM_NO_MATCHING_RULE: reason = "no_matching_rule"; break;
    case ZICOMM_EXPLICIT_DENY: reason = "explicit_deny"; break;
    default: reason = "native operation failed"; break;
    }
    if (status >= ZICOMM_MISSING_POLICY && status <= ZICOMM_EXPLICIT_DENY) {
        PyObject *exception = PyObject_CallFunction(module->authorization, "s", reason);
        if (exception) {
            PyObject *code = PyLong_FromLong(status);
            if (code && PyObject_SetAttrString(exception, "status", code) == 0)
                PyErr_SetObject(module->authorization, exception);
            Py_XDECREF(code);
            Py_DECREF(exception);
        }
        return NULL;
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
        if (io->staged_size) {
            status = zicomm_egress_cancel(io->out);
            if (status != ZICOMM_OK) return status;
            io->staged_size = 0;
        }
        status = zicomm_egress_release(io->out);
        if (status != ZICOMM_OK) return status;
        io->out = NULL;
    }
    if (io->in) {
        uint32_t state;
        zicomm_status failure;
        status = zicomm_ingress_state(io->in, &state, &failure);
        if (status != ZICOMM_OK) return status;
        /* Python receives only copies, so close can release the native view. */
        if (state == ZICOMM_ACCEPTED) status = zicomm_ingress_settle(io->in);
        if (state == ZICOMM_PENDING) status = zicomm_ingress_abandon(io->in);
        if (status != ZICOMM_OK) return status;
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

static const char *policy_capsule = "zicomm.Policy";

static void free_policy(PyObject *capsule) {
    free(PyCapsule_GetContext(capsule));
}

static int unsigned32(PyObject *value, uint32_t *out) {
    uint64_t n;
    if (!uint_arg(value, &n)) return 0;
    if (n > UINT32_MAX) {
        PyErr_SetString(PyExc_OverflowError, "expected a uint32 value");
        return 0;
    }
    *out = (uint32_t)n;
    return 1;
}

/* Only immutable tuples/bytes are accepted. Their owning call arguments stay
 * alive through the synchronous native operation, including mutex waits. */
static int read_context(PyObject *arg, zicomm_security_context *context) {
    if (!PyTuple_Check(arg) || PyTuple_Size(arg) != 3) {
        PyErr_SetString(PyExc_TypeError, "expected an evidence snapshot");
        return 0;
    }
    PyObject *state = PyTuple_GetItem(arg, 0);
    PyObject *dns = PyTuple_GetItem(arg, 1);
    PyObject *policy = PyTuple_GetItem(arg, 2);
    *context = (zicomm_security_context){0};
    if (!unsigned32(state, &context->evidence.state)) return 0;
    if (dns != Py_None) {
        char *data;
        Py_ssize_t len;
        if (PyBytes_AsStringAndSize(dns, &data, &len) < 0) return 0;
        context->evidence.kind = ZICOMM_TLS_VERIFIED_DNS;
        context->evidence.dns = (zicomm_bytes){(const uint8_t *)data, (size_t)len};
    }
    if (policy != Py_None) {
        context->policy = PyCapsule_GetPointer(policy, policy_capsule);
        if (!context->policy) return 0;
    }
    return 1;
}

static PyObject *transport_capabilities(PyObject *module, PyObject *arg) {
    uint32_t kind, flags;
    if (!unsigned32(arg, &kind)) return NULL;
    zicomm_status status = zicomm_transport_capabilities(kind, &flags);
    if (status != ZICOMM_OK) return native_error(PyModule_GetState(module), status, "transport capabilities");
    return PyLong_FromUnsignedLong(flags);
}

static PyObject *policy_new(PyObject *module, PyObject *args) {
    PyObject *revision_arg, *rows;
    uint64_t revision;
    if (!PyArg_ParseTuple(args, "OO:_policy", &revision_arg, &rows) ||
        !uint_arg(revision_arg, &revision)) return NULL;
    Py_ssize_t count = PyTuple_Size(rows);
    if (count < 0) return NULL;
    if (count > ZICOMM_MAX_POLICY_RULES)
        return native_error(PyModule_GetState(module), ZICOMM_CAPACITY, "policy");
    zicomm_rule rules[ZICOMM_MAX_POLICY_RULES];
    for (Py_ssize_t i = 0; i < count; ++i) {
        PyObject *dns, *op, *effect;
        char *data;
        Py_ssize_t len;
        if (!PyArg_ParseTuple(PyTuple_GetItem(rows, i), "OOO", &dns, &op, &effect) ||
            PyBytes_AsStringAndSize(dns, &data, &len) < 0 ||
            !unsigned32(op, &rules[i].operation) || !unsigned32(effect, &rules[i].effect))
            return NULL;
        rules[i].dns = (zicomm_bytes){(const uint8_t *)data, (size_t)len};
    }
    zicomm_requirements req;
    zicomm_status status = zicomm_policy_requirements(&req);
    if (status != ZICOMM_OK) return native_error(PyModule_GetState(module), status, "policy");
    void *storage = aligned_storage(req);
    if (!storage) return PyErr_NoMemory();
    const zicomm_policy *policy;
    status = zicomm_policy_init(storage, req.size, revision, rules, (size_t)count, &policy);
    if (status != ZICOMM_OK) {
        free(storage);
        return native_error(PyModule_GetState(module), status, "policy");
    }
    PyObject *capsule = PyCapsule_New((void *)policy, policy_capsule, free_policy);
    if (!capsule) {
        free(storage);
        return NULL;
    }
    if (PyCapsule_SetContext(capsule, storage) < 0) {
        free(storage);
        Py_DECREF(capsule);
        return NULL;
    }
    return capsule;
}

static PyObject *evaluate_identity(PyObject *module, PyObject *arg) {
    zicomm_security_context ctx;
    if (!read_context(arg, &ctx)) return NULL;
    zicomm_identity identity;
    zicomm_status status = zicomm_identity_evaluate(&ctx.evidence, &identity);
    if (status != ZICOMM_OK) return native_error(PyModule_GetState(module), status, "identity");
    return PyBytes_FromStringAndSize((const char *)identity.dns, identity.len);
}

static PyObject *authorize_policy(PyObject *module, PyObject *args) {
    PyObject *snapshot, *op;
    uint32_t operation;
    zicomm_security_context ctx;
    if (!PyArg_ParseTuple(args, "OO:_authorize", &snapshot, &op) ||
        !unsigned32(op, &operation) || !read_context(snapshot, &ctx)) return NULL;
    zicomm_authorization decision;
    zicomm_status status = zicomm_authorize(&ctx, operation, &decision);
    if (status != ZICOMM_OK) return native_error(PyModule_GetState(module), status, "authorize");
    return Py_BuildValue("(Ki)", (unsigned long long)decision.revision, (int)decision.outcome);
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

static PyObject *open_stream(PyObject *object, const zicomm_security_context *ctx) {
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
            status = ctx ? zicomm_stream_open_guarded(self->native, id, ctx, &stream->key)
                         : zicomm_stream_open(self->native, id, &stream->key);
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

static PyObject *session_open_stream(PyObject *object, PyObject *ignored) {
    (void)ignored;
    return open_stream(object, NULL);
}

static PyObject *session_open_guarded(PyObject *object, PyObject *snapshot) {
    zicomm_security_context ctx;
    return read_context(snapshot, &ctx) ? open_stream(object, &ctx) : NULL;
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

/* Stage size describes the Python copy only. The coordinator still decides
 * whether preparation, commitment and cancellation are legal. */
static zicomm_status prepare_frame(Network *io, const zicomm_stream *key, const char *data, size_t len) {
    size_t size;
    zicomm_status status = zicomm_frame_size((uint32_t)len, &size);
    if (status != ZICOMM_OK) return status;
    status = zicomm_egress_prepare(io->out, key, ZICOMM_KIND_DATA, 0, (const uint8_t *)data, len);
    if (status == ZICOMM_OK) io->staged_size = size;
    return status;
}

static zicomm_status commit_frame(Network *io, const zicomm_security_context *ctx, char *dest) {
    zicomm_commit committed;
    zicomm_status status = ctx ? zicomm_egress_commit_guarded(io->out, ctx, &committed)
                                : zicomm_egress_commit(io->out, &committed);
    if (status == ZICOMM_OK) {
        io->committed = 1;
        io->staged_size = 0;
        memcpy(dest, committed.bytes.data, committed.bytes.len);
    }
    return status;
}

static zicomm_status cancel_frame(Network *io) {
    zicomm_status status = zicomm_egress_cancel(io->out);
    if (status == ZICOMM_OK) io->staged_size = 0;
    return status;
}

static PyObject *stream_prepare(PyObject *object, PyObject *payload) {
    PyTypeObject *type = Py_TYPE(object);
    Stream *stream = PyObject_GetTypeData(object, type);
    Session *self = PyObject_GetTypeData(stream->parent, Py_TYPE(stream->parent));
    Module *module = PyType_GetModuleState(type);
    char *data;
    Py_ssize_t len;
    if (PyBytes_AsStringAndSize(payload, &data, &len) < 0) return NULL;
    if (len > ZICOMM_MAX_PAYLOAD) return native_error(module, ZICOMM_CAPACITY, "prepare");
    pthread_mutex_lock(&self->lock);
    zicomm_status status = self->network ?
        prepare_frame(self->network, &stream->key, data, (size_t)len) : ZICOMM_INVALID_STATE;
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(module, status, "prepare");
    Py_RETURN_NONE;
}

static PyObject *session_commit_prepared(PyObject *object, PyObject *args) {
    PyObject *snapshot = NULL;
    zicomm_security_context ctx;
    if (!PyArg_ParseTuple(args, "|O:commit_prepared", &snapshot) ||
        (snapshot && !read_context(snapshot, &ctx))) return NULL;
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    pthread_mutex_lock(&self->lock);
    Network *io = self->network;
    zicomm_status status = ZICOMM_INVALID_STATE;
    PyObject *wire = NULL;
    if (io && io->staged_size) {
        wire = PyBytes_FromStringAndSize(NULL, (Py_ssize_t)io->staged_size);
        if (!wire) {
            pthread_mutex_unlock(&self->lock);
            return NULL;
        }
        char *dest = PyBytes_AsString(wire);
        if (!dest) {
            pthread_mutex_unlock(&self->lock);
            Py_DECREF(wire);
            return NULL;
        }
        status = commit_frame(io, snapshot ? &ctx : NULL, dest);
    }
    pthread_mutex_unlock(&self->lock);
    if (status == ZICOMM_OK) return wire;
    Py_XDECREF(wire);
    return native_error(PyType_GetModuleState(type), status, "commit prepared");
}

static PyObject *session_cancel_prepared(PyObject *object, PyObject *ignored) {
    (void)ignored;
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    pthread_mutex_lock(&self->lock);
    zicomm_status status = self->network ? cancel_frame(self->network) : ZICOMM_INVALID_STATE;
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "cancel prepared");
    Py_RETURN_NONE;
}

static PyObject *send_frame(PyObject *object, PyObject *payload, const zicomm_security_context *ctx) {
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
        status = prepare_frame(io, &stream->key, data, (size_t)len);
        if (status == ZICOMM_OK) {
            status = commit_frame(io, ctx, dest);
            if (status != ZICOMM_OK) (void)cancel_frame(io);
        }
    }
    pthread_mutex_unlock(&self->lock);
    if (status == ZICOMM_OK) return wire;
    Py_DECREF(wire);
    return native_error(module, status, "send");
}

static PyObject *network_send(PyObject *object, PyObject *payload) {
    return send_frame(object, payload, NULL);
}

static PyObject *network_send_guarded(PyObject *object, PyObject *args) {
    PyObject *payload, *snapshot;
    zicomm_security_context ctx;
    if (!PyArg_ParseTuple(args, "OO:_commit_guarded", &payload, &snapshot) ||
        !read_context(snapshot, &ctx)) return NULL;
    return send_frame(object, payload, &ctx);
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

static PyObject *take_frame(PyObject *object, PyObject *args, int settle) {
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    Py_ssize_t len;
    PyObject *snapshot = NULL;
    zicomm_security_context ctx;
    if (!PyArg_ParseTuple(args, "n|O:accept_pending", &len, &snapshot) ||
        (snapshot && !read_context(snapshot, &ctx))) return NULL;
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
            status = snapshot ? zicomm_ingress_accept_guarded(in, &ctx, &frame) : zicomm_ingress_accept(in, &frame);
            if (status == ZICOMM_OK) {
                if (len) memcpy(dest, frame.payload.data, (size_t)len);
                if (settle) status = zicomm_ingress_settle(in);
            }
        }
    }
    pthread_mutex_unlock(&self->lock);
    if (status == ZICOMM_OK) return result;
    Py_DECREF(result);
    return native_error(PyType_GetModuleState(type), status, "accept frame");
}

static PyObject *network_take(PyObject *object, PyObject *args) {
    return take_frame(object, args, 1);
}

static PyObject *session_accept_pending(PyObject *object, PyObject *args) {
    return take_frame(object, args, 0);
}

static PyObject *resolve_receive(PyObject *object, int abandon) {
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    pthread_mutex_lock(&self->lock);
    zicomm_status status = ZICOMM_INVALID_STATE;
    if (self->network)
        status = abandon ? zicomm_ingress_abandon(self->network->in)
                         : zicomm_ingress_settle(self->network->in);
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "resolve receive");
    Py_RETURN_NONE;
}

static PyObject *session_abandon(PyObject *object, PyObject *ignored) {
    (void)ignored;
    return resolve_receive(object, 1);
}

static PyObject *session_settle_receive(PyObject *object, PyObject *ignored) {
    (void)ignored;
    return resolve_receive(object, 0);
}

static PyObject *session_fail(PyObject *object, PyObject *ignored) {
    (void)ignored;
    PyTypeObject *type = Py_TYPE(object);
    Session *self = PyObject_GetTypeData(object, type);
    pthread_mutex_lock(&self->lock);
    zicomm_status status = self->native ? zicomm_session_fail(self->native) : ZICOMM_INVALID_STATE;
    pthread_mutex_unlock(&self->lock);
    if (status != ZICOMM_OK) return native_error(PyType_GetModuleState(type), status, "fail session");
    Py_RETURN_NONE;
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
    {"start_frames", network_start, METH_NOARGS, "Initialize frame coordinators."},
    {"feed", network_feed, METH_VARARGS, "Feed trusted bytes at the specified offset."},
    {"accept_pending", session_accept_pending, METH_VARARGS, "Copy the pending payload and retain the native acceptance until settlement."},
    {"settle_receive", session_settle_receive, METH_NOARGS, "Settle an accepted frame."},
    {"abandon_pending", session_abandon, METH_NOARGS, "Abandon an unaccepted frame and terminate parsing."},
    {"commit_prepared", session_commit_prepared, METH_VARARGS, "Commit a prepared frame, optionally with a current evidence snapshot."},
    {"cancel_prepared", session_cancel_prepared, METH_NOARGS, "Cancel an unpublished preparation."},
    {"finish_send", network_finish_send, METH_O, "Confirm handoff or explicitly fail the commitment."},
    {"finish_receive", network_eof, METH_NOARGS, "Declare receive EOF."},
    {"open_stream_guarded", session_open_guarded, METH_O, "Open using a current evidence snapshot."},
    {"fail", session_fail, METH_NOARGS, "Fail the native session."},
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
    {"prepare", stream_prepare, METH_O, "Prepare without consuming a sequence."},
    {"commit", network_send, METH_O, "Prepare and commit a trusted-host frame."},
    {"commit_guarded", network_send_guarded, METH_VARARGS, "Prepare and commit with current authorization, canceling preparation on denial."},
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
        PyErr_SetString(PyExc_ImportError, "Zicomm ABI 1.1.0 is required");
        return -1;
    }
    Module *state = PyModule_GetState(module);
    if (add_exception(module, &state->error, "zicomm.ZicommError", NULL) < 0 ||
        add_exception(module, &state->invalid_state, "zicomm.InvalidStateError", state->error) < 0 ||
        add_exception(module, &state->capacity, "zicomm.CapacityError", state->error) < 0 ||
        add_exception(module, &state->sequence, "zicomm.SequenceError", state->error) < 0) return -1;
    if (add_exception(module, &state->authorization, "zicomm.AuthorizationError", state->error) < 0) return -1;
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
    Py_VISIT(state->authorization);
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
    Py_CLEAR(state->authorization);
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
    {"_transport_capabilities", transport_capabilities, METH_O, NULL},
    {"_policy", policy_new, METH_VARARGS, NULL},
    {"_identity", evaluate_identity, METH_O, NULL},
    {"_authorize", authorize_policy, METH_VARARGS, NULL},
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
