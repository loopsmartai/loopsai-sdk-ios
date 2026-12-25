# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.6.0] - 2026-12-25

### Added — Loops AI Advanced Analytics (`LoopsAIAnalytics`)

- **Embedded native analytics collector (`LoopsAIAnalytics` SPM product)**: bundled inside `LoopsAIChatSDK` and remotely controlled per-channel from the Loops AI dashboard (`iOS App` channel, fail-closed when disabled). Shares `site_visitor_id` / `site_session_id` with the embedded chat WebView for unified line-item attribution.
- **Offline queue & batch delivery**: consented events are kept in a backup-excluded on-device queue (up to 200 events or 1 MB, prioritizing commerce events) and sent in batches. Checkout, purchase and background transitions trigger an immediate send; network errors, `429` and `5xx` responses are retried, and unsent events are replayed on the next launch.
- **Consent propagation (`LoopsAIChat.setAnalyticsConsent(_:)`)**: single entry point that controls both the native collector and the embedded chat WebView. Passing `false` stops emission and wipes unsent events and local anonymous identifiers; while no decision has been made, nothing is sent and previously consented events stay on the device.
- **Commerce & search APIs**: `LoopsAIAnalytics.trackPurchase(transactionId:value:currency:items:)`, `LoopsAIAnalytics.trackSearchSubmit(queryLength:resultCount:)`, `LoopsAIAnalytics.screen(_:context:)`, and `LoopsAIAnalytics.track(_:properties:)`.
- **Host overrides (`LoopsAIAnalyticsOptions`)**: optional `loopsAIAnalytics` property on `LoopsAnalyticsConfig` plus opt-in `autoHookFirebase` read-only bridge for existing GA4/Firebase events.

## [1.5.0] - 2026-12-22

### Added — native cart bridge & VTO media playback

- **Native cart bridge (`LoopsAICartHandler`)**: attach a `cartHandler` via `LoopsAIChat.present`, `LoopsAIChat.makeViewController`, `LoopsAIChatView`, or `LoopsAIChatViewController.cartHandler`, and push external native cart changes with `notifyCartUpdated(_:)`. Requires the Loops AI web chat runtime with mobile SDK cart support; older web runtimes safely ignore the capability.
- **`cartHandler` ownership**: `LoopsAIChatViewController` strongly retains `cartHandler` so short-lived adapter instances stay alive during async cart calls; handlers must avoid strongly capturing the chat view controller (use `[weak vc]` / `[weak self]` to prevent retain cycles).
- **WebView inline media autoplay**: `WKWebViewConfiguration` sets `allowsInlineMediaPlayback = true` and `mediaTypesRequiringUserActionForPlayback = []` so VTO camera preview plays inline without a user gesture. Because WebKit has no per-element autoplay allowlist, this applies to all media elements inside the chat WebView.

### Added

- Added optional widgetVersion, previewToken, and agentVersion configuration, plus developmentMode URL selection.
- Isolated warm runtimes by version, preview token, and development mode.

### Added — server-controlled availability

- **`LoopsAIChat.fetchAvailability(agentId:)`** — reports whether the agent is
  active for this platform. Reads the iOS channel's own Active/Passive status and
  falls back to the web channel when the iOS channel is unset, so hosts can show/
  hide their chat entry point and toggle iOS independently of web and Android from
  the dashboard, without an app update. Fails open on network errors.
- **`developmentMode` / `designMode`** config flags — load the runtime even when
  the channel is inactive (staging / QA / design preview).
- **Host-managed widget visibility** — the SDK now drives the web runtime's
  visible state itself (`hostManagedVisibility=true` on the load URL plus a new
  native→web `widgetVisibility` bridge action sent on present/dismiss), so
  `loops_ai_widget_opened` analytics fire on every open — including warm
  keep-alive reopens that previously emitted nothing.
- **Queued `openWithSearch`** — calls made before the web runtime is ready are
  no longer dropped: the last query is stored and flushed as `searchEscalation`
  when the engine becomes ready.

### Added

- **`closeButtonSlotWidth`** config (default `36` pt): width the chat header and
  panels keep free at the trailing edge for the native close button. Panels
  show a leading dismiss chevron instead of their own close button.
- **`headerLayout`** config (`LoopsHeaderLayout`): choose which header actions
  (`history`, `newChat`, `favorites`, `fittingRoom`, `cart`) appear on the left
  and right. `nil` keeps the default layout.

### Fixed

- **`initConfig` / `initContext` are resent for every loaded document**, including
  reloads, Retry and `startNewConversation()`.

### Changed

- **Analytics channel is now `"ios"`** (was `"mobile_app"`): canonical events are
  relabelled with the per-platform channel, following the platform split of the
  former single mobile channel. Events also carry a **`kind`** field
  (`"ecommerce"` | `"interaction"`) discriminating canonical ecommerce events
  from customer-interaction events; it defaults to `"ecommerce"` when absent.
- **Production-only environment**: the SDK now targets `chat.loopsai.com`
  everywhere. `LoopsEnvironment.test` was removed; `.production` and `.custom(URL)`
  remain. Keeps the iOS and Android SDKs in lockstep.

### Fixed

- `loops_ai_widget_opened` was attributed `open_source: "bubble"` even when the
  chat was opened via `openWithSearch`; the search escalation now reaches the
  runtime before `visible=true` so the open is attributed `search_escalation`.
- `loops_ai_search_clicked` could be lost when `openWithSearch` was called
  before the web `ready` handshake (the call was silently dropped).

### Removed

- **Voice mode** is no longer exposed: the `openVoiceMode()` entry point and the
  `voiceModeEnabled` / `speechToTextEnabled` feature flags were removed (the
  `startVoiceMode` bridge action is retained internally, server-gated).

## [1.0.0] - 2026-06-15

### Added

- **v2 bridge**: typed `nativeAction` envelope (`protocolVersion 1`),
  full web→native / native→web action allowlists, native session ownership
  (`_lsuid`/`_lscid` re-injection), `ready` handshake, and host
  callbacks (`onReady`/`onMessage`/`onResponding`/`onProductQuoteChanged`/
  `onConversationActive`/`onAnalyticsEvent`/`onError`). `LoopsEnvironment` enum.
- **New-conversation control**: `LoopsAIChatViewController.startNewConversation()`
  and `LoopsAIChatConfig(startFresh:)`. Loads with `fresh=true` and omits `_lscid`
  so the runtime starts a brand-new conversation instead of resuming the last one
  (local cache _and_ the server's most-recent). Fixes entry points like "Ask AI"
  that should feel fresh, and gives hosts a real "new chat" action.
- **Flow modes**: `openWithSearch(_:productsOnly:)`,
  `startTryOnFromQuote()`, `openVoiceMode()`, `syncCustomerDetails(customerId:)`,
  `setWebsiteFont(_:)`; `LoopsFeatureFlags` forwarded via `initConfig`;
  `WKUIDelegate` microphone-capture grant for voice (host must add
  `NSMicrophoneUsageDescription`).
- **Embed parity actions**: `clearProductQuote()` (drop the active quote chip),
  `closeOverlays()` (close a web overlay — VTO/size/sidebar — without unloading the
  WebView, e.g. on a back gesture), and automatic `mobileStateChange` on
  rotation/size-class change (compact = `horizontalSizeClass == .compact`). Closes
  the remaining gap vs the web embed's host→iframe action set.
- **Native analytics**: `LoopsAnalyticsEvent` (canonical, forced
  `channel:"mobile_app"`), `LoopsAnalyticsDispatcher` (always-on `LoopsSinkAdapter`
  with an optional customer adapter), `HttpWebhookAdapter`, `BlockAnalyticsAdapter`
  (decouples Firebase/Mixpanel/Segment), `LoopsAnalyticsConfig`.
- **Host-emitted native events**: public `LoopsAnalyticsEvent(event:params:context:)`
  initializer + public `LoopsAnalyticsDispatcher.dispatch(_:)`, so a host app can
  push its own canonical events (e.g. a commerce funnel — `add_to_cart`,
  `begin_checkout`, `purchase`) through the same sink the bridge uses. Mirrors the
  web dispatcher's `trackCanonicalEvent`.

### Changed

- **`openWithSearch(_:productsOnly:)` now defaults `productsOnly` to `true`** —
  matching the web embed's `openWithSearch` (`isOnlySearchProducts: true`). The old
  default (`false`) escalated the query into the conversation, so an "AI search"
  surfaced as an ordinary chat message instead of product results. Pass `false`
  explicitly for the conversational-escalation behavior.
- **Session storage** moved from Keychain to `UserDefaults` — the correct medium
  for a pseudonymous id: it survives app relaunch (the iOS WebKit storage-loss bug
  we fix) but is cleared on uninstall, so a reinstall starts a clean identity
  rather than resurrecting the old id + conversation history.
- Strict-concurrency: `LoopsAnalyticsAdapter`/`LoopsAnalyticsDispatcher`/
  `LoopsAnalyticsConfig`/`LoopsAIChatConfig` are now `Sendable`.
- Session bootstrap retries transient failures (5xx / transport) with exponential
  backoff (3 attempts) instead of a single-shot POST.
- Added DocC doc comments and accessibility labels/hints.

## [0.1.0] - 2026-03-27

### Added

- `LoopsAIChatConfig` — configuration with agentId, context, locale, and baseURL.
- `LoopsAIChatContext` — typed context model for productContext and userContext.
- `LoopsAIChatDelegate` — protocol for receiving close and openURL requests.
- `LoopsAIChatBridge` — WKScriptMessageHandler matching the B2C postMessage contract.
- `LoopsAIChatViewController` — UIKit core with WKWebView, loading/error states, and convenience methods.
- `LoopsAIChat` — static API for modal presentation and navigation push.
- `LoopsAIChatView` — SwiftUI wrapper via `UIViewControllerRepresentable`.
- Convenience methods: `sendMessage(_:)`, `suggestSize()`, `startVirtualTryOn(product:)`.
