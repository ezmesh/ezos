# Reader

Open a .txt or .md file from Files (press S to select SD).
Reader opens without modifying the book. Use Open in -> Text Editor to edit.

## Keys

- Up/Down or the trackball: scroll one line.
- Left/Right, Enter or Space: previous/next page.
- Z: cycle text size (Normal, Large, Extra large). The choice is kept
  for all books.
- Back: close the book and save your position.

Paging past the end of the loaded part moves straight on to the next
part of the file, and paging back before its start returns to the
previous part. The bottom line shows how far into the file you are.

## Positions

The eight most recently read files are remembered, including across a
restart. If a file changes, its saved position is clamped to its new
length.

## Large files

Only about 4 KB of the file is in memory at a time, so books of any size
open. Parts are split at line breaks, so a line or a Markdown heading is
never cut in half; formatting that spans several lines (lists, code
blocks) may still be split at a part boundary.

## Characters

The screen fonts only draw plain ASCII. Dashes, curly quotes, ellipses,
bullets and arrows are shown as their ASCII look-alikes, and accented
Latin letters lose their accent (an accented e shows as e, the German
sharp s as ss).
Other non-ASCII characters (Greek, Cyrillic, emoji) show as "?".

## Offline wiki

A wiki is a pair of files made on a computer with
tools/wiki/build_wiki.py: an index (name.ezwiki) and the articles
(name.wiki.md). Copy both into the same folder on the SD card and open
the .ezwiki file from Files.

Type the start of a title; the list shows up to 20 matching titles.
Search matches the beginning of titles only, not words inside them or
article text. Press Enter to move from the search field to the list,
Up/Down to pick a title and Enter to read it in the Reader, with the
same keys as above. The position in each article is remembered like a
book's. Back from the search field (when empty) closes the wiki.

EPUB is not yet supported.
