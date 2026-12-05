import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/nostr/models/media_event.dart';
import '../../core/nostr/nip19.dart';
import '../../l10n/strings.dart';
import '../feed/widgets/inline_video.dart';
import '../feed/widgets/moon_like.dart';
import '../feed/widgets/nostr_image.dart';
import '../feed/widgets/post_card.dart';
import '../../core/platform/secure_window.dart';
import '../../core/text/clip.dart';
import '../profile/profile_widgets.dart';
import '../stories/stories_controller.dart';
import '../stories/story_viewer.dart';
import 'dm_controller.dart';
import 'inbox_screen.dart';
import 'share_utils.dart';

/// One private conversation (NIP-17).
class ChatScreen extends ConsumerStatefulWidget {
  final String peer;
  final MediaPost? replyingTo;
  const ChatScreen({super.key, required this.peer, this.replyingTo});

  static Future<void> open(
    BuildContext context,
    String peer, {
    MediaPost? replyingTo,
  }) => Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => ChatScreen(peer: peer, replyingTo: replyingTo),
    ),
  );

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  final _controller = TextEditingController();
  bool _sending = false;
  late MediaPost? _replyingTo = widget.replyingTo;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _controller.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await ref
          .read(dmProvider.notifier)
          .send(widget.peer, text, story: _replyingTo);
      if (mounted) {
        _controller.clear();
        _replyingTo = null;
      }
    } on DmException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final conv = ref.watch(
      dmProvider.select((s) => s.conversations[widget.peer]),
    );
    final messages = conv?.messages.reversed.toList() ?? const <DmMessage>[];
    // Opening (or receiving into) a conversation marks it as read.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(dmProvider.notifier).markRead(widget.peer);
    });

    return SecureScreen(
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          title: GestureDetector(
            onTap: () => openProfile(context, widget.peer),
            child: Row(
              children: [
                ProfileAvatar(pubkey: widget.peer, radius: 16, tappable: false),
                const SizedBox(width: 10),
                Flexible(
                  child: AuthorName(
                    pubkey: widget.peer,
                    tappable: false,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
              ],
            ),
          ),
        ),
        body: Column(
          children: [
            Expanded(
              child: messages.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Text(
                          context.l10n.chatEmptyHint,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.outline,
                          ),
                        ),
                      ),
                    )
                  : ListView.builder(
                      reverse: true,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      itemCount: messages.length,
                      itemBuilder: (context, i) =>
                          _Bubble(message: messages[i]),
                    ),
            ),
            if (_replyingTo != null)
              ListTile(
                leading: const Icon(Icons.auto_stories_outlined),
                title: Text(context.l10n.replyToStory),
                subtitle:
                    _replyingTo!.isSensitive || _replyingTo!.caption.isEmpty
                    ? null
                    : Text(
                        clipForDisplay(_replyingTo!.caption),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                trailing: IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: context.l10n.close,
                  onPressed: _sending
                      ? null
                      : () => setState(() => _replyingTo = null),
                ),
              ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 8, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _controller,
                        autofocus: widget.replyingTo != null,
                        readOnly: _sending,
                        minLines: 1,
                        maxLines: 5,
                        // What is said in private is not for the keyboard to
                        // learn from.
                        enableIMEPersonalizedLearning: false,
                        textCapitalization: TextCapitalization.sentences,
                        decoration: InputDecoration(
                          hintText: context.l10n.messageHint,
                          filled: true,
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(22),
                            borderSide: BorderSide.none,
                          ),
                        ),
                        onSubmitted: (_) => _send(),
                      ),
                    ),
                    const SizedBox(width: 6),
                    IconButton.filled(
                      onPressed: _sending ? null : _send,
                      icon: const Icon(Icons.send),
                      tooltip: context.l10n.send,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  final DmMessage message;
  const _Bubble({required this.message});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mine = message.fromMe;
    final refMatch = Nip19.eventRefPattern.firstMatch(message.text);
    final text = refMatch == null
        ? message.text
        : message.text.replaceRange(refMatch.start, refMatch.end, '').trim();
    final bg = mine
        ? theme.colorScheme.primary
        : theme.colorScheme.surfaceContainerHighest;
    final fg = mine ? theme.colorScheme.onPrimary : theme.colorScheme.onSurface;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.78,
        ),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (message.storyLike) ...[
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const MoonLikeIcon(liked: true, size: 16),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        mine
                            ? context.l10n.youLikedStory
                            : context.l10n.likedYourStory,
                        style: TextStyle(
                          color: fg,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
              ],
              if (refMatch != null) ...[
                if (message.storyLike)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        SharedPostPreview(
                          reference: refMatch.group(0)!,
                          privateStory: message.privateStoryQuote,
                        ),
                        Positioned(
                          right: 10,
                          bottom: -10,
                          child: Container(
                            padding: const EdgeInsets.all(5),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.surface,
                              shape: BoxShape.circle,
                              boxShadow: const [
                                BoxShadow(
                                  color: Colors.black38,
                                  blurRadius: 6,
                                  offset: Offset(0, 2),
                                ),
                              ],
                            ),
                            child: const MoonLikeIcon(liked: true, size: 22),
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  SharedPostPreview(
                    reference: refMatch.group(0)!,
                    privateStory: message.privateStoryQuote,
                  ),
                if (!message.storyLike && text.isNotEmpty)
                  const SizedBox(height: 6),
              ],
              if (!message.storyLike && text.isNotEmpty)
                SelectableText(
                  clipForDisplay(text),
                  style: TextStyle(color: fg),
                ),
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    formatChatTime(message.createdAt),
                    style: TextStyle(
                      color: fg.withValues(alpha: 0.7),
                      fontSize: 10,
                    ),
                  ),
                  if (mine && message.status == DmStatus.pending) ...[
                    const SizedBox(width: 4),
                    Icon(
                      Icons.schedule,
                      size: 11,
                      color: fg.withValues(alpha: 0.7),
                    ),
                  ],
                  if (mine && message.status == DmStatus.failed) ...[
                    const SizedBox(width: 4),
                    Icon(
                      Icons.error_outline,
                      size: 12,
                      color: theme.colorScheme.error,
                    ),
                    Text(
                      context.l10n.notSentSuffix,
                      style: TextStyle(
                        color: theme.colorScheme.error,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact card for a post/reel/story shared inside a message.
class SharedPostPreview extends ConsumerWidget {
  final String reference;
  final bool privateStory;
  const SharedPostPreview({
    super.key,
    required this.reference,
    this.privateStory = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final async = privateStory
        ? AsyncData(ref.watch(privateStoryQuoteProvider(reference)))
        : ref.watch(sharedPostProvider(reference));
    return async.when(
      loading: () => _frame(
        context,
        const Center(child: CircularProgressIndicator(strokeWidth: 2)),
      ),
      error: (_, _) => _unavailable(theme),
      data: (post) {
        if (post == null) return _unavailable(theme);
        final item = post.media.first;
        final isStory = post.isStory;
        return GestureDetector(
          onTap: () {
            if (!post.isStory) {
              PostScreen.open(context, post);
            } else {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => StoryViewerScreen(
                    groups: [
                      StoryGroup(author: post.author, stories: [post]),
                    ],
                  ),
                ),
              );
            }
          },
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: SizedBox(
              width: 200,
              height: 240,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  post.isSensitive
                      ? const SensitiveMediaPlaceholder()
                      : item.isVideo
                      ? _VideoThumb(post: post)
                      : NostrImage(
                          item: item,
                          postId: post.id,
                          preferThumbnail: true,
                        ),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.black54,
                          Colors.transparent,
                          Colors.black54,
                        ],
                        stops: [0, 0.4, 1],
                      ),
                    ),
                  ),
                  Positioned(
                    left: 8,
                    top: 8,
                    right: 8,
                    child: Row(
                      children: [
                        ProfileAvatar(
                          pubkey: post.author,
                          radius: 11,
                          tappable: false,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: AuthorName(
                            pubkey: post.author,
                            tappable: false,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Icon(
                          isStory
                              ? Icons.auto_stories
                              : post.isReel
                              ? Icons.play_circle_outline
                              : post.isVideo
                              ? Icons.videocam_outlined
                              : Icons.photo_outlined,
                          color: Colors.white,
                          size: 16,
                        ),
                      ],
                    ),
                  ),
                  if (!post.isSensitive && post.caption.isNotEmpty)
                    Positioned(
                      left: 8,
                      right: 8,
                      bottom: 8,
                      child: Text(
                        post.caption,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _frame(BuildContext context, Widget child) => Container(
    width: 200,
    height: 120,
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );

  Widget _unavailable(ThemeData theme) => Container(
    width: 200,
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: theme.colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Row(
      children: [
        Icon(Icons.hide_image_outlined, color: theme.colorScheme.outline),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            AppStrings.current.contentUnavailable,
            style: theme.textTheme.bodySmall,
          ),
        ),
      ],
    ),
  );
}

class _VideoThumb extends StatelessWidget {
  final MediaPost post;
  const _VideoThumb({required this.post});

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        VideoPoster(item: post.media.first, postId: post.id),
        const Center(
          child: Icon(Icons.play_circle_fill, color: Colors.white70, size: 44),
        ),
      ],
    );
  }
}
