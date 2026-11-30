import 'package:aves/bird_companion/core/presentation/user_facing_text.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('N07 候选概率统一保留一位小数', () {
    expect(UserFacingText.recognitionPercent(0), '0.0%');
    expect(UserFacingText.recognitionPercent(.873478), '87.3%');
    expect(UserFacingText.recognitionPercent(.000825), '0.1%');
    expect(UserFacingText.recognitionPercent(.000001), '0.0%');
    expect(UserFacingText.recognitionPercent(1), '100.0%');
  });

  test('把握程度只给三档，没有数值或盒子已标记低把握时不冒充确定', () {
    expect(UserFacingText.confidenceBand(.92), '很可能');
    expect(UserFacingText.confidenceBand(.85), '很可能');
    expect(UserFacingText.confidenceBand(.84), '可能');
    expect(UserFacingText.confidenceBand(.55), '可能');
    expect(UserFacingText.confidenceBand(.54), '不确定');
    expect(UserFacingText.confidenceBand(.98, lowConfidence: true), '不确定');
    expect(UserFacingText.confidenceBand(null), '待确认');
  });
}
