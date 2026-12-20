//
//  DSHAgentViewController.m
//  DSHPet 安裝器
//

#import "DSHAgentViewController.h"
#import "DSHAgent.h"

#pragma mark - Agent 專用設定頁（與「對話」設定完全分開）

@interface DSHAgentSettingsViewController : UITableViewController
@end

@implementation DSHAgentSettingsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Agent 設定";
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"Agent 的 API（獨立設定）";
    return @"其他";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"這裡的位址、模型與 Key 只給 Agent 使用，和「對話」的設定完全分開存。\n"
               @"介面位址填到 /v1 為止，例如 https://api.openai.com/v1；DeepSeek 用 https://api.deepseek.com。\n"
               @"Key 存在 /var/mobile/Documents/DSHPet-agent.key（權限 0600），不寫進偏好設定。";
    }
    return @"只清除 Agent 自己的位址、模型與 Key，還原成預設值；不會影響「對話」的設定。";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;   // 介面地址 / 模型 / API Key
    return 1;                     // 還原預設
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    cell.textLabel.font = [UIFont systemFontOfSize:16.0];
    cell.textLabel.textColor = [UIColor labelColor];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12.0];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.detailTextLabel.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"介面地址";
            cell.detailTextLabel.text = [DSHAgent baseURLString];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"模型";
            cell.detailTextLabel.text = [DSHAgent modelName];
        } else {
            cell.textLabel.text = @"API Key";
            cell.detailTextLabel.text = [DSHAgent hasAPIKey] ? @"已設定（點一下可以改或清除）" : @"尚未設定";
            cell.textLabel.textColor = [DSHAgent hasAPIKey] ? [UIColor labelColor] : [UIColor systemOrangeColor];
        }
        return cell;
    }

    cell.textLabel.text = @"還原 Agent 預設設定";
    cell.textLabel.textColor = [UIColor systemRedColor];
    cell.detailTextLabel.text = nil;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 1) {
        [DSHAgent resetConfig];
        [self.tableView reloadData];
        return;
    }

    if (indexPath.row == 0) {
        [self promptWithTitle:@"Agent 介面地址"
                      current:[DSHAgent baseURLString]
                   isSecret:NO
                      apply:^(NSString *value) {
            [DSHAgent setBaseURLString:value];
            [self.tableView reloadData];
        }];
    } else if (indexPath.row == 1) {
        [self promptWithTitle:@"Agent 模型"
                      current:[DSHAgent modelName]
                   isSecret:NO
                      apply:^(NSString *value) {
            [DSHAgent setModelName:value];
            [self.tableView reloadData];
        }];
    } else {
        [self promptWithTitle:@"Agent API Key"
                      current:nil
                   isSecret:YES
                      apply:^(NSString *value) {
            [DSHAgent setAPIKey:value];
            [self.tableView reloadData];
        }];
    }
}

- (void)promptWithTitle:(NSString *)title
                current:(NSString *)current
               isSecret:(BOOL)isSecret
                  apply:(void (^)(NSString *value))apply {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = current;
        tf.secureTextEntry = isSecret;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        tf.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightRegular];
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *value = alert.textFields.firstObject.text;
        apply(value ?: @"");
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

typedef NS_ENUM(NSInteger, DSHAgentItemKind) {
    DSHAgentItemUser = 0,
    DSHAgentItemAssistant,
    DSHAgentItemToolCall,
    DSHAgentItemToolResult,
    DSHAgentItemError,
};

@interface DSHAgentLogItem : NSObject
@property (nonatomic) DSHAgentItemKind kind;
@property (nonatomic, copy) NSString *text;
@end
@implementation DSHAgentLogItem
@end

@interface DSHPaddedLabel : UILabel
@property (nonatomic) UIEdgeInsets insets;
@end
@implementation DSHPaddedLabel
- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:UIEdgeInsetsInsetRect(rect, self.insets)];
}
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize s = [super sizeThatFits:CGSizeMake(size.width - self.insets.left - self.insets.right, size.height)];
    s.width += self.insets.left + self.insets.right;
    s.height += self.insets.top + self.insets.bottom;
    return s;
}
@end

@interface DSHAgentLogCell : UITableViewCell
@property (nonatomic, strong) DSHPaddedLabel *bubble;
- (void)configureWithItem:(DSHAgentLogItem *)item;
@end

@implementation DSHAgentLogCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];
        _bubble = [DSHPaddedLabel new];
        _bubble.translatesAutoresizingMaskIntoConstraints = NO;
        _bubble.numberOfLines = 0;
        [self.contentView addSubview:_bubble];
        [NSLayoutConstraint activateConstraints:@[
            [_bubble.topAnchor constraintGreaterThanOrEqualToAnchor:self.contentView.topAnchor constant:6],
            [_bubble.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-6],
            [_bubble.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_bubble.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
        ]];
        NSLayoutConstraint *top = [_bubble.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:6];
        top.priority = UILayoutPriorityDefaultHigh;
        top.active = YES;
        NSLayoutConstraint *bottom = [_bubble.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-6];
        bottom.priority = UILayoutPriorityDefaultHigh;
        bottom.active = YES;
    }
    return self;
}

- (void)configureWithItem:(DSHAgentLogItem *)item {
    self.bubble.insets = UIEdgeInsetsZero;
    self.bubble.layer.cornerRadius = 0;
    self.bubble.clipsToBounds = YES;
    self.bubble.backgroundColor = [UIColor clearColor];
    self.bubble.textColor = [UIColor labelColor];
    self.bubble.font = [UIFont systemFontOfSize:14];
    self.bubble.textAlignment = NSTextAlignmentNatural;
    switch (item.kind) {
        case DSHAgentItemUser:
            self.bubble.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
            self.bubble.textColor = [UIColor whiteColor];
            self.bubble.backgroundColor = [UIColor systemBlueColor];
            self.bubble.layer.cornerRadius = 12;
            self.bubble.insets = UIEdgeInsetsMake(9, 12, 9, 12);
            break;
        case DSHAgentItemAssistant:
            self.bubble.font = [UIFont systemFontOfSize:15];
            self.bubble.backgroundColor = [UIColor secondarySystemBackgroundColor];
            self.bubble.layer.cornerRadius = 12;
            self.bubble.insets = UIEdgeInsetsMake(9, 12, 9, 12);
            break;
        case DSHAgentItemToolCall:
            self.bubble.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
            self.bubble.textColor = [UIColor systemOrangeColor];
            break;
        case DSHAgentItemToolResult:
            self.bubble.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
            self.bubble.textColor = [UIColor secondaryLabelColor];
            break;
        case DSHAgentItemError:
            self.bubble.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
            self.bubble.textColor = [UIColor whiteColor];
            self.bubble.backgroundColor = [UIColor systemRedColor];
            self.bubble.layer.cornerRadius = 10;
            self.bubble.insets = UIEdgeInsetsMake(8, 10, 8, 10);
            break;
    }
    self.bubble.text = item.text;
}

@end

#pragma mark -

@interface DSHAgentViewController () <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *inputBar;
@property (nonatomic, strong) UITextField *textField;
@property (nonatomic, strong) UIButton *sendButton;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) NSMutableArray<DSHAgentLogItem *> *items;
@property (nonatomic) BOOL busy;
@property (nonatomic) UIBackgroundTaskIdentifier bgTask;
@end

@implementation DSHAgentViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _items = [NSMutableArray array];
        _bgTask = UIBackgroundTaskInvalid;
    }
    return self;
}

- (void)dealloc {
    if (_bgTask != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:_bgTask];
        _bgTask = UIBackgroundTaskInvalid;
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Agent";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    UIBarButtonItem *gear = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"gearshape"] style:UIBarButtonItemStylePlain target:self action:@selector(settingsTapped)];
    gear.accessibilityLabel = @"Agent 設定";
    self.navigationItem.rightBarButtonItems = @[
        gear,
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"trash"] style:UIBarButtonItemStylePlain target:self action:@selector(clearTapped)],
    ];

    self.hintLabel = [UILabel new];
    self.hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.hintLabel.numberOfLines = 0;
    self.hintLabel.font = [UIFont systemFontOfSize:12];
    self.hintLabel.textColor = [UIColor secondaryLabelColor];
    [self.view addSubview:self.hintLabel];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 48;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.tableView.allowsSelection = NO;
    [self.view addSubview:self.tableView];

    self.inputBar = [UIView new];
    self.inputBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.inputBar.backgroundColor = [UIColor secondarySystemBackgroundColor];
    [self.view addSubview:self.inputBar];

    self.textField = [UITextField new];
    self.textField.translatesAutoresizingMaskIntoConstraints = NO;
    self.textField.placeholder = @"例如：打開設定，把 Wi-Fi 打開";
    self.textField.borderStyle = UITextBorderStyleRoundedRect;
    self.textField.returnKeyType = UIReturnKeySend;
    self.textField.enablesReturnKeyAutomatically = YES;
    self.textField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.textField.delegate = self;
    self.textField.font = [UIFont systemFontOfSize:15];
    [self.inputBar addSubview:self.textField];

    self.sendButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.sendButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sendButton setTitle:@"傳送" forState:UIControlStateNormal];
    [self.sendButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.sendButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.sendButton.backgroundColor = [UIColor systemBlueColor];
    self.sendButton.layer.cornerRadius = 10;
    [self.sendButton addTarget:self action:@selector(sendTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.inputBar addSubview:self.sendButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.hintLabel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.hintLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.hintLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],

        [self.tableView.topAnchor constraintEqualToAnchor:self.hintLabel.bottomAnchor constant:6],
        [self.tableView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.inputBar.topAnchor],

        [self.inputBar.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.inputBar.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.inputBar.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor],

        [self.textField.topAnchor constraintEqualToAnchor:self.inputBar.topAnchor constant:8],
        [self.textField.bottomAnchor constraintEqualToAnchor:self.inputBar.bottomAnchor constant:-8],
        [self.textField.leadingAnchor constraintEqualToAnchor:self.inputBar.leadingAnchor constant:12],
        [self.textField.heightAnchor constraintEqualToConstant:40],

        [self.sendButton.centerYAnchor constraintEqualToAnchor:self.inputBar.centerYAnchor],
        [self.sendButton.leadingAnchor constraintEqualToAnchor:self.textField.trailingAnchor constant:8],
        [self.sendButton.trailingAnchor constraintEqualToAnchor:self.inputBar.trailingAnchor constant:-12],
        [self.sendButton.widthAnchor constraintEqualToConstant:64],
        [self.sendButton.heightAnchor constraintEqualToConstant:40],
    ]];

    [self addWelcome];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshHint];
}

- (void)refreshHint {
    if ([DSHAgent apiReady]) {
        self.hintLabel.textColor = [UIColor secondaryLabelColor];
        self.hintLabel.text = [NSString stringWithFormat:@"API：%@ —— 工具：截圖 OCR、點按、滑動、開啟 App（最多 12 步）", [DSHAgent apiStatusText]];
    } else {
        self.hintLabel.textColor = [UIColor systemOrangeColor];
        self.hintLabel.text = [DSHAgent apiStatusText];
    }
}

- (void)addWelcome {
    [self appendKind:DSHAgentItemAssistant
                text:@"我是 Agent（實驗版）。用 API 模型規劃，透過 ZXTouch 看畫面、點按、滑動、開 App。\n例如：「打開設定，把 Wi-Fi 打開再截圖確認」、「打開計算機，算 12 乘 34」。\n注意：啟動其他 App 後手機上的 App 會進入背景，長時間任務建議一次做一件事。"];
}

- (void)appendKind:(DSHAgentItemKind)kind text:(NSString *)text {
    DSHAgentLogItem *item = [DSHAgentLogItem new];
    item.kind = kind;
    item.text = text ?: @"";
    [self.items addObject:item];
    [self.tableView reloadData];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self scrollToBottom];
    });
}

- (void)scrollToBottom {
    NSInteger n = (NSInteger)self.items.count;
    if (n <= 0) return;
    [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:n - 1 inSection:0]
                          atScrollPosition:UITableViewScrollPositionBottom animated:NO];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"DSHAgentLogCell";
    DSHAgentLogCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) cell = [[DSHAgentLogCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
    [cell configureWithItem:self.items[(NSUInteger)indexPath.row]];
    return cell;
}

#pragma mark - 操作

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    [self sendTapped];
    return YES;
}

- (void)sendTapped {
    if (self.busy) {
        [[DSHAgent sharedAgent] stop];
        self.sendButton.enabled = NO;
        [self.sendButton setTitle:@"停止中" forState:UIControlStateNormal];
        return;
    }
    NSString *task = [self.textField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!task.length) return;
    if (![DSHAgent apiReady]) {
        [self alertTitle:@"還不能用" message:[DSHAgent apiStatusText]];
        return;
    }
    self.textField.text = @"";
    [self.textField resignFirstResponder];
    [self appendKind:DSHAgentItemUser text:task];
    [self setBusy:YES];

    if (self.bgTask == UIBackgroundTaskInvalid) {
        __weak typeof(self) weakSelf = self;
        self.bgTask = [[UIApplication sharedApplication] beginBackgroundTaskWithExpirationHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf endBgTask];
            });
        }];
    }
    __weak typeof(self) weakSelf = self;
    [[DSHAgent sharedAgent] runTask:task
        onEvent:^(DSHAgentEvent *event) {
            [weakSelf handleEvent:event];
        }
        completion:^(NSString *reply, NSString *error) {
            [weakSelf agentFinishedReply:reply error:error];
        }];
}

- (void)handleEvent:(DSHAgentEvent *)event {
    switch (event.type) {
        case DSHAgentEventAssistantText:
            [self appendKind:DSHAgentItemAssistant text:event.text];
            break;
        case DSHAgentEventToolCall:
            [self appendKind:DSHAgentItemToolCall
                        text:[NSString stringWithFormat:@"⚙ 第 %ld 步 · 呼叫 %@ %@", (long)event.step, event.toolName, event.text]];
            break;
        case DSHAgentEventToolResult:
            [self appendKind:DSHAgentItemToolResult
                        text:[NSString stringWithFormat:@"%@ %@：%@", event.success ? @"↳" : @"✗", event.toolName, event.text]];
            break;
        case DSHAgentEventError:
            [self appendKind:DSHAgentItemError text:event.text];
            break;
    }
}

- (void)agentFinishedReply:(NSString *)reply error:(NSString *)error {
    [self endBgTask];
    [self setBusy:NO];
    if (error.length) {
        if (![error isEqualToString:@"已停止"]) {
            [self appendKind:DSHAgentItemError text:error];
        } else {
            [self appendKind:DSHAgentItemAssistant text:@"⏹ 已停止"];
        }
    } else if (reply.length) {
        DSHAgentLogItem *last = self.items.lastObject;
        if (!(last && last.kind == DSHAgentItemAssistant && [last.text isEqualToString:reply])) {
            [self appendKind:DSHAgentItemAssistant text:reply];
        }
    }
}

- (void)endBgTask {
    if (self.bgTask != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:self.bgTask];
        self.bgTask = UIBackgroundTaskInvalid;
    }
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    self.textField.enabled = !busy;
    self.sendButton.enabled = YES;
    [self.sendButton setTitle:(busy ? @"停止" : @"傳送") forState:UIControlStateNormal];
    self.sendButton.backgroundColor = busy ? [UIColor systemRedColor] : [UIColor systemBlueColor];
}

- (void)settingsTapped {
    [self.navigationController pushViewController:[DSHAgentSettingsViewController new] animated:YES];
}

- (void)clearTapped {
    if (self.busy) {
        [self alertTitle:@"任務執行中" message:@"先按停止，再清除對話。"];
        return;
    }
    [[DSHAgent sharedAgent] resetHistory];
    [self.items removeAllObjects];
    [self addWelcome];
    [self.tableView reloadData];
}

- (void)alertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end
