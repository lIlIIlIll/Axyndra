#ifndef OROS_OL_FILE_PUBLISH_H
#define OROS_OL_FILE_PUBLISH_H

/* Included only by ol_native.c. File data and close still use the ordinary
 * file binding. The stage owns the directory duplicate and an inode pin. */
struct ol_file_stage {
    int directory;
    int identity_fd;
    dev_t device;
    ino_t inode;
    char temporary[OL_TEMP_NAME_BYTES];
    char target[OL_ROOTED_PATH_BYTES + 1];
    char path[];
};

static int ol_same_directory(int directory, const char *path)
{
    struct stat held, current;
    if (fstat(directory, &held) || lstat(path, &current)) { return -errno; }
    return held.st_dev == current.st_dev && held.st_ino == current.st_ino ? 0 : -ESTALE;
}

int32_t ol_directory_verify(void *lease)
{
    struct ol_directory_file *root = lease;
    int status = ol_same_directory(ol_directory_leased_fd(root), root->path);
    ol_directory_unlease(root);
    return status;
}

static int ol_stage_identity(const struct ol_file_stage *stage)
{
    struct stat current;
    if (fstatat(stage->directory, stage->temporary, &current, AT_SYMLINK_NOFOLLOW)) { return -errno; }
    return stage->device == current.st_dev && stage->inode == current.st_ino ? 0 : -ESTALE;
}

/* The open file or its duplicate pins the inode throughout this check.
 * As for publication, callers must serialize external directory mutations. */
static int ol_remove_stage(const struct ol_file_stage *stage)
{
    int status = ol_stage_identity(stage);
    if (status) { return status; }
    return unlinkat(stage->directory, stage->temporary, 0) ? -errno : 0;
}

int32_t ol_file_stage_abort(void *handle)
{
    struct ol_file_stage *stage = handle;
    int status = ol_remove_stage(stage);
    if (close(stage->identity_fd) && !status) { status = -errno; }
    if (close(stage->directory) && !status) { status = -errno; }
    free(stage);
    return status;
}

static void ol_stage_set_identity(struct ol_file_stage *stage, const struct stat *info)
{
    stage->device = info->st_dev;
    stage->inode = info->st_ino;
}

static int ol_stage_open(struct ol_file_stage *stage, struct ol_stage_result *out)
{
    int fd = ol_confined_create(stage->directory, stage->target, stage->temporary, O_RDWR);
    if (fd < 0) { return -errno; }
    struct stat info;
    int error;
    if (fstat(fd, &info)) {
        error = errno;
        /* Recovery is only for cleanup. Never infer ownership from the name. */
        if (fstatat(fd, "", &info, AT_EMPTY_PATH)) {
            out->removal = -errno;
        } else {
            ol_stage_set_identity(stage, &info);
            out->removal = ol_remove_stage(stage);
        }
    } else {
        ol_stage_set_identity(stage, &info);
        stage->identity_fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
        if (stage->identity_fd >= 0) {
            out->file = ol_file_new(fd, 0, OL_FILE_REGULAR, sizeof(struct ol_file));
            if (out->file) { return 0; }
        }
        error = errno;
        out->removal = ol_remove_stage(stage);
        if (stage->identity_fd >= 0 && close(stage->identity_fd)) { out->pin_close = -errno; }
    }
    if (close(fd)) { out->file_close = -errno; }
    return -error;
}

int32_t ol_file_stage_begin_v2(void *lease, const uint8_t *name, int64_t size, struct ol_stage_result *out)
{
    struct ol_directory_file *root = lease;
    if (out) { *out = (struct ol_stage_result){0}; }
    if (!root) { return -EBADF; }
    if (!out || !name || size <= 0 || size > OL_ROOTED_PATH_BYTES) {
        ol_directory_unlease(root);
        return -EINVAL;
    }
    size_t bytes = strlen(root->path) + 1;
    struct ol_file_stage *stage = calloc(1, sizeof(*stage) + bytes);
    if (!stage) { ol_directory_unlease(root); return -ENOMEM; }
    memcpy(stage->path, root->path, bytes);
    memcpy(stage->target, name, (size_t)size);
    if (!ol_confined_name_valid(stage->target, (size_t)size, 1)) {
        ol_directory_unlease(root);
        free(stage);
        return -EINVAL;
    }
    stage->directory = fcntl(ol_directory_leased_fd(root), F_DUPFD_CLOEXEC, 0);
    int status = stage->directory < 0 ? -errno : 0;
    ol_directory_unlease(root);
    if (!status) { status = ol_same_directory(stage->directory, stage->path); }
    if (!status) { status = ol_stage_open(stage, out); }
    if (status) {
        if (stage->directory >= 0 && close(stage->directory)) { out->directory_close = -errno; }
        free(stage);
        return status;
    }
    out->stage = stage;
    return 0;
}

int32_t ol_file_stage_publish(void *handle, int32_t replace)
{
    struct ol_file_stage *stage = handle;
    int dir = stage->directory;
    int status = ol_same_directory(dir, stage->path);
    if (!status) { status = ol_stage_identity(stage); }
    if (status) { return status; }
    struct stat target;
    if (fstatat(dir, stage->target, &target, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISREG(target.st_mode)) { return -EINVAL; }
        if (stage->device == target.st_dev && stage->inode == target.st_ino) { return -EEXIST; }
    } else if (errno != ENOENT) { return -errno; }
    int result = replace ? renameat(dir, stage->temporary, dir, stage->target) :
        ol_rename_without_replace(dir, stage->temporary, stage->target);
    if (result) { return -errno; }
    /* The rename committed. A directory close error cannot undo publication. */
    close(stage->identity_fd);
    close(dir);
    free(stage);
    return 0;
}
#endif
