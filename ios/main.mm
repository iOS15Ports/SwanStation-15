// SwanStation-15: minimal iOS frontend for the SwanStation libretro core.
// Deployment target iOS 15.2: the newest unguarded APIs are UTType /
// UIDocumentPickerViewController content types (iOS 14); Metal/CAMetalLayer,
// GameController and AudioQueue are far older, and CADisplayLink
// preferredFrameRateRange (iOS 15) is @available-guarded below.
// Native Metal presentation (RETRO_HW_CONTEXT_METAL), software fallback,
// touch pad + MFi controller, AudioQueue output, document import.
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <AudioToolbox/AudioToolbox.h>
#import <GameController/GameController.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <string.h>
#include <stdarg.h>
#include "../dep/libretro-common/include/libretro.h"
#include "../dep/libretro-common/include/libretro_metal.h"

extern "C" {
void retro_init(void); void retro_deinit(void);
unsigned retro_api_version(void);
void retro_set_environment(retro_environment_t);
void retro_set_video_refresh(retro_video_refresh_t);
void retro_set_audio_sample(retro_audio_sample_t);
void retro_set_audio_sample_batch(retro_audio_sample_batch_t);
void retro_set_input_poll(retro_input_poll_t);
void retro_set_input_state(retro_input_state_t);
void retro_set_controller_port_device(unsigned, unsigned);
bool retro_load_game(const struct retro_game_info *);
void retro_unload_game(void);
void retro_run(void);
void retro_get_system_av_info(struct retro_system_av_info *);
}

static NSString *DocsDir(void) {
  return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

// ---------- audio ----------
static AudioQueueRef g_queue;
static const int kAudioBuffers = 4, kAudioFrames = 1024;
static int16_t g_audioRing[44100 * 2 * 2];
static volatile int g_audioHead, g_audioTail;
static void AudioCallback(void *, AudioQueueRef q, AudioQueueBufferRef buf) {
  int16_t *out = (int16_t *)buf->mAudioData;
  int frames = kAudioFrames;
  for (int i = 0; i < frames * 2; i++) {
    if (g_audioTail != g_audioHead) { out[i] = g_audioRing[g_audioTail]; g_audioTail = (g_audioTail + 1) % (44100 * 4); }
    else out[i] = 0;
  }
  buf->mAudioDataByteSize = frames * 4;
  AudioQueueEnqueueBuffer(q, buf, 0, NULL);
}
static void AudioStart(double rate) {
  if (g_queue) return;
  AudioStreamBasicDescription fmt = {};
  fmt.mSampleRate = rate > 0 ? rate : 44100;
  fmt.mFormatID = kAudioFormatLinearPCM;
  fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
  fmt.mChannelsPerFrame = 2; fmt.mBitsPerChannel = 16;
  fmt.mBytesPerFrame = 4; fmt.mFramesPerPacket = 1; fmt.mBytesPerPacket = 4;
  if (AudioQueueNewOutput(&fmt, AudioCallback, NULL, NULL, NULL, 0, &g_queue) != noErr) return;
  for (int i = 0; i < kAudioBuffers; i++) {
    AudioQueueBufferRef buf;
    AudioQueueAllocateBuffer(g_queue, kAudioFrames * 4, &buf);
    AudioCallback(NULL, g_queue, buf);
  }
  AudioQueueStart(g_queue, NULL);
}
static size_t AudioBatch(const int16_t *data, size_t frames) {
  for (size_t i = 0; i < frames * 2; i++) {
    int next = (g_audioHead + 1) % (44100 * 4);
    if (next == g_audioTail) break;
    g_audioRing[g_audioHead] = data[i]; g_audioHead = next;
  }
  return frames;
}
static void AudioSample(int16_t l, int16_t r) { int16_t d[2] = {l, r}; AudioBatch(d, 1); }

// ---------- input ----------
static uint16_t g_buttons;
static int16_t g_axis[4];
static void InputPoll(void) {
  GCController *c = GCController.controllers.firstObject;
  if (!c || !c.extendedGamepad) return;
  GCExtendedGamepad *p = c.extendedGamepad;
  uint16_t b = g_buttons & 0; // touch bits merged by caller via g_touch
  extern uint16_t g_touch;
  b |= g_touch;
  if (p.buttonA.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_B;       // PS cross
  if (p.buttonB.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_A;       // PS circle
  if (p.buttonX.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_Y;       // PS square
  if (p.buttonY.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_X;       // PS triangle
  if (p.dpad.up.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_UP;
  if (p.dpad.down.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_DOWN;
  if (p.dpad.left.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_LEFT;
  if (p.dpad.right.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_RIGHT;
  if (p.leftShoulder.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_L;
  if (p.rightShoulder.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_R;
  if (p.leftTrigger.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_L2;
  if (p.rightTrigger.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_R2;
  if (p.buttonMenu.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_START;
  if (p.buttonOptions.pressed) b |= 1 << RETRO_DEVICE_ID_JOYPAD_SELECT;
  g_buttons = b;
  g_axis[0] = (int16_t)(p.leftThumbstick.xAxis.value * 32767);
  g_axis[1] = (int16_t)(-p.leftThumbstick.yAxis.value * 32767);
  g_axis[2] = (int16_t)(p.rightThumbstick.xAxis.value * 32767);
  g_axis[3] = (int16_t)(-p.rightThumbstick.yAxis.value * 32767);
}
uint16_t g_touch;
static int16_t InputState(unsigned port, unsigned device, unsigned index, unsigned id) {
  if (port != 0) return 0;
  if (device == RETRO_DEVICE_ANALOG) {
    if (index == RETRO_DEVICE_INDEX_ANALOG_LEFT) return g_axis[id == RETRO_DEVICE_ID_ANALOG_Y ? 1 : 0];
    if (index == RETRO_DEVICE_INDEX_ANALOG_RIGHT) return g_axis[id == RETRO_DEVICE_ID_ANALOG_Y ? 3 : 2];
    return 0;
  }
  if (id == RETRO_DEVICE_ID_JOYPAD_MASK) return (int16_t)g_buttons;
  return (g_buttons >> id) & 1;
}

// ---------- metal presentation ----------
@interface MetalView : UIView
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLCommandQueue> queue;
@property (nonatomic, strong) id<MTLTexture> frameTexture;
@property (nonatomic, strong) id<MTLRenderPipelineState> pipeline;
@property (nonatomic, strong) id<MTLSamplerState> sampler;
@property (nonatomic) unsigned frameWidth, frameHeight;
- (void)present;
- (void)uploadPixels:(const void *)data width:(unsigned)w height:(unsigned)h pitch:(size_t)pitch;
@end
@implementation MetalView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (instancetype)initWithFrame:(CGRect)frame {
  if ((self = [super initWithFrame:frame])) {
    self.device = MTLCreateSystemDefaultDevice();
    self.queue = [self.device newCommandQueue];
    CAMetalLayer *layer = (CAMetalLayer *)self.layer;
    layer.device = self.device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
      "struct V { float4 pos [[position]]; float2 uv; };\n"
      "vertex V vmain(uint i [[vertex_id]]) { float2 p = float2((i<<1)&2, i&2); V o; o.pos = float4(p*2-1, 0, 1); o.uv = float2(p.x, 1-p.y); return o; }\n"
      "fragment float4 fmain(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s, in.uv); }";
    NSError *err = nil;
    id<MTLLibrary> lib = [self.device newLibraryWithSource:src options:nil error:&err];
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"vmain"];
    desc.fragmentFunction = [lib newFunctionWithName:@"fmain"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    self.pipeline = [self.device newRenderPipelineStateWithDescriptor:desc error:&err];
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
    self.sampler = [self.device newSamplerStateWithDescriptor:sd];
    self.backgroundColor = UIColor.blackColor;
  }
  return self;
}
- (void)layoutSubviews {
  [super layoutSubviews];
  CAMetalLayer *layer = (CAMetalLayer *)self.layer;
  CGFloat scale = self.window.screen.scale ?: 2;
  layer.drawableSize = CGSizeMake(self.bounds.size.width * scale, self.bounds.size.height * scale);
}
- (void)uploadPixels:(const void *)data width:(unsigned)w height:(unsigned)h pitch:(size_t)pitch {
  if (!self.frameTexture || self.frameTexture.width != w || self.frameTexture.height != h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    self.frameTexture = [self.device newTextureWithDescriptor:d];
  }
  [self.frameTexture replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:data bytesPerRow:pitch];
  self.frameWidth = w; self.frameHeight = h;
}
- (void)present {
  if (!self.frameTexture || !self.pipeline) return;
  CAMetalLayer *layer = (CAMetalLayer *)self.layer;
  id<CAMetalDrawable> drawable = [layer nextDrawable];
  if (!drawable) return;
  id<MTLCommandBuffer> cmd = [self.queue commandBuffer];
  MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = drawable.texture;
  pass.colorAttachments[0].loadAction = MTLLoadActionClear;
  pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:pass];
  [enc setRenderPipelineState:self.pipeline];
  // aspect-fit viewport
  CGSize ds = layer.drawableSize;
  double srcAspect = self.frameHeight ? (double)self.frameWidth / self.frameHeight : 4.0 / 3;
  double dstAspect = ds.width / ds.height;
  MTLViewport vp = {0, 0, ds.width, ds.height, 0, 1};
  if (dstAspect > srcAspect) { vp.width = ds.height * srcAspect; vp.originX = (ds.width - vp.width) / 2; }
  else { vp.height = ds.width / srcAspect; vp.originY = (ds.height - vp.height) / 2; }
  [enc setViewport:vp];
  [enc setFragmentTexture:self.frameTexture atIndex:0];
  [enc setFragmentSamplerState:self.sampler atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
  [cmd presentDrawable:drawable];
  [cmd commit];
}
@end

static MetalView *g_metalView;
static struct retro_hw_render_callback g_hwCallback;
static struct retro_hw_render_interface_metal g_metalIface;
static unsigned g_syncIndex;
static void SetTexture(void *, void *texture) {
  g_metalView.frameTexture = (__bridge id<MTLTexture>)texture;
}
static unsigned GetSyncIndex(void *) { return g_syncIndex; }
static unsigned GetSyncMask(void *) { return 0x7; }
static void WaitSync(void *) {}

static void LogPrintf(enum retro_log_level level, const char *fmt, ...) {
  va_list ap; va_start(ap, fmt);
  NSLogv([NSString stringWithUTF8String:fmt], ap);
  va_end(ap);
}

static bool Environment(unsigned cmd, void *data) {
  switch (cmd) {
    case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
    case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
    case RETRO_ENVIRONMENT_GET_CORE_ASSETS_DIRECTORY: {
      static char path[1024];
      strlcpy(path, DocsDir().UTF8String, sizeof(path));
      *(const char **)data = path;
      return true;
    }
    case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT: return true;
    case RETRO_ENVIRONMENT_GET_PREFERRED_HW_RENDER:
      *(unsigned *)data = RETRO_HW_CONTEXT_METAL; return true;
    case RETRO_ENVIRONMENT_SET_HW_RENDER: {
      struct retro_hw_render_callback *cb = (struct retro_hw_render_callback *)data;
      if (cb->context_type != RETRO_HW_CONTEXT_METAL) return false;
      g_hwCallback = *cb;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_HW_RENDER_INTERFACE: {
      memset(&g_metalIface, 0, sizeof(g_metalIface));
      g_metalIface.interface_type = RETRO_HW_RENDER_INTERFACE_METAL;
      g_metalIface.interface_version = RETRO_HW_RENDER_INTERFACE_METAL_VERSION;
      g_metalIface.handle = NULL;
      g_metalIface.device = (__bridge void *)g_metalView.device;
      g_metalIface.command_queue = (__bridge void *)g_metalView.queue;
      g_metalIface.set_texture = SetTexture;
      g_metalIface.get_sync_index = GetSyncIndex;
      g_metalIface.get_sync_index_mask = GetSyncMask;
      g_metalIface.wait_sync_index = WaitSync;
      *(struct retro_hw_render_interface **)data = (struct retro_hw_render_interface *)&g_metalIface;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_VARIABLE: {
      struct retro_variable *var = (struct retro_variable *)data;
      if (strcmp(var->key, "swanstation_GPU_Renderer") == 0) { var->value = "Metal"; return true; }
      var->value = NULL; return false;
    }
    case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE: *(bool *)data = false; return true;
    case RETRO_ENVIRONMENT_GET_LOG_INTERFACE:
      ((struct retro_log_callback *)data)->log = LogPrintf; return true;
    case RETRO_ENVIRONMENT_GET_LANGUAGE: *(unsigned *)data = RETRO_LANGUAGE_ENGLISH; return true;
    case RETRO_ENVIRONMENT_GET_INPUT_BITMASKS: return true;
    case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION: *(unsigned *)data = 2; return true;
    case RETRO_ENVIRONMENT_GET_MESSAGE_INTERFACE_VERSION: *(unsigned *)data = 1; return true;
    case RETRO_ENVIRONMENT_GET_DISK_CONTROL_INTERFACE_VERSION: *(unsigned *)data = 1; return true;
    case RETRO_ENVIRONMENT_GET_AUDIO_VIDEO_ENABLE: *(int *)data = 3; return true;
    case RETRO_ENVIRONMENT_SET_GEOMETRY:
    case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO: return true;
    default: return false;
  }
}

static void VideoRefresh(const void *data, unsigned width, unsigned height, size_t pitch) {
  if (!data) { [g_metalView present]; return; }
  if (data == RETRO_HW_FRAME_BUFFER_VALID) {
    g_metalView.frameWidth = width; g_metalView.frameHeight = height;
    [g_metalView present];
    g_syncIndex = (g_syncIndex + 1) % 3;
    return;
  }
  [g_metalView uploadPixels:data width:width height:height pitch:pitch];
  [g_metalView present];
}

// ---------- UI ----------
@interface GameViewController : UIViewController
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic) BOOL running;
- (void)startGame:(NSString *)path;
@end
@implementation GameViewController
- (void)viewDidLoad {
  [super viewDidLoad];
  g_metalView = [[MetalView alloc] initWithFrame:self.view.bounds];
  g_metalView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [self.view addSubview:g_metalView];
  [self addPad];
  UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
  [back setTitle:@"✕" forState:UIControlStateNormal];
  back.frame = CGRectMake(16, 44, 44, 44);
  [back addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
  [self.view addSubview:back];
}
- (void)addButton:(NSString *)title bit:(int)bit x:(CGFloat)x y:(CGFloat)y {
  UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
  [b setTitle:title forState:UIControlStateNormal];
  b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.18];
  b.layer.cornerRadius = 28;
  b.tag = bit;
  CGFloat w = self.view.bounds.size.width, h = self.view.bounds.size.height;
  b.frame = CGRectMake(x < 0 ? w + x : x, y < 0 ? h + y : y, 56, 56);
  b.autoresizingMask = (x < 0 ? UIViewAutoresizingFlexibleLeftMargin : UIViewAutoresizingFlexibleRightMargin) |
                       (y < 0 ? UIViewAutoresizingFlexibleTopMargin : UIViewAutoresizingFlexibleBottomMargin);
  [b addTarget:self action:@selector(padDown:) forControlEvents:UIControlEventTouchDown];
  [b addTarget:self action:@selector(padUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
  [self.view addSubview:b];
}
- (void)addPad {
  [self addButton:@"↑" bit:RETRO_DEVICE_ID_JOYPAD_UP x:76 y:-196];
  [self addButton:@"↓" bit:RETRO_DEVICE_ID_JOYPAD_DOWN x:76 y:-84];
  [self addButton:@"←" bit:RETRO_DEVICE_ID_JOYPAD_LEFT x:20 y:-140];
  [self addButton:@"→" bit:RETRO_DEVICE_ID_JOYPAD_RIGHT x:132 y:-140];
  [self addButton:@"△" bit:RETRO_DEVICE_ID_JOYPAD_X x:-132 y:-196];
  [self addButton:@"✕" bit:RETRO_DEVICE_ID_JOYPAD_B x:-132 y:-84];
  [self addButton:@"□" bit:RETRO_DEVICE_ID_JOYPAD_Y x:-188 y:-140];
  [self addButton:@"○" bit:RETRO_DEVICE_ID_JOYPAD_A x:-76 y:-140];
  [self addButton:@"L1" bit:RETRO_DEVICE_ID_JOYPAD_L x:20 y:44];
  [self addButton:@"R1" bit:RETRO_DEVICE_ID_JOYPAD_R x:-76 y:44];
  [self addButton:@"L2" bit:RETRO_DEVICE_ID_JOYPAD_L2 x:84 y:44];
  [self addButton:@"R2" bit:RETRO_DEVICE_ID_JOYPAD_R2 x:-140 y:44];
  [self addButton:@"▶" bit:RETRO_DEVICE_ID_JOYPAD_START x:-188 y:-64];
  [self addButton:@"≡" bit:RETRO_DEVICE_ID_JOYPAD_SELECT x:188 y:-64];
}
- (void)padDown:(UIButton *)b { g_touch |= 1 << b.tag; g_buttons |= 1 << b.tag; }
- (void)padUp:(UIButton *)b { g_touch &= ~(1 << b.tag); g_buttons &= ~(1 << b.tag); }
- (void)startGame:(NSString *)path {
  retro_set_environment(Environment);
  retro_set_video_refresh(VideoRefresh);
  retro_set_audio_sample(AudioSample);
  retro_set_audio_sample_batch(AudioBatch);
  retro_set_input_poll(InputPoll);
  retro_set_input_state(InputState);
  retro_init();
  struct retro_game_info info = {};
  info.path = path.UTF8String;
  if (!retro_load_game(&info)) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"加载失败" message:path.lastPathComponent preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *) { [self close]; }]];
    [self presentViewController:a animated:YES completion:nil];
    return;
  }
  retro_set_controller_port_device(0, RETRO_DEVICE_JOYPAD);
  if (g_hwCallback.context_reset) g_hwCallback.context_reset();
  struct retro_system_av_info av = {};
  retro_get_system_av_info(&av);
  AudioStart(av.timing.sample_rate);
  self.running = YES;
  self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(frame)];
  if (@available(iOS 15.0, *)) self.link.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
  [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)frame { if (self.running) retro_run(); }
- (void)close {
  self.running = NO;
  [self.link invalidate];
  retro_unload_game();
  retro_deinit();
  [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface LibraryViewController : UITableViewController <UIDocumentPickerDelegate>
@property (nonatomic, strong) NSArray<NSString *> *games;
@end
@implementation LibraryViewController
- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = @"SwanStation-15";
  self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(importGame)];
  [self reload];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self reload]; }
- (void)reload {
  NSArray *exts = @[@"iso", @"bin", @"cue", @"chd", @"pbp", @"exe", @"m3u"];
  NSMutableArray *found = [NSMutableArray array];
  for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:DocsDir() error:nil])
    if ([exts containsObject:f.pathExtension.lowercaseString]) [found addObject:f];
  self.games = [found sortedArrayUsingSelector:@selector(localizedCompare:)];
  [self.tableView reloadData];
}
- (void)importGame {
  UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
  picker.delegate = self;
  picker.allowsMultipleSelection = YES;
  [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  for (NSURL *url in urls) {
    NSString *dst = [DocsDir() stringByAppendingPathComponent:url.lastPathComponent];
    [NSFileManager.defaultManager removeItemAtPath:dst error:nil];
    [NSFileManager.defaultManager copyItemAtURL:url toURL:[NSURL fileURLWithPath:dst] error:nil];
  }
  [self reload];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  return MAX((NSInteger)self.games.count, 1);
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"g"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"g"];
  if (self.games.count == 0) {
    cell.textLabel.text = @"点右上角 + 导入 PS1 游戏";
    cell.detailTextLabel.text = @"ISO / BIN+CUE / CHD / PBP，BIOS 可选放 Documents";
  } else {
    cell.textLabel.text = self.games[indexPath.row];
    cell.detailTextLabel.text = @"PS1 · Metal";
  }
  return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  if (self.games.count == 0) return;
  GameViewController *game = [GameViewController new];
  game.modalPresentationStyle = UIModalPresentationFullScreen;
  NSString *path = [DocsDir() stringByAppendingPathComponent:self.games[indexPath.row]];
  [self presentViewController:game animated:YES completion:^{ [game startGame:path]; }];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
  self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
  self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:[LibraryViewController new]];
  [self.window makeKeyAndVisible];
  return YES;
}
@end

int main(int argc, char *argv[]) {
  @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class)); }
}
