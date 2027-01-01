# Web

**Responsive design**
- Does the layout hold at 320, 768 and 1280 CSS px, without horizontal scrolling or cut-off content?
- Is everything that appears on hover also reachable by touch and keyboard?

**Performance:** Core Web Vitals, at the 75th percentile of real visits

| Value | Good up to |
|---|---|
| Largest Contentful Paint | 2.5 s |
| Interaction to Next Paint | 200 ms |
| Cumulative Layout Shift | 0.1 |

Lighthouse measures in the laboratory and has no Interaction to Next Paint; Total Blocking Time stands in for it. Only limits set in the project block.

**Operation**
- Do links lead somewhere and buttons do something, and are both built as such (`a`, `button`)?
- Do back, reload and a shared address lead to the expected place?
- Do fields have `autocomplete` and the right `type`?
- Does the focus move into an opened dialog and back again after closing, and does Escape close it?

**Motion**
- Does the page respect `prefers-reduced-motion`?
