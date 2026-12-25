#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <inttypes.h>
#include <jni.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

typedef struct sqlite3 sqlite3;
struct sqlite3_vfs;
extern int sqlite3_open_v2(const char *, sqlite3 **, int, const char *);
extern int sqlite3_file_control(sqlite3 *, const char *, int, void *);
extern struct sqlite3_vfs *sqlite3_vfs_find(const char *);
extern int sqlite3_db_readonly(sqlite3 *, const char *);
extern int sqlite3_txn_state(sqlite3 *, const char *);

static JavaVM *vm;
static jclass bridge;
static jmethodID check;

static bool mapped_to_apk(const void *symbol, const char *apk,
                          uint64_t zip_offset, uint64_t length) {
    char expected[512];
    int n = snprintf(expected, sizeof expected, "%s!/lib/x86_64/libsqlcipher.so", apk);
    Dl_info info;
    if (n < 0 || (size_t)n >= sizeof expected || !dladdr(symbol, &info) ||
        !info.dli_fname || (strcmp(info.dli_fname, expected) && strcmp(info.dli_fname, apk))) return false;
    struct stat st;
    if (stat(apk, &st) != 0 || !S_ISREG(st.st_mode)) return false;
    FILE *maps = fopen("/proc/self/maps", "re");
    if (!maps) return false;
    char line[1024], path[512], perms[8];
    uint64_t start, end, offset, inode;
    unsigned maj, min;
    bool ok = false;
    while (fgets(line, sizeof line, maps)) {
        if (sscanf(line, "%" SCNx64 "-%" SCNx64 " %7s %" SCNx64 " %x:%x %" SCNu64 " %511s", &start, &end, perms, &offset, &maj, &min, &inode, path) != 8) continue;
        const uint64_t pc = (uintptr_t)symbol;
        if (pc < start || pc >= end) continue;
        const uint64_t file_byte = offset + pc - start;
        ok = strchr(perms, 'x') && inode == (uint64_t)st.st_ino && major(st.st_dev) == maj && minor(st.st_dev) == min && !strcmp(path, apk) && file_byte >= zip_offset && file_byte - zip_offset < length;
        break;
    }
    fclose(maps);
    return ok;
}

static bool same_node(const uint64_t node[2], const struct stat *st) {
    return node[0] == (uint64_t)st->st_dev && node[1] == (uint64_t)st->st_ino;
}

static jint inspect(sqlite3 *db, uintptr_t dart_open, uintptr_t dart_control,
                    const char *path, const char *other, const char *apk,
                    uint64_t zip_offset, uint64_t length) {
    if (!db || !length || zip_offset % 16384 || dart_open != (uintptr_t)&sqlite3_open_v2 ||
        dart_control != (uintptr_t)&sqlite3_file_control ||
        !mapped_to_apk((const void *)dart_open, apk, zip_offset, length) ||
        !mapped_to_apk((const void *)dart_control, apk, zip_offset, length)) return -10;
    if (sqlite3_db_readonly(db, "main") != 1 || sqlite3_txn_state(db, "main") != 0) return -11;
    struct sqlite3_vfs *vfs = NULL;
    if (sqlite3_file_control(db, "main", 27, &vfs) != 0 || !vfs || vfs != sqlite3_vfs_find("unix")) return -12;
    const int pin = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    const int mismatch = open(other, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    struct stat held, wrong;
    jint result = -13;
    if (pin >= 0 && mismatch >= 0 && !fstat(pin, &held) && !fstat(mismatch, &wrong) &&
        S_ISREG(held.st_mode) && S_ISREG(wrong.st_mode) && held.st_dev == wrong.st_dev && held.st_ino != wrong.st_ino) {
        uint64_t node[2] = { UINT64_MAX, UINT64_MAX };
        const int rc = sqlite3_file_control(db, "main", 0x4f545001, node);
        if (rc == 0 && same_node(node, &held) && !same_node(node, &wrong)) result = 1;
        else if (rc == 12 && node[0] == UINT64_MAX && node[1] == UINT64_MAX) result = 2;
        else result = -14;
        if (sqlite3_txn_state(db, "main") != 0) result = -15;
    }
    if (pin >= 0) close(pin);
    if (mismatch >= 0) close(mismatch);
    return result;
}

JNIEXPORT jint JNICALL Java_app_otpanda_WitnessNative_check(JNIEnv *env, jclass cls,
    jlong db, jlong dart_open, jlong dart_control, jstring path, jstring other,
    jstring apk, jlong zip_offset, jlong length) {
    (void)cls;
    const char *p = (*env)->GetStringUTFChars(env, path, NULL);
    const char *o = p ? (*env)->GetStringUTFChars(env, other, NULL) : NULL;
    const char *a = o ? (*env)->GetStringUTFChars(env, apk, NULL) : NULL;
    const jint result = a ? inspect((sqlite3 *)(uintptr_t)db, (uintptr_t)dart_open,
        (uintptr_t)dart_control, p, o, a, (uint64_t)zip_offset, (uint64_t)length) : -20;
    if (a) (*env)->ReleaseStringUTFChars(env, apk, a);
    if (o) (*env)->ReleaseStringUTFChars(env, other, o);
    if (p) (*env)->ReleaseStringUTFChars(env, path, p);
    return result;
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *jvm, void *unused) {
    (void)unused;
    JNIEnv *env = NULL;
    if ((*jvm)->GetEnv(jvm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    jclass local = (*env)->FindClass(env, "app/otpanda/WitnessNative");
    if (!local) return JNI_ERR;
    bridge = (*env)->NewGlobalRef(env, local);
    if (!bridge) return JNI_ERR;
    check = (*env)->GetStaticMethodID(env, bridge, "check", "(JJJLjava/lang/String;Ljava/lang/String;Ljava/lang/String;JJ)I");
    if (!check) return JNI_ERR;
    vm = jvm;
    return JNI_VERSION_1_6;
}

/* Synchronous on the live Dart owner thread. No MethodChannel worker hop while
 * a SQLite pointer is borrowed. The Java static native method enters JNI on
 * this same thread and owns no pointer after it returns. */
__attribute__((visibility("default"))) int32_t otp623_readonly_witness(void *db,
    void *dart_open, void *dart_control, const char *path, const char *other,
    const char *apk, uint64_t offset, uint64_t size) {
    JNIEnv *env = NULL;
    if (!vm || !bridge || !check) return -21;
    jint status = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
    const bool attach = status == JNI_EDETACHED;
    if ((attach && (*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK) ||
        (!attach && status != JNI_OK)) return -22;
    jstring p = (*env)->NewStringUTF(env, path);
    jstring o = p ? (*env)->NewStringUTF(env, other) : NULL;
    jstring a = o ? (*env)->NewStringUTF(env, apk) : NULL;
    jint result = a ? (*env)->CallStaticIntMethod(env, bridge, check,
        (jlong)(uintptr_t)db, (jlong)(uintptr_t)dart_open, (jlong)(uintptr_t)dart_control,
        p, o, a, (jlong)offset, (jlong)size) : -23;
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); result = -24; }
    if (a) (*env)->DeleteLocalRef(env, a);
    if (o) (*env)->DeleteLocalRef(env, o);
    if (p) (*env)->DeleteLocalRef(env, p);
    if (attach) (*vm)->DetachCurrentThread(vm);
    return result;
}
