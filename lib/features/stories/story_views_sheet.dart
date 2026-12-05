import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/strings.dart';
import '../feed/widgets/moon_like.dart';
import '../feed/widgets/post_card.dart' show formatPostTime;
import '../messages/dm_controller.dart';
import '../profile/profile_widgets.dart';
import 'story_views.dart';

/// Who watched one of your stories, most recent first.
class StoryViewersSheet extends ConsumerWidget {
  final String storyId;
  const StoryViewersSheet({super.key, required this.storyId});

  static Future<void> show(BuildContext context, String storyId) =>
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => StoryViewersSheet(storyId: storyId),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final viewers = ref.watch(storyViewsProvider.select((s) => s.of(storyId)));
    final likers = ref.watch(dmProvider).storyLikers(storyId);
    final entries =
        <({String pubkey, int at, bool liked})>[
          for (final v in viewers)
            (pubkey: v.pubkey, at: v.at, liked: likers.containsKey(v.pubkey)),
          for (final e in likers.entries)
            if (!viewers.any((v) => v.pubkey == e.key))
              (pubkey: e.key, at: e.value, liked: true),
        ]..sort((a, b) {
          if (a.liked != b.liked) return a.liked ? -1 : 1;
          return b.at.compareTo(a.at);
        });
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.7,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              context.l10n.storySeenBy(entries.length),
              style: theme.textTheme.titleMedium,
            ),
          ),
          if (entries.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                context.l10n.storyViewsEmpty,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
            )
          else
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: entries.length,
                itemBuilder: (context, i) {
                  final entry = entries[i];
                  return ListTile(
                    leading: ProfileAvatar(pubkey: entry.pubkey),
                    title: AuthorName(pubkey: entry.pubkey),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (entry.liked) ...[
                          const MoonLikeIcon(liked: true, size: 18),
                          const SizedBox(width: 8),
                        ],
                        Text(
                          formatPostTime(entry.at),
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Text(
              context.l10n.storyViewsHint,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.outline,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
