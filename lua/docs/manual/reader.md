# Reader

Open a .txt or .md file from Files (press S to select SD).
Reader opens without modifying the book. Use Open in -> Text Editor to edit.

Up/Down or the trackball scroll by a page; Space advances a page.
Left/Right select the previous/next 2 KB section. The bottom counter shows
section number and total. Back exits and saves your position. The eight
most recently read files are remembered, including across restart.

Settings -> Display -> Large text changes the reading font size.
Non-ASCII bytes are replaced with question marks. Markdown is rendered
within each section; formatting spanning section boundaries may be split.
Files larger than RAM are supported because only one section is loaded.
An empty file shows an empty page. If a file changes, its saved position
is clamped to its new length; use Left to return toward the beginning.

EPUB and a searchable offline wiki title index are not yet supported.
