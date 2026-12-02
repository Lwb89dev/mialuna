import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/auth/auth_controller.dart';
import '../../core/nostr/event.dart';
import '../../core/nostr/filter.dart';
import '../../core/nostr/models/media_event.dart';
import '../../core/nostr/relay_pool.dart';
import '../../core/notify/system_notifier.dart';
import '../../core/storage/local_cache.dart';
import '../private/private_posts.dart';
import '../settings/settings_controller.dart';
import '../social/deleted_posts.dart';
import '../social/follow_controller.dart';
import '../social/moderation_controller.dart';
import 'story_cleanup.dart';

/// Stories published by one creator, oldest first (viewing order).
class StoryGroup {
  final String author;
  final List<MediaPost> stories;
  const StoryGroup({required this.author, required this.stories});

  int get latestTimestamp => stories.isEmpty ? 0 : stories.last.createdAt;

  /// Has stories meant for close friends only (green ring).
  bool get hasPrivate => stories.any((s) => s.isPrivate);
}

class StoriesState {
  final List<StoryGroup> groups;
  final bool isLoading;
  const StoriesState({this.groups = const [], this.isLoading = true});
}

/// Loads story-labeled media events (NIP-40 expiring kind 1418, and the kind
/// 20/22 stories of older versions) and groups them by creator. Stories that
/// are over (their 24 hours, or an earlier NIP-40 expiration) never surface
/// here, and vanish by themselves while the app stays open.
class StoriesController extends Notifier<StoriesState> {
  final Map<String, MediaPost> _byId = {};
  final Set<PoolSubscription> _subscriptions = {};
  Timer? _flushTimer;
  Timer? _expiryTimer;
  String _shown = '';
  late LocalCache _cache;
  late String _cacheFile;
  late Future<void> _cacheReady;
  late Future<void> _startup;
  bool _restored = false;
  bool _cacheRead = false;
  int? _checkedAt;
  int? _lastFullCheck;
  Set<String>? _checkedAuthors;
  List<String>? _checkedRelays;
  bool _fullReloadWanted = false;

  /// Bumped on every rebuild (another account) and on dispose. Loads finish
  /// on their own schedule: one that ends after either must not touch the
  /// state, nor `ref`.
  int _generation = 0;

  Completer<void>? _loading;

  /// Somebody asked for a (new) load: set by every request, cleared when a
  /// load starts, so a request that arrives mid-load makes another one.
  bool _reloadWanted = false;

  static const storyWindowSeconds = MediaPost.storyWindowSeconds;
  static const _refreshSeconds = 120;
  static const _fullRefreshSeconds = 3600;
  static const _syncOverlapSeconds = MediaPost.storyClockSkewSeconds;

  @override
  StoriesState build() {
    final generation = ++_generation;
    ref.onDispose(() {
      _generation++;
      for (final sub in _subscriptions) {
        sub.close();
      }
      _subscriptions.clear();
      _flushTimer?.cancel();
      _flushTimer = null;
      _expiryTimer?.cancel();
      _expiryTimer = null;
    });
    // Another account starts from nothing: nobody else's stories, follows or
    // half-finished load carry over.
    final owner = ref.watch(authProvider.select((a) => a.publicKey));
    _cache = ref.read(localCacheProvider);
    _cacheFile = LocalCache.storiesFile(owner);
    // Starts watching for stories of this account that have expired.
    ref.read(storyCleanupProvider);
    _byId.clear();
    _allowed = owner == null ? null : {owner};
    _restored = false;
    _cacheRead = false;
    _checkedAt = null;
    _lastFullCheck = null;
    _checkedAuthors = null;
    _checkedRelays = null;
    _shown = '';
    _loading = null;
    _reloadWanted = false;
    _fullReloadWanted = false;
    // The people you follow changed — not merely how many: swapping one
    // account for another leaves the count as it was.
    ref.listen(followListProvider, (prev, next) {
      if (_restored && prev != null && !_sameSet(prev, next)) {
        _allowed = owner == null ? null : {...next, owner};
        _regroup();
        _load();
      }
    });
    // New relays may carry the stories of people already followed.
    ref.listen(settingsProvider.select((s) => s.relays), (prev, next) {
      if (_restored && prev != null && !listEquals(prev, next)) {
        _load(full: true);
      }
    });
    ref.listen(privatePostsProvider.select((s) => s.posts), (_, posts) {
      _privateStories = _storiesIn(posts);
      _regroup();
    });
    _privateStories = _storiesIn(ref.read(privatePostsProvider).posts);
    ref.listen(blockProvider, (_, _) => _regroup());
    ref.listen(deletedPostsProvider, (_, _) => _regroup());
    ref.listen(muteProvider, (_, _) => _regroup());
    // Timers sleep with the app: when it wakes up, what expired goes at once.
    ref.listen(appForegroundProvider, (_, front) {
      if (front) {
        dropExpired();
        if (_restored) _load();
      }
    });
    _cacheReady = Future.microtask(() => _restore(generation, owner));
    _startup = _cacheReady.then((_) => _initialize(generation));
    return const StoriesState();
  }

  static bool _sameSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  static List<MediaPost> _storiesIn(List<MediaPost> posts) => [
    for (final p in posts)
      if (p.isStory) p,
  ];

  int _now() => ref.read(unixClockProvider)();

  Future<void> _restore(int generation, String? owner) async {
    if (generation != _generation) return;
    final json = await _cache.readJson(_cacheFile);
    if (generation != _generation) return;
    var pruneCache = _byId.isNotEmpty;
    if (json is Map) {
      final authors = json['authors'];
      final relays = json['relays'];
      final checkedAt = json['checkedAt'];
      final fullCheck = json['fullCheck'];
      _checkedAuthors = authors is List
          ? authors.whereType<String>().toSet()
          : null;
      _checkedRelays = relays is List
          ? relays.whereType<String>().toList()
          : null;
      _checkedAt = checkedAt is int ? checkedAt : null;
      _lastFullCheck = fullCheck is int ? fullCheck : null;
      if (owner != null && _checkedAuthors != null) {
        _allowed = {..._checkedAuthors!, owner};
      }
      final events = json['events'];
      if (events is List) {
        for (final raw in events.whereType<Map<String, dynamic>>()) {
          try {
            final event = NostrEvent.fromJson(raw);
            _ingest(event, generation, restoring: true);
            if (!_byId.containsKey(event.id)) pruneCache = true;
          } catch (_) {
            pruneCache = true;
          }
        }
      }
    }
    _cacheRead = true;
    if (json is Map || _byId.isNotEmpty || _privateStories.isNotEmpty) {
      _regroup();
    }
    if (pruneCache) unawaited(_save());
  }

  Future<void> _initialize(int generation) async {
    if (generation != _generation) return;
    // Let the saved follow list settle before deciding whether to sync.
    final authors = await _followedAuthors(generation);
    if (generation != _generation) return;
    _allowed = authors;
    _restored = true;
    if (!state.isLoading) _regroup();
    await _load();
  }

  Future<void> _save() {
    if (!_cacheRead) return Future.value();
    final now = _now();
    final events = _byId.values.where((post) => !post.isExpired(now)).toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return _cache.writeJson(_cacheFile, {
      'authors': _checkedAuthors?.toList(),
      'relays': _checkedRelays,
      'checkedAt': _checkedAt,
      'fullCheck': _lastFullCheck,
      'events': [for (final post in events.take(2000)) post.event.toJson()],
    });
  }

  /// People whose stories belong in the rail: whoever you follow, and you.
  /// Guests (who follow nobody) see everyone's.
  Set<String>? _allowed;

  /// Close-friends stories (they arrived in gift wraps, not from a relay).
  List<MediaPost> _privateStories = const [];

  Future<Set<String>?> _followedAuthors(int generation) async {
    final me = ref.read(authProvider).publicKey;
    if (me == null) return null;
    try {
      await ref
          .read(followListProvider.notifier)
          .usable
          .timeout(const Duration(seconds: 10));
    } on TimeoutException {
      // Use whatever has arrived.
    }
    if (generation != _generation) return null; // the wait outlived its account
    return {...ref.read(followListProvider), me};
  }

  /// Loads the stories now. A request that comes in while a load is running
  /// is not absorbed by it (it may have started from an older follow list):
  /// another load follows, and the future completes when the newest is done.
  Future<void> _load({bool full = false}) {
    _fullReloadWanted |= full;
    if (!_restored) return Future.value();
    _reloadWanted = true;
    final running = _loading;
    if (running != null) return running.future;
    final done = _loading = Completer<void>();
    unawaited(_loadWhileWanted(done, _generation));
    return done.future;
  }

  Future<void> _loadWhileWanted(Completer<void> done, int generation) async {
    try {
      while (_reloadWanted && generation == _generation) {
        _reloadWanted = false;
        final full = _fullReloadWanted;
        _fullReloadWanted = false;
        await _loadOnce(generation, full: full);
      }
    } catch (_) {
      if (generation == _generation) _regroup();
    } finally {
      if (identical(_loading, done)) _loading = null;
      done.complete();
    }
  }

  Future<void> _loadOnce(int generation, {required bool full}) async {
    final pool = ref.read(relayPoolProvider);
    final authors = _allowed;
    final relays = pool.readRelays..sort();
    final now = _now();
    final oldest = now - storyWindowSeconds;
    final sameScope =
        (authors == null
            ? _checkedAuthors == null
            : _checkedAuthors != null && _sameSet(authors, _checkedAuthors!)) &&
        listEquals(relays, _checkedRelays);
    final last = _checkedAt;
    final fullCheck = _lastFullCheck;
    final sameClock = sameScope && last != null && last <= now;
    if (!full && sameClock && now - last < _refreshSeconds) return;
    final incremental =
        !full &&
        sameClock &&
        fullCheck != null &&
        now - fullCheck < _fullRefreshSeconds;
    final since = incremental
        ? math.max(oldest, last - _syncOverlapSeconds)
        : oldest;

    List<NostrFilter> filtersFor(Iterable<String>? subset) {
      if (subset == null) {
        return [
          NostrFilter(
            kinds: NostrKinds.storyKinds,
            tagFilters: const {
              '#L': ['mialuna.story'],
            },
            since: since,
            limit: 200,
          ),
        ];
      }
      final list = subset.toList()..sort();
      return [
        for (var i = 0; i < list.length; i += 80)
          NostrFilter(
            kinds: NostrKinds.storyKinds,
            authors: list.sublist(i, math.min(i + 80, list.length)),
            tagFilters: const {
              '#L': ['mialuna.story'],
            },
            since: since,
            limit: 100,
          ),
      ];
    }

    Future<bool> collect(PoolSubscription sub) async {
      _subscriptions.add(sub);
      final listener = sub.events.listen((e) => _ingest(e, generation));
      try {
        await sub.eose;
        if (generation != _generation) return false;
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return sub.receivedEose;
      } finally {
        _subscriptions.remove(sub);
        await listener.cancel();
        sub.close();
      }
    }

    final jobs = <Future<bool>>[
      collect(
        pool.subscribe(
          filtersFor(authors),
          eoseTimeout: const Duration(seconds: 10),
        ),
      ),
    ];
    if (authors != null && authors.length > 1) {
      // Stories live on the relays their authors publish to.
      jobs.add(() async {
        final outbox = ref.read(outboxProvider);
        try {
          await outbox.ensure(authors).timeout(const Duration(seconds: 8));
        } on TimeoutException {
          // Plan with what is known.
        }
        if (generation != _generation) return false;
        final mine = pool.readRelays.toSet();
        final answered = await Future.wait([
          for (final e in outbox.plan(authors, maxRelays: 6).entries)
            if (!mine.contains(e.key))
              collect(
                pool.subscribe(
                  filtersFor(e.value),
                  extraRelays: [e.key],
                  onlyExtra: true,
                  eoseTimeout: const Duration(seconds: 10),
                ),
              ),
        ]);
        return answered.any((ok) => ok);
      }());
    }
    final answered = await Future.wait(jobs);
    if (generation != _generation) return;
    // A timeout alone does not move the cursor past stories we haven't seen.
    // Full checks also pick up events from relays that missed a previous sync.
    if (answered.any((ok) => ok)) {
      _checkedAt = now;
      if (!incremental) _lastFullCheck = now;
      _checkedAuthors = authors;
      _checkedRelays = relays;
    }
    _regroup();
    await _save();
  }

  /// A story you have just published shows up in the rail at once, without
  /// waiting for a relay to hand it back.
  Future<void> addPublished(NostrEvent e) async {
    final generation = _generation;
    _ingest(e, generation);
    _flushTimer?.cancel();
    _flushTimer = null;
    _regroup();
    await _cacheReady;
    if (generation == _generation) await _save();
  }

  void _ingest(NostrEvent e, int generation, {bool restoring = false}) {
    if (generation != _generation || _byId.containsKey(e.id)) return;
    if (ref.read(deletedPostsProvider).contains(e.id)) return;
    final post = MediaPost.tryParse(e);
    if (post == null || !post.isStory || post.isExpired(_now())) return;
    _byId[e.id] = post;
    // Your own story is written down, to be taken down once it expires.
    if (post.author == ref.read(authProvider).publicKey) {
      ref.read(storyCleanupProvider.notifier).track(post);
    }
    if (restoring) return;
    _flushTimer ??= Timer(const Duration(milliseconds: 300), () {
      _flushTimer = null;
      _regroup();
      unawaited(_save());
    });
  }

  /// Takes out the stories whose time is up, including after app suspension.
  void dropExpired() => _regroup();

  MediaPost? cachedStory(String id) => _byId[id];

  void _regroup() {
    final now = _now();
    final blocked = ref.read(blockProvider);
    final muted = ref.read(muteProvider);
    final deleted = ref.read(deletedPostsProvider);
    final byAuthor = <String, List<MediaPost>>{};
    final beforePruning = _byId.length;
    _byId.removeWhere((id, p) => p.isExpired(now) || deleted.contains(id));
    if (_byId.length != beforePruning) unawaited(_save());
    final allowed = _allowed;
    for (final post in _privateStories) {
      if (post.isExpired(now) || deleted.contains(post.id)) continue;
      if (blocked.contains(post.author) || muted.contains(post.author)) {
        continue;
      }
      byAuthor.putIfAbsent(post.author, () => []).add(post);
    }
    for (final post in _byId.values) {
      if (blocked.contains(post.author) || muted.contains(post.author)) {
        continue;
      }
      if (allowed != null && !allowed.contains(post.author)) continue;
      byAuthor.putIfAbsent(post.author, () => []).add(post);
    }
    final groups = [
      for (final entry in byAuthor.entries)
        StoryGroup(
          author: entry.key,
          stories: entry.value
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt)),
        ),
    ]..sort((a, b) => b.latestTimestamp.compareTo(a.latestTimestamp));
    _expiryTimer?.cancel();
    int? nextExpiry;
    for (final story in [..._byId.values, ..._privateStories]) {
      if (story.isExpired(now)) continue;
      final end = story.storyExpiresAt;
      if (nextExpiry == null || end < nextExpiry) nextExpiry = end;
    }
    if (nextExpiry != null) {
      _expiryTimer = Timer(Duration(seconds: nextExpiry - now), dropExpired);
    }
    final shown = groups
        .map((g) => '${g.author}:${g.stories.map((s) => s.id).join(',')}')
        .join('|');
    if (shown == _shown && !state.isLoading) return;
    _shown = shown;
    state = StoriesState(groups: groups, isLoading: false);
  }

  /// Fetches newer stories and merges them in.
  Future<void> refresh() {
    if (_restored) return _load(full: true);
    _fullReloadWanted = true;
    return _startup;
  }
}

final storiesProvider = NotifierProvider<StoriesController, StoriesState>(
  StoriesController.new,
);

/// Your own stories that are still live (public and close-friends), by id,
/// with the time each was published. A story view receipt is only believed
/// for one of these: anybody can name any id in a message to you.
final ownStoriesProvider = Provider<Map<String, int>>((ref) {
  final me = ref.watch(authProvider.select((a) => a.publicKey));
  if (me == null) return const {};
  final groups = ref.watch(storiesProvider.select((s) => s.groups));
  return {
    for (final g in groups)
      if (g.author == me)
        for (final s in g.stories) s.id: s.createdAt,
  };
});

/// Stories already watched, kept on this device, for the account that
/// watched them (guests have a list of their own). Whether the author hears
/// about it is a separate, opt-out matter (see `story_receipts.dart`).
class SeenStories extends Notifier<Set<String>> {
  static const _keyPrefix = 'mialuna_seen_stories_';

  /// The one list every account used to share. Adopted by the first account
  /// that signs in after the update, then removed.
  static const _legacyKey = 'mialuna_seen_stories';
  static const _maxKept = 600;

  int _generation = 0;
  String _key = '${_keyPrefix}guest';
  Future<void> _ready = Future.value();

  /// Where [pubkey]'s list is kept.
  static String keyFor(String? pubkey) => '$_keyPrefix${pubkey ?? 'guest'}';

  @override
  Set<String> build() {
    final pub = ref.watch(authProvider.select((a) => a.publicKey));
    final generation = ++_generation;
    ref.onDispose(() => _generation++);
    _key = keyFor(pub);
    _ready = _load(generation, pub);
    return {};
  }

  Future<void> _load(int generation, String? pub) async {
    final key = _key;
    final Set<String> saved;
    try {
      final prefs = await ref.read(sharedPreferencesLoader)();
      saved = {...?prefs.getStringList(key)};
      final legacy = pub == null ? null : prefs.getStringList(_legacyKey);
      if (legacy != null) {
        saved.addAll(legacy);
        await prefs.setStringList(key, _newest(saved));
        await prefs.remove(_legacyKey);
      }
    } catch (_) {
      return; // nothing readable: everything looks new, which is harmless
    }
    // Whoever signed in meanwhile has a list of their own: this one is not it.
    if (generation != _generation) return;
    // What was marked while this was being read stays marked.
    state = {...saved, ...state};
  }

  static List<String> _newest(Iterable<String> ids) {
    final all = ids.toList();
    return all.length > _maxKept ? all.sublist(all.length - _maxKept) : all;
  }

  Future<void> markSeen(String storyId) async {
    if (state.contains(storyId)) return;
    state = {
      ..._newest({...state, storyId}),
    };
    final key = _key;
    final load = ref.read(sharedPreferencesLoader);
    await _ready;
    // Read-modify-write on the list of the account that watched, even if
    // another has signed in since: it is theirs to keep.
    try {
      final prefs = await load();
      await prefs.setStringList(
        key,
        _newest({...?prefs.getStringList(key), storyId}),
      );
    } catch (_) {
      // Not saved: it will look new again next time, which is harmless.
    }
  }
}

final seenStoriesProvider = NotifierProvider<SeenStories, Set<String>>(
  SeenStories.new,
);
