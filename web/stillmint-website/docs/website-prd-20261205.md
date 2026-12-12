# Stillmint website PRD

Date: 2026-12-05 · Owner: prd_agent · Status: IMPLEMENTED, independent validation pending · Scope: website, no iOS feature changes

## Confirmed inputs

- Product: Stillmint: Photo Cleanup. Current iOS project: `/Users/lidongqiang/Desktop/Stillmint/Stillmint.xcodeproj` (Dec05 build WorkspacePath verified); verified display name Stillmint and installed device bundle `com.upupdays.stillmint` 1.3 / build 15.
- Intended custom domain: `stillmint.upupdays.com`. Support: `9960712@gmail.com`. Default launch language: English; all seven languages in latest source: en, zh-Hans, de, es, fr, ja, ko, including every policy/support page.
- Brand line: “Keep the photos that matter”. The website helps iPhone owners understand what they can review, how deletion/compression works, and the purchase/support conditions.
- Never claim cache/RAM/other-app cleanup, contacts cleanup, perfect detection, guaranteed recovery, permanent backup or one-tap undo.

**Current-source gate:** Dec05 source and all seven locales are identified. Privacy and function details use the final facts agent current-source report. Historical workspace facts are excluded.

## Latest-source facts (verified 2026-12-05)

Latest Dec05 source inventory has seven languages (en/zh-Hans/de/es/fr/ja/ko), Archive ZIP as an independent organize tool, and cumulative free rules 100 deletions + 20 successful compressions + 5 ZIP operations. These are cumulative allowances, not a daily reset. The final current-source report verifies PhotoKit/iCloud exceptions, local processing, ZIP metadata including location, Keychain cumulative quotas and Activity retention (200 entries / 12 months).

## User outcomes and scope

| Requirement | User story and acceptance |
|---|---|
| WEB-01 Product home | Visitor reads the English home, sees the actual app and understands photo review before deleting. Real device screenshots have provenance; illustrative content is explicitly labeled. |
| WEB-02 Features | Visitor understands review → compare/protect → confirm as an actual process. Video compression and Archive ZIP are visually separate tools; original preservation and later cleanup are explained. No invented capabilities or numerical recovery claims. |
| WEB-03 Plans and regions | Visitor can distinguish free review/allowances (100 deletions, 20 compressions, 5 ZIPs, cumulative) and one-time lifetime unlock. No invented price, trial, recurring charge or store availability. Region guidance states the Apple Account store and actual App Store page determine availability and local price; no in-site checkout. |
| WEB-04 Help and contact | Visitor opens functional mailto support, reads permission/deletion/compression/purchase FAQs, and knows to include app/iOS version. No fake ticket submission, SLA or account deletion UI. |
| WEB-05 Privacy | App and website processing are distinguished. Only source-verified local processing/SDK/network claims; support email, hosting logs, device permissions, retention/deletion and request channel disclosed. No “zero data” claim from local-only inference. |
| WEB-06 Terms and purchase policy | All supported languages have actual terms + purchase/refund guidance, Apple standard EULA and Apple refund workflow. No fabricated company, legal jurisdiction or unlimited refund promise. |
| WEB-07 Localization | Every route has a counterpart in every supported product language; language switch preserves page. Headings, nav, captions, alt text, policy text, dates and metadata translate; html lang/hreflang/canonical valid. EN default. |
| WEB-08 Responsive access | Usable from 320px to desktop without overflow; keyboard focus/skip link, semantic landmarks, readable 16px body, reduced-motion support; links identify purpose. |
| WEB-09 Operational truth | All email/domain references configured centrally. No false App Store link; once valid ID is supplied it can be enabled from config. Country list status does not imply checkout. Custom DNS requires owner domain-control confirmation via native returned records. |

## Pages and routes

`/` → English home. Each verified product locale has a physical route, `/features/`, `/pricing/`, `/support/`, `/privacy/`, `/terms/`, `/purchase-policy/`. Pricing contains region/language distinction and a clearly labeled storefront availability explanation; separate regions page optional only if real region data supplied. Footer links support, privacy, terms, purchase policy and language.

## Content facts and publication limits

Only a private Site preview may launch with unverified commercial details. Preview uses honest text (“Local prices and availability are shown in the App Store”; “Contact us for availability”), not placeholders posing as active sale. No App Store badge/CTA without a verified public ID. User has not supplied legal operator name, trader details, approved release regions, exact plans/prices or DNS records; do not invent. Lack of legal operator identity must be recorded for public-launch review; support is accurately “Stillmint developer” with provided email. Site audience remains owner-private unless user explicitly authorizes wider access.

## Acceptance evidence

Map WEB-01..09 to static/content checks and browser QA; check both locales across all pages, links, no placeholder content, overflow and keyboard interactions. Capture screenshot provenance (device/app version/date/screen) without disclosing private personal photo libraries. Phone screenshots from simulator never labeled physical device. Pricing and privacy use implementation facts and official Apple policy report, not competitive material.

## Inputs

- `memory/task_outputs/product_website_facts_20261205.md` (facts agent, final source/privacy addendum pending)
- `memory/task_outputs/product_website_policy_regions_20261205.md` (Apple official sources, verified 2026-12-05)
- `docs/branding/brand-design-2026-10-24.md` (existing Stillmint brand)

## Implementation disposition

Seven complete languages produce 49 physical pages, preserving root English and /privacy /terms /support aliases. Eight actual app screenshots from a dedicated iPhone Simulator with sample data are retained with SHA provenance; no physical-device screenshot is claimed. All 7 homepages use the matching product-language screenshot. Verified default iOS17 and iPhone scope. Contact uses the user email, no invented App Store URL/price/legal name. Actual source: Desktop/Stillmint; Site checkout remains productline/sites/stillmint-website because old Site credentials are unavailable.
