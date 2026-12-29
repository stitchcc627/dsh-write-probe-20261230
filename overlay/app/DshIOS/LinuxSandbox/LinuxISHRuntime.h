#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Thin C surface over the iSH-ARM64 in-process Linux kernel.
int FPLinuxISHIsAvailable(void);
int FPLinuxISHBoot(const char *rootPath, NSError * _Nullable * _Nullable error);
void FPLinuxISHShutdown(void);
/// Bind-mount a host directory/file into the guest (fakefs). Parent guest
/// directories must already exist in the rootfs. Returns 0 or a negative errno.
int FPLinuxISHBindMount(NSString *guestPath, NSString *hostPath, BOOL readOnly);
NSDictionary<NSString *, id> *FPLinuxISHExec(NSString *command,
                                            NSString *cwd,
                                            NSDictionary<NSString *, NSString *> *env,
                                            NSTimeInterval timeout);

NS_ASSUME_NONNULL_END
