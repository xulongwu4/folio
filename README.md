# Folio

A keyboard-driven PDF and DjVu reader written in Zig, on GTK4, libadwaita,
Poppler and DjVuLibre.

## Features

- Opens DjVu files as well as PDFs, with the outline, search and text
  selection from the DjVu hidden text layer. See [DjVu](#djvu).
- Continuous scrolling with smooth animation, drop shadows and HiDPI rendering.
- Pages render on a worker thread, with prefetching and a bounded page
  cache, so scrolling and zooming never wait for Poppler.
- Rendered pages are GPU textures: GTK composites pages, shadows and
  highlights on the GPU (Vulkan or OpenGL), and only the annotation
  overlay is drawn with cairo.
- Vim-style keys, count prefixes ("12G", "5j") and a ":" command bar with completion.
- Incremental search with smart case. Matches are highlighted and you move between them with n and N.
- Outline (table of contents) sidebar that you can use from the keyboard.
- Bookmarks with optional titles and vim-style marks, saved for each file, with a sidebar list and a ribbon on bookmarked pages. See [Bookmarks](#bookmarks).
- Links (PDF): click a link, or press f and type its label, to follow it. Rest the
  pointer on a link to a page, or press p and type its label, to preview
  where it leads at the document's zoom. Scroll the preview with the wheel
  or the scroll keys, and click it to go there. A link to a figure or table
  shows the whole figure or table with its caption, smaller if it does not fit.
- Page thumbnails in the sidebar and in a full-window overview grid, and a
  thumbnailer so file managers can show PDF previews.
- Tabs, and vim-style split panes inside each tab. See [Tabs and panes](#tabs-and-panes).
- Annotations: highlight, underline, strike out, sticky notes, text boxes, freehand pen and marker, lines, arrows, rectangles and ellipses, in six colors, with undo and redo. See [Annotations](#annotations).
- Night mode that recolors pages to light ink on dark paper and keeps images readable.
  The recoloring is a GPU color transform, so it switches on at once without
  rendering pages again.
- Remembers page, scroll offset, zoom and fit for each file. Remembers night mode globally.
- A config file for colors, night-mode paper, view and annotation defaults and key bindings, applied live. See [Configuration](#configuration).
- Follows the system light/dark style and accent color. Supports drag-and-drop and opening files with a file dialog.

## Requirements

- Zig 0.17
- GTK 4, libadwaita 1.5 or later, poppler-glib, djvulibre (ddjvuapi), and pkg-config.
  On Solus, install djvulibre-devel for the djvulibre headers.

## Build and run

    zig build -Doptimize=ReleaseSafe
    ./zig-out/bin/folio paper.pdf

Run the unit tests:

    zig build test

To add Folio to your application launcher, install it with its desktop entry
and icon:

    zig build -Doptimize=ReleaseSafe --prefix ~/.local

## Keys

| Keys | Action |
| --- | --- |
| j k h l, arrows | Scroll |
| Ctrl-d / Ctrl-u | Half page down / up |
| Space / Shift-Space, Ctrl-f / Ctrl-b, PgDn / PgUp | Screen down / up |
| J / K, ] / [ | Next / previous page |
| gg / G, Home / End | First / last page |
| NG | Go to page N |
| + / -, Ctrl-= / Ctrl--, Ctrl-0 | Zoom in / out / reset |
| s / a | Fit width / fit page |
| / then n / N | Search, then next / previous match |
| f, then a label | Follow a link |
| p, then a label | Preview where a link leads |
| : | Command bar |
| t, Tab, F9 | Toggle the outline |
| P | Toggle the page thumbnails in the sidebar |
| O | Toggle the overview grid of all pages |
| M | Bookmark this place, or remove its bookmark |
| gb / gB | Next / previous bookmark |
| m, then a letter | Set a mark |
| ' or `, then a letter | Go to a mark |
| B | Toggle the bookmarks in the sidebar |
| i | Toggle night mode |
| F, F11 | Fullscreen |
| b | Hide or show the header bar |
| o, Ctrl-o | Open a file |
| R | Reload |
| ?, F1 | Keyboard shortcuts |
| Esc | Close the link preview, cancel, or clear the search |
| q | Close the pane (the tab closes with its last pane) |
| Ctrl-q | Close the window |

Most motions accept a count, for example 5j or 3n.

## Thumbnails

`P` shows small pages in the sidebar, and `O` fills the pane with a grid
of all pages. Both show annotations and follow night mode. The current page
has an accent outline.

| Keys | Action |
| --- | --- |
| h j k l, arrows | Move the cursor |
| Ctrl-d / Ctrl-u, Space / Shift-Space | Move half a screen / a screen |
| gg, G, NG | First, last or page N |
| Enter, click | Open the page |
| + / - , Ctrl+scroll | Larger / smaller thumbnails |
| Esc, P or O | Go back to the page |

Set the overview thumbnail size with `thumbnail-size` in the `[view]`
section of the config file.

### File manager previews

`zig build --prefix ~/.local` also installs
`share/thumbnailers/folio.thumbnailer`, which lets file managers that follow
the freedesktop thumbnailer spec (Nautilus, Nemo, Caja and others) render
PDF and DjVu previews with `folio --thumbnail SIZE INPUT OUTPUT`. The preview shows
the first page with the annotations saved in the PDF. If another PDF
thumbnailer, such as Evince's, is installed too, the file manager picks one
of them. Clear `~/.cache/thumbnails` to make it render previews again.

## DjVu

Folio opens DjVu files with the same keys as PDFs. It reads the outline
and the hidden text layer, so search, text selection and
copying work when the file has a text layer. DjVu text is stored per word,
so Folio splits each word evenly into characters.

All annotation tools work on DjVu files, but DjVu cannot hold them: the
sidecar file in ~/.local/state/folio/annotations/ is their only copy.
Ctrl-s and :write report this instead of saving.

## Tabs and panes

Each tab holds one or more panes. Split a pane to see two places in the
same document, or another document next to it. Panes that show the same
file share the document and its annotations, so an edit in one pane shows
in the other at once. Each pane keeps its own page, zoom and search.

| Keys | Action |
| --- | --- |
| Ctrl-w v / Ctrl-w s | Split the pane side by side / top and bottom |
| Ctrl-w h j k l, Ctrl-w arrows | Move to the pane in that direction |
| Ctrl-w w / Ctrl-w W | Next / previous pane |
| Ctrl-w q, Ctrl-w c | Close the pane |
| Ctrl-w o | Close the other panes in the tab |
| Ctrl-w = | Make the panes equal in size |
| Ctrl-t | New tab |
| gt / gT, Ctrl-PgDn / Ctrl-PgUp | Next / previous tab |
| Ngt, Ctrl-1 to Ctrl-9 | Go to tab N |

The sidebar, header and command bar follow the active pane, which has an
accent outline when the tab is split. Running folio with a file while a
window is open adds a tab to that window. You can drag tabs between windows.

To save a row, put the tabs in the header bar in place of the window title
when there are two or more tabs: set `tabs-in-header = auto` in the
`[view]` section of the config, or toggle it with `:tabsheader`. The page
pill and the tab's tooltip then show the page, zoom and search status.

## Bookmarks

A bookmark records a page and the scroll offset inside it. Press M to
bookmark the place at the top of the view, and M again at that place to
remove the bookmark. `:bookmark title` adds a bookmark with a title, or
renames the bookmark at this place. `:delbookmark` removes it. A bookmark
without a title is listed as "Page N".

gb and gB go to the next and previous bookmark, and wrap around at the
ends of the document. They accept a count.

A mark is a bookmark with a letter. Press m and a letter (a-z, A-Z) to set
the mark at this place, and ' or ` and the letter to return to it. Setting
a mark again moves it. Marks belong to the file; uppercase letters are not
global.

B or `:bookmarks` opens the Bookmarks page of the sidebar. Move with j and
k, press Enter to go to a bookmark, and d, x or Delete to remove it.
Bookmarked pages have a ribbon at their right edge in the viewer, and at
the top of their thumbnail.

Folio saves bookmarks in the sidecar file of the document, next to its
annotations (see below). They are not written into the PDF, and they do
not make the document "Edited". When the PDF changes on disk, the
bookmarks of its path stay.

## Annotations

Folio supports highlights, underlines, strike-outs, sticky notes, text boxes
(free text), and drawings: freehand pen and marker strokes, lines, arrows,
rectangles and ellipses.

Folio saves annotations automatically to a sidecar file in
~/.local/state/folio/annotations/, so the PDF stays unchanged until you
write them into it with Ctrl-s or :write. The subtitle shows "Edited"
while there are annotations that are not in the PDF yet. When you open a
PDF that already has annotations of these types, Folio imports them.

The sidecar file is named after the SHA-256 of the PDF's contents, so the
annotations follow the PDF when you move, rename or copy it. Copies with
the same contents share one set of annotations. Saving into the PDF changes
its contents, and Folio renames the sidecar to match. If another program
changes the PDF while it has unsaved annotations, Folio finds them by the
file's path, shows a notice and keeps them.

Select text with the keyboard:

1. Press v. Labels appear on the words on screen.
2. Type the label of the word where the selection starts.
3. Extend the selection with h l (character), w b e (word), j k (line) and 0 $ (line start and end). Press o to move the other end.
4. Press a to highlight, u to underline, x to strike out or n to highlight and add a note. Press y to copy the text, or Esc to cancel.

You can also select text by dragging with the mouse, double-clicking a word
or triple-clicking a line. A toolbar with the same actions and the colors
appears next to the selection.

| Keys | Action |
| --- | --- |
| v | Select text by word labels |
| c | Add a sticky note at a labeled word (right-click also adds one) |
| T | Add a text box at a labeled word |
| D | Draw mode; see [Drawing](#drawing) |
| 1 to 6 | Pick a color, or recolor the selected annotation |
| e | Edit the note of the selected annotation |
| d, Delete | Delete the selected annotation |
| u, Ctrl-z | Undo |
| Ctrl-r, Ctrl-Shift-z | Redo |
| A | Notes tab of the sidebar, which lists the annotations (j k move, Enter jumps, e edits, d deletes) |
| Ctrl-s | Save the annotations into the PDF |

Click an annotation to select it. In the note editor, Ctrl-Enter saves and Esc cancels.

An annotation with a note has a translucent dark flag on its top-right corner. Rest the pointer
on it to read the note in a tooltip. Clicking it shows the note above its
color and edit buttons.

### Drawing

Press D to enter draw mode. A toolbar at the top of the pane shows the
tool, the colors and the line width; click it or use the keys below. Drag
on the page to draw. Esc, D or Done ends draw mode. Other keys keep their
normal meaning, so you can scroll and zoom while drawing.

| Keys | Tool or action |
| --- | --- |
| p | Pen: freehand strokes |
| m | Marker: wide strokes that tint the page like a highlighter |
| l | Line |
| a | Arrow |
| r | Rectangle |
| o | Ellipse |
| e | Eraser: removes the strokes and shapes it touches |
| [ / ] | Thinner / thicker line |
| 1 to 6 | Color |
| Shift while dragging | Straight lines at 45° steps; squares and circles |
| u, Ctrl-r | Undo and redo; an eraser drag is one step |
| Esc | Leave draw mode |

Freehand strokes are smoothed, and their width follows the pressure of a
tablet pen. The eraser end of a tablet pen erases. Strokes drawn one after
another with the same tool, color and width form one annotation.

Click a drawing to select it. Drag it to move it, drag a handle to resize
or reshape it, press 1 to 6 to recolor it and [ or ] to change its width.
H J K L nudge it.

When you save into the PDF, pen and marker strokes, lines and arrows become
ink annotations (the marker at 45% opacity), rectangles become square
annotations and ellipses circle annotations. Other viewers show them; lines
and arrows come back as freehand strokes when Folio imports them, and
pressure widths become an even width.

### Text boxes

Text boxes put your own text on the page. You type it directly on the page.

1. Press T and type the label of a word. You can also double-click an empty spot on a page.
2. Type the text. Enter starts a new line.
3. Press Esc or Ctrl-Enter, or click elsewhere, to finish. A box left empty is removed.

While you type:

| Keys | Action |
| --- | --- |
| Ctrl-1 to Ctrl-6, Ctrl-0 | Text color from the palette, or black |
| Ctrl-= / Ctrl-- | Larger / smaller text |
| Ctrl-b | Cycle the box style: no box, filled, bordered |
| Ctrl-f | Cycle the font: system, document, serif, monospace |

With a text box selected:

| Keys | Action |
| --- | --- |
| e, double-click | Edit the text |
| < / > | Smaller / larger text |
| B | Cycle the box style |
| 1 to 6, 0 | Text color |
| H J K L, Shift-arrows | Move the box (also works for notes and ink) |

You can also drag a box to move it. Drag its right edge to set a fixed width;
the text then wraps inside the box. A new box grows with the text until you do.
New text boxes use the system interface font (the font GTK uses, such as
"Sans"). Each box keeps its own font. To use another installed font, type
`:font <family>` (Tab completes family names) or click a box and choose
"Font…". `:font` changes the selected box and the font for new boxes;
`:font system`, `:font serif` and `:font monospace` pick those defaults.

Text boxes are saved into the PDF as standard FreeText annotations. Folio also
writes an appearance for each box with the glyphs it uses from its font
embedded, so other PDF viewers show the same font and line breaks. If that
step fails (for example in an encrypted PDF), Folio says so; the boxes are
still saved, and other viewers draw them in a standard font.

## Configuration

Folio reads `~/.config/folio/config.ini`. Set `FOLIO_CONFIG` to use another
file. Run `:config` to open the file in your editor; Folio first writes a
template that lists every setting, with its default, commented out.

Folio watches the file and applies changes to all windows when you save
it. `:config reload` reloads it by hand. Errors show as a toast with the
line number, and the rest of the file still applies.

| Section | Settings |
| --- | --- |
| `[view]` | theme, fit, zoom, smooth scrolling, scroll and zoom steps, page gap and margin, hint characters, overview thumbnail size, tabs in the header bar |
| `[colors]` | page background (light and dark), search matches, the current match, the selection, hints |
| `[night]` | night mode at start (remember, on, off), paper and ink colors, highlight opacity |
| `[annotations]` | the six palette colors, the default color, highlight opacity |
| `[text]` | text box font, size, color and box style |
| `[draw]` | pen and marker widths, smoothing (0 to 6 passes), tablet pressure |
| `[keys]`, `[visual-keys]`, `[draw-keys]` | key bindings, in vim notation |

Colors are `#rrggbb`. A color can also be `accent`, and can take an opacity
such as `#ffd600 38%`. A binding replaces all default keys of its action.
An empty value unbinds the action. A key you bind moves from the action it
had before.

    [night]
    start = on
    paper = #f4ecd8
    ink = #3b3024

    [colors]
    background-dark = #101010

    [keys]
    next-page = <C-n> J
    close-pane = <C-w>q
    search = / <C-f>

## Commands

Type ":" and then a command. Unique prefixes work, and Tab completes.

    :goto 12          :zoom 150        :fit-width   :fit-page
    :find beta        :open [path]     :reload      :outline
    :recolor          :theme system|light|dark      :fullscreen
    :help             :quit            :quitall
    :tabnew [path]    :tabclose        :split [path]    :vsplit [path]
    :tabsheader [auto|never]
    :close            :only
    :write [path]     :annotations     :color yellow|green|blue|pink|orange|purple
    :pages            :overview
    :bookmark [title] :bookmarks       :delbookmark
    :draw             :font [family]   :config [edit|reload]

## Layout

    src/main.zig       entry point and test root
    src/app.zig        windows, tabs and split panes, sidebar, command bar,
                       key dispatch
    src/book.zig       an open document shared by panes: outline, annotations,
                       bookmarks, sidecar file, export
    src/viewer.zig     page canvas: scrolling, zoom, render cache, search
    src/canvas.zig     GtkWidget subclass that draws with GtkSnapshot render nodes
    src/render.zig     worker thread that renders pages into GPU textures
    src/thumbs.zig     thumbnail grid for the sidebar and the overview
    src/thumbnailer.zig  "folio --thumbnail" for file managers
    src/document.zig   Poppler and DjVu wrapper: pages, outline, search, rendering, recolor,
                       annotation import and export
    src/djvu.zig       DjVuLibre wrapper: page sizes, rendering, hidden text, outline
    src/freetext.zig   text box layout, fonts and drawing
    src/pdfap.zig      text box appearance streams with embedded font subsets
    src/annotations.zig  annotation model, undo/redo store, JSON sidecar (tested)
    src/bookmarks.zig  bookmarks and marks of a document (pure, tested)
    src/text.zig       page text: hit testing, motions, selection quads, hints (tested)
    src/layout.zig     continuous page layout math (pure, tested)
    src/keymap.zig     key and count state machine (pure, tested)
    src/commands.zig   command-bar parser and completion (pure, tested)
    src/config.zig     config file: parsing, defaults, template (tested)
    src/session.zig    per-file session in ~/.local/state/folio/session.ini
    src/style.css      custom styling

## License

Folio is free software under the GNU General Public License, version 3 or (at
your option) any later version. See [LICENSE](LICENSE). Poppler and DjVuLibre,
which it uses, are also under the GPL.
