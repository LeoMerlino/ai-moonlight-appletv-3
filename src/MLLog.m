#import "MLLog.h"
#include <stdio.h>
#include <time.h>
#include <sys/time.h>

void ml_log(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[MLTest] %@", msg);

    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tm;
    localtime_r(&tv.tv_sec, &tm);
    FILE *f = fopen("/var/mobile/Media/ml_log.txt", "a");
    if (!f) {
        [msg release];
        return;
    }
    fprintf(f, "%02d:%02d:%02d.%03d %s\n", tm.tm_hour, tm.tm_min, tm.tm_sec,
            (int)(tv.tv_usec / 1000), msg.UTF8String);
    fclose(f);
    [msg release];
}
