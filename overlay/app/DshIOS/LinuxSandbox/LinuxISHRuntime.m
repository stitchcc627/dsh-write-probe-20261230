#define ISH_INTERNAL 1
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#import <pthread.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>
#import "LinuxISHRuntime.h"
#import "Vendor/ISHShellExecutor.h"

#include "kernel/init.h"
#include "kernel/calls.h"
#include "kernel/task.h"
#include "kernel/fs.h"
#include "fs/fake.h"
#include "fs/dev.h"
#include "fs/devices.h"
#include "fs/real.h"
#include "fs/tty.h"
#include "fs/proc.h"
#include "fs/path.h"

NSString *const ProcessExitedNotification = @"ProcessExitedNotification";

static void fp_ish_exit_hook(struct task *task, int code) {
    int pid = task->pid;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:ProcessExitedNotification
                                                            object:@(pid)
                                                          userInfo:@{@"pid": @(pid), @"code": @(code)}];
    });
}

static int fp_ish_booted = 0;

extern const char *sock_tmp_prefix;

static void fp_ish_die_handler(const char *msg) {
    // A guest fatal must not abort the whole app: log and park this thread.
    NSLog(@"FPLinuxISH die: %s", msg ?: "(null)");
    sigset_t all;
    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    select(0, NULL, NULL, NULL, NULL);
    __builtin_unreachable();
}

static int fp_tty_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
    (void)tty; (void)blocking;
    if (len == 0) return 0;
    NSString *text = [[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding];
    if (text.length) NSLog(@"[linux console] %@", text);
    return (int)len;
}
static int fp_tty_init(struct tty *tty) { (void)tty; return 0; }
static void fp_tty_cleanup(struct tty *tty) { (void)tty; }
static struct tty_driver_ops fp_console_ops = {
    .init = fp_tty_init,
    .write = fp_tty_write,
    .cleanup = fp_tty_cleanup,
};
DEFINE_TTY_DRIVER(fp_console_driver, &fp_console_ops, TTY_CONSOLE_MAJOR, 8);

int FPLinuxISHBindMount(NSString *guestPath, NSString *hostPath, BOOL readOnly) {
    if (!fp_ish_booted) return -1;
    return fakefs_bind_mount(guestPath.fileSystemRepresentation,
                             hostPath.fileSystemRepresentation,
                             readOnly ? true : false);
}


int FPLinuxISHIsAvailable(void) { return 1; }

int FPLinuxISHBoot(const char *rootPath, NSError **error) {
    if (fp_ish_booted) return 0;
    extern void (*die_handler)(const char *msg);
    die_handler = fp_ish_die_handler;
    // Guest AF_UNIX sockets land at <sock_tmp_prefix><pid>.<id> on the host;
    // the compiled-in /tmp/ishsock is outside the iOS sandbox.
    NSString *sockPrefix = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ishsock"];
    sock_tmp_prefix = strdup(sockPrefix.fileSystemRepresentation);
    int err;
    err = mount_root(&fakefs, rootPath);
    if (err < 0) {
        if (error) *error = [NSError errorWithDomain:@"FPIsh" code:err userInfo:@{NSLocalizedDescriptionKey: @"mount_root 失败"}];
        return err;
    }
    fakefs_set_rootfs_data_path(rootPath);
    err = become_first_process();
    if (err < 0) {
        if (error) *error = [NSError errorWithDomain:@"FPIsh" code:err userInfo:@{NSLocalizedDescriptionKey: @"become_first_process 失败"}];
        return err;
    }
    current->thread = pthread_self();
    fs_register(&procfs);
    fs_register(&devptsfs);
    exit_hook = fp_ish_exit_hook;
    generic_mknodat(AT_PWD, "/dev/null", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_NULL_MINOR));
    generic_mknodat(AT_PWD, "/dev/zero", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_ZERO_MINOR));
    generic_mknodat(AT_PWD, "/dev/random", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_RANDOM_MINOR));
    generic_mknodat(AT_PWD, "/dev/urandom", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_URANDOM_MINOR));
    generic_mknodat(AT_PWD, "/dev/tty", S_IFCHR|0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_TTY_MINOR));
    generic_mknodat(AT_PWD, "/dev/console", S_IFCHR|0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_CONSOLE_MINOR));
    generic_mknodat(AT_PWD, "/dev/ptmx", S_IFCHR|0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_PTMX_MINOR));
    generic_mknodat(AT_PWD, "/dev/full", S_IFCHR|0666, dev_make(MEM_MAJOR, DEV_FULL_MINOR));
    do_mount(&procfs, "proc", "/proc", "", 0);
    do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);
    tty_drivers[TTY_CONSOLE_MAJOR] = &fp_console_driver;
    set_console_device(TTY_CONSOLE_MAJOR, 1);
    create_stdio("/dev/console", TTY_CONSOLE_MAJOR, 1);
    fp_ish_booted = 1;
    return 0;
}

NSDictionary *FPLinuxISHExec(NSString *command, NSString *cwd, NSDictionary<NSString *, NSString *> *env, NSTimeInterval timeout) {
    NSMutableString *script = [NSMutableString string];
    if (cwd.length) {
        [script appendFormat:@"cd '%@' 2>/dev/null || cd /; ", [cwd stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
    }
    for (NSString *key in env) {
        NSString *value = env[key];
        [script appendFormat:@"export %@='%@'; ", key, [value stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
    }
    [script appendString:command];
    __block ISHShellExecutionResult *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [ISHShellExecutor executeCommand:script lineCallback:nil completion:^(ISHShellExecutionResult *r) {
        result = r;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(timeout, 1) * NSEC_PER_SEC)));
    if (result == nil) {
        return @{@"stdout": @"", @"stderr": @"Command timed out", @"exitCode": @-1};
    }
    return @{@"stdout": result.output ?: @"", @"stderr": result.errorOutput ?: @"", @"exitCode": @(result.exitCode)};
}

void FPLinuxISHShutdown(void) {
    // iSH boots once per process and has no unmount/reboot API; resetting the
    // rootfs takes effect on next app launch. Keep fp_ish_booted set so a
    // second boot does not try to mount over the live kernel.
    NSLog(@"FPLinuxISHShutdown: kernel stays booted until app relaunch");
}
