import 'package:aves/bird_companion/core/widgets/navigation_guard.dart';
import 'dart:async';

import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/bird_route_args.dart';
import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/core/models/photo_models.dart' show ClarityState, SpeciesCandidate;
import 'package:aves/bird_companion/core/models/review_models.dart';
import 'package:aves/bird_companion/core/models/tag_input.dart';
import 'package:aves/bird_companion/core/errors/user_message_mapper.dart';
import 'package:aves/bird_companion/core/presentation/user_facing_text.dart';
import 'package:aves/bird_companion/core/widgets/bird_navigation.dart';
import 'package:aves/bird_companion/core/widgets/error_notice.dart';
import 'package:aves/bird_companion/core/widgets/natural_backdrop.dart';
import 'package:aves/bird_companion/core/widgets/bird_feedback.dart';
import 'package:aves/bird_companion/features/gallery/domain/photo_query.dart';
import 'package:aves/bird_companion/features/review/domain/review_repository.dart';
import 'package:aves/bird_companion/features/review/domain/review_checkpoint.dart';
import 'package:aves/bird_companion/features/review/presentation/photo_detail_cubit.dart';
import 'package:aves/bird_companion/features/review/presentation/review_media_context.dart';
import 'package:aves/bird_companion/features/review/presentation/review_edit_page.dart';
import 'package:aves/bird_companion/features/review/presentation/version_history_page.dart';
import 'package:aves/bird_companion/features/review/presentation/widgets/exif_panel.dart';
import 'package:aves/bird_companion/features/review/presentation/widgets/rating_reason_panel.dart';
import 'package:aves/bird_companion/features/review/presentation/widgets/recognition_panel.dart';
import 'package:aves/bird_companion/features/review/presentation/widgets/review_conflict_banner.dart';
import 'package:aves/bird_companion/features/review/presentation/widgets/subject_overlay_view.dart';
import 'package:aves/bird_companion/features/review/presentation/widgets/tag_editor_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

class PhotoDetailPage extends StatelessWidget {
  const PhotoDetailPage({
    super.key,
    required this.fileId,
    this.displayIndex,
    this.totalCount,
    this.sequence = const [],
    this.hasMoreSequence = false,
    this.loadMoreSequence,
    this.reviewContext,
  });
  final String fileId;
  final int? displayIndex;
  final int? totalCount;
  final List<String> sequence;
  final bool hasMoreSequence;
  final PhotoSequenceLoader? loadMoreSequence;
  final ReviewContext? reviewContext;

  @override
  Widget build(BuildContext context) {
    final dependencies = BirdCompanionScope.of(context);
    final preferences = dependencies.settingsStore.read();
    final media = resolveReviewMediaContext(dependencies);
    return BlocProvider(
      create: (_) => PhotoDetailCubit(
        dependencies.reviewRepository,
        dependencies.refreshCoordinator,
        dependencies.dataChangeBus,
        reviewContext?.batchId,
      )..load(fileId),
      child: _View(
        fileId: fileId,
        displayIndex: displayIndex,
        totalCount: totalCount,
        sequence: sequence,
        hasMoreSequence: hasMoreSequence,
        loadMoreSequence: loadMoreSequence,
        reviewContext: reviewContext,
        initialShowSubjects: preferences.showSubjectBox,
        autoAdvance: preferences.autoAdvance,
        media: media,
      ),
    );
  }
}

class _View extends StatefulWidget {
  const _View({
    required this.fileId,
    this.displayIndex,
    this.totalCount,
    required this.sequence,
    required this.hasMoreSequence,
    required this.initialShowSubjects,
    required this.autoAdvance,
    required this.media,
    this.loadMoreSequence,
    this.reviewContext,
  });
  final String fileId;
  final int? displayIndex;
  final int? totalCount;
  final List<String> sequence;
  final bool hasMoreSequence;
  final bool initialShowSubjects;
  final bool autoAdvance;
  final ReviewMediaContext media;
  final PhotoSequenceLoader? loadMoreSequence;
  final ReviewContext? reviewContext;

  @override
  State<_View> createState() => _ViewState();
}

class _ViewState extends State<_View> {
  KeepState _keep = KeepState.pending;
  String? _speciesId;
  final _species = TextEditingController();
  final _score = TextEditingController();
  List<String> _userTags = const [];
  ReviewDetail? _appliedDetail;
  late bool _showSubjects;
  late int _currentIndex;
  late List<String> _loadedSequence;
  late bool _hasMoreSequence;
  var _loadingMoreSequence = false;

  List<String> get _sequence => _loadedSequence;

  String get _currentFileId => _sequence.isEmpty ? widget.fileId : _sequence[_currentIndex.clamp(0, _sequence.length - 1)];

  int? get _currentDisplayIndex => _sequence.isEmpty ? widget.displayIndex : _currentIndex + 1;

  @override
  void initState() {
    super.initState();
    _loadedSequence = List<String>.from(
      widget.reviewContext?.photoIds.isNotEmpty == true ? widget.reviewContext!.photoIds : widget.sequence,
    );
    _hasMoreSequence = widget.hasMoreSequence;
    _showSubjects = widget.initialShowSubjects;
    final contextIndex = widget.reviewContext?.safeCurrentIndex;
    final sequenceIndex = _sequence.indexOf(widget.fileId);
    _currentIndex = contextIndex ?? (sequenceIndex < 0 ? 0 : sequenceIndex);
  }

  @override
  void dispose() {
    _species.dispose();
    _score.dispose();
    super.dispose();
  }

  void _applyExisting(ReviewDetail detail) {
    if (identical(_appliedDetail, detail)) return;
    final decision = detail.decision;
    _keep = decision?.keepState ?? KeepState.pending;
    _speciesId = decision?.userSpeciesId;
    _species.text = decision?.userSpecies ?? '';
    _score.text = decision?.userScore?.toString() ?? '';
    _userTags = detail.userTags;
    _appliedDetail = detail;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.paper,
    appBar: BirdSecondaryAppBar(
      title: _currentDisplayIndex == null ? _currentFileId : '$_currentDisplayIndex / ${widget.totalCount ?? _sequence.length}',
      trailing: [
        BlocBuilder<PhotoDetailCubit, PhotoDetailState>(
          builder: (context, state) => PopupMenuButton<String>(
            tooltip: '更多操作',
            icon: const Icon(Icons.more_horiz_rounded),
            position: PopupMenuPosition.under,
            offset: const Offset(-8, 8),
            elevation: 8,
            color: AppColors.paperStrong,
            surfaceTintColor: Colors.transparent,
            constraints: const BoxConstraints.tightFor(width: 260),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: const BorderSide(color: AppColors.outline),
            ),
            onSelected: (value) => _handleMenu(context, state, value),
            itemBuilder: (_) => [
              if (_previousId != null)
                const PopupMenuItem(
                  value: 'previous',
                  height: 52,
                  child: _DetailMenuItem(icon: Icons.chevron_left_rounded, label: '上一张'),
                ),
              if (_nextId != null || _hasMoreSequence)
                const PopupMenuItem(
                  value: 'next',
                  height: 52,
                  child: _DetailMenuItem(icon: Icons.chevron_right_rounded, label: '下一张'),
                ),
              const PopupMenuItem(
                value: 'featured',
                height: 52,
                child: _DetailMenuItem(icon: Icons.star_outline_rounded, label: '设为精选'),
              ),
              const PopupMenuItem(
                value: 'pending',
                height: 52,
                child: _DetailMenuItem(icon: Icons.help_outline_rounded, label: '设为未标记'),
              ),
              const PopupMenuItem(
                value: 'history',
                height: 52,
                child: _DetailMenuItem(icon: Icons.history_rounded, label: '修改记录'),
              ),
              if (state.canUndo)
                const PopupMenuItem(
                  value: 'undo',
                  height: 52,
                  child: _DetailMenuItem(icon: Icons.undo_rounded, label: '撤销最近修改'),
                ),
            ],
          ),
        ),
      ],
    ),
    body: BlocConsumer<PhotoDetailCubit, PhotoDetailState>(
      listenWhen: (previous, current) => previous.message != current.message,
      listener: (context, state) {
        if (state.message != null) {
          if (state.detail == null || state.messageIsError) {
            BirdFeedback.error(context, state.message!);
          } else {
            BirdFeedback.success(context, state.message!);
          }
        }
      },
      builder: (context, state) {
        final detail = state.detail;
        if (detail == null) {
          if (state.loading) return const Center(child: CircularProgressIndicator());
          final error = state.error;
          final message = error == null ? const UserMessage(title: '照片详情暂不可用', message: '请稍后重试。', actionLabel: '重试') : UserMessageMapper.fromError(error);
          return Center(
            child: ErrorNotice(
              title: message.title,
              message: message.message,
              actionLabel: message.actionLabel ?? '重试',
              onRetry: () => context.read<PhotoDetailCubit>().load(_currentFileId),
            ),
          );
        }
        _applyExisting(detail);
        return NaturalBackdrop(
          dense: true,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: [
              if (state.conflict) ...[
                ReviewConflictBanner(
                  saving: state.saving,
                  onUseRemote: () => context.read<PhotoDetailCubit>().useRemote(_currentFileId),
                  onKeepDraft: context.read<PhotoDetailCubit>().keepLocal,
                ),
                const SizedBox(height: 12),
              ],
              SubjectOverlayView(
                photo: detail.photo,
                subjects: _showSubjects ? detail.photo.subjects : const [],
                onPrevious: _previousId == null ? null : () => _goPrevious(context),
                onNext: _nextId == null && !_hasMoreSequence ? null : () => _goNext(context),
                navigationEnabled: !state.loading && !state.saving && !_loadingMoreSequence,
                mediaAssetLoader: widget.media.loader,
                mediaAssetCoordinator: widget.media.coordinator,
                deviceNamespace: widget.media.deviceNamespace,
                allowNetworkFallback: widget.media.allowNetworkFallback,
              ),
              const SizedBox(height: 12),
              _RecognitionSummary(
                detail: detail,
                species: _species.text,
                onEdit: () => _openEditor(context, detail),
              ),
              const SizedBox(height: 12),
              _QuickActions(
                saving: state.saving,
                keepState: _keep,
                onDiscard: () => _save(context, detail, KeepState.discard),
                onTags: () => _editTags(context, detail),
                onKeep: () => _save(context, detail, KeepState.keep),
              ),
              const SizedBox(height: 12),
              Card(
                child: Column(
                  children: [
                    ExpansionTile(
                      leading: const Icon(Icons.bar_chart_rounded, color: AppColors.brand),
                      title: const Text(
                        '详细指标',
                        style: TextStyle(fontWeight: FontWeight.w800, color: AppColors.brandDark),
                      ),
                      childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      children: [
                        RecognitionPanel(
                          value: detail.photo.summary.recognition,
                          currentSpeciesId: _speciesId,
                          currentSpecies: _species.text,
                        ),
                        if (detail.decision?.userSpecies?.trim().isNotEmpty == true || detail.decision?.userSpeciesId?.isNotEmpty == true)
                          TextButton.icon(
                            key: const ValueKey('restore-ai-species'),
                            onPressed: state.saving || state.conflict ? null : () => context.read<PhotoDetailCubit>().restoreAiSpecies(),
                            icon: const Icon(Icons.restore),
                            label: const Text('恢复 AI 鸟种'),
                          ),
                        const SizedBox(height: 10),
                        RatingReasonPanel(
                          value: detail.photo.summary.rating,
                          currentScore: double.tryParse(_score.text),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('标出照片中的鸟'),
                          value: _showSubjects,
                          onChanged: (value) => setState(() => _showSubjects = value),
                        ),
                      ],
                    ),
                    const Divider(),
                    ExpansionTile(
                      leading: const Icon(Icons.info_outline_rounded, color: AppColors.brand),
                      title: const Text(
                        '更多信息',
                        style: TextStyle(fontWeight: FontWeight.w800, color: AppColors.brandDark),
                      ),
                      childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      children: [
                        ListTile(title: const Text('文件名'), trailing: Text(detail.photo.summary.filename)),
                        // 没有拍摄时间就整行不显示，别写「盒子未提供」——那是内部系统名（05 文件 §2-3）。
                        if (detail.photo.summary.capturedAt != null)
                          ListTile(title: const Text('拍摄时间'), trailing: Text(_formatCapturedAt(detail.photo.summary.capturedAt))),
                        ExifPanel(exif: detail.photo.exif),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: () => guardBirdNavigation(context, () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => VersionHistoryPage(items: detail.history)))),
                            icon: const Icon(Icons.history_rounded),
                            label: const Text('查看修改记录'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    ),
  );

  String? get _previousId {
    return _currentIndex > 0 && _sequence.isNotEmpty ? _sequence[_currentIndex - 1] : null;
  }

  String? get _nextId {
    return _sequence.isNotEmpty && _currentIndex + 1 < _sequence.length ? _sequence[_currentIndex + 1] : null;
  }

  void _handleMenu(BuildContext context, PhotoDetailState state, String value) {
    final detail = state.detail;
    if (detail == null || state.loading || state.saving || _loadingMoreSequence) return;
    if (value == 'undo') {
      context.read<PhotoDetailCubit>().undo();
      return;
    }
    if (value == 'history') {
      guardBirdNavigation(context, () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => VersionHistoryPage(items: detail.history))));
      return;
    }
    if (value == 'featured') {
      _save(context, detail, KeepState.featured);
      return;
    }
    if (value == 'pending') {
      _save(context, detail, KeepState.pending);
      return;
    }
    if (value == 'previous') {
      _goPrevious(context);
      return;
    }
    if (value == 'next') _goNext(context);
  }

  Future<void> _goPrevious(BuildContext context) async {
    final id = _previousId;
    if (id != null) await _openInPlace(context, id);
  }

  Future<void> _goNext(BuildContext context) async {
    final id = _nextId;
    if (id != null) {
      await _openInPlace(context, id);
      return;
    }
    await _loadNextPage(context);
  }

  Future<void> _openInPlace(BuildContext context, String id) async {
    final index = _sequence.indexOf(id);
    if (index < 0 || index == _currentIndex) return;
    setState(() {
      _currentIndex = index;
      _appliedDetail = null;
      _showSubjects = widget.initialShowSubjects;
    });
    _saveCheckpoint(context);
    await context.read<PhotoDetailCubit>().load(id);
  }

  void _saveCheckpoint(BuildContext context) {
    final base = widget.reviewContext;
    if (base == null || base.batchId.trim().isEmpty) return;
    final dependencies = BirdCompanionScope.of(context);
    final deviceId = dependencies.deviceSessionCubit.state.device?.id.trim();
    if (deviceId == null || deviceId.isEmpty) return;
    final currentContext = base.openPhotos(
      _sequence,
      initialIndex: _currentIndex,
    );
    final previous = dependencies.reviewCheckpointStore.read(
      deviceId: deviceId,
      batchId: base.batchId,
    );
    unawaited(
      dependencies.reviewCheckpointStore.save(
        ReviewCheckpoint.fromContext(
          deviceId: deviceId,
          context: currentContext,
          query: previous?.query ?? const PhotoQuery(),
        ),
      ),
    );
  }

  Future<void> _loadNextPage(BuildContext context) async {
    final loader = widget.loadMoreSequence;
    if (loader == null || !_hasMoreSequence || _loadingMoreSequence) return;
    setState(() => _loadingMoreSequence = true);
    try {
      final page = await loader();
      if (!mounted) return;
      final knownIds = _loadedSequence.toSet();
      final addedIds = page.ids.where(knownIds.add).toList();
      setState(() {
        _loadedSequence = [..._loadedSequence, ...addedIds];
        _hasMoreSequence = page.hasMore;
        _loadingMoreSequence = false;
      });
      if (addedIds.isNotEmpty && context.mounted) await _openInPlace(context, addedIds.first);
    } catch (_) {
      if (mounted) setState(() => _loadingMoreSequence = false);
      if (context.mounted) BirdFeedback.error(context, '无法加载下一页照片，请重试');
    }
  }

  Future<void> _save(BuildContext context, ReviewDetail detail, KeepState value) async {
    setState(() => _keep = value);
    final cubit = context.read<PhotoDetailCubit>();
    await cubit.save(_decision(detail, keepState: value));
    if (!mounted || !widget.autoAdvance || (value != KeepState.keep && value != KeepState.discard) || cubit.state.conflict) {
      return;
    }
    final nextId = _nextId;
    if (nextId != null) {
      await _openInPlace(context, nextId);
    } else if (_hasMoreSequence) {
      await _loadNextPage(context);
    }
  }

  UserDecision _decision(ReviewDetail detail, {KeepState? keepState}) => UserDecision(
    fileId: _currentFileId,
    keepState: keepState ?? _keep,
    userSpeciesId: _speciesId,
    userSpecies: _species.text.trim().isEmpty ? null : _species.text.trim(),
    userScore: double.tryParse(_score.text),
    userTags: _userTags,
    updatedAt: DateTime.now(),
    version: detail.decision?.version ?? detail.photo.summary.version,
  );

  Future<void> _editTags(BuildContext context, ReviewDetail detail) async {
    final tags = await guardBirdNavigation(
      context,
      () => showModalBottomSheet<List<String>>(
        context: context,
        isScrollControlled: true,
        builder: (_) => TagEditorSheet(existingTags: detail.userTags),
      ),
    );
    if (tags == null || !context.mounted) return;
    await context.read<PhotoDetailCubit>().addTags(detail.photo.summary.id, tags);
  }

  Future<void> _openEditor(BuildContext context, ReviewDetail detail) async {
    final result = await guardBirdNavigation(
      context,
      () => Navigator.of(context).push<ReviewEditResult>(
        MaterialPageRoute(
          builder: (_) => ReviewEditPage(
            keepState: _keep,
            species: _species.text,
            score: _score.text,
            tags: _userTags.join(', '),
            initialCandidates: detail.photo.summary.recognition?.candidates ?? const [],
            previewUri: detail.photo.summary.preview.previewUri,
            photo: detail.photo.summary,
            mediaAssetLoader: widget.media.loader,
            mediaAssetCoordinator: widget.media.coordinator,
            deviceNamespace: widget.media.deviceNamespace,
            allowNetworkFallback: widget.media.allowNetworkFallback,
          ),
        ),
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _keep = result.keepState;
      _speciesId = result.speciesId;
      _species.text = result.species;
      _score.text = result.score;
      _userTags = parseUserTags(result.tags);
    });
    await context.read<PhotoDetailCubit>().save(_decision(detail));
  }
}

class _DetailMenuItem extends StatelessWidget {
  const _DetailMenuItem({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Icon(icon, size: 22, color: AppColors.brand),
      const SizedBox(width: 14),
      Expanded(
        child: Text(
          label,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.brandDark),
        ),
      ),
    ],
  );
}

class _RecognitionSummary extends StatelessWidget {
  const _RecognitionSummary({required this.detail, required this.species, required this.onEdit});
  final ReviewDetail detail;
  final String species;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final summary = detail.photo.summary;
    final candidates = summary.recognition?.isOriginalVerified == false
        ? const <SpeciesCandidate>[]
        : summary.recognition?.candidates ?? const <SpeciesCandidate>[];
    final candidate = candidates.firstOrNull;
    final alternate = candidates.length > 1 ? candidates[1] : null;
    final hasManual = species.isNotEmpty || detail.decision?.userSpeciesId?.isNotEmpty == true;
    final confidence = candidate?.confidence;
    final score = summary.rating?.totalScore;
    final clarity = switch (summary.clarityState) {
      ClarityState.clear => '清晰',
      ClarityState.average => '一般',
      ClarityState.blurred => '模糊',
      ClarityState.unknown => '暂无数据',
    };
    final quality = score == null
        ? '待评估'
        : score >= 4.5
        ? '优秀'
        : score >= 3.5
        ? '良好'
        : '一般';
    return Card(
      child: InkWell(
        onTap: onEdit,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      species.isEmpty
                          ? hasManual
                                ? '已设置人工鸟种'
                                : candidate?.name ?? '待确认鸟种'
                          : species,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.headlineMedium?.copyWith(color: AppColors.brandDark, fontWeight: FontWeight.w900),
                    ),
                  ),
                  if (!hasManual && candidate != null) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(color: AppColors.brandLight, borderRadius: BorderRadius.circular(7)),
                      child: const Text('AI 建议', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: AppColors.brand)),
                    ),
                  ],
                  const Spacer(),
                  if (summary.isRecommended) const Chip(label: Text('建议保留')),
                  const SizedBox(width: 4),
                  const Icon(Icons.edit_outlined, color: AppColors.brand),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (!hasManual) ...[
                    _ConfidenceBadge(
                      label: UserFacingText.confidenceBand(confidence, lowConfidence: summary.recognition?.isLowConfidence ?? false),
                      confident: (confidence ?? 0) >= .55,
                    ),
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: Text(
                      hasManual
                          ? '你自己选的鸟种，不带 AI 的把握程度'
                          : confidence == null
                          ? 'AI 还没给出结果'
                          : _confidenceNote(confidence),
                      style: const TextStyle(fontSize: 13.5, color: AppColors.inkMuted),
                    ),
                  ),
                ],
              ),
              if (!hasManual && alternate != null) ...[
                const SizedBox(height: 12),
                _AlternateSpecies(name: alternate.name),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: _FactBlock(
                      label: '清晰度',
                      value: clarity,
                      valueKey: const ValueKey('photo-detail-clarity'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _FactBlock(
                      label: '综合评级',
                      value: quality,
                      valueKey: const ValueKey('photo-detail-quality'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _confidenceNote(double confidence) {
  if (confidence >= .85) return 'AI 比较有把握，也可以自己再确认一次';
  if (confidence >= .55) return 'AI 也有点犹豫，建议你看一眼再定';
  return 'AI 也只是猜，最好你自己定';
}

class _ConfidenceBadge extends StatelessWidget {
  const _ConfidenceBadge({required this.label, required this.confident});

  final String label;
  final bool confident;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
    decoration: BoxDecoration(
      color: confident ? AppColors.amberLight : AppColors.mist,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w800,
        color: confident ? const Color(0xFF7E4E0C) : AppColors.inkMuted,
      ),
    ),
  );
}

class _AlternateSpecies extends StatelessWidget {
  const _AlternateSpecies({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(13, 12, 13, 12),
    decoration: BoxDecoration(
      color: AppColors.paper,
      border: Border.all(color: AppColors.outline),
      borderRadius: BorderRadius.circular(13),
    ),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.ink)),
              const SizedBox(height: 2),
              const Text('也可能是它，AI 分得不太清', style: TextStyle(fontSize: 13, color: AppColors.inkFaint)),
            ],
          ),
        ),
        const SizedBox(width: 10),
        const Text('另一种可能', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: AppColors.inkMuted)),
      ],
    ),
  );
}

class _FactBlock extends StatelessWidget {
  const _FactBlock({required this.label, required this.value, this.valueKey});

  final String label;
  final String value;
  final Key? valueKey;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.fromLTRB(14, 12, 14, 13),
    decoration: BoxDecoration(
      color: AppColors.paperStrong,
      border: Border.all(color: AppColors.outline),
      borderRadius: BorderRadius.circular(15),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontSize: 13, color: AppColors.inkFaint)),
        const SizedBox(height: 3),
        Text(
          value,
          key: valueKey,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: AppColors.brandDark),
        ),
      ],
    ),
  );
}

class _QuickActions extends StatelessWidget {
  const _QuickActions({required this.saving, required this.keepState, required this.onDiscard, required this.onTags, required this.onKeep});
  final bool saving;
  final KeepState keepState;
  final VoidCallback onDiscard;
  final VoidCallback onTags;
  final VoidCallback onKeep;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6)),
              onPressed: saving ? null : onDiscard,
              icon: const Icon(Icons.delete_outline_rounded, size: 20),
              label: const Text('不保留', style: TextStyle(fontSize: 14)),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4)),
              onPressed: saving ? null : onTags,
              icon: const Icon(Icons.sell_outlined, size: 19),
              label: const Text('添加标签', maxLines: 1, style: TextStyle(fontSize: 13.5)),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            // 按钮只写动作（保留），状态靠实心/描边区分——别让一个按钮既当动作又当状态（05 文件 §2-2）。
            child: keepState == KeepState.keep
                ? FilledButton.icon(
                    style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 5)),
                    onPressed: saving ? null : onKeep,
                    icon: const Icon(Icons.check_circle_rounded, size: 20),
                    label: const Text('保留', maxLines: 1, style: TextStyle(fontSize: 14)),
                  )
                : OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 5),
                      foregroundColor: AppColors.brand,
                      side: BorderSide(color: AppColors.brand.withValues(alpha: .5)),
                    ),
                    onPressed: saving ? null : onKeep,
                    icon: const Icon(Icons.check_circle_outline_rounded, size: 20),
                    label: const Text('保留', maxLines: 1, style: TextStyle(fontSize: 14)),
                  ),
          ),
        ],
      ),
    ),
  );
}

String _formatCapturedAt(DateTime? value) {
  if (value == null) return '';
  final local = value.toLocal();
  String two(int number) => number.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}
