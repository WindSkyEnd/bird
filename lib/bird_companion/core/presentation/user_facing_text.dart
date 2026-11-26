/// Converts values used by the box and recognition service into language that
/// a photographer can understand without knowing algorithm terminology.
abstract final class UserFacingText {
  static String recognitionPercent(double value) => '${(value * 100).toStringAsFixed(1)}%';

  /// 把握程度只给三档：百分比会被当成承诺（92% 读作"基本没错"）。
  /// 阈值与 [recognitionCertainty] 保持同源，`low_confidence` 一律降到"不确定"。
  static String confidenceBand(double? value, {bool lowConfidence = false}) {
    if (value == null) return '待确认';
    if (lowConfidence) return '不确定';
    if (value >= .85) return '很可能';
    if (value >= .55) return '可能';
    return '不确定';
  }

  static String recognitionCertainty(double value) {
    if (value >= .85) return '很有把握';
    if (value >= .65) return '比较有把握';
    if (value >= .45) return '不太确定';
    return '仅供参考';
  }

  static String analysisState(String? value) => switch (value) {
    'completed' => '识别完成',
    'processing' => '正在识别',
    'low_confidence' => '识别结果不确定',
    'failed' => '未能完成识别',
    _ => value ?? '',
  };
}
