# Mobile: React Native on iOS and Android

Platform guides: Apple Human Interface Guidelines and Material Design 3. Where they differ, each platform follows its own unless the project's UX rules say otherwise.

**Touch**
- Targets at least 44 × 44 pt on iOS and 48 × 48 dp on Android, with space between them.
- Are frequent actions within reach of the thumb, and destructive ones out of its way?
- Does every gesture have a visible alternative?

**Platform**
- iOS: back by edge swipe, tab bar for the main areas, sheets that can be dismissed.
- Android: the system back gesture works on every screen; navigation bar for three to five main areas.
- Is content clear of the notch, system bars and home indicator?

**Entry**
- Does the keyboard fit the field, and do the field and the button stay visible above it?
- Is a permission asked for only when it is needed, and does a refusal leave a way on?

**Conditions**
- Without a connection: does the app say so, keep the entry, and continue later?
- Does the layout hold with a large system font and in dark mode, if supported?
- Do recording, upload and sync show their state clearly?

**Screen readers**
- Do controls have `accessibilityLabel` and `accessibilityRole`, and states such as selected or disabled?
