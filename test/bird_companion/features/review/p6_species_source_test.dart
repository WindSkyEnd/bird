import 'package:aves/bird_companion/core/models/photo_models.dart';
import 'package:aves/bird_companion/core/models/review_models.dart';
import 'package:aves/bird_companion/features/review/data/review_repository_impl.dart';
import 'package:flutter_test/flutter_test.dart';

/// 后端 2026-11-27 回执 P6：species_source 区分人工与 AI。
PhotoSummary summary(Map<String, dynamic> extra) {
  final json = <String, dynamic>{
    'file_id': 'file-1',
    'filename': 'DSC0001.JPG',
    'format': 'JPEG',
    'analysis_state': 'completed',
    'recognition': {
      'species_topn': [
        {'species_id': 'common-kingfisher', 'name': '普通翠鸟', 'confidence': .91},
        {'species_id': 'little-egret', 'name': '白鹭', 'confidence': .42},
      ],
    },
    ...extra,
  };
  return PhotoSummary.fromJson(json);
}

void main() {
  test('species_source=human 即已有人工鸟种', () {
    expect(summary(const {'species_source': 'human'}).hasManualSpecies, true);
  });

  test('species_source=ai 时不把人工字段当已确认', () {
    final photo = summary(const {'species_source': 'ai', 'user_species': '普通翠鸟', 'user_species_id': 'common-kingfisher'});
    expect(photo.hasManualSpecies, false);
    expect(photo.displaySpecies, '普通翠鸟');
  });

  test('species_source=none 时按 AI 候选展示', () {
    final photo = summary(const {'species_source': 'none'});
    expect(photo.hasManualSpecies, false);
    expect(photo.displaySpecies, '普通翠鸟');
  });

  test('旧服务没有 species_source：人工名称或人工 ID 非空都算已确认', () {
    expect(summary(const {}).hasManualSpecies, false);
    expect(summary(const {'user_species': '白鹭'}).hasManualSpecies, true);
    expect(summary(const {'user_species_id': 'little-egret'}).hasManualSpecies, true);
  });

  test('toJson 保留 species_source，缓存和版本历史不丢来源', () {
    final json = summary(const {'species_source': 'human', 'user_species': '白鹭'}).toJson();
    expect(json['species_source'], 'human');
    expect(PhotoSummary.fromJson(json).speciesSource, 'human');
  });

  test('保存人工鸟种后缓存合并把来源改成 human', () {
    final merged = mergeReviewDecisionIntoPhotoJson(
      summary(const {}).toJson(),
      const UserDecision(fileId: 'file-1', keepState: KeepState.keep, userSpeciesId: 'little-egret', userSpecies: '白鹭'),
    );
    final photo = PhotoSummary.fromJson(merged);
    expect(photo.speciesSource, 'human');
    expect(photo.hasManualSpecies, true);
  });

  test('清掉人工鸟种后缓存合并回到 AI 候选', () {
    final merged = mergeReviewDecisionIntoPhotoJson(
      summary(const {'species_source': 'human', 'user_species': '白鹭'}).toJson(),
      const UserDecision(fileId: 'file-1', keepState: KeepState.pending),
    );
    final photo = PhotoSummary.fromJson(merged);
    expect(photo.speciesSource, 'ai');
    expect(photo.hasManualSpecies, false);
    expect(photo.displaySpecies, '普通翠鸟');
  });
}
