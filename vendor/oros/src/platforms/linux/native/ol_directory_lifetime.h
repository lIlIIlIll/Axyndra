#ifndef OROS_OL_DIRECTORY_LIFETIME_H
#define OROS_OL_DIRECTORY_LIFETIME_H

/* Only ol_native.c owns the file representation and the deferred close queue. */
void *ol_directory_open_status(const char *path, int32_t *error)
{
    if (path == NULL) {
        if (error != NULL) { *error = EINVAL; }
        errno = EINVAL;
        return NULL;
    }
    int fd;
    do {
        fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    } while (fd < 0 && errno == EINTR);
    size_t bytes = strlen(path) + 1;
    struct ol_file *f = fd < 0 ? NULL : ol_file_new(fd, 0, OL_FILE_DIRECTORY, sizeof(struct ol_directory_file) + bytes);
    if (f != NULL) { memcpy(((struct ol_directory_file *)f)->path, path, bytes); }
    int cause = f == NULL ? errno : 0;
    if (f == NULL && fd >= 0) { close(fd); }
    if (error != NULL) { *error = cause; }
    if (cause != 0) { errno = cause; }
    return f;
}

int ol_directory_lease(void *directory, int *borrowed)
{
    struct ol_file *f = directory;
    if (f == NULL || f->mode != OL_FILE_DIRECTORY) { return EINVAL; }
    struct ol_directory_file *root = directory;
    pthread_mutex_lock(&f->mu);
    int result = 0;
    if (f->closing || f->closed) {
        result = OL_STOP_CLOSED;
    } else if (f->refs == INT_MAX) {
        result = EAGAIN;
    } else {
        f->refs++;
        root->leases++;
        if (borrowed != NULL) { *borrowed = f->fd; }
    }
    pthread_mutex_unlock(&f->mu);
    return result;
}

/* The caller already holds an actual lease, so close cannot write fd. */
int ol_directory_leased_fd(const void *directory)
{
    return ((const struct ol_file *)directory)->fd;
}

void ol_directory_unlease(void *directory)
{
    struct ol_directory_file *root = directory;
    pthread_mutex_lock(&root->file.mu);
    root->leases--;
    struct ol_request *close_node = NULL;
    if (root->leases == 0) {
        close_node = root->deferred_close;
        root->deferred_close = NULL;
    }
    pthread_mutex_unlock(&root->file.mu);
    if (close_node != NULL) {
        struct ol_engine *e = close_node->engine;
        pthread_mutex_lock(&e->mu);
        e->deferred_closes--;
        ol_link_control_locked(e, close_node);
        if (e->stopping) { pthread_cond_broadcast(&e->cv_work); }
        pthread_mutex_unlock(&e->mu);
    }
    ol_file_unref(&root->file);
}

#endif
