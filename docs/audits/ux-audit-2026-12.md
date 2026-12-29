# UX audit: menu order and flows (December 2026)

Code-read audit of `origin/test`. No hardware was used. Press counts assume
Desktop focus on the first dock tile (Messages) and the menu opening on
Communication with focus on its first row; LEFT on Communication wraps to Dev
(`lua/screens/menu.lua:817-825`). "Presses" counts keys only, not typed text.

## Top recommendations (impact vs effort)

| # | Recommendation | Impact | Effort | Issue |
|---|----------------|--------|--------|-------|
| 1 | Reorder the System tab by frequency (Firmware is ~23 presses away) | High | Low | #391 |
| 2 | Make the menu key consistent: bare `m` on 4 screens, Alt+M elsewhere, hint says "M" everywhere | High | Low | #393 |
| 3 | Rename items that share a name (Nearby, Notifications, Map) | Medium | Low | #395 |
| 4 | Move people-facing tools (Live location, PTT, Swap contacts, SOS, Notifications) into Communication | Medium | Low | #396 |
| 5 | Quick settings sheet: Shift+Alt+Q, WiFi/BT/brightness/DND/GPS/mute | High | Medium | #392 |
| 6 | Channel message menu: "Message sender", "Add to contacts", "Reply" | High | Medium | #394 |
| 7 | Desktop notice cards for unread DMs / notifications, plus `n` and `s` keys | Medium | Medium | #397 |
| 8 | Optional onboarding steps for WiFi, phone app and update check | Medium | Medium | #398 |

## 1. Menu structure

Tabs (`lua/screens/menu.lua:38-296`): Communication, Apps, Tools, Games,
Diagnostics, System, Dev. Installed packages append to their category tab
(`menu.lua:299-320`). Per-tab focus is remembered for the boot
(`menu.lua:541-595`), which helps repeat visits but not first ones.

### Communication (`menu.lua:38-52`)

| Current | Proposed | Reason |
|---------|----------|--------|
| Messages | Messages | Most frequent; also dock tile 1 |
| Contacts | Contacts | |
| Network | Notifications | From Tools row 8; it is the inbox for missed toasts |
| | Live location | From Tools; it is sharing with people |
| | Push to talk | From Tools |
| | Swap contacts (WiFi) | Tools "Nearby", renamed (see #395) |
| | SOS | From Tools; emergency belongs with comms |
| | Network | Advanced node list, last |

### Apps (`menu.lua:53-75`)

| Current | Proposed | Reason |
|---------|----------|--------|
| Calculator | Map | Most used app; dock tile already |
| Paint | Files | Entry point for every file type (`boot.lua:575-600` handlers) |
| Editor | Editor | |
| Files | Calculator | |
| Map | Paint | |

### Tools (`menu.lua:76-102`)

| Current | Proposed | Reason |
|---------|----------|--------|
| Live location | Search | Cross-app finder, no other entry point or hotkey |
| Nearby | Clock | Timers/alarms are daily use |
| Push to talk | Weather | |
| SOS | Help | |
| Clock | Terminal | |
| Weather | | Live location, Nearby, PTT, SOS -> Communication |
| Search | | Notifications -> Communication |
| Notifications | | |
| Help | | |
| Terminal | | |

### Games (`menu.lua:103-126`)

Order is arbitrary but harmless; eight rows fit two screens. No change
proposed. A "last played" sort would fit the recently-used idea below but is
not worth an issue on its own.

### Diagnostics (`menu.lua:127-158`)

| Current | Proposed | Reason |
|---------|----------|--------|
| Coverage walk | System Log | First thing asked for in a bug report; boot-error notice opens it too (`desktop.lua:460`) |
| Signal Test | Signal Test | |
| Radio monitor | Radio monitor | |
| WiFi Test | Coverage walk | Needs a paired home node; niche |
| HTTP Test | Packet Sniffer | |
| Channel Sniffer | Channel Sniffer | |
| Packet Sniffer | Pixel Fix | |
| System Log | Touch Test | |
| Touch Test | WiFi Test | Developer test |
| Pixel Fix | HTTP Test | Developer test |
| Screensaver | Screensaver | Better as a Display setting preview; keep for now |

### System (`menu.lua:159-228`)

25 rows. Reaching row 20 (Firmware) is m, LEFT, LEFT, 19x DOWN, Enter = 23
presses. The current order front-loads rarely changed settings.

| Current | Proposed | Reason |
|---------|----------|--------|
| Display | Wi-Fi | Toggled often; row shows SSID (`menu.lua:342-349`) |
| Wi-Fi | Bluetooth | Phone app; currently row 11 |
| Keyboard | Display | Brightness, theme |
| Accessibility | Sound | |
| GPS | Do Not Disturb | Renamed "Notifications"; currently row 13 |
| Map | Power | Battery tier + battery log (`power_settings.lua:83-86`); row 16 |
| Time | Firmware | Row 20 today |
| Radio | Radio | |
| Sound | GPS | |
| Home node | Time | |
| Bluetooth | Map settings | Renamed |
| Remote control | Keyboard | |
| Notifications | Accessibility | Also on Shift+Alt+A |
| Privacy | Privacy | |
| Security | Lockscreen | |
| Lockscreen | Security | |
| Power | Home node | Only with a Heltec node |
| Power off | Remote control | Developer-leaning |
| Storage | Storage | |
| Apps | Apps | |
| Firmware | What's New | |
| What's New | Power off | |
| Repeat onboarding | Repeat onboarding | |
| About | About | |

Optional: ACCENT section labels (Connectivity, Device, Security,
Maintenance) using the existing single-line ACCENT text style.

### Dev (`menu.lua:229-296`)

Fine as the last tab. It costs one LEFT wrap on the way to System; hiding it
unless a developer pref is set would make System the wrap target (one LEFT).

### Desktop dock (`desktop.lua:164-170`)

Messages, Contacts, Map, Menu. Good choice. Keys: `m` menu, `u` update when a
notice exists, `w` next wallpaper (`desktop.lua:848-869`). Notice cards only
cover boot errors, low battery and updates (`util/notices.lua:26-42`,
targets `desktop.lua:458-462`).

### Duplicates and name clashes

- "Nearby": Contacts tab of radio-heard nodes (`chat/contacts.lua:104`) and
  the ESP-NOW swap tool (`menu.lua:84`). Contacts' Nearby tab also overlaps
  Communication > Network.
- "Notifications": Tools list (`menu.lua:95`) and System DND settings
  (`menu.lua:195`).
- "Map": Apps (`menu.lua:72`), System (`menu.lua:181`); the screen behind
  Apps > Map is titled "Maps" (`tools/map_loader.lua:18`).
- "Power" and "Power off" sit next to each other (`menu.lua:206-212`).
- Live location (Tools) and "Share my location" (DM/channel Alt+M menus,
  `dm_conversation.lua:632`, `channel_chat.lua:242`) are two different
  features with no cross-link.

## 2. Flows

| Flow | Current path | Presses now | Proposed | Presses after |
|------|--------------|-------------|----------|---------------|
| Reply to a DM from the toast | Alt+Enter on toast (`screen.lua:974-1003`), type, Enter | 2 | Keep | 2 |
| Reply to a DM after the toast expired | Enter (Messages), Enter (thread), type, Enter | 3 | Desktop unread card -> thread (#397) | 2 |
| Send to a channel | Enter, RIGHT (Channels tab), DOWN..., Enter, type, Enter | 4+ | No change | 4+ |
| DM someone who wrote in a channel | Back x2, Contacts, RIGHT (Nearby), find, Enter (add), open, type | 8+, can fail on duplicate names | "Message sender" in bubble menu (#394) | 3 |
| Add contact from an advert | RIGHT, Enter (Contacts), RIGHT (Nearby), DOWN..., Enter | 5+ | No change | 5+ |
| Swap contacts over WiFi | m, RIGHT, RIGHT, DOWN, Enter | 5 | Communication row 6 (#396) | 7, but findable |
| Show my QR | Contacts, Alt+M, Enter (`contacts.lua:256`) | 4 | No change | 4 |
| Share location once | In a thread: Alt+M, DOWN x3, Enter | 5 | No change | 5 |
| Live location | m, RIGHT, RIGHT, Enter | 4 | m, DOWN x3, Enter (#396) | 5 |
| Check for update | `u` when a notice exists; else m, LEFT, LEFT, DOWN x19, Enter | 1 / 23 | System row 7 (#391) | 10 |
| WiFi on | m, LEFT, LEFT, DOWN, Enter, toggle | 6 | Quick settings (#392) | 2 |
| Bluetooth / phone app | m, LEFT, LEFT, DOWN x10, Enter, toggle; may need a restart (`settings/bluetooth.lua:27,98`) | 15 | Quick settings, or System row 2 | 2 / 6 |
| DND on | m, LEFT, LEFT, DOWN x12, Enter, toggle | 17 | Quick settings | 2 |
| Brightness | m, LEFT, LEFT, Enter, slider | 5 | Quick settings | 2 |
| Push to talk | m, RIGHT, RIGHT, DOWN x2, Enter, pick contact | 7 | Communication row 5 | 7 |
| Open Map | RIGHT, RIGHT, Enter, pick archive (skipped once "Set as default", `map_loader.lua:72`) | 3-4 | No change | 3-4 |
| Navigate to a contact | Contacts, Enter on contact, "Navigate to" (`contacts.lua:42`) | 4 | No change | 4 |
| Battery details | m, LEFT, LEFT, DOWN x15, Enter, then Battery log | 20 | Quick settings battery row -> Power | 3 |
| Notification list | m, RIGHT, RIGHT, DOWN x7, Enter | 11 | Desktop `n` (#397) | 1 |

Back behaviour: every screen read treats BACKSPACE as back
(`messages.lua:257`), and Escape is a synonym only. No dead ends found.
Firmware Update asks for the release channel on screen each time
(`firmware_update.lua:431-440`), which is fine since it is persisted.

## 3. Missing flows

1. **Quick settings** (#392): sheet on Shift+Alt+Q (global, matches the
   Shift+Alt reservation in `screen.lua:934-1050`) and `q` on Desktop. Rows:
   Wi-Fi, Bluetooth, Brightness (LEFT/RIGHT), DND, GPS mode, Mute, battery %
   and tier, Lock now.
2. **Reply to a channel sender privately** (#394): bubble menu in
   `channel_chat.lua:40` gains "Message <sender>", "Add to contacts",
   "Reply" (prefills `@sender `).
3. **Missed-activity entry on Desktop** (#397): notice card "2 unread from
   <name>" -> newest thread; `n` opens Notifications, `s` opens Search.
4. **Onboarding gaps** (#398): no WiFi, phone app or update step in
   `lua/screens/onboarding/`. Add optional steps with Skip.
5. **Recently used**: not proposed as an issue. The per-tab focus memory
   (`menu.lua:541-595`) covers most of it, and a dock that changes under the
   thumb conflicts with muscle memory. Revisit after #391/#396.
6. **Contact -> DM**: already one press ("Send message", `contacts.lua:23`).
   No gap.
7. **Toast reply**: exists (Alt+Enter, hint drawn at `screen.lua:335-343`).
   No gap.

## 4. Consistency

- **Menu key** (#393): global Alt+M (`screen.lua:1063-1078`); bare `m` on
  Desktop (`desktop.lua:849`), Messages (`messages.lua:266`), Files
  (`file_manager.lua:1031`), Maps (`map_loader.lua:212`). All hint bars say
  "M" (`contacts.lua:179`, `desktop.lua:570-574`), so on Contacts a bare `m`
  does nothing.
- **Hint bars**: Contacts uses "open"/"add" per tab (`contacts.lua:179`), the
  DM picker "select" (`dm_conversation.lua:290`). Acceptable.
- **Naming**: see the duplicates list in section 1 (#395). Firmware screen is
  titled "Firmware Update" while the row says "Firmware".
- **ASCII**: menu labels are ASCII. The Communication subtitle
  "Private & channels" is fine. No non-ASCII on-device strings found in the
  menu, Desktop or Messages sources read.

## Issues filed

#391, #392, #393, #394, #395, #396, #397, #398.
