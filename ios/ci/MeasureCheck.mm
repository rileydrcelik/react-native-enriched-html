// CI only: compares cached heights with freshly measured ones inside the running
// example app, and counts real measurements. Not part of any pull request.
#import "EnrichedTextInputView.h"
#import "interfaces/StyleHeaders.h"
#import "utils/TextMeasurementUtils.h"
#import <QuartzCore/QuartzCore.h>
#import <atomic>
#import <objc/message.h>
#import <objc/runtime.h>

static void Say(NSString *line) {
  printf("[check] %s\n", line.UTF8String);
  fflush(stdout);
}

static EnrichedTextInputView *FindInput(UIView *view) {
  if ([view isKindOfClass:[EnrichedTextInputView class]]) {
    return (EnrichedTextInputView *)view;
  }
  for (UIView *sub in view.subviews) {
    EnrichedTextInputView *found = FindInput(sub);
    if (found) return found;
  }
  return nil;
}

static double Median(NSMutableArray<NSNumber *> *values) {
  [values sortUsingSelector:@selector(compare:)];
  return values[values.count / 2].doubleValue;
}

static uint32_t seed = 20261229;
static uint32_t Rnd(uint32_t n) {
  seed ^= seed << 13;
  seed ^= seed >> 17;
  seed ^= seed << 5;
  return seed % n;
}

static NSString *RandomInline(int depth) {
  NSArray *words = @[ @"word", @"two words", @"a &lt; b &amp; c", @"😀 hi", @"żółć", @" ", @"x" ];
  NSString *inner = depth > 0 && Rnd(3) ? [RandomInline(depth - 1) stringByAppendingString:RandomInline(depth - 1)]
                                        : words[Rnd((uint32_t)words.count)];
  switch (Rnd(13)) {
  case 0: return [NSString stringWithFormat:@"<b>%@</b>", inner];
  case 1: return [NSString stringWithFormat:@"<i>%@</i>", inner];
  case 2: return [NSString stringWithFormat:@"<u>%@</u>", inner];
  case 3: return [NSString stringWithFormat:@"<s>%@</s>", inner];
  case 4: return [NSString stringWithFormat:@"<code>%@</code>", inner];
  case 5: return @"<a href=\"https://a.example\">one</a><a href=\"https://b.example\">two</a>";
  case 6: return @"<a href=\"https://a.example\">pl<b>ain</b></a>";
  case 7: return @"<mention text=\"@John\" indicator=\"@\" id=\"1\">@John</mention> ";
  case 8: return @"<img src=\"https://example.com/x.png\" width=\"20\" height=\"20\"/>";
  case 9: return @"<img src=\"https://example.com/x.png\" width=\"20\" height=\"20\"/><img src=\"https://example.com/x.png\" width=\"20\" height=\"20\"/>";
  case 10: return [NSString stringWithFormat:@"<span style=\"color: #ff0000;\">%@</span><span style=\"color: #00ff00;\">%@</span>", inner, inner];
  case 11: return [NSString stringWithFormat:@"<span style=\"font-size: %upx;\">%@</span>", 10 + Rnd(20), inner];
  default: return inner;
  }
}

static NSString *RandomItems(BOOL checkbox) {
  NSMutableString *s = [NSMutableString string];
  for (uint32_t i = 0, n = 1 + Rnd(4); i < n; i++) {
    [s appendFormat:@"<li%@>%@</li>", checkbox && Rnd(2) ? @" checked" : @"", Rnd(5) ? RandomInline(2) : @""];
  }
  return s;
}

static NSString *RandomDocument(void) {
  NSMutableString *s = [NSMutableString stringWithString:@"<html>"];
  for (uint32_t i = 0, n = 1 + Rnd(6); i < n; i++) {
    switch (Rnd(10)) {
    case 0: [s appendFormat:@"<ul>%@</ul>", RandomItems(NO)]; break;
    case 1: [s appendFormat:@"<ol>%@</ol>", RandomItems(NO)]; break;
    case 2: [s appendFormat:@"<ul data-type=\"checkbox\">%@</ul>", RandomItems(YES)]; break;
    case 3: [s appendFormat:@"<blockquote><p>%@</p><p>%@</p></blockquote>", RandomInline(2), RandomInline(1)]; break;
    case 4: [s appendString:@"<codeblock><p>let x = 1;</p><br><p>x &lt; 2</p></codeblock>"]; break;
    case 5: { uint32_t h = 1 + Rnd(6); [s appendFormat:@"<h%u>%@</h%u>", h, RandomInline(1), h]; break; }
    case 6: [s appendString:@"<br>"]; break;
    case 7: [s appendFormat:@"<p style=\"text-align: center;\">%@</p>", RandomInline(2)]; break;
    default: [s appendFormat:@"<p>%@%@</p>", RandomInline(2), RandomInline(2)]; break;
    }
  }
  [s appendString:@"</html>"];
  return s;
}


typedef CGFloat (*HeightIMP)(id, SEL, NSAttributedString *, CGFloat, NSUInteger, NSLineBreakMode);
typedef CGSize (*SnapshotIMP)(id, SEL, NSAttributedString *, CGFloat);
static HeightIMP realHeight;
static SnapshotIMP branchMeasure;
static std::atomic<int> mainRuns{0}, otherRuns{0}, calls{0}, running{0};
static std::atomic<bool> baseline{false};
// goes to stderr, only shown when the app dies
static void Step(NSString *line) { fprintf(stderr, "[step] %s\n", line.UTF8String); }
static double mainMs = 0; // main thread only

static CGFloat CountedHeight(id self, SEL cmd, NSAttributedString *s, CGFloat w, NSUInteger n, NSLineBreakMode m) {
  (NSThread.isMainThread ? mainRuns : otherRuns)++;
  return realHeight(self, cmd, s, w, n, m);
}

// What main does today: always measure.
static CGSize TimedMeasure(id self, SEL cmd, NSAttributedString *s, CGFloat w) {
  CFTimeInterval start = CACurrentMediaTime();
  calls++;
  running++;
  CGSize size = baseline ? CGSizeMake(w, [TextMeasurementUtils heightOfAttributedString:s maxWidth:w maximumNumberOfLines:0 lineBreakMode:NSLineBreakByWordWrapping])
                         : branchMeasure(self, cmd, s, w);
  running--;
  if (NSThread.isMainThread) mainMs += (CACurrentMediaTime() - start) * 1000;
  return size;
}

@interface MeasureCheck : NSObject
@end

@implementation MeasureCheck {
  EnrichedTextInputView *_input;
  NSUInteger _compared, _mismatches, _staleWouldDiffer;
  CGFloat _previousHeight;
}

+ (void)load {
  if (getenv("MEASURE_CHECK") == nullptr) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    static MeasureCheck *check;
    check = [MeasureCheck new];
    [check waitForInput:@0];
  });
}

- (void)waitForInput:(NSNumber *)attempt {
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      if (!_input) _input = FindInput(window);
    }
  }
  if (_input && _input->config) {
    // a timer, not a main queue block: the relayout is a main queue block and
    // could not run while another one is on the stack
    [self performSelector:@selector(run) withObject:nil afterDelay:3];
  } else if (attempt.intValue > 120) {
    Say(@"RESULT: FAIL (editor never appeared)");
    exit(1);
  } else {
    [self performSelector:@selector(waitForInput:) withObject:@(attempt.intValue + 1) afterDelay:0.5];
  }
}

- (void)spin:(double)seconds {
  [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

// at least 0.15 s, then until nothing has been measured for 0.15 s
- (void)settle {
  int last = -1;
  for (int i = 0; i < 60 && (last != calls || running > 0); i++) {
    last = calls;
    [self spin:0.15];
  }
}

- (void)load:(NSString *)html {
  [_input->parser replaceWholeFromHtml:[_input->parser initiallyProcessHtml:html] ?: html];
  [_input anyTextMayHaveBeenModified];
}

// main's snapshot code, kept separate from the code under test
- (CGFloat)freshHeight:(CGFloat)width {
  UITextView *view = _input->textView;
  NSMutableAttributedString *s = [[NSMutableAttributedString alloc] initWithAttributedString:view.textStorage];
  NSAttributedString *typing = [[NSAttributedString alloc] initWithString:@"I" attributes:view.typingAttributes];
  if (s.length == 0) [s appendAttributedString:typing];
  if (s.length == 1 && [s.string isEqualToString:@"\u200B"]) [s appendAttributedString:typing];
  if ([NSCharacterSet.newlineCharacterSet characterIsMember:[s.string characterAtIndex:s.length - 1]]) {
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:@"I" attributes:_input->defaultTypingAttributes]];
  }
  return realHeight([TextMeasurementUtils class], @selector(heightOfAttributedString:maxWidth:maximumNumberOfLines:lineBreakMode:), s, width, 0, NSLineBreakByWordWrapping);
}

- (void)compare:(NSString *)label {
  for (NSNumber *width in @[ @320, @187.5, @320 ]) {
    CGFloat fresh = [self freshHeight:width.doubleValue];
    CGSize got = [_input measureSize:width.doubleValue];
    _compared++;
    if (got.height != fresh || got.width != width.doubleValue) {
      if (_mismatches++ < 5) Say([NSString stringWithFormat:@"MISMATCH %@ width %@: got %.2f fresh %.2f", label, width, got.height, fresh]);
    }
    if (width.doubleValue == 320) {
      if (fresh != _previousHeight) _staleWouldDiffer++;
      _previousHeight = fresh;
    }
  }
}

- (int)settledMismatches:(NSArray<NSString *> *)documents {
  int wrong = 0;
  for (NSString *html in documents) {
    [self load:html];
    [self settle];
    UITextView *view = _input->textView;
    CGFloat fresh = [self freshHeight:view.frame.size.width];
    CGFloat padding = _input.frame.size.height - view.frame.size.height;
    CGFloat frame = MIN(180, fresh + padding);
    if (fabs(view.contentSize.height - fresh) > 0.5 || fabs(_input.frame.size.height - frame) > 0.5) {
      if (wrong++ < 3) Say([NSString stringWithFormat:@"settled (baseline %d): content %.2f fresh %.2f frame %.2f expected %.2f", (int)baseline, view.contentSize.height, fresh, _input.frame.size.height, frame]);
    }
  }
  return wrong;
}

- (BOOL)concurrent {
  BOOL ok = YES;
  for (int round = 0; round < 20; round++) {
    [self load:RandomDocument()];
    NSAttributedString *copy = [[NSMutableAttributedString alloc] initWithAttributedString:_input->textView.textStorage].copy;
    if (copy.length == 0) continue;
    [self settle];
    static std::atomic<int> wrong; // static, as a block can't copy an atomic
    wrong = 0;
    CGFloat fresh = realHeight([TextMeasurementUtils class], @selector(heightOfAttributedString:maxWidth:maximumNumberOfLines:lineBreakMode:), copy, 250, 0, NSLineBreakByWordWrapping);
    int before = mainRuns + otherRuns;
    dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
      if ([EnrichedTextInputView measureSnapshot:copy maxWidth:250].height != fresh) wrong++;
    });
    int runs = mainRuns + otherRuns - before;
    if (wrong > 0 || runs != 1) {
      ok = NO;
      Say([NSString stringWithFormat:@"concurrent: %d wrong, %d runs", (int)wrong, runs]);
    }
  }
  return ok;
}

- (double)keys:(NSString *)name baseline:(BOOL)old count:(int)count {
  Step(name);
  baseline = old;
  [self settle];
  NSMutableArray<NSNumber *> *times = [NSMutableArray array];
  int m = mainRuns, o = otherRuns, c = calls;
  for (int i = 0; i < count; i++) {
    mainMs = 0;
    [_input->textView insertText:@"a"];
    [self settle];
    [times addObject:@(mainMs)];
  }
  double perKey = (double)(mainRuns + otherRuns - m - o) / count;
  Say([NSString stringWithFormat:@"TIME %@ %@: %.2f calls, %.2f measured per key (main thread %.2f, other %.2f), main thread %.2f ms per key", name, old ? @"main  " : @"branch", (double)(calls - c) / count, perKey, (double)(mainRuns - m) / count, (double)(otherRuns - o) / count, Median(times)]);
  baseline = false;
  return perKey;
}

- (void)run {
  Method height = class_getClassMethod([TextMeasurementUtils class], @selector(heightOfAttributedString:maxWidth:maximumNumberOfLines:lineBreakMode:));
  realHeight = (HeightIMP)method_setImplementation(height, (IMP)CountedHeight);
  Method measure = class_getClassMethod([EnrichedTextInputView class], @selector(measureSnapshot:maxWidth:));
  branchMeasure = (SnapshotIMP)method_setImplementation(measure, (IMP)TimedMeasure);

  BOOL ok = YES;
  NSString *part = @(getenv("MEASURE_CHECK"));
  Say([@"part " stringByAppendingString:part]);
  @try {
    if ([part isEqualToString:@"heights"]) {
    NSArray *toggles = @[ @(Bold), @(Italic), @(InlineCode), @(UnorderedList), @(OrderedList), @(H1), @(H2), @(BlockQuote), @(CodeBlock) ];
    CFTimeInterval began = CACurrentMediaTime();
    int documents = 0;
    for (; documents < 400 && CACurrentMediaTime() - began < 60; documents++) {
      @autoreleasepool {
        NSString *html = RandomDocument();
        Step([NSString stringWithFormat:@"document %d: %@", documents, html]);
        [self load:html];
        Step(@"loaded");
        [self compare:html];
        UITextView *view = _input->textView;
        NSUInteger length = view.textStorage.length;
        if (length > 2) {
          NSUInteger start = Rnd((uint32_t)length - 1);
          StyleBase *style = _input->stylesDict[toggles[Rnd((uint32_t)toggles.count)]];
          Step([NSString stringWithFormat:@"toggle %@ from %lu", style.class, (unsigned long)start]);
          // whole characters only: main crashes when a style starts inside an emoji
          [style toggle:[view.textStorage.string rangeOfComposedCharacterSequencesForRange:NSMakeRange(start, 1 + Rnd((uint32_t)(length - start)))]];
          [self compare:[@"after toggle: " stringByAppendingString:html]];
        }
        view.selectedRange = NSMakeRange(view.textStorage.length, 0);
        Step(@"insert");
        [view insertText:Rnd(2) ? @"\n" : @"some more text that is long enough to wrap onto another line"];
        [self compare:[@"after typing: " stringByAppendingString:html]];
        Step(@"delete");
        [view deleteBackward];
        [self compare:[@"after delete: " stringByAppendingString:html]];
      }
    }
    // the height of an empty input depends on the typing attributes alone
    [self load:@"<html><p></p></html>"];
    for (NSNumber *size in @[ @12, @40, @12, @25 ]) {
      NSMutableDictionary *typing = [_input->textView.typingAttributes mutableCopy];
      typing[NSFontAttributeName] = [UIFont systemFontOfSize:size.doubleValue];
      [typing removeObjectForKey:NSParagraphStyleAttributeName];
      _input->textView.typingAttributes = typing;
      [self compare:[NSString stringWithFormat:@"empty, font %@", size]];
    }
    Say([NSString stringWithFormat:@"documents %d, heights compared %lu, mismatches %lu, stale heights would have been wrong %lu times", documents, (unsigned long)_compared, (unsigned long)_mismatches, (unsigned long)_staleWouldDiffer]);
    ok = _mismatches == 0 && _staleWouldDiffer > 50 && _compared > 500;

    } else if ([part isEqualToString:@"threads"]) {
    BOOL together = [self concurrent];
    Say([NSString stringWithFormat:@"8 threads at once: %@", together ? @"one measurement, same height" : @"FAILED"]);
    ok = ok && together;

    } else if ([part isEqualToString:@"screen"]) {
    NSMutableArray *sample = [NSMutableArray array];
    for (int i = 0; i < 30; i++) [sample addObject:RandomDocument()];
    baseline = true;
    int oldWrong = [self settledMismatches:sample];
    baseline = false;
    int newWrong = [self settledMismatches:sample];
    Say([NSString stringWithFormat:@"on screen after settling, 30 documents: main %d wrong, branch %d wrong", oldWrong, newWrong]);
    ok = ok && newWrong <= oldWrong;

    } else {
    // onChangeHtml is a separate cost, so it is left out of these
    _input->blockHtmlEmitting = YES;
    [_input->textView becomeFirstResponder];
    for (NSNumber *lines in @[ @100, @300 ]) {
      NSMutableString *list = [NSMutableString stringWithString:@"<html><ul>"];
      NSMutableString *mixed = [NSMutableString stringWithString:@"<html>"];
      for (int i = 0; i < lines.intValue; i++) {
        [list appendFormat:@"<li>list item number %d with text</li>", i];
        [mixed appendFormat:@"<p>line <b>bold %d</b> and <i>italic</i> text</p>", i];
      }
      [list appendString:@"</ul></html>"];
      [mixed appendString:@"</html>"];
      for (NSString *kind in @[ @"list", @"mixed" ]) {
        NSString *name = [NSString stringWithFormat:@"%@-%@", kind, lines];
        [self load:[kind isEqualToString:@"list"] ? list : mixed];
        _input->textView.selectedRange = NSMakeRange(_input->textView.textStorage.length, 0);
        double b1 = [self keys:name baseline:NO count:10];
        double m1 = [self keys:name baseline:YES count:10];
        double m2 = [self keys:name baseline:YES count:10];
        double b2 = [self keys:name baseline:NO count:10];
        ok = ok && b1 + b2 < m1 + m2;
      }
    }
    }
  } @catch (NSException *e) {
    Say([NSString stringWithFormat:@"RESULT: FAIL (exception %@: %@)", e.name, e.reason]);
    exit(1);
  }
  Say(ok ? @"RESULT: PASS" : @"RESULT: FAIL");
  exit(ok ? 0 : 1);
}

@end
