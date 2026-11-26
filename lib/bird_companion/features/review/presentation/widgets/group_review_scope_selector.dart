import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:flutter/material.dart';

class GroupReviewScopeSelector extends StatelessWidget {
  const GroupReviewScopeSelector({
    super.key,
    required this.applyToWholeGroup,
    required this.memberCount,
    required this.onChanged,
  });

  final bool applyToWholeGroup;
  final int memberCount;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      const Text(
        '操作范围',
        style: TextStyle(
          color: AppColors.brandDark,
          fontWeight: FontWeight.w800,
        ),
      ),
      const SizedBox(width: 12),
      Flexible(
        child: SegmentedButton<bool>(
          key: const Key('group-review-action-scope'),
          showSelectedIcon: false,
          style: SegmentedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
          ),
          segments: [
            const ButtonSegment<bool>(
              value: false,
              label: Text('当前照片', maxLines: 1),
            ),
            ButtonSegment<bool>(
              value: true,
              label: Text('整组 $memberCount 张', maxLines: 1),
            ),
          ],
          selected: {applyToWholeGroup},
          onSelectionChanged: onChanged == null ? null : (values) => onChanged!(values.first),
        ),
      ),
    ],
  );
}
