# Accessibility: WCAG 2.2 AA

An automated check finds only part of the violations. Look at the rest yourself, and block only on what a screenshot or a command proves.

| Topic | Requirement | Criterion |
|---|---|---|
| Text contrast | 4.5:1, large text (24 px, or 18.66 px bold) 3:1; placeholders count as text | 1.4.3 |
| Controls and graphics | 3:1 for what is needed to recognize a control or its state | 1.4.11 |
| Colour | never the only carrier of information | 1.4.1 |
| Zoom | usable at 200 % text size and at 320 CSS px width without scrolling in two directions | 1.4.4, 1.4.10 |
| Keyboard | everything can be reached and operated, and nothing traps the focus | 2.1.1, 2.1.2 |
| Focus | visible, in a sensible order, not fully hidden behind sticky bars | 2.4.7, 2.4.3, 2.4.11 |
| Target size | at least 24 × 24 CSS px, or enough spacing | 2.5.8 |
| Dragging | there is a way without dragging | 2.5.7 |
| Names | every control has an accessible name that contains its visible label | 4.1.2, 2.5.3 |
| Forms | labels, and errors named in text | 3.3.1, 3.3.2 |
| Repeated entry | nothing already entered is asked for again in the same process | 3.3.7 |
| Sign-in | no memory or puzzle test without an alternative; pasting passwords works | 3.3.8 |
| Status messages | announced without moving the focus | 4.1.3 |
| Motion | moving content can be paused | 2.2.2 |

- Can a control of the change be operated by keyboard alone (web) or by screen reader (mobile)? If proven not, the category is `inoperable`.
