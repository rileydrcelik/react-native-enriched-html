// CI only: compares the serializer on this branch with the one on main, inside
// the running example app. Not part of any pull request.
#import "EnrichedTextInputView.h"
#import "HtmlParserNaive.h"
#import "HtmlParserOld.h"
#import "htmlParser/HtmlParser.h"
#import "interfaces/StyleHeaders.h"
#import <QuartzCore/QuartzCore.h>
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

@interface SerializerCheck : NSObject
@end

@implementation SerializerCheck {
  EnrichedTextInputView *_input;
  NSUInteger _compared;
  NSUInteger _mismatches;
  NSUInteger _naiveMismatches;
  NSMutableDictionary<NSString *, NSNumber *> *_seen;
}

+ (void)load {
  if (getenv("SERIALIZER_CHECK") == nullptr) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    static SerializerCheck *check;
    check = [SerializerCheck new];
    [check waitForInput:0];
  });
}

- (void)waitForInput:(int)attempt {
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      _input = FindInput(window);
      if (_input) break;
    }
    if (_input) break;
  }
  if (_input && _input->config) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self run]; });
  } else if (attempt > 120) {
    Say(@"RESULT: FAIL (editor never appeared)");
    exit(1);
  } else {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ [self waitForInput:attempt + 1]; });
  }
}

- (void)load:(NSString *)html {
  [_input->parser replaceWholeFromHtml:[_input->parser initiallyProcessHtml:html] ?: html];
}

- (void)compareRange:(NSRange)range label:(NSString *)label {
  for (int preserve = 0; preserve < 2; preserve++) {
    NSString *before = [HtmlParserOld parseToHtmlFromRange:range host:_input preserveLinkTypes:preserve];
    NSString *after = [HtmlParser parseToHtmlFromRange:range host:_input preserveLinkTypes:preserve];
    NSString *naive = [HtmlParserNaive parseToHtmlFromRange:range host:_input preserveLinkTypes:preserve];
    _compared++;
    if (![before isEqualToString:naive]) _naiveMismatches++;
    if (![before isEqualToString:after]) {
      if (_mismatches++ < 5) Say([NSString stringWithFormat:@"MISMATCH %@ %@\n--- main\n%@\n--- branch\n%@", label, NSStringFromRange(range), before, after]);
    }
    for (NSString *tag in @[ @"<b>", @"<i>", @"<u>", @"<s>", @"<code>", @"<a ", @"</a><a ", @"<mention", @"<img", @"/><img", @"<span", @"</span><span", @"<ul>", @"<ol>", @"checkbox", @"li checked", @"<blockquote>", @"<codeblock>", @"<h1", @"<h6", @"text-align", @"<br>" ]) {
      if ([after containsString:tag]) _seen[tag] = @(_seen[tag].intValue + 1);
    }
  }
}

- (void)compareAll:(NSString *)label {
  NSUInteger length = _input->textView.textStorage.length;
  [self compareRange:NSMakeRange(0, length) label:label];
  for (int i = 0; i < 4 && length > 1; i++) {
    NSUInteger start = Rnd((uint32_t)length);
    [self compareRange:NSMakeRange(start, 1 + Rnd((uint32_t)(length - start))) label:label];
  }
}

- (void)swap {
  SEL sel = @selector(parseToHtmlFromRange:host:preserveLinkTypes:);
  method_exchangeImplementations(class_getClassMethod([HtmlParser class], sel), class_getClassMethod([HtmlParserOld class], sel));
}

- (double)medianKeystroke {
  NSMutableArray<NSNumber *> *times = [NSMutableArray array];
  for (int i = 0, n = _input->textView.textStorage.length > 5000 ? 7 : 15; i < n; i++) {
    CFTimeInterval start = CACurrentMediaTime();
    [_input->textView insertText:@"a"];
    [times addObject:@((CACurrentMediaTime() - start) * 1000)];
    // let the scheduled relayout and events through before the next key
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
  }
  return Median(times);
}

- (void)benchmark:(NSString *)name html:(NSString *)html {
  [self load:html];
  [self compareAll:name];
  NSRange all = NSMakeRange(0, _input->textView.textStorage.length);
  NSMutableArray *olds = [NSMutableArray array], *news = [NSMutableArray array];
  for (int i = 0, n = all.length > 5000 ? 7 : 15; i < n; i++) {
    CFTimeInterval a = CACurrentMediaTime();
    [HtmlParserOld parseToHtmlFromRange:all host:_input preserveLinkTypes:NO];
    CFTimeInterval b = CACurrentMediaTime();
    [HtmlParser parseToHtmlFromRange:all host:_input preserveLinkTypes:NO];
    CFTimeInterval c = CACurrentMediaTime();
    [olds addObject:@((b - a) * 1000)];
    [news addObject:@((c - b) * 1000)];
  }
  Say([NSString stringWithFormat:@"TIME serialize %@ (%lu chars): main %.2f ms, branch %.2f ms", name, (unsigned long)all.length, Median(olds), Median(news)]);

  [_input->textView becomeFirstResponder];
  _input->textView.selectedRange = NSMakeRange(all.length, 0);
  // branch, main, main, branch, so growth or warm up does not favour one side
  double b1 = [self medianKeystroke];
  [self swap];
  double m1 = [self medianKeystroke], m2 = [self medianKeystroke];
  [self swap];
  double b2 = [self medianKeystroke];
  Say([NSString stringWithFormat:@"TIME keystroke %@: main %.2f / %.2f ms, branch %.2f / %.2f ms", name, m1, m2, b1, b2]);
}

- (void)run {
  _seen = [NSMutableDictionary dictionary];
  @try {
    [self load:@"<html><p><a href=\"https://a.example\">one</a><a href=\"https://b.example\">two</a></p></html>"];
    Say([HtmlParser parseToHtmlFromRange:NSMakeRange(0, _input->textView.textStorage.length) host:_input]);
    [self compareAll:@"adjacent links"];

    NSArray *toggles = @[ @(Bold), @(Italic), @(Underline), @(Strikethrough), @(InlineCode), @(UnorderedList), @(OrderedList), @(H2), @(BlockQuote), @(CodeBlock) ];
    CFTimeInterval began = CACurrentMediaTime();
    int documents = 0;
    for (; documents < 400 && CACurrentMediaTime() - began < 60; documents++) {
      @autoreleasepool {
        NSString *html = RandomDocument();
        [self load:html];
        [self compareAll:html];
        NSUInteger length = _input->textView.textStorage.length;
        if (length > 2) {
          NSUInteger start = Rnd((uint32_t)length - 1);
          StyleBase *style = _input->stylesDict[toggles[Rnd((uint32_t)toggles.count)]];
          [style toggle:NSMakeRange(start, 1 + Rnd((uint32_t)(length - start)))];
          [self compareAll:[@"after toggle: " stringByAppendingString:html]];
        }
      }
    }
    Say([NSString stringWithFormat:@"documents %d, comparisons %lu, mismatches %lu, broken-version mismatches %lu", documents, (unsigned long)_compared, (unsigned long)_mismatches, (unsigned long)_naiveMismatches]);

    Say([NSString stringWithFormat:@"seen %@", _seen]);
    for (NSNumber *lines in @[ @100, @300 ]) {
      NSMutableString *list = [NSMutableString stringWithString:@"<html><ul>"];
      NSMutableString *mixed = [NSMutableString stringWithString:@"<html>"];
      for (int i = 0; i < lines.intValue; i++) {
        [list appendFormat:@"<li>list item number %d with text</li>", i];
        [mixed appendFormat:@"<p>line <b>bold %d</b> and <i>italic</i> text</p>", i];
      }
      [list appendString:@"</ul></html>"];
      [mixed appendString:@"</html>"];
      [self benchmark:[NSString stringWithFormat:@"list-%@", lines] html:list];
      [self benchmark:[NSString stringWithFormat:@"mixed-%@", lines] html:mixed];
    }
  } @catch (NSException *e) {
    Say([NSString stringWithFormat:@"RESULT: FAIL (exception %@: %@)", e.name, e.reason]);
    exit(1);
  }
  BOOL ok = _mismatches == 0 && _naiveMismatches > 0 && _compared > 1000;
  Say(ok ? @"RESULT: PASS" : @"RESULT: FAIL");
  exit(ok ? 0 : 1);
}

@end
