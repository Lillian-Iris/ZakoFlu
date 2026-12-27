/// Slider 0-100 is mapped non-linearly to the work cache size limit.
///
/// 0-50 => 100MB-1000MB, 50-75 => 1000MB-3000MB, 75-90 => 3000MB-5000MB,
/// 90-100 => 5000MB-10240MB.
int cacheSliderValueToMB(double sliderValue) {
  final value = sliderValue.clamp(0.0, 100.0);
  if (value <= 50) {
    return 100 + ((value / 50) * 900).toInt();
  }
  if (value <= 75) {
    return 1000 + (((value - 50) / 25) * 2000).toInt();
  }
  if (value <= 90) {
    return 3000 + (((value - 75) / 15) * 2000).toInt();
  }
  return 5000 + (((value - 90) / 10) * 5240).toInt();
}

/// Inverse of [cacheSliderValueToMB], clamped to the slider's 0-100 range.
double cacheMBToSliderValue(int mb) {
  final value = mb.clamp(100, 10240);
  if (value <= 1000) {
    return ((value - 100) / 900.0) * 50;
  }
  if (value <= 3000) {
    return 50 + (((value - 1000) / 2000.0) * 25);
  }
  if (value <= 5000) {
    return 75 + (((value - 3000) / 2000.0) * 15);
  }
  return 90 + (((value - 5000) / 5240.0) * 10);
}
