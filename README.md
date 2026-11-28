# Folio

A keyboard-driven PDF reader written in Zig, on GTK4, libadwaita and Poppler.

## Features

- Continuous scrolling with smooth animation, drop shadows and HiDPI rendering.
- Background rendering with prefetching and a bounded page cache.
- Vim-style keys, count prefixes ("12G", "5j") and a ":" command bar with completion.
- Incremental search with smart case. Matches are highlighted and you move between them with n and N.
- Outline (table of contents) sidebar that you can use from the keyboard.
- Night mode that recolors pages to light ink on dark paper and keeps images readable.
- Remembers page, scroll offset, zoom and fit for each file. Remembers night mode globally.
- Follows the system light/dark style and accent color. Supports drag-and-drop and opening files with a file dialog.

## Requirements

- Zig 0.17
- GTK 4, libadwaita 1.5 or later, poppler-glib, and pkg-config

## Build and run

    zig build -Doptimize=ReleaseSafe
    ./zig-out/bin/folio paper.pdf

Run the unit tests:

    zig build test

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
| : | Command bar |
| t, Tab, F9 | Toggle the outline |
| i, Ctrl-r | Toggle night mode |
| F, F11 | Fullscreen |
| b | Hide or show the header bar |
| o, Ctrl-o | Open a file |
| R | Reload |
| ?, F1 | Keyboard shortcuts |
| Esc | Cancel or clear the search |
| q, Ctrl-q | Quit |

Most motions accept a count, for example 5j or 3n.

## Commands

Type ":" and then a command. Unique prefixes work, and Tab completes.

    :goto 12          :zoom 150        :fit-width   :fit-page
    :find beta        :open [path]     :reload      :outline
    :recolor          :theme system|light|dark      :fullscreen
    :help             :quit

## Layout

    src/main.zig       entry point and test root
    src/app.zig        window, header bar, sidebar, command bar, key dispatch
    src/viewer.zig     page canvas: scrolling, zoom, render cache, search
    src/document.zig   Poppler wrapper: pages, outline, search, rendering, recolor
    src/layout.zig     continuous page layout math (pure, tested)
    src/keymap.zig     key and count state machine (pure, tested)
    src/commands.zig   command-bar parser and completion (pure, tested)
    src/session.zig    per-file session in ~/.local/state/folio/session.ini
    src/style.css      custom styling
