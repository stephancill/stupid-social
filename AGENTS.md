# Project Conventions

## Project Structure

```
Sources/
  StupidSocial/                     # App UI layer (SwiftUI views)
    AppContainer.swift              # App-layer composition root
    AppDelegate.swift               # APNs token, notification taps, inline replies and foreground presentation
    ChatBackgroundRefresh.swift     # BGAppRefreshTask: reloads the Chats list and loads changed chats ahead
    ChatControlServer.swift         # Command-line chat access on a Mac: token-checked JSON lines on 127.0.0.1
    ChatInbox.swift                 # Moves messages the notification extension left in the App Group inbox into the chat store
    WhatsAppLinkBackgroundTask.swift # iOS 26 continued processing task showing a phone-number link's progress in the system UI
    StupidSocialApp.swift           # iOS @main entry point
    Views/
      ContentView.swift             # Root view, container wiring
      FeedView.swift                # Main list + StoriesBar + story viewer triggers
      HomePager.swift               # UIPageViewController pager: Chats to the left of the feed
      HomeTitleStrip.swift          # The pages' large title as one "Chats  Notifications" row that scrolls with a swipe
      ChatsView.swift               # Chats list across Apron rooms, Spotify chats and Instagram threads
      SearchView.swift              # Cross-network profile search and recently opened profiles
      SearchBar.swift               # Shared search field modifier (Search, Chats), Chats' keyboard-docked bottom field, the drawer field's fill fix
      AccountFilterBar.swift        # Filter pills: accounts (feed, Chats search) and networks (Search)
      CompactListRow.swift          # Shared row insets for the feed and Chats lists
      ChatInfoView.swift            # Chat details for networks without their own screen (or the person's profile); header action buttons (Message, Mute, Archive)
      StoryComposerView.swift       # Full-screen story composer scaffold
      NotificationDetailView.swift  # Standard form-based notification detail
      ProfileDetailView.swift       # The profile for search, notifications, stories and one-to-one chats; X Posts/Media
      PostCardView.swift            # A post laid out as on its network, with its action bar, and the reply/quote composer
      PostActionBar.swift           # A post's counts and actions: reply, repost/quote, like, bookmark, share
      PostThreadView.swift          # A post's thread in post details: every earlier post, then the post, highlighted
      MediaViewer.swift             # Full-screen media pager from anywhere (profile grids, post cards, notifications, chat posts): zoom, caption with the action bar
      NetworkBadgeIcon.swift        # Shared social network icon badge
      ActorAvatar.swift             # Shared notification actor avatar with initial fallback
      CookieLoginWebView.swift      # LoginSheet scaffold and the cookie-capturing login page (GitHub, X)
      LoginConnectionForm.swift     # Shared add/settings form for web-login networks (X, Instagram, Spotify, GitHub)
      UnifiedStoryViewer.swift      # Full-screen unified story viewer
      StoryViewersSheet.swift       # Who viewed one of your Instagram stories (PersonRow, likes), opening profiles
      SpotifyPulseRing.swift        # Shared phase-driven pulse ring
      InstagramConnectionView.swift # Instagram credential setup
      InstagramLoginWebView.swift   # Instagram WebView login
      SpotifyConnectionView.swift   # Spotify credential setup
      SpotifyLoginWebView.swift     # Spotify WebView login
      GitHubConnectionView.swift    # GitHub credential setup
      GitHubLoginWebView.swift      # GitHub WebView login
      DiscordConnectionView.swift   # Discord account setup
      DiscordLoginWebView.swift     # Discord WebView login: captures the web client's token
      DiscordChatView.swift         # Discord chat: profiles from avatars, mentions and a DM's title; channel details; DiscordProfileView
      LinkedInConnectionView.swift  # LinkedIn account setup
      LinkedInLoginWebView.swift    # LinkedIn WebView login: captures the li_at and JSESSIONID cookies
      BlueskyConnectionView.swift   # Bluesky OAuth setup
      XConnectionView.swift         # X credential setup
      XLoginWebView.swift           # X WebView login
      FarcasterConnectionView.swift # Farcaster credential setup
      FarcasterExternalClientView.swift # Farcaster external client picker
      DebugConnectionView.swift     # Debug notifications toggle
      VoiceTranscriptionView.swift  # Settings → Voice Messages: add and remove transcription languages (tinyasr models)
      ApronServersView.swift        # Apron add-server form (Add Account → Apron): the server's sign-in methods; server detail
      WebAuthenticationSession.swift # ASWebAuthenticationSession for OAuth pages: Bluesky, Apron passkey and external sign-in
      ApronSignInChoices.swift      # A server as an invite shows it, and its sign-in methods: Add Account → Apron and links
      ApronLinkView.swift           # Confirmation sheet for opened Apron links
      ApronChatView.swift           # Apron chat: the shared chat plus members and profiles
      ApronMembersView.swift        # Apron room details (title, description, edit) and member list, opened from the chat title
      ChatDetailsHeader.swift       # A chat's details header (photo, title, description), member search and edit sheet, for member lists
      ApronProfileView.swift        # Apron user profile and shared avatar with presence dot
      SettingsView.swift            # Settings: account list, Add Account sheet, account detail, remove
      TelegramConnectionView.swift  # Telegram sign-in: phone, code, 2FA password
      TelegramChatView.swift        # Telegram chat: the group's details and members, or the person's profile, from the title
      TelegramProfileView.swift     # Telegram user profile from mentions, avatars and members: bio, last seen, Message
      WhatsAppConnectionView.swift  # WhatsApp linking: QR code or phone number and pairing code; linked status
  StupidSocialPush/                 # Shared with the notification extension: Web Push decryption, push store, notification content
    WebPushDecryptor.swift
    ApronPushStore.swift
    ApronPushNotification.swift
    ChatReminderPush.swift          # Reminder push registration (App Group) and the reminder notification's content
    NotificationSound.swift         # The notification sound chosen in Settings (App Group defaults), applied by the extension
    SharedChatStore.swift           # Opens the app's chat store; the App Group inbox where the extension leaves pushed messages
    TelegramPushNotification.swift  # Telegram push → sender and text; TelegramAvatarStore for the extension
    CommunicationNotification.swift # INSendMessageIntent donation and content update, shared with Debug
    PushExtensionLog.swift          # What the extension did per push, shown in Settings → Debug
    SpoilerText.swift               # The Telegram service account's login codes, hidden as spoilers
  StupidSocialNotificationService/  # Notification Service Extension: decrypts Apron pushes
    NotificationService.swift
  StupidSocialCore/                 # Shared core (models, services, sources)
    Models/
      AppModels.swift               # All public model types
      Account.swift                 # Account (one of any number per network) and its preferences
      ChatDestination.swift         # ChatDestination, the app's Chats-list aliases and ChatNetwork's networks; re-exports StupidChatKit
      CachedNotification.swift      # SwiftData cache model
    Services/
      AccountServices.swift         # Each account's clients and sources, rebuilt as accounts change
      FeedService.swift             # Central feed orchestration across accounts
      ApronService.swift            # Apron server list, tokens, and signed-in sessions
      ApronLiveFeed.swift           # Foreground WebSocket per Apron server for realtime feed items
      XChatLiveFeed.swift           # Foreground X Chat WebSocket: pushed events for open chats and the Chats list; typing both ways
      LiveConnection.swift          # One foreground connection per account: lifecycle, reconnect backoff, observers, catch-up
      LinkedInLiveFeed.swift        # Foreground LinkedIn realtime stream (SSE): messages, reactions, typing, conversations
      InstagramLiveFeed.swift       # Foreground Instagram Direct realtime socket (gateway.instagram.com lightspeed): new messages, changed threads
      ApronPushService.swift        # Apron push registration through the push.stupidtech.net relay
      ChatReminderPush.swift        # Chat reminders pushed to the user's other devices, scheduled on the relay
      AppMetrics.swift              # Every anonymous usage event and error sent to metrics.stupidtech.net
      MediaDownloads.swift          # The media viewer's saves: the original photo or MP4 (a Bluesky HLS video's uploaded blob) as a file
      BackgroundActivity.swift      # Keeps a refresh running when the app is backgrounded; cancels it when iOS's time runs out
      ApronRoomNotifications.swift  # Per-room notification levels mapped to mute and push triggers
      TelegramPushService.swift     # Telegram APNs registration (token type 1) after sign-in, at launch, on token change
      TelegramLiveRows.swift        # Reloads Telegram's Chats rows after message updates, so changed chats load ahead
      TinyASRTranscriber.swift      # Voice messages transcribed with tinyasr: audio decoding, language detection, the C API
      VoiceLanguageModels.swift     # tinyasr's languages and model files: catalogue, download, checks, what's installed
      WhatsAppLiveFeed.swift        # Foreground WhatsApp connection: login, reconnects, Chats list and open chat updates
    Sources/                        # Network clients + notification sources
      NotificationSource.swift      # Protocol definition
      InstagramClient.swift / InstagramSession.swift / Instagram*Models.swift / Instagram*Parser.swift / InstagramNotificationSource.swift
      InstagramProfile.swift       # Current web profile/posts queries and runtime configuration
      InstagramHomepage.swift      # Authenticated viewer and preloaded stories tray parsing
      InstagramDirect.swift        # Direct inbox/thread/send/read via web GraphQL, Chats list rows
      InstagramChatAdapter.swift   # Instagram Direct chat adapter: history, pushed messages, send, replies, reactions, read receipt
      InstagramRealtime.swift      # Direct's realtime socket: DGW framing, the sync payload (protobuf) and its deltas
      GitHubClient.swift
      GitHubActivitySource.swift
      GitHubNotificationSource.swift
      SpotifyClient.swift / SpotifyActivitySource.swift
      SpotifyChatAdapter.swift      # Spotify Messages chat adapter: history, polling, send, seen, track metadata
      SpotifyMessagesParser.swift / SpotifyMessagesSource.swift  # Spotify Messages (speechless) chats in the feed
      XClient.swift / XNotificationSource.swift
      FarcasterClient.swift / FarcasterNotificationSource.swift
      BlueskyClient.swift / BlueskyNotificationSource.swift
      BlueskyChat.swift             # Bluesky chat.bsky.convo models and calls (proxied through the PDS), facets, Chats list rows
      BlueskyChatAdapter.swift      # Bluesky chat adapter: history, polling, send, replies, groups (system messages, members, lock), post forwarding, reactions, read state
      DiscordModels.swift           # Discord REST/gateway payloads, snowflakes, permission bits
      DiscordClient.swift           # Discord REST client (web client headers) and DiscordGateway: READY state, live events
      DiscordChat.swift             # Discord text tokens (mentions, emoji, channels; editable text) and DiscordChatList (Chats rows, closed chats' live changes)
      DiscordChatAdapter.swift      # Discord channel and thread adapter: history, live events, send (files, albums, videos, stickers), buttons, replies, edit, delete, reactions, typing, read state
      LinkedInClient.swift          # LinkedIn web client: cookies, Voyager REST (me, notification cards), messenger GraphQL reads and Rest.li actions
      LinkedInModels.swift          # LinkedIn messenger models, notification cards and the normalized-JSON parser
      LinkedInNotificationSource.swift # LinkedIn Notifications tab cards as feed items
      LinkedInChat.swift            # LinkedIn Chats list rows (primary inbox)
      LinkedInChatAdapter.swift     # LinkedIn chat adapter: history, polling, send (files, voice, mentions), replies, reactions, edit, unsend, typing, seen receipts, mute, archive, read state
      LinkedInMedia.swift           # limedia: URLs and their URLProtocol: message media downloaded with the account's session
      DebugNotificationsClient.swift / DebugNotificationSource.swift
      DemoData.swift / DemoChats.swift  # Demo mode feed, story bar and chats (fake data, no credentials)
      ApronModels.swift / ApronClient.swift / ApronNotificationSource.swift  # Apron Chat Protocol WebSocket client
      ApronPageSignIn.swift         # Apron sign-in methods, and passkey/external sign-in on the server's page (PKCE, state, resource)
      ApronLink.swift               # Apron links (link.apron.chat and apron:): parse, validate, write
      ApronChatAdapter.swift        # Apron room chat adapter: history, windows, live frames, typing, mentions, commands, reactions, read cursor
      TelegramTL.swift              # TL schema parsing and generic encoder/decoder
      TelegramCrypto.swift          # BigUInt, AES-IGE, RSA_PAD, factorization, SRP
      TelegramMTProto.swift         # MTProto transport, auth key exchange, encrypted session actor
      TelegramClient.swift          # Telegram account: DCs, sign-in, dialogs, history, send, read, files, push
      TelegramMedia.swift           # tgfile: URLs and their URLProtocol, media/avatar/reaction parsing (whole videos, voice, files); outgoing video metadata
      TelegramChatAdapter.swift     # Telegram chat adapter: history, windows, pushed updates (edits of older messages), send, replies, media, videos, albums (sending too), custom emoji, reactions, typing, read cursor
      OggOpus.swift                 # Ogg Opus (RFC 7845) from a recording: Core Audio's Opus encoder, Ogg pages written here
      XChatThrift.swift             # Thrift binary protocol values and coder for X Chat events
      XChatCrypto.swift             # X Chat crypto: ECIES key unwrap, XSalsa20-Poly1305 secretbox, franking, signing
      XChatClient.swift             # X Chat (encrypted X DMs): GraphQL inbox/history/send/read, replies, media upload, Juicebox key recovery
      XChatAdapter.swift            # X Chat adapter: decrypted history, live events, send (albums, videos), delete, typing, mentions, reactions, read marker
      XChatMedia.swift              # X Chat media: xchatmedia: URLs, the URLProtocol that downloads, decrypts and caches them; outgoing media metadata
      XPost.swift                   # X posts in every chat: TweetResultByRestId → XPost and its .post embed
      InstagramPost.swift           # Instagram posts in every chat: shortcode → media info → InstagramPost and its .post embed
      BlueskyPost.swift             # Bluesky posts in every chat, from the public AppView: BlueskyPost and its .post embed
      LinkedPosts.swift             # LinkedPostResolver (ChatKit.resolveLink) over each network's source, LinkedPostCache (on disk)
      WhatsAppProtobuf.swift        # Protobuf wire format (ProtoMessage) for the hand-modelled WhatsApp messages
      WhatsAppProto.swift           # WhatsApp protobuf models: handshake, client payload, ADV identity, Message, history sync, app state
      WhatsAppBinary.swift          # WhatsApp binary XML: JIDs, nodes, token dictionaries (Resources/WhatsAppTokens.json), zlib frames
      WhatsAppCrypto.swift          # Curve25519 keys, XEdDSA on a native Ed25519 field, HKDF, AES-CBC/CTR/GCM, PBKDF2
      WhatsAppSignal.swift          # Signal protocol: X3DH sessions, double ratchet, prekey messages, sender keys, padding
      WhatsAppSocket.swift          # WebSocket with the Noise XX handshake, certificate check and encrypted frames
      WhatsAppClient.swift          # WhatsApp linked device: linking, login, decrypting, receipts, history sync, app state (read and write), groups, sending
      WhatsAppChatAdapter.swift     # WhatsApp chat adapter: messages from the local store, media, history on demand, live refresh, text, replies, reactions, typing, read receipts, mute, archive
      WhatsAppMediaFiles.swift      # wamedia: URLs, the URLProtocol that downloads, decrypts and caches WhatsApp media
    Resources/
      TelegramSchema.tl             # Telegram TL schema (scripts/telegram-schema.py); TelegramAPI.json is gitignored
      WhatsAppTokens.json           # WhatsApp binary XML token dictionaries (scripts/whatsapp-tokens.py from whatsmeow)
    Storage/
      AccountStore.swift              # Accounts across devices (iCloud KVS, with removals); per-device status
      AccountMigration.swift          # One-time move of the single per-network accounts into AccountStore
      AccountMetadataStore.swift      # One account's metadata in the per-network shapes sources use
      CookieHeaderParser.swift
      KeychainCredentialStore.swift   # iCloud Keychain credentials, scoped per account id
      NotificationCacheStore.swift
      SpotifyActivitySeenStore.swift
      GitHubActivitySeenStore.swift
      StorySeenSync.swift             # iCloud KVS seen-state sync (Spotify/GitHub)
      ApronReadStore.swift            # Apron read cursors (server truth or iCloud KVS)
      ApronReactionStore.swift        # Which reactions to your newest 1000 Apron messages you've seen, synced through iCloud KVS
      ApronRemovedUserStore.swift     # Accounts an Apron server removed, whose earlier records chats hide
      ChatReminderStore.swift         # Message reminders: local notifications and due items in the feed, synced through iCloud KVS
      ChatArchiveStore.swift          # The app's own chat archive for networks without one, synced through iCloud KVS
      WhatsAppStore.swift             # WhatsApp chats, messages and names on this device (Application Support/WhatsApp/<account id>)
    ViewModels/
      FeedViewModel.swift
      ProfileSearchViewModel.swift
      ProfileTimelineViewModel.swift # A profile's Posts and Media pages; owns its loads so list rows can't cancel or repeat them
      StoryBarViewModel.swift
      SettingsViewModel.swift
      ApronServersViewModel.swift
      ApronRoomViewModel.swift       # Apron room members, profiles and notification level, kept current by the room's adapter
      ApronLinkViewModel.swift       # What an opened Apron link offers: add server, sign in, join, open
      TelegramMembersViewModel.swift # Telegram group details, editing and member list, opened from the chat title
      TelegramProfileViewModel.swift # Telegram profile by user id or @username
      TelegramConnectionViewModel.swift # Telegram sign-in steps
      XChatUnlockViewModel.swift     # X Chat PIN unlock and Forget Keys
      DiscordProfileViewModel.swift  # Discord profile and the DM its Message button opens or starts
      WhatsAppConnectionViewModel.swift # WhatsApp linking steps: QR codes, pairing code, finishing
```

Outside `Sources/`: `NotificationService/` holds the extension's Info.plist and entitlements, `workers/push-relay/` the Apron push relay Worker (`bun run push-relay:test`, `bun run push-relay:deploy`), and `Vendor/JuiceboxSdk/` the vendored Juicebox SDK (Swift wrapper and static-library XCFramework) that X Chat key recovery uses; regenerate it with `scripts/vendor-juicebox.sh`, never edit it by hand. `Vendor/TinyASR/` is tinyasr (GPL-3.0-or-later), the voice message transcriber's static library: regenerate it with `scripts/vendor-tinyasr.sh`. The chat framework is the `StupidChatKit` package, a dependency from its own public repository (`https://github.com/stephancill/stupid-chatkit`, pinned in `Package.resolved`); see § Chat Framework. `cli/` is the `stupid-social` command line for chats on a Mac, its own macOS SwiftPM package (`swift build -c release` in `cli/`) that talks to `ChatControlServer`. `skills/stupid-social/SKILL.md` is the agent skill for using it; keep it in step with the CLI's commands and errors.

- Keep `## Project Structure` in sync when files are added, moved, or renamed.

## Required Context

- Always read `docs/PLAN.md` before making product, architecture, or implementation decisions.
- Treat `docs/PLAN.md` as the source of truth for current requirements.
- Always read `docs/TECHNICAL_DESIGN.md` before making architecture or implementation decisions once it exists.
- Treat `docs/TECHNICAL_DESIGN.md` as the source of truth for planned implementation details.
- Record implementation decisions, tradeoffs, endpoint discoveries, and notable deviations in `docs/IMPLEMENTATION.md` as work progresses.
- `docs/IMPLEMENTATION.md` is organized by topic and describes the current state, so another agent can resume work without re-discovering context. Add to the topic's section and edit or remove what a change makes untrue; don't append dated changelog entries. Keep reasons for decisions and `(observed YYYY-MM-DD)` on external service behavior. Leave out release logs (git and App Store Connect have them), verification narratives and step-by-step debugging stories: keep the root cause and the rule it implies.

## Product Direction

- This is an iOS app (iPhone and iPad) built and released with the `stupid-app` CLI.
- The MVP is notifications-only for X and Farcaster.
- The app should help users avoid algorithmic feeds while still seeing direct social notifications.
- Posting and backend services are future scope unless `docs/PLAN.md` changes. Any number of accounts per network is supported.

## Apple App Conventions

- Prefer SwiftUI for UI.
- Keep UI very simple, restrained, and aligned with Apple's Human Interface Guidelines.
- Prefer built-in SwiftUI and platform UI primitives over custom controls, custom styling, or bespoke interaction patterns.
- Keep platform-specific code isolated behind small adapters or conditional compilation.
- A loading or working state never changes a control's size or the layout around it. Show a spinner as an `.overlay` on the label (hidden with `.opacity(0)`, so it still sets the size), never as content beside or instead of it: a `ProgressView` is taller than a line of text, so a large button or a row grows while it spins. When changing a button, row or anything else that shows progress, check its loading state on the simulator for this.
- Prefer native Apple APIs over extra dependencies unless the dependency clearly reduces risk or complexity.
- Verify `stupid-app` build/run behavior after meaningful project changes when feasible.

## State And Storage

- Store credentials in iCloud Keychain.
- Never persist raw X cookie headers after extracting the required selected cookie values.
- Never log credentials, cookie headers, tokens, or derived auth values.
- Keep notification item cache local-only for the MVP.
- Keep the normalized notification schema minimal unless `docs/PLAN.md` is updated.

## Usage Metrics

- The app reports anonymous usage and errors to stupid metrics (`metrics.stupidtech.net`, service source in `../stupid-metrics`). `docs/PLAN.md` § Usage Metrics has the requirements.
- Every event and error goes through `AppMetrics` (`StupidSocialCore/Services/AppMetrics.swift`); call sites never use `StupidMetrics` directly. Add new events there, and list them in `docs/IMPLEMENTATION.md` § Usage metrics.
- Properties are only networks, triggers, outcomes and similar low-cardinality values: never account names, handles, message or notification text, URLs, ids or tokens. Report errors with `StupidMetrics.error(_:error:)`, which sends only the type and case, never `localizedDescription`.
- `StupidMetrics` is a package dependency from its own public repository (`https://github.com/stephancill/stupid-metrics-swift`, local checkout `../stupid-metrics-swift`), pinned in `Package.resolved`: change it there, tag a release, then `swift package update stupid-metrics-swift` here and commit `Package.resolved`.
- Dashboard: `https://metrics.stupidtech.net/dashboard/apps/tech.stupid.StupidSocial`.

## Chat Framework

Chat is one framework with an adapter per network; `docs/TECHNICAL_DESIGN.md` § Chat Framework has the design and the reasons. Read it before changing chat code.

- Shared chat code (`ChatViewModel`, `AdapterChatViewModel`, `ChatListViewModel`, `ChatsView`, `ChatView`, `ChatUIKitView` and its helpers) never names a network, casts to a network's type, or branches on `SocialNetwork` or `ChatSummary.Destination`. The one exception is `ChatsView`'s switch that turns a destination into a chat.
- A network joins chat through a `ChatAdapter` (one conversation) and a `ChatListProvider` (its Chats rows). `AdapterChatViewModel` drives every adapter; don't subclass `ChatViewModel` for a network.
- Adapters only translate between the network and the shared models (`ChatRecord`, `ChatMessage`, `ChatEmbed`, `ChatReaction`, `ChatSummary`, `ChatInfo`). A record is the network's own message model, encoded; live updates and the results of actions are written to `history`, never kept as a message list. They hold no `@Published` state and do no UI work; they call `onChange` when what they show changes. State a network-specific screen needs (members, profiles) lives in that screen's own view model, which the adapter may keep current (`ApronRoomViewModel`).
- Behavior users expect to match across chats belongs to the framework: connecting and reconnecting, polling, paging, the local chat store and loading ahead, unread counting and the divider, read-marker debouncing, drafts, the outbox and optimistic sending. An adapter supplies the network's part (`fetch` returning records, `render`, `isAfterReadPosition`, `markRead` returning the send, `state`); if the shared behavior doesn't fit, extend the framework.
- An optional ability is its own protocol (`ChatEditing`, `ChatDeleting`, `ChatReactionSending`, `ChatReactionChoices`, `ChatLiveUpdating`, `ChatWindowing`, `ChatTyping`, `ChatMentioning`, `ChatCustomEmojis`, `ChatCommanding`, `ChatLinking`, `ChatButtonPressing`, `ChatStickerSending`, `ChatVoiceSending`, `ChatForwarding`, `ChatMessageLinking`, …), and the UI offers it exactly when the adapter conforms. A new network-specific need becomes such a protocol any network could adopt, never a special case in shared code or a flag that can disagree with the code.
- Each account contributes its `ChatListProvider` through `AccountComponents.chatListProvider`, and the list scopes rows to that account. Live row changes use `updateChats(_:accountId:)` or `replaceChats(where:with:)`.
- Adding a network takes its adapter, its `ChatListProvider` (and its line in `AccountComponents.chatListProvider`), a `ChatDestination` case and its case in `ChatsView`'s switch. If it needs more, extend the framework first.
- Every chat has a `chatKey` (`<account id>|<adapter key>`), used for drafts and as the chat's key in the store; two accounts can share a chat, so keys always include the account.
- Framework behavior is tested in the kit's repository (`ChatViewModelTests`, `AdapterChatViewModelTests` with fake adapters, `ChatListViewModelTests`); network mapping is tested here against recorded pages without the UI.
- The framework lives in `stupid-chatkit` (local checkout `../stupid-chatkit`; read its `README.md` and `docs/DESIGN.md` before changing it). Change it there, never in `.build/checkouts`. To work on both at once, point the dependency at the checkout (`.package(path: "../stupid-chatkit")`) and never commit that; to ship a change, tag a kit release (`git tag -a X.Y.Z`; a patch bump unless it breaks the kit's API, per its `AGENTS.md`), push the tag, then bump the version here (`swift package update stupid-chatkit`, raising `from:` when the app needs the new API) and commit `Package.resolved`.

## Network Integration

- Always diagnose network behavior and validate the fix in the dependency-free Python client first, before implementing or changing the native Swift client. The probes (`scripts/x-web-client.py`, `scripts/instagram-web-client.py`, `scripts/github-web-client.py`, `scripts/spotify-web-client.py`, `scripts/bluesky-web-client.py`, `scripts/apron-web-client.py`, `scripts/telegram-client.py`, `scripts/xchat-client.py`, `scripts/discord-web-client.py`, `scripts/farcaster-client.py`, `scripts/linkedin-web-client.py`, `scripts/whatsapp-client.py`) are the source of truth for endpoint behavior, auth/session freshness, redirects, and response shape. Reproduce the issue live with the probe (using simulator credentials where applicable), add or update a probe command that demonstrates the diagnosis, then port the validated behavior into Swift. Do not guess endpoint/auth behavior from Swift alone.
- Sticker rendering is checked the same way, against references: after changing the kit's `Sources/StupidChatKit/Stickers/`, run its `scripts/lottie-compare.py` (Telegram's rlottie) and `scripts/webm-compare.sh` (ffmpeg) on the sticker corpus from `scripts/telegram-client.py sticker-corpus` here.
- `scripts/xchat-client.py` is a probe with dependencies: Python's standard library has no P-256 or libsodium, so it runs as a uv inline script (`uv run --script scripts/xchat-client.py --env-local …`, reading `DIAGNOSE_X_CREDS` from `.env.local`) and recovers keys through the official Juicebox JS SDK under bun (`scripts/xchat-juicebox-recover.ts`, PIN from `X_CHAT_PIN`). `recover-keys` uses a PIN guess when the PIN is wrong; it saves the keys to `logs/xchat-keys.json` (0600, gitignored) so decryption can be iterated without more guesses. Never print message text from other people (`--show-text` is for messages the agent sent), and send, react and mark read only in a conversation the user named for testing (`--expect-participant` guards the recipient).
- `scripts/whatsapp-client.py` also runs as a uv inline script (cryptography, protobuf, grpcio-tools, websockets, qrcode). It links as a WhatsApp device (`link --open-qr` or `link --phone`) and keeps its keys and Signal state in `logs/whatsapp-session.json`; it is ported from whatsmeow and Baileys (clone them into `third-party/`), which settle protocol questions. Never print message text from other people, and send only to the self chat (`send --to self`) unless the user names another chat for testing.
- Implement X as a native Swift client that sends what X's own web client sends. Take GraphQL query ids, variables and feature switches from the web client's `main.<hash>.js` bundle (`queryId:"…",operationName:"…",metadata:{featureSwitches:[…]}`, linked from the signed-in `https://x.com/home`) and the switch values from that page's `featureSwitch` config. Never use `twitter-cli` or other third-party clients as a reference for endpoints, ids or request shapes.
- X background polling must use count-only behavior to avoid marking notifications read server-side.
- X full notification fetch must be explicit manual refresh only.
- Use Hypersnap at `https://haatz.quilibrium.com` for Farcaster reads.
- Resolve Farcaster usernames with `GET /v2/farcaster/user/by-username`.
- Fetch Farcaster notifications with `GET /v2/farcaster/notifications`.
- For Instagram AND X mutations (follow/unfollow, notify toggles, likes, seen, posting), first validate the new web endpoint in the dependency-free probe scripts (`scripts/instagram-web-client.py` / `scripts/x-web-client.py`) against live simulator credentials BEFORE implementing the mutation in the native Swift client. Add the probe command, verify it against a real account (restoring any changed state), then port the validated request shape (endpoint, headers, root field name, variables) into the client. This mirrors the existing like-story/seen/posting flow: the Python probe is the source of truth for endpoint behavior.

## Build And Install

- When the user says "install" without specifying a target, default to `stupid-app run --simulator`.
- Only target a physical device over USB when the user explicitly says "install to iphone" or similar.
- After making source or resource changes, run `stupid-app build` for them to take effect.
- After making changes, install to the simulator with `stupid-app run --simulator` unless the user explicitly asks not to install or asks for a different target.
- In a cloud session or on any Linux machine without a Mac, set up the toolchain, SDKs and simulator first by following [stupid-app's "Claude Code cloud sessions and CI" instructions](https://github.com/stephancill/stupid-app-cli#claude-code-cloud-sessions-and-ci), then check changes on the simulator with `stupidsim` (`stupidsim ui-tree booted`, `tap --verify`, `screenshot`).
- When asked to bump the build number, increment `CFBundleVersion` in `Info.plist` by 1.
- Commit the build bump before archiving, so every uploaded build is a commit.
- External TestFlight releases go to the beta group named `External` (id `ac67336d-4435-4ad7-9c6d-17ef19701dd1`, which has the testers and the public link): always pass `--group-name External` to `stupid-app release external-beta`. Its default, `External Testers`, is a different group with no testers; builds 167, 174 and 178 went there by mistake.
- Every external TestFlight release is an annotated git tag `testflight/<build>` on the commit it was archived from, with the build's "What to Test" notes as its message. After `stupid-app release external-beta` succeeds, create it (`git tag -a testflight/<build> -m "External TestFlight build <build>"$'\n\n'"<notes>"`) and push it (`git push origin testflight/<build>`).
- Draft "What to Test" notes from the commits since the last external release: `git fetch --tags`, then `git log --oneline $(git describe --tags --abbrev=0 --match 'testflight/*')..HEAD`. `git tag -n99 -l 'testflight/*'` lists past releases and their notes. Tags for builds 1, 50, 51, 55, 64, 72, 78, 79 and 116 are approximate: their build numbers were never committed, so they mark the last commit before upload.

## Engineering Style

- Prefer small, direct changes over broad abstractions.
- Keep adapters narrow and source-specific normalization explicit.
- Avoid backward compatibility code unless required by persisted data, shipped behavior, or an explicit requirement.
- Add comments only when code is not self-explanatory.
- Keep secrets out of logs, diagnostics, fixtures, screenshots, and documentation examples.
- When adding new SwiftData model properties, always provide a default value at the property declaration to avoid migration failures with existing installed caches.

## Formatting

- Run `swiftformat Sources/ Tests/` to auto-correct formatting violations.
- Run `stupid-app build` after formatting to verify the build still passes.

## Debug Servers And State

- Debug server scripts should persist generated state to disk so IDs and timestamps survive restarts and are not reissued with fresh timestamps.
- Debug server state files and runtime logs go under `logs/` and must never be committed.

## Documentation

- Update `docs/PLAN.md` when requirements change.
- Update `docs/IMPLEMENTATION.md` when implementation choices are made or changed.
- Keep API endpoint assumptions, response quirks, and side effects documented.
- If behavior differs from the plan, record the reason and whether it is temporary or intentional.
- Pull requests follow `.github/pull_request_template.md`: a short description of the change, and screenshots of every visible change (or "No visible change").

## Reading Simulator Credentials For API Testing

The `sim-prefs` skill provides a script to read app preferences from a booted simulator without launching the app.

```bash
# Read Instagram credentials for curl testing
python3 ~/.config/opencode/skills/sim-prefs/sim-prefs/scripts/read_prefs.py --raw-key "tech.stupid.StupidSocial.credentials.instagram.localFallback"
```

Typical output:
```json
{
  "csrfToken": "MZ5Rlef2Xa4gi_VJ3W_7Cm",
  "mid": "af-i4QAEAAE3WI_GYFY1GbhwnpHI",
  "sessionId": "70150151668%3AbRdSZLSgsYuNCb%3A28%3AAYjenJEIf-Oj50Qahe3jXKl80ttRA0Q60VkhkIiMgw",
  "dsUserId": "70150151668",
  "rur": "FRC,70150151668,1809898590:01fe6d5b21ac89e9cf47fa...",
  "igDid": "2BD14C47-5D7C-45A6-9AAD-B6919359748C"
}
```

Use the extracted values directly in curl:

```bash
SESSIONID='...' CSRF='...' USERID='...' MID='...'
# Verify session is valid
curl -s -H "Cookie: ds_user_id=$USERID; csrftoken=$CSRF; sessionid=$SESSIONID; mid=$MID" \
  -H "X-CSRFToken: $CSRF" \
  -H "X-IG-App-ID: 567067343352427" \
  -H "User-Agent: Instagram 416.0.0.47.66 Android (35/35; 480dpi; 1080x2400; samsung; SM-S938U; qcom; en_US; 718621835)" \
  "https://i.instagram.com/api/v1/accounts/current_user/"

# Fetch stories tray
curl -s -X POST \
  -H "Cookie: ds_user_id=$USERID; csrftoken=$CSRF; sessionid=$SESSIONID; mid=$MID" \
  -H "X-CSRFToken: $CSRF" \
  -H "X-IG-App-ID: 567067343352427" \
  -H "User-Agent: Instagram 416.0.0.47.66 Android ..." \
  -H "Content-Type: application/x-www-form-urlencoded" \
  --data-urlencode "_csrftoken=$CSRF" \
  "https://i.instagram.com/api/v1/feed/reels_tray/"

# Check account status
python3 ~/.config/opencode/skills/sim-prefs/sim-prefs/scripts/read_prefs.py --accounts
```

Other useful flags: `--credentials` (field presence only), `--keychain` (raw keychain dump), `--bundle-id <id>` for non-default apps.

The simulator must be booted (`xcrun simctl list devices booted`). The app must have been run at least once to populate credentials. Credentials are stored in iCloud Keychain with UserDefaults fallback; the fallback key is `tech.stupid.StupidSocial.credentials.<network>.localFallback`.
