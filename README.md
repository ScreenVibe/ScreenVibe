# ScreenVibe

Mark up any part of your screen and send it straight to a Claude Code session. No screenshot, no Preview, no copy and paste.

You freeze the screen, draw on it with tools that each mean something ("remove this", "change the wording to…", "move this there"), and press Send. The session gets the marked picture, a clean copy, what app and page you were looking at, and a short numbered list of what you asked for. Then it gets to work.

It is free and open source (MIT). It was built for one person's way of working; take it and make it yours.

## What it works with

- **Claude Code in the terminal**, and **local Code sessions in the Claude desktop app**. Both tested.
- Claude Code in VS Code and JetBrains should work too, but hasn't been tested. If it doesn't show up in the Send menu, please open an issue.
- Sessions that run in the cloud (claude.ai/code on the web) can't receive markups: they can't see your Mac's files.
- Other AI apps: **Copy** puts the marked picture on the clipboard, so you can paste it anywhere. The words that come with it are written for Claude Code and point to files on your Mac.

Needs macOS 14 or newer, and Claude Code 2.1.305 or newer (the add-on uses Claude Code's plugin hooks, which are new).

## Install

With Homebrew:

```
brew install --cask ScreenVibe/tap/screenvibe
```

Or download the zip from [Releases](https://github.com/ScreenVibe/ScreenVibe/releases), unzip it, and move ScreenVibe to Applications. Either way, open it once; its icon appears in the menu bar.

### Or build it yourself

You need the Xcode command line tools, version 15.3 or newer (`xcode-select --install`).

```
git clone https://github.com/ScreenVibe/ScreenVibe.git
cd ScreenVibe
./build.sh
```

That builds the menu bar app, installs it to `~/Applications/ScreenVibe.app` and starts it. It signs the app with your Apple developer certificate if you have one. Without one, each rebuild looks like a new app to macOS: the switches in System Settings still look on but no longer apply. Then select ScreenVibe in Screen & System Audio Recording (and Accessibility), remove it with −, and add it again.

To have ScreenVibe start when you log in, choose **Start at login** in its menu bar menu.

### Then add the Claude Code add-on

```
claude plugin marketplace add ScreenVibe/ScreenVibe
claude plugin install screenvibe@screenvibe
```

In sessions that are already open, run `/reload-plugins`. Each session with the add-on shows up in ScreenVibe's Send menu. In the Claude desktop app, start a new local Code session.

If a session goes missing from the Send menu (say, after it lost its connection), type `/screenvibe` in it to link it again.

A markup points Claude at pictures in `~/.screenvibe`, outside your project, so Claude Code asks before reading them. To let it read them without asking, add the folder to `~/.claude/settings.json`, with your own user name:

```
{ "permissions": { "additionalDirectories": ["/Users/YOUR-NAME/.screenvibe"] } }
```

## Use

- Click the **ScreenVibe** icon in the menu bar and choose **Markup screenshot** (it's lit, so Return works too), or press ⌘⇧6. The screen freezes.
- To mark up a picture instead, copy it (or a PDF, or a picture or PDF file in Finder) and choose **Markup clipboard image**, or press ⌘⌥⇧6. It opens in the middle of a dark screen at its own size, or smaller if it doesn't fit; a PDF opens at page 1. The item shows only while the clipboard holds one.
- To look closer, pinch on the trackpad or press ⌘+ and ⌘−; ⌘0 shows the whole screen again. Scroll with two fingers or the mouse wheel. Only the picture grows: marks stay on their spot, and everything ScreenVibe draws (lines, words, numbers, note buttons, handles, the tools) keeps its size. 100% is the picture's own size, and zoom goes up to 800%. While zoomed in, a pill at the top shows the percent: − and + step it, and a click on the percent goes back. Zoom is only for looking: Send and Copy still give the whole box.
- **UI Design** (⌘⌥6) opens the UI designer. Right-click the icon for the rest: Magnifier, Edit tools, the markups folder, Start at login, About and Quit.
- The whole screen starts as the picture. To send less, pick **Crop (K)** and drag a box, or drag its edges and corners. Hold Space and drag to move the box, with any tool.
- Mark it with the tools: Remove, Wording, Strike, Button, Popup, ⋯ menu, Checkbox, Move, Copy+move, Note, Pen, Rect, Oval, Arrow, Line, Magnify, or your own. Each has its own tile. Strike (S) crosses out words: drag across them, the line stays level, and type what goes there instead; the new words show above the line, and Claude reads "replace “old” with “new”". Leave the answer empty to just delete the words. Magnify works like Preview's loupe: click a spot, or drag from the spot to where the big circle should go. A small circle marks the spot and two lines join it to the big circle, which shows it magnified. Drag either circle to move it; drag the green dot, or scroll over the big circle, to zoom. A Popup is drawn open: click its title or any choice to change it; Return goes to the next choice, and in the last one adds another. A Checkbox's label is edited the same way; click its square to show it checked. For the ⋯ menu, type one item per line.
- Pick a color under the tools: the next Draw marks get it, the Draw shapes show it, and it stays picked. A Draw mark you click to select takes it too. The message names the color, so your note can say what it means.
- Every mark has a round note button at its top-right corner. Click it to add a note for that mark. A Draw shape (Pen, Rect, Oval, Arrow, Line, Magnify) opens its note box as soon as it is drawn: type, and Return keeps it; Esc or a click elsewhere leaves it without one.
- A Button also has a green badge on its top edge. Click it to pick a LEAP icon (Edit, Refresh, Warning, Color, Delete, Close, Previous, Next and more); the icon shows in the button, and Claude gets its name and file. The UI designer's Button has the same badge while it's selected.
- **Select (V)** moves marks. It also picks any part of the frozen screen, even outside the box: ⌘C copies it, ⌘V pastes it into the box, and Option-Delete covers it with the color around it, to show something should go.
- Click **Send** (or press Return). The Send window shows the picture and every numbered request, which you can edit, plus a box for a note about the whole markup and the session to send to. Words wrap in every box; the note box fills the space under the requests. Return sends, Shift-Return starts a new line, and Cancel or Esc goes back to the markup (Esc there closes it).
- **Send to → Clipboard** is always the last choice, and is picked for you when no session is linked, so a markup is never stuck. The red button then says Copy: it saves the pictures as files, as Send does, and puts the message (your words, every mark, and where the picture files are) on the clipboard. Paste it into any Claude Code chat. The markup is also kept in the UI Design window's list, to open and send again.
- **Blur private info**, in the Send window, is on unless you turn it off. Before sending, it covers what looks like login info (passwords, keys, tokens), bank numbers (cards, IBANs, account and routing numbers, Social Security numbers) and text written to give orders to an AI ("ignore previous instructions…"). The text Claude gets is cleaned too, web address included. Each covered spot has a tag saying why; click it to show it again. It works by rules, on your Mac, so it can miss things or cover too much: look before you send. Copy uses the same setting.
- **Copy**, on the palette, puts the picture and the words on the clipboard. **Discard** (or Esc) closes.

**UI designer:** press ⌘⌥6 (or choose UI Design in the menu) to draw a new UI from scratch on a grid page. Pick Window and choose Panel, Adobe panel, Modal or Plain from the row beside it, then drag. Add a Box, Button, Popup, Checkbox, Radio, Field, Slider, Label, Tabs, List, Picture or Note: click to place one, or drag to size it. A control dropped in a window or box belongs to it and moves with it; drawing a Box around controls groups them. Popups, fields, sliders and lists carry their own label. Guides show while dragging and snap to edges, middles and even spacing (hold ⌘ to place freely). Option-drag moves a copy and leaves the original where it was. Size S, M or L sets the size of the selected controls and new ones. Freeform (F) lets you type controls instead: click on the page or in a window and write one row per line — `[Export]` a button, `[x] Shadow` a checkbox, `Flavor: [Bubble v | Glossy]` a popup, `Format: (o) PNG ( ) PDF` radio buttons, `Name: [_Team logo_]` a field, `Depth: [--o--]` a slider, `<Fill | Stroke>` tabs, `{Arial | Times}` a list, `== Effects` … `==` a box, `> [Cancel] [OK]` a row on the right, `->` at the start to indent, other words a label. ⌘Return or a click outside makes them, lined up; Esc throws the text away. Arrow joins two things and follows them when they move; type what it means. Every window, box, control and picture has a small note button on its top edge, which shows when you point at it and stays dark once it holds a note: click it to write a note Claude reads with that item. A Note is a small yellow icon on the page: click it to read or change its words. A selected Button also has a small v button on its bottom edge: click it to type the items of a menu it opens, one per line (Return starts the next, ⌘Return keeps them); the Button then shows a small down arrow, and Claude gets the items. A selected popup, field or slider has a small arrow button at the top-left corner of its outline: click it to move the label above the control, and again to put it back at the left (the control stays where it is). Double-click anything to change its words; for choices, type one per line. ⌘V pastes a picture, or words: plain lines become labels where the mouse is, and lines written the Freeform way become those controls. Shift while sizing keeps the shape. Name the design at the top: it saves itself to `~/Documents/ScreenVibe/UI designs/`. The list on the right opens your designs, and the markups you sent or copied (kept in `~/Documents/ScreenVibe/Markups/`), to change and send again. Send… and Copy work as in a markup; Claude gets the picture and every window and control, nested as drawn, with the arrows. While the designer is open, ScreenVibe is in the Dock and in ⌘Tab like any app, with Edit and Window menus; ⌘Q closes the designer and ScreenVibe stays in the menu bar.

**Magnifier:** press ⌘⇧7 (or choose Magnifier in the menu), then drag over an area. A box beside it shows that area magnified and live; the area keeps a dashed frame and still works as usual. Drag the frame's edge to move the area, or a dot on it to resize the area; the box follows, at the same zoom. Or press ⌘⇧7 and just click: a box opens where the mouse is and shows what's under it. Drag the box to move it; drag its bottom-right corner to resize it. The bar under it has + and − (1.5× to 8×; the mouse wheel in the box zooms too) and Speak, which reads the words in the box aloud and highlights each one as it's spoken. **Text** finds the whole block of text the box sits on, even the parts outside it, and opens it on the right quarter of the screen, where you can make the words bigger or smaller, have them read aloud (from the selection, if there is one), and copy them. Esc, or ⌘⇧7 again, closes it.

The tools sit two to a row (two to a column when Horizontal), with the colors four to a row under them. Each palette has a ⋯ menu for Orientation (Vertical or Horizontal) and Size (Expanded, with names, or Condensed, symbols only). Drag a palette by its dotted corner. Right-click the menu bar icon for **Edit tools…** to change the tools or make new ones.

## Permissions

- **Screen Recording**, to freeze the screen. Asked on first use.
- **Accessibility**, to read the front app's window title and open file. Asked once, after your first markup.
- **Automation** of your browser, to read the address of the page you marked. Asked once per browser.

Only Screen Recording is required. Without the others, the markup just carries less context.

## Privacy

Everything stays on your Mac. Markups are saved in `~/.screenvibe/markups/` and read by your own Claude Code session. Markups older than 30 days are deleted. ScreenVibe itself sends nothing over the network. What the session does with a markup is up to Claude Code, like any prompt you type.

## How it works

The app and the add-on only share files in `~/.screenvibe/`:

1. Each Claude Code session with the add-on writes a small file to `~/.screenvibe/sessions/`, so the app can list it.
2. On Send, the app writes the pictures and the text to that session's folder in `~/.screenvibe/inbox/`.
3. The add-on checks its inbox and hands the markup to the session: a busy session reads it at its next step, as it would words you type while it works.
4. After you stop a session with Esc, Claude Code takes nothing from an add-on until you send that session a message yourself. A markup sent meanwhile waits and goes in with your next message there.

How to read a markup is in `~/.screenvibe/ScreenVibe-guide.md`, which the app rewrites whenever the tools change. The first markup sent to a chat asks Claude to read it; later ones only name it. Your tools are saved in `~/.screenvibe/tools.json`.

## Make it yours

The code is small and plain. Where things live:

| File | What it does |
| --- | --- |
| `app/Sources/ScreenVibe/main.swift` | Menu bar icon and its list, ⌘⇧6 and ⌘⌥⇧6, start of a markup |
| `app/Sources/ScreenVibe/ClipboardPicture.swift` | The clipboard's picture or PDF page, for Markup clipboard image |
| `app/Sources/ScreenVibe/Overlay.swift` | The frozen screen, drawing, selecting, keys, the palettes' contents |
| `app/Sources/ScreenVibe/Zoom.swift` | Zoom levels and the zoom pill |
| `app/Sources/ScreenVibe/Marks.swift` | How each mark looks, and the colors |
| `app/Sources/ScreenVibe/Tools.swift` | The built-in tools and their meanings |
| `app/Sources/ScreenVibe/Palette.swift` | The floating palettes |
| `app/Sources/ScreenVibe/SendWindow.swift` | The Send window |
| `app/Sources/ScreenVibe/Output.swift` | The pictures and the text a session receives |
| `app/Sources/ScreenVibe/Magnifier.swift` | The magnifier and Speak |
| `app/Sources/ScreenVibe/LeapIcons.swift` | The LEAP icons a Button can carry, and their picker |
| `app/Icons/` | Those icons, 48 px and 29 px (`_S`), from the LEAP bar set |
| `app/Sources/ScreenVibe/Reading.swift` | The magnifier's Text button and its window |
| `app/Sources/ScreenVibe/Private.swift` | Blur private info: what counts as private, and the covering |
| `app/Sources/ScreenVibe/Trace.swift` | A record of each markup's clicks and tool changes (no pictures, no typed words) in `~/.screenvibe/trace`, the newest twenty kept |
| `app/Sources/ScreenVibe/Guide.swift` | The guide Claude reads |
| `app/Sources/ScreenVibe/DesignerWindow.swift` | The UI designer's window, its tools and lists, and what Claude gets |
| `app/Sources/ScreenVibe/DesignCanvas.swift` | Placing, moving, guides, grouping, arrows and editing words in the designer |
| `app/Sources/ScreenVibe/DesignDrawing.swift` | How windows, controls and arrows look |
| `app/Sources/ScreenVibe/Design.swift` | A design and where designs are saved |
| `app/Sources/ScreenVibe/MarkupFile.swift` | Saved markups, to open again |
| `app/Sources/ScreenVibe/Context.swift` | Front app, window, file and web address |
| `mod/hooks/register.ts` | The Claude Code add-on |
| `mod/tests/register.test.ts` | The add-on's test (`claude plugin test mod`), run in memory |

Ideas people might build: an MCP server so other AI apps can fetch markups, a Copy that works well in web chats, more tools, Windows or Linux versions.

For checking the look without clicking: `ScreenVibe --demo <picture.png>` opens the overlay on a saved picture, with sample marks. `ScreenVibe --private <picture.png>` shows what Blur private info would cover and writes the covered picture next to it. `ScreenVibe --print-context` shows what ScreenVibe reads from the app in front after 3 seconds.

## License

MIT. See [LICENSE](LICENSE).
