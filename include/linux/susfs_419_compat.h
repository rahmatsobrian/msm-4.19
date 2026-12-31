#ifndef KSU_SUSFS_419_COMPAT_H
#define KSU_SUSFS_419_COMPAT_H

/*
 * Compatibility layer for backporting SUSFS from Linux 5.10 (GKI) to
 * Linux 4.19 (non-GKI).
 *
 * Every helper here either re-implements a kernel API that does not exist
 * in 4.19, or wraps the 4.19 equivalent so that the SUSFS core code can be
 * kept as close to the upstream implementation as possible.
 *
 * The definitions are guarded with #if LINUX_VERSION_CODE blocks so that
 * this header also compiles unchanged on newer kernels.
 */

#include <linux/version.h>
#include <linux/types.h>
#include <linux/fs.h>
#include <linux/fs_struct.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/uaccess.h>
#include <linux/namei.h>
#include <linux/mount.h>
#include <linux/cred.h>
#include <linux/errno.h>
#include <linux/kernel.h>

/*
 * getname_flags() with a NULL error pointer is available since 3.x, but on
 * 4.19 the second argument is 'int' and the same as on 5.10, so nothing to
 * do here. Kept as a documentation anchor.
 */

/*
 * Kernel 5.x introduced a dedicated helper that reads the init credentials.
 * 4.19 only has init_cred, use it directly.
 */
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 2, 0)
#define susfs_kernel_cred()	(&init_cred)
#else
#define susfs_kernel_cred()	(prepare_kernel_cred(NULL))
#endif

/*
 * task_work_add() on 4.19 takes a bool 'notify' as third argument, the
 * TWA_RESUME enum was only introduced in 5.8. TWA_RESUME is the closest
 * match, it is what the upstream SUSFS/KernelSU code passes.
 */
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 8, 0)
#ifndef TWA_RESUME
#define TWA_RESUME	true
#endif
#ifndef TWA_SIGNAL
#define TWA_SIGNAL	false
#endif
#endif

/*
 * 'state' of struct nameidata: exists on 4.19 already, nothing to add.
 *
 * 'init_fs_pin()' and 'fs_pin' handling of struct mount exist on 4.19.
 *
 * 'mnt_id' of struct kstat does not exist on 4.19 (added in 5.8), all
 * places that touch stat->mnt_id are guarded by the version check in the
 * integration code.
 */

/*
 * kern_path() on 4.19 does not accept LOOKUP_* flags that are only
 * meaningful for filename_lookup(), but LOOKUP_FOLLOW/LOOKUP_EMPTY are
 * handled. Nothing to do.
 */

/*
 * 4.19 has no 'struct mnt_idmap' and no idmapped mounts, nothing to do.
 */

/*
 * strscpy() exists since 4.3, kvmalloc() since 4.12, kvfree() since 4.12.
 */

/*
 * i_size_read() is available, the upstream FUSE code accesses
 * 'fi->inode.i_mapping', which exists on 4.19 as fuse_inode embeds a
 * struct inode as first member.
 */

/*
 * 4.19 has no kmap_local_page(), but SUSFS does not use it.
 */

#endif /* KSU_SUSFS_419_COMPAT_H */
