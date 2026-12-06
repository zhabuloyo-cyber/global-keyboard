#import <UIKit/UIKit.h>

/*
 * GlobalKeyboard - 全局键盘输入增强
 * 作者：怂皮花蛋
 * 环境：iOS 16.2 / Dopamine rootless / ElleKit
 *
 * Hook 点说明（已在 iPhone 14 Pro Max / iOS 16.2 实机验证）：
 *   UIKeyboardImpl 是系统私有类，所有 App 的键盘输入最终都会走到它，
 *   因此全局插件必须 hook 它，而不是 UITextView / MMTextView 这类
 *   单个 App 的输入控件。
 *
 * 方法签名来自实机运行时 type encoding：
 *   insertText:                          v@:@
 *   deleteBackward                       v16@0:8
 *   insertAttributedText:                v24@0:8@16
 *   setMarkedText:selectedRange:...      I88@0:8@16{_NSRange=QQ}24@40@48@56q64@72Q80
 *
 * 冲突提示：本机检测到 yb_insertText: / yb_deleteBackward 等方法，
 *   说明已有其它插件也在 hook 键盘。多个 tweak 同时改输入时，%orig
 *   会按注入顺序串联，输出可能叠加。若出现异常，先禁用其中一个排查。
 */

static NSString *const kGKLogPrefix = @"[GlobalKeyboard]";

/* ---------- 全局开关（可通过偏好面板/命令行改，默认开启） ---------- */
static BOOL GKEnabled(void) {
	NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
		@"/var/jb/Library/Preferences/com.songpihuadan.globalkb.plist"];
	if (!prefs) return YES;
	id value = prefs[@"Enabled"];
	return value ? [value boolValue] : YES;
}

/* ---------- 输入改写入口 ----------
 * 在这里写你自己的逻辑：比如敏感词替换、自动补全、输入统计等。
 * 返回 nil 表示不改写，直接放行原文。
 * 注意：这里改的是「上屏文本」，中文拼音阶段请在 setMarkedText 里处理。
 */
static NSString *GKRewrite(NSString *text) {
	if (text.length == 0) return nil;
	// 示例（默认关闭）：把 "hello" 自动改成 "Hi"
	// if ([text isEqualToString:@"hello"]) return @"Hi";
	return nil;
}

/* ---------- 私有类声明（只声明要 hook 的方法） ---------- */
@interface UIKeyboardImpl : NSObject
- (void)insertText:(NSString *)text;
- (void)deleteBackward;
- (void)insertAttributedText:(NSAttributedString *)text;
- (unsigned int)setMarkedText:(NSString *)markedText
                selectedRange:(NSRange)selectedRange
                  inputString:(NSString *)inputString
              lastInputString:(NSString *)lastInputString
                 searchString:(NSString *)searchString
               candidateOffset:(long long)candidateOffset
        liveConversionSegments:(NSArray *)liveConversionSegments
           highlighSegmentIndex:(unsigned long long)highlighSegmentIndex;
@end

%hook UIKeyboardImpl

/* 1. 英文 / 数字 / 标点直接上屏 */
- (void)insertText:(NSString *)text {
	if (GKEnabled()) {
		NSLog(@"%@ insertText: %@", kGKLogPrefix, text);
		NSString *rewritten = GKRewrite(text);
		if (rewritten) {
			%orig(rewritten);
			return;
		}
	}
	%orig;
}

/* 2. 删除键 */
- (void)deleteBackward {
	if (GKEnabled()) NSLog(@"%@ deleteBackward", kGKLogPrefix);
	%orig;
}

/* 3. 富文本上屏（部分输入法/候选词走这里） */
- (void)insertAttributedText:(NSAttributedString *)text {
	if (GKEnabled()) NSLog(@"%@ insertAttributedText: %@", kGKLogPrefix, text.string);
	%orig;
}

/* 4. 中文拼音预编辑阶段
 * 每次敲拼音、选候选都会触发，markedText 是未上屏的拼音串，
 * inputString 是当前已输入的完整文本。
 * 想在中文输入阶段做改写（如拦截某个拼音），在这里处理。
 */
- (unsigned int)setMarkedText:(NSString *)markedText
                selectedRange:(NSRange)selectedRange
                  inputString:(NSString *)inputString
              lastInputString:(NSString *)lastInputString
                 searchString:(NSString *)searchString
               candidateOffset:(long long)candidateOffset
        liveConversionSegments:(NSArray *)liveConversionSegments
           highlighSegmentIndex:(unsigned long long)highlighSegmentIndex {
	if (GKEnabled()) {
		NSLog(@"%@ setMarkedText: marked=%@ input=%@ candidate=%lld",
			kGKLogPrefix, markedText, inputString, candidateOffset);
	}
	return %orig;
}

%end

%ctor {
	NSLog(@"%@ loaded (iOS global keyboard hook)", kGKLogPrefix);
}
