#!/bin/bash
# Makes renamed copies of the serializer: main's, and a deliberately wrong one
# that skips tag handling between runs with equal style sets.
set -euo pipefail
MAIN=fc4e0a773a39e284799b397c19ed91bd94a368bb
for ext in h mm; do
  git show "$MAIN:ios/htmlParser/HtmlParser.$ext" | perl -pe 's/\bHtmlParser\b/HtmlParserOld/g' > "ios/ci/HtmlParserOld.$ext"
  perl -0pe 's/\bHtmlParser\b/HtmlParserNaive/g; s/\} else if \(!newLine/}\n    if (!newLine/' "ios/htmlParser/HtmlParser.$ext" > "ios/ci/HtmlParserNaive.$ext"
done
grep -q '^    if (!newLine' ios/ci/HtmlParserNaive.mm
! grep -q 'activeStylesInRange' ios/ci/HtmlParserOld.mm
