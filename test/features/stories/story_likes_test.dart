import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:mialuna/app/providers.dart';
import 'package:mialuna/core/auth/auth_controller.dart';
import 'package:mialuna/core/media/private_media.dart';
import 'package:mialuna/core/nostr/event.dart';
import 'package:mialuna/core/nostr/models/media_event.dart';
import 'package:mialuna/core/nostr/nip19.dart';
import 'package:mialuna/core/nostr/nip59.dart';
import 'package:mialuna/core/nostr/relay_pool.dart';
import 'package:mialuna/core/nostr/signer.dart';
import 'package:mialuna/core/notify/system_notifier.dart';
import 'package:mialuna/core/storage/local_cache.dart';
import 'package:mialuna/core/theme/mialuna_theme.dart';
import 'package:mialuna/features/feed/widgets/moon_like.dart';
import 'package:mialuna/features/messages/chat_screen.dart';
import 'package:mialuna/features/messages/dm_controller.dart';
import 'package:mialuna/features/messages/inbox_screen.dart';
import 'package:mialuna/features/messages/share_utils.dart';
import 'package:mialuna/features/private/private_delivery.dart';
import 'package:mialuna/features/stories/stories_controller.dart';
import 'package:mialuna/features/stories/story_receipts.dart';
import 'package:mialuna/features/stories/story_viewer.dart';
import 'package:mialuna/features/stories/story_views.dart';
import 'package:mialuna/features/stories/story_views_sheet.dart';
import 'package:mialuna/l10n/strings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_relay.dart';

class _FixedAuth extends AuthController {
  final Signer signer;
  _FixedAuth(this.signer);
  @override
  AuthState build() => AuthState(signer);
}

class _FakeNotifier implements SystemNotifier {
  final List<SystemNotification> shown = [];
  @override
  Future<bool> show(SystemNotification n) async {
    shown.add(n);
    return true;
  }

  @override
  Future<void> cancelAll() async {}
  @override
  Future<String?> initialRoute() async => null;
  @override
  void onRoute(void Function(String route) listener) {}
  @override
  Future<bool> batteryRestricted() async => false;
  @override
  Future<void> openBatterySettings() async {}
}

class _Media extends PrivateMediaService {
  final Uint8List picture;
  _Media(this.picture) : super(http.Client());

  @override
  Future<Uint8List> imageBytes(MediaItem item, {bool preview = false}) =>
      Future.value(picture);
}

class _NoOpReporter extends StoryViewReporter {
  _NoOpReporter(Ref ref)
    : super(
        owner: null,
        container: ref.container,
        cache: ref.read(localCacheProvider),
        prefs: ref.read(sharedPreferencesLoader),
        delivery: ref.read(privateDeliveryProvider),
        consent: ref.read(storyViewReceiptsProvider.notifier),
        now: () => 0,
      );

  @override
  Future<void> viewed(MediaPost story) async {}

  @override
  Future<void> flush({String? author}) async {}
}

class _FixedDm extends DmController {
  final DmState fixed;
  final List<MediaPost> liked = [];
  final DmException? error;
  _FixedDm(this.fixed, {this.error});

  @override
  DmState build() => fixed;

  @override
  Future<void> likeStory(MediaPost story) async {
    if (error != null) throw error!;
    liked.add(story);
    final peer = story.author;
    final ref =
        'nostr:${Nip19.encodeNevent(story.id, author: peer, kind: story.kind)}';
    final msg = DmMessage(
      id: 'like-${story.id}',
      peer: peer,
      fromMe: true,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      text: '$ref\n\n🌕',
      status: DmStatus.sent,
      privateStoryQuote: story.isPrivate,
      storyLike: true,
      quotedEventId: story.id,
    );
    final existing = state.conversations[peer]?.messages ?? const <DmMessage>[];
    state = state.copyWith(
      conversations: {
        ...state.conversations,
        peer: Conversation(peer, [...existing, msg], msg.createdAt),
      },
    );
  }
}

class _FakeViews extends StoryViewsController {
  final StoryViewsState fixed;
  _FakeViews(this.fixed);
  @override
  StoryViewsState build() => fixed;
}

Uint8List _png() {
  final image = img.Image(width: 8, height: 8);
  img.fill(image, color: img.ColorRgb8(120, 90, 200));
  return Uint8List.fromList(img.encodePng(image));
}

NsecSigner _newSigner() => NsecSigner.fromNsec(NsecSigner.generatePrivateKey());

void main() {
  late FakeRelay relay;
  late NsecSigner alice;
  late NsecSigner bob;

  Directory newDir() => Directory.systemTemp.createTempSync('mialuna_slike_');

  ProviderContainer appFor(
    Signer signer, {
    _FakeNotifier? notifier,
    bool foreground = false,
  }) {
    final container = ProviderContainer(
      overrides: [
        authProvider.overrideWith(() => _FixedAuth(signer)),
        indexerRelaysProvider.overrideWithValue(const []),
        localCacheProvider.overrideWithValue(LocalCache(directory: newDir())),
        if (notifier != null)
          systemNotifierProvider.overrideWithValue(notifier),
        appForegroundProvider.overrideWith((ref) => foreground),
        relayPoolProvider.overrideWith((ref) {
          final pool = RelayPool([RelayConfig(relay.url)]);
          pool.authSigner = (url, challenge) => signer.signEvent(
            kind: NostrKinds.clientAuth,
            tags: [
              ['relay', url],
              ['challenge', challenge],
            ],
            content: '',
          );
          ref.onDispose(pool.dispose);
          return pool;
        }),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<MediaPost> makeStory(
    Signer author, {
    bool private = false,
    int? expiration,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final event = await signed(
      author,
      kind: NostrKinds.story,
      tags: [
        [
          'imeta',
          'url https://cdn.example.com/story_${now}_${private ? 1 : 0}.png',
          'm image/png',
          if (private) ...[
            'decryption-key ${'a' * 64}',
            'decryption-nonce ${'b' * 24}',
          ],
        ],
        ['L', 'mialuna.story'],
        ['l', 'story', 'mialuna.story'],
        ['expiration', '${expiration ?? now + 86400}'],
        if (private) ...[
          [MediaPost.audienceTag, MediaPost.closeFriendsAudience],
          ['p', bob.publicKey],
        ],
      ],
    );
    return MediaPost.tryParse(event, allowPrivate: private)!;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    relay = await FakeRelay(authKinds: {1059}).start();
    alice = _newSigner();
    bob = _newSigner();
    for (final s in [alice, bob]) {
      relay.add(
        await signed(
          s,
          kind: NostrKinds.dmRelayList,
          tags: [
            ['relay', relay.url],
          ],
        ),
      );
    }
  });

  tearDown(() => relay.stop());

  group('DM protocol', () {
    test('liking a public story sends a moon DM with quote, tag and fallback emoji', () async {
      final phone = _FakeNotifier();
      final aliceApp = appFor(alice, notifier: phone);
      final bobApp = appFor(bob);
      aliceApp.listen(dmProvider, (_, _) {});
      bobApp.listen(dmProvider, (_, _) {});
      await eventually(
        () =>
            !aliceApp.read(dmProvider).loading &&
            aliceApp.read(dmProvider).inboxConfigured == true &&
            !bobApp.read(dmProvider).loading &&
            bobApp.read(dmProvider).inboxConfigured == true,
      );
      // Ensure the story like's second is strictly after Alice's first-sync baseline.
      await Future<void>.delayed(const Duration(milliseconds: 1100));

      final story = await makeStory(alice);
      await bobApp.read(dmProvider.notifier).likeStory(story);

      expect(bobApp.read(dmProvider).hasLikedStory(story.id), true);
      final sent = bobApp
          .read(dmProvider)
          .conversations[alice.publicKey]!
          .messages
          .single;
      expect(sent.storyLike, true);
      expect(sent.quotedEventId, story.id);
      expect(sent.privateStoryQuote, false);
      expect(sent.status, DmStatus.sent);
      expect(previewOf(sent), AppStrings.current.youLikedStory);

      await eventually(
        () =>
            aliceApp
                .read(dmProvider)
                .conversations[bob.publicKey]
                ?.messages
                .isNotEmpty ??
            false,
      );
      final received = aliceApp
          .read(dmProvider)
          .conversations[bob.publicKey]!
          .messages
          .single;
      expect(received.storyLike, true);
      expect(received.quotedEventId, story.id);
      expect(received.fromMe, false);
      expect(received.text, contains('🌕'));
      expect(previewOf(received), AppStrings.current.likedYourStory);
      expect(
        aliceApp.read(dmProvider).storyLikers(story.id).keys,
        contains(bob.publicKey),
      );

      // JSON persistence preserves storyLike and quotedEventId.
      final restored = DmMessage.fromJson(received.toJson())!;
      expect(restored.storyLike, true);
      expect(restored.quotedEventId, story.id);

      // Unwrapped rumor carries q tag and mialuna:story-like tag.
      final wrap = relay.stored.singleWhere(
        (e) =>
            e.kind == NostrKinds.giftWrap &&
            e.firstTagValue('p') == alice.publicKey,
      );
      final rumor = await GiftWrap.unwrap(signer: alice, wrap: wrap);
      expect(rumor?.kind, NostrKinds.chatMessage);
      expect(
        rumor?.tags,
        contains(
          predicate<List<String>>((t) => t.first == 'mialuna:story-like'),
        ),
      );
      expect(
        rumor?.tags,
        contains(
          predicate<List<String>>(
            (t) => t.length >= 2 && t[0] == 'q' && t[1] == story.id,
          ),
        ),
      );

      // Live phone notification says "liked your story" but stays private on lock screen.
      await eventually(() => phone.shown.isNotEmpty);
      expect(
        phone.shown.single.body,
        AppStrings.current.systemNotificationStoryLike,
      );
      expect(
        phone.shown.single.publicBody,
        AppStrings.current.systemNotificationNewMessage,
      );
      expect(phone.shown.single.route, 'chat:${bob.publicKey}');
    });

    test(
      'liking a close-friends story omits relay hints and tags private quote',
      () async {
        final aliceApp = appFor(alice);
        final bobApp = appFor(bob);
        aliceApp.listen(dmProvider, (_, _) {});
        bobApp.listen(dmProvider, (_, _) {});
        await eventually(
          () =>
              aliceApp.read(dmProvider).inboxConfigured == true &&
              bobApp.read(dmProvider).inboxConfigured == true,
        );

        final story = await makeStory(alice, private: true);
        await bobApp.read(dmProvider.notifier).likeStory(story);

        await eventually(
          () =>
              aliceApp.read(dmProvider).conversations[bob.publicKey]?.last !=
              null,
        );
        final received = aliceApp
            .read(dmProvider)
            .conversations[bob.publicKey]!
            .last!;
        expect(received.storyLike, true);
        expect(received.privateStoryQuote, true);
        expect(received.quotedEventId, story.id);
        final ref = Nip19.decodeEventRef(
          Nip19.eventRefPattern.firstMatch(received.text)!.group(0)!,
        );
        expect(ref.id, story.id);
        expect(ref.relays, isEmpty);
      },
    );

    test(
      'liking the same story twice is idempotent and sends one wrap',
      () async {
        final bobApp = appFor(bob);
        bobApp.listen(dmProvider, (_, _) {});
        await eventually(() => bobApp.read(dmProvider).inboxConfigured == true);

        final story = await makeStory(alice);
        await bobApp.read(dmProvider.notifier).likeStory(story);
        await bobApp.read(dmProvider.notifier).likeStory(story);

        final toAlice = relay.stored.where(
          (e) =>
              e.kind == NostrKinds.giftWrap &&
              e.firstTagValue('p') == alice.publicKey,
        );
        expect(toAlice, hasLength(1));
        expect(
          bobApp.read(dmProvider).conversations[alice.publicKey]!.messages,
          hasLength(1),
        );
      },
    );

    test('failing to deliver a story like reverts liked state and keeps inbox clean', () async {
      final carol = _newSigner(); // never published kind 10050
      final bobApp = appFor(bob);
      bobApp.listen(dmProvider, (_, _) {});
      await eventually(() => bobApp.read(dmProvider).inboxConfigured == true);

      final story = await makeStory(carol);
      await expectLater(
        bobApp.read(dmProvider.notifier).likeStory(story),
        throwsA(isA<DmException>()),
      );
      expect(bobApp.read(dmProvider).hasLikedStory(story.id), false);
      expect(bobApp.read(dmProvider).conversations[carol.publicKey], isNull);
    });

    test('cannot like your own story or an expired story', () async {
      final aliceApp = appFor(alice);
      aliceApp.listen(dmProvider, (_, _) {});
      await eventually(() => aliceApp.read(dmProvider).inboxConfigured == true);

      final ownStory = await makeStory(alice);
      await expectLater(
        aliceApp.read(dmProvider.notifier).likeStory(ownStory),
        throwsA(isA<DmException>()),
      );

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final expiredStory = await makeStory(bob, expiration: now - 10);
      await expectLater(
        aliceApp.read(dmProvider.notifier).likeStory(expiredStory),
        throwsA(isA<DmException>()),
      );
    });

    test('spoofed story-like tag without quote ref is treated as plain text', () async {
      final aliceApp = appFor(alice);
      aliceApp.listen(dmProvider, (_, _) {});
      await eventually(() => aliceApp.read(dmProvider).inboxConfigured == true);

      final wrap = await GiftWrap.wrap(
        signer: bob,
        rumor: Rumor.create(
          pubkey: bob.publicKey,
          kind: NostrKinds.chatMessage,
          tags: [
            ['p', alice.publicKey],
            ['mialuna:story-like'],
          ],
          content: 'not actually a story like',
        ),
        recipient: alice.publicKey,
      );
      relay.push(wrap);

      await eventually(
        () =>
            aliceApp.read(dmProvider).conversations[bob.publicKey]?.last !=
            null,
      );
      final msg = aliceApp.read(dmProvider).conversations[bob.publicKey]!.last!;
      expect(msg.storyLike, false);
      expect(msg.text, 'not actually a story like');

      // Mismatched q tag vs nostr:nevent reference is also ignored as a like.
      final mismatchedRef =
          'nostr:${Nip19.encodeNevent('1' * 64, author: alice.publicKey, kind: NostrKinds.story)}';
      final mismatchedWrap = await GiftWrap.wrap(
        signer: bob,
        rumor: Rumor.create(
          pubkey: bob.publicKey,
          kind: NostrKinds.chatMessage,
          tags: [
            ['p', alice.publicKey],
            ['q', '2' * 64, '', alice.publicKey],
            ['mialuna:story-like'],
          ],
          content: '$mismatchedRef\n\n🌕',
        ),
        recipient: alice.publicKey,
      );
      relay.push(mismatchedWrap);
      await eventually(
        () =>
            aliceApp
                .read(dmProvider)
                .conversations[bob.publicKey]!
                .messages
                .length ==
            2,
      );
      final mismatched = aliceApp
          .read(dmProvider)
          .conversations[bob.publicKey]!
          .last!;
      expect(mismatched.storyLike, false);
    });
  });

  group('UI', () {
    Future<void> finish(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 40));
    }

    testWidgets('StoryViewerScreen shows moon like button and likes on tap', (
      tester,
    ) async {
      final story = await makeStory(alice, private: true);
      final dm = _FixedDm(const DmState());
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            indexerRelaysProvider.overrideWithValue(const []),
            relayPoolProvider.overrideWithValue(RelayPool(const [])),
            localCacheProvider.overrideWithValue(
              LocalCache(directory: newDir()),
            ),
            authProvider.overrideWith(() => _FixedAuth(bob)),
            privateMediaProvider.overrideWithValue(_Media(_png())),
            storyViewReporterProvider.overrideWith(_NoOpReporter.new),
            dmProvider.overrideWith(() => dm),
          ],
          child: MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: MialunaTheme.dark(),
            home: StoryViewerScreen(
              groups: [
                StoryGroup(author: alice.publicKey, stories: [story]),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      final moonFinder = find.byType(MoonLikeIcon);
      expect(moonFinder, findsOneWidget);
      expect(tester.widget<MoonLikeIcon>(moonFinder).liked, false);

      await tester.tap(moonFinder);
      await tester.pump(const Duration(milliseconds: 200));

      expect(dm.liked, [story]);
      expect(tester.widget<MoonLikeIcon>(moonFinder).liked, true);
      await finish(tester);
    });

    testWidgets('StoryViewerScreen shows error snackbar if liking fails', (
      tester,
    ) async {
      final story = await makeStory(alice, private: true);
      final dm = _FixedDm(
        const DmState(),
        error: const DmException(
          'This person has not turned on private messages yet.',
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            indexerRelaysProvider.overrideWithValue(const []),
            relayPoolProvider.overrideWithValue(RelayPool(const [])),
            localCacheProvider.overrideWithValue(
              LocalCache(directory: newDir()),
            ),
            authProvider.overrideWith(() => _FixedAuth(bob)),
            privateMediaProvider.overrideWithValue(_Media(_png())),
            storyViewReporterProvider.overrideWith(_NoOpReporter.new),
            dmProvider.overrideWith(() => dm),
          ],
          child: MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: MialunaTheme.dark(),
            home: StoryViewerScreen(
              groups: [
                StoryGroup(author: alice.publicKey, stories: [story]),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      final moonFinder = find.byType(MoonLikeIcon);
      await tester.tap(moonFinder);
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        find.text('This person has not turned on private messages yet.'),
        findsOneWidget,
      );
      expect(tester.widget<MoonLikeIcon>(moonFinder).liked, false);
      await finish(tester);
    });

    testWidgets(
      'StoryViewerScreen shows no moon button on own story or for guest',
      (tester) async {
        final own = await makeStory(alice, private: true);
        for (final viewer in [alice, GuestSigner()]) {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                indexerRelaysProvider.overrideWithValue(const []),
                relayPoolProvider.overrideWithValue(RelayPool(const [])),
                localCacheProvider.overrideWithValue(
                  LocalCache(directory: newDir()),
                ),
                authProvider.overrideWith(() => _FixedAuth(viewer)),
                privateMediaProvider.overrideWithValue(_Media(_png())),
                storyViewReporterProvider.overrideWith(_NoOpReporter.new),
                dmProvider.overrideWith(() => _FixedDm(const DmState())),
              ],
              child: MaterialApp(
                supportedLocales: AppLocalizations.supportedLocales,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                theme: MialunaTheme.dark(),
                home: StoryViewerScreen(
                  groups: [
                    StoryGroup(author: alice.publicKey, stories: [own]),
                  ],
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(MoonLikeIcon), findsNothing);
          await finish(tester);
        }
      },
    );

    testWidgets('StoryViewerScreen bottom bar fits narrow screen at 2x text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(640, 1136);
      tester.view.devicePixelRatio = 2;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearAllTestValues);

      final story = await makeStory(alice, private: true);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            indexerRelaysProvider.overrideWithValue(const []),
            relayPoolProvider.overrideWithValue(RelayPool(const [])),
            localCacheProvider.overrideWithValue(
              LocalCache(directory: newDir()),
            ),
            authProvider.overrideWith(() => _FixedAuth(bob)),
            privateMediaProvider.overrideWithValue(_Media(_png())),
            storyViewReporterProvider.overrideWith(_NoOpReporter.new),
            dmProvider.overrideWith(() => _FixedDm(const DmState())),
          ],
          child: MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: MialunaTheme.dark(),
            home: StoryViewerScreen(
              groups: [
                StoryGroup(author: alice.publicKey, stories: [story]),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(MoonLikeIcon), findsOneWidget);
      expect(tester.takeException(), isNull);
      await finish(tester);
    });

    testWidgets(
      'ChatScreen renders story like with label, preview and moon badge',
      (tester) async {
        final story = await makeStory(alice, private: true);
        final refStr =
            'nostr:${Nip19.encodeNevent(story.id, author: alice.publicKey, kind: story.kind)}';
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final incoming = DmMessage(
          id: 'm1',
          peer: bob.publicKey,
          fromMe: false,
          createdAt: now - 10,
          text: '$refStr\n\n🌕',
          privateStoryQuote: true,
          storyLike: true,
          quotedEventId: story.id,
        );
        final outgoing = DmMessage(
          id: 'm2',
          peer: bob.publicKey,
          fromMe: true,
          createdAt: now - 5,
          text: '$refStr\n\n🌕',
          privateStoryQuote: true,
          storyLike: true,
          quotedEventId: story.id,
        );
        final dmState = DmState(
          conversations: {
            bob.publicKey: Conversation(bob.publicKey, [
              incoming,
              outgoing,
            ], now),
          },
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              indexerRelaysProvider.overrideWithValue(const []),
              relayPoolProvider.overrideWithValue(RelayPool(const [])),
              localCacheProvider.overrideWithValue(
                LocalCache(directory: newDir()),
              ),
              authProvider.overrideWith(() => _FixedAuth(alice)),
              privateMediaProvider.overrideWithValue(_Media(_png())),
              privateStoryQuoteProvider.overrideWith((ref, _) => story),
              dmProvider.overrideWith(() => _FixedDm(dmState)),
            ],
            child: MaterialApp(
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              theme: MialunaTheme.dark(),
              home: ChatScreen(peer: bob.publicKey),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Liked your story'), findsOneWidget);
        expect(find.text('You liked their story'), findsOneWidget);
        expect(find.byType(SharedPostPreview), findsNWidgets(2));
        expect(
          find.byType(MoonLikeIcon),
          findsNWidgets(4),
        ); // header + badge x2
        expect(find.text('🌕'), findsNothing);
        await finish(tester);
      },
    );

    testWidgets('InboxScreen shows moon icon and story like preview', (
      tester,
    ) async {
      final story = await makeStory(alice);
      final refStr =
          'nostr:${Nip19.encodeNevent(story.id, author: alice.publicKey, kind: story.kind)}';
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final incoming = DmMessage(
        id: 'm1',
        peer: bob.publicKey,
        fromMe: false,
        createdAt: now,
        text: '$refStr\n\n🌕',
        storyLike: true,
        quotedEventId: story.id,
      );
      final dmState = DmState(
        conversations: {
          bob.publicKey: Conversation(bob.publicKey, [incoming], now - 10),
        },
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            indexerRelaysProvider.overrideWithValue(const []),
            relayPoolProvider.overrideWithValue(RelayPool(const [])),
            localCacheProvider.overrideWithValue(
              LocalCache(directory: newDir()),
            ),
            authProvider.overrideWith(() => _FixedAuth(alice)),
            dmProvider.overrideWith(() => _FixedDm(dmState)),
          ],
          child: const MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: InboxScreen(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('Liked your story'), findsOneWidget);
      expect(find.byType(MoonLikeIcon), findsOneWidget);
      await finish(tester);
    });

    testWidgets(
      'StoryViewersSheet shows moon badge for likers and includes likers without receipts',
      (tester) async {
        final carol = _newSigner();
        final storyId = 'f' * 64;
        final refStr =
            'nostr:${Nip19.encodeNevent(storyId, author: alice.publicKey, kind: NostrKinds.story)}';
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        // Bob viewed without liking; Carol liked without a view receipt.
        final views = StoryViewsState({
          storyId: [StoryViewer(bob.publicKey, now - 10)],
        });
        final dmState = DmState(
          conversations: {
            carol.publicKey: Conversation(carol.publicKey, [
              DmMessage(
                id: 'like-c',
                peer: carol.publicKey,
                fromMe: false,
                createdAt: now - 30,
                text: '$refStr\n\n🌕',
                storyLike: true,
                quotedEventId: storyId,
              ),
            ], now),
          },
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              indexerRelaysProvider.overrideWithValue(const []),
              relayPoolProvider.overrideWithValue(RelayPool(const [])),
              storyViewsProvider.overrideWith(() => _FakeViews(views)),
              dmProvider.overrideWith(() => _FixedDm(dmState)),
            ],
            child: MaterialApp(
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: Scaffold(body: StoryViewersSheet(storyId: storyId)),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Seen by 2 people'), findsOneWidget);
        expect(find.byType(ListTile), findsNWidgets(2));
        expect(find.byType(MoonLikeIcon), findsOneWidget);
        await finish(tester);
      },
    );
  });
}
