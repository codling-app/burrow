// SPDX-License-Identifier: Apache-2.0
//
// burrowd: watches the crash report directories and hands every new report
// to the crash log, to Safe Mode and to the guard. launchd starts it from
// Library/LaunchDaemons in the jailbreak root.
//
// The guard: Burrow is the only tweak loader and hooking engine, so when a
// process crashes inside Burrow with no tweak suspected, or SpringBoard
// crashes twice in the trial after an install or an upgrade, it turns every
// tweak off (BurrowTurnTweaksOff) until the user turns them back on, and
// restarts SpringBoard so it runs without them.
//
// SpringBoard's safe mode, as ElleKit has it (src/loader.c): when a crash
// report shows SpringBoard was sent SIGSEGV on purpose, as a Safe Mode
// button does, and the loader's handler did not take it, burrowd makes
// ElleKit's file and restarts SpringBoard; when
// SpringBoard starts in safe mode, or burrowd starts while it is in safe
// mode, burrowd says so on the screen, with Exit Safe Mode, as ElleKit's
// own alert does, and asks again while SpringBoard does not show it.

#import <Foundation/Foundation.h>

#import "inspect.h"
#import "service.h"
#import "state.h"

#include <fcntl.h>
#include <notify.h>
#include <os/log.h>
#include <unistd.h>

// CFUserNotification is in iOS's CoreFoundation, which SpringBoard shows,
// but the iOS SDK marks it unavailable, so burrowd names the symbols itself.
typedef struct __CFUserNotification *BurrowUserNotificationRef;
extern BurrowUserNotificationRef BurrowUserNotificationCreate(CFAllocatorRef allocator, CFTimeInterval timeout,
                                                              CFOptionFlags flags, SInt32 *error,
                                                              CFDictionaryRef dictionary)
    __asm__("_CFUserNotificationCreate");
extern SInt32 BurrowUserNotificationReceiveResponse(BurrowUserNotificationRef notification, CFTimeInterval timeout,
                                                    CFOptionFlags *response)
    __asm__("_CFUserNotificationReceiveResponse");
extern const CFStringRef BurrowAlertHeaderKey __asm__("_kCFUserNotificationAlertHeaderKey");
extern const CFStringRef BurrowAlertMessageKey __asm__("_kCFUserNotificationAlertMessageKey");
extern const CFStringRef BurrowDefaultButtonTitleKey __asm__("_kCFUserNotificationDefaultButtonTitleKey");
extern const CFStringRef BurrowAlternateButtonTitleKey __asm__("_kCFUserNotificationAlternateButtonTitleKey");
// The values CFUserNotification.h gives them.
static const CFOptionFlags BurrowNoteAlertLevel = 1;
static const CFOptionFlags BurrowDefaultResponse = 0;
static const CFOptionFlags BurrowAlternateResponse = 1;

// How long to wait after a directory changes: the system writes a report
// in more than one step.
static const int64_t SettleSeconds = 3;
// A full look every few minutes, for directories created after start.
static const int64_t RescanSeconds = 300;
// What the loader posts when SpringBoard starts in safe mode.
static const char SafeModeNotification[] = "com.nexusjb.burrow.springboard-safe-mode";
// SpringBoard shows alerts once it is up: the first try waits this long
// after it starts, and a try it did not show is made again after
// AlertRetrySeconds.
static const int64_t AlertDelaySeconds = 3;
static const int64_t AlertRetrySeconds = 5;

// For burrowctl status: when the alert was first asked for, how many times,
// and how it ended or that it is on the screen.
static void RecordAlert(NSDate *asked, NSUInteger tries, NSString *result) {
    NSDictionary *record = @{ @"Date" : asked, @"Tries" : @(tries), @"Result" : result };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:NULL];
    [data writeToFile:BurrowSafeModeAlertPath() atomically:YES];
}

// Shows the alert and waits for it to end.
static BurrowSafeModeAlertAnswer ShowAlert(void) {
    NSDictionary *contents = @{
        (__bridge NSString *)BurrowAlertHeaderKey : @"Safe Mode",
        (__bridge NSString *)BurrowAlertMessageKey :
            @"SpringBoard started without tweaks because it was asked to enter Safe Mode. Tweaks still load "
            @"into apps. Exit Safe Mode to restart SpringBoard with its tweaks.",
        (__bridge NSString *)BurrowDefaultButtonTitleKey : @"Exit Safe Mode",
        (__bridge NSString *)BurrowAlternateButtonTitleKey : @"Dismiss",
    };
    SInt32 error = 0;
    BurrowUserNotificationRef alert = BurrowUserNotificationCreate(kCFAllocatorDefault, 0, BurrowNoteAlertLevel,
                                                                   &error, (__bridge CFDictionaryRef)contents);
    if (!alert) {
        os_log_error(OS_LOG_DEFAULT, "burrowd: cannot show the safe mode alert (%d)", (int)error);
        return BurrowSafeModeAlertNoAnswer;
    }
    CFOptionFlags response = 0;
    SInt32 received = BurrowUserNotificationReceiveResponse(alert, 0, &response);
    CFRelease(alert);
    if (received != 0) {
        os_log(OS_LOG_DEFAULT, "burrowd: the safe mode alert ended without an answer (%d)", (int)received);
        return BurrowSafeModeAlertNoAnswer;
    }
    if ((response & 3) == BurrowDefaultResponse) {
        return BurrowSafeModeAlertExit;
    }
    if ((response & 3) == BurrowAlternateResponse) {
        return BurrowSafeModeAlertDismiss;
    }
    os_log(OS_LOG_DEFAULT, "burrowd: the safe mode alert was cancelled (%lu)", (unsigned long)response);
    return BurrowSafeModeAlertNoAnswer;
}

static BOOL showing = NO;

// One try of the alert, after delay seconds, then the next step on queue.
// tries counts the tries since SpringBoard last started.
static void TryAlert(dispatch_queue_t queue, NSDate *asked, NSUInteger tries, int64_t delay) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSDate *before = BurrowNewestProcessStartDate(@"SpringBoard");
            NSUInteger count = tries + 1;
            RecordAlert(asked, count, @"on the screen");
            NSDate *shown = [NSDate date];
            BurrowSafeModeAlertAnswer answer = ShowAlert();
            NSTimeInterval seconds = -shown.timeIntervalSinceNow;
            dispatch_async(queue, ^{
                @autoreleasepool {
                    NSDate *now = BurrowNewestProcessStartDate(@"SpringBoard");
                    BOOL restarted = now && (!before || [now timeIntervalSinceDate:before] > 0.5);
                    NSTimeInterval age = now ? -now.timeIntervalSinceNow : 0;
                    BOOL inSafeMode = BurrowSpringBoardSafeMode(BurrowSpringBoardSafeModePath) != nil;
                    NSString *result = nil;
                    BurrowSafeModeAlertStep step =
                        BurrowSafeModeAlertNextStep(answer, inSafeMode, restarted, seconds, age, count, &result);
                    os_log(OS_LOG_DEFAULT, "burrowd: safe mode alert, try %lu: %{public}@", (unsigned long)count,
                           result);
                    if (step == BurrowSafeModeAlertAgain) {
                        RecordAlert(asked, count, result);
                        // A new SpringBoard starts the count again.
                        TryAlert(queue, asked, restarted ? 0 : count, restarted ? AlertDelaySeconds : AlertRetrySeconds);
                        return;
                    }
                    showing = NO;
                    RecordAlert(asked, count, result);
                    if (step == BurrowSafeModeAlertLeave) {
                        NSError *failure = nil;
                        if (BurrowLeaveSpringBoardSafeMode(BurrowSpringBoardSafeModePath, BurrowSpringBoardPath,
                                                           &failure)) {
                            os_log(OS_LOG_DEFAULT, "burrowd: left SpringBoard's safe mode");
                        } else {
                            os_log_error(OS_LOG_DEFAULT, "burrowd: cannot leave SpringBoard's safe mode: %{public}@",
                                         failure.localizedDescription);
                        }
                    }
                }
            });
        }
    });
}

// Says on the screen that SpringBoard is in safe mode, and leaves it when
// the user asks. One alert at a time, on queue: while one is asked for or
// shown, a SpringBoard that starts again in safe mode gets it from the
// same tries (TryAlert), so the loader's notification adds nothing.
static void ShowSpringBoardSafeModeAlert(dispatch_queue_t queue) {
    if (showing || !BurrowSpringBoardSafeMode(BurrowSpringBoardSafeModePath)) {
        return;
    }
    showing = YES;
    TryAlert(queue, [NSDate date], 0, AlertDelaySeconds);
}

int main(void) {
    @autoreleasepool {
        if (!BurrowJailbreakRoot()) {
            os_log_error(OS_LOG_DEFAULT, "burrowd: cannot find the jailbreak root");
            return 1;
        }
        BurrowServicePaths *paths = [BurrowServicePaths systemPaths];
        [[NSFileManager defaultManager] createDirectoryAtPath:paths.crashLogDirectory
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        [[NSString stringWithFormat:@"%d\n", getpid()] writeToFile:BurrowDaemonPIDPath()
                                                          atomically:YES
                                                            encoding:NSUTF8StringEncoding
                                                               error:NULL];

        BurrowService *service = [[BurrowService alloc] initWithPaths:paths];
        dispatch_queue_t queue = dispatch_queue_create("com.nexusjb.burrowd", DISPATCH_QUEUE_SERIAL);
        void (^scan)(void) = ^{
            @autoreleasepool {
                // While every tweak is off, the guard has nothing more to do:
                // crashes then are not Burrow's.
                BOOL off = BurrowTweaksOffRecord() != nil;
                NSDate *since = off ? nil : BurrowLoaderActiveSince();
                service.safeModeSince = since;
                service.guardSince = since;
                NSDictionary *trial = [NSDictionary dictionaryWithContentsOfFile:BurrowTrialPath()];
                NSDate *until = [trial[@"Until"] isKindOfClass:[NSDate class]] ? trial[@"Until"] : nil;
                service.guardTrialUntil = until;
                NSDate *engineSince = off ? nil : BurrowEngineActiveSince();
                service.engineGuardSince = engineSince;
                service.engineTrialUntil = until;
                NSUInteger logged = [service scan];
                NSString *reason = since ? service.guardReason : nil;
                if (!reason && engineSince) {
                    reason = service.engineGuardReason;
                }
                if (reason) {
                    NSError *error = nil;
                    if (BurrowTurnTweaksOff(reason, &error)) {
                        os_log_error(OS_LOG_DEFAULT, "burrowd: turned every tweak off: %{public}@", reason);
                        // SpringBoard comes back from a crash in about a
                        // second, before its report is written, so the one
                        // running now loaded its tweaks. Restarted, it comes
                        // back without them.
                        if (BurrowAskToQuit(BurrowSpringBoardPath, [NSDate date]).count) {
                            os_log(OS_LOG_DEFAULT, "burrowd: restarted SpringBoard without tweaks");
                        }
                    } else {
                        os_log_error(OS_LOG_DEFAULT, "burrowd: cannot turn the tweaks off (%{public}@): %{public}@",
                                     reason, error.localizedDescription);
                    }
                    [service resetGuard];
                    [service resetEngineGuard];
                }
                // A Safe Mode button or killall -SEGV SpringBoard that the
                // loader's handler missed: SpringBoard came back from the
                // signal with its tweaks before the report was written, so
                // it starts again, in safe mode. When the file is there, the
                // handler made it and SpringBoard is in safe mode already.
                NSString *why = service.springBoardSafeModeRequest;
                if (why) {
                    [service resetSpringBoardSafeModeRequest];
                }
                if (why && BurrowSpringBoardSafeMode(BurrowSpringBoardSafeModePath)) {
                    os_log(OS_LOG_DEFAULT, "burrowd: %{public}@; SpringBoard is in safe mode already", why);
                } else if (why) {
                    NSError *error = nil;
                    if (BurrowEnterSpringBoardSafeMode(BurrowSpringBoardSafeModePath, BurrowSpringBoardPath, why,
                                                       &error)) {
                        os_log(OS_LOG_DEFAULT, "burrowd: %{public}@; SpringBoard restarts in safe mode", why);
                    } else {
                        os_log_error(OS_LOG_DEFAULT, "burrowd: cannot start SpringBoard's safe mode: %{public}@",
                                     error.localizedDescription);
                    }
                }
                if (logged) {
                    os_log(OS_LOG_DEFAULT, "burrowd: logged %lu crashes", (unsigned long)logged);
                }
                NSMutableDictionary *statistics = [service.statistics mutableCopy];
                statistics[@"LastScan"] = [NSDate date];
                NSData *data = [NSPropertyListSerialization dataWithPropertyList:statistics
                                                                          format:NSPropertyListXMLFormat_v1_0
                                                                         options:0
                                                                           error:NULL];
                [data writeToFile:BurrowDaemonStatisticsPath() atomically:YES];
            }
        };
        __block BOOL pending = NO;
        void (^soon)(void) = ^{
            if (pending) {
                return;
            }
            pending = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, SettleSeconds * NSEC_PER_SEC), queue, ^{
                pending = NO;
                scan();
            });
        };

        NSMutableArray *sources = [NSMutableArray array];
        for (NSString *directory in paths.reportDirectories) {
            int fd = open(directory.fileSystemRepresentation, O_EVTONLY | O_CLOEXEC);
            if (fd < 0) {
                continue;
            }
            dispatch_source_t source =
                dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd, DISPATCH_VNODE_WRITE, queue);
            dispatch_source_set_event_handler(source, soon);
            dispatch_source_set_cancel_handler(source, ^{
                close(fd);
            });
            dispatch_resume(source);
            [sources addObject:source];
        }
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, RescanSeconds * NSEC_PER_SEC),
                                  RescanSeconds * NSEC_PER_SEC, 10 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, scan);
        dispatch_resume(timer);

        int safeModeToken;
        notify_register_dispatch(SafeModeNotification, &safeModeToken, queue, ^(int token) {
            (void)token;
            ShowSpringBoardSafeModeAlert(queue);
        });

        dispatch_async(queue, scan);
        // SpringBoard may have started in safe mode before burrowd, as it
        // can after a userspace reboot, when the jailbreak starts its
        // daemons after SpringBoard: its notification then came before
        // anyone listened.
        dispatch_async(queue, ^{
            if (BurrowSpringBoardStartedInSafeMode(BurrowSpringBoardSafeModePath,
                                                   BurrowNewestProcessStartDate(@"SpringBoard"))) {
                os_log(OS_LOG_DEFAULT, "burrowd: SpringBoard started in safe mode before burrowd");
                ShowSpringBoardSafeModeAlert(queue);
            }
        });
        dispatch_main();
    }
}
