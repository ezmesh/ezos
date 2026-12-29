# Reader

Reader shows `.txt` and `.md` files for reading. Select one in
[Files](files.md). Press S there to switch to the SD card.

Reader never changes the file. To edit it, see
[Editor and Terminal](editor.md).

## Keys

- Up/Down or the trackball: scroll one line.
- Left/Right, Enter or Space: previous/next page.
- Z: cycle text size (Normal, Large, Extra large). The choice is kept
  for all books.
- Alt+M: the actions menu, with Text size.
- Back (the back-arrow key): close the book and save your position.

Paging past the end of the loaded part moves straight on to the next
part of the file, and paging back before its start returns to the
previous part. The bottom line shows how far into the file you are.

## Saved positions

The eight most recently read files are remembered, including across a
restart. If a file became shorter, Reader opens it at its new end.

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
`tools/wiki/build_wiki.py` from the ezOS source code: an index
(`name.ezwiki`) and the articles (`name.wiki.md`). Copy both into the
same folder on the SD card and select the `.ezwiki` file in Files.

Type the start of a title; the list shows up to 20 matching titles.
Search matches the beginning of titles only, not words inside them or
article text. Press Enter to move from the search field to the list,
Up/Down to pick a title and Enter to read it in the Reader, with the
same keys as above. The position in each article is remembered like a
book's. Back from the search field (when empty) closes the wiki.

## Formats that do not open

Reader opens plain text and Markdown only. It cannot open EPUB or
PDF files.
