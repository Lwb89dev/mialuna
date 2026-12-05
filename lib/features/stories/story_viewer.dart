import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../app/providers.dart';
import '../../core/auth/auth_controller.dart';
import '../../core/nostr/models/media_event.dart';
import '../../core/nostr/models/story_link.dart';
import '../../core/nostr/nip19.dart';
import '../../core/platform/secure_window.dart';
import '../../core/text/clip.dart';
import '../../l10n/strings.dart';
import '../explore/hashtag_link.dart';
import '../feed/widgets/hashtag_text.dart';
import '../feed/widgets/inline_video.dart';
import '../feed/widgets/moon_like.dart';
import '../feed/widgets/nostr_image.dart';
import '../feed/widgets/post_card.dart'
    show
        PostScreen,
        PostTime,
        SensitiveCover,
        SensitiveMediaPlaceholder,
        closeFriendsGreen;
import '../messages/chat_screen.dart';
import '../messages/dm_controller.dart';
import '../messages/send_to_sheet.dart';
import '../messages/share_utils.dart';
import '../profile/profile_screen.dart';
import '../profile/profile_widgets.dart';
import '../social/delete_post_flow.dart';
import '../social/moderation_controller.dart';
import 'stories_controller.dart';
import 'story_playback.dart';
import 'story_receipts.dart';
import 'story_text_view.dart';
import 'story_views.dart';
import 'story_views_sheet.dart';

/// Full-screen story viewer: progress bars, tap to advance/go back,
/// long-press to pause, swipe between creators.
///
/// A story is *watched* — marked seen, reported to its author — only once its
/// media has really been on screen (see [StoryPlayback]), not when it is
/// merely selected.
class StoryViewerScreen extends ConsumerStatefulWidget {
  final List<StoryGroup> groups;
  final int initialGroup;

  const StoryViewerScreen({
    super.key,
    required this.groups,
    this.initialGroup = 0,
  });

  @override
  ConsumerState<StoryViewerScreen> createState() => _StoryViewerScreenState();
}

class _StoryViewerScreenState extends ConsumerState<StoryViewerScreen>
    with WidgetsBindingObserver {
  static const _tick = Duration(milliseconds: 50);
  static const _captionStyle = TextStyle(
    color: Colors.white,
    shadows: [Shadow(blurRadius: 4, color: Colors.black87)],
  );

  late PageController _pageController;
  late int _groupIndex;
  int _storyIndex = 0;
  final _playback = StoryPlayback();
  Timer? _timer;
  VideoPlayerController? _video;
  int _generation = 0; // invalidates in-flight video initialisations
  bool _revealed = false;

  /// The post a story shows is being looked up.
  bool _opening = false;
  final Set<String> _likingIds = {};
  int _likeBurst = 0;

  /// Kept for [dispose]: a widget's `ref` is gone by then, and the receipts
  /// still have to leave.
  late final ProviderContainer _container;

  StoryGroup get _group => widget.groups[_groupIndex];
  MediaPost get _story => _group.stories[_storyIndex];
  bool get _isOwn => _group.author == ref.read(authProvider).publicKey;
  bool _expired(MediaPost story) =>
      story.isExpired(ref.read(unixClockProvider)());

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _container = ProviderScope.containerOf(context, listen: false);
    _groupIndex = widget.initialGroup;
    _pageController = PageController(initialPage: _groupIndex);
    _storyIndex = _firstUnseenIndex();
    WidgetsBinding.instance.addPostFrameCallback((_) => _startStory());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // Whoever's stories were being watched is told (if the viewer allows it).
    // The screen can outlive its providers (the app is closing, the account
    // changed): then there is nobody to tell.
    try {
      unawaited(_container.read(storyViewReporterProvider).flush());
    } catch (_) {}
    _timer?.cancel();
    _video?.dispose();
    _pageController.dispose();
    super.dispose();
  }

  /// Not in the foreground (a call, the notification shade, another app):
  /// the story holds still and does not count.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final away = state != AppLifecycleState.resumed;
    _playback.inBackground = away;
    if (away) {
      _video?.pause();
    } else if (!_playback.paused) {
      _video?.play();
    }
  }

  /// First unseen story of the current creator, like Instagram.
  int _firstUnseenIndex() {
    final seen = ref.read(seenStoriesProvider);
    final firstUnseen = _group.stories.indexWhere((s) => !seen.contains(s.id));
    return firstUnseen < 0 ? 0 : firstUnseen;
  }

  void _startStory() {
    if (!mounted) return;
    _timer?.cancel();
    _video?.dispose();
    _video = null;
    _playback.reset();
    _generation++;
    _revealed = false;
    final item = _story.media.first;
    if (item.isVideo && !_story.isSensitive && !_expired(_story)) {
      _initVideo(item, _generation);
    }
    // A picture starts its clock when it is on screen ([_pictureShown]).
    _timer = Timer.periodic(_tick, (_) => _onTick());
    setState(() {});
  }

  void _revealStory() {
    if (_expired(_story)) return;
    setState(() => _revealed = true);
    final item = _story.media.first;
    if (item.isVideo) _initVideo(item, _generation);
  }

  /// The story has been on screen for real: now it is seen, and its author
  /// is told.
  void _watched() {
    final story = _story;
    ref.read(seenStoriesProvider.notifier).markSeen(story.id);
    unawaited(ref.read(storyViewReporterProvider).viewed(story));
  }

  void _pictureShown(String storyId, int generation) {
    if (!mounted || generation != _generation || storyId != _story.id) return;
    _playback.pictureShown();
    setState(() {});
  }

  /// Nothing to show: on to the next, without having watched this one.
  void _mediaFailed(String storyId, int generation) {
    if (!mounted || generation != _generation || storyId != _story.id) return;
    if (_playback.hasFailed) return;
    _playback.mediaFailed();
    _timer?.cancel();
    _next();
  }

  Future<void> _initVideo(MediaItem item, int generation) async {
    final storyId = _story.id;
    VideoPlayerController c;
    try {
      c = item.isEncrypted
          ? VideoPlayerController.file(
              await ref.read(privateMediaProvider).videoFile(item),
            )
          : VideoPlayerController.networkUrl(Uri.parse(item.url));
    } catch (_) {
      _mediaFailed(storyId, generation);
      return;
    }
    try {
      await c.initialize().timeout(const Duration(seconds: 20));
      if (!mounted || generation != _generation) {
        await c.dispose();
        return;
      }
      _video = c;
      if (!_playback.paused && !_playback.inBackground) c.play();
      final length = c.value.duration;
      if (length > Duration.zero) {
        _playback.videoShown(length);
      } else {
        _playback.pictureShown(); // no length to follow: the clock decides
      }
      setState(() {});
    } catch (_) {
      await c.dispose();
      _mediaFailed(storyId, generation);
    }
  }

  void _onTick() {
    if (!mounted) return;
    if (_expired(_story)) {
      _timer?.cancel();
      _video?.pause();
      _next();
      return;
    }
    final value = _video?.value;
    if (value != null && value.hasError) {
      _mediaFailed(_story.id, _generation);
      return;
    }
    final wasMoving = _playback.isReady && !_playback.paused;
    final step = _playback.advance(
      _tick,
      position: value?.position ?? Duration.zero,
      playing: value?.isPlaying ?? true,
      buffering: value?.isBuffering ?? false,
      completed: value?.isCompleted ?? false,
    );
    if (step.count) _watched();
    if (wasMoving && !_playback.inBackground) setState(() {});
    if (step.done) {
      _timer?.cancel();
      _next();
    }
  }

  Duration get _transition =>
      MediaQuery.maybeOf(context)?.disableAnimations == true
      ? Duration.zero
      : const Duration(milliseconds: 250);

  void _next() {
    if (_storyIndex < _group.stories.length - 1) {
      _storyIndex++;
      _startStory();
    } else if (_groupIndex < widget.groups.length - 1) {
      _pageController.nextPage(duration: _transition, curve: Curves.easeOut);
    } else {
      _close();
    }
  }

  /// The viewer goes away, even from under a screen opened over it (the
  /// author's profile, the post a story shows): a plain pop would take that
  /// screen instead.
  void _close() {
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) {
      Navigator.of(context).pop();
    } else if (route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  void _previous() {
    if (_storyIndex > 0) {
      _storyIndex--;
      _startStory();
    } else if (_groupIndex > 0) {
      _pageController.previousPage(
        duration: _transition,
        curve: Curves.easeOut,
      );
    } else {
      _startStory(); // first story of the first creator: play it again
    }
  }

  void _setPaused(bool paused) {
    _playback.paused = paused;
    if (paused) {
      _video?.pause();
    } else if (!_playback.inBackground) {
      _video?.play();
    }
  }

  /// A tapped #hashtag opens the search for it; the story waits meanwhile.
  Future<void> _openHashtag(String tag) async {
    _setPaused(true);
    await openHashtagSearch(context, tag);
    if (mounted) _setPaused(false);
  }

  /// Your own story: who watched it.
  Future<void> _showViewers() async {
    _setPaused(true);
    await StoryViewersSheet.show(context, _story.id);
    if (mounted) _setPaused(false);
  }

  /// Your own story: take it down. The viewer closes once it is gone.
  Future<void> _deleteStory() async {
    _setPaused(true);
    final deleted = await confirmAndDeletePost(context, ref, _story);
    if (!mounted) return;
    if (deleted) {
      Navigator.of(context).pop();
    } else {
      _setPaused(false);
    }
  }

  /// The post this story shows a preview of: opened as from a profile, while
  /// the story waits.
  Future<void> _openLinkedPost() async {
    final link = _story.link;
    if (link == null || _opening) return;
    _setPaused(true);
    setState(() => _opening = true);
    final reference =
        'nostr:${Nip19.encodeNevent(link.eventId, relays: [?link.relay], author: link.author)}';
    final provider = sharedPostProvider(reference);
    final listening = ref.listenManual(provider, (_, _) {});
    MediaPost? post;
    try {
      post = await ref
          .read(provider.future)
          .timeout(const Duration(seconds: 20));
    } catch (_) {
      // Said below.
    }
    listening.close();
    if (!mounted) return;
    setState(() => _opening = false);
    // The viewer moved on while it was looked up: nobody is waiting for it.
    if (_story.link?.eventId != link.eventId) return;
    final shown =
        post != null &&
        !post.isStory &&
        !post.isExpired() &&
        !ref.read(blockProvider).contains(post.author) &&
        !ref.read(muteProvider).contains(post.author);
    if (shown) {
      await PostScreen.open(context, post);
    } else {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.l10n.contentUnavailable)));
    }
    if (mounted) _setPaused(false);
  }

  /// The profile of whoever posted the story, over the viewer; the story
  /// waits, and goes on when you come back.
  Future<void> _openAuthor() async {
    _setPaused(true);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ProfileScreen(pubkey: _group.author),
      ),
    );
    if (mounted) _setPaused(false);
  }

  Future<void> _sendToFriends() async {
    _setPaused(true);
    await SendToSheet.show(context, _story);
    if (mounted) _setPaused(false);
  }

  Future<void> _reply() async {
    final story = _story;
    if (_expired(story)) return;
    _setPaused(true);
    await ChatScreen.open(context, story.author, replyingTo: story);
    if (mounted) _setPaused(false);
  }

  Future<void> _likeStory(bool alreadyLiked) async {
    final story = _story;
    if (_expired(story) || _likingIds.contains(story.id)) return;
    HapticFeedback.selectionClick();
    if (alreadyLiked) return;
    setState(() {
      _likingIds.add(story.id);
      _likeBurst++;
    });
    _setPaused(true);
    try {
      await ref.read(dmProvider.notifier).likeStory(story);
    } on DmException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } finally {
      if (mounted) {
        setState(() => _likingIds.remove(story.id));
        if (_story.id == story.id) _setPaused(false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // A close-friends story is for them only: no screenshots of it either.
    return SecureScreen(
      enabled: widget.groups.any((g) => g.hasPrivate),
      child: Scaffold(
        backgroundColor: Colors.black,
        body: PageView.builder(
          controller: _pageController,
          itemCount: widget.groups.length,
          onPageChanged: (i) {
            // Moving on from this creator: tell them what was watched.
            unawaited(
              ref.read(storyViewReporterProvider).flush(author: _group.author),
            );
            _groupIndex = i;
            _storyIndex = _firstUnseenIndex();
            _startStory();
          },
          itemBuilder: (context, index) {
            if (index != _groupIndex) {
              // Neighbour while swiping: static first frame, no playback.
              final firstStory = widget.groups[index].stories.first;
              final first = firstStory.media.first;
              if (_expired(firstStory)) return const SizedBox.expand();
              if (firstStory.isSensitive) {
                return const SensitiveMediaPlaceholder();
              }
              return Stack(
                fit: StackFit.expand,
                children: [
                  first.isVideo
                      ? VideoPoster(item: first)
                      : NostrImage(item: first, fit: BoxFit.contain),
                  StoryOverlayLayer(
                    texts: firstStory.overlays,
                    mediaAspect: first.aspectRatio,
                  ),
                ],
              );
            }
            return _buildActive(context);
          },
        ),
      ),
    );
  }

  /// Where the preview of a post sits on screen, for a story that has one.
  Rect? _cardRect(StoryPostLink? link, MediaItem item, Size size) {
    final area = link?.area;
    if (area == null) return null;
    final media = storyMediaRect(size, item.aspectRatio ?? 9 / 16);
    return Rect.fromLTWH(
      media.left + area.left * media.width,
      media.top + area.top * media.height,
      area.width * media.width,
      area.height * media.height,
    );
  }

  /// "View post", astride the bottom edge of the preview.
  Widget _viewPost(Rect? card) => Positioned(
    left: 16,
    right: 16,
    top: card == null ? null : card.bottom - 20,
    bottom: card == null ? MediaQuery.paddingOf(context).bottom + 96 : null,
    child: Center(
      child: FilledButton.icon(
        onPressed: _openLinkedPost,
        style: FilledButton.styleFrom(
          backgroundColor: Colors.white,
          foregroundColor: Colors.black,
        ),
        icon: _opening
            ? const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.open_in_new, size: 16),
        label: Text(
          context.l10n.viewPost,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ),
  );

  Widget _buildActive(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) =>
        _buildStory(context, constraints.biggest),
  );

  Widget _buildStory(BuildContext context, Size size) {
    final story = _story;
    final item = story.media.first;
    final top = MediaQuery.paddingOf(context).top;
    final card = _cardRect(story.link, item, size);
    final expired = _expired(story);
    final covered = story.isSensitive && !_revealed;
    final canReply =
        !expired &&
        !_isOwn &&
        ref.watch(authProvider.select((a) => a.signer.canEncrypt));
    final bottom = MediaQuery.paddingOf(context).bottom;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (d) {
        final width = MediaQuery.sizeOf(context).width;
        // The preview opens its post; the left edge still goes back.
        if (!covered &&
            !expired &&
            card != null &&
            card.contains(d.localPosition) &&
            d.localPosition.dx > width * 0.18) {
          _openLinkedPost();
        } else if (d.globalPosition.dx < width / 3) {
          _previous();
        } else {
          _next();
        }
      },
      onLongPressStart: (_) => _setPaused(true),
      onLongPressEnd: (_) => _setPaused(false),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (!expired && covered)
            Center(
              child: SensitiveCover(
                reason: story.sensitiveReason,
                onReveal: _revealStory,
              ),
            )
          else if (!expired && item.isVideo)
            _video != null && _video!.value.isInitialized
                ? FittedBox(
                    fit: BoxFit.contain,
                    child: SizedBox(
                      width: _video!.value.size.width,
                      height: _video!.value.size.height,
                      child: VideoPlayer(_video!),
                    ),
                  )
                : Stack(
                    fit: StackFit.expand,
                    children: [
                      VideoPoster(item: item),
                      const Center(child: CircularProgressIndicator()),
                    ],
                  )
          else if (!expired) ...[
            NostrImage(
              key: ValueKey('story-${story.id}'),
              item: item,
              postId: story.id,
              fit: BoxFit.contain,
              onSize: (_) => _pictureShown(story.id, _generation),
              onFailed: () => _mediaFailed(story.id, _generation),
            ),
            if (!_playback.isReady && !_playback.hasFailed)
              const IgnorePointer(
                child: Center(child: CircularProgressIndicator()),
              ),
          ],
          // Texts laid over the picture; their hashtags can be tapped.
          if (!expired && !covered)
            Positioned.fill(
              child: StoryOverlayLayer(
                texts: story.overlays,
                mediaAspect: item.aspectRatio,
                onHashtagTap: _openHashtag,
              ),
            ),
          // A fade keeps the header readable over bright media.
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: top + 96,
            child: const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x73000000), Color(0x00000000)],
                  ),
                ),
              ),
            ),
          ),
          // Progress bars.
          Positioned(
            top: top + 8,
            left: 8,
            right: 8,
            child: Row(
              children: [
                for (var i = 0; i < _group.stories.length; i++)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: LinearProgressIndicator(
                        value: i < _storyIndex
                            ? 1
                            : i == _storyIndex
                            ? _playback.progress
                            : 0,
                        backgroundColor: Colors.white24,
                        valueColor: const AlwaysStoppedAnimation(Colors.white),
                        minHeight: 2.5,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          // Header: creator, share, close.
          Positioned(
            top: top + 20,
            left: 12,
            right: 4,
            child: Row(
              children: [
                // Who posted it: a tap opens their profile.
                Expanded(
                  flex: 2,
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Semantics(
                      button: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _openAuthor,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ProfileAvatar(
                              pubkey: _group.author,
                              radius: 16,
                              tappable: false,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  AuthorName(
                                    pubkey: _group.author,
                                    tappable: false,
                                    style: _captionStyle.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  PostTime(
                                    createdAt: story.createdAt,
                                    style: _captionStyle.copyWith(fontSize: 12),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (_isOwn) ...[
                  Consumer(
                    builder: (context, ref, _) {
                      final viewers = ref.watch(
                        storyViewsProvider.select((s) => s.of(story.id)),
                      );
                      final extraLikes = ref.watch(
                        dmProvider.select((s) {
                          final seen = {for (final v in viewers) v.pubkey};
                          return s
                              .storyLikers(story.id)
                              .keys
                              .where((k) => !seen.contains(k))
                              .length;
                        }),
                      );
                      final count = viewers.length + extraLikes;
                      return TextButton.icon(
                        onPressed: _showViewers,
                        icon: const Icon(
                          Icons.visibility_outlined,
                          color: Colors.white,
                          size: 20,
                        ),
                        label: Text(
                          '$count',
                          style: const TextStyle(color: Colors.white),
                        ),
                      );
                    },
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline, color: Colors.white),
                    tooltip: context.l10n.deletePost,
                    onPressed: _deleteStory,
                  ),
                ],
                if (story.isPrivate)
                  // Gives way on a narrow screen, where your own story also
                  // has the viewers and the delete button in this bar.
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Chip(
                        avatar: const Icon(
                          Icons.star,
                          size: 16,
                          color: Colors.white,
                        ),
                        label: Text(
                          context.l10n.closeFriends,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                        backgroundColor: closeFriendsGreen,
                        visualDensity: VisualDensity.compact,
                        side: BorderSide.none,
                      ),
                    ),
                  )
                else
                  IconButton(
                    icon: const Icon(Icons.send_outlined, color: Colors.white),
                    tooltip: context.l10n.sendInMessage,
                    onPressed: _sendToFriends,
                  ),
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.white),
                  tooltip: context.l10n.close,
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          if (!expired && !covered && story.caption.isNotEmpty)
            Positioned(
              left: 16,
              right: 16,
              bottom: bottom + (canReply ? 72 : 24),
              child: HashtagText(
                clipForDisplay(story.caption),
                style: _captionStyle,
                tagStyle: _captionStyle.copyWith(
                  fontWeight: FontWeight.w800,
                  decoration: TextDecoration.underline,
                ),
                onHashtagTap: _openHashtag,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          if (!expired && !covered && story.link != null) _viewPost(card),
          if (!expired)
            MoonBurst(
              key: ValueKey('burst-${story.id}'),
              trigger: _likeBurst,
              size: 112,
            ),
          if (canReply)
            Positioned(
              left: 16,
              right: 12,
              bottom: bottom + 12,
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _reply,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        backgroundColor: Colors.black54,
                        side: const BorderSide(color: Colors.white70),
                      ),
                      icon: const Icon(Icons.reply),
                      label: Text(
                        context.l10n.replyToStory,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Consumer(
                    builder: (context, ref, _) {
                      final liked = ref.watch(
                        dmProvider.select((s) => s.hasLikedStory(story.id)),
                      );
                      return IconButton(
                        onPressed: () => _likeStory(liked),
                        tooltip: liked
                            ? context.l10n.storyLiked
                            : context.l10n.likeStory,
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black54,
                          side: BorderSide(
                            color: liked
                                ? const Color(0xFFFFC85A).withValues(alpha: 0.7)
                                : Colors.white70,
                          ),
                        ),
                        icon: MoonLikeIcon(liked: liked, size: 26),
                      );
                    },
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
