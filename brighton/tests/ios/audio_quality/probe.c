#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
static int finished;
static void completed(SystemSoundID sound, void *context) {
    (void)sound; (void)context;
    finished = 1;
}
int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    CFURLRef url = CFURLCreateWithFileSystemPath(NULL, CFSTR("/usr/libexec/brighton-audio-quality.caf"), kCFURLPOSIXPathStyle, false);
    if (!url) return 1;
    SystemSoundID sound = 0;
    OSStatus result = AudioServicesCreateSystemSoundID(url, &sound);
    printf("tone create=%d rate=44100 left=1000 right=500\n", (int)result);
    if (!result) result = AudioServicesAddSystemSoundCompletion(sound, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode, completed, NULL);
    printf("start=%d\n", (int)result);
    if (!result) {
        AudioServicesPlaySystemSound(sound);
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 30;
        while (!finished && CFAbsoluteTimeGetCurrent() < deadline)
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
        AudioServicesRemoveSystemSoundCompletion(sound);
        AudioServicesDisposeSystemSoundID(sound);
    }
    printf("completed=%d\n", finished);
    CFRelease(url);
    return !result && finished ? 0 : 1;
}
