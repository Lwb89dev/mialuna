import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/auth/auth_controller.dart';
import '../../core/branding/mialuna_tag.dart';
import '../../core/nostr/event.dart';
import '../../core/nostr/filter.dart';
import '../../core/nostr/models/media_event.dart';
import '../../core/nostr/relay_pool.dart';
import '../../core/nostr/zap_service.dart';
import '../../core/notify/system_notifier.dart';
import '../../l10n/strings.dart';
import '../social/moderation_controller.dart';
import '../trust/web_of_trust_controller.dart';
import 'system_notifications.dart';

enum NotificationKind { reaction, comment, zap }

class NotificationItem {
  final NostrEvent event;
  final NotificationKind kind;

  /// The person it is about: whoever reacted, commented or — for a
  /// zap — paid (the receipt itself is signed by the wallet service).
  final String actor;
  final ZapReceipt? zap;

  const NotificationItem({
    required this.event,
    required this.kind,
    required this.actor,
    this.zap,
  });

  int get createdAt => event.createdAt;

  String? get postId {
    if (kind == NotificationKind.comment) {
      return event.firstTagValue('E') ?? event.firstTagValue('e');
    }
    if (kind == NotificationKind.zap) return zap?.eventId;
    String? target;
    for (final tag in event.tags) {
      if (tag.length >= 2 && tag[0] == 'e') target = tag[1];
    }
    return target;
  }
}

class NotificationsState {
  /// Newest first.
  final List<NotificationItem> items;

  /// Everything up to this time (seconds) was seen on the notifications
  /// screen; only later items are unread.
  final int seenUpTo;

  const NotificationsState({this.items = const [], this.seenUpTo = 0});

  bool isUnread(NotificationItem n) => n.createdAt > seenUpTo;

  int get unreadCount => items.where(isUnread).length;

  NotificationsState copyWith({List<NotificationItem>? items, int? seenUpTo}) =>
      NotificationsState(
        items: items ?? this.items,
        seenUpTo: seenUpTo ?? this.seenUpTo,
      );
}

/// Reactions, comments and zaps on the signed-in user's Mialuna posts, and
/// how many of them have not been looked at yet.
///
/// It lives for the whole session (Home watches the unread count for the
/// bell), not just while the notifications screen is open. What was already
/// there the first time this account used the device counts as seen. Counts
/// reflect only what the configured relays return.
class NotificationsController extends Notifier<NotificationsState> {
  static const _maxItems = 200;

  final Map<String, NotificationItem> _byId = {};
  StreamSubscription<NostrEvent>? _listener;
  PoolSubscription? _poolSub;
  bool _publishQueued = false;

  /// The stored events have been delivered: what arrives from now on is news,
  /// and may deserve a notification on the phone.
  bool _live = false;
  String? _pub;
  int _generation = 0;

  String get _file => 'notifications_$_pub.json';

  @override
  NotificationsState build() {
    final generation = ++_generation;
    ref.onDispose(() {
      _generation++;
      _listener?.cancel();
      _poolSub?.close();
    });
    _listener?.cancel();
    _poolSub?.close();
    _byId.clear();
    _publishQueued = false;
    _live = false;
    // Someone you block or mute disappears from the list, and from the count.
    ref.listen(blockProvider, (_, _) => _publish());
    ref.listen(muteProvider, (_, _) => _publish());
    ref.listen(trustFilterProvider, (_, _) => _publish());

    final pub = ref.watch(authProvider.select((a) => a.publicKey));
    _pub = pub;
    if (pub != null) {
      Future.microtask(() {
        if (generation == _generation) _start(pub, generation);
      });
    }
    return const NotificationsState();
  }

  static int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Future<void> _start(String pub, int generation) async {
    final json = await ref.read(localCacheProvider).readJson(_file);
    if (generation != _generation) return;
    final storedSeen = json is Map ? json['seen'] : null;
    final seen = storedSeen is num ? storedSeen.toInt() : _now();
    state = state.copyWith(seenUpTo: seen);
    if (storedSeen is! num) _saveLocal(seen);

    final poolSub = ref.read(relayPoolProvider).subscribe([
      NostrFilter(
        kinds: const [
          NostrKinds.reaction,
          NostrKinds.comment,
          NostrKinds.zapReceipt,
        ],
        tagFilters: {
          '#p': [pub],
        },
        limit: 100,
      ),
    ]);
    _poolSub = poolSub;
    _listener = poolSub.events.listen((e) {
      if (generation == _generation) unawaited(_ingest(e, pub, generation));
    });
    await poolSub.eose;
    // Relays often deliver their last events right after EOSE.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (generation != _generation) return;
    _live = true;
  }

  void _saveLocal(int seen) {
    if (_pub == null) return;
    ref.read(localCacheProvider).writeJson(_file, {'seen': seen});
  }

  Future<void> _ingest(NostrEvent event, String me, int generation) async {
    if (event.pubkey == me) return;
    final NotificationItem item;
    switch (event.kind) {
      case NostrKinds.reaction:
        // NIP-25: "-" is a dislike, not something to be notified about.
        if (event.content == '-') return;
        item = NotificationItem(
          event: event,
          kind: NotificationKind.reaction,
          actor: event.pubkey,
        );
      case NostrKinds.comment:
        item = NotificationItem(
          event: event,
          kind: NotificationKind.comment,
          actor: event.pubkey,
        );
      case NostrKinds.zapReceipt:
        final zap = ZapReceipt.fromEvent(event);
        if (zap == null || zap.sender == me || event.firstTagValue('p') != me) {
          return;
        }
        final receiptTarget = event.firstTagValue('e');
        if (receiptTarget != null && receiptTarget != zap.eventId) return;
        item = NotificationItem(
          event: event,
          kind: NotificationKind.zap,
          actor: zap.sender,
          zap: zap,
        );
      default:
        return;
    }
    final targetId = item.postId;
    if (targetId == null) return;
    final arrivedLive = _live;
    final cache = ref.read(localCacheProvider);
    final post = await ref.read(notificationPostProvider(targetId).future);
    if (generation != _generation ||
        post == null ||
        post.author != me ||
        post.isStory ||
        post.isExpired()) {
      return;
    }
    // Older versions only marked their posts with the optional hashtag.
    final branded =
        post.hashtags.any((t) => t.toLowerCase() == MialunaTag.hashtag) ||
        MialunaTag.hasHashtag(post.caption);
    if (!branded && !await cache.wasPostPublishedHere(me, post.id)) return;
    if (generation != _generation || _byId.containsKey(event.id)) return;
    _byId[event.id] = item;
    _publish();
    if (arrivedLive) _announce(item);
  }

  /// The list, badge and phone share the same moderation and trust filters.
  bool _shows(NotificationItem n) =>
      !ref.read(blockProvider).contains(n.actor) &&
      !ref.read(muteProvider).contains(n.actor) &&
      ref.read(trustFilterProvider).allows(n.actor);

  /// Tells the phone about news that is unread and visible. Never about
  /// what was already waiting when the app started.
  void _announce(NotificationItem n) {
    if (!_shows(n) || !state.isUnread(n)) return;
    final generation = _generation;
    unawaited(() async {
      final name = await displayNameOf(ref, n.actor);
      if (generation != _generation || !_shows(n) || !state.isUnread(n)) return;
      final l10n = AppStrings.current;
      final zap = n.zap;
      final body = switch (n.kind) {
        NotificationKind.reaction => l10n.reactedToYourMoment,
        NotificationKind.comment => l10n.commentedText(_clip(n.event.content)),
        NotificationKind.zap =>
          zap == null
              ? l10n.sentYouZap
              : l10n.sentYouSats(
                  zap.amountSats,
                  zap.comment.isEmpty ? '' : ': ${_clip(zap.comment)}',
                ),
      };
      await ref
          .read(systemNotificationsProvider)
          .post(
            SystemNotification(
              channel: NotifyChannel.social,
              id: notificationIdFor(n.event.id),
              title: name,
              body: body,
              publicTitle: 'Mialuna',
              publicBody: l10n.systemNotificationNew,
              route: 'notifications',
            ),
          );
    }());
  }

  static String _clip(String text) {
    final t = text.trim();
    return t.length <= 140 ? t : '${t.substring(0, 139)}…';
  }

  /// Rebuilds the visible list. Coalesced: a relay delivering a hundred
  /// events at once produces a single state change.
  void _publish() {
    if (_publishQueued) return;
    _publishQueued = true;
    final generation = _generation;
    scheduleMicrotask(() {
      if (generation != _generation) return;
      _publishQueued = false;
      final items = [
        for (final n in _byId.values)
          if (_shows(n)) n,
      ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      state = state.copyWith(
        items: items.length > _maxItems ? items.sublist(0, _maxItems) : items,
      );
    });
  }

  /// The user has looked at the list: nothing is unread any more.
  void markAllSeen() {
    if (state.unreadCount == 0) return;
    final newest = state.items.isEmpty ? 0 : state.items.first.createdAt;
    final seen = math.max(_now(), newest);
    state = state.copyWith(seenUpTo: seen);
    _saveLocal(seen);
  }
}

final notificationsProvider =
    NotifierProvider<NotificationsController, NotificationsState>(
      NotificationsController.new,
    );

final _eventId = RegExp(r'^[0-9a-f]{64}$');

/// Batches target lookups when a relay sends the notification history at once.
final _loadNotificationEventProvider =
    Provider<Future<NostrEvent?> Function(String)>((ref) {
      final store = ref.read(eventStoreProvider);
      final pool = ref.read(relayPoolProvider);
      final pending = <String, Completer<NostrEvent?>>{};
      final queued = <String>[];
      final subscriptions = <PoolSubscription>{};
      Timer? timer;
      var disposed = false;

      Future<void> fetch(List<String> ids) async {
        final sub = pool.subscribe(
          [NostrFilter(ids: ids, limit: ids.length)],
          extraRelays: pool.writeRelays,
          eoseTimeout: const Duration(seconds: 8),
        );
        subscriptions.add(sub);
        final listener = sub.events.listen((event) {
          store.add(event);
          pending.remove(event.id)?.complete(event);
        });
        await sub.eose;
        if (ids.any(pending.containsKey)) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        await listener.cancel();
        sub.close();
        subscriptions.remove(sub);
        for (final id in ids) {
          pending.remove(id)?.complete(store.byId(id));
        }
      }

      ref.onDispose(() {
        disposed = true;
        timer?.cancel();
        for (final sub in subscriptions) {
          sub.close();
        }
        for (final result in pending.values) {
          result.complete(null);
        }
        pending.clear();
      });

      return (id) async {
        if (disposed || !_eventId.hasMatch(id)) return null;
        final cached = store.byId(id);
        if (cached != null) return cached;
        return pending.putIfAbsent(id, () {
          queued.add(id);
          timer ??= Timer(const Duration(milliseconds: 40), () {
            timer = null;
            for (var offset = 0; offset < queued.length; offset += 50) {
              unawaited(
                fetch(
                  queued.sublist(offset, math.min(offset + 50, queued.length)),
                ),
              );
            }
            queued.clear();
          });
          return Completer<NostrEvent?>();
        }).future;
      };
    });

final notificationPostProvider = FutureProvider.autoDispose
    .family<MediaPost?, String>((ref, targetId) async {
      final lease = ref.keepAlive();
      final load = ref.read(_loadNotificationEventProvider);
      try {
        final event = await load(targetId);
        if (event == null) return null;
        if (event.kind != NostrKinds.comment) return MediaPost.tryParse(event);
        final rootId = event.firstTagValue('E') ?? event.firstTagValue('e');
        if (rootId == null || rootId == targetId) return null;
        final root = await load(rootId);
        return root == null ? null : MediaPost.tryParse(root);
      } finally {
        lease.close();
      }
    });
