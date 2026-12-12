# Stillmint website design and implementation

Date: 2026-12-05 · Owner: design_agent · Status: IMPLEMENTED, independent validation pending · Native Sites deployment owned by root

## Visual direction

Subject: a calm iPhone photo review tool for people who want to decide what stays. The single visual signature is the existing mint “keep” bookmark attached to an actual app screenshot, echoing the verified app icon. The story is deliberate review, not a dramatic disk scanner or fake recovered-space counter.

Reuse brand: Deep tide `#152F3B`, Mint keep `#66D6AD`, Deep teal `#247F79`, Pale mint `#B6E4CC`, Porcelain `#F4F7EF`; website white `#FFFFFF`. The light reading surface is clean white, not beige. Text uses Deep tide, muted text a contrast-safe slate; no low-contrast mint body text. Hero has a broad mint field with quiet ink typography and an offset real-phone crop, not a standard three-card SaaS grid or neon dark dashboard.

Typography: restrained `Georgia` display headlines paired with the native `-apple-system/BlinkMacSystemFont/Segoe UI` body stack; Chinese display falls back to system serif and body to system CJK. No remote font calls. Body 1rem minimum, utility 0.875rem; headline clamp with tight but readable spacing. Keep serif to the principal product thesis and page titles, ordinary headings native sans. Choose calm asymmetry instead of decorative numbered editorial columns.

Layout narrative:

```text
Header   icon + Stillmint     Features  Pricing  Support     Language selector
Hero     Keep the photos     [actual iPhone app view + mint keep bookmark]
         that matter.
         [Explore features] [Plans and availability]
Review   large honest app screenshot  /  Review, compare, decide
Video    separate still from video    /  Make a smaller copy first
Trust    local/source-backed facts    /  permission and deletion boundaries
Close    product next step + support
Footer   privacy / terms / purchase policy / contact / language
```

A real screenshot, native icon and precise copy provide the visual richness. Do not create fictitious UI as if it were the app. If private-device library cannot be safely shown, use empty/safe app screens or explicitly marked demonstration assets; known legacy simulator images may be used only with honest provenance. Motion limited to mild CSS hover and a single initial reveal; prefers-reduced-motion removes movement. No animated statistics, autoplay, tracking embed or unrelated service.

Self-critique: a generic mint cleaning site would promise faster phones and a large reclaimed-byte badge. This design removes both and bases its memorable composition on the app's “keep” bookmark and user-controlled photo comparison. Avoid a flat grid of repeated feature cards; feature pages use alternating screenshot/detail sections and concrete workflow.

## Source and routes

Checkout `/Users/lidongqiang/Desktop/productline/sites/stillmint-website`. Preserve `.openai/hosting.json` Site ID `appgprj_6b140545176c8191a0b792bc59efc240` and static directory `dist`. Implement a dependency-free static generator (`scripts/build.mjs`) from locale/content config into physical localized HTML pages. Share local stylesheet and minimal navigation code. `dist/index.html` serves/redirects to English without geo/IP routing. No SPA-only policy URLs.

- `src/content.mjs`: complete structured dictionaries for every verified product locale; page sections and safe inline links, alt text.
- `src/site-config.mjs`: name/domain/email, storefront ID null until verified, plan mode one-time, availability verification date/status, locale map.
- `scripts/build.mjs`: escaping/rendering; locale/page matrix; canonical/hreflang/x-default; title/description/OpenGraph; sitemap and robots aligned with audience state. Avoid search indexing owner-private preview as if publicly launched.
- `dist/assets/`: actual app icon, provenanced optimized screenshots, shared CSS and progressive-enhancement JS.
- `docs/asset-provenance.json`: device/source/permission/version/date/caption/SHA. No private originals committed.
- `scripts/check.mjs`: locale route parity, required metadata/content links, local link target existence, images and no missing keys; meaningful static checks only.

Links are ordinary anchors and language switch preserves page. A static details/summary FAQ works without JS. Mobile nav should work with keyboard and no JS (CSS wrap or details); do not use a fragile hamburger requiring hydration. Website stores no visitor preference by default and has no contact form backend, analytics SDK, external fonts, newsletter or checkout. Mailto goes to actual supplied support email. Website privacy still mentions hosting access/security logs because static hosting does not mean no processing.

## Policy and commercial data boundaries

Use fact agent's exact app data flows before final privacy writing. Mention Apple/App Store purchase handling and source-verified entitlement state, not payment-card handling by developer. Use official refund/EULA links. Do not imply website language equals availability in China or that all 175 store countries are enabled. A region data model can be future-extensible; no purchase-ready badge for unverified regions. User's actual selling territories require App Store Connect verification, banking and tax setup outside this website task.

No invented operator corporation/address/governing law. Explain site's purpose and developer contact, standard App Store licensing relationship and reasonable factual usage conditions. Record missing legal identity as a public-launch content issue. Do not place internal implementation jargon or configuration warnings into the consumer feature flow; use clear user-facing availability statements instead.

## Build, verification and publishing

Implement then `node scripts/build.mjs` and `node scripts/check.mjs`. Root reads Sites local-preview guide before preview; browser QA at mobile/tablet/desktop, each locale home and policy routes, with representative long translations and RTL if applicable. Review screenshot visibility and no private photo content. Static build has no npm dependency installation. Packaging/source synchronization/native deployment done only by root with Sites skill. Default published audience remains owner-private. Custom domain attached via native Sites API after successful deployment; returned DNS is reported exactly and cannot be claimed active until native status verifies it.

## Completion criteria

All WEB-01..09 have evidence, page language parity and functioning navigation; unsupported promises removed; privacy/purchase facts distinguish confirmed and unavailable information; real screenshots captioned/provenanced; release URL verified by native deployment response. Public custom-domain release remains separate from owner-private preview and requires truthful final commercial/operator data.

## Updated source constraint

The final latest-source facts confirm all seven languages, English default. Current source is Desktop/Stillmint; the old productline app copy is excluded from content evidence. Layout sets dir per locale; RTL navigation and content must be tested if inventory includes RTL.

## Latest locale inventory

Dec05 product source is `/Users/lidongqiang/Desktop/Stillmint/Stillmint.xcodeproj`. Build all routes for `en`, `zh-Hans`, `de`, `es`, `fr`, `ja`, `ko`; all use LTR. HTML language uses the exact BCP47 tags; pathname may retain `zh-Hans` to avoid ambiguous zh. Default / routes to /en/. Feature sections distinguish photo review, video compression, and Archive ZIP as separate modules with visible rules and different screenshots/captions.

## Actual implementation and verification

`node scripts/build.mjs` emits 49 localized pages plus existing English aliases and 404. `node scripts/check.mjs` checks 49 pages, locale key/section parity, all 7 alternate links, contact, local assets, 987 local links and source-language screenshots. No npm dependencies, JS runtime or external fonts required. Static server on 127.0.0.1:8765 started after local-preview instructions and /en/ HTTP200 confirmed. Screenshot manifest at docs/asset-provenance.json; en image SHA 08bdcd6a681a50ba51ccfe06310230b89fca060127b492ea4f596b4cbfb5777f after replacing a launch-white source screenshot. Existing public Site is read-only to this account; new owner-private Site ID unchanged.
