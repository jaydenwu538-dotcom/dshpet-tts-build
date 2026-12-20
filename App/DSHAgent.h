//
//  DSHAgent.h
//  DSHPet 安裝器
//
//  手機上的 AI Agent（實驗）：用 OpenAI 相容的 tool calling 驅動一輪任務。
//  模型負責規劃，實際動作由 DSHAgentToolkit 透過本機 ZXTouch（127.0.0.1:6000）
//  與越獄 shell / app 啟動完成。第一版只放「看與點」這類溫和工具：
//  screenshot（截圖 + Vision OCR 成帶座標的文字）、screen_size、tap、swipe、launch_app。
//  不提供任意 shell，避免模型一句話就把系統改壞。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, DSHAgentEventType) {
    DSHAgentEventAssistantText = 0,  // 模型回了一段文字（可能是中間說明，也可能是最終答覆）
    DSHAgentEventToolCall,           // 準備呼叫工具
    DSHAgentEventToolResult,         // 工具執行完，帶結果摘要
    DSHAgentEventError,              // 任務失敗
};

@interface DSHAgentEvent : NSObject
@property (nonatomic) DSHAgentEventType type;
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSString *toolName;
@property (nonatomic) BOOL success;
@property (nonatomic) NSInteger step;
@end

@interface DSHAgentConfig : NSObject
/// 舊版殘留的資料模型，目前 Agent 的設定統一透過 DSHAgent 的類別方法讀寫。
@property (nonatomic, copy, nullable) NSString *baseURL;
@property (nonatomic, copy, nullable) NSString *model;
@property (nonatomic, copy, nullable) NSString *apiKey;
@end

@interface DSHAgent : NSObject

+ (instancetype)sharedAgent;

#pragma mark - Agent 自己的 API 設定（與「對話」完全分開，存在 DSHPet-agent.conf / DSHPet-agent.key）

/// 介面位址，例如 https://api.deepseek.com 或 https://api.openai.com/v1
+ (NSString *)baseURLString;
+ (void)setBaseURLString:(NSString *)value;
/// 模型名，例如 deepseek-chat / gpt-4o-mini
+ (NSString *)modelName;
+ (void)setModelName:(NSString *)value;
/// API Key 單獨存檔，權限 0600
+ (nullable NSString *)apiKey;
+ (void)setAPIKey:(nullable NSString *)value;
+ (BOOL)hasAPIKey;
/// 拼出來的完整端點
+ (NSString *)endpointString;
/// 是否已經有可用的 API 配置（只看 Agent 自己的設定）
+ (BOOL)apiReady;
/// 還原 Agent 的預設設定（清除位址、模型、Key）
+ (void)resetConfig;
/// 給人看的一句狀態（缺什麼）。
+ (NSString *)apiStatusText;

@property (nonatomic, readonly) BOOL running;

/// 執行一個任務（自然語言）。onEvent 與 completion 一律在主執行緒回呼。
/// completion 中 reply 為最終文字（可空），error 非空表示失敗/被停止。
- (void)runTask:(NSString *)task
        onEvent:(void (^ _Nullable)(DSHAgentEvent *event))onEvent
     completion:(void (^ _Nullable)(NSString *_Nullable reply, NSString *_Nullable error))completion;

/// 停止目前任務（正在執行的那一步完成後不再繼續）。
- (void)stop;

/// 清掉對話歷史（只保留文字往返，工具中間步驟不保留）。
- (void)resetHistory;

@end

NS_ASSUME_NONNULL_END
