# UI direction — chosen: A "Flight deck" (user pick, 2026-11-27)

Reference render: `docs/notes/mockups/direction-a.png` (1440x900 @2x; Liquid Glass approximated — use real `glassEffect` in the app).

- Dark graphite base; floating Liquid Glass sidebar and toolbar pills. A matching light theme is required, with the same hierarchy.
- **Electric amber is the only signal colour**, reserved for "waiting on you": the sidebar badge, the WAITING chip on a card, the selected card's rim and glow, and session tiles that are waiting. Errors use a muted red chip only.
- **Inbox cards:**
  - an amber WAITING <age> chip, then project · session id, with the tool kind in the top right;
  - a large semibold headline and a secondary one-line description;
  - the command or path in an SF Mono recessed well;
  - Approve (filled light pill), Deny (outlined pill) and Reply, each with a keycap hint (A / D / R), and "Open live view" at the right.
- **Header:** "Inbox", with "3 waiting on you · oldest blocked 12m"; search with a `/` hint; "New session ⌘N".
- **Sidebar:** Inbox (count badge), Sessions, Decided for you; a Projects list with amber dots for projects waiting; the host connection status (`studio.local · connected · 4 ms`) at the bottom.
- **Bottom:** a sessions tile strip with name, task, age and status chip; a key-hint legend (j k move · a approve · d deny · r reply).
