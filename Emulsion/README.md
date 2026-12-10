# Emulsion

Emulsion is an iPhone film camera: a real spectral film simulation, live in the viewfinder, behind an interface that gets out of the way. The brand is clean, modern and calm. The photo is always the loudest thing on screen; the interface is quiet, dark while you shoot and light while you browse.

## Principles

1. **The photo leads.** Chrome is neutral (`bg`, `surface`, `ink`). Colour in the interface comes from one accent, `amber`, and from the photos themselves.
2. **One thumb.** Everything you need while shooting sits in the bottom third of the screen, within reach of the thumb holding the phone. Every control is at least `tap-min` (44 px).
3. **Three places, always visible.** Camera, Shelf and Roll live in one pill tab bar at the bottom. Develop opens from a photo, never from the tab bar. Nothing is more than two taps away.
4. **Show, don't name.** Stocks are chosen by looking: every tile previews your own scene. Settings use sliders with a visible default, not numbers to type.
5. **Film details, used lightly.** The mono `edge` style (uppercase, tracked) borrows the printing on a film's edge for counters and codes. It decorates numbers, never sentences.

## Voice

Short, plain, sentence case. Name things the way a photographer would: "Load a roll", "Develop", "Push +1". No exclamation marks, no emoji, no hype.

| Do | Don't |
| --- | --- |
| "Load Portra 400" | "Awesome vintage filter!" |
| "Golden skin tones, soft contrast." | "The perfect look for every moment" |
| "Clean your lens for a sharper shot." | "Oops! Something's wrong" |

Stock names: use the real name with a no-affiliation notice, or the aliases decided for the App Store release. Never draw a manufacturer's box art or logo.

## Colour

Two themes. **Dark (camera)** is the default and the first theme: the camera, the viewfinder and Develop. **Light (library)** is for Shelf and Roll when the system is in light mode.

- Grounds: `bg` behind everything, `surface` for cards and sheets, `surface-raised` for controls at rest.
- Text: `ink` and `ink-muted`, both at least 4.5:1 on `bg`, `surface` and `surface-raised` in both themes.
- Accent: `amber` marks the one active thing: the shutter ring, the loaded roll, the active tab, a slider's fill, the focus ring. Text on an amber fill is `on-amber`. A selected chip is `amber-soft` with `amber-ink` text.
- Edges: `line` for hairline dividers, `line-strong` (3:1) for control and tile borders.
- Layer colours `layer-cyan`, `layer-magenta`, `layer-yellow` belong to the logo and to the shelf's category dots. They never carry state or text.
- `danger` only for errors and deleting.

## Type

The system font (SF Pro on iPhone) in six interface styles, plus SF Mono for two film-edge styles. Use Dynamic Type sizes in the app; the tokens are the default (Large) size. `display` appears at most once per screen. `readout` uses tabular figures so values don't jump while a slider moves.

## Layout and shape

- Side margins `space-4`; sections `space-6` apart; tiles and chips `space-2` apart.
- Corners: `radius-sm` chips and thumbnails, `radius-md` tiles and cards, `radius-lg` sheets and the viewfinder frame, `radius-pill` the tab bar, roll chips and segmented controls. The shutter is a circle.
- Flat by default. Only bottom sheets carry `shadow-sheet`.
- Motion: short and physical (200–300 ms ease-out). Loading a roll plays a film-advance slide with a light haptic. Respect Reduce Motion.

## Screens

- **Camera:** full-bleed viewfinder with `radius-lg` corners; top row = flash, frame counter (`edge`), flip; bottom = the roll strip (five roll chips), the shutter centred, the last-shot thumbnail left, lens toggle right; the tab bar under them.
- **Shelf:** `display` title, a search field, category chips, then a two-column grid of stock tiles grouped by feel.
- **Roll:** a contact-sheet grid of shots with `radius-sm` thumbnails; best frames get an amber ring.
- **Develop:** the photo on top; four sliders up front (Exposure, Warmth, Grain, Halation); a Lab sheet holds print, paper, couplers and borders.

## Iconography

SF Symbols for system actions; Emulsion's own 24 px line icons (1.75 stroke, round caps) for Camera, Shelf, Roll, Develop, Flip and Bag. Icons are `ink` at rest and `amber` when active.

## Accessibility

Every pair above is checked at 4.5:1 for text and 3:1 for control borders and the focus ring in both themes. Support Dynamic Type, VoiceOver labels on every icon button ("Shutter", "Load Portra 400"), and Reduce Motion.
