import 'package:aves/bird_companion/core/widgets/navigation_guard.dart';
import 'dart:async';

import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/app/theme/app_spacing.dart';
import 'package:aves/bird_companion/core/media/media_asset_coordinator.dart';
import 'package:aves/bird_companion/core/media/media_asset_models.dart';
import 'package:aves/bird_companion/core/media/media_asset_service.dart';
import 'package:aves/bird_companion/core/media/progressive_photo_image.dart';
import 'package:aves/bird_companion/core/models/photo_models.dart';
import 'package:aves/bird_companion/core/presentation/user_facing_text.dart';
import 'package:aves/bird_companion/core/models/review_models.dart';
import 'package:aves/bird_companion/core/models/tag_input.dart';
import 'package:aves/bird_companion/core/widgets/bird_navigation.dart';
import 'package:aves/bird_companion/core/widgets/natural_backdrop.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:aves/bird_companion/core/files/media_cache_identity.dart';
import 'package:flutter/material.dart';

class ReviewEditResult {
  const ReviewEditResult({required this.keepState, this.speciesId, required this.species, required this.score, required this.tags});
  final KeepState keepState;
  final String? speciesId;
  final String species;
  final String score;
  final String tags;
}

class ReviewEditPage extends StatefulWidget {
  const ReviewEditPage({
    super.key,
    required this.keepState,
    required this.species,
    required this.score,
    required this.tags,
    this.initialCandidates = const [],
    this.previewUri,
    this.photo,
    this.mediaAssetLoader,
    this.mediaAssetCoordinator,
    this.deviceNamespace,
    this.allowNetworkFallback = true,
  });

  final KeepState keepState;
  final String species;
  final String score;
  final String tags;
  final List<SpeciesCandidate> initialCandidates;
  final Uri? previewUri;
  final PhotoSummary? photo;
  final MediaAssetLoader? mediaAssetLoader;
  final MediaAssetCoordinator? mediaAssetCoordinator;
  final String? deviceNamespace;
  final bool allowNetworkFallback;

  @override
  State<ReviewEditPage> createState() => _ReviewEditPageState();
}

class _ReviewEditPageState extends State<ReviewEditPage> {
  late final KeepState _keep = widget.keepState;
  late final _species = TextEditingController(text: widget.species);
  late final _score = TextEditingController(text: widget.score);
  late final _tags = TextEditingController(text: widget.tags);
  late List<SpeciesCandidate> _candidates = widget.initialCandidates;
  String? _speciesId;
  Timer? _searchDebounce;
  bool _searching = false;
  String? _searchMessage;

  @override
  void initState() {
    super.initState();
    _speciesId = _candidateForName(widget.species)?.speciesId;
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _species.dispose();
    _score.dispose();
    _tags.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.paper,
    appBar: BirdSecondaryAppBar(title: '修改识别结果'),
    body: NaturalBackdrop(
      dense: true,
      child: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(AppSpacing.ml, AppSpacing.md, AppSpacing.ml, AppSpacing.xxl),
          children: [
            TextField(
              controller: _species,
              onChanged: (value) {
                if (_candidateForName(value)?.speciesId != _speciesId) _speciesId = null;
                _scheduleSearch(value);
              },
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search_rounded),
                hintText: '输入鸟名，或从下面选',
                suffixIcon: _searching ? const Padding(padding: EdgeInsets.all(14), child: CircularProgressIndicator(strokeWidth: 2)) : null,
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            _CurrentResultCard(
              uri: widget.previewUri ?? widget.photo?.preview.previewUri,
              photo: widget.photo,
              mediaAssetLoader: widget.mediaAssetLoader,
              mediaAssetCoordinator: widget.mediaAssetCoordinator,
              deviceNamespace: widget.deviceNamespace,
              allowNetworkFallback: widget.allowNetworkFallback,
              manualSpecies: widget.species.trim(),
              aiCandidate: widget.photo?.recognition?.isOriginalVerified == false
                  ? null
                  : widget.initialCandidates.where((item) => item.name.trim().isNotEmpty).firstOrNull,
              draft: _species.text.trim(),
            ),
            const SizedBox(height: AppSpacing.lg),
            Text('可能的鸟种', style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: AppColors.brandDark)),
            const SizedBox(height: AppSpacing.sm),
            if (_searchMessage != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Text(_searchMessage!, style: const TextStyle(color: AppColors.inkMuted)),
              )
            else if (_candidates.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Text('系统没有找到相似鸟种，你可以直接输入名称。', style: TextStyle(color: AppColors.inkMuted)),
              )
            else
              Card(
                child: Column(
                  children: [
                    for (var index = 0; index < _candidates.length; index++) ...[
                      _CandidateTile(
                        candidate: _candidates[index],
                        rank: index,
                        selected: _species.text.trim() == _candidates[index].name,
                        onTap: () => setState(() {
                          _species.text = _candidates[index].name;
                          _speciesId = _candidates[index].speciesId;
                        }),
                      ),
                      if (index != _candidates.length - 1) const Divider(height: 1, indent: 20, endIndent: 20),
                    ],
                  ],
                ),
              ),
            if (_candidates.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.xs),
              // 说清"自己选的名字意味着什么"，别让用户以为那是 AI 的确认（06 文件 §3）。
              const Text(
                '你自己选的名字，不带 AI 的把握程度，会覆盖原来的建议。',
                style: TextStyle(fontSize: 13, height: 1.45, color: AppColors.inkMuted),
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            Text('人工标签', style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: AppColors.brandDark)),
            const SizedBox(height: AppSpacing.sm),
            Wrap(
              spacing: AppSpacing.xs,
              runSpacing: AppSpacing.xs,
              children: [
                for (final tag in _tagValues)
                  InputChip(
                    avatar: const Icon(Icons.eco_outlined, size: 17),
                    label: Text(tag),
                    onDeleted: () => _removeTag(tag),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.add_circle_outline_rounded, size: 18),
                  label: const Text('添加标签'),
                  side: const BorderSide(color: AppColors.outlineStrong, style: BorderStyle.solid),
                  onPressed: _addTag,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            SizedBox(
              height: AppSpacing.largeButtonHeight,
              child: FilledButton.icon(onPressed: _save, icon: const Icon(Icons.save_outlined), label: const Text('保存修改')),
            ),
            const SizedBox(height: AppSpacing.sm),
            SizedBox(
              height: AppSpacing.buttonHeight,
              child: OutlinedButton.icon(
                key: const Key('review-edit-keep-pending'),
                onPressed: _saveAsPending,
                icon: const Icon(Icons.schedule_rounded),
                label: const Text('先放着，以后再定'),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  SpeciesCandidate? _candidateForName(String value) {
    for (final candidate in _candidates) {
      if (candidate.name == value.trim()) return candidate;
    }
    return null;
  }

  void _scheduleSearch(String value) {
    setState(() {});
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 350), () => _search(value));
  }

  Future<void> _search(String value) async {
    final query = value.trim();
    if (query.isEmpty) {
      setState(() {
        _candidates = widget.initialCandidates;
        _searchMessage = null;
      });
      return;
    }
    setState(() {
      _searching = true;
      _searchMessage = null;
    });
    try {
      final results = await BirdCompanionScope.of(context).photoRepository.searchSpecies(query);
      if (!mounted || _species.text.trim() != query) return;
      setState(() {
        _searching = false;
        _candidates = results;
        _searchMessage = results.isEmpty ? '没有找到匹配鸟种，可继续使用手动输入的名称。' : null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searchMessage = '暂时无法搜索鸟种，可选择原候选或手动输入。';
      });
    }
  }

  void _save() => Navigator.of(context).pop(
    ReviewEditResult(
      keepState: _keep,
      speciesId: _speciesId,
      species: _species.text.trim(),
      score: _score.text.trim(),
      tags: _tags.text.trim(),
    ),
  );

  /// 「先放着，以后再定」：不确定是合法答案（对应 06 文件 §2 的 23 稿）。
  /// 照片进入"还没定"队列，已经填的标签和评分照样保留。
  void _saveAsPending() => Navigator.of(context).pop(
    ReviewEditResult(
      keepState: KeepState.pending,
      speciesId: _speciesId,
      species: _species.text.trim(),
      score: _score.text.trim(),
      tags: _tags.text.trim(),
    ),
  );

  List<String> get _tagValues => parseUserTags(_tags.text);

  void _removeTag(String value) => setState(() => _tags.text = _tagValues.where((tag) => tag != value).join(', '));

  Future<void> _addTag() async {
    var draft = '';
    final value = await guardBirdNavigation(
      context,
      () => showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('添加标签'),
          content: TextField(
            autofocus: true,
            decoration: const InputDecoration(hintText: '例如：湿地'),
            onChanged: (value) => draft = value,
            onSubmitted: (value) => Navigator.pop(dialogContext, value.trim()),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, draft.trim()), child: const Text('添加')),
          ],
        ),
      ),
    );
    if (value == null || value.isEmpty || !mounted) return;
    setState(() => _tags.text = normalizeUserTags([..._tagValues, ...parseUserTags(value)]).join(', '));
  }
}

class _CurrentResultCard extends StatelessWidget {
  const _CurrentResultCard({
    required this.uri,
    required this.manualSpecies,
    required this.draft,
    this.photo,
    this.mediaAssetLoader,
    this.mediaAssetCoordinator,
    this.deviceNamespace,
    this.allowNetworkFallback = true,
    this.aiCandidate,
  });

  final Uri? uri;
  final String manualSpecies, draft;
  final PhotoSummary? photo;
  final MediaAssetLoader? mediaAssetLoader;
  final MediaAssetCoordinator? mediaAssetCoordinator;
  final String? deviceNamespace;
  final bool allowNetworkFallback;
  final SpeciesCandidate? aiCandidate;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(AppSpacing.radiusImage),
            child: SizedBox(
              width: 112,
              height: 112,
              child: photo == null && uri == null
                  ? const _EditPhotoPlaceholder()
                  : photo == null
                  ? CachedNetworkImage(
                      imageUrl: uri!.toString(),
                      cacheKey: mediaCacheIdentity(
                        uri: uri!,
                        mediaId: uri!.path,
                        variant: 'review-edit-preview',
                      ),
                      fit: BoxFit.cover,
                      placeholder: (_, _) => const _EditPhotoPlaceholder(),
                      errorWidget: (_, _, _) => const _EditPhotoPlaceholder(),
                    )
                  : ProgressivePhotoImage(
                      photo: photo!,
                      kind: MediaAssetKind.preview,
                      loader: mediaAssetLoader,
                      coordinator: mediaAssetCoordinator,
                      deviceNamespace: deviceNamespace,
                      allowNetworkFallback: allowNetworkFallback,
                      fallbackToThumbnail: true,
                      fit: BoxFit.cover,
                      cacheWidth: (112 * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(112, 512),
                      cacheHeight: (112 * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(112, 512),
                      legacyCacheVariant: 'review-edit-preview',
                      placeholderBuilder: (_) => const _EditPhotoPlaceholder(),
                    ),
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(manualSpecies.isNotEmpty ? '人工结果：$manualSpecies' : aiCandidate == null ? '暂无鸟种结果' : 'AI 原始结果：${aiCandidate!.name}',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: AppColors.brandDark)),
                if (manualSpecies.isEmpty && aiCandidate != null) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    'AI 认为${UserFacingText.confidenceBand(aiCandidate!.confidence)}是它',
                    style: const TextStyle(color: AppColors.inkMuted),
                  ),
                ],
                if (draft != manualSpecies) ...[
                  const SizedBox(height: AppSpacing.sm),
                  Text(draft.isNotEmpty ? '拟修改为：$draft' : '拟清除人工鸟种'),
                ],
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _EditPhotoPlaceholder extends StatelessWidget {
  const _EditPhotoPlaceholder();

  @override
  Widget build(BuildContext context) => const ColoredBox(
    color: AppColors.brandLight,
    child: Center(child: Icon(Icons.photo_outlined)),
  );
}

class _CandidateTile extends StatelessWidget {
  const _CandidateTile({required this.candidate, required this.rank, required this.selected, required this.onTap});

  final SpeciesCandidate candidate;
  final int rank;
  final bool selected;
  final VoidCallback onTap;

  /// 不给百分比，只给把握档：第一名说"很可能/可能/不确定"，后面的说"也可能"（06 文件 §3）。
  String get _band => rank == 0
      ? UserFacingText.confidenceBand(candidate.confidence)
      : candidate.confidence >= .3
      ? '也可能'
      : '可能性更小';

  @override
  Widget build(BuildContext context) => ListTile(
    minVerticalPadding: AppSpacing.sm,
    leading: Icon(selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded, color: AppColors.brand),
    title: Text(candidate.name),
    subtitle: Text(
      '${candidate.latinName?.isNotEmpty == true ? '${candidate.latinName}\n' : ''}$_band',
      style: TextStyle(color: selected ? AppColors.brand : AppColors.inkMuted, fontWeight: FontWeight.w700),
    ),
    onTap: onTap,
  );
}
