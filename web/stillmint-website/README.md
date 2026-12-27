# Stillmint website

The static site at [stillmint.upupdays.com](https://stillmint.upupdays.com/) links to [Stillmint on the App Store](https://apps.apple.com/app/id6831987490). The default language is English. Download availability and prices depend on the visitor’s storefront.

## Build and verify

Use Node.js 22 or later. From this directory, run each command in order.

```sh
node scripts/build.mjs
node scripts/check.mjs
python3 -m http.server 8765 --bind 127.0.0.1 --directory dist
```

Open [the English homepage](http://127.0.0.1:8765/en/) or [the Simplified Chinese homepage](http://127.0.0.1:8765/zh-Hans/). The seven languages (en, zh-Hans, de, es, fr, ja, ko) each have home, features, pricing, support, privacy, terms and purchase policy pages. English and Simplified Chinese also have guide indexes and guides for comparing photos, compressing videos and exporting originals as ZIP files.

## Update the site

- Edit `src/content.mjs` for product and policy copy, `src/seo-content.mjs` for search snippets and guides, and `src/site-config.mjs` for site settings and the App Store URL.
- Keep `dist/assets/` in place. The generator uses its stylesheet and images as inputs. Screenshot sources and checksums are in `docs/asset-provenance.json`.
- Rebuild and commit the generated files with the source changes. The checker validates the 57 canonical pages, download links, localized metadata, structured data and sitemap. Older English paths still point to their canonical pages under `/en/`.

Publish the full `dist/` tree as the static document root. Committing the files does not deploy the site.
