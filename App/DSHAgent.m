//
//  DSHAgent.m
//  DSHPet 安裝器
//

#import "DSHAgent.h"

#import <UIKit/UIKit.h>
#import <Vision/Vision.h>
#import <math.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <string.h>
#import <errno.h>

static const NSInteger kDSHAgentMaxSteps = 12;
static const NSUInteger kDSHAgentHistoryLimit = 12;
static const NSTimeInterval kDSHAgentRequestTimeout = 200.0;

// Agent 的設定檔與「對話」分開存，兩邊可以各用各的位址、模型與 Key。
static NSString *const kDSHAgentConfigFile = @"/var/mobile/Documents/DSHPet-agent.conf";
static NSString *const kDSHAgentKeyFile = @"/var/mobile/Documents/DSHPet-agent.key";
static NSString *const kDSHAgentDefaultBaseURL = @"https://api.deepseek.com";
static NSString *const kDSHAgentDefaultModel = @"deepseek-chat";

@implementation DSHAgentEvent
@end

@implementation DSHAgentConfig
@end

#pragma mark - ZXTouch（127.0.0.1:6000）原始 socket

static int DSHZXOpen(NSError **error) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (error) *error = [NSError errorWithDomain:@"DSHZX" code:errno
            userInfo:@{NSLocalizedDescriptionKey: @"無法建立 socket"}];
        return -1;
    }
    struct timeval tv;
    tv.tv_sec = 5;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(6000);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        int e = errno;
        close(fd);
        if (error) *error = [NSError errorWithDomain:@"DSHZX" code:e
            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"連不上 ZXTouch（127.0.0.1:6000，errno=%d）", e]}];
        return -1;
    }
    return fd;
}

static BOOL DSHZXSendData(int fd, NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSUInteger left = data.length;
    while (left > 0) {
        ssize_t n = send(fd, bytes, left, 0);
        if (n <= 0) return NO;
        bytes += n;
        left -= (NSUInteger)n;
    }
    return YES;
}

static BOOL DSHZXSendString(int fd, NSString *s) {
    NSData *data = [s dataUsingEncoding:NSUTF8StringEncoding];
    return data ? DSHZXSendData(fd, data) : NO;
}

static NSData * _Nullable DSHZXReadLine(int fd) {
    NSMutableData *line = [NSMutableData data];
    uint8_t c = 0;
    BOOL prevCR = NO;
    for (;;) {
        ssize_t n = recv(fd, &c, 1, 0);
        if (n <= 0) return nil;
        if (c == '\n' && prevCR) {
            line.length = line.length - 1;
            return line;
        }
        [line appendBytes:&c length:1];
        prevCR = (c == '\r');
        if (line.length > 65536) return nil;
    }
}

static NSData * _Nullable DSHZXReadExact(int fd, NSUInteger count) {
    NSMutableData *out = [NSMutableData dataWithLength:0];
    uint8_t buf[65536];
    while (out.length < count) {
        NSUInteger want = MIN(count - out.length, sizeof(buf));
        ssize_t n = recv(fd, buf, want, 0);
        if (n <= 0) return nil;
        [out appendBytes:buf length:(NSUInteger)n];
    }
    return out;
}

#pragma mark - 參數小工具

static double DSHArgNumber(NSDictionary *args, NSString *key) {
    id v = args[key];
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v doubleValue];
    return NAN;
}

static NSString * _Nullable DSHArgString(NSDictionary *args, NSString *key) {
    id v = args[key];
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

#pragma mark - DSHAgent

@interface DSHAgent ()
@property (nonatomic, readwrite) BOOL running;
@property (nonatomic, copy) void (^onEventBlock)(DSHAgentEvent *event);
@property (nonatomic, copy) void (^completionBlock)(NSString *reply, NSString *error);
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *history;
@property (nonatomic, strong) NSURLSessionDataTask *currentTask;
@property (nonatomic) BOOL stopRequested;
+ (NSString *)configPath;
+ (NSString *)keyPath;
+ (NSMutableDictionary *)loadConfig;
+ (void)saveConfig:(NSDictionary *)config;
+ (NSString *)stringForKey:(NSString *)key fallback:(NSString *)fallback;
+ (void)setString:(NSString *)value forKey:(NSString *)key;
+ (NSString *)trimTrailingSlash:(NSString *)s;
@end

@implementation DSHAgent

@synthesize running = _running;

+ (instancetype)sharedAgent {
    static DSHAgent *agent;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        agent = [DSHAgent new];
        agent.history = [NSMutableArray array];
    });
    return agent;
}

#pragma mark - Agent 自己的 API 設定

+ (NSString *)configPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [kDSHAgentConfigFile stringByDeletingLastPathComponent];
    if (![fm fileExistsAtPath:dir]) {
        dir = NSTemporaryDirectory();
        return [dir stringByAppendingPathComponent:@"DSHPet-agent.conf"];
    }
    return kDSHAgentConfigFile;
}

+ (NSString *)keyPath {
    NSString *dir = [[self configPath] stringByDeletingLastPathComponent];
    return [dir stringByAppendingPathComponent:@"DSHPet-agent.key"];
}

+ (NSMutableDictionary *)loadConfig {
    NSData *data = [NSData dataWithContentsOfFile:[self configPath]];
    if (data.length) {
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if ([obj isKindOfClass:[NSDictionary class]]) return [obj mutableCopy];
    }
    return [NSMutableDictionary dictionary];
}

+ (void)saveConfig:(NSDictionary *)config {
    NSData *data = [NSJSONSerialization dataWithJSONObject:config options:0 error:NULL];
    if (!data) return;
    [data writeToFile:[self configPath] atomically:YES];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0600}
                                     ofItemAtPath:[self configPath]
                                            error:NULL];
}

+ (NSString *)stringForKey:(NSString *)key fallback:(NSString *)fallback {
    id v = [self loadConfig][key];
    if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    return fallback;
}

+ (void)setString:(NSString *)value forKey:(NSString *)key {
    NSMutableDictionary *cfg = [self loadConfig];
    if (value.length) cfg[key] = value;
    else [cfg removeObjectForKey:key];
    [self saveConfig:cfg];
}

+ (NSString *)trimTrailingSlash:(NSString *)s {
    NSMutableString *m = [s mutableCopy] ?: [NSMutableString string];
    while ([m hasSuffix:@"/"]) [m deleteCharactersInRange:NSMakeRange(m.length - 1, 1)];
    return [m copy];
}

+ (NSString *)baseURLString {
    return [self stringForKey:@"baseURL" fallback:kDSHAgentDefaultBaseURL];
}

+ (void)setBaseURLString:(NSString *)value {
    [self setString:[self trimTrailingSlash:value] forKey:@"baseURL"];
}

+ (NSString *)modelName {
    return [self stringForKey:@"model" fallback:kDSHAgentDefaultModel];
}

+ (void)setModelName:(NSString *)value {
    [self setString:value forKey:@"model"];
}

+ (nullable NSString *)apiKey {
    NSString *path = [self keyPath];
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : nil;
}

+ (void)setAPIKey:(nullable NSString *)value {
    NSString *path = [self keyPath];
    NSString *trimmed = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        return;
    }
    [trimmed writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0600}
                                     ofItemAtPath:path
                                            error:NULL];
}

+ (BOOL)hasAPIKey {
    return [self apiKey] != nil;
}

+ (NSString *)endpointString {
    return [[self baseURLString] stringByAppendingString:@"/chat/completions"];
}

+ (BOOL)apiReady {
    return [self hasAPIKey] && [self baseURLString].length > 0 && [self modelName].length > 0;
}

+ (void)resetConfig {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:[self configPath] error:NULL];
    [fm removeItemAtPath:[self keyPath] error:NULL];
}

+ (NSString *)apiStatusText {
    if (![self apiReady]) {
        return [self hasAPIKey] ? @"Agent 的 API 配置不完整（缺位址或模型名）"
                                : @"還沒有 Agent 的 API Key：點右上角齒輪進「Agent 設定」填好";
    }
    return [NSString stringWithFormat:@"%@ · %@", [self modelName], [self baseURLString]];
}

- (BOOL)isRunning {
    @synchronized (self) { return _running; }
}

- (void)setRunning:(BOOL)running {
    @synchronized (self) { _running = running; }
}

- (void)resetHistory {
    @synchronized (self) { [self.history removeAllObjects]; }
}

- (void)stop {
    @synchronized (self) {
        self.stopRequested = YES;
        [self.currentTask cancel];
    }
}

#pragma mark - 工具定義

+ (NSArray<NSDictionary *> *)toolDefinitions {
    NSDictionary *emptyProps = @{@"type": @"object", @"properties": @{}, @"required": @[]};
    return @[
        @{
            @"type": @"function",
            @"function": @{
                @"name": @"screenshot",
                @"description": @"截取手機目前畫面，並以 OCR 回傳畫面中文字（每行附該文字中心點的物理像素座標 [x,y]）與截圖尺寸。",
                @"parameters": emptyProps,
            },
        },
        @{
            @"type": @"function",
            @"function": @{
                @"name": @"screen_size",
                @"description": @"取得螢幕的物理像素尺寸。",
                @"parameters": emptyProps,
            },
        },
        @{
            @"type": @"function",
            @"function": @{
                @"name": @"tap",
                @"description": @"在指定物理像素座標點按一次。座標為原點在左上角的物理像素，例如 1242x2688 的螢幕。",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{
                        @"x": @{@"type": @"number", @"description": @"水平物理像素座標"},
                        @"y": @{@"type": @"number", @"description": @"垂直物理像素座標"},
                    },
                    @"required": @[@"x", @"y"],
                },
            },
        },
        @{
            @"type": @"function",
            @"function": @{
                @"name": @"swipe",
                @"description": @"從 (x1,y1) 滑動到 (x2,y2)。座標為物理像素。",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{
                        @"x1": @{@"type": @"number", @"description": @"起點 x"},
                        @"y1": @{@"type": @"number", @"description": @"起點 y"},
                        @"x2": @{@"type": @"number", @"description": @"終點 x"},
                        @"y2": @{@"type": @"number", @"description": @"終點 y"},
                    },
                    @"required": @[@"x1", @"y1", @"x2", @"y2"],
                },
            },
        },
        @{
            @"type": @"function",
            @"function": @{
                @"name": @"launch_app",
                @"description": @"以 bundle id 啟動 App；com.apple.springboard 可回到主畫面。",
                @"parameters": @{
                    @"type": @"object",
                    @"properties": @{
                        @"bundle_id": @{@"type": @"string", @"description": @"App 的 bundle identifier，例如 com.apple.Preferences"},
                    },
                    @"required": @[@"bundle_id"],
                },
            },
        },
    ];
}

+ (NSString *)systemPrompt {
    return @"你是一個內嵌在越獄 iPhone 的 AI Agent「DSH Agent」，可以透過工具真正操作這台手機。\n"
           @"座標一律使用截圖的物理像素，原點在左上角（這台手機是 1242x2688）。\n"
           @"可用工具：\n"
           @"- screenshot：截圖並以 OCR 回傳畫面文字與每行文字的中心座標\n"
           @"- screen_size：取得螢幕物理像素尺寸\n"
           @"- tap：點按座標\n"
           @"- swipe：從 (x1,y1) 滑動到 (x2,y2)\n"
           @"- launch_app：用 bundle id 啟動 App；com.apple.springboard 回主畫面\n"
           @"規則：\n"
           @"1. 動手前先用 screenshot 確認目前畫面，看到文字再決定點哪裡。\n"
           @"2. 每次 tap 或 swipe 之後，都用 screenshot 確認結果。\n"
           @"3. 你沒有 shell 或其他工具，不要假裝執行不存在的動作。\n"
           @"4. 完成或失敗都用繁體中文簡短說明；不要編造沒看到的畫面內容。\n"
           @"常用 bundle id：設定 com.apple.Preferences、Safari com.apple.mobilesafari、照片 com.apple.mobileslideshow、訊息 com.apple.MobileSMS、相機 com.apple.camera。";
}

#pragma mark - 事件與完成

- (void)emit:(DSHAgentEvent *)event {
    void (^cb)(DSHAgentEvent *) = self.onEventBlock;
    if (!cb) return;
    dispatch_async(dispatch_get_main_queue(), ^{ cb(event); });
}

- (void)finishWithReply:(NSString *)reply error:(NSString *)error {
    @synchronized (self) { self.running = NO; self.currentTask = nil; }
    self.onEventBlock = nil;
    void (^done)(NSString *, NSString *) = self.completionBlock;
    self.completionBlock = nil;
    if (self.stopRequested && !error) {
        reply = nil;
        error = @"已停止";
    }
    if (!reply && !error) error = @"任務結束但沒有得到回覆";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (done) done(reply, error);
    });
}

- (void)recordHistoryTask:(NSString *)task reply:(NSString *)reply {
    @synchronized (self) {
        [self.history addObject:@{@"role": @"user", @"content": task}];
        if (reply.length) [self.history addObject:@{@"role": @"assistant", @"content": reply}];
        while (self.history.count > kDSHAgentHistoryLimit) {
            [self.history removeObjectAtIndex:0];
        }
    }
}

#pragma mark - 對外入口

- (void)runTask:(NSString *)task
        onEvent:(void (^)(DSHAgentEvent *event))onEvent
     completion:(void (^)(NSString *reply, NSString *error))completion {
    task = [task stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!task.length) {
        if (completion) completion(nil, @"先輸入要做什麼");
        return;
    }
    if (![DSHAgent apiReady]) {
        if (completion) completion(nil, [DSHAgent apiStatusText]);
        return;
    }
    @synchronized (self) {
        if (self.running) {
            if (completion) completion(nil, @"上一個任務還在執行，先停止它");
            return;
        }
        self.running = YES;
        self.stopRequested = NO;
    }
    self.onEventBlock = onEvent;
    self.completionBlock = completion;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self runLoopForTask:task];
    });
}

- (void)runLoopForTask:(NSString *)task {
    NSMutableArray<NSDictionary *> *messages = [NSMutableArray array];
    [messages addObject:@{@"role": @"system", @"content": [DSHAgent systemPrompt]}];
    @synchronized (self) {
        [messages addObjectsFromArray:self.history];
    }
    [messages addObject:@{@"role": @"user", @"content": task}];

    for (NSInteger step = 1; step <= kDSHAgentMaxSteps; step++) {
        if (self.stopRequested) {
            [self finishWithReply:nil error:@"已停止"];
            return;
        }
        NSError *requestError = nil;
        NSDictionary *response = [self postCompletionWithMessages:messages error:&requestError];
        if (self.stopRequested) {
            [self finishWithReply:nil error:@"已停止"];
            return;
        }
        if (!response) {
            [self emitError:requestError.localizedDescription ?: @"API 請求失敗" step:step];
            [self finishWithReply:nil error:requestError.localizedDescription ?: @"API 請求失敗"];
            return;
        }
        NSArray *choices = [response[@"choices"] isKindOfClass:[NSArray class]] ? response[@"choices"] : nil;
        NSDictionary *choice = choices.firstObject;
        NSDictionary *message = [choice isKindOfClass:[NSDictionary class]] && [choice[@"message"] isKindOfClass:[NSDictionary class]] ? choice[@"message"] : nil;
        if (!message) {
            NSString *msg = @"API 回傳格式看不懂";
            [self emitError:msg step:step];
            [self finishWithReply:nil error:msg];
            return;
        }
        NSString *content = [message[@"content"] isKindOfClass:[NSString class]] ? message[@"content"] : nil;
        NSArray *toolCalls = [message[@"tool_calls"] isKindOfClass:[NSArray class]] ? message[@"tool_calls"] : nil;

        if (content.length > 0) {
            DSHAgentEvent *ev = [DSHAgentEvent new];
            ev.type = DSHAgentEventAssistantText;
            ev.text = content;
            ev.step = step;
            [self emit:ev];
        }

        if (toolCalls.count == 0) {
            NSString *reply = content.length ? content : @"（任務完成，模型沒有補充文字）";
            [self recordHistoryTask:task reply:(content.length ? content : @"")];
            [self finishWithReply:reply error:nil];
            return;
        }

        // 把 assistant 的 tool_calls 原樣（乾淨欄位）塞回 messages
        NSMutableArray *cleanCalls = [NSMutableArray array];
        for (NSDictionary *call in toolCalls) {
            if (![call isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *fn = [call[@"function"] isKindOfClass:[NSDictionary class]] ? call[@"function"] : @{};
            [cleanCalls addObject:@{
                @"id": call[@"id"] ?: @"",
                @"type": call[@"type"] ?: @"function",
                @"function": @{
                    @"name": fn[@"name"] ?: @"",
                    @"arguments": fn[@"arguments"] ?: @"",
                },
            }];
        }
        [messages addObject:@{
            @"role": @"assistant",
            @"content": content ?: @"",
            @"tool_calls": cleanCalls,
        }];

        for (NSDictionary *call in cleanCalls) {
            if (self.stopRequested) {
                [self finishWithReply:nil error:@"已停止"];
                return;
            }
            NSDictionary *fn = call[@"function"];
            NSString *name = fn[@"name"] ?: @"";
            NSString *rawArgs = fn[@"arguments"] ?: @"{}";
            NSDictionary *args = nil;
            NSData *argData = [rawArgs dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = argData ? [NSJSONSerialization JSONObjectWithData:argData options:0 error:NULL] : nil;
            if ([parsed isKindOfClass:[NSDictionary class]]) args = parsed;

            DSHAgentEvent *callEv = [DSHAgentEvent new];
            callEv.type = DSHAgentEventToolCall;
            callEv.toolName = name;
            callEv.text = rawArgs.length ? rawArgs : @"{}";
            callEv.step = step;
            [self emit:callEv];

            NSString *result = nil;
            if (!args) {
                result = [NSString stringWithFormat:@"錯誤：工具 %@ 的參數不是合法 JSON（%@）", name, rawArgs];
            } else {
                result = [self executeTool:name arguments:args];
            }

            DSHAgentEvent *resEv = [DSHAgentEvent new];
            resEv.type = DSHAgentEventToolResult;
            resEv.toolName = name;
            resEv.success = ![result hasPrefix:@"錯誤"];
            resEv.text = result.length > 600 ? [[result substringToIndex:600] stringByAppendingString:@"…（已截斷）"] : result;
            resEv.step = step;
            [self emit:resEv];

            [messages addObject:@{
                @"role": @"tool",
                @"tool_call_id": call[@"id"] ?: @"",
                @"content": result.length ? result : @"（沒有輸出）",
            }];
        }
    }
    NSString *msg = [NSString stringWithFormat:@"步數已達上限（%ld 步），先停下來。", (long)kDSHAgentMaxSteps];
    [self emitError:msg step:kDSHAgentMaxSteps];
    [self finishWithReply:nil error:msg];
}

- (void)emitError:(NSString *)message step:(NSInteger)step {
    DSHAgentEvent *ev = [DSHAgentEvent new];
    ev.type = DSHAgentEventError;
    ev.text = message ?: @"";
    ev.step = step;
    [self emit:ev];
}

#pragma mark - 工具執行

- (NSString *)executeTool:(NSString *)name arguments:(NSDictionary *)args {
    if ([name isEqualToString:@"screenshot"]) return [self toolScreenshot];
    if ([name isEqualToString:@"screen_size"]) return [self toolScreenSize];
    if ([name isEqualToString:@"tap"]) return [self toolTap:args];
    if ([name isEqualToString:@"swipe"]) return [self toolSwipe:args];
    if ([name isEqualToString:@"launch_app"]) return [self toolLaunchApp:args];
    return [NSString stringWithFormat:@"錯誤：未知工具 %@", name];
}

- (NSString *)toolScreenshot {
    NSError *err = nil;
    int fd = DSHZXOpen(&err);
    if (fd < 0) return [NSString stringWithFormat:@"錯誤：%@", err.localizedDescription];
    BOOL ok = DSHZXSendString(fd, @"30\r\n");
    NSData *lineData = ok ? DSHZXReadLine(fd) : nil;
    if (!lineData) {
        close(fd);
        return @"錯誤：截圖時 ZXTouch 沒有回應";
    }
    NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding] ?: @"";
    NSArray<NSString *> *fields = [line componentsSeparatedByString:@";;"];
    if (fields.count != 3 || ![fields[0] isEqualToString:@"0"]) {
        close(fd);
        return [NSString stringWithFormat:@"錯誤：截圖失敗（%@）", line];
    }
    NSInteger length = [fields[2] integerValue];
    if (length <= 0) {
        close(fd);
        return [NSString stringWithFormat:@"錯誤：截圖長度不對（%@）", line];
    }
    NSData *jpeg = DSHZXReadExact(fd, (NSUInteger)length);
    close(fd);
    if (!jpeg || jpeg.length != (NSUInteger)length) {
        return @"錯誤：截圖資料不完整";
    }
    return [self ocrTextForScreenshot:jpeg];
}

- (NSString *)ocrTextForScreenshot:(NSData *)data {
    UIImage *image = [UIImage imageWithData:data];
    CGImageRef cg = image.CGImage;
    if (!cg) return @"錯誤：截圖無法解碼";
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    req.recognitionLanguages = @[@"zh-Hans", @"zh-Hant", @"en-US"];
    req.usesLanguageCorrection = YES;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithData:data options:@{}];
    NSError *verr = nil;
    [handler performRequests:@[req] error:&verr];
    if (verr) {
        return [NSString stringWithFormat:@"錯誤：OCR 失敗（%@）", verr.localizedDescription];
    }
    NSMutableString *out = [NSMutableString stringWithFormat:@"截圖尺寸：%zux%zu（物理像素）\n", w, h];
    NSInteger count = 0;
    for (VNRecognizedTextObservation *obs in req.results) {
        VNRecognizedText *best = [[obs topCandidates:1] firstObject];
        if (!best.string.length) continue;
        CGRect box = obs.boundingBox;
        int cx = (int)llround(CGRectGetMidX(box) * (CGFloat)w);
        int cy = (int)llround((1.0 - CGRectGetMidY(box)) * (CGFloat)h);
        [out appendFormat:@"[%d,%d] %@\n", cx, cy, best.string];
        if (++count >= 60) break;
    }
    if (count == 0) [out appendString:@"（沒有辨識到文字，畫面可能是純圖像介面。）\n"];
    return out;
}

- (NSString *)toolScreenSize {
    NSError *err = nil;
    int fd = DSHZXOpen(&err);
    if (fd < 0) return [NSString stringWithFormat:@"錯誤：%@", err.localizedDescription];
    BOOL ok = DSHZXSendString(fd, @"251\r\n");
    NSData *lineData = ok ? DSHZXReadLine(fd) : nil;
    close(fd);
    if (!lineData) return @"錯誤：取螢幕尺寸時 ZXTouch 沒有回應";
    NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding] ?: @"";
    NSArray<NSString *> *fields = [line componentsSeparatedByString:@";;"];
    if (fields.count < 3) return [NSString stringWithFormat:@"錯誤：無法解析螢幕尺寸（%@）", line];
    double w = [fields[1] doubleValue];
    double h = [fields[2] doubleValue];
    if (w <= 0 || h <= 0) return [NSString stringWithFormat:@"錯誤：螢幕尺寸無效（%@）", line];
    return [NSString stringWithFormat:@"%.0fx%.0f（物理像素）", w, h];
}

static NSString *DSHTouchLine(int kind, double x, double y) {
    long long xi = llround(x * 10.0);
    long long yi = llround(y * 10.0);
    return [NSString stringWithFormat:@"101%d%02d%05lld%05lld\r\n", kind, 1, xi, yi];
}

- (NSString *)toolTap:(NSDictionary *)args {
    double x = DSHArgNumber(args, @"x");
    double y = DSHArgNumber(args, @"y");
    if (isnan(x) || isnan(y)) return @"錯誤：tap 需要數字 x、y";
    if (x < 0 || y < 0 || x > 10000 || y > 10000) return @"錯誤：座標超出範圍";
    NSError *err = nil;
    int fd = DSHZXOpen(&err);
    if (fd < 0) return [NSString stringWithFormat:@"錯誤：%@", err.localizedDescription];
    BOOL ok = DSHZXSendString(fd, DSHTouchLine(1, x, y));
    usleep(90000);
    if (ok) ok = DSHZXSendString(fd, DSHTouchLine(0, x, y));
    close(fd);
    if (!ok) return @"錯誤：送出點按失敗";
    return [NSString stringWithFormat:@"已點按 (%.0f, %.0f)", x, y];
}

- (NSString *)toolSwipe:(NSDictionary *)args {
    double x1 = DSHArgNumber(args, @"x1"), y1 = DSHArgNumber(args, @"y1");
    double x2 = DSHArgNumber(args, @"x2"), y2 = DSHArgNumber(args, @"y2");
    if (isnan(x1) || isnan(y1) || isnan(x2) || isnan(y2)) return @"錯誤：swipe 需要數字 x1、y1、x2、y2";
    if (x1 < 0 || y1 < 0 || x2 < 0 || y2 < 0 || x1 > 10000 || y1 > 10000 || x2 > 10000 || y2 > 10000) return @"錯誤：座標超出範圍";
    NSError *err = nil;
    int fd = DSHZXOpen(&err);
    if (fd < 0) return [NSString stringWithFormat:@"錯誤：%@", err.localizedDescription];
    BOOL ok = DSHZXSendString(fd, DSHTouchLine(1, x1, y1));
    usleep(20000);
    int steps = 14;
    for (int i = 1; ok && i <= steps; i++) {
        double t = (double)i / (double)steps;
        ok = DSHZXSendString(fd, DSHTouchLine(2, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t));
        usleep(28000);
    }
    if (ok) ok = DSHZXSendString(fd, DSHTouchLine(0, x2, y2));
    close(fd);
    if (!ok) return @"錯誤：送出滑動失敗";
    return [NSString stringWithFormat:@"已從 (%.0f, %.0f) 滑到 (%.0f, %.0f)", x1, y1, x2, y2];
}

- (NSString *)toolLaunchApp:(NSDictionary *)args {
    NSString *bundle = DSHArgString(args, @"bundle_id");
    if (!bundle.length) return @"錯誤：launch_app 需要 bundle_id";
    NSError *err = nil;
    int fd = DSHZXOpen(&err);
    if (fd < 0) return [NSString stringWithFormat:@"錯誤：%@", err.localizedDescription];
    BOOL ok = DSHZXSendString(fd, [NSString stringWithFormat:@"11%@\r\n", bundle]);
    NSData *lineData = ok ? DSHZXReadLine(fd) : nil;
    close(fd);
    if (!lineData) return @"錯誤：啟動 App 時 ZXTouch 沒有回應";
    NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding] ?: @"";
    return [NSString stringWithFormat:@"已送出啟動 %@（裝置回覆：%@）", bundle, line];
}

#pragma mark - API

- (NSDictionary *)postCompletionWithMessages:(NSArray<NSDictionary *> *)messages error:(NSError **)error {
    NSString *endpoint = [DSHAgent endpointString];
    NSURL *url = [NSURL URLWithString:endpoint];
    if (!url) {
        if (error) *error = [NSError errorWithDomain:@"DSHAgent" code:1
            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"介面地址看不懂：%@", endpoint]}];
        return nil;
    }
    NSDictionary *payload = @{
        @"model": [DSHAgent modelName],
        @"messages": messages,
        @"tools": [DSHAgent toolDefinitions],
        @"tool_choice": @"auto",
        @"stream": @NO,
    };
    NSError *jsonError = nil;
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&jsonError];
    if (!body) {
        if (error) *error = jsonError ?: [NSError errorWithDomain:@"DSHAgent" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"無法組成請求"}];
        return nil;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 90;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", [DSHAgent apiKey] ?: @""] forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = body;

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 90;
    cfg.timeoutIntervalForResource = kDSHAgentRequestTimeout;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];

    __block NSData *responseData = nil;
    __block NSURLResponse *response = nil;
    __block NSError *taskError = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        responseData = data;
        response = resp;
        taskError = err;
        dispatch_semaphore_signal(sem);
    }];
    @synchronized (self) { self.currentTask = task; }
    [task resume];
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDSHAgentRequestTimeout * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    @synchronized (self) { self.currentTask = nil; }

    if (waited != 0) {
        [task cancel];
        if (error) *error = [NSError errorWithDomain:@"DSHAgent" code:3
            userInfo:@{NSLocalizedDescriptionKey: @"API 請求逾時"}];
        return nil;
    }
    if (taskError) {
        if (self.stopRequested) {
            if (error) *error = [NSError errorWithDomain:@"DSHAgent" code:4
                userInfo:@{NSLocalizedDescriptionKey: @"已停止"}];
            return nil;
        }
        NSString *msg = [taskError.localizedDescription containsString:@"offline"] ? @"連不上網，先開一下 WiFi 或熱點。" : taskError.localizedDescription;
        if (error) *error = [NSError errorWithDomain:@"DSHAgent" code:5
            userInfo:@{NSLocalizedDescriptionKey: msg ?: @"網路錯誤"}];
        return nil;
    }
    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0;
    id json = responseData.length ? [NSJSONSerialization JSONObjectWithData:responseData options:0 error:NULL] : nil;
    if (status < 200 || status >= 300) {
        NSString *msg = nil;
        if ([json isKindOfClass:[NSDictionary class]]) {
            id e = json[@"error"];
            if ([e isKindOfClass:[NSDictionary class]] && [e[@"message"] isKindOfClass:[NSString class]]) msg = e[@"message"];
            else if ([e isKindOfClass:[NSString class]]) msg = e;
        }
        if (!msg.length) msg = [[NSString alloc] initWithData:responseData ?: [NSData data] encoding:NSUTF8StringEncoding];
        if (!msg.length) msg = [NSString stringWithFormat:@"HTTP %ld", (long)status];
        if (status == 401) msg = [NSString stringWithFormat:@"API Key 被拒（%@）", msg];
        if (error) *error = [NSError errorWithDomain:@"DSHAgent" code:6
            userInfo:@{NSLocalizedDescriptionKey: msg ?: @"API 回傳錯誤"}];
        return nil;
    }
    if (![json isKindOfClass:[NSDictionary class]]) {
        if (error) *error = [NSError errorWithDomain:@"DSHAgent" code:7
            userInfo:@{NSLocalizedDescriptionKey: @"API 回傳不是 JSON"}];
        return nil;
    }
    return json;
}

@end
