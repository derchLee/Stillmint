# Stillmint for iPhone

Native SwiftUI iOS17+ photo/video review utility. Analysis and saved progress remain on device. Users choose what to delete and Apple Photos presents confirmation; no developer media upload, account or advertising SDK.

## Current release inputs —2026-12-06

- Bundle com.upupdays.stillmint; Apple Team Q83X7B225C; version1.3/build16. project.yml and Stillmint.xcodeproj share these inputs. Do not increment blindly: check ASC version/build uniqueness before upload.
- Lifetime non-consumable for new sales: com.upupdays.stillmint. Verified, unrevoked legacy com.clearkeep.lifetime purchases remain entitlement-only compatible.
- Free lifetime-cumulative allowances: 100 confirmed ordinary deletions, 20 saved/refetch-verified full video compressions and 5 completed ZIP archives. No daily reset. Samples/failure/cancel/unverified operations do not consume completed-use allowance. Lifetime unlocks unlimited eligible use of all three, subject to device/storage/protection constraints.
- Website https://stillmint.upupdays.com ; email elber19960712@gmail.com. CK_WEBSITE_URL configures the HTTPS origin; LegalLinks derives /{language}/{privacy|terms|support}/ and /{language}/. Do not restore obsolete per-page URL build keys.
- Native and website languages: en, zh-Hans, de, es, fr, ja, ko. App language follows iOS app/preferred language, unsupported resources fall back to English. StoreKit uses Apple's localized displayPrice. Seven store localizations are optional.

## Build and configuration checks

Open Stillmint.xcodeproj. project.yml is the generation source and must stay aligned with published identity/version, deployment and signing inputs. A Team ID is public metadata; credentials/certificates/profiles remain outside source. No xcodegen regeneration is required for normal builds.

```sh
xcodebuild -project Stillmint.xcodeproj -scheme Stillmint -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
python3 scripts/check-release-readiness.py --config docs/release/release-config.owner-input.json --app /absolute/path/Stillmint.app --check-urls
python3 scripts/test_release_readiness.py
```

The read-only release preflight inspects resolved identity/version, CKWebsiteURL,28 public localized routes and fixture/manifest presence. It never signs/uploads, contacts ASC or certifies external gates; exit1/G4 BLOCKED is intentional while owner/runtime evidence is external. Unknown owner legal/contact fields remain null until provided. See AppStore/owner-input.md.

```sh
scripts/run-tests.sh unit -testLanguage en -testRegion US
scripts/run-tests.sh e2e -testLanguage en -testRegion US
scripts/run-tests.sh storekit
```

Use isolated DerivedData and a dedicated simulator. Suites must not compete for a device. ClearKeep.storekit belongs only to the separate StillmintStoreKit host, not the shipping app. Local StoreKit tests are not real ASC/Sandbox purchase evidence.

## Evidence boundaries

Nov29 actual ASC evidence established the existing lifetime product, US$19.99 and174 selected IAP regions excluding CHN, valid PaidApps/bank/tax/810 and internal-only TestFlight1.3(14). It did not establish production review readiness. Internal Testing Only14 cannot be submitted to App Review. Current ASC fields and unique upload number require fresh owner login; this session does not update them.

Dec05 earlier functional snapshot recorded290 distinct safe unit cases,7 simulator UI cases and selected real-device ZIP/media/data-preservation checks with explicit limitations. Later policy-link changes had6 targeted unit cases and42 simulator link opens; neither set is a claim of current whole-app certification. Older documents such as docs/release/submission-validation-2026-10-28.md and docs/localization-validation-2026-11-01.md remain historical; old failures are not current test results.

## Before submission

Follow AppStore/release-checklist.md and AppStore/review-runbook.md. Preserve ordinary review decisions across rescan group changes; verify final candidate full Photos/video/ZIP flows, permissions/iCloud/low-space interruption, real Sandbox purchase/restore/revocation and quota safety. Build a complete current device archive, distribute normally to App Store Connect and verify processing/TestFlight. Development archive signing may be resigned during distribution.

Finalize accurate store screenshots, metadata, owner name/phone/copyright, privacy/dependency audit, age/digitalgoods/export questionnaires, trader status and selected app countries. First Non-Consumable must accompany a new app-version review. No repository document or unsigned build guarantees App Review approval.

## Website source

The current seven-language official website source is in [web/stillmint-website](web/stillmint-website/README.md). Build and verify it with `node web/stillmint-website/scripts/build.mjs` and `node web/stillmint-website/scripts/check.mjs`. The static `dist/assets` inputs are intentionally versioned; no hosting credentials are included.

## Current limitations

The paid-download-to-free transition discussed on 2026-12-08 is not implemented in this snapshot. Current permanent entitlements recognize verified lifetime In-App Purchases, not a historical paid app download. Publishing source does not change App Store pricing or grant that missing entitlement. Dated submission packs and validation reports remain historical evidence and can reference earlier builds or SKUs; use the current project configuration for builds.
