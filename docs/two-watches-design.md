# Two watches: the design of record

How the app shows two watches, and how a second one is added. Roger chose direction **C, "The watch
in use"**, on 2026-12-26, with one change: the list of watches to add is B's. A and B were not
chosen. All three are kept, marked, in [`docs/mockups/two-watches/`](mockups/two-watches/index.html);
[compare.png](mockups/two-watches/compare.png) has them on one sheet and
[contact-C.png](mockups/two-watches/contact-C.png) has every state of the chosen one.

How the app decides which watch records is not here. This is what the person sees.

## The rules

1. **The watch in use is the subject. The other is one quiet line.** A screen answers, in order: is
   it recording, from which watch, is the other one fine.
2. **A swap needs nothing from the person.** No question, no banner, no snackbar. The two watches
   trade places.
3. **With one watch the app is what it was**, to the pixel, plus one row on the watch's page: "Add a Watch".
4. **State words come from facts only.** When the app does not know whether a watch is worn, it says
   "Ready", never a guess.
5. **Only a watch that can be added is in the list of watches to add.** One that needs the audio
   firmware can be: choosing it starts with that. See [Adding a watch](#adding-a-watch).
6. **Nothing on a watch's page offers what that watch does not have.** The Pebble Round 2 has no
   heart-rate sensor and no speaker.

## States and words

| State | Word | Dot | Battery |
|---|---|---|---|
| Recording | Recording | `good` | yes |
| Connected and not recording | Ready | `neutralDot` | yes |
| Chosen in the app, first audio not here yet | Starting… | `neutralDot` | on its page |
| Background audio turned off on the watch | Background audio off | `neutralDot` | on its page |
| On its charger | Charging | `neutralDot` | yes |
| No link | Not connected | `neutralDot` | never: an old number reads as a current one |

- The dot is drawn on the subject and on a watch's page. A quiet line has the watch's drawing and no dot.
- The watch not in use is never "Paused". Pausing is something a person does, to both watches.
- When the person has paused or turned off recording, the subject says what the app already says with
  one watch ("Paused · recording resumes at 3:40 PM", "Not recording"), in the same color.
- A battery the watch has not reported yet is left out, with its separator.
- "Since 2:14 PM" is when the watch now recording took over **today**. No swap today, no "Since". The
  app's day turns over at 5 AM, and the words go then. There is no timer behind it: it is worked out
  when the screen draws.
- When nothing is recording, the subject is the watch that recorded last.

Names come from the model and can be changed. Two of one model carry the last four characters
("Pebble Round 2 4C1D"). "Time 2" and "Round 2" never break across lines.

| Where | Words |
|---|---|
| A watch's page, the row | Add a Watch |
| Settings, the switch, with two watches | Record from your watches |
| A watch's page, ready | Records when you put it on. / Record from This Watch |
| A watch's page, last card | Remove This Watch… |
| Adding, the list | Add a Watch / Connected to this iPhone / Nearby / Looking for watches… |
| Adding, the list, a watch that needs the firmware | Needs the audio firmware / Set Up |
| Adding, nothing found | No watch ready to add / Connect your watch in the Pebble app, and keep it close. |
| Setting up, which watch | Which watch is Pebble 4C1D? / Round screen / Rectangular screen |
| Setting up, the steps | Set up Pebble Round 2 / Send the audio firmware / Let it install / Allow this phone |
| Setting up, the button | Install for Pebble Round 2 |
| Setting up, under the iOS menu | Choose Pebble / It installs the firmware for you. |
| Setting up, sent | Waiting for Pebble Round 2 / Nothing happening in the Pebble app? / Send to Pebble Again |
| Setting up, on the watch | Confirm on your watch / Choose Allow each time your watch asks. |
| Adding, on the watch | Confirm on your watch / Pebble Round 2 is asking to allow this phone to receive audio. |
| Adding, declined | Declined on your watch / Pebble Round 2 was not added. / Try Again |
| Adding, link lost | Lost the connection / Keep Pebble Round 2 close to your phone. / Try Again |
| Adding, done | Pebble Round 2 is ready / The one you wear does the recording. / Done |

They live in `Copy+Watches.swift`; the ones that already existed stay where they were.

**The watches switch by themselves** when both have firmware that can say whether it is worn. Until then
a watch is chosen on its page, and two lines above are left out: "Records when you put it on." and "The
one you wear does the recording." Nothing else on these screens differs.

For a few minutes while it is not clear which one is worn, both record. Both rows say "Recording" then,
because both are. The one in use stays first, and "Since" changes only once the other has taken over.
A watch that is not in use says "Charging" on its charger.

**A watch that is not in use leaves no recordings.** It turns its microphone on whenever it connects,
before the phone can tell it that it is not in use. The phone keeps that apart and lets it go once it is
clear that the watch stays unused. Everything from before it was put away is still brought over, however
long that takes. When it is put on instead, what it heard since it connected is the start of the new
recording.

If the connection is gone before the watch heard it, the watch records by itself until the next one. That
is let go too when the watch says nobody touched it. When somebody did, or its firmware cannot say, more
than two minutes of it is kept: it may have been worn.

While it is out of reach, the phone asks for the connection again every half minute at first and then
less and less, down to every ten minutes. The connection itself is always waiting, so it comes back as
soon as it is in reach. The watch in use is asked for every half minute, always.

## The screens

Images are 375 points wide, light. Dark and 430 are beside them in
[`screens/`](mockups/two-watches/screens/).

### Settings, one watch · [image](mockups/two-watches/screens/C-settings-one-375-light.webp)

Today's screen, unchanged. "Add a Watch" is on the watch's page, under its firmware: a row in a card of
its own, with the plus tile "Connect another" has under AI Assistants. (It was a small link here, and on
12-26 Roger could not find it. Few people have a second watch, so Settings does not carry it.) Quiet Time and Pebble App Plugin stay on the watch's page.

### Settings, two watches · [image](mockups/two-watches/screens/C-settings-two-375-light.webp) · [other not connected](mockups/two-watches/screens/C-settings-away-375-light.webp) · [largest text](mockups/two-watches/screens/C-settings-two-375-light-largest-text.webp)

- Subject row: solid tile, name, state and battery. Quiet row: drawing, "Pebble Round 2 · Ready · 64%".
  Each opens that watch's page.
- The switch is "Record from your watches", on one line. It covers both.
- Quiet Time and Pebble App Plugin belong to the phone and both watches, so with two watches they are
  rows in the second card, after Reminders, and leave the watch pages.
- "Add a Watch" is on each watch's page, in the same place.

### A watch's page · [ready](mockups/two-watches/screens/C-page-ready-375-light.webp) · [recording](mockups/two-watches/screens/C-page-recording-375-light.webp)

The title is the watch's name. In order: its state and battery; Name and Firmware; Reconnect; Remove
This Watch…; the footer about the watch's own menu.

- Ready: a bordered "Record from This Watch". It is a way to overrule, not a step in a swap, so it is
  bordered and never filled. Above it goes "Records when you put it on.", once that is so (see
  "Until the watches switch by themselves").
- Background audio off: the button without that line. The watch asks to turn it on.
- Starting…: neither. After "Record from This Watch" the other one goes on recording until this one's
  first audio is here, so nothing says Recording before it is.
- Recording: neither.
- Charging, Not connected: the state, and nothing to press in that card.
- Firmware: the watch in use has a row that leads to the firmware screen, and an "Update Watch" row
  when a newer build is out, as with one watch. The other one's row only says what it runs, because
  the firmware screens speak for the watch in use.
- Removing asks first, and says what goes and what stays. The other watch keeps recording. Every
  recording stays.

With one watch, this page is the screen that was there before, unchanged.

### Adding a watch

[choose](mockups/two-watches/screens/C-add-choose-375-light.webp) ·
[nothing to add](mockups/two-watches/screens/C-add-none-375-light.webp) ·
[allow](mockups/two-watches/screens/C-add-allow-375-light.webp) ·
[declined](mockups/two-watches/screens/C-add-declined-375-light.webp) ·
[lost](mockups/two-watches/screens/C-add-lost-375-light.webp) ·
[done](mockups/two-watches/screens/C-add-done-375-light.webp) ·
[two rows](mockups/two-watches/screens/C-add-two-375-light.webp)

A sheet over Settings. The watch already in use goes on recording throughout, and from the allow
step on a quiet line at the bottom says so.

**What the list shows.** Roger, 2026-12-26: "It should only show watches you can actually add."

- A watch that is already added is never a row, whether it is connected, recording, paused, charging,
  or out of reach. A watch that was removed can be a row again.
- A watch that is connected to the phone and does not run this firmware is a row that says "Needs the
  audio firmware", with Set Up. See [below](#a-watch-that-needs-the-firmware). One that is only
  nearby is not a row: the Pebble app installs on a connected watch only, and it may be somebody
  else's.
- Over Bluetooth every watch is "Pebble 4C1D", so a row is named by the model the watch gives:
  "Pebble Round 2". Its last four are added only when another of the same kind is around. A watch
  that has not said its model keeps its Bluetooth name, with a question mark for its drawing.
- One watch to add is a list with one row. The choice is never skipped.
- With Bluetooth off, or not allowed, there is no look: onboarding's card for that takes the list's
  place.
- "Looking for watches…" stays as the last row for as long as the list is open.
- When a look has turned up nothing to add, a card under the list says "No watch ready to add" and
  says to connect the watch in the Pebble app. It comes up after six seconds. It is not an error: the
  dot is neutral, and the list goes on looking. If every watch around is already added, it is this
  same state. When a watch turns up, its row appears and the card goes.

**Then:** the on-watch prompt, drawn as the shape of the watch being asked; done. A decline, a lost
link, and no answer each replace the drawing with the app's status card, in the words onboarding
uses, and Try Again asks the same watch again. Done has no Cancel: it is over.

### A watch that needs the firmware

[The mockups](mockups/watch-firmware/index.html). Roger chose **B, "Three steps"**, on 2026-12-26, with
the button of A: "Install for Pebble Round 2". He had paired his Round 2 the day it came, and found that
it was not in the list, that he had to notice it needed firmware, and that nothing said the firmware was
the right one.

One screen from Set Up to done. The person leaves for the Pebble app in the middle of it and has to
know where they are when they come back, so the three steps stay in place and check off.

- **The watch is drawn and named throughout**, and the build says what it was made for. Which build is
  never asked of a watch that gives its model. One that does not is asked about first, by the shape of
  its screen, and that answer can be changed for as long as the watch has not come back: the Pebble app
  refuses another watch's file without a word.
- **The iOS menu covers the bottom half**, so while it is open the top says what to tap, and the
  drawing makes room.
- **The app goes on looking for the watch the whole time.** When it comes back with the firmware the
  screen goes straight to the prompt on the watch. Nobody has to find it in the list again. A menu still
  open by then closes.
- A new watch asks twice, to turn background audio on and to allow this phone, so the line is "Choose
  Allow each time your watch asks."
- What the install screen of onboarding says up front, and Install It Myself, are in About This
  Firmware here.

### Today · [image](mockups/two-watches/screens/C-today-375-light.webp) · [after a swap](mockups/two-watches/screens/C-today-swap-375-light.webp)

Only the Recording card changes, and only with two watches. The line "Pebble Time 2 · connected"
becomes the watch in use, and the other is a line at the bottom of the same card, under a hairline.
On a swap they trade places. The other status cards (paused, reconnecting, and the rest) stay as they
are. The quiet line is not a button here; Settings has the pages.

### The drawings · [image](mockups/two-watches/screens/C-glyphs-375-light.webp)

The rectangular watch stays the `applewatch` symbol wherever it was one. The round one is drawn to
sit beside it: the same strap, height, and weight, one button on the left and three on the right.

Where a watch is being set up or is asking, it is drawn as an object, in the `watch…` tones of
`Tokens.swift`. In dark mode it is a dark watch: graphite case, dark strap, dark screen, light words. A
white screen and a pale strap were too harsh on black (Roger, 2026-12-26).

## Measurements

Points, at the default text size. Colors and type are names in `Tokens.swift`.

| Part | Value |
|---|---|
| Subject row, Settings | tile 52, radius 13, `tint` fill, `onTint` drawing 31.2 high; gap 12; `sectionTitle` name; dot 8 and `subBody` `tertiary` line, gap 6 |
| Quiet row, Settings | drawing 22 high in `meta`, centered in the tile's 52; gap 12; `subBody` `tertiary` |
| Add a Watch, a watch's page | a `ListCard` of one row: `GlyphTile` plus, gap 12, `bodyPlain` in `tint` |
| Subject, Today | tile 44, radius 11; gap 12; `headline` name; `footnote` `meta` line |
| Quiet line, Today and adding | drawing 18 high in `meta`, gap 8, `footnote` `tertiary` |
| Watch's page, state card | `Card`; dot 10, `headline`, battery `subBody` `meta` on the right; `subBody` `tertiary` line; `borderedTint` button |
| List of watches to add | `ListCard`; tile 36, radius 9, `tintFill12`; gap 12; `rowTitle`, `footnote` `meta`; spinner centered in the tile's 36 |
| Prompt on the round watch | screen and bezel 244 across, bezel 10.7; strap 142 wide |
| Setting up | drawing 160 high in 172, 20 to the `screenTitle`, 20 to the steps; the prompt 132 across; `ListCard` of `TrackerStep` |
| Which watch | two cards 12 apart, radius 14, `cardBorder`; drawing 128 high; `rowTitle`, `footnote` `meta` |
| Set Up, in the list | 32 high, `tintFill12` capsule, `smallButton` in `tint` |
| Done | drawing 96 high in `tint`; badge 26, `good`, 3 of `ground` around it |
| Round drawing | box 186 × 212; ring 150 across and 14 thick; strap 58 wide at the case; buttons at −34°, 0°, 34°, and 180° |

At accessibility text sizes a watch row stacks: the drawing with the chevron at the far right, then
the name, the state, and the battery, each on its own line with no "·".

## For VoiceOver

A watch is one element, and its label says what the eye gets from position: "Pebble Time 2,
recording, battery 78 percent", "Pebble Round 2, ready, battery 64 percent". The dot and the drawing
are silent. The spinner row is read as its words.
