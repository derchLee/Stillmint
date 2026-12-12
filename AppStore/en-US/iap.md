# In-app purchase — en-US

Updated 2026-12-06. Local material; no ASC update performed.

## Existing Lifetime Unlock

- ProductID: `com.upupdays.stillmint` — current lifetime product for new sales. Legacy com.clearkeep.lifetime is entitlement-only compatible.
- Type: Non-Consumable; reference: Stillmint Lifetime Unlock.
- Display name: `Lifetime Unlock`
- Proposed updated description: `Unlimited cleanup, compression and ZIP.`
- Action disclosure: One-time purchase. Unlimited eligible cleanup, full video compression and ZIP archives. No subscription or recurring charge.
- Show Apple's StoreKit-localized total price; never substitute a hardcoded price.

Historical ASC verification on 2026-11-29: US$19.99,174 of175 regions selected, CHN excluded, en-US/zh-Hans localizations saved. Future-region automatic availability and Family Sharing were not enabled. PaidApps, bank, US tax forms and810 were valid; DSA was under review. Product was Ready to Submit with no IAP review screenshot uploaded at that time. Recheck current status; do not infer unchanged prices/availability or redo financial submissions. App availability is separate from IAP availability.

## Implemented allowances

- 100 confirmed ordinary deleted items, 20 successfully Photos-saved/refetch-verified full compression jobs, 5 successfully completed ZIP archives.
- Separate lifetime-cumulative quotas, no daily reset; preview/failure/cancel/unverified operation consumes no successful-use allowance.
- Same-operation retry/recovery is idempotent. Distinct successful jobs count separately.
- Lifetime grants unlimited eligible use of all three; refund/revocation returns to preserved actual free usage.
- Compression defaults to Keep both; no automatic original deletion. Trusted exact source/output verification is required for an original-cleanup allowance exemption; protection and explicit Photos confirmation always apply.
- ZIP uses original resources and a verification manifest; it is not guaranteed to reduce size, and originals remain. Exported original metadata may contain location.

## Review and Sandbox checklist

Capture an actual IAP review screenshot with the localized price visible. The first Non-Consumable must be associated with a new app-version submission. Internal Testing Only build14 is historical beta evidence, not a production submission candidate.

Record final-candidate real enabled-storefront catalog, purchase, cancel, pending, verification failure, restore, relaunch, refund/revocation, reinstall/device change, free/paid allowance boundaries and selection retention on failure. Existing configuration or local StoreKit results do not certify these transactions. No current transaction success is claimed here.

Legacy `com.clearkeep.cleanup_pass_30d` and `com.clearkeep.pro.annual` remain compatibility-only for verified original entitlement rules; do not request or offer them for sale.
