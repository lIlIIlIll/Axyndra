#ifndef OROS_LINUX_OL_DIRECTORY_PRIVATE_H
#define OROS_LINUX_OL_DIRECTORY_PRIVATE_H

/* Internal ABI between the file provider and a native staging archive. A
 * successful lease pins the actual directory descriptor. A caller that only
 * needs to transfer the lease can pass NULL for `borrowed`. */
int ol_directory_lease(void *directory, int *borrowed);
int ol_directory_leased_fd(const void *directory);
void ol_directory_unlease(void *directory);

#endif
