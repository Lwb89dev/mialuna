import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:mialuna/app/providers.dart';
import 'package:mialuna/core/auth/auth_controller.dart';
import 'package:mialuna/core/media/blossom.dart';
import 'package:mialuna/core/nostr/event.dart';
import 'package:mialuna/core/nostr/relay_pool.dart';
import 'package:mialuna/core/nostr/signer.dart';
import 'package:mialuna/core/storage/local_cache.dart';
import 'package:mialuna/features/create/create_controller.dart';
import 'package:mialuna/features/create/create_screen.dart';
import 'package:mialuna/features/feed/feed_controller.dart';
import 'package:mialuna/l10n/strings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_blossom.dart';
import '../../support/fake_relay.dart';
import '../../support/recording_signer.dart';

class _FixedAuth extends AuthController {
  final Signer signer;
  _FixedAuth(this.signer);
  @override
  AuthState build() => AuthState(signer);
}

PickedMedia _photo() {
  final image = img.Image(width: 20, height: 20);
  img.fill(image, color: img.ColorRgb8(200, 120, 40));
  final bytes = Uint8List.fromList(img.encodeJpg(image));
  return PickedMedia(
    file: XFile.fromData(bytes, name: 'photo.jpg'),
    bytes: bytes,
    mimeType: 'image/jpeg',
  );
}

/// After posting, the new photo is on Home straight away: waiting for a
/// relay to hand it back left people wondering whether the post had worked.
/// And Publish is also at the end of the form, where the caption is written.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Home after publishing', () {
    late FakeRelay relay;
    late FakeBlossom blossom;
    late RecordingSigner signer;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      BlossomClient.forgetServerBehaviour();
      relay = await FakeRelay().start();
      blossom = FakeBlossom();
      signer = RecordingSigner.generate();
    });

    tearDown(() => relay.stop());

    ProviderContainer app() {
      final dir = Directory.systemTemp.createTempSync('mialuna_publish_');
      final container = ProviderContainer(
        overrides: [
          authProvider.overrideWith(() => _FixedAuth(signer)),
          indexerRelaysProvider.overrideWithValue(const []),
          localCacheProvider.overrideWithValue(LocalCache(directory: dir)),
          httpClientProvider.overrideWithValue(blossom.client),
          relayPoolProvider.overrideWith((ref) {
            final pool = RelayPool([RelayConfig(relay.url)]);
            ref.onDispose(pool.dispose);
            return pool;
          }),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('the new post is on Home as soon as it is published', () async {
      final c = app();
      c.listen(feedProvider(FeedMode.following), (_, _) {});
      final feed = c.read(feedProvider(FeedMode.following).notifier);
      await eventually(
        () => !c.read(feedProvider(FeedMode.following)).isLoading,
      );
      await feed.whenIdle();
      expect(c.read(feedProvider(FeedMode.following)).posts, isEmpty);

      final composer = c.read(composerProvider.notifier);
      composer.addPicked(_photo());
      composer.setCaption('Il mio primo scatto');
      expect(await composer.publish(), true);

      final event = relay.stored.singleWhere(
        (e) => e.kind == NostrKinds.picture,
      );
      final home = c.read(feedProvider(FeedMode.following));
      expect(home.posts.map((p) => p.id), [event.id]);
      expect(home.followsNobody, false, reason: 'the empty hint hid it');
    });

    test('a feed not opened yet is not started by publishing', () async {
      final c = app();
      final composer = c.read(composerProvider.notifier);
      composer.addPicked(_photo());
      expect(await composer.publish(), true);
      for (final mode in FeedMode.values) {
        expect(c.read(feedProvider(mode).exists), false);
      }
      c.listen(feedProvider(FeedMode.following), (_, _) {});
      await eventually(
        () => !c.read(feedProvider(FeedMode.following)).isLoading,
      );
      expect(
        c.read(feedProvider(FeedMode.following)).posts.single.author,
        signer.publicKey,
      );
    });

    test('a post by somebody else is not taken as yours', () async {
      final c = app();
      c.listen(feedProvider(FeedMode.following), (_, _) {});
      await eventually(
        () => !c.read(feedProvider(FeedMode.following)).isLoading,
      );
      final other = await signed(
        RecordingSigner.generate(),
        kind: NostrKinds.picture,
        content: 'non mia',
        tags: [
          ['imeta', 'url https://cdn.example.com/x.jpg', 'm image/jpeg'],
        ],
      );
      c.read(feedProvider(FeedMode.following).notifier).addPublished(other);
      expect(c.read(feedProvider(FeedMode.following)).posts, isEmpty);
    });
  });

  group('Publish button', () {
    late Directory tmp;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      tmp = Directory.systemTemp.createTempSync('mialuna_publish_ui_');
    });

    Future<ProviderContainer> pump(WidgetTester tester) async {
      tester.view.physicalSize = const Size(822, 1846);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      late ProviderContainer container;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            indexerRelaysProvider.overrideWithValue(const []),
            relayPoolProvider.overrideWithValue(RelayPool(const [])),
            localCacheProvider.overrideWithValue(LocalCache(directory: tmp)),
            authProvider.overrideWith(
              () => _FixedAuth(
                NsecSigner.fromNsec(NsecSigner.generatePrivateKey()),
              ),
            ),
          ],
          child: Consumer(
            builder: (context, ref, _) {
              container = ProviderScope.containerOf(context);
              return MaterialApp(
                supportedLocales: AppLocalizations.supportedLocales,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                home: const CreateScreen(),
              );
            },
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      return container;
    }

    FilledButton bottom(WidgetTester tester) => tester.widget<FilledButton>(
      find.byKey(const ValueKey('publish-bottom')),
    );

    testWidgets('is also below the caption, and follows the same rules', (
      tester,
    ) async {
      final c = await pump(tester);
      final button = find.byKey(const ValueKey('publish-bottom'));
      await tester.scrollUntilVisible(
        button,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      final caption = find.byWidgetPredicate(
        (w) => w is TextField && w.maxLength == 2200,
      );
      expect(
        tester.getTopLeft(button).dy,
        greaterThan(tester.getTopLeft(caption).dy),
      );
      expect(bottom(tester).onPressed, isNull, reason: 'nothing to post yet');

      c.read(composerProvider.notifier).addPicked(_photo());
      await tester.pump();
      await tester.scrollUntilVisible(
        button,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(bottom(tester).onPressed, isNotNull);
    });
  });
}
