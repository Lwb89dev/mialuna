import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/nostr/event.dart';
import '../../core/nostr/filter.dart';
import '../../core/nostr/models/media_event.dart';
import '../../core/nostr/nip19.dart';
import '../private/private_posts.dart';
import '../social/deleted_posts.dart';
import '../stories/stories_controller.dart';

/// Up to two secure relays where a post is likely to be found: the one it
/// was really read from ([seenOn]) first, then the author's, then the ones
/// this account writes to.
List<String> relayHints(
  Iterable<String> authorRelays,
  Iterable<String> ownRelays, {
  String? seenOn,
}) => <String>{
  for (final h in [?seenOn, ...authorRelays, ...ownRelays])
    if (h.startsWith('wss://')) h,
}.take(2).toList();

/// [relayHints] for [post], from what this session knows about it.
List<String> relayHintsFor(ProviderContainer ref, MediaPost post) {
  final pool = ref.read(relayPoolProvider);
  return relayHints(
    ref.read(outboxProvider).writeRelays(post.author, max: 2),
    pool.writeRelays,
    seenOn: pool.seenOn(post.id),
  );
}

/// How many of an author's relays a shared post is looked for on. A post can
/// live on only one of them, and not the first ones.
const _authorRelaysSearched = 8;

/// `nostr:nevent1…` reference to [post] with relay hints, so the recipient's
/// app can find it (NIP-19/NIP-21). Works for photos, videos, reels and
/// stories alike: they are all events.
String shareReference(ProviderContainer ref, MediaPost post) {
  final unique = relayHintsFor(ref, post);
  return 'nostr:${Nip19.encodeNevent(post.id, relays: unique, author: post.author, kind: post.kind)}';
}

MediaPost? _livePreview(Ref ref, MediaPost? post) {
  if (post == null) return null;
  final now = ref.read(unixClockProvider)();
  if (post.isExpired(now)) return null;
  if (post.isStory) {
    final expiry = Timer(
      Duration(seconds: post.storyExpiresAt - now),
      ref.invalidateSelf,
    );
    ref.onDispose(expiry.cancel);
  }
  return post;
}

/// Close-friends citations only resolve from the encrypted inbox's local store.
final privateStoryQuoteProvider = Provider.autoDispose
    .family<MediaPost?, String>((ref, reference) {
      final EventRef target;
      try {
        target = Nip19.decodeEventRef(reference);
      } on FormatException {
        return null;
      }
      final story = ref.watch(
        privatePostsProvider.select(
          (s) =>
              s.posts.where((p) => p.id == target.id && p.isStory).firstOrNull,
        ),
      );
      return _livePreview(ref, story);
    });

/// Resolves a `nostr:nevent1…`/`note1…` reference found in a message into a
/// media post (null when it is not a post or cannot be found).
final sharedPostProvider = FutureProvider.autoDispose
    .family<MediaPost?, String>((ref, reference) async {
      final EventRef target;
      try {
        target = Nip19.decodeEventRef(reference);
      } on FormatException {
        return null;
      }
      if (ref.watch(
        deletedPostsProvider.select((ids) => ids.contains(target.id)),
      )) {
        return null;
      }
      final store = ref.read(eventStoreProvider);
      if (ref.read(storiesProvider.exists)) {
        final story = ref.read(storiesProvider.notifier).cachedStory(target.id);
        if (story != null) {
          store.add(story.event);
          return _livePreview(ref, story);
        }
      }
      final cached = store.byId(target.id);
      if (cached != null) return _livePreview(ref, MediaPost.tryParse(cached));

      final pool = ref.read(relayPoolProvider);
      final outbox = ref.read(outboxProvider);
      final extra = <String>{...target.relays};
      final author = target.author;
      if (author != null) {
        try {
          await outbox.ensure([author]).timeout(const Duration(seconds: 5));
        } on TimeoutException {
          // Look where the hints say, and on this account's relays.
        }
        if (!ref.mounted) return null;
        extra.addAll(outbox.writeRelays(author, max: _authorRelaysSearched));
      }
      final sub = pool.subscribe(
        [
          NostrFilter(ids: [target.id], limit: 1),
        ],
        extraRelays: extra.toList(),
        eoseTimeout: const Duration(seconds: 8),
      );
      final found = Completer<NostrEvent?>();
      final listener = sub.events.listen((e) {
        if (!found.isCompleted) found.complete(e);
      });
      sub.eose.then((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (!found.isCompleted) found.complete(null);
      });
      final event = await found.future;
      await listener.cancel();
      sub.close();
      if (event == null || !ref.mounted) return null;
      store.add(event);
      return _livePreview(ref, MediaPost.tryParse(event));
    });
