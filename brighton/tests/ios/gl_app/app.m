// a UIKit application for ios 3.1 that draws bands with ES2 into a CAEAGLLayer and presents every half second
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES2/gl.h>
#include <stdio.h>

@interface GLView : UIView {
    EAGLContext *context;
    GLuint framebuffer, renderbuffer;
    int frame;
}
- (void)draw;
@end

@implementation GLView
+ (Class)layerClass { return [CAEAGLLayer class]; }

- (id)initWithFrame:(CGRect)rect {
    self = [super initWithFrame:rect];
    if (!self) return nil;
    CAEAGLLayer *layer = (CAEAGLLayer *)self.layer;
    layer.opaque = YES;
    layer.drawableProperties = [NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithBool:NO], kEAGLDrawablePropertyRetainedBacking, kEAGLColorFormatRGBA8, kEAGLDrawablePropertyColorFormat, nil];
    context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
    printf("glapp context=%p\n", context);
    [EAGLContext setCurrentContext:context];
    glGenFramebuffers(1, &framebuffer);
    glGenRenderbuffers(1, &renderbuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
    BOOL storage = [context renderbufferStorage:GL_RENDERBUFFER fromDrawable:layer];
    printf("glapp renderbufferStorage=%d\n", storage);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, renderbuffer);
    fflush(stdout);
    [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(draw) userInfo:nil repeats:YES];
    return self;
}

- (void)draw {
    [EAGLContext setCurrentContext:context];
    GLint width = 0, height = 0;
    glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &width);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &height);
    glViewport(0, 0, width, height);
    glEnable(GL_SCISSOR_TEST);
    const float bands[4][3] = {{1, 0, 0}, {0, 1, 0}, {0, 0, 1}, {1, 1, 0}};
    for (int i = 0; i < 4; i++) {
        const int band = (i + frame) % 4;
        glScissor(0, i * height / 4, width, height / 4);
        glClearColor(bands[band][0], bands[band][1], bands[band][2], 1);
        glClear(GL_COLOR_BUFFER_BIT);
    }
    glDisable(GL_SCISSOR_TEST);
    BOOL presented = [context presentRenderbuffer:GL_RENDERBUFFER];
    if (frame < 3) { printf("glapp frame %d %dx%d presented=%d\n", frame, width, height, presented); fflush(stdout); }
    frame++;
}
@end

@interface AppDelegate : NSObject <UIApplicationDelegate> {
    UIWindow *window;
}
@end

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(UIApplication *)application {
    printf("glapp launched\n");
    fflush(stdout);
    window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    window.backgroundColor = [UIColor blackColor];
    GLView *view = [[GLView alloc] initWithFrame:CGRectMake(0, 20, 320, 460)];
    [window addSubview:view];
    [window makeKeyAndVisible];
}
@end

int main(int argc, char *argv[]) {
    /* the log goes to /var/tmp, which the mobile user can write */
    freopen("/var/tmp/brighton-glapp.log", "w", stdout);
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    int result = UIApplicationMain(argc, argv, nil, @"AppDelegate");
    [pool release];
    return result;
}
