# Stillmint website

Static multilingual website for Stillmint. Default language: English. Supported product locales: en, zh-Hans, de, es, fr, ja, ko.

## Build and verify

```sh
node scripts/build.mjs
node scripts/check.mjs
python3 -m http.server 8765 --bind 127.0.0.1 --directory dist
```

Open `/en/`. Every locale has home, features, pricing, support, privacy, terms and purchase-policy. Existing English root and policy routes are preserved. All pages work without browser JavaScript.

- `src/content.mjs`: complete translated content.
- `src/site-config.mjs`: supplied domain/email and verified availability configuration. Do not invent a Store ID or price.
- `dist/assets/site.css`: responsive shared styling.
- `docs/asset-provenance.json`: screenshot source and SHA256. Screenshots are actual app views from a dedicated iPhone Simulator using demonstration data, not physical-device screenshots.
- `docs/website-prd-20261205.md` and `docs/website-design-technical-20261205.md`: scope, facts and implementation.

## Canonical source and publication

This directory is the current seven-language source for https://stillmint.upupdays.com. It is maintained alongside the iPhone app in the Stillmint GitHub repository. `web/stillmint-public` is an older local website and is not the current site.

`dist/` is included because the site is deployed as static files and the build reuses the first-party images and stylesheet in `dist/assets/`. Run the build and checker above before publishing. Node.js 22 or later is recommended.

The original working source was copied from `productline/sites/stillmint-website` without its nested Git history, `.openai` hosting identity, or raw QA logs. The imported source uses `publication: public`; this records the source setting rather than proving any current server or App Store status.

No server deployment is performed by committing this directory. App Store pricing, purchase availability and historical paid-download entitlements must be checked separately. `appStoreURL` remains unset until an owner-verified storefront URL is supplied.
