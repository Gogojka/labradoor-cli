# PR 1: "studio" skin and a Links page (opt-in)

**Open it:** https://github.com/ebjerk01/labradoor/compare/main...Gogojka:labradoor-cli:skin-studio?expand=1

Title: `Optional "studio" skin and a Links page`

---

## What

An optional look for Labradoor, chosen per account in **Settings → You → skin**. `classic` (today's look) stays the
default; nothing changes for anyone who does not pick the other one.

- **Skin `studio`** (`ui/src/skins/studio.css`, every rule under `:root[data-skin="studio"]`): real section titles
  instead of `~/paths`, every block as its own card, the ticker off by default.
- **Links page** (`ui/src/views/Links.svelte`, shown with the studio skin): a start page of your own. Groups of links
  you add by hand (name, url, note, icon, optional status from an object), drag to reorder, export / **import links
  (JSON)**, and a "Services" group that lists every object a module offers an "open" link for. Saved per account
  (prefs `links.groups`, `links.services`). No external requests: the CSP stays `'self'`, icons are letters, emoji or
  the shell's own icon set.
- `docs/skins.md`: what a skin is, what `studio` changes, how to add another one.

20 files, +444 −19: the skin, the Links view, and one- or two-line edits in existing views so the skin can style them.

## Why

The terminal look is the project's identity and stays the default. I wanted plainer titles and a page of my own links
to open first, without changing anything for people who like it as it is. A skin does that, and the mechanism is
there for other skins.

## How to try

```
npm ci && npm run build && node tests/module_isolation.test.mjs && python3 -m unittest discover -s tests
```

Deploy as usual, then **Settings → You → skin → studio**. The Links page appears first in the rail; `edit` → `+ group`,
`add link`, or `import` and paste a list of groups:

```json
[{"title": "Media", "links": [{"name": "Jellyfin", "href": "https://jellyfin.example", "icon": "play"}]}]
```

## How to turn it off

Settings → You → skin → `classic`. To drop it from a build: remove the `import './skins/studio.css'` line in
`ui/src/main.js` and the `studio` entry in the skin list; the Links view is only reachable with the skin.

## Tests

Build passes; all `tests/*.test.mjs` pass; `python3 -m unittest discover -s tests`: 247 tests OK.
