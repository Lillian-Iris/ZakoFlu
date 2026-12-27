import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/utils/cache_slider_mapping.dart';

void main() {
  test('maps slider positions to cache limits', () {
    expect(cacheSliderValueToMB(0), 100);
    expect(cacheSliderValueToMB(50), 1000);
    expect(cacheSliderValueToMB(75), 3000);
    expect(cacheSliderValueToMB(90), 5000);
    expect(cacheSliderValueToMB(100), 10240);
  });

  test('maps cache limits back to slider positions', () {
    expect(cacheMBToSliderValue(100), 0);
    expect(cacheMBToSliderValue(1000), 50);
    expect(cacheMBToSliderValue(3000), 75);
    expect(cacheMBToSliderValue(5000), 90);
    expect(cacheMBToSliderValue(10240), 100);
  });

  test('clamps out-of-range values', () {
    expect(cacheSliderValueToMB(-10), 100);
    expect(cacheSliderValueToMB(120), 10240);
    expect(cacheMBToSliderValue(10), 0);
    expect(cacheMBToSliderValue(99999), 100);
  });

  test(
    'round-trips representative slider values within rounding tolerance',
    () {
      for (final slider in [0.0, 25.0, 50.0, 60.0, 75.0, 85.0, 90.0, 100.0]) {
        final mb = cacheSliderValueToMB(slider);
        expect(cacheMBToSliderValue(mb), closeTo(slider, 0.3));
      }
    },
  );
}
