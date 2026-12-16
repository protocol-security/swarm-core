#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define EVIDENCE_MAX_BYTES 1048576

static int valid_filename(const char *name) {
    static const char prefix[] = "provider_failures_";
    static const char suffix[] = ".jsonl";
    const char *agent;
    size_t length;

    if (strncmp(name, prefix, sizeof(prefix) - 1) != 0) return 0;
    length = strlen(name);
    if (length <= sizeof(prefix) + sizeof(suffix) - 2 ||
            strcmp(name + length - (sizeof(suffix) - 1), suffix) != 0) {
        return 0;
    }
    agent = name + sizeof(prefix) - 1;
    length -= (sizeof(prefix) - 1) + (sizeof(suffix) - 1);
    if (length == 4 && memcmp(agent, "post", 4) == 0) return 1;
    if (agent[0] < '1' || agent[0] > '9' || length > 9) return 0;
    for (size_t i = 1; i < length; ++i) {
        if (agent[i] < '0' || agent[i] > '9') return 0;
    }
    return 1;
}

static int same_file(const struct stat *before, const struct stat *after) {
    return before->st_dev == after->st_dev &&
           before->st_ino == after->st_ino &&
           before->st_mode == after->st_mode &&
           before->st_size == after->st_size &&
           before->st_mtim.tv_sec == after->st_mtim.tv_sec &&
           before->st_mtim.tv_nsec == after->st_mtim.tv_nsec &&
           before->st_ctim.tv_sec == after->st_ctim.tv_sec &&
           before->st_ctim.tv_nsec == after->st_ctim.tv_nsec;
}

static int write_all(const unsigned char *data, size_t length) {
    while (length > 0) {
        ssize_t written = write(STDOUT_FILENO, data, length);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return -1;
        data += (size_t)written;
        length -= (size_t)written;
    }
    return 0;
}

int main(int argc, char **argv) {
    unsigned char buffer[16384], state_buffer[7];
    char state_name[64];
    struct stat before, after, state_before, state_after, state_path;
    off_t remaining;
    int workspace = -1, logs = -1, evidence = -1, state = -1;
    int state_present = 0;
    int status = 41;

    if (argc != 2 || !valid_filename(argv[1])) return 40;
    workspace = open("/workspace", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (workspace < 0) return 41;
    logs = openat(workspace, "agent_logs",
                  O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (logs < 0) {
        status = errno == ENOENT ? 46 : 41;
        goto done;
    }
    size_t filename_length = strlen(argv[1]);
    int state_length = snprintf(state_name, sizeof(state_name), "%.*s.state",
                                (int)(filename_length - 6), argv[1]);
    if (state_length <= 0 || (size_t)state_length >= sizeof(state_name)) {
        status = 40;
        goto done;
    }
    state = openat(logs, state_name,
                   O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (state < 0) {
        if (errno != ENOENT) goto done;
    } else {
        state_present = 1;
        if (fstat(state, &state_before) != 0
                || !S_ISREG(state_before.st_mode)
                || (state_before.st_mode & 0444) == 0
                || state_before.st_size != 6
                || read(state, state_buffer, sizeof(state_buffer)) != 6
                || memcmp(state_buffer, "clean\n", 6) != 0
                || fstatat(logs, state_name, &state_path,
                           AT_SYMLINK_NOFOLLOW) != 0
                || !same_file(&state_before, &state_path)) {
            status = 45;
            goto done;
        }
    }
    if (!state_present) {
        status = 45;
        goto done;
    }

    evidence = openat(logs, argv[1],
                      O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (evidence < 0) {
        if (errno == ENOENT) goto validate_state;
        status = 41;
        goto done;
    }
    if (fstat(evidence, &before) != 0 || !S_ISREG(before.st_mode) ||
            (before.st_mode & 0444) == 0 || before.st_size < 0 ||
            before.st_size > EVIDENCE_MAX_BYTES) {
        status = 42;
        goto done;
    }

    remaining = before.st_size;
    while (remaining > 0) {
        size_t wanted = remaining < (off_t)sizeof(buffer)
                            ? (size_t)remaining : sizeof(buffer);
        ssize_t count = read(evidence, buffer, wanted);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0 || write_all(buffer, (size_t)count) != 0) {
            status = 43;
            goto done;
        }
        remaining -= count;
    }
    for (;;) {
        ssize_t count = read(evidence, buffer, 1);
        if (count < 0 && errno == EINTR) continue;
        if (count != 0) {
            status = 43;
            goto done;
        }
        break;
    }
    if (fstat(evidence, &after) != 0 || !same_file(&before, &after)) {
        status = 44;
        goto done;
    }
validate_state:
    if (state_present) {
        if (fstat(state, &state_after) != 0
                || !same_file(&state_before, &state_after)
                || fstatat(logs, state_name, &state_path,
                           AT_SYMLINK_NOFOLLOW) != 0
                || !same_file(&state_before, &state_path)) {
            status = 44;
            goto done;
        }
    } else if (fstatat(logs, state_name, &state_path,
                       AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT) {
        status = 44;
        goto done;
    }
    status = 0;

done:
    if (state >= 0) close(state);
    if (evidence >= 0) close(evidence);
    if (logs >= 0) close(logs);
    close(workspace);
    return status;
}
