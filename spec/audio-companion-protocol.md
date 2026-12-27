# Audio Companion Protocol — Version 1

Status: normative. This document is the single source of truth for the wire protocol between
custom Pebble firmware (the Audio Companion GATT service) and the third-party audio companion
app. The firmware tree carries a verbatim copy at
`PebbleOS/fw/services/audio_companion/PROTOCOL.md`; the version stamps must match.

Protocol version: **1**
Spec revision: 2026-06-11

## 1. Transport

The watch hosts a GATT server service. The phone app is a GATT client. All stream data flows
watch → phone as notifications; all phone → watch requests are characteristic writes.

Base UUID: `7C2B0000-9E4D-4FC2-A2B3-1D6E8A1C9F50` (third-party-owned; deliberately not the
Pebble base UUID).

| Item | UUID | Properties |
|---|---|---|
| Audio Companion Service | `7C2B0001-9E4D-4FC2-A2B3-1D6E8A1C9F50` | primary service |
| Info characteristic | `7C2B0002-9E4D-4FC2-A2B3-1D6E8A1C9F50` | Read (encrypted link required) |
| Control characteristic | `7C2B0003-9E4D-4FC2-A2B3-1D6E8A1C9F50` | Write (encrypted), Notify |
| Data characteristic | `7C2B0004-9E4D-4FC2-A2B3-1D6E8A1C9F50` | Notify |

- Every write to Control is exactly one control request message.
- Every notification on Control is exactly one control response/event message.
- Every notification on Data is exactly one stream message.
- Messages are never fragmented across writes/notifications. A message must fit in
  (ATT_MTU − 3) bytes; senders size `STREAM_DATA` batches accordingly.

The standard Device Information Service (`180A`) says which watch and which build this is:

| Item | UUID | Value |
|---|---|---|
| Firmware Revision String | `2A26` | the exact build, e.g. `v4.48.0-1700-g1a2b3c4d5` |
| Hardware Revision String | `2A27` | the board, spelled like the `hwrev` of its firmware file: `obelix_pvt` (Pebble Time 2) or `getafix_dvt2` (Pebble Round 2) |

`2A27` is empty on official firmware, which says nothing about the watch, and on audio builds from
before the Round 2, which were all for the Time 2. So on a watch that offers the audio service an
empty value means `obelix_pvt`, unless the watch has said otherwise before.

## 2. Encoding Rules

- All multi-byte integers are **little-endian**.
- All structs are packed (no padding).
- Parsers MUST accept messages **longer** than the version-1 size for a known message id and
  ignore the trailing bytes (forward compatibility: future versions append fields only).
- Parsers MUST reject messages **shorter** than the version-1 size for a known message id.
- Unknown message ids MUST be ignored (logged at most).

## 3. Info Characteristic (Read)

A fixed 20-byte snapshot:

| offset | size | field | notes |
|---|---|---|---|
| 0 | 1 | `info_version` | = 1 |
| 1 | 1 | `protocol_min` | lowest protocol version the watch speaks (= 1) |
| 2 | 1 | `protocol_max` | highest protocol version the watch speaks (= 1) |
| 3 | 1 | `service_state` | enum, Section 7 |
| 4 | 1 | `codec_bitmap` | bit0 = Speex wideband |
| 5 | 1 | `flags` | bit0 = a receiver authorization exists, bit1 = enabled pref on, bit2 = consent prompt pending, bit3 = `send_backpressure_events` is meaningful |
| 6 | 2 | `reserved0` | 0 |
| 8 | 4 | `watch_capabilities` | bit0 Muse setup relay (4.3), bit1 push-to-talk (4.4), bit2 watch actions (4.5), bit3 answer restart (4.4), bit4 follow-up (4.4), bit5 conversation (4.4), bit6 durable moments (4.6), bit7 phone Focus (4.7), bit8 receiver options (4.8), bit9 two-microphone test (4.9), bit10 presence (4.10), bit11 second microphone (5.1); other bits 0 |
| 12 | 4 | `fw_version_packed` | `(major << 24) \| (minor << 16) \| patch`, diagnostics only |
| 16 | 4 | `send_backpressure_events` | notifications the transport refused since service init; 0 unless `flags` bit3 is set |

`send_backpressure_events` was `reserved1`, so the layout, the 20-byte size and `info_version`
are unchanged and a receiver that ignores the field is unaffected. It exists so the phone can
tell two failure modes apart that otherwise look identical from the outside: **airtime loss**
(this counter climbing while audio goes missing — the radio could not absorb the stream, and the
answer is a better link or less contention) and **credit starvation** (this counter flat while
audio still goes missing — the receiver stopped checkpointing, so the spool never freed and the
fix is on the phone). Because firmware that predates the field leaves those bytes zero, a
receiver must check `flags` bit3 before trusting a zero.

## 4. Control Channel

One-byte `msg_id` followed by a packed struct. Phone→watch writes use ids `0x01–0x3F`;
watch→phone control notifications use `0x41–0x7F`. The phone keeps at most one request in
flight; the watch answers every request with a response notification carrying the same
`request_token`.

### 4.1 Phone → Watch (writes)

| id | name | total size (v1) |
|---|---|---|
| `0x01` | `AUTH_REQUEST` | 36 + name_len |
| `0x02` | `AUTH_REVOKE` | 34 |
| `0x03` | `CHECKPOINT` | 26 |
| `0x04` | `PAUSE_REQUEST` | 3 |
| `0x05` | `RESUME_REQUEST` | 2 |
| `0x06` | `RECEIVER_HEALTH` | 8 |
| `0x07` | `ENABLE_REQUEST` | 2 |
| `0x08` | `PHONE_MEDIA_STATE` | 3 |
| `0x09` | `MUSE_SETUP_OPEN` | 11 |
| `0x0A` | `MUSE_SETUP_CLOSE` | 3 |
| `0x0B` | `MUSE_SETUP_TX` | 3 + length |
| `0x0C` | `MUSE_SETUP_DISCONNECT` | 4 |
| `0x0D` | `ASSISTANT_UPDATE` | 6 + text |
| `0x0E` | `WATCH_ACTION` | 5 + payload |
| `0x0F` | `MOMENT_SAVED` | 11 |
| `0x10` | `PHONE_FOCUS_STATE` | 3 (Section 4.7) |
| `0x11` | `RECEIVER_OPTIONS` | 10 (Section 4.8) |
| `0x12` | `DUAL_MIC_TEST` | 16 (Section 4.9) |
| `0x13` | `PRESENCE_REQUEST` | 3 (Section 4.10) |

`AUTH_REQUEST` (`0x01`):

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x01 |
| 1 | 1 | `proto_version` — highest protocol version the phone speaks |
| 2 | 1 | `request_token` |
| 3 | 32 | `receiver_id` — random bytes generated once per app install |
| 35 | 1 | `name_len` (≤ 24) |
| 36 | name_len | `name` — UTF-8, not NUL-terminated |

`AUTH_REVOKE` (`0x02`): `u8 msg_id`, `u8 request_token`, `u8 receiver_id[32]` (must match the
currently authorized session's receiver id).

`CHECKPOINT` (`0x03`):

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x03 |
| 1 | 1 | `request_token` |
| 2 | 4 | `stream_id` |
| 6 | 4 | `highest_contiguous_sequence_persisted` |
| 10 | 8 | `persisted_sample_index` |
| 18 | 4 | `receiver_flags` — bit0 = LOW_STORAGE, bit1 = PAUSE_REQUESTED |
| 22 | 4 | `free_storage_hint_kb` |

`PAUSE_REQUEST` (`0x04`): `u8 msg_id`, `u8 request_token`, `u8 reason`
(1 low-storage, 2 user, 3 policy).

`RESUME_REQUEST` (`0x05`): `u8 msg_id`, `u8 request_token`.

`RECEIVER_HEALTH` (`0x06`): `u8 msg_id`, `u8 request_token`, `u8 battery_pct`,
`u8 app_state` (1 foreground, 2 background, 3 restored), `u32 queue_depth_frames`.

The watch runs a **15-second receiver-liveness watchdog** while streaming: any successfully
parsed control write refreshes it, so a receiver with nothing else to send should write
`RECEIVER_HEALTH` roughly every 5 seconds as a keepalive. On expiry the watch presumes the
receiver gone, stops capture (recording a `TransportReset` gap), and drops out of Streaming —
the stream itself stays active. The next control write revives it and triggers a RESUME
re-announcement with a spool rewind, so a receiver that under-sends keepalives sees periodic
capture pauses and RESUME cycles.

`ENABLE_REQUEST` (`0x07`): `u8 msg_id`, `u8 request_token`. When Background Audio is off, this
asks the watch to show an on-watch approval prompt. The watch replies with `ACK(ok)` only after the
user accepts and the setting has been persisted/enabled; decline, timeout, no UI handler, or another
enable prompt already in flight return `ACK(rejected)`/`ACK(bad-state)`. If Background Audio is
already on, the watch may return `ACK(ok)` immediately.

### 4.2 Watch → Phone (control notifications)

| id | name | total size (v1) |
|---|---|---|
| `0x41` | `AUTH_RESULT` | 4 |
| `0x42` | `REVOKED` | 2 |
| `0x43` | `ACK` | 3 |
| `0x44` | `STATE_CHANGED` | 2 |
| `0x45` | `ERROR` | 6 |
| `0x46` | `PHONE_MEDIA_QUERY` | 1 |
| `0x47` | `MUSE_SETUP_RX` | 4 + length |
| `0x48` | `MUSE_SETUP_EVENT` | 7 |
| `0x49` | `PTT_EVENT` | 8 |
| `0x4A` | `WATCH_ACTION_RESULT` | 4 |
| `0x4B` | `MOMENT_MARK` | 24 |
| `0x4C` | `WATCH_STATS` | 104 for `stats_version` 1 (Section 4.8) |
| `0x4D` | `DUAL_MIC_STATE` | 40 (Section 4.9) |
| `0x4E` | `WATCH_PRESENCE` | 18 for `presence_version` 1 (Section 4.10) |

`AUTH_RESULT` (`0x41`): `u8 msg_id`, `u8 request_token`, `u8 status`, `u8 granted_proto_version`.
Status: 0 ok, 1 pending-user-consent, 2 denied-mismatch, 3 denied-disabled, 4 invalid.
`granted_proto_version = min(phone proto_version, watch protocol_max)`; meaningful only for
status 0.

When an `AUTH_REQUEST` resolves asynchronously (status 1 was returned while the consent prompt
is shown), the watch later pushes a **second** `AUTH_RESULT` with the same `request_token` and
the final status (0 on accept; 4 on decline or timeout).

`REVOKED` (`0x42`): `u8 msg_id`, `u8 reason` (1 user-on-watch, 2 app-requested, 3 replaced).
Unsolicited (no request token).

`ACK` (`0x43`): `u8 msg_id`, `u8 request_token`, `u8 status` (0 ok, 1 rejected, 2 bad-state,
3 busy — the watch could not send right now, try again shortly). Response to `CHECKPOINT`,
`PAUSE_REQUEST`, `RESUME_REQUEST`, `RECEIVER_HEALTH`, `ENABLE_REQUEST`, `PHONE_MEDIA_STATE`,
`RECEIVER_OPTIONS`, `PRESENCE_REQUEST`, and the `MUSE_SETUP_*` requests.

`STATE_CHANGED` (`0x44`): `u8 msg_id`, `u8 service_state` (Section 7). Pushed on every service
state transition while a control subscription exists.

`ERROR` (`0x45`): `u8 msg_id`, `u8 error_code`, `u32 detail`. Error codes: 1 malformed message,
2 unauthorized, 3 internal, 4 unsupported version.

`PHONE_MEDIA_QUERY` (`0x46`): `u8 msg_id`. Unsolicited. Asks the receiver whether the phone is
actually playing audio. The phone's media service (AMS on iOS) reports what a player publishes, and
a player can publish "playing" while paused, so the watch asks the phone's audio system before
showing music as playing. The receiver answers with `PHONE_MEDIA_STATE`; a receiver that does not
know this id ignores it and the watch falls back to the media service alone.

`PHONE_MEDIA_STATE` (`0x08`): `u8 msg_id`, `u8 request_token`, `u8 flags`. Bit0 `CHECKED`: the
phone could check (when clear, the other bits mean nothing); bit1 `OTHER_AUDIO`: another app is
playing audio (iOS `AVAudioSession.isOtherAudioPlaying`); bit2 `PRIMARY_AUDIO`: that audio is
non-mixable primary audio (iOS `secondaryAudioShouldBeSilencedHint`). Sent in answer to
`PHONE_MEDIA_QUERY`, or unprompted when the receiver notices a change. The watch replies with
`ACK`.

### 4.3 Muse gadget setup relay

Meta's Muse app pairs a "gadget" over BLE (Muse Gadget SDK): the gadget advertises as
`MuseGadgetXXXXXX` with setup service `7fdd3d1c-38ea-46cf-8b46-314ecf5f240c`, the app writes
JSON records to its RX characteristic (`4d593029-…`) and reads replies as notifications on its
TX characteristic (`d75dc4ca-…`). These messages let the receiver app be that gadget: for a short
**window** the watch hosts the setup service on a second, private connection and relays every
characteristic value between the Muse app and the receiver, which runs the setup protocol and
holds every key. The watch never parses the setup records. The watch advertises the window
`watch_capabilities` bit0 (`MUSE_SETUP`); a watch without it ignores these ids.

The window needs the phone link up, and the user confirms it on the watch first. All of these
need an authorized receiver (else `ERROR(unauthorized)`).

`MUSE_SETUP_OPEN` (`0x09`): `u8 msg_id`, `u8 request_token`, `u16 window_secs` (clamped to
30–600), `char suffix[6]` (the six uppercase hex digits after `MuseGadget`, the gadget identity's
suffix), `u8 flags` (0). `ACK(ok)` means the watch is asking the user; the outcome follows as
`MUSE_SETUP_EVENT` Opened or Closed. `ACK(bad-state)`: a window is already pending or open.
`ACK(rejected)`: bad suffix, or the watch cannot ask the user.

`MUSE_SETUP_CLOSE` (`0x0A`): `u8 msg_id`, `u8 request_token`, `u8 reason` (1 paired, 2 cancelled,
3 failed). Ends the window; the watch shows the matching ending. `ACK(bad-state)` if none is open.

`MUSE_SETUP_TX` (`0x0B`): `u8 msg_id`, `u8 request_token`, `u8 length` (1–240), `u8 data[length]`.
One value to notify on the setup TX characteristic, verbatim; the receiver does the Muse app's
`0xFE` chunk framing itself. `ACK(ok)` once handed to the transport; `ACK(rejected)` when the Muse
app is not connected and subscribed; `ACK(busy)` when the transport refused it (retry);
`ACK(bad-state)` when no window is open.

`MUSE_SETUP_DISCONNECT` (`0x0C`): `u8 msg_id`, `u8 request_token`, `u16 delay_ms` (advisory).
Ends the Muse app's link; the window stays open so it can connect again. `ACK(bad-state)` if no
link.

`MUSE_SETUP_RX` (`0x47`): `u8 msg_id`, `u8 seq`, `u8 flags`, `u8 length`, `u8 data[length]`.
Unsolicited: one value the Muse app wrote to the setup RX characteristic. A value longer than
one notification carries is split across notifications that share `seq`, with `flags` bit0
`MORE` set on all but the last; the receiver concatenates them in order. `seq` increments per
value, so a gap means a value was lost (see `RxOverflow`).

`MUSE_SETUP_EVENT` (`0x48`): `u8 msg_id`, `u8 event`, `u8 detail`, `u16 mtu`, `u16 seconds_left`.
Unsolicited. `mtu` is the Muse link's ATT MTU (0 when none) and `seconds_left` the window's
remaining time. Events: 1 `Opened` (advertising); 2 `ClientConnected`; 3 `Subscribed` (detail 1
subscribed to TX, 0 unsubscribed); 4 `ClientDisconnected` (detail = HCI reason; the window stays
open while time remains); 5 `Closed` (detail: 1 app-paired, 2 app-cancelled, 3 app-failed,
4 timeout, 5 cancelled on the watch, 6 declined on the watch, 7 phone link lost, 8 could not
start, 9 receiver gone); 6 `RxOverflow` (detail = values dropped since the last report);
7 `Mtu` (the link's MTU changed).

Order of events on a typical pairing: `Opened` → `ClientConnected` → `Mtu` → `Subscribed(1)` →
`RX`/`TX` exchange → the receiver sends `CLOSE(paired)` → `Closed(1)`.

### 4.4 Push-to-talk

The wearer holds a button, asks the receiver's assistant a question, and reads the answer on the
watch. The watch sends exactly the question's audio, as it is captured, apart from the recording
stream: it never goes to the spool, is never silence-skipped, and needs no stream to be running.
When the recording stream is also running, the same mic frames go into it too. Advertised by
`watch_capabilities` bit1 (`PUSH_TO_TALK`); needs an authorized receiver subscribed to Control
and Data.

The mic is on for a question only while the button is held. The watch may start it at the
press, before the hold is confirmed, so the first words aren't clipped; if the button is released
before the hold is confirmed, that audio is discarded on the watch and nothing is sent.

`PTT_EVENT` (`0x49`, watch → phone): `u8 msg_id`, `u8 turn` (1–255, new for each question, never
0), `u8 event`, `u8 detail`, `u16 frame_count`, `u16 max_seconds`.
- `1 Start`: the hold is confirmed. `detail` is the trigger (1 Quick Launch hold, 2 hold inside
  the watch's assistant screen, 3 a follow-up); `max_seconds` is the longest question the watch
  records (15). Frames from the press onward follow as `PTT_AUDIO`.
- `2 End`: the question is complete. `detail` 1 released, 2 reached `max_seconds`;
  `frame_count` is the number of frames sent (`0 .. frame_count-1`).
- `3 Cancel`: no question. `detail` 1 too short (under 0.3 s), 2 cancelled, 3 receiver
  unavailable, 4 mic unavailable. Discard any frames of this turn.
- `4 Pick`: the wearer picked option `detail` (0–5) of turn `turn`'s answer (`Option` below),
  on the assistant screen or from a notification, maybe long after the answer. `frame_count` and
  `max_seconds` are 0. The receiver sends that option to the assistant as the wearer's reply
  and answers on the same turn, as for a question: `Heard` (the option's words), then the
  answer. A receiver that no longer knows the turn's options answers `Error` 3. Needs bit5.

`PTT_AUDIO` (`0x84`, Data, watch → phone): `u8 msg_id`, `u8 turn`, `u16 first_frame`,
`u8 frame_count` (1–32), then `frame_count` entries of `u16 length`, `u8 payload[length]`, as in
`STREAM_DATA` (Speex wideband frames, 20 ms each, the codec of `STREAM_START`). Frames are numbered from 0 at the
press; a missing range is lost audio. Sent as the frames are encoded, at most one mic buffer
(about 40 ms) behind.

`ASSISTANT_UPDATE` (`0x0D`, phone → watch): `u8 msg_id`, `u8 request_token`, `u8 turn`,
`u8 kind`, `u8 detail`, `u8 length` (0–180), `u8 text[length]` (UTF-8, cut on a character
boundary). The watch shows it for that turn and ACKs; an update for a turn the watch no longer
shows is ACKed and ignored.
- `1 Heard`: what the assistant understood the question to be; replaces any earlier one. After
  `Done` it starts a follow-up on the same turn: the answer is cleared and the watch waits for
  the next one (the wearer picked an option the assistant offered, Section 4.5 `Choose`). Needs
  `watch_capabilities` bit4; a receiver sends it after `Done` only to a watch that sets it.
- `2 Status`: what the assistant is doing ("Searching the web"); replaces any earlier one.
- `3 Answer`: more of the answer, appended. Plain text; line breaks allowed.
- `4 Done`: the answer is complete.
- `5 Error`: the turn failed; `detail` 1 assistant not set up, 2 assistant unreachable, 3 no
  answer, 4 didn't catch that, 5 busy with another question; text optional.
- `6 AnswerRestart`: the answer so far is replaced by this text, and `Answer` appends to it from
  here. Sent when the assistant's finished answer differs from the words it streamed. Needs
  `watch_capabilities` bit3; a receiver sends it only to a watch that sets it.
- `7 Begin`: the receiver begins a turn of its own, for a message the assistant sent by itself
  (`detail` 0: a scheduled result, an update, a worker's report) or for an answer that came after
  the receiver stopped waiting (`detail` 1: `text` is the question it answers). `turn` is the
  receiver's choice; the watch's next question takes the turn after it. The watch starts a new
  exchange, shown as answering; `Answer`, `AnswerRestart`, `Option` and `Done` for that turn
  follow. While one of the wearer's questions is being asked or waits for its answer the watch
  ACKs `busy`, and the receiver sends it again once that question has ended. Needs bit5.
- `8 Option`: one thing the wearer can pick to reply: `detail` its index (0–5, in order), `text`
  its words (1–48 bytes). Sent after the answer's text, before `Done`. `AnswerRestart`, a
  follow-up `Heard` and `Begin` clear the options. The watch shows them under the answer and on
  its notification; a pick comes back as `PTT_EVENT Pick`. Needs bit5; to a watch without it,
  the receiver offers a choice with `WATCH_ACTION Choose` (Section 4.5) instead.

`Error` `detail` 6 (still working): the receiver stopped waiting while the assistant still works
on it. Its answer comes later as a `Begin` with `detail` 1. Needs bit5.

With bit5 (conversation) the exchange outlives the assistant screen. Closing the screen
abandons only a question whose button is still held; one already released keeps going, and
updates for it keep applying. An answer (`Done`) or a failure (`Error`, except 6 and the
watch's own phone- and mic-unavailable errors) that arrives while the screen is closed becomes
an ordinary watch notification, so the wearer's notification settings apply to it. Its actions
are the answer's options, a reply (which opens the screen on the conversation) and Dismiss.
Opening the screen takes back the notifications posted while it was closed. A screen that
opens shows the exchange as it is. The watch keeps the link quick for 90 s of quiet after a
question and waits up to 15 minutes for word of it; ending it before that is the receiver's
job.

Typical order: `PTT_EVENT Start` → `PTT_AUDIO`… → `PTT_EVENT End` → `Status`… → `Heard` →
`Answer`… → `Option`… → `Done`; later, maybe, `PTT_EVENT Pick` → `Heard` → `Answer`… → `Done`.
A message of the assistant's own: `Begin` → `Answer`… → `Option`… → `Done`.

### 4.5 Watch actions

During a question the receiver's assistant may ask the watch to do something. Advertised by
`watch_capabilities` bit2 (`WATCH_ACTIONS`); needs an authorized receiver.

`WATCH_ACTION` (`0x0E`, phone → watch): `u8 msg_id`, `u8 request_token`, `u8 action_id`
(nonzero, chosen by the phone), `u8 flags` (bit0 `MORE`), `u8 length` (1–180),
`u8 payload[length]`. A payload longer than one write is split across writes that share
`action_id`, `MORE` set on all but the last; the joined payload is at most 512 bytes. Each
write is ACKed: `ok` when taken, `rejected` when malformed or unknown, `busy` when a choice is
already showing.

Joined payload: `u8 kind`, then (strings are `u8 length` + UTF-8):
- `1 Timer`: `u32 seconds` (1–86400), `str label` (≤ 48). A countdown on the watch; when it
  ends the watch vibrates and shows the label.
- `2 Alarm`: `u8 hour` (0–23), `u8 minute` (0–59), `str label` (≤ 48). A one-off alarm in the
  watch's alarms, at the next such time.
- `3 Choose`: `u16 timeout_s` (10–300), `str question` (≤ 120), `u8 count` (2–6), then
  `count` × `str option` (≤ 48). The watch vibrates and asks; the wearer picks one or backs out.
- `4 Music`: `u8 command` — 1 play, 2 pause, 3 play/pause, 4 next, 5 previous, 6 volume up,
  7 volume down, 8 now playing (changes nothing). Sent to the phone's player over the watch's own
  media link. Result text: what is playing, `title\nartist`, when known. Failed: no player.
- `5 QuietTime`: `u8 on`, `u16 minutes` (0: until turned off). With minutes, the watch turns it
  back off itself.
- `6 LaunchApp`: `str name` (≤ 48). Opens the launcher app whose name matches best (exact, then
  starts with, then contains; case-insensitive; never a watchface or a hidden app). Result text:
  the app's name. Failed: nothing matched.
- `7 FindWatch`: `u8 seconds` (1–30, 0 means 10). Buzzes and lights up.
- `8 Health`: `u8 metric` — 1 steps, 2 distance (m), 3 active seconds, 4 active kcal, 5 sleep
  seconds, 6 heart rate, 7 heart rate by day — and `u8 days` (1–7). Result text: the daily values
  comma-separated, today first, `-1` for a day without data; for heart rate, `bpm,age_seconds` of
  the latest reading; for heart rate by day, each day's `average/lowest/highest` bpm from the
  watch's minute history. Failed: no activity data; for heart rate, the text `off` when
  background heart rate is turned off on the watch, and `no_sensor` on a watch without a heart
  rate sensor. Heart rate by day is read a slice at a time
  and can take a few seconds.
- `9 Notice`: `str text` (≤ 120). A short message from the receiver itself (not the assistant),
  shown on the watch until dismissed or for 15 s.
- `10 Alarms`: `u8 operation` (0 list, 1 create, 2 update, 3 delete), `u8 id` (0–9),
  `u8 hour`, `u8 minute`, `u8 smart`, `u8 enabled`. Hour/minute use 0–23 / 0–59;
  smart/enabled use 0/1. A field of 255 preserves it on update. Create requires time,
  smart and enabled=1, creates a one-time alarm and returns its id in result `value`.
  Update/delete require an existing id; update preserves recurrence, sound and vibration.
  List ignores fields and returns all alarms, one fixed-width `iHHMMsekDD\n` record each:
  id, hour, minute, smart, enabled, native kind (0 daily, 1 weekends, 2 weekdays,
  3 once, 4 custom), two hex digits of scheduled days (Sunday bit0). Ten records fit
  in 110 bytes. Empty text means no alarms. Smart wake uses the native fixed 30-minute
  window BEFORE the given time. Labels are not stored. Older firmware returns Unsupported;
  the phone may fall back to kind 2 only for regular one-time creation.


- `11 Timers` (legacy) and `12 NativeTimers`: `u8 operation` (0 list, 1 create, 2 get,
  3 pause, 4 resume, 5 update, 6 restart, 7 cancel), `u32 id`, `u32 seconds`,
  `u8 label_present`, `str label`. List/create require id 0; other operations require a
  nonzero id. Create seconds are 1–86400; update seconds 0 preserves the duration. Update
  needs seconds or label_present; other operations cannot carry a duration or label.
  A nonempty label is rejected because Core Devices Timer does not support labels.
  New receivers MUST use kind 12 and MUST NOT fall back to kinds 1 or 11: older firmware's
  private countdowns are not visible in the Timer app. On this firmware, all three kinds
  route to the native app's records; kind 1 maps to create.

  Core Devices Timer UUID is `c64aae42-b822-4d6d-995b-bc7c38e843f4`. The app must be installed
  and closed, and its saved format must match the checked version-1 41-byte records. An
  incompatible store, duplicate id, unknown version, full list, storage failure, or running
  app is refused without guessing. The official phone app is unchanged.

  List returns newline-separated decimal ids; get/create/pause/resume/update/restart return
  `id,state,remaining_ms,duration_seconds\n` (empty label), state 1 running, 2 paused, 3 finished.
  Cancel returns empty text. Eight stored timers fit, including paused/finished timers; create
  never evicts one. Muse ids use a durable sequence below native UI timestamp ids. Native UI
  edits may change an id; list again when not found. Pause preserves remaining time; update
  seconds changes remaining/restart duration, preserving paused state. Restart starts the
  saved duration. Native Timer owns alerts and UI, and the records survive reboot/disconnect.
  Its normal wakeup is armed before an atomic record rewrite; a reset between the two files
  can open Timer early but cannot strand a committed running timer without a wakeup.




- `13 AlarmsFull`: kind-10's six fields followed by `u8 recurrence`, `u8 days`,
  `u8 sound`, `u8 vibrate`, `u8 tone`. 255 preserves an omitted field. Recurrence is
  0 everyday, 1 weekends, 2 weekdays, 3 once, 4 custom. Custom requires a nonempty
  seven-bit weekday mask, Sunday bit 0; days are otherwise 255. Sound/vibrate are 0/1;
  tone is 0–3. Create may be disabled. Operation 4 gets one alarm. List/get/create/update
  return verified rows `iHHMMsekDDsvt\n` (13 characters plus newline): kind-10's row
  plus sound, vibration, and tone. A watch without a speaker stores sound as
  off, and turns vibration on when sound was asked for. Ten rows fit. Invalid or duplicate rows invalidate
  the entire snapshot. The new kind prevents older firmware from ignoring options.
- `14 Inspect`: `u8 section`, 0 status, 1 Quiet Time, 2 music. Status returns
  `revision,utc_seconds,utc_offset_seconds,capture_state\ntimezone_abbreviation`.
  Revision 1 supports kinds 12–16. Quiet Time returns `source_bits,temporary_until_utc`:
  bits 0 effective, 1 manual, 2 scheduled, 3 calendar, 4 phone Focus, 5 manual override;
  a zero expiry means none. A later manual action invalidates Muse's temporary expiry.
  Expiry is connection-independent but volatile across reboot. Music returns
  `has_metadata,play_state,volume_percent\ntitle\nartist`; -1 means unavailable;
  play state is native MusicPlayState. Metadata has no measurement timestamp.
- `15 Apps`: `u8 operation`, `u16 offset`, 16 UUID bytes. Operation 0 lists a page,
  with zero UUID, returning `{uuid},name\n` rows up to the result limit. Advance offset
  by returned count; an empty page ends enumeration. Refresh after installs/removals.
  Operation 1 requests launch by UUID (offset 0) and returns the name. Hidden apps and
  watchfaces are excluded. Name launches refuse tied best matches. Success confirms
  a launch request, not that app startup completed.
- `16 FindControl`: `u8 seconds` 1–30 to start, 0 to stop. Stop clears only the
  MuseFind-owned vibration pattern; it never cancels an alarm or notification.

`WATCH_ACTION_RESULT` (`0x4A`, watch → phone): `u8 msg_id`, `u8 action_id`, `u8 status`,
`u8 value`, then optionally `u8 text_length` (1–160) and that much UTF-8. `status` 1 done (timer
started, alarm set, option chosen: `value` is its index from 0), 2 declined (the wearer backed
out), 3 timed out, 4 failed, 5 unsupported kind. A receiver must accept the four-byte form.

### 4.6 Marked moments

The wearer can mark a moment as important from the watch (a Quick Launch action). Needs an
authorized receiver; nothing is asked of it but to keep the mark.

`MOMENT_MARK` (`0x4B`, watch → phone): `u8 msg_id`, `u8 mark_id` (counts marks, 1–255 then 1
again; never 0), `u8 flags` (bit0 `RECORDING`), `u8 reserved` (0), `u32 stream_id`,
`u64 sample_index`, `u64 wall_ms`.

- `RECORDING` set: the recording was running, and `stream_id`/`sample_index` are its stream and
  the next sample it would number, so the moment sits on the audio's own clock
  (`start_time_ms + sample_index × 1000 / sample_rate_hz` of that stream). The audio around it
  may arrive later, from the spool.
- `RECORDING` clear: nothing was recording; `stream_id` and `sample_index` are 0, and only
  `wall_ms` (the watch's clock, UTC ms, the same clock as `start_time_ms`) places the moment.

Watches advertising `watch_capabilities` bit6 (`DURABLE_MOMENTS`) persist up to eight
unconfirmed marks, bound to the authorized receiver. They survive restart. A full queue refuses
a new mark visibly; it never discards an older mark. Forgetting the receiver clears its queue.
On authorization/subscription marks are sent oldest first, and pending marks are retried on
subsequent control activity at most once per 30 seconds (a new mark triggers immediate delivery).
No polling timer or microphone activation is needed.

`MOMENT_SAVED` (`0x0F`, phone → watch): `u8 msg_id`, `u8 request_token`, `u8 mark_id`,
`u64 wall_ms` (11 bytes). Send only when bit6 is present, **after** the app durably stores the
mark or recognizes a durable duplicate/deletion tombstone. Echo the original wire `wall_ms`,
not an audio-clock correction. Only an authorized receiver may acknowledge. The watch removes
only the matching `(mark_id, wall_ms)` and returns `ACK`: OK after durable removal (or if already
absent), BUSY when storage failed. Bluetooth acceptance alone never removes a mark.

The notification format remains unchanged. Older firmware has an eight-item RAM queue with
one-shot delivery and no receipts. New apps continue accepting those marks but cannot recover
ones already lost. Install a receipt-capable companion before new firmware: an older app can
receive notifications but cannot drain the durable watch queue.

### 4.7 Phone Focus Quiet Time

Info `watch_capabilities` bit 7 (`CAPABILITY_PHONE_FOCUS`) advertises this extension.
`PHONE_FOCUS_STATE` is phone → watch, exactly 3 bytes: `u8 msg_id=0x10`, `u8 request_token`,
`u8 enabled` (0 or 1 only). Other lengths or values are malformed. An authorized receiver is
required, independently of Muse. The system task applies the state before sending the normal ACK.

This is a separate, volatile Quiet Time source, ORed with manual, scheduled, and calendar-aware
Quiet Time. `enabled=0` never disables another source or changes saved preferences. Manual Off
on the watch may override this source until its next off/on transition; duplicate On requests do
not clear that override. Disconnect, receiver revocation, and reboot clear the phone source.
The phone reasserts the current value on reconnect. Receivers must capability-check before sending;
older firmware must never receive a legacy manual Quiet Time fallback for Focus synchronization.

### 4.8 Receiver options, watch statistics and stream time

Info `watch_capabilities` bit 8 (`0x00000100`, `RECEIVER_OPTIONS`): the watch understands
`RECEIVER_OPTIONS` and can send `WATCH_STATS` and `STREAM_TIME`. A receiver sends
`RECEIVER_OPTIONS` only to a watch that sets this bit. Protocol version stays 1; a session that
never sends `RECEIVER_OPTIONS` behaves exactly as before, whichever side is older.

`RECEIVER_OPTIONS` (`0x11`, phone → watch, 10 bytes):

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x11 |
| 1 | 1 | `request_token` |
| 2 | 4 | `features` |
| 6 | 2 | `max_hold_seconds` |
| 8 | 2 | `reserved`, 0 |

`features` bit0 (`0x1`, `WATCH_STATS`): send this receiver `WATCH_STATS`. Bit1 (`0x2`,
`STREAM_TIME`): the receiver understands `STREAM_TIME` and places audio by it; the watch may only
hold audio for a receiver that sets this bit. Bit2 (`0x4`, `SECOND_MIC`): record the second
microphone too (Section 5.1); set only for a watch whose `watch_capabilities` has bit 11. Other
bits are reserved: senders write 0, the watch ignores them.

`max_hold_seconds`: 0 means send audio as it is captured (the default for a session that never
sends this message). Above 0, the watch may hold audio for up to that many seconds before sending
it, but only when bit1 is set.

Held delivery, as the watch does it: it holds only while it has the room (its spool in external
RAM; `WATCH_STATS` flags bit0) and is recording to the session; otherwise it streams live and the
request has no effect. After any `STREAM_START` it first sends what is waiting, then holds. While
holding it sends nothing on Data, sends no silence probes, and needs no `RECEIVER_HEALTH`. Each
hold ends in a **burst** after `max_hold_seconds`: `STREAM_TIME`, pending `STREAM_GAP`s, every
held frame at the link's pace, and `WATCH_STATS` (reason 4, subject to its five-minute limit);
a burst with nothing held is just the `STREAM_TIME`. A burst comes early when the spool passes
half its room or the pending-gap table three quarters, and at once when new options set
`max_hold_seconds` to 0. The liveness window starts again at each burst: a receiver that sends
no control message within 15 s of it is presumed gone, as when streaming live. A stop or pause
(recording switched off on the watch, a user `PAUSE_REQUEST`) sends what is held before
`STREAM_STOP`, however long that takes while
audio gets through. After 120 s with none accepted it gives up; what is unsent then is reported
as `STREAM_GAP` overflow before the stop, never dropped silently. (Firmware before this rule gave
up 120 s after the stop.) A pause that is not the user's keeps the stream and what is unsent.

The watch answers with `ACK` (status ok), or `ERROR` unauthorized if the session is not
authorized. A message longer than 10 bytes is accepted and its first 10 bytes used; a shorter one
is malformed. The options belong to the session: they return to all-zero when the link drops,
when Control is unsubscribed, and when the receiver is revoked. The receiver sends the message
after every successful authorization and again whenever what it wants changes.

`WATCH_STATS` (`0x4C`, watch → phone, 104 bytes for `stats_version` 1). Unsolicited, and sent
only to a session that set `features` bit0.

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x4C |
| 1 | 1 | `stats_version` = 1 |
| 2 | 2 | `flags` |
| 4 | 4 | `uptime_s` |
| 8 | 4 | `kernel_heap_free_bytes` |
| 12 | 4 | `spool_capacity_bytes` |
| 16 | 4 | `spool_bytes` |
| 20 | 4 | `spool_high_water_bytes` |
| 24 | 4 | `spool_frames_queued` |
| 28 | 4 | `spool_frames_unsent` |
| 32 | 4 | `spool_dropped_frames` |
| 36 | 4 | `spool_check_failures` |
| 40 | 4 | `captured_frames` |
| 44 | 4 | `sent_frames` |
| 48 | 4 | `suppressed_silence_frames` |
| 52 | 4 | `send_backpressure_events` |
| 56 | 4 | `mic_on_seconds` |
| 60 | 4 | `mic_queue_dropped_ms` |
| 64 | 4 | `mic_overruns` |
| 68 | 4 | `receiver_gone_count` |
| 72 | 4 | `bursts` |
| 76 | 4 | `longest_burst_ms` |
| 80 | 4 | `longest_hold_s` |
| 84 | 4 | `memory_trial_sessions` |
| 88 | 4 | `memory_trial_written_kib` |
| 92 | 4 | `memory_trial_verified_kib` |
| 96 | 4 | `memory_trial_bad_words` |
| 100 | 1 | `battery_percent` |
| 101 | 1 | `reason` |
| 102 | 2 | `reserved`, 0 |

`flags`: bit0 the spool is in external RAM; bit1 memory trial running; bit2 memory trial stopped
after a fault restart; bit3 microphone capturing for the recording; bit4 held delivery is in
effect (holding, or a burst between holds); bit5 memory trial switched on; bit6 the second
microphone is being recorded too (Section 5.1). Other bits reserved.

`reason`: 1 session start (after `RECEIVER_OPTIONS`), 2 periodic, 3 capture stopped, 4 a burst
began. Receivers log unknown values as numbers.

Counters are since watch boot, except the four `spool_*` gauges `spool_bytes`,
`spool_frames_queued`, `spool_frames_unsent` and `spool_dropped_frames`, which restart with each
stream. A decoder requires at least 104 bytes for `stats_version` 1 and ignores any beyond; for
another `stats_version` it keeps the raw bytes (and a receiver logs them as hex).

`STREAM_TIME` (`0x85`, data channel, watch → phone, 26 bytes). Sent only to a session that set
`features` bit1. It says where the stream's capture clock stands on the watch's own clock, so
audio that arrives late can still be placed.

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x85 |
| 1 | 4 | `stream_id` |
| 5 | 4 | `sequence` |
| 9 | 8 | `sample_index` |
| 17 | 8 | `wall_ms` |
| 25 | 1 | `flags`, 0 |

`sequence` and `sample_index` are the next frame and sample the watch will count; `wall_ms` is the
watch's wall clock (UTC ms since the Unix epoch) when sample `sample_index` was or will be
captured, which is when the frame before it ended. The counters advance through pauses and
skipped quiet as they always do, so a receiver maps any sample `s` of the stream to
`wall_ms + (s - sample_index) * 1000 / sample_rate_hz`. The watch sends one right after every
`STREAM_START`, ahead of any audio it held, when `RECEIVER_OPTIONS` asks for it, and every 30 s
riding along with audio. A `wall_ms` before 2020-01-01 means the watch's clock was not set; the
receiver then places the audio by arrival time, as it does without this message.

A watch with room to hold minutes of audio (its spool in external RAM) does so only for a
receiver that set bit1, since audio placed by arrival would be filed at the wrong time.

### 4.9 Two-microphone test

A diagnostic, in firmware built for it: Info `watch_capabilities` bit 9 (`0x00000200`,
`DUAL_MIC_TEST`). It records both of the watch's microphones at once, uncompressed, so that ways
of combining them can be compared on the same sound. A receiver that never sends `DUAL_MIC_TEST`
sees nothing of it.

`DUAL_MIC_TEST` (`0x12`, phone → watch, 16 bytes). Fields an operation does not name are 0.

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x12 |
| 1 | 1 | `request_token` |
| 2 | 1 | `operation` |
| 3 | 1 | `seconds` |
| 4 | 4 | `clip_id` |
| 8 | 4 | `offset` |
| 12 | 4 | `length` |

Operations: 1 `Start` records `seconds` (1–48) as clip `clip_id` (the receiver's choice, nonzero),
replacing any clip kept. 2 `Stop` ends the recording of `clip_id` early and keeps it. 3 `Query`
asks for `DUAL_MIC_STATE`. 4 `Read` asks for `length` bytes of `clip_id` from `offset`; it replaces
a read still under way, and one past the end is cut to what there is. 5 `Discard` forgets the clip.

The answer is `ACK`: ok; rejected (a bad length or name, background audio off, low battery, the
microphone in use by dictation or a question); bad-state (a clip is being recorded, or there is no
such clip to stop or read); busy (try again). `ERROR` unauthorized without an authorized session.

`DUAL_MIC_STATE` (`0x4D`, watch → phone, 40 bytes). Sent when a recording starts, when it ends, and
in answer to `Query`. It can be lost, so a receiver that hears nothing asks.

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x4D |
| 1 | 1 | `phase`: 0 none, 1 recording, 2 ready, 3 failed |
| 2 | 1 | `detail` |
| 3 | 1 | `channels` = 2 |
| 4 | 4 | `clip_id` |
| 8 | 4 | `sample_rate_hz` = 16000 |
| 12 | 4 | `total_bytes`: recorded so far, or in the whole clip once ready |
| 16 | 4 | `crc32` (ISO-HDLC) of `total_bytes`, taken before they were stored |
| 20 | 4 | `dropped_ms`: audio lost inside the clip, 0 until it is ready |
| 24 | 4 | `overruns`: periods the microphone hardware missed, 0 until it is ready |
| 28 | 4 | `gain_mdb`, signed: the microphone gain in thousandths of a dB |
| 32 | 8 | `start_wall_ms`: about when the first sample was captured, UTC ms |

`detail` when ready: 0 the whole length, 1 stopped by the receiver, 2 dictation took the microphone,
3 the microphone stopped delivering. When failed: 4 the microphone would not start or delivered
nothing, 5 no memory. Audio lost inside a clip is spliced out, so a clip with `dropped_ms` or
`overruns` above 0 is still sample-aligned between its channels but not in time.

`DUAL_MIC_AUDIO` (`0x86`, data channel, watch → phone): `u8 msg_id`, `u32 clip_id`, `u32 offset`,
`u16 length`, `u8 data[length]`. The clip is signed 16-bit little-endian PCM, the two microphones
interleaved, the one ordinary recordings use first. It is as the microphones delivered it: without
the boost or the codec of `STREAM_DATA`. Notifications can be lost; the receiver keeps track of
offsets and reads what is missing.

The recording is paused for the clip by an ordinary mic-conflict gap and resumes by itself. The
watch shows its microphone banner meanwhile. A clip outlives a dropped link. It is erased ten
minutes after it was last read, when background audio is switched off, and when the receiver is
revoked.

### 4.10 Presence: which watch is being used

For a receiver with more than one watch. Each watch says what it has seen of being used; which
one to record from is the receiver's decision. A receiver with one watch has no reason to ask,
and until it is asked a watch does none of this.

Info `watch_capabilities` bit 10 (`0x00000400`, `PRESENCE`): the watch understands
`PRESENCE_REQUEST`. A receiver sends it only to a watch that sets this bit.

`PRESENCE_REQUEST` (`0x13`, phone → watch, 3 bytes): `u8 msg_id`, `u8 request_token`, `u8 mode`.

| mode | meaning |
|---|---|
| 0 | send one `WATCH_PRESENCE` now; changes go on as they were |
| 1 | send one now, and one at each change, for this session |
| 2 | send one now, and stop sending changes |

The watch answers with `ACK` (ok, or rejected for another mode), then the `WATCH_PRESENCE`, or
with `ERROR` unauthorized if the session is not authorized. Sending changes belongs to the
session, like the receiver options: it ends when the link drops, when Control is unsubscribed,
and when the receiver is revoked.

`WATCH_PRESENCE` (`0x4E`, watch → phone, 18 bytes for `presence_version` 1):

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x4E |
| 1 | 1 | `presence_version` = 1 |
| 2 | 1 | `reason` — 0 requested, 1 external power came or went, 2 started moving, 3 came to rest, 4 a button was pressed |
| 3 | 1 | `flags` — bit0 on external power, bit1 in motion, bit2 motion is known |
| 4 | 1 | `hw_platform` — the board, as in the firmware's metadata |
| 5 | 1 | `battery_percent` |
| 6 | 4 | `seconds_since_motion` |
| 10 | 4 | `seconds_since_button` |
| 14 | 4 | `seconds_since_power_change` |

The three ages are `0xFFFFFFFF` for something that has not happened since the watch began to
look, which is at the first `PRESENCE_REQUEST` after it starts. They are ages, not times, so the
watches' clocks do not have to agree.

The watch compares its position once a minute with the one a minute before. Two checks in a row
that moved put it in motion, and three in a row that did not put it at rest; `seconds_since_motion`
counts from the last check that moved, even a single one. A check made within 5 s of the watch
vibrating is dropped, since a notification shakes every watch it reaches. Until two checks have
been compared, bit2 is clear and bit1 means nothing. Button presses are reported at most once a
minute. A change the link could not take is sent with the next check.

A decoder requires at least 18 bytes for `presence_version` 1 and ignores any beyond.

## 5. Data Channel

One-byte `msg_id` (`0x80–0x9F`) plus packed struct per notification.

| id | name | total size (v1) |
|---|---|---|
| `0x80` | `STREAM_START` | 40 |
| `0x81` | `STREAM_DATA` | 20 + frames |
| `0x82` | `STREAM_GAP` | 26 |
| `0x83` | `STREAM_STOP` | 22 |
| `0x84` | `PTT_AUDIO` | 5 + frames (Section 4.4) |
| `0x85` | `STREAM_TIME` | 26 (Section 4.8) |
| `0x86` | `DUAL_MIC_AUDIO` | 11 + length (Section 4.9) |

`STREAM_START` (`0x80`):

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x80 |
| 1 | 1 | `protocol_version` (granted version) |
| 2 | 4 | `stream_id` — watch-random, nonzero, new per (re)start from idle |
| 6 | 1 | `codec_id` (Section 7) |
| 7 | 1 | `channels` (1) |
| 8 | 2 | `frame_samples` (320) |
| 10 | 4 | `sample_rate_hz` (16000) |
| 14 | 4 | `bit_rate_bps` — the encoder's rate: 16800, or 9800 from older firmware |
| 18 | 2 | `frame_duration_ms` (20) |
| 20 | 8 | `start_time_ms` — watch wall clock at stream birth, UTC ms |
| 28 | 8 | `start_monotonic_ms` — watch monotonic ms at stream birth |
| 36 | 4 | `flags` — bit0 = RESUME (see below) |

`flags` bit0 (`RESUME`): this `STREAM_START` re-announces an ongoing stream to a freshly
(re)attached receiver rather than beginning a new one. The `stream_id`, codec parameters, and
both start timestamps are the stream-birth values, resent verbatim; sequence numbering continues
(the receiver adopts the first frame's sequence as its contiguity base instead of assuming 0),
and the spool rewinds to the last checkpoint so un-checkpointed frames are re-sent. Receivers
key reattachment off the stable identity (`stream_id` + codec parameters), not the timestamps.

`STREAM_DATA` (`0x81`) header (20 bytes), followed by `frame_count` frame entries:

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x81 |
| 1 | 4 | `stream_id` |
| 5 | 4 | `first_sequence` |
| 9 | 8 | `first_sample_index` |
| 17 | 1 | `frame_count` (1–32) |
| 18 | 2 | `flags` (0) |

Each frame entry: `u16 length` + `u8 payload[length]`. Frames are consecutive: frame *i* has
sequence `first_sequence + i` and sample index `first_sample_index + i * frame_samples`.
`length` ≤ 200 (`MAX_ENCODED_FRAME_BYTES`). Batching: the watch packs as many frames as fit in
(ATT_MTU − 3 − 20), capped at 32.

`STREAM_GAP` (`0x82`):

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x82 |
| 1 | 4 | `stream_id` |
| 5 | 4 | `first_missing_sequence` |
| 9 | 4 | `missing_frame_count` — 0 = unknown / elapsed-time-only gap |
| 13 | 8 | `first_missing_sample_index` |
| 21 | 1 | `reason` (Section 7) |
| 22 | 4 | `watch_drop_counter` — cumulative overflow-dropped frames |

`STREAM_STOP` (`0x83`):

| offset | size | field |
|---|---|---|
| 0 | 1 | msg_id = 0x83 |
| 1 | 4 | `stream_id` |
| 5 | 1 | `reason` (Section 7) |
| 6 | 4 | `final_sequence` — last sequence assigned (0 if none) |
| 10 | 8 | `final_sample_index` — total samples spanned |
| 18 | 4 | `counters_crc_or_zero` (0 in v1) |

Sequence semantics: `sequence` increments per encoded frame within a stream, starting at 0.
`sample_index` is the cumulative count of 16 kHz samples since stream start, advancing by
`frame_samples` per delivered frame and by the estimated missed sample count across gaps.

### 5.1 The second microphone

Info `watch_capabilities` bit 11 (`0x00000800`, `SECOND_MIC`): the watch can record its second
microphone beside the first, for a receiver that sets `RECEIVER_OPTIONS` `features` bit2. The watch
keeps doing so while that receiver is out of reach, until options without the bit or a forgotten
receiver end it. Turning it on or off while recording restarts the microphone, which the stream
reports as a `STREAM_GAP` (mic conflict) for as long as it took.

A frame entry then carries both: the first microphone's Speex frame, padded to a whole byte as
always, followed directly by the second's. `length` is that of the two together. They cover the
same 20 ms, under one sequence number and one sample index, so gaps, resends and checkpoints always
apply to both. The first is the recording, the microphone every other stream carries; the second is
extra. `STREAM_START` does not change (`channels` stays 1).

Any frame may carry the first alone, and a receiver decides frame by frame. The watch leaves the
second out while its spool is on the heap or past 60 % full, while the receiver is away and the
first may need the rest of the spool, while it is too busy to encode both, and while it is short of
memory. Quiet is judged on the first microphone and skips both.

A Speex wideband frame states its own size, which is how the two are told apart. From its first
bit, most significant first: one 0 bit, then 4 bits of narrowband mode; the narrowband part is
43, 119, 160, 220, 300, 364, 492 or 79 bits for modes 1 to 8, those 5 included. Then one 1 bit and
3 bits of wideband mode; the wideband part is 4, 36, 112, 192 or 352 bits for modes 0 to 4, those 4
included. The frame is the two parts, rounded up to a whole byte: 42 bytes at 16.8 kbps, 25 at
9.8 kbps. The entry holds a second frame only when a whole one, by the same rule, fills the rest
exactly. Anything else after the first frame is not a second one, and the entry is the first's.

A receiver that only decodes the first Speex frame of an entry hears the first microphone.

## 6. Authorization And Session Flow

1. Phone subscribes to Control, reads Info.
2. If Info says Background Audio is disabled and the user wants recording, the phone may write
   `ENABLE_REQUEST`. The watch prompts the user and only persists/enables Background Audio after
   the watch-side approval. The phone then proceeds with authorization.
3. Phone writes `AUTH_REQUEST{receiver_id, name}`. `receiver_id` is 32 random bytes generated
   once per app install, stored in platform-secure storage.
4. Watch behavior:
   - Feature pref disabled → `AUTH_RESULT(denied-disabled)`.
   - No stored receiver → consent prompt on watch → `AUTH_RESULT(pending-user-consent)`;
     on user accept the watch stores SHA-256(receiver_id) + name + timestamp and pushes
     `AUTH_RESULT(ok)`; on decline/timeout (60 s) nothing is stored and a later
     `AUTH_REQUEST` re-prompts.
   - Stored hash matches SHA-256(receiver_id) → `AUTH_RESULT(ok)` immediately.
   - Stored hash differs → `AUTH_RESULT(denied-mismatch)`. Fail closed; the user must revoke
     on the watch before a different install can bind.
5. After `AUTH_RESULT(ok)` the session is authorized for the lifetime of the BLE connection.
   The phone subscribes to Data; the watch streams per policy.
5. Any disconnect ends the session; reconnect repeats the handshake (silent when the hash
   matches). On a bonded reconnect the persisted CCCD subscriptions can be restored before the
   phone re-sends `AUTH_REQUEST`; the session is not ready — and nothing streams — until the
   re-auth completes. If the stream stayed active across the disconnect (brief-disconnect
   bridge), the re-announce after re-auth carries the RESUME flag and the same `stream_id`.
6. Revocation: watch Settings ("Forget Receiver") or `AUTH_REVOKE` → stored identity wiped,
   `REVOKED` pushed, streaming stops, service returns to idle.

Invariant: the watch never sends `STREAM_DATA` before `AUTH_RESULT(ok)` on the current
connection with Data subscribed.

## 7. Enums And Constants

Service states (Info `service_state`, `STATE_CHANGED`):

| value | state |
|---|---|
| 0 | disabled |
| 1 | idle (enabled, waiting for receiver) |
| 2 | authorized-idle |
| 3 | streaming |
| 4 | paused-conflict (mic owned by dictation) |
| 5 | paused-policy (receiver requested pause / low storage) |
| 6 | paused-low-battery |
| 7 | error |
| 8 | paused-power-save (watch stationary / low-power policy) |

Codec ids: `0x01` Speex wideband, `0x02` PCM16 debug, `0x03` Opus (reserved), `0x04` LC3
(reserved).

Gap reasons: `0x01` spool overflow, `0x02` mic conflict, `0x03` user disabled,
`0x04` low battery, `0x05` codec error, `0x06` transport reset, `0x07` power save,
`0x08` silence suppressed, `0x09` watch busy.

Watch busy is audio lost because the watch was doing something else, which comes before recording.
It can happen many times a second, so the watch adds such losses up and reports them at most every
30 s: the first where it happened, those after it together, up to 30 s late. The missing time is
exact.

Stop reasons: `0x01` user disabled, `0x02` policy, `0x03` error, `0x04` shutdown.

Constants:

| name | value |
|---|---|
| `MAX_ENCODED_FRAME_BYTES` | 200 |
| `DEFAULT_FRAME_SAMPLES` | 320 |
| `DEFAULT_SAMPLE_RATE_HZ` | 16000 |
| `DEFAULT_FRAME_DURATION_MS` | 20 |
| `DEFAULT_BIT_RATE_BPS` | 9800 |
| `MAX_FRAMES_PER_DATA_MSG` | 32 |
| `MAX_RECEIVER_NAME_BYTES` | 24 |
| `CONSENT_TIMEOUT_SECONDS` | 60 |

## 8. Version Negotiation

`AUTH_REQUEST.proto_version` is the highest version the phone speaks;
`AUTH_RESULT.granted_proto_version = min(phone, watch protocol_max)`. All subsequent messages
use the granted version. Future versions extend structs only by appending fields
(size-discriminated parsing) or by adding new message ids.

## 9. Golden Fixtures

`spec/fixtures/` contains, per message and notable edge case, a `<name>.bin` (exact wire
bytes) and `<name>.json` (field values + description). Both are generated by
`tools/gen_fixtures.py` — edit that script, never the artifacts. `tools/fixtures_to_c.py`
emits a C header consumed by the firmware test
`tests/fw/services/test_audio_companion_protocol.c`; KMP tests read the files directly.
Any fixture change requires a protocol version decision.
